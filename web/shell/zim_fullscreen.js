// Full screen. Two modes, picked once at load:
// - "api": the Fullscreen API, standard or webkit-prefixed (desktop browsers,
//   Android, iPad Safari, Kiwix for macOS). The button enters and leaves full
//   screen. If the browser refuses at run time, the page switches to "scroll".
// - "scroll": no usable API. Safari on iPhone allows full screen only for
//   <video>, and Kiwix for iPhone/iPad turns element full screen off in its
//   web view. A strip above the game lets a swipe scroll the page, which makes
//   Safari collapse its bars and Kiwix hide its bars ("immersive reading", sent
//   from Kiwix's injected onscroll once the page scrolls past 50 px). The button
//   (and a tap on the strip) scrolls to the game and back. In Kiwix it also
//   sends "down"/"up" to Kiwix's scrollHandler, the same message the scroll sends.
// An installed home-screen app already has the whole screen, so no button there.
// The button and strip stop their pointer, mouse, and touch events from
// bubbling, so the game never sees them. The audio unlock listens on window in
// the capture phase, so a tap on either still unlocks audio.
(function () {
  var btn = document.getElementById("fsbtn");
  var hint = document.getElementById("fshint");
  var strip = document.getElementById("fsstrip");
  var root = document.documentElement;
  var STRIP_H = 64;  // > 50 px, the scroll Kiwix waits for before it hides its bars
  var ICON_ENTER = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 9V4h5M15 4h5v5M20 15v5h-5M9 20H4v-5"/></svg>';
  var ICON_EXIT = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M9 4v5H4M20 9h-5V4M15 20v-5h5M4 15h5v5"/></svg>';
  function mq(q) { return !!(window.matchMedia && window.matchMedia(q).matches); }
  var installed = navigator.standalone === true || mq("(display-mode: standalone)") || mq("(display-mode: fullscreen)");

  var std = typeof root.requestFullscreen === "function";
  var wk = !std && typeof root.webkitRequestFullscreen === "function";
  var allowed = std ? document.fullscreenEnabled !== false : wk ? document.webkitFullscreenEnabled !== false : false;
  function kiwixBars() {
    try { return window.webkit.messageHandlers.scrollHandler || null; } catch (e) { return null; }
  }
  var mode = (std || wk) && allowed ? "api" : "scroll";
  var gameH = 0, hintTimer = 0, hintShown = false, ownFs = false;
  // For tests: the mode, and the messages sent to Kiwix.
  var state = window.fullscreenState = { mode: installed ? "installed" : mode, kiwixSent: [] };

  function fsElement() { return document.fullscreenElement || document.webkitFullscreenElement || null; }
  function scrolled() { return mode === "scroll" && window.scrollY >= STRIP_H - 2; }
  function showHint(text, ms) {
    hint.textContent = text;
    hint.hidden = false;
    clearTimeout(hintTimer);
    hintTimer = setTimeout(function () { hint.hidden = true; }, ms);
  }
  function update() {
    var on = mode === "api" ? !!fsElement() : scrolled();
    var html = on ? ICON_EXIT : ICON_ENTER;
    if (btn.innerHTML !== html) btn.innerHTML = html;
    btn.title = on ? "Exit full screen" : "Full screen";
    btn.setAttribute("aria-label", btn.title);
  }
  // Size the game to the window height. love.js reads the canvas's CSS size on
  // the window's resize event, so send one when the size changes outside a
  // resize event (iOS bars collapsing on scroll, switching modes).
  function fit() {
    if (mode !== "scroll" || installed) return false;
    var h = Math.round(window.innerHeight);
    if (h === gameH) return false;
    gameH = h;
    root.style.setProperty("--game-h", h + "px");
    return true;
  }
  function kick() { requestAnimationFrame(function () { window.dispatchEvent(new Event("resize")); }); }
  function kiwixSay(dir) {
    var h = kiwixBars();
    if (!h) return;
    try { h.postMessage(dir); state.kiwixSent.push(dir); } catch (e) { console.warn("kiwix scrollHandler", e); }
  }
  function enableScroll() {
    mode = state.mode = "scroll";
    root.style.setProperty("--strip-h", STRIP_H + "px");
    fit();
    root.classList.add("fs-scroll");
  }
  function scrollToggle() {
    if (scrolled()) {
      window.scrollTo(0, 0);
      kiwixSay("up");
    } else {
      window.scrollTo(0, STRIP_H);
      kiwixSay("down");
      if (!hintShown && !kiwixBars() && navigator.standalone === false) {
        hintShown = true;
        showHint("For the whole screen, tap Share, then Add to Home Screen.", 6000);
      }
    }
    update();
  }
  function refused(e) {
    console.warn("fullscreen refused:", e && (e.message || e.type || e));
    ownFs = false;
    if (mode !== "api") return;
    enableScroll();
    kick();
    showHint("Full screen is not allowed here. Swipe up on the bar above the game instead.", 5000);
    update();
  }
  function toggle() {
    if (mode === "scroll") return scrollToggle();
    try {
      var p;
      if (fsElement()) p = document.exitFullscreen ? document.exitFullscreen() : document.webkitExitFullscreen();
      else {
        ownFs = true;
        p = std ? root.requestFullscreen({ navigationUI: "hide" }) : root.webkitRequestFullscreen();
      }
      if (p && typeof p.then === "function") p.then(null, refused);
    } catch (e) { refused(e); }
  }
  // love.js (SDL) also listens for fullscreenchange on document. When it sees
  // full screen it did not ask for, it marks its window full screen and then
  // ignores window resizes, so the game kept its old size after the browser
  // grew the page. For full screen that this button starts, stop the event
  // before it reaches document (this listener is on window, capture phase):
  // SDL keeps treating the page as a resizable window and follows its size.
  // Full screen that the game itself asks for still reaches SDL.
  function changed(e) {
    if (ownFs) {
      e.stopImmediatePropagation();
      if (!fsElement()) setTimeout(function () { if (!fsElement()) ownFs = false; }, 0);
    }
    update();
    kick();
  }
  function isolate(el) {
    ["pointerdown", "pointerup", "pointercancel", "mousedown", "mouseup", "touchstart", "touchend", "touchcancel",
     "click", "dblclick", "contextmenu", "wheel"].forEach(function (ev) {
      el.addEventListener(ev, function (e) {
        e.stopPropagation();
        if (ev === "contextmenu" || ev === "dblclick") e.preventDefault();
      }, { passive: ev !== "contextmenu" && ev !== "dblclick" });
    });
  }

  // Registered now, before love.js adds its own resize listener, so the new
  // CSS size is in place when love.js reads it.
  window.addEventListener("resize", function () { fit(); update(); });
  if (installed) return;
  ["fullscreenchange", "webkitfullscreenchange"].forEach(function (ev) { window.addEventListener(ev, changed, true); });
  ["fullscreenerror", "webkitfullscreenerror"].forEach(function (ev) { document.addEventListener(ev, refused); });
  window.addEventListener("scroll", function () { if (fit()) kick(); update(); }, { passive: true });
  if (window.visualViewport) window.visualViewport.addEventListener("resize", function () { if (fit()) kick(); });
  // In scroll mode the mouse wheel over the game must not scroll the page.
  document.getElementById("canvas").addEventListener("wheel", function (e) {
    if (mode === "scroll") e.preventDefault();
  }, { passive: false });
  isolate(btn);
  isolate(strip);
  btn.addEventListener("click", function () { btn.blur(); toggle(); });
  strip.addEventListener("click", function () { if (mode === "scroll" && !scrolled()) scrollToggle(); });
  if (mode === "scroll") enableScroll();
  update();
  btn.hidden = false;
})();
