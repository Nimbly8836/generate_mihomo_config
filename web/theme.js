// Reusable 30-degree diagonal venetian-blinds Wave View Transition theme controller.
// Works in both browser (<script src="/theme.js">) and Node CommonJS tests.
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.ThemeController = factory();
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  const COS30 = Math.cos(Math.PI / 6);
  const SIN30 = 0.5;
  const BAND_WIDTH = 110;
  const DEFAULT_DURATION = 1050;
  const DEFAULT_STEPS = 28;
  const VALID_PREFERENCES = new Set(['light', 'dark', 'system']);

  function clamp(value, min, max) {
    return Math.min(max, Math.max(min, value));
  }

  function easeOutCubic(u) {
    return 1 - Math.pow(1 - u, 3);
  }

  function resolveOrigin(trigger, width) {
    let rect = null;
    if (trigger) {
      if (typeof trigger.getBoundingClientRect === 'function') {
        rect = trigger.getBoundingClientRect();
      } else if (typeof trigger.left === 'number' && typeof trigger.top === 'number' && typeof trigger.width === 'number') {
        rect = trigger;
      } else if (trigger.currentTarget && typeof trigger.currentTarget.getBoundingClientRect === 'function') {
        rect = trigger.currentTarget.getBoundingClientRect();
      } else if (trigger.target && typeof trigger.target.getBoundingClientRect === 'function') {
        rect = trigger.target.getBoundingClientRect();
      }
    }
    if (rect && (rect.width > 0 || rect.height > 0)) {
      return {
        originX: rect.left + rect.width / 2,
        originY: rect.top + rect.height / 2,
      };
    }
    return { originX: width, originY: 0 };
  }

  function buildBlindsFrames({ width, height, originX, originY, steps = DEFAULT_STEPS, reverse = false }) {
    const W = Math.max(1, Number(width) || 1);
    const H = Math.max(1, Number(height) || 1);
    const acrossSpan = W * SIN30 + H * COS30;
    const alongStart = -H * SIN30 - 2;
    const alongEnd = W * COS30 + 2;
    const bands = Math.max(6, Math.round(acrossSpan / BAND_WIDTH));
    const pitch = acrossSpan / bands;
    const originAcross = originX * SIN30 + originY * COS30;
    const originBand = clamp(Math.floor(originAcross / pitch), 0, bands - 1);
    const stagger = 0.5 / Math.max(originBand, bands - 1 - originBand, 1);

    const frames = [];
    for (let i = 0; i <= steps; i++) {
      const t = i / steps;
      const points = [];
      for (let b = 0; b < bands; b++) {
        const local = clamp((t - Math.abs(b - originBand) * stagger) * 2, 0, 1);
        const eased = easeOutCubic(local);
        const factor = reverse ? 1 - eased : eased;
        const centre = (b + 0.5) * pitch;
        const half = (pitch / 2 + 1) * factor;
        const a0 = centre - half;
        const a1 = centre + half;
        // Order: (centre-half, alongStart) -> alongEnd -> (centre+half, alongEnd) -> alongStart.
        // Connecting edges between adjacent bands lie strictly on alongStart (off-screen).
        const corners = [
          [a0, alongStart],
          [a0, alongEnd],
          [a1, alongEnd],
          [a1, alongStart],
        ];
        for (let c = 0; c < 4; c++) {
          const across = corners[c][0];
          const along = corners[c][1];
          const x = across * SIN30 + along * COS30;
          const y = across * COS30 - along * SIN30;
          points.push(`${x.toFixed(1)}px ${y.toFixed(1)}px`);
        }
      }
      frames.push(`polygon(${points.join(', ')})`);
    }
    return { frames, bands, pitch, originBand, stagger, acrossSpan, alongStart, alongEnd };
  }

  function createThemeController(options = {}) {
    const storageKey = options.storageKey || 'mihomo-theme';
    const defaultPreference = VALID_PREFERENCES.has(options.defaultPreference) ? options.defaultPreference : 'dark';
    const duration = Number(options.duration) > 0 ? Number(options.duration) : DEFAULT_DURATION;
    const steps = Number(options.steps) >= 4 ? Number(options.steps) : DEFAULT_STEPS;
    const onApply = typeof options.onApply === 'function' ? options.onApply : () => {};
    const doc = options.document || (typeof document !== 'undefined' ? document : null);
    const win = options.window || (typeof window !== 'undefined' ? window : null);
    const storage = options.storage || (typeof localStorage !== 'undefined' ? localStorage : null);

    let preference = defaultPreference;
    let activeTransition = null;
    let activeAnimation = null;
    let runId = 0;

    function systemPrefersLight() {
      return Boolean(win && typeof win.matchMedia === 'function' && win.matchMedia('(prefers-color-scheme: light)').matches);
    }

    function prefersReducedMotion() {
      return Boolean(win && typeof win.matchMedia === 'function' && win.matchMedia('(prefers-reduced-motion: reduce)').matches);
    }

    function resolveTheme(pref) {
      if (pref === 'system') return systemPrefersLight() ? 'light' : 'dark';
      return pref === 'light' ? 'light' : 'dark';
    }

    function readSavedPreference() {
      try {
        const saved = storage && typeof storage.getItem === 'function' ? storage.getItem(storageKey) : null;
        return VALID_PREFERENCES.has(saved) ? saved : defaultPreference;
      } catch {
        return defaultPreference;
      }
    }

    function persistPreference(pref) {
      try {
        if (storage && typeof storage.setItem === 'function') storage.setItem(storageKey, pref);
      } catch { /* Ignore storage restrictions. */ }
    }

    function applyDomTheme(resolved) {
      const isLight = resolved === 'light';
      if (doc && doc.documentElement && doc.documentElement.classList) {
        doc.documentElement.classList.toggle('light', isLight);
      }
      onApply(resolved, preference);
    }

    function init() {
      preference = readSavedPreference();
      applyDomTheme(resolveTheme(preference));
      if (win && typeof win.matchMedia === 'function') {
        const media = win.matchMedia('(prefers-color-scheme: light)');
        const onSystemChange = () => {
          if (preference === 'system') applyDomTheme(resolveTheme('system'));
        };
        if (media && typeof media.addEventListener === 'function') media.addEventListener('change', onSystemChange);
      }
      return resolveTheme(preference);
    }

    function setTheme(nextPreference, trigger) {
      const normalized = VALID_PREFERENCES.has(nextPreference) ? nextPreference : defaultPreference;
      const prevResolved = resolveTheme(preference);
      const nextResolved = resolveTheme(normalized);
      preference = normalized;
      persistPreference(preference);

      const rootEl = doc && doc.documentElement;
      const canAnimate = Boolean(
        prevResolved !== nextResolved &&
        doc &&
        typeof doc.startViewTransition === 'function' &&
        rootEl &&
        typeof rootEl.animate === 'function' &&
        !prefersReducedMotion()
      );

      if (!canAnimate) {
        if (activeAnimation && typeof activeAnimation.cancel === 'function') activeAnimation.cancel();
        if (activeTransition && typeof activeTransition.skipTransition === 'function') activeTransition.skipTransition();
        activeAnimation = null;
        activeTransition = null;
        if (rootEl && rootEl.classList) {
          rootEl.classList.remove('theme-switching', 'theme-transition-reverse');
        }
        applyDomTheme(nextResolved);
        return nextResolved;
      }

      // Cleanly cancel any in-flight or leftover transition animations so nothing persists onto future transitions.
      const currentRun = ++runId;
      if (activeAnimation && typeof activeAnimation.cancel === 'function') {
        try { activeAnimation.cancel(); } catch { /* Ignore */ }
      }
      if (doc && typeof doc.getAnimations === 'function') {
        for (const anim of doc.getAnimations()) {
          const targetPseudo = anim && anim.effect && anim.effect.pseudoElement;
          if (targetPseudo === '::view-transition-old(root)' || targetPseudo === '::view-transition-new(root)') {
            try { anim.cancel(); } catch { /* Ignore */ }
          }
        }
      }
      if (activeTransition && typeof activeTransition.skipTransition === 'function') {
        try { activeTransition.skipTransition(); } catch { /* Ignore */ }
      }
      activeAnimation = null;
      activeTransition = null;

      const width = (win && win.innerWidth) || (rootEl && rootEl.clientWidth) || 0;
      const height = (win && win.innerHeight) || (rootEl && rootEl.clientHeight) || 0;
      if (width <= 0 || height <= 0) {
        applyDomTheme(nextResolved);
        return nextResolved;
      }

      const { originX, originY } = resolveOrigin(trigger, width);
      // Dark -> Light opens new light blinds outward from slat centerlines;
      // Light -> Dark closes old light blinds inward back to slat centerlines (true venetian-blind open/close).
      const reverse = nextResolved === 'dark';
      const { frames } = buildBlindsFrames({ width, height, originX, originY, steps, reverse });
      const pseudoElement = reverse ? '::view-transition-old(root)' : '::view-transition-new(root)';

      if (rootEl.classList) {
        rootEl.classList.add('theme-switching');
        rootEl.classList.toggle('theme-transition-reverse', reverse);
      }

      let transition;
      try {
        transition = doc.startViewTransition(() => {
          applyDomTheme(nextResolved);
        });
      } catch {
        if (rootEl.classList) rootEl.classList.remove('theme-switching', 'theme-transition-reverse');
        applyDomTheme(nextResolved);
        return nextResolved;
      }
      activeTransition = transition;

      Promise.resolve(transition.ready)
        .then(() => {
          if (currentRun !== runId) return;
          if (rootEl.classList) rootEl.classList.remove('theme-switching');
          activeAnimation = rootEl.animate(
            { clipPath: frames },
            { duration, easing: 'linear', fill: 'forwards', pseudoElement }
          );
        })
        .catch(() => { /* Aborted/skipped transition; handled in finished cleanup. */ });

      Promise.resolve(transition.finished)
        .catch(() => { /* Ignore AbortError on rapid re-toggle. */ })
        .finally(() => {
          if (currentRun !== runId) return;
          // Critical: cancel the fill:forwards animation once the transition finishes,
          // otherwise Chromium keeps the stale clip-path on ::view-transition-old/new(root)
          // and breaks subsequent theme toggles.
          if (activeAnimation && typeof activeAnimation.cancel === 'function') {
            try { activeAnimation.cancel(); } catch { /* Ignore */ }
          }
          activeAnimation = null;
          activeTransition = null;
          if (rootEl.classList) rootEl.classList.remove('theme-switching', 'theme-transition-reverse');
        });

      return nextResolved;
    }

    function toggleTheme(eventOrRect) {
      const current = resolveTheme(preference);
      return setTheme(current === 'light' ? 'dark' : 'light', eventOrRect);
    }

    return {
      init,
      setTheme,
      toggleTheme,
      getPreference: () => preference,
      getResolvedTheme: () => resolveTheme(preference),
    };
  }

  return {
    COS30,
    SIN30,
    BAND_WIDTH,
    DEFAULT_DURATION,
    DEFAULT_STEPS,
    easeOutCubic,
    resolveOrigin,
    buildBlindsFrames,
    createThemeController,
  };
});
