// One slice, inside the worker: a model and Kiri's settings in, G-code out in pieces.
//
// In:  { settings, vertices, helpers }   vertices: Float32Array, 9 numbers a triangle, mm, the middle of the plate at 0,0
// Out: { progress, step } | { warning } | { lines } | { done: {...} } | { error }
//
// Kiri's own worker is driven from inside, not from a page: nothing is drawn, so nothing is copied out but the G-code.
import 'kiri/kiri/run/worker.js';

const { dispatch } = self.kiri_worker;
const ID = 'part';
let failed = false;

function fail(error) {
    if (failed) return;
    failed = true;
    self.postMessage({ error: String(error?.stack ?? error) });
}

// Kiri lets some errors go by with only a word on the console. An error anywhere means there is no file.
self.addEventListener('error', event => fail(event.message));
self.addEventListener('unhandledrejection', event => fail(event.reason));

// Kiri starts its helpers as module workers, which a page with no address of its own may not do, and says nothing when one fails:
// it then waits for ever.
const PlainWorker = self.Worker;
self.Worker = function (url) {
    const helper = new PlainWorker(url);
    helper.addEventListener('error', event => fail(event.message || 'a helper did not start'));
    return helper;
};

/// One of Kiri's tasks, until it says it is done. A task may also throw.
function task(name, data, onData = () => {}) {
    return new Promise((resolve, reject) => {
        const take = message => {
            if (message?.error) reject(new Error(String(message.error)));
            else onData(message ?? {});
        };
        const send = {
            data: take,
            done(message) {
                take(message);
                resolve(message);
            },
        };
        Promise.resolve(dispatch[name](data, send)).catch(reject);
    });
}

async function slice({ settings, vertices, helpers }) {
    const step = (name, from, to) => update => {
        if (update.alert) self.postMessage({ warning: String(update.alert) });
        const part = update.update ?? update.progress;
        if (typeof part === 'number') self.postMessage({ progress: from + (to - from) * Math.min(1, Math.max(0, part)), step: name });
    };

    if (helpers) await task('pool_start', { url: helpers });
    await task('clear', {});
    await task('sync', {
        id: ID,
        group: ID,
        vertices,
        meta: { file: 'part' },
        anno: {},
        track: { grid_id: 1, pos: { x: 0, y: 0, z: 0 }, box: {} },
    });
    await task('slice', { id: ID, settings }, step('slice', 0, 0.8));
    const layers = dispatch.cache[ID].slices?.length ?? 0;
    if (!layers) throw new Error('no layers');
    await task('prepare', { settings }, step('paths', 0.8, 0.9));

    let lines = 0;
    let out;
    await task('export', { settings }, message => {
        if (typeof message.line === 'string') {
            lines++;
            self.postMessage({ lines: message.line });
        }
        if (message.output) out = message.output;
    });
    if (!lines || !out) throw new Error('no G-code');
    self.postMessage({ done: { layers, seconds: out.time, filamentMm: out.distance } });
}

self.onmessage = event => {
    self.onmessage = null;
    slice(event.data).catch(fail);
};
