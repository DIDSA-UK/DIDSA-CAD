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
const KIRI_VERSION = '4.7.0';
const KIRI_COMMIT = 'd138275bbe9d4e4030d8cb8b2dcf66607da9295a'; // 26 July 2026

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

// Everything that may be in the bundle, by whose it is. A file that matches none of these stops the build: look at its licence first.
const ALLOWED = new Set(['MIT', 'ISC', 'BSL-1.0', 'Apache-2.0']);
const ours = rule => rule.licence === 'Apache-2.0';
const between = (text, from, to) => {
    const start = text.indexOf(from), end = text.indexOf(to, start);
    if (start < 0 || end < 0) throw new Error(`the licence text starting "${from}" is not where it was`);
    return text.slice(start, end + to.length).trim();
};
const boost = read => between(read('src/ext/jspoly.js'), 'Boost Software License - Version 1.0', 'DEALINGS IN THE SOFTWARE.');
const jsbn = read => between(read('src/ext/jspoly.js'), 'Copyright (c) 2003-2005  Tom Wu', 'and disclaimer.');
const PARTS = [
    { name: 'DIDSA CAD', files: /^glue:/, licence: 'Apache-2.0' },
    {
        name: `Kiri:Moto ${KIRI_VERSION} (GridSpace)`, files: /^kiri:src\/(kiri|geo|moto|add)\//, licence: 'MIT',
        source: `${KIRI_URL}/tree/${KIRI_COMMIT}`, text: read => read('license.md'),
        changes: 'Only the code that slices for filament printers is in this app. The rest is left out or replaced, and it is packed small.',
    },
    {
        name: 'Clipper 6.4.2, in JavaScript', files: /^kiri:src\/ext\/clip2(\.esm)?\.js$/, licence: 'BSL-1.0', source: 'http://www.angusj.com',
        text: read => `Copyright Angus Johnson 2010-2017. Translated to JavaScript by Timo.\n\n${boost(read)}\n\nIt has the JSBN library in it:\n\n${jsbn(read)}`,
    },
    {
        name: 'JSPoly 1.0.1, the Boost Polygon Library in JavaScript', files: /^kiri:src\/ext\/jspoly\.js$/, licence: 'BSL-1.0', source: 'https://github.com/japzi/jspoly',
        text: read => `By Ruwan J Egodagamage (japzi); contributors: rodovich, ahinz, gensym, nevernormal1.\n\n${boost(read)}\n\nIt has the JSBN library in it:\n\n${jsbn(read)}`,
    },
    { name: 'three.js', files: /^npm:three\//, licence: 'MIT', source: 'https://github.com/mrdoob/three.js', package: 'three' },
    { name: 'earcut', files: /^npm:earcut\//, licence: 'ISC', source: 'https://github.com/mapbox/earcut', package: 'earcut' },
];
// Looked at one by one: what in them trips the rule below, and why that is all right.
const LOOKED_AT = {
    'npm:three/src/math/MathUtils.js': 'stackoverflow.com', // A link beside its random ids. three.js publishes the file under MIT itself.
    'kiri:src/ext/jspoly.js': 'stackoverflow.com', // A note to look at a question some day. Nothing from there is beside it.
};
const COPYLEFT = /\b(A|L)?GPL(v?\d|-|\b)|GNU (Affero|Lesser|General|Library)|Mozilla Public|creativecommons|CC[ -]BY|stackoverflow\.com/i;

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
        // Two functions came from Stack Overflow, whose licence would ask the same of the whole app. Ours do the same sums.
        b.onLoad({ filter: /[\\/]src[\\/]geo[\\/]base\.js$/ }, ({ path: p }) => {
            const text = readFileSync(p, 'utf8');
            const start = text.indexOf('/**\n * return circle center given three points'), end = text.indexOf('// find angle difference between 0 and 2pi');
            if (start < 0 || end < start) throw new Error('geo/base.js is not as it was');
            return { contents: `import { center2d, center2pr } from ${JSON.stringify(path.join(glue, 'circles.js'))};\n${text.slice(0, start)}${text.slice(end)}`, resolveDir: path.dirname(p) };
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

// Whose is it, and may it be here?
const used = new Set();
for (const file of Object.keys(inside)) {
    const full = path.resolve(here, file);
    const under = (dir, tag) => (full.startsWith(dir + path.sep) ? `${tag}:${path.relative(dir, full).split(path.sep).join('/')}` : undefined);
    const name = under(path.join(here, 'node_modules'), 'npm') ?? under(glue, 'glue') ?? under(kiriDir, 'kiri') ?? file;
    const part = PARTS.find(({ files }) => files.test(name));
    if (!part) throw new Error(`${name} is in the bundle, and nobody has looked at its licence`);
    used.add(part);
    let text = readFileSync(full, 'utf8');
    // The part of it that the plugin above takes out.
    if (name === 'kiri:src/geo/base.js') text = text.slice(0, text.indexOf('/**\n * return circle center given three points')) + text.slice(text.indexOf('// find angle difference between 0 and 2pi'));
    const bad = COPYLEFT.exec(LOOKED_AT[name] ? text.replace(LOOKED_AT[name], '') : text);
    if (bad && !ours(part)) throw new Error(`${name} mentions "${bad[0]}": it may not go into the app`);
}
const read = file => readFileSync(path.join(kiriDir, file), 'utf8');
const notices = [];
for (const part of PARTS.filter(part => !ours(part))) {
    if (!used.has(part)) throw new Error(`${part.name} is not in the bundle any more: take it out of the list`);
    let text;
    if (part.package) {
        const about = JSON.parse(readFileSync(path.join(here, 'node_modules', part.package, 'package.json'), 'utf8'));
        if (about.license !== part.licence) throw new Error(`${part.name} is now under ${about.license}`);
        part.name += ` ${about.version}`;
        text = readFileSync(path.join(here, 'node_modules', part.package, 'LICENSE'), 'utf8');
    } else {
        text = part.text(read);
    }
    if (!ALLOWED.has(part.licence)) throw new Error(`${part.name}: ${part.licence} is not a licence for this app`);
    if (COPYLEFT.test(text)) throw new Error(`${part.name}: its licence text is not the one expected`);
    notices.push([part.name, `Licence: ${part.licence}`, part.source, ...(part.changes ? [part.changes] : []), '', text.replace(/\r/g, '').replace(/[ \t]+$/gm, '').trim()].join('\n'));
}
if (!/Permission is hereby granted, free of charge/.test(read('license.md'))) throw new Error('Kiri:Moto is no longer under the MIT licence');

console.log(`engine.js ${code.length} bytes, ${gzipSync(code, { level: 9 }).length} compressed`);
const files = { 'engine.js': code, 'NOTICES.txt': Buffer.from(`${notices.join(`\n\n${'-'.repeat(80)}\n\n`)}\n`) };
if (args.includes('--check')) {
    const other = Object.entries(files).filter(([name, bytes]) => !existsSync(path.join(out, name)) || !readFileSync(path.join(out, name)).equals(bytes)).map(([name]) => name);
    if (other.length) {
        console.error(`Not what this script makes: ${other.join(', ')}. Run it without --check and commit what it writes.`);
        process.exit(1);
    }
    console.log('The app has just what this script makes.');
} else {
    mkdirSync(out, { recursive: true });
    for (const [name, bytes] of Object.entries(files)) writeFileSync(path.join(out, name), bytes);
}
