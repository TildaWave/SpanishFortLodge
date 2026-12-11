// Builds the published site from src/ into the repo root, which GitHub Pages serves as-is (main branch, root folder).
// Edit the files in src/, then run this and commit both src/ and the generated files at the root.
//   HTML: minified (whitespace, comments, inline CSS/JS); every CSS/JS file gets its content hash in its name (styles.<hash>.css) so browsers pick up changes
//   CSS:  css/styles.css minified with clean-css (the Bootstrap files in css/vendor are already minified and copied as-is)
//   JS:   minified with terser, then obfuscated with javascript-obfuscator
//   Images, fonts and the favicon are copied as-is.
// Only the generated files (OUTPUTS below) are replaced; README, package.json, src/ and scripts/ are never touched.
// _config.yml (committed, not generated) keeps src/, scripts/ and the npm files off the published website.
// Usage: npm run build

import { promises as fs } from 'fs';
import { createHash } from 'crypto';
import path from 'path';
import { fileURLToPath } from 'url';
import { minify as minifyHtml } from 'html-minifier-terser';
import CleanCSS from 'clean-css';
import { minify as minifyJs } from 'terser';
import JavaScriptObfuscator from 'javascript-obfuscator';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const SRC = path.join(ROOT, 'src');
const DIST = ROOT; // GitHub Pages serves the repo root

const HTML_FILES = ['index.html', 'about.html', 'events.html', 'news.html'];
const CSS_FILES = ['css/styles.css'];
const JS_FILES = ['js/main.js'];
const COPY = ['assets', 'css/vendor', 'favicon.ico'];

const report = [];
const kb = (n) => `${(n / 1024).toFixed(1)} KB`.padStart(10);
const hash = (s) => createHash('sha256').update(s).digest('hex').slice(0, 10);

async function write(rel, content, originalSize) {
  const out = path.join(DIST, rel);
  await fs.mkdir(path.dirname(out), { recursive: true });
  await fs.writeFile(out, content);
  if (originalSize !== undefined) report.push([rel, originalSize, Buffer.byteLength(content)]);
}

// Everything the build generates at the root. Cleared before each build so removed pages or images don't linger.
const OUTPUTS = [...HTML_FILES, 'css', 'js', 'assets', 'favicon.ico'];

async function build() {
  for (const rel of OUTPUTS) await fs.rm(path.join(DIST, rel), { recursive: true, force: true });

  for (const rel of CSS_FILES) {
    const src = await fs.readFile(path.join(SRC, rel), 'utf8');
    const result = new CleanCSS({ level: 2, rebase: false }).minify(src);
    if (result.errors.length) throw new Error(`${rel}: ${result.errors.join('; ')}`);
    await write(rel, result.styles, Buffer.byteLength(src));
  }

  for (const rel of JS_FILES) {
    const src = await fs.readFile(path.join(SRC, rel), 'utf8');
    const min = await minifyJs(src, { compress: true, mangle: true, format: { comments: false } });
    const obf = JavaScriptObfuscator.obfuscate(min.code, {
      compact: true,
      controlFlowFlattening: false, // keeps the site fast on older phones
      identifierNamesGenerator: 'hexadecimal',
      seed: 916, // same input -> same output, so the committed dist/ only changes when the site does
      renameGlobals: false,
      selfDefending: false,
      stringArray: true,
      stringArrayEncoding: ['base64'],
      stringArrayThreshold: 0.75,
    }).getObfuscatedCode();
    await write(rel, obf, Buffer.byteLength(src));
  }

  for (const rel of COPY) {
    await fs.cp(path.join(SRC, rel), path.join(DIST, rel), { recursive: true });
  }

  for (const rel of HTML_FILES) {
    const src = await fs.readFile(path.join(SRC, rel), 'utf8');
    const out = await minifyHtml(src, {
      collapseWhitespace: true,
      conservativeCollapse: true,
      removeComments: true,
      removeRedundantAttributes: true,
      removeScriptTypeAttributes: true,
      removeStyleLinkTypeAttributes: true,
      useShortDoctype: true,
      minifyCSS: true,
      minifyJS: true,
    });
    await write(rel, out, Buffer.byteLength(src));
  }

  // Every CSS/JS file the pages link gets its content hash in its name (css/styles.css -> css/styles.<hash>.css)
  // and the links are updated: when a file changes, so does its name, so browsers never reuse an old copy.
  const fingerprinted = new Map();
  for (const rel of HTML_FILES) {
    const file = path.join(DIST, rel);
    let html = await fs.readFile(file, 'utf8');
    for (const [, ref] of html.matchAll(/(?:href|src)="([^"?#:]+\.(?:css|js))"/g)) {
      if (fingerprinted.has(ref)) continue;
      const to = ref.replace(/\.(css|js)$/, `.${hash(await fs.readFile(path.join(DIST, ref)))}.$1`);
      await fs.rename(path.join(DIST, ref), path.join(DIST, to));
      fingerprinted.set(ref, to);
    }
    html = html.replace(/((?:href|src)=")([^"?#:]+\.(?:css|js))"/g, (m, attr, ref) => attr + fingerprinted.get(ref) + '"');
    await fs.writeFile(file, html);
  }

  let before = 0, after = 0;
  console.log('\nBuilt the site into the repo root:');
  for (const [rel, a, b] of report) {
    before += a; after += b;
    console.log(`  ${rel.padEnd(18)}${kb(a)} ->${kb(b)}`);
  }
  console.log(`  ${'total'.padEnd(18)}${kb(before)} ->${kb(after)}`);
  console.log(`  copied: ${COPY.join(', ')}\n`);
}

build().catch((err) => {
  console.error('Build failed:', err.message);
  process.exit(1);
});
