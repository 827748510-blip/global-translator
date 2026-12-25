#!/usr/bin/env node
"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const cues = require("./subtitle-cues");

const dir = __dirname;
const popupHtml = fs.readFileSync(path.join(dir, "popup.html"), "utf8");
const popupJs = fs.readFileSync(path.join(dir, "popup.js"), "utf8");

function createMockElement(id, opts = {}) {
  const listeners = new Map();
  const attrs = new Map();
  const classSet = new Set();
  const el = {
    id,
    checked: Boolean(opts.checked),
    disabled: Boolean(opts.disabled),
    hidden: Boolean(opts.hidden),
    textContent: opts.textContent || "",
    className: "",
    files: [],
    value: "",
    clickCount: 0,
    classList: {
      add(c) { classSet.add(c); },
      remove(c) { classSet.delete(c); },
      contains(c) { return classSet.has(c); }
    },
    setAttribute(k, v) { attrs.set(k, String(v)); },
    getAttribute(k) { return attrs.has(k) ? attrs.get(k) : null; },
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    dispatch(type, event = {}) {
      event.preventDefault = event.preventDefault || (() => {});
      event.stopPropagation = event.stopPropagation || (() => {});
      for (const fn of (listeners.get(type) || []).slice()) {
        fn(event);
      }
    },
    click() {
      el.clickCount++;
      el.dispatch("click", {});
    }
  };
  return el;
}

function createPopupHarness(options = {}) {
  const elements = {
    enabled: createMockElement("enabled"),
    videoTranslateToggle: createMockElement("videoTranslateToggle", { disabled: true }),
    status: createMockElement("status"),
    retryConnect: createMockElement("retryConnect", { hidden: true }),
    pageNotice: createMockElement("pageNotice", { hidden: true }),
    videoHint: createMockElement("videoHint"),
    videoExtras: createMockElement("videoExtras", { hidden: true }),
    sidecarDropzone: createMockElement("sidecarDropzone"),
    pickSidecar: createMockElement("pickSidecar"),
    sidecarFile: createMockElement("sidecarFile", { hidden: true }),
    sidecarName: createMockElement("sidecarName"),
    clearSidecar: createMockElement("clearSidecar", { hidden: true }),
    actionError: createMockElement("actionError")
  };

  const localStore = Object.assign({ enabled: true, videoTranslateEnabled: false }, options.initialStorage || {});
  const storageListeners = [];
  const runtimeMessages = [];
  const tabMessages = [];
  let pendingPingCb = null;
  const activeTab = options.activeTab !== undefined
    ? options.activeTab
    : { id: 7, url: "https://www.youtube.com/watch?v=abc12345" };

  const readers = [];
  class MockFileReader {
    constructor() {
      this.result = null;
      this.onload = null;
      this.onerror = null;
      readers.push(this);
    }
    readAsText(file) {
      this._file = file;
      if (options.manualFileReader) return;
      if (file._error) {
        setTimeout(() => { if (this.onerror) this.onerror(); }, 0);
      } else {
        setTimeout(() => {
          this.result = file._content || "";
          if (this.onload) this.onload();
        }, 0);
      }
    }
    finishLoad(text) {
      this.result = text;
      if (this.onload) this.onload();
    }
    finishError() {
      if (this.onerror) this.onerror();
    }
  }

  const chromeMock = {
    storage: {
      local: {
        get(defaults, cb) {
          const out = Object.assign({}, defaults);
          for (const k of Object.keys(defaults)) {
            if (Object.prototype.hasOwnProperty.call(localStore, k)) out[k] = localStore[k];
          }
          cb(out);
        },
        set(obj) {
          Object.assign(localStore, obj);
        }
      },
      onChanged: {
        addListener(fn) { storageListeners.push(fn); }
      }
    },
    tabs: {
      query(_q, cb) {
        cb(activeTab ? [activeTab] : []);
      },
      sendMessage(tabId, msg, cb) {
        tabMessages.push({ tabId, msg });
        if (typeof options.onTabMessage === "function") {
          options.onTabMessage(tabId, msg, cb, chromeMock.runtime);
          return;
        }
        chromeMock.runtime.lastError = null;
        if (cb) cb({ ok: true });
      }
    },
    runtime: {
      lastError: null,
      sendMessage(msg, cb) {
        runtimeMessages.push(msg);
        if (msg.type === "ping" && options.deferPing) {
          pendingPingCb = cb;
          return;
        }
        if (typeof options.onRuntimeMessage === "function") {
          const handled = options.onRuntimeMessage(msg, cb, chromeMock.runtime);
          if (handled) return;
        }
        chromeMock.runtime.lastError = null;
        if (msg.type === "ping") {
          if (cb) cb({
            ok: true,
            videoTranslateEnabled: false,
            autoTranslateEnabled: true,
            backendReady: true,
            blockedReason: "",
            videoAsrStatus: "idle"
          });
        } else if (msg.type === "get-sidecar") {
          if (cb) cb({ ok: true, sidecar: null });
        } else if (msg.type === "set-sidecar") {
          if (cb) cb({ ok: true, sidecar: msg.sidecar || null });
        } else if (cb) {
          cb({ ok: true });
        }
      }
    }
  };

  const ctx = vm.createContext({
    GlobalTranslatorSubtitleCues: cues,
    chrome: chromeMock,
    document: {
      getElementById(id) { return elements[id] || null; }
    },
    window: { opener: null },
    location: { search: options.locationSearch || "" },
    URL,
    URLSearchParams,
    FileReader: MockFileReader,
    setTimeout,
    clearTimeout
  });

  vm.runInContext(popupJs, ctx);

  return {
    elements,
    localStore,
    runtimeMessages,
    tabMessages,
    readers,
    resolveDeferredPing(resp, lastError = null) {
      chromeMock.runtime.lastError = lastError;
      const cb = pendingPingCb;
      pendingPingCb = null;
      if (cb) cb(resp);
      chromeMock.runtime.lastError = null;
    },
    emitStorageChange(changes, area = "local") {
      for (const fn of storageListeners) fn(changes, area);
    }
  };
}

(async () => {
  // 0. Static HTML/CSS layout & WCAG checks (P1-EXT-2, P2-6, P3)
  assert.ok(popupHtml.includes("--warn: #946200;"), "light theme --warn reaches WCAG AA (#946200)");
  assert.ok(/\.star-link\s*\{[^}]*min-height:\s*30px/.test(popupHtml), ".star-link has min-height: 30px");
  const actionErrorIdx = popupHtml.indexOf('id="actionError"');
  const videoExtrasIdx = popupHtml.indexOf('id="videoExtras"');
  assert.ok(actionErrorIdx !== -1 && videoExtrasIdx !== -1 && actionErrorIdx < videoExtrasIdx,
    "P1-EXT-2: #actionError is outside #videoExtras so errors stay visible when video translate is off");
  assert.ok(popupHtml.includes('id="actionError" role="alert"'), "#actionError has role=alert");
  assert.ok(popupHtml.includes('id="videoTranslateToggle" disabled'), "toggle starts disabled to prevent ping race");
  assert.ok(popupHtml.includes('id="sidecarDropzone"'), "popup includes explicit drag-and-drop dropzone");
  assert.ok(popupHtml.includes('id="retryConnect"'), "popup includes reconnect button");

  // 1. P2-4: ping init race keeps #videoTranslateToggle disabled until ping resolves
  {
    const h = createPopupHarness({ deferPing: true });
    assert.equal(h.elements.videoTranslateToggle.disabled, true, "toggle disabled while ping in flight");
    h.resolveDeferredPing({
      ok: true,
      videoTranslateEnabled: false,
      autoTranslateEnabled: true,
      backendReady: true,
      blockedReason: ""
    });
    assert.equal(h.elements.videoTranslateToggle.disabled, false, "toggle enabled after ping ok + autoTranslate on");
    assert.equal(h.elements.status.className, "ok");
    assert.equal(h.elements.retryConnect.hidden, true);
  }

  // 2. P1-EXT-2: autoTranslateEnabled === false disables toggle and explains clearly;
  // 503 / 429 / offline toggle bounce-back shows real reason in persistent #actionError!
  {
    const h = createPopupHarness({
      onRuntimeMessage(msg, cb) {
        if (msg.type === "ping") {
          cb({
            ok: true,
            videoTranslateEnabled: false,
            autoTranslateEnabled: false,
            backendReady: true,
            blockedReason: "桌面端未开启“自动翻译”"
          });
          return true;
        }
        return false;
      }
    });
    assert.equal(h.elements.videoTranslateToggle.disabled, true, "disabled when autoTranslateEnabled is false");
    assert.ok(h.elements.videoHint.textContent.includes("请先在桌面端开启自动翻译"), "explains desktop auto-translate requirement");
    assert.equal(h.elements.retryConnect.hidden, false, "shows reconnect button on warn state");
  }

  // 2b. 503 bounce-back when desktop auto-translate was turned off after popup opened
  {
    let nextToggleResp = { ok: false, status: 503, error: "inactive", code: "translator_inactive", videoTranslateEnabled: false };
    const h = createPopupHarness({
      onRuntimeMessage(msg, cb) {
        if (msg.type === "set-video-translate") {
          cb(nextToggleResp);
          return true;
        }
        return false;
      }
    });
    assert.equal(h.elements.videoExtras.hidden, true);
    h.elements.videoTranslateToggle.checked = true;
    h.elements.videoTranslateToggle.dispatch("change");
    assert.equal(h.elements.videoTranslateToggle.checked, false, "reverts checkbox on 503");
    assert.equal(h.elements.videoExtras.hidden, true, "#videoExtras remains hidden");
    assert.ok(h.elements.actionError.textContent.includes("请先在桌面端开启自动翻译"), "503 reason visible in #actionError");
    assert.equal(h.elements.videoTranslateToggle.disabled, true, "disables toggle after 503 inactive");

    // 429 rate-limit bounce-back
    nextToggleResp = { ok: false, status: 429, error: "too many requests", code: "rate_limited", videoTranslateEnabled: false };
    h.elements.videoTranslateToggle.checked = true;
    h.elements.videoTranslateToggle.dispatch("change");
    assert.equal(h.elements.videoTranslateToggle.checked, false);
    assert.ok(h.elements.actionError.textContent.includes("操作过于频繁"), "429 reason visible in #actionError");

    // Offline network bounce-back
    nextToggleResp = { ok: false, status: 0, error: "TypeError: Failed to fetch", code: "network_error", videoTranslateEnabled: false };
    h.elements.videoTranslateToggle.checked = true;
    h.elements.videoTranslateToggle.dispatch("change");
    assert.equal(h.elements.videoTranslateToggle.checked, false);
    assert.ok(h.elements.actionError.textContent.includes("桌面应用正在运行"), "offline reason visible in #actionError");
  }

  // 3. P2-4: Unsupported pages (chrome://, file://, Web Store, PDF) show notice and block sidecar
  for (const url of [
    "chrome://extensions/",
    "chrome-extension://abc/options.html",
    "file:///Users/test/video.mp4",
    "https://chromewebstore.google.com/detail/xyz",
    "https://example.com/manual.pdf?page=2"
  ]) {
    const h = createPopupHarness({ activeTab: { id: 9, url } });
    assert.equal(h.elements.pageNotice.hidden, false, "shows page notice for " + url);
    assert.ok(h.elements.pageNotice.textContent.length > 0, "non-empty notice for " + url);
    assert.equal(h.elements.pickSidecar.disabled, true, "disables sidecar picker on " + url);
    h.elements.sidecarDropzone.dispatch("drop", {
      dataTransfer: { files: [{ name: "a.srt", size: 64, _content: "1\n00:00:01,000 --> 00:00:02,000\nHello" }] }
    });
    assert.ok(h.elements.actionError.textContent.length > 0, "dropping sidecar on unsupported page reports error");
    assert.equal(h.elements.sidecarName.textContent, "", "never falsely shows selected on unsupported page");
  }

  // 4. P2-4: Reconnect button (#retryConnect) re-pings and recovers from offline -> ok
  {
    let online = false;
    const h = createPopupHarness({
      onRuntimeMessage(msg, cb) {
        if (msg.type === "ping") {
          if (!online) {
            cb({ ok: false, videoTranslateEnabled: false, autoTranslateEnabled: false, backendReady: false });
          } else {
            cb({ ok: true, videoTranslateEnabled: true, autoTranslateEnabled: true, backendReady: true });
          }
          return true;
        }
        return false;
      }
    });
    assert.equal(h.elements.status.className, "bad");
    assert.equal(h.elements.retryConnect.hidden, false);
    assert.equal(h.elements.videoTranslateToggle.disabled, true);

    online = true;
    h.elements.retryConnect.click();
    assert.equal(h.elements.status.className, "ok");
    assert.equal(h.elements.retryConnect.hidden, true);
    assert.equal(h.elements.videoTranslateToggle.disabled, false);
    assert.equal(h.elements.videoTranslateToggle.checked, true);
    assert.equal(h.elements.videoExtras.hidden, false);
  }

  // 5. P2-4: chrome.storage.onChanged keeps popup checkboxes & #videoExtras synchronized live
  {
    const h = createPopupHarness();
    assert.equal(h.elements.enabled.checked, true);
    assert.equal(h.elements.videoTranslateToggle.checked, false);
    h.emitStorageChange({ enabled: { newValue: false }, videoTranslateEnabled: { newValue: true } }, "local");
    assert.equal(h.elements.enabled.checked, false, "enabled synced from storage.onChanged");
    assert.equal(h.elements.videoTranslateToggle.checked, true, "video toggle synced from storage.onChanged");
    assert.equal(h.elements.videoExtras.hidden, false, "videoExtras synced from storage.onChanged");
  }

  // 6. P1-EXT-1: Sidecar upload honesty (lastError/uninjected tab NEVER reports selected),
  // successful dropzone upload saves to background, pick button delegates to in-page picker,
  // standalone mode uses input, and generation guard discards stale FileReader callbacks!
  {
    // 6a. Active tab fails with chrome.runtime.lastError -> must NOT show selected or save to background!
    const hFail = createPopupHarness({
      onTabMessage(_tabId, _msg, cb, runtime) {
        runtime.lastError = { message: "Could not establish connection. Receiving end does not exist." };
        cb(undefined);
        runtime.lastError = null;
      }
    });
    hFail.elements.sidecarDropzone.dispatch("drop", {
      dataTransfer: { files: [{ name: "fail.srt", size: 100, _content: "1\n00:00:01,000 --> 00:00:03,000\nHello world" }] }
    });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(hFail.elements.sidecarName.textContent, "", "failed tab injection NEVER reports '已选'");
    assert.ok(hFail.elements.actionError.textContent.includes("无法应用到当前页面"), "reports clear error on lastError");
    assert.equal(hFail.runtimeMessages.filter((m) => m.type === "set-sidecar").length, 0, "does not save orphan sidecar");

    // 6b. Successful dropzone upload on supported tab -> notifies tab, saves via background, shows filename
    const hOk = createPopupHarness();
    hOk.elements.sidecarDropzone.dispatch("drop", {
      dataTransfer: { files: [{ name: "demo.srt", size: 100, _content: "1\n00:00:01,000 --> 00:00:03,000\nHello world" }] }
    });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(hOk.elements.sidecarName.textContent, "当前标签页已选：demo.srt");
    assert.equal(hOk.elements.clearSidecar.hidden, false);
    assert.equal(hOk.elements.actionError.textContent, "");
    assert.equal(hOk.runtimeMessages.filter((m) => m.type === "set-sidecar" && m.sidecar && m.sidecar.name === "demo.srt").length, 1);

    // 6c. Normal popup clicking #pickSidecar sends open-sidecar-picker to active tab (NOT sidecarFile.click())
    hOk.elements.pickSidecar.click();
    assert.equal(hOk.elements.sidecarFile.clickCount, 0, "normal popup avoids macOS blur-destroying file input click");
    assert.ok(hOk.tabMessages.some((m) => m.msg && m.msg.type === "open-sidecar-picker"), "delegates to in-page picker");

    // 6d. Standalone popup mode (?standalone=1) clicks sidecarFile directly
    const hStandalone = createPopupHarness({ locationSearch: "?standalone=1" });
    hStandalone.elements.pickSidecar.click();
    assert.equal(hStandalone.elements.sidecarFile.clickCount, 1, "standalone popup uses file input directly");

    // 6e. Generation guard: clearing sidecar cancels an in-flight older FileReader callback!
    const hRace = createPopupHarness({ manualFileReader: true });
    hRace.elements.sidecarDropzone.dispatch("drop", {
      dataTransfer: { files: [{ name: "slow.srt", size: 100 }] }
    });
    assert.equal(hRace.readers.length, 1);
    hRace.elements.clearSidecar.click();
    // Now stale FileReader finishes -> MUST be ignored!
    hRace.readers[0].finishLoad("1\n00:00:01,000 --> 00:00:03,000\nStale subtitle");
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(hRace.elements.sidecarName.textContent, "", "stale FileReader callback cannot overwrite clear");
  }

  console.log("extension/popup.test.js ok");
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
