const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const Theme = require('../web/theme.js');

test('Docker image allowlist includes every public asset served by web_server.rb', () => {
  const root = path.join(__dirname, '..');
  const serverRb = fs.readFileSync(path.join(root, 'web_server.rb'), 'utf8');
  const publicBlockMatch = serverRb.match(/PUBLIC_FILES\s*=\s*\{([\s\S]*?)\}\.freeze/);
  assert.ok(publicBlockMatch, 'PUBLIC_FILES block must exist in web_server.rb');
  const publicBlock = publicBlockMatch[1];
  const dockerfile = fs.readFileSync(path.join(root, 'Dockerfile'), 'utf8');
  const dockerignore = fs.readFileSync(path.join(root, '.dockerignore'), 'utf8');

  const webMatches = [...publicBlock.matchAll(/File\.join\(WEB_ROOT,\s*'([^']+)'\)/g)].map(m => `web/${m[1]}`);
  const rootMatches = [...publicBlock.matchAll(/File\.join\(ROOT,\s*'([^']+)'\)/g)].map(m => m[1]);
  const publicFiles = [...new Set([...webMatches, ...rootMatches])];
  assert.ok(publicFiles.includes('web/theme.js'), 'web/theme.js must be served by web_server.rb');

  for (const rel of publicFiles) {
    assert.ok(dockerfile.includes(rel), `Dockerfile must COPY ${rel}`);
    assert.ok(dockerignore.includes(`!${rel}`), `.dockerignore must allow !${rel}`);
  }
});

function parsePolygon(str) {
  const match = str.match(/^polygon\((.+)\)$/);
  assert.ok(match, `expected polygon(...), got ${str.slice(0, 40)}`);
  return match[1].split(',').map(pair => {
    const [x, y] = pair.trim().split(/\s+/).map(v => parseFloat(v));
    return { x, y };
  });
}

test('30-degree blinds geometry produces uniform keyframes with off-screen connecting edges', () => {
  const W = 1280, H = 800;
  const forward = Theme.buildBlindsFrames({ width: W, height: H, originX: 1200, originY: 48, reverse: false });
  const reverse = Theme.buildBlindsFrames({ width: W, height: H, originX: 1200, originY: 48, reverse: true });

  assert.equal(forward.frames.length, Theme.DEFAULT_STEPS + 1);
  assert.equal(reverse.frames.length, Theme.DEFAULT_STEPS + 1);
  assert.ok(forward.bands >= 6);
  assert.equal(forward.bands, Math.max(6, Math.round((W * 0.5 + H * Theme.COS30) / Theme.BAND_WIDTH)));

  for (const series of [forward.frames, reverse.frames]) {
    for (const frame of series) {
      const pts = parsePolygon(frame);
      assert.equal(pts.length, forward.bands * 4);
      // Every band starts and ends on alongStart, which must lie strictly outside [0, W] x [0, H].
      for (let b = 0; b < forward.bands; b++) {
        for (const pt of [pts[b * 4], pts[b * 4 + 3]]) {
          assert.ok(pt.x < 0 || pt.y > H, `connecting vertex (${pt.x}, ${pt.y}) leaked into viewport`);
        }
      }
    }
  }

  // Forward starts at zero-width slits (a0 === a1) and ends fully expanded; reverse is the exact inverse.
  const f0 = parsePolygon(forward.frames[0]);
  assert.equal(f0[0].x, f0[3].x);
  assert.equal(f0[0].y, f0[3].y);
  const r0 = parsePolygon(reverse.frames[0]);
  assert.notEqual(r0[0].x, r0[3].x);
  const rEnd = parsePolygon(reverse.frames.at(-1));
  assert.equal(rEnd[0].x, rEnd[3].x);
  assert.equal(rEnd[0].y, rEnd[3].y);
});

test('resolveOrigin prefers element boundingRect over event coordinates and falls back to top-right', () => {
  const btn = { getBoundingClientRect: () => ({ left: 900, top: 20, width: 40, height: 40 }) };
  assert.deepEqual(Theme.resolveOrigin(btn, 1200), { originX: 920, originY: 40 });
  assert.deepEqual(Theme.resolveOrigin({ currentTarget: btn, clientX: 0, clientY: 0 }, 1200), { originX: 920, originY: 40 });
  assert.deepEqual(Theme.resolveOrigin({ left: 100, top: 50, width: 20, height: 10 }, 1200), { originX: 110, originY: 55 });
  assert.deepEqual(Theme.resolveOrigin(null, 1200), { originX: 1200, originY: 0 });
});

function createMockEnv({ reducedMotion = false, systemLight = false, supportsVT = true } = {}) {
  const classes = new Set();
  const animations = [];
  const transitions = [];
  const store = new Map();
  let systemListener = null;

  const rootEl = {
    classList: {
      add: (...names) => names.forEach(n => classes.add(n)),
      remove: (...names) => names.forEach(n => classes.delete(n)),
      toggle: (name, force) => {
        const next = force === undefined ? !classes.has(name) : Boolean(force);
        if (next) classes.add(name); else classes.delete(name);
        return next;
      },
      contains: name => classes.has(name),
    },
    animate(keyframes, options) {
      const anim = { keyframes, options, cancelled: false, cancel() { this.cancelled = true; } };
      animations.push(anim);
      return anim;
    },
  };

  const doc = {
    documentElement: rootEl,
    startViewTransition: supportsVT
      ? (cb) => {
          cb();
          let resolveReady, resolveFinished;
          const t = {
            skipped: false,
            ready: new Promise(r => { resolveReady = r; }),
            finished: new Promise(r => { resolveFinished = r; }),
            skipTransition() { this.skipped = true; resolveFinished(); },
            finishReady() { resolveReady(); },
            finishAll() { resolveFinished(); },
          };
          transitions.push(t);
          return t;
        }
      : undefined,
  };

  const win = {
    innerWidth: 1200,
    innerHeight: 800,
    matchMedia(query) {
      if (query === '(prefers-reduced-motion: reduce)') return { matches: reducedMotion };
      if (query === '(prefers-color-scheme: light)') {
        return {
          matches: systemLight,
          addEventListener(_evt, fn) { systemListener = fn; },
        };
      }
      return { matches: false };
    },
    triggerSystemChange(nextLight) {
      systemLight = nextLight;
      systemListener?.();
    },
  };

  const storage = {
    getItem: k => (store.has(k) ? store.get(k) : null),
    setItem: (k, v) => store.set(k, v),
  };

  return { doc, win, storage, classes, animations, transitions };
}

test('toggleTheme animates forward (new) on dark->light and reverse (old) on light->dark with clean rapid re-toggle', async () => {
  const env = createMockEnv();
  const applied = [];
  const ctrl = Theme.createThemeController({
    document: env.doc,
    window: env.win,
    storage: env.storage,
    duration: 1050,
    onApply: (resolved, pref) => applied.push([resolved, pref]),
  });

  assert.equal(ctrl.init(), 'dark');
  const btn = { getBoundingClientRect: () => ({ left: 1100, top: 24, width: 40, height: 40 }) };

  // 1) Dark -> Light: animates ::view-transition-new(root), not reverse.
  assert.equal(ctrl.toggleTheme(btn), 'light');
  assert.equal(env.classes.has('light'), true);
  assert.equal(env.classes.has('theme-transition-reverse'), false);
  assert.equal(env.transitions.length, 1);
  env.transitions[0].finishReady();
  await Promise.resolve();
  await Promise.resolve();
  assert.equal(env.animations.length, 1);
  assert.equal(env.animations[0].options.pseudoElement, '::view-transition-new(root)');
  assert.equal(env.animations[0].options.duration, 1050);
  assert.equal(env.animations[0].options.easing, 'linear');
  assert.equal(env.animations[0].options.fill, 'forwards');

  // 2) Rapid click back Light -> Dark while first transition is still in flight:
  // cancels previous animation/transition and starts reverse closing blinds on ::view-transition-old(root).
  assert.equal(ctrl.toggleTheme(btn), 'dark');
  assert.equal(env.animations[0].cancelled, true);
  assert.equal(env.transitions[0].skipped, true);
  assert.equal(env.classes.has('light'), false);
  assert.equal(env.classes.has('theme-transition-reverse'), true);

  env.transitions[1].finishReady();
  await Promise.resolve();
  await Promise.resolve();
  assert.equal(env.animations.length, 2);
  assert.equal(env.animations[1].options.pseudoElement, '::view-transition-old(root)');
  // First transition finishing late must NOT strip reverse class from second transition.
  assert.equal(env.classes.has('theme-transition-reverse'), true);

  env.transitions[1].finishAll();
  await Promise.resolve();
  await Promise.resolve();
  assert.equal(env.animations[1].cancelled, true, 'finished fill:forwards animation must be cancelled so clip-path does not persist onto subsequent toggles');
  assert.equal(env.classes.has('theme-transition-reverse'), false);
  assert.equal(env.classes.has('theme-switching'), false);
  assert.equal(applied.at(-1)[0], 'dark');
});

test('reduced motion, missing View Transitions API, and system preference degrade cleanly', () => {
  const reduced = createMockEnv({ reducedMotion: true });
  const c1 = Theme.createThemeController({ document: reduced.doc, window: reduced.win, storage: reduced.storage });
  c1.init();
  assert.equal(c1.toggleTheme(), 'light');
  assert.equal(reduced.transitions.length, 0);
  assert.equal(reduced.classes.has('light'), true);

  const noVT = createMockEnv({ supportsVT: false, systemLight: true });
  noVT.storage.setItem('mihomo-theme', 'system');
  const c2 = Theme.createThemeController({ document: noVT.doc, window: noVT.win, storage: noVT.storage });
  assert.equal(c2.init(), 'light');
  assert.equal(noVT.classes.has('light'), true);
  noVT.win.triggerSystemChange(false);
  assert.equal(noVT.classes.has('light'), false);
  assert.equal(c2.toggleTheme(), 'light');
  assert.equal(c2.getPreference(), 'light');
});
