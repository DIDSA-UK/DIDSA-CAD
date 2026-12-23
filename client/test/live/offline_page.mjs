// Pages of a headless Chromium for the offline slicer's tests, driven by `offline_engine_live_test.dart` over stdin and stdout, a line each.
//
// In:  { id, open: html } | { id, run: script } | { id, close: true }
// Out: { ready } | { id, said: text } | { id, done: error or null } | { id, went: address }
import { createRequire } from 'node:module';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

const from = process.env.DIDSA_PLAYWRIGHT ?? process.cwd();
const { chromium } = createRequire(pathToFileURL(`${from}/x.js`))('playwright');
const tell = message => process.stdout.write(JSON.stringify(message) + '\n');
const browser = await chromium.launch();
const pages = new Map();

async function open(id, html) {
    const page = await (await browser.newContext()).newPage();
    pages.set(id, page);
    // Anything but the page's own pieces is an attempt to reach the network.
    page.on('request', request => {
        if (!/^(blob:|about:blank)/.test(request.url())) tell({ id, went: request.url() });
    });
    await page.exposeFunction('didsaSaid', text => tell({ id, said: text }));
    await page.addInitScript(() => {
        globalThis.DidsaSlicer = { postMessage: text => globalThis.didsaSaid(text) };
    });
    await page.goto('about:blank');
    await page.setContent(html);
}

async function act({ id, open: html, run, close }) {
    try {
        if (html !== undefined) await open(id, html);
        else if (run !== undefined) await pages.get(id).evaluate(run);
        else if (close) {
            const page = pages.get(id);
            pages.delete(id);
            await page?.context().close();
        }
        tell({ id, done: null });
    } catch (error) {
        tell({ id, done: String(error) });
    }
}

// One after another for a page, as a web view does.
const queues = new Map();
createInterface({ input: process.stdin }).on('line', line => {
    const order = JSON.parse(line);
    const go = order.close ? act(order) : (queues.get(order.id) ?? Promise.resolve()).then(() => act(order));
    queues.set(order.id, go);
}).on('close', async () => {
    await browser.close();
    process.exit(0);
});
tell({ ready: true });
