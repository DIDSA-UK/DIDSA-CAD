// Builds client/assets/offline_engine/ from one commit of Kiri:Moto (MIT) and the glue in client/offline_engine/ (Apache-2.0).
//
//   npm ci && node build.mjs            fetches the commit, builds, writes the files
//   node build.mjs --check              builds and compares with what is there; for CI
//   node build.mjs --kiri <folder>      uses a checkout that is already there (it must be at the pinned commit)
//
// The app needs none of this to be built: the output is kept in the repository.
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { gzipSync } from 'node:zlib';
import { build } from 'esbuild';

const KIRI_URL = 'https://github.com/GridSpace/grid-apps';
const KIRI_COMMIT = 'd138275bbe9d4e4030d8cb8b2dcf66607da9295a'; // 4.7.0, 26 July 2026

const here = path.dirname(fileURLToPath(import.meta.url));
const glue = path.resolve(here, '../../client/offline_engine');
const out = path.resolve(here, '../../client/assets/offline_engine');
const args = process.argv.slice(2);
const git = (dir, ...rest) => execFileSync('git', ['-C', dir, ...rest], { encoding: 'utf8' }).trim();

function kiri() {
    const at = args.indexOf('--kiri');
    if (at >= 0) return path.resolve(args[at + 1]);
    const dir = mkdtempSync(path.join(tmpdir(), 'kiri-'));
    process.on('exit', () => rmSync(dir, { recursive: true, force: true }));
    git(dir, 'init', '-q');
    git(dir, 'fetch', '-q', '--depth', '1', KIRI_URL, KIRI_COMMIT);
    git(dir, 'checkout', '-q', 'FETCH_HEAD');
    return dir;
}

const kiriDir = kiri();
if (git(kiriDir, 'rev-parse', 'HEAD') !== KIRI_COMMIT || git(kiriDir, 'status', '--porcelain', '--untracked-files=no')) {
    throw new Error(`${kiriDir} is not a clean checkout of ${KIRI_COMMIT}`);
}
const kiriSrc = path.join(kiriDir, 'src');

// Files of Kiri that something else stands in for, by their path under src/.
const swaps = {
    'ext/three.js': 'stubs/three.js',
    'moto/quickjs.js': 'stubs/macros.js',
};
const left = [
    /^kiri\/mode\/(cam|drag|laser|sla|wedm|wjet)\//, /^gpu\//, /^load\//, /^mesh\//, /^ext\/(jszip|manifold|pngjs|base64|gerber|tween)/,
    /^kiri\/core\/(render|utils)\.js$/, /^data\//, /^moto\/ajax\.js$/,
];

const plugin = {
    name: 'kiri',
    setup(b) {
        b.onResolve({ filter: /^kiri\// }, ({ path: p }) => ({ path: path.join(kiriSrc, p.slice(5)) }));
        b.onResolve({ filter: /^\.\.?\// }, ({ path: p, resolveDir }) => {
            const file = path.resolve(resolveDir, p);
            const name = path.relative(kiriSrc, file).split(path.sep).join('/');
            if (name.startsWith('..')) return undefined;
            if (name === 'ext/earcut.js') return b.resolve('earcut', { resolveDir: here, kind: 'import-statement' });
            if (swaps[name]) return { path: path.join(glue, swaps[name]) };
            if (left.some(rule => rule.test(name))) return { path: path.join(glue, 'stubs/nothing.js') };
            return undefined;
        });
        b.onResolve({ filter: /^three\// }, ({ path: p, pluginData }) =>
            pluginData ? undefined : b.resolve(p, { resolveDir: here, kind: 'import-statement', pluginData: true }));
    },
};

const result = await build({
    entryPoints: [path.join(glue, 'entry.js')],
    bundle: true,
    format: 'iife',
    platform: 'browser',
    target: 'es2022',
    minify: !args.includes('--debug'),
    legalComments: 'none',
    charset: 'ascii',
    metafile: true,
    write: false,
    absWorkingDir: here,
    plugins: [plugin],
    logOverride: { 'duplicate-class-member': 'silent', 'duplicate-object-key': 'silent', 'direct-eval': 'silent' },
    external: ['module', 'node:module', './constants', './voronoi_structures', './voronoi_ctypes', '../thirdparty/jsbn', './collections',
        './voronoi_predicates', './voronoi_builder', './point_data', './segment_data', './cppgen', './voronoi_diagram', './voronoi'],
});
const code = Buffer.from(result.outputFiles[0].contents);
const inside = Object.values(result.metafile.outputs)[0].inputs;
if (args.includes('--list')) {
    for (const [file, { bytesInOutput }] of Object.entries(inside).sort((a, b) => b[1].bytesInOutput - a[1].bytesInOutput)) console.log(bytesInOutput, file);
}
console.log(`engine.js ${code.length} bytes, ${gzipSync(code, { level: 9 }).length} compressed`);
mkdirSync(out, { recursive: true });
writeFileSync(path.join(out, 'engine.js'), code);
