// Playwright init script for run_bench.py. It runs before the page's own
// scripts and records browser-side timings in window.__bench. It changes no
// game behavior.
(() => {
  if (window.__bench) return;
  const B = window.__bench = {
    first_print_ms: null,   // first line the game printed (Lua is running)
    deps_done_ms: null,     // love.js run dependencies reached 0 (game.data mounted)
    wasm: [],               // WebAssembly.instantiate* calls: start/end ms
    raf: { start: new Float64Array(1 << 16), dur: new Float64Array(1 << 16), n: 0 },
  };
  const now = () => performance.now();

  // Time wasm compilation and instantiation.
  for (const name of ["instantiate", "instantiateStreaming"]) {
    const raw = WebAssembly[name];
    if (!raw) continue;
    WebAssembly[name] = function (...args) {
      const rec = { fn: name, start_ms: now(), end_ms: null };
      B.wasm.push(rec);
      return raw.apply(this, args).then(r => { rec.end_ms = now(); return r; });
    };
  }

  // requestAnimationFrame callback start and duration. love.js runs one game
  // frame per callback, so this is the browser-side view of frame time.
  const rawRaf = window.requestAnimationFrame.bind(window);
  window.requestAnimationFrame = function (cb) {
    return rawRaf(function (ts) {
      const s = now();
      try { return cb(ts); } finally {
        const R = B.raf, i = R.n & 0xffff;
        R.start[i] = s; R.dur[i] = now() - s; R.n++;
      }
    });
  };
  // Return rAF records between two times (ms since navigation).
  B.rafWindow = (t0, t1) => {
    const R = B.raf, out = { start: [], dur: [] };
    for (let k = Math.max(0, R.n - 65536); k < R.n; k++) {
      const i = k & 0xffff;
      if (R.start[i] >= t0 && R.start[i] < t1) { out.start.push(R.start[i]); out.dur.push(R.dur[i]); }
    }
    return out;
  };

  // Catch the page's `var Module = {...}` to time the first print and the
  // moment all run dependencies are loaded.
  let mod;
  Object.defineProperty(window, "Module", {
    configurable: true,
    get() { return mod; },
    set(m) {
      mod = m;
      if (!m || typeof m !== "object") return;
      const print = m.print;
      if (typeof print === "function") {
        m.print = function (t) { if (B.first_print_ms === null) B.first_print_ms = now(); return print.apply(this, arguments); };
      }
      const mon = m.monitorRunDependencies;
      if (typeof mon === "function") {
        m.monitorRunDependencies = function (left) { if (left === 0) B.deps_done_ms = now(); return mon.apply(this, arguments); };
      }
    },
  });
})();
