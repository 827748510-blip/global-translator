#!/usr/bin/env node
"use strict";

const fs = require("fs");
const path = require("path");

function assert(condition, label) {
  if (!condition) throw new Error(label);
}

function assertEqual(actual, expected, label) {
  if (actual !== expected) {
    throw new Error(label + ": expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual));
  }
}

const dir = __dirname;
const popupJs = fs.readFileSync(path.join(dir, "popup.js"), "utf8");
const popupHtml = fs.readFileSync(path.join(dir, "popup.html"), "utf8");
const videoJs = fs.readFileSync(path.join(dir, "video-translate.js"), "utf8");
const youtubeJs = fs.readFileSync(path.join(dir, "youtube-captions.js"), "utf8");
const youtubePage = fs.readFileSync(path.join(dir, "youtube-captions-page.js"), "utf8");
const manifest = fs.readFileSync(path.join(dir, "manifest.json"), "utf8");
const background = fs.readFileSync(path.join(dir, "background.js"), "utf8");
const content = fs.readFileSync(path.join(dir, "content.js"), "utf8");
const cuesSource = fs.readFileSync(path.join(dir, "subtitle-cues.js"), "utf8");
const asrJs = fs.readFileSync(path.join(dir, "video-asr.js"), "utf8");
assert(asrJs.indexOf("getUserMedia") === -1, "asr helper no getUserMedia");
assert(asrJs.indexOf("shouldRequest") !== -1, "asr helper gates on captions");
assert(asrJs.indexOf("mapNewCues") !== -1, "asr helper maps live cues");

assert(popupHtml.indexOf("视频") !== -1, "popup shows 视频翻译");
assert(popupHtml.indexOf("id=\"videoTranslateToggle\"") !== -1, "popup provides direct video translate toggle");
assert(popupHtml.indexOf("SRT/VTT") !== -1, "popup offers sidecar picker");
assert(popupJs.indexOf("videoTranslateEnabled: false") !== -1, "storage default is off");
assert(popupJs.indexOf("response.videoTranslateEnabled === true") !== -1, "desktop ping is source of truth");
assert(videoJs.indexOf("videoTranslateEnabled: false") !== -1, "content default is off");
assert(videoJs.indexOf("videoTranslateEnabled === true") !== -1, "content only starts when true");
assert(background.indexOf("payload.videoTranslateEnabled === true") !== -1, "health forwards desktop toggle");
assert(background.indexOf("set-video-translate") !== -1, "background relays video translate toggle");

assert(content.indexOf("ytp-caption-segment") !== -1, "page translate skips youtube caption DOM");
assert(cuesSource.indexOf("翻译服务不可用") !== -1, "service failure copy");
assert(cuesSource.indexOf("未检测到外语内容") !== -1, "no-foreign copy");
assert(cuesSource.indexOf("mutedForAsr") !== -1, "muted video ASR hint copy");
assert(videoJs.indexOf("volumechange") !== -1, "video listens to volumechange for ASR");
assert(popupJs.indexOf("读取本地字幕文件失败") !== -1, "popup file read error copy");
assert(popupJs.indexOf("未检测到外语内容") !== -1, "popup no-foreign copy");
assert(videoJs.indexOf("overlayState") !== -1, "content uses overlay state");

assert(videoJs.indexOf("getUserMedia") === -1, "no getUserMedia");
assert(videoJs.indexOf("mediaDevices") === -1, "no mediaDevices");
assert(videoJs.indexOf("SpeechRecognition") === -1, "no speech recognition");
assert(videoJs.toLowerCase().indexOf("whisper") === -1, "no whisper");
assert(videoJs.indexOf("captureStream") === -1, "no captureStream");
assert(videoJs.indexOf(".pause(") === -1, "never pause playback");
assert(videoJs.indexOf(".play(") === -1, "never play/stop playback");
assert(videoJs.indexOf("type: \"translate\"") !== -1, "reuses existing translate bridge");
assert(popupHtml.indexOf("YouTube 请先开启播放器原生字幕") !== -1, "popup youtube range");
assert(videoJs.indexOf("GlobalTranslatorYouTubeCaptions") !== -1, "content uses youtube helper");
assert(videoJs.indexOf("noYouTubeCaptions") !== -1, "youtube empty copy wired");
assert(videoJs.indexOf("data-gt-video-translate") !== -1, "overlay host marker");
assert(videoJs.indexOf("#movie_player") === -1, "overlay not mounted inside youtube player");
assert(videoJs.indexOf("html5-main-video") !== -1, "prefers youtube main video");
assert(videoJs.indexOf("overlayParentNode") !== -1, "uses document/fullscreen overlay parent");
assert(videoJs.indexOf("syncFromDom") !== -1, "overlay path refreshes youtube live cues");
assert(videoJs.indexOf("data-gt-vt") !== -1, "inspectable overlay debug bits");
assert(videoJs.indexOf("lane: \"video\"") !== -1, "video cues use video bridge lane");
assert(videoJs.indexOf("all:initial") === -1, "overlay does not reset position via all:initial");
assert(videoJs.indexOf("gtVtDebug") !== -1, "gated console debug flag");
assert(videoJs.indexOf("html5-main-video, video") === -1, "video translate no comma selector");
assert(youtubePage.indexOf("post(\"live\"") !== -1, "page world live caption feed");
assert(youtubeJs.indexOf("getUserMedia") === -1, "youtube helper no getUserMedia");
assert(youtubePage.indexOf("getUserMedia") === -1, "youtube page no getUserMedia");
assert(youtubeJs.toLowerCase().indexOf("whisper") === -1, "no whisper in youtube helper");
assert(youtubePage.indexOf("setOption") === -1, "never enable captions via player");
assert(youtubePage.indexOf("loadModule") === -1, "never load caption module");
assert(background.indexOf("ENDPOINT + \"/translate\"") !== -1, "backend translate path unchanged");
assert(background.indexOf("ENDPOINT + \"/video-asr\"") !== -1, "background polls video-asr");
assert(background.indexOf("message.type === \"video-asr\"") !== -1, "video-asr message");
assert(background.indexOf("enqueueBridgeFetch(() =>\n      fetch(ENDPOINT + \"/video-asr\"") === -1, "video-asr is not queued behind translate");
assert(videoJs.indexOf("type: \"video-asr\"") !== -1, "content requests desktop asr");
assert(videoJs.indexOf("captionCues") !== -1, "caption path stays separate from asr");
assert(videoJs.indexOf("GlobalTranslatorVideoASR") !== -1, "content uses asr helper");
assert(videoJs.indexOf("asrStatus") !== -1, "overlay receives asr status");
assert(manifest.indexOf("video-asr.js") !== -1, "manifest loads asr helper");
assert(manifest.indexOf("microphone") === -1, "no microphone permission");

assert(manifest.indexOf("\"version\": \"1.1.0\"") !== -1, "manifest version");
assert(background.indexOf("importScripts(\"bridge-queue.js\")") !== -1, "background loads bridge queue");
assert(background.indexOf("message.lane === \"video\"") !== -1, "background honors video lane");
assert(background.indexOf("message.type === \"ping\"") !== -1, "background health ping");
assert(background.indexOf("enqueueBridgeFetch(() =>\n      fetch(ENDPOINT + \"/health\"") === -1, "health ping is not queued behind translate");
assert(videoJs.indexOf("desktopVideoPrefFromPing") !== -1, "content uses ping decision helper");
assert(videoJs.indexOf("applyDesktopVideoPref") !== -1, "content applies desktop pref immediately");
assert(videoJs.indexOf("if (!enabled) start()") !== -1, "repeated health true does not restart probe");
assert(videoJs.indexOf("CUE_WAIT_MS") !== -1, "foreign cue wait timeout");
assert(videoJs.indexOf("waitTimedOut") !== -1, "overlay gets wait timeout");
assert(cuesSource.indexOf("desktopVideoPrefFromPing") !== -1, "ping helper is shared");
assert(youtubeJs.indexOf("\"skip\"") !== -1, "debug bits can skip chinese cues");
assert(youtubePage.indexOf("data-gt-ytcap") !== -1, "page script marks injection");
assert(manifest.indexOf("subtitle-cues.js") !== -1, "manifest loads cue helper");
assert(manifest.indexOf("youtube-captions.js") !== -1, "manifest loads youtube helper");
assert(manifest.indexOf("youtube-captions-page.js") !== -1, "manifest loads youtube page observer");
assert(manifest.indexOf("\"world\": \"MAIN\"") !== -1, "youtube observer is page world");
assert(manifest.indexOf("document_start") !== -1, "youtube observer starts before player fetch");
assert(manifest.indexOf("video-translate.js") !== -1, "manifest loads video script");
assert(manifest.indexOf("tabCapture") === -1, "no tabCapture permission");
assert(manifest.indexOf("desktopCapture") === -1, "no desktopCapture");

const visual = fs.readFileSync(path.join(dir, "../Sources/GlobalTranslatorCapture/WindowVisualUpdates.swift"), "utf8");
assert(visual.indexOf("configuration.capturesAudio = false") !== -1, "vision stream stays silent");
assert(visual.indexOf("capturesAudio = true") === -1, "visual path does not enable capturesAudio");
const audio = fs.readFileSync(path.join(dir, "../Sources/GlobalTranslatorCapture/SystemAudioCapture.swift"), "utf8");
assert(audio.indexOf("capturesAudio = true") !== -1, "independent audio module captures audio");
assert(audio.indexOf("captureMicrophone = false") !== -1, "microphone stays off");
assert(audio.indexOf("type: .audio") !== -1, "subscribes to audio output");
assert(audio.indexOf(".microphone") === -1, "does not subscribe to microphone output");
assert(audio.indexOf("getUserMedia") === -1, "native audio module has no getUserMedia");
const asrController = fs.readFileSync(path.join(dir, "../Sources/GlobalTranslatorCapture/VideoAudioASRController.swift"), "utf8");
assert(asrController.indexOf("enabled && needed") !== -1, "asr requires toggle and missing captions");
assert(asrController.indexOf("OSAllocatedUnfairLock") !== -1, "asr uses unfair lock not NSLock in async paths");
assert(asrController.indexOf("NSLock()") === -1, "asr does not construct NSLock");
assert(asrController.indexOf(".lock()") === -1, "asr does not call lock()");
assert(asrController.indexOf(".unlock()") === -1, "asr does not call unlock()");
assert(asrController.indexOf("VideoASRMessages.denied") !== -1, "denied has overlay copy");
const whisper = fs.readFileSync(path.join(dir, "../Sources/GlobalTranslatorCapture/WhisperCppTranscriber.swift"), "utf8");
assert(whisper.indexOf("https://") === -1, "whisper runner is local");
assert(whisper.indexOf("api.deepseek.com") === -1, "no cloud asr");

const settings = fs.readFileSync(path.join(dir, "../Sources/GlobalTranslatorUI/SettingsSections.swift"), "utf8");
assert(settings.indexOf("\"划词翻译\"") !== -1, "settings has 划词翻译");
assert(settings.indexOf("\"视频翻译\"") !== -1, "settings has 视频翻译");
assert(settings.indexOf("\"划词翻译\"") < settings.indexOf("\"视频翻译\""), "video toggle after selection");

const cues = require("./subtitle-cues");
assertEqual(cues.parseSidecar(fs.readFileSync(path.join(dir, "fixtures/sample.en.srt"), "utf8"), "sample.en.srt")[0].text,
  "Hello, this is an English subtitle.", "fixture srt");
assertEqual(cues.parseSidecar(fs.readFileSync(path.join(dir, "fixtures/sample.en.vtt"), "utf8"), "sample.en.vtt").length,
  3, "fixture vtt count");
const nativeLike = [
  { start: 1.0, end: 2.5, text: "Hello from the track" },
  { start: 2.5, end: 4.0, text: "Second cue" }
];
assertEqual(cues.activeCue(nativeLike, 1.0).text, "Hello from the track", "overlay timing start");
assertEqual(cues.activeCue(nativeLike, 2.499).text, "Hello from the track", "overlay timing before switch");
assertEqual(cues.activeCue(nativeLike, 2.5).text, "Second cue", "overlay timing switch");
assertEqual(cues.activeCue(nativeLike, 4.0), null, "overlay timing end exclusive");

const mid = cues.overlayState({
  enabled: true,
  cues: nativeLike,
  time: 1.2,
  translations: { "Hello from the track": "来自轨道的问候" }
});
assertEqual(mid.cueText, "来自轨道的问候", "translated overlay text");
assertEqual(mid.message, "", "no failure message when translated");

const docs = fs.readFileSync(path.join(dir, "../docs/video-translate.md"), "utf8");
assert(docs.indexOf("Ks-_Mh1QhMc") !== -1, "docs keep TED english fixture");
assert(docs.indexOf("iJ53c1zKgr8") !== -1, "docs still list corridor video");
assert(docs.indexOf("英语>>中文") !== -1, "docs distinguish youtube UI machine translation");
assert(docs.indexOf("English (auto-generated)") !== -1, "corridor live path is auto english");
assert(docs.indexOf("走廊片中文轨") === -1, "docs no longer treat corridor as native zh track");
assert(docs.indexOf("不要用走廊片当 skip") !== -1, "docs say skip is not the corridor fixture");
assert(docs.indexOf("Phase B2") !== -1, "docs cover B2");
assert(docs.indexOf("Whisper.cpp") !== -1, "docs mention local whisper");
assert(docs.indexOf("GLOBAL_TRANSLATOR_WHISPER_BIN") !== -1, "docs mention whisper env");
assert(docs.indexOf("getUserMedia") !== -1, "docs ban getUserMedia");
assert(docs.indexOf("WindowVisualUpdates") !== -1, "docs name visual path");
const youtubeCaptionsTest = fs.readFileSync(path.join(dir, "youtube-captions.test.js"), "utf8");
assert(youtubeCaptionsTest.indexOf("Do not treat YouTube iJ53c1zKgr8") !== -1, "unit skip fixture is not the corridor watch page");

// =========================================================================
// Real runtime VM + Mock DOM tests for video-translate.js (P1/P2/P3)
// =========================================================================
const vm = require("node:vm");
const nodeAssert = require("node:assert/strict");
const asrHelper = require("./video-asr");

function createMockElement(tagName) {
  const attrs = new Map();
  const listeners = new Map();
  const children = [];
  const styleProps = new Map();
  const classSet = new Set();
  const el = {
    tagName: String(tagName || "DIV").toUpperCase(),
    localName: String(tagName || "div").toLowerCase(),
    nodeType: 1,
    isConnected: false,
    parentNode: null,
    children,
    get childElementCount() { return children.length; },
    textContent: "",
    type: "",
    accept: "",
    files: [],
    value: "",
    className: "",
    _shadow: null,
    classList: {
      add(c) { classSet.add(c); },
      remove(c) { classSet.delete(c); },
      contains(c) { return classSet.has(c); }
    },
    style: {
      display: "",
      cssText: "",
      setProperty(k, v) { styleProps.set(k, v); if (k === "display") this.display = v; },
      getPropertyValue(k) { return styleProps.get(k) || ""; }
    },
    setAttribute(k, v) { attrs.set(k, String(v)); },
    getAttribute(k) { return attrs.has(k) ? attrs.get(k) : null; },
    hasAttribute(k) { return attrs.has(k); },
    removeAttribute(k) { attrs.delete(k); },
    attachShadow() {
      const root = createMockElement("shadow-root");
      root.isConnected = true;
      el._shadow = root;
      return root;
    },
    appendChild(child) {
      child.parentNode = el;
      child.isConnected = true;
      children.push(child);
      return child;
    },
    removeChild(child) {
      const idx = children.indexOf(child);
      if (idx >= 0) children.splice(idx, 1);
      child.parentNode = null;
      child.isConnected = false;
      return child;
    },
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    removeEventListener(type, fn) {
      const list = listeners.get(type) || [];
      const idx = list.indexOf(fn);
      if (idx >= 0) list.splice(idx, 1);
    },
    dispatchEvent(type, ev = {}) {
      const list = (listeners.get(type) || []).slice();
      ev.target = ev.target || el;
      ev.type = type;
      ev.stopPropagation = ev.stopPropagation || (() => {});
      ev.preventDefault = ev.preventDefault || (() => {});
      for (const fn of list) fn(ev);
    },
    querySelectorAll(sel) {
      if (sel === "track") return el._trackElements || [];
      return [];
    },
    click() {
      el.dispatchEvent("click", {});
    }
  };
  return el;
}

function createVideoRuntimeHarness(options = {}) {
  const docListeners = new Map();
  const winListeners = new Map();
  let runtimeMessageListener = null;
  let storageChangeListener = null;
  const sentMessages = [];
  const body = createMockElement("body");
  body.isConnected = true;
  const documentElement = createMockElement("html");
  documentElement.isConnected = true;

  const video = createMockElement("video");
  video.isConnected = true;
  video.currentTime = options.initialTime || 1.5;
  video.paused = options.paused === true;
  video.ended = false;
  video.muted = options.muted === true;
  video.volume = options.volume !== undefined ? options.volume : 1;
  video.textTracks = options.textTracks || [];
  video._trackElements = options.trackElements || [];
  video.getBoundingClientRect = () => ({ left: 0, top: 0, right: 800, bottom: 450, width: 800, height: 450 });

  let visibilityState = "visible";
  const youtubeOnChangeRef = { fn: null };
  let ytCues = options.initialYtCues || [];
  const isYoutube = options.youtube === true;
  const ytChromeBottom = options.ytChromeBottom || null;

  const ytMock = {
    YOUTUBE_PROBE_MS: options.youtubeProbeMs || 8000,
    MESSAGES: { noYouTubeCaptions: "未检测到外语字幕（请先打开 YouTube 字幕）" },
    isActivePage() { return isYoutube; },
    start(onChange) { youtubeOnChangeRef.fn = onChange; },
    stop() { youtubeOnChangeRef.fn = null; },
    cuesFor() { return ytCues; },
    syncFromDom() {},
    overlayParentNode() { return body; },
    pageWorldAlive() { return true; },
    collectDomCaptionText() { return ""; }
  };

  let fakeNow = 100000;
  const scheduledTimeouts = [];
  let nextTimerId = 1;
  function fakeSetTimeout(fn, delay) {
    const id = nextTimerId++;
    scheduledTimeouts.push({ id, fn, at: fakeNow + (delay || 0), delay: delay || 0, active: true });
    return id;
  }
  function fakeClearTimeout(id) {
    const item = scheduledTimeouts.find((t) => t.id === id);
    if (item) item.active = false;
  }
  const scheduledIntervals = [];
  function fakeSetInterval(fn, delay) {
    const id = nextTimerId++;
    scheduledIntervals.push({ id, fn, delay, active: true });
    return id;
  }
  function fakeClearInterval(id) {
    const item = scheduledIntervals.find((t) => t.id === id);
    if (item) item.active = false;
  }
  function advanceTime(ms) {
    fakeNow += ms;
    let ran = true;
    while (ran) {
      ran = false;
      for (const t of scheduledTimeouts) {
        if (t.active && t.at <= fakeNow) {
          t.active = false;
          ran = true;
          t.fn();
        }
      }
    }
  }

  class FakeDate extends Date {
    static now() { return fakeNow; }
  }

  const fakeDoc = {
    readyState: "complete",
    body,
    documentElement,
    fullscreenElement: null,
    get visibilityState() { return visibilityState; },
    set visibilityState(v) { visibilityState = v; },
    createElement: createMockElement,
    querySelectorAll(sel) {
      if (sel === "video") return [video];
      return [];
    },
    querySelector(sel) {
      if (sel === "video.html5-main-video") return isYoutube ? video : null;
      if (sel === "video") return video;
      if (sel === ".ytp-chrome-bottom") return ytChromeBottom;
      return null;
    },
    addEventListener(type, fn) {
      if (!docListeners.has(type)) docListeners.set(type, []);
      docListeners.get(type).push(fn);
    },
    removeEventListener(type, fn) {
      const list = docListeners.get(type) || [];
      const idx = list.indexOf(fn);
      if (idx >= 0) list.splice(idx, 1);
    }
  };

  const fakeWin = {
    innerWidth: 1280,
    innerHeight: 800,
    addEventListener(type, fn) {
      if (!winListeners.has(type)) winListeners.set(type, []);
      winListeners.get(type).push(fn);
    },
    removeEventListener(type, fn) {
      const list = winListeners.get(type) || [];
      const idx = list.indexOf(fn);
      if (idx >= 0) list.splice(idx, 1);
    }
  };

  class FakeMutationObserver {
    observe() {}
    disconnect() {}
  }

  let sessionAccessAttempted = false;
  const ctx = vm.createContext({
    GlobalTranslatorSubtitleCues: cues,
    GlobalTranslatorYouTubeCaptions: ytMock,
    GlobalTranslatorVideoASR: asrHelper,
    document: fakeDoc,
    window: fakeWin,
    MutationObserver: FakeMutationObserver,
    requestAnimationFrame(fn) { return fakeSetTimeout(fn, 16); },
    cancelAnimationFrame: fakeClearTimeout,
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
    setInterval: fakeSetInterval,
    clearInterval: fakeClearInterval,
    Date: FakeDate,
    chrome: {
      storage: {
        local: {
          get(_defaults, cb) { cb({ videoTranslateEnabled: options.initialEnabled !== false }); },
          set() {}
        },
        get session() {
          sessionAccessAttempted = true;
          throw new Error("MV3 content script must not access chrome.storage.session directly");
        },
        onChanged: {
          addListener(fn) { storageChangeListener = fn; }
        }
      },
      runtime: {
        lastError: null,
        onMessage: { addListener(fn) { runtimeMessageListener = fn; } },
        sendMessage(msg, cb) {
          sentMessages.push(msg);
          if (typeof options.onMessage === "function") {
            const handled = options.onMessage(msg, cb);
            if (handled) return;
          }
          if (msg.type === "ping") {
            if (cb) cb({ ok: true, videoTranslateEnabled: options.initialEnabled !== false, autoTranslateEnabled: true, backendReady: true, cacheRevision: 1 });
          } else if (msg.type === "get-sidecar") {
            if (cb) cb({ ok: true, sidecar: options.initialSidecar || null });
          } else if (msg.type === "video-asr") {
            const asrStatus = options.asrStatus || (msg.needed ? "idle" : "idle");
            if (cb) cb({ ok: true, enabled: asrStatus === "running", running: asrStatus === "running", status: asrStatus, message: "", cues: [] });
          } else if (msg.type === "translate") {
            if (cb) cb({ translations: msg.texts.map((t) => "中:" + t), retry: [] });
          } else if (cb) {
            cb({ ok: true });
          }
        }
      }
    }
  });

  vm.runInContext(fs.readFileSync(path.join(dir, "video-translate.js"), "utf8"), ctx);

  function getOverlayParts() {
    const host = body.children.find((c) => c.getAttribute("data-gt-video-translate") === "");
    if (!host || !host._shadow) return null;
    const style = host._shadow.children[0];
    const box = host._shadow.children[1];
    const pill = box.children[0];
    const label = pill.children[0];
    const closeButton = pill.children[1];
    return { host, style, box, pill, label, closeButton };
  }

  return {
    video,
    body,
    fakeDoc,
    sentMessages,
    getOverlayParts,
    setYtCues(next) { ytCues = next; },
    emitYoutubeChange(info) { if (youtubeOnChangeRef.fn) youtubeOnChangeRef.fn(info); },
    emitRuntimeMessage(msg) {
      let res = undefined;
      runtimeMessageListener(msg, {}, (r) => { res = r; });
      return res;
    },
    emitVisibility(state) {
      visibilityState = state;
      for (const fn of (docListeners.get("visibilitychange") || [])) fn({});
    },
    tickIntervals() {
      for (const item of scheduledIntervals) {
        if (item.active) item.fn();
      }
    },
    advanceTime,
    get sessionAccessAttempted() { return sessionAccessAttempted; },
    triggerStorageChange(changes, area) { if (storageChangeListener) storageChangeListener(changes, area); }
  };
}

(async () => {
  // 1. P1-EXT-6 & P2-3 & P2-5 & P2-6: Close button syncs record.lastDisplay so new subtitles restore,
  // dismissing no_foreign never mutes severe errors, Shadow CSS resets inherited styles & 28x28 close target,
  // and YouTube .ytp-chrome-bottom dynamically raises overlay bottom offset.
  {
    const h = createVideoRuntimeHarness({
      youtube: true,
      initialEnabled: true,
      ytChromeBottom: { getBoundingClientRect: () => ({ top: 380, bottom: 450, height: 70 }) }
    });
    // Advance past 8s YouTube probe window -> shows noYouTubeCaptions notice
    h.advanceTime(8100);
    const parts = h.getOverlayParts();
    nodeAssert.ok(parts, "overlay mounted");
    nodeAssert.equal(parts.box.style.display, "flex");
    nodeAssert.equal(parts.pill.getAttribute("data-kind"), "notice");
    nodeAssert.ok(parts.label.textContent.includes("未检测到外语字幕"));
    // P2-5 & P2-6 CSS checks
    nodeAssert.ok(parts.style.textContent.includes("font-weight:400"), "Shadow DOM resets font-weight");
    nodeAssert.ok(parts.style.textContent.includes("letter-spacing:normal"), "Shadow DOM resets letter-spacing");
    nodeAssert.ok(parts.style.textContent.includes("writing-mode:horizontal-tb"), "Shadow DOM resets writing-mode");
    nodeAssert.ok(parts.style.textContent.includes("min-width:28px;min-height:28px"), "close button meets 28x28 hit target");
    // P2-5 YouTube control bar dynamic avoidance: bar top is 380, barInset = (450-380)+12 = 82 (> default 63)
    const transform = parts.host.style.getPropertyValue("transform");
    const matchY = /translate3d\(\d+px,(\d+)px,0\)/.exec(transform);
    nodeAssert.ok(matchY && Number(matchY[1]) <= 248, "overlay shifted above .ytp-chrome-bottom");

    // Click close button -> hides notice AND updates record.lastDisplay = "none"
    parts.closeButton.click();
    nodeAssert.equal(parts.box.style.display, "none");

    // Now foreign captions arrive -> box MUST immediately restore display="flex"!
    h.setYtCues([{ start: 0, end: 5, text: "Hello YouTube" }]);
    h.emitYoutubeChange({ reason: "captions" });
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(parts.box.style.display, "flex", "P1-EXT-6: subtitle restores display after close button");
    nodeAssert.equal(parts.pill.getAttribute("data-kind"), "cue");
    nodeAssert.equal(parts.label.textContent, "中:Hello YouTube");
  }

  // 2. P2-3: Dismissing "no_foreign" does NOT silence severe "service_error" notice!
  {
    let failTranslate = false;
    const h = createVideoRuntimeHarness({
      youtube: true,
      initialEnabled: true,
      onMessage(msg, cb) {
        if (msg.type === "translate" && failTranslate) {
          cb({ error: "http 503" });
          return true;
        }
        return false;
      }
    });
    h.advanceTime(8100);
    const parts = h.getOverlayParts();
    nodeAssert.equal(parts.box.style.display, "flex");
    parts.closeButton.click();
    nodeAssert.equal(parts.box.style.display, "none");

    // Severe error occurs on a foreign cue -> MUST show "翻译服务不可用" despite earlier no_foreign dismiss!
    failTranslate = true;
    h.setYtCues([{ start: 0, end: 5, text: "Breaking news" }]);
    h.emitYoutubeChange({ reason: "captions" });
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(parts.box.style.display, "flex", "severe service error is never muted by no_foreign dismiss");
    nodeAssert.equal(parts.label.textContent, "翻译服务不可用");
  }

  // 3. P1-EXT-4: YouTube SPA navigate resets probed=false, clears dismissed notices, and re-arms full 8s probe window!
  {
    const h = createVideoRuntimeHarness({ youtube: true, initialEnabled: true });
    h.setYtCues([{ start: 0, end: 5, text: "First video line" }]);
    h.emitYoutubeChange({ reason: "captions" });
    await new Promise((r) => setTimeout(r, 15));
    const parts = h.getOverlayParts();
    nodeAssert.equal(parts.label.textContent, "中:First video line");

    // Navigate to a second video with no captions yet
    h.setYtCues([]);
    h.emitYoutubeChange({ reason: "navigate" });
    // After 4s (< 8s YouTube probe window): MUST NOT flash noYouTubeCaptions yet!
    h.advanceTime(4000);
    nodeAssert.equal(parts.box.style.display, "none", "still inside 8s probe window after navigate");
    // After full 8s: now shows noYouTubeCaptions notice!
    h.advanceTime(4100);
    nodeAssert.equal(parts.box.style.display, "flex", "shows notice after 8s probe window expires");
    nodeAssert.ok(parts.label.textContent.includes("未检测到外语字幕"));
  }

  // 4. P1-EXT-3: visibilitychange to hidden immediately sends video-asr needed:false!
  {
    const h = createVideoRuntimeHarness({ youtube: false, initialEnabled: true, paused: false, muted: false, asrStatus: "running" });
    // Wait past 4s probe window so audible captionless video starts ASR
    h.advanceTime(4100);
    const asrBeforeHide = h.sentMessages.filter((m) => m.type === "video-asr");
    nodeAssert.ok(asrBeforeHide.some((m) => m.needed === true), "audible video requested ASR needed:true");

    h.emitVisibility("hidden");
    const asrAfterHide = h.sentMessages.filter((m) => m.type === "video-asr");
    nodeAssert.equal(asrAfterHide[asrAfterHide.length - 1].needed, false, "visibilitychange->hidden immediately sends needed:false");
  }

  // 5. P2-3: result.retry triggers exponential backoff instead of 4x/sec tight loop!
  {
    let translateCalls = 0;
    const h = createVideoRuntimeHarness({
      youtube: true,
      initialEnabled: true,
      initialYtCues: [{ start: 0, end: 10, text: "Retry line" }],
      onMessage(msg, cb) {
        if (msg.type === "translate") {
          translateCalls++;
          cb({ translations: [""], retry: [0] });
          return true;
        }
        return false;
      }
    });
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(translateCalls, 1);

    // Trigger 4 paint ticks over 800ms (< 1000ms initial backoff) -> MUST NOT fire extra calls!
    for (let i = 0; i < 4; i++) {
      h.advanceTime(200);
      h.tickIntervals();
    }
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(translateCalls, 1, "backoff prevents 4x/sec retry loop");

    // Advance past 1s backoff -> 2nd attempt fires (and doubles backoff to 2s)
    h.advanceTime(300);
    h.tickIntervals();
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(translateCalls, 2, "2nd retry fires after 1s backoff");

    // Another 1.2s (< 2s doubled backoff) -> still blocked!
    h.advanceTime(1200);
    h.tickIntervals();
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(translateCalls, 2, "2nd retry backed off to 2s");
  }

  // 6. P1-EXT-1 & P2-7: Sidecar restored via get-sidecar (no storage.session access!),
  // open-sidecar-picker mounts in-page Shadow DOM picker, and clear-cache re-translates!
  {
    let round = 0;
    const h = createVideoRuntimeHarness({
      youtube: false,
      initialEnabled: true,
      initialSidecar: { name: "movie.srt", text: "1\n00:00:00,000 --> 00:00:05,000\nSidecar line" },
      onMessage(msg, cb) {
        if (msg.type === "translate") {
          round++;
          cb({ translations: msg.texts.map((t) => "轮" + round + ":" + t), retry: [] });
          return true;
        }
        return false;
      }
    });
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(h.sessionAccessAttempted, false, "never touches chrome.storage.session directly");
    nodeAssert.ok(h.sentMessages.some((m) => m.type === "get-sidecar"), "requests get-sidecar on startup");
    const parts = h.getOverlayParts();
    nodeAssert.equal(parts.label.textContent, "轮1:Sidecar line");

    // P2-7 clear-cache clears video translation cache and re-translates!
    const clearRes = h.emitRuntimeMessage({ type: "clear-cache", cacheRevision: 2 });
    nodeAssert.equal(clearRes && clearRes.ok, true);
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(parts.label.textContent, "轮2:Sidecar line", "clear-cache triggers re-translation");

    // P1-EXT-1 open-sidecar-picker mounts in-page picker host & responds { ok: true }
    const pickerRes = h.emitRuntimeMessage({ type: "open-sidecar-picker" });
    nodeAssert.equal(pickerRes && pickerRes.ok, true);
    const pickerHost = h.body.children.find((c) => c.getAttribute("data-gt-video-translate") === "picker");
    nodeAssert.ok(pickerHost, "in-page sidecar picker mounted");
  }

  // 7. P2-3: Async empty <track> cues are NOT cached; once loaded and "load" fires, cues translate!
  {
    const trackObj = { kind: "subtitles", mode: "disabled", cues: [] };
    const trackEl = createMockElement("track");
    const h = createVideoRuntimeHarness({
      youtube: false,
      initialEnabled: true,
      textTracks: [trackObj],
      trackElements: [trackEl]
    });
    await new Promise((r) => setTimeout(r, 15));
    nodeAssert.equal(trackObj.mode, "hidden", "disabled track switched to hidden");
    nodeAssert.equal(h.sentMessages.filter((m) => m.type === "translate").length, 0, "empty track sends nothing");

    // Simulate async WebVTT finishing load
    trackObj.cues = [{ startTime: 0, endTime: 5, text: "Loaded asynchronously" }];
    trackEl.dispatchEvent("load");
    await new Promise((r) => setTimeout(r, 15));
    const parts = h.getOverlayParts();
    nodeAssert.equal(parts.label.textContent, "中:Loaded asynchronously", "async track load event picks up cues");
  }

  console.log("extension/video-translate.test.js ok");
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
