#!/usr/bin/env node
// Builds a 100% static, subpath-safe GitHub Pages distribution in dist-pages/
// using the exact Ruby generator & ERB template via Ruby WASM (browser-local, zero upload).

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const args = process.argv.slice(2);
function flag(name, fallback) {
  const idx = args.indexOf(name);
  return idx !== -1 && args[idx + 1] ? args[idx + 1] : fallback;
}

const OUT = path.resolve(ROOT, flag('--out', 'dist-pages'));
const WASM_ROOT = path.resolve(ROOT, flag('--wasm-root', 'node_modules'));

function copyRecursive(src, dst) {
  fs.mkdirSync(dst, { recursive: true });
  for (const entry of fs.readdirSync(src, { withFileTypes: true })) {
    const from = path.join(src, entry.name);
    const to = path.join(dst, entry.name);
    if (entry.isDirectory()) copyRecursive(from, to);
    else fs.copyFileSync(from, to);
  }
}

function requireFile(filePath, hint) {
  if (!fs.existsSync(filePath)) {
    throw new Error(`Missing required file: ${filePath}\n${hint || ''}`);
  }
  return filePath;
}

const rubyWasmFile = requireFile(
  path.join(WASM_ROOT, '@ruby/3.4-wasm-wasi/dist/ruby+stdlib.wasm'),
  'Install @ruby/3.4-wasm-wasi and @ruby/wasm-wasi (e.g. npm install --no-save @ruby/3.4-wasm-wasi@2.11.1 @ruby/wasm-wasi@2.11.1).'
);
const rubyBrowserJs = requireFile(
  path.join(WASM_ROOT, '@ruby/wasm-wasi/dist/browser.umd.js'),
  'Install @ruby/wasm-wasi@2.11.1.'
);

fs.rmSync(OUT, { recursive: true, force: true });
fs.mkdirSync(path.join(OUT, 'assets/pages'), { recursive: true });
fs.mkdirSync(path.join(OUT, 'examples'), { recursive: true });

// Disable Jekyll processing on GitHub Pages.
fs.writeFileSync(path.join(OUT, '.nojekyll'), '');

// Core static public files.
fs.copyFileSync(path.join(ROOT, 'web/favicon.svg'), path.join(OUT, 'favicon.svg'));
fs.copyFileSync(path.join(ROOT, 'web/theme.js'), path.join(OUT, 'theme.js'));
fs.copyFileSync(path.join(ROOT, 'config-values.example.yaml'), path.join(OUT, 'examples/values.yaml'));

// Vendored IBM Plex fonts & Monaco editor.
copyRecursive(path.join(ROOT, 'web/vendor/fonts'), path.join(OUT, 'assets/fonts'));
copyRecursive(path.join(ROOT, 'web/vendor/monaco'), path.join(OUT, 'assets/monaco'));

// Patch Monaco worker URLs to relative paths so GitHub Pages project subpaths (/repo-name/) work.
const monacoBundlePath = path.join(OUT, 'assets/monaco/editor.js');
const monacoBundle = fs.readFileSync(monacoBundlePath, 'utf8');
const patchedMonaco = monacoBundle.replaceAll('new Worker("/assets/monaco/assets/', 'new Worker("./assets/monaco/assets/');
if (patchedMonaco === monacoBundle) {
  throw new Error('Expected Monaco worker URLs in editor.js were not found for subpath patching.');
}
fs.writeFileSync(monacoBundlePath, patchedMonaco);

// Browser-local Ruby WASM engine & exact generator sources.
fs.copyFileSync(path.join(ROOT, 'web/static-generator.js'), path.join(OUT, 'assets/pages/static-generator.js'));
fs.copyFileSync(path.join(ROOT, 'web/ruby-worker.js'), path.join(OUT, 'assets/pages/ruby-worker.js'));
fs.copyFileSync(rubyWasmFile, path.join(OUT, 'assets/pages/ruby+stdlib.wasm'));
fs.copyFileSync(rubyBrowserJs, path.join(OUT, 'assets/pages/ruby-browser.umd.js'));

const rubySources = {
  generator: fs.readFileSync(path.join(ROOT, 'generate_mihomo_config.rb'), 'utf8'),
  template: fs.readFileSync(path.join(ROOT, 'config-template.yaml.erb'), 'utf8'),
  wireguard: fs.readFileSync(path.join(ROOT, 'lib/wireguard_config.rb'), 'utf8'),
  failover: fs.readFileSync(path.join(ROOT, 'lib/failover_config.rb'), 'utf8')
};
fs.writeFileSync(path.join(OUT, 'assets/pages/ruby-sources.json'), JSON.stringify(rubySources));

// Transform index.html for static subpath deployment without modifying the server version.
let indexHtml = fs.readFileSync(path.join(ROOT, 'web/index.html'), 'utf8');
indexHtml = indexHtml
  .replaceAll('href="/favicon.svg"', 'href="./favicon.svg"')
  .replaceAll('src="/theme.js"', 'src="./theme.js"')
  .replaceAll('href="/assets/', 'href="./assets/')
  .replaceAll('src="/assets/', 'src="./assets/')
  .replaceAll('url("/assets/', 'url("./assets/')
  .replaceAll("fetch('/examples/values.yaml')", "fetch('./examples/values.yaml')")
  .replace(
    '<script src="./theme.js"></script>',
    '<script>window.__MIHOMO_STATIC__ = true;</script>\n  <script src="./theme.js"></script>\n  <script defer src="./assets/pages/static-generator.js"></script>'
  );

fs.writeFileSync(path.join(OUT, 'index.html'), indexHtml);
console.log(`Built GitHub Pages static site into ${OUT}`);
