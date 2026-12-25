// Video translation Phase A + B1 + B2 — overlay Simplified Chinese from
// textTracks, sidecar, YouTube in-session captions, or on-device ASR cues
// from the desktop bridge. The page never captures audio or pauses playback.
(() => {
  const Cues = (typeof GlobalTranslatorSubtitleCues !== "undefined")
    ? GlobalTranslatorSubtitleCues
    : null;
  const Youtube = (typeof GlobalTranslatorYouTubeCaptions !== "undefined")
    ? GlobalTranslatorYouTubeCaptions
    : null;
  const Asr = (typeof GlobalTranslatorVideoASR !== "undefined")
    ? GlobalTranslatorVideoASR
    : null;
  if (!Cues) return;

  const CHUNK_SIZE = 3;
  const PROBE_MS = 4000;
  const PREFETCH = 6;
  const MAX_TRANSLATIONS = 500;
  const MAX_SIDECAR_BYTES = 5 * 1024 * 1024;
  const DESKTOP_SYNC_MS = 3000;
  const DESKTOP_SYNC_MAX_MS = 30000;
  const CUE_WAIT_MS = 8000;
  const ASR_POLL_MS = 1000;
  const ASR_IDLE_SYNC_MS = 2000;
  const HOST_ATTR = "data-gt-video-translate";
  const PAINT_MS = 250;
  const OBSERVER_DEBOUNCE_MS = 250;

  let enabled = false;
  let sidecarCues = [];
  let probed = false;
  let probeTimer = null;
  let serviceError = false;
  let runningTranslate = false;
  let observer = null;
  let scanTimer = null;
  let paintTimer = null;
  let syncTimer = null;
  let desktopSyncDelayMs = DESKTOP_SYNC_MS;
  let lastSeenCacheRevision = null;
  let rafId = 0;
  let resizeObserver = null;
  const translations = new Map();
  let translationsObj = {};
  const originalTrackModes = new WeakMap();
  const trackListeners = new WeakMap();
  const trackElementListeners = new WeakMap();
  const cueChangeListeners = new WeakMap();
  const cachedTrackCues = new WeakMap();
  const pipListeners = new WeakMap();
  let dismissedNotices = new WeakMap();
  const overlays = new Map();
  const boundVideos = new WeakSet();
  const boundList = [];
  let pickerHost = null;
  let pickerKeyHandler = null;
  let cueWaitText = "";
  let cueWaitSince = 0;
  let asrTimer = null;
  let asrWanted = false;
  let asrStatus = "";
  let asrMessage = "";
  let asrCues = [];
  let asrSeenSeq = {};
  let asrInFlight = false;
  let asrQueued = null;
  let lastAsrSyncAt = 0;
  let translateBackoffMs = 1000;
  let nextTranslateRetryAt = 0;
  let lastWrittenDesktopPref = null;
  let cachedDebugFlag = null;

  function clearDismissedNotices() {
    dismissedNotices = new WeakMap();
  }

  function isSevereNoticeKind(kind) {
    return kind === "service_error" || kind === "asr_error";
  }

  function dismissNotice(video, kind) {
    if (!video || !kind || isSevereNoticeKind(kind)) return;
    let set = dismissedNotices.get(video);
    if (!set) {
      set = new Set();
      dismissedNotices.set(video, set);
    }
    set.add(kind);
  }

  function isNoticeDismissed(video, kind) {
    if (!video || !kind || isSevereNoticeKind(kind)) return false;
    const set = dismissedNotices.get(video);
    return Boolean(set && set.has(kind));
  }

  function safe(fn) {
    try {
      fn();
    } catch (_error) {
      // Never interrupt the page or playback.
    }
  }

  function isDebugEnabled() {
    if (cachedDebugFlag !== null) return cachedDebugFlag;
    try {
      cachedDebugFlag = typeof localStorage !== "undefined" && localStorage.getItem("gtVtDebug") === "1";
      return cachedDebugFlag;
    } catch (_error) {
      cachedDebugFlag = false;
      return false;
    }
  }

  function isVisibleVideo(video) {
    if (!video || !video.isConnected) return false;
    const rect = video.getBoundingClientRect();
    return rect.width >= 24 && rect.height >= 24;
  }

  function listVideos() {
    const all = Array.prototype.slice.call(document.querySelectorAll("video"));
    const main = document.querySelector("video.html5-main-video");
    if (main && isVisibleVideo(main)) {
      const rest = all.filter((video) => video !== main && isVisibleVideo(video));
      return [main].concat(rest);
    }
    return all.filter(isVisibleVideo);
  }

  function isAudiblePlayingVideo(video) {
    if (!video || !isVisibleVideo(video)) return false;
    if (video.paused || video.ended || video.muted) return false;
    if (typeof video.volume === "number" && video.volume <= 0) return false;
    return true;
  }

  function primaryVideo(videos) {
    const list = videos || listVideos();
    for (let i = 0; i < list.length; i++) {
      if (!list[i].paused && !list[i].ended) return list[i];
    }
    return list[0] || null;
  }

  function restoreTrackModes(video) {
    const tracks = video.textTracks;
    if (!tracks) return;
    for (let i = 0; i < tracks.length; i++) {
      const track = tracks[i];
      if (!originalTrackModes.has(track)) continue;
      try {
        track.mode = originalTrackModes.get(track);
      } catch (_error) {}
    }
  }

  function invalidateTrackCueCache(video) {
    cachedTrackCues.delete(video);
  }

  function bindTrackCueChange(video, track) {
    if (!track || typeof track.addEventListener !== "function") return;
    let map = cueChangeListeners.get(video);
    if (!map) {
      map = new WeakMap();
      cueChangeListeners.set(video, map);
    }
    if (map.has(track)) return;
    const onCueChange = () => invalidateTrackCueCache(video);
    map.set(track, onCueChange);
    track.addEventListener("cuechange", onCueChange);
  }

  function unbindTrackCueChanges(video) {
    const map = cueChangeListeners.get(video);
    const tracks = video && video.textTracks;
    if (map && tracks) {
      for (let i = 0; i < tracks.length; i++) {
        const track = tracks[i];
        const fn = map.get(track);
        if (fn && track && typeof track.removeEventListener === "function") {
          track.removeEventListener("cuechange", fn);
          map.delete(track);
        }
      }
    }
    cueChangeListeners.delete(video);
    cachedTrackCues.delete(video);
  }

  function bindTrackElements(video) {
    if (!video || typeof video.querySelectorAll !== "function") return;
    let map = trackElementListeners.get(video);
    if (!map) {
      map = new WeakMap();
      trackElementListeners.set(video, map);
    }
    const elements = video.querySelectorAll("track");
    for (let i = 0; i < elements.length; i++) {
      const el = elements[i];
      if (!el || typeof el.addEventListener !== "function" || map.has(el)) continue;
      const onLoad = () => safe(() => {
        invalidateTrackCueCache(video);
        renderVideo(video, primaryVideo());
        prefetch(video);
        syncAsr();
      });
      map.set(el, onLoad);
      el.addEventListener("load", onLoad);
    }
  }

  function unbindTrackElements(video) {
    const map = trackElementListeners.get(video);
    if (map && video && typeof video.querySelectorAll === "function") {
      const elements = video.querySelectorAll("track");
      for (let i = 0; i < elements.length; i++) {
        const el = elements[i];
        const fn = map.get(el);
        if (fn && el && typeof el.removeEventListener === "function") {
          el.removeEventListener("load", fn);
          map.delete(el);
        }
      }
    }
    trackElementListeners.delete(video);
  }

  function collectTrackCues(video) {
    bindTrackElements(video);
    const tracks = video.textTracks;
    if (!tracks || tracks.length === 0) return [];
    const cached = cachedTrackCues.get(video);
    if (cached && cached.trackCount === tracks.length) {
      return cached.cues;
    }
    const collected = [];
    let hasPendingTrack = false;
    for (let i = 0; i < tracks.length; i++) {
      const track = tracks[i];
      if (!track || track.kind === "metadata") continue;
      if (!originalTrackModes.has(track)) {
        originalTrackModes.set(track, track.mode);
      }
      if (track.mode === "disabled") {
        try { track.mode = "hidden"; } catch (_error) {}
      }
      bindTrackCueChange(video, track);
      const list = track.cues;
      if (!list || list.length === 0) {
        hasPendingTrack = true;
        continue;
      }
      for (let j = 0; j < list.length; j++) {
        const cue = list[j];
        const text = Cues.normalizeCueText(cue && cue.text);
        if (!text) continue;
        collected.push({ start: cue.startTime, end: cue.endTime, text });
      }
    }
    if (collected.length > 0 && !hasPendingTrack) {
      cachedTrackCues.set(video, { trackCount: tracks.length, cues: collected });
    }
    return collected;
  }

  function youtubeCues(video) {
    if (!Youtube || typeof Youtube.cuesFor !== "function") return [];
    if (!Youtube.isActivePage()) return [];
    if (typeof Youtube.syncFromDom === "function") {
      try { Youtube.syncFromDom(video); } catch (_error) {}
    }
    return Youtube.cuesFor(video) || [];
  }

  function captionCues(video) {
    if (sidecarCues.length > 0) return sidecarCues;
    const fromYoutube = youtubeCues(video);
    if (fromYoutube.length > 0) return fromYoutube;
    return collectTrackCues(video);
  }

  function cuesFor(video) {
    const captions = captionCues(video);
    if (Cues.hasForeignCues(captions)) return captions;
    if (asrCues.length > 0) return asrCues;
    return captions;
  }

  function noForeignOverlayMessage(video) {
    if (sidecarCues.length > 0) return "";
    if (Youtube && Youtube.isActivePage() && Youtube.MESSAGES) {
      return Youtube.MESSAGES.noYouTubeCaptions || "";
    }
    if (video && !video.paused && !video.ended && (video.muted || (typeof video.volume === "number" && video.volume <= 0))) {
      return (Cues.MESSAGES && Cues.MESSAGES.mutedForAsr) || "";
    }
    return "";
  }

  function overlayParent(_video) {
    if (Youtube && typeof Youtube.overlayParentNode === "function") {
      return Youtube.overlayParentNode(document);
    }
    const full = document.fullscreenElement;
    if (full) return full;
    return document.body || document.documentElement;
  }

  function translationObject() {
    return translationsObj;
  }

  function setTranslation(source, zh) {
    if (translations.has(source)) {
      translations.delete(source);
    } else if (translations.size >= MAX_TRANSLATIONS) {
      const oldest = translations.keys().next().value;
      if (oldest !== undefined) {
        translations.delete(oldest);
        delete translationsObj[oldest];
      }
    }
    translations.set(source, zh);
    translationsObj[source] = zh;
  }

  function clearTranslations() {
    translations.clear();
    translationsObj = {};
  }

  function ensureOverlay(video) {
    let record = overlays.get(video);
    const parent = overlayParent(video);
    if (record && record.host.isConnected) {
      if (parent && record.host.parentNode !== parent) {
        parent.appendChild(record.host);
      }
      return record;
    }
    const host = document.createElement("div");
    host.setAttribute(HOST_ATTR, "");
    host.style.cssText = [
      "position:fixed",
      "left:0",
      "top:0",
      "overflow:visible",
      "pointer-events:none",
      "z-index:2147483646",
      "contain:layout style"
    ].join(";");
    const shadow = host.attachShadow({ mode: "closed" });
    const style = document.createElement("style");
    style.textContent = [
      ":host{font-weight:400;font-style:normal;font-variant:normal;letter-spacing:normal;word-spacing:normal;text-transform:none;text-shadow:none;text-indent:0;text-decoration:none;direction:ltr;writing-mode:horizontal-tb;white-space:normal;}",
      ".gt-box{display:none;width:100%;height:100%;box-sizing:border-box;pointer-events:none;align-items:flex-end;justify-content:center;text-align:center;font-family:-apple-system,'PingFang SC','Noto Sans CJK SC',sans-serif;font-size:clamp(13px,2.2vw,22px);font-weight:400;font-style:normal;font-variant:normal;letter-spacing:normal;word-spacing:normal;text-transform:none;text-shadow:none;text-indent:0;text-decoration:none;direction:ltr;writing-mode:horizontal-tb;line-height:1.38;color:#fff;}",
      ".gt-pill{display:inline-flex;align-items:center;gap:8px;max-width:88%;padding:5px 12px;border-radius:6px;background:rgba(16,16,18,0.78);border:1px solid rgba(255,255,255,0.12);white-space:pre-wrap;word-break:break-word;transition:opacity 120ms ease-out;}",
      ".gt-pill[data-kind='notice']{font-size:12px;background:rgba(16,16,18,0.68);color:#f0f0f3;pointer-events:auto;}",
      ".gt-close{display:none;align-items:center;justify-content:center;min-width:28px;min-height:28px;appearance:none;border:0;background:transparent;color:inherit;font-size:14px;line-height:1;padding:2px 4px;border-radius:4px;cursor:pointer;opacity:0.8;}",
      ".gt-pill[data-kind='notice'] .gt-close{display:inline-flex;}",
      ".gt-close:hover{opacity:1;background:rgba(255,255,255,0.16);}",
      ".gt-close:focus-visible{outline:2px solid #fff;outline-offset:1px;}",
      "@media (prefers-reduced-motion: reduce){.gt-pill{transition:none;}}",
      "@media (forced-colors: active){.gt-pill{background:Canvas;color:CanvasText;border:1px solid ButtonText;}}"
    ].join("");
    const box = document.createElement("div");
    box.setAttribute("part", "box");
    box.className = "gt-box";
    const pill = document.createElement("div");
    pill.className = "gt-pill";
    pill.setAttribute("role", "status");
    pill.setAttribute("aria-live", "polite");
    pill.setAttribute("aria-atomic", "true");
    const label = document.createElement("span");
    const closeButton = document.createElement("button");
    closeButton.type = "button";
    closeButton.className = "gt-close";
    closeButton.textContent = "×";
    closeButton.setAttribute("aria-label", "关闭提示");
    pill.appendChild(label);
    pill.appendChild(closeButton);
    box.appendChild(pill);
    shadow.appendChild(style);
    shadow.appendChild(box);
    (parent || document.body || document.documentElement).appendChild(host);
    record = {
      host,
      box,
      pill,
      label,
      closeButton,
      lastLayoutKey: "",
      lastDisplay: "",
      lastKind: "",
      lastNoticeKind: "",
      lastDebugAttr: null
    };
    closeButton.addEventListener("click", (event) => {
      if (event && typeof event.stopPropagation === "function") {
        event.stopPropagation();
      }
      dismissNotice(video, record.lastNoticeKind || "no_foreign");
      box.style.display = "none";
      record.lastDisplay = "none";
      label.textContent = "";
    });
    overlays.set(video, record);
    return record;
  }

  function closeInPageSidecarPicker() {
    if (pickerKeyHandler && typeof document !== "undefined" && typeof document.removeEventListener === "function") {
      try { document.removeEventListener("keydown", pickerKeyHandler); } catch (_error) {}
      pickerKeyHandler = null;
    }
    if (pickerHost && pickerHost.parentNode) {
      try { pickerHost.parentNode.removeChild(pickerHost); } catch (_error) {}
    }
    pickerHost = null;
  }

  function openInPageSidecarPicker() {
    const parent = document.fullscreenElement || document.body || document.documentElement;
    if (!parent || typeof document.createElement !== "function") return false;
    closeInPageSidecarPicker();

    const host = document.createElement("div");
    host.setAttribute(HOST_ATTR, "picker");
    host.style.cssText = [
      "position:fixed",
      "top:16px",
      "right:16px",
      "z-index:2147483647",
      "pointer-events:auto"
    ].join(";");
    const shadow = host.attachShadow({ mode: "closed" });
    const style = document.createElement("style");
    style.textContent = [
      ":host{font-weight:400;font-style:normal;letter-spacing:normal;word-spacing:normal;text-transform:none;text-shadow:none;text-indent:0;direction:ltr;writing-mode:horizontal-tb;}",
      ".gt-picker{width:280px;padding:12px;border-radius:10px;background:rgba(24,24,28,0.94);color:#f5f5f7;border:1px solid rgba(255,255,255,0.16);box-shadow:0 8px 28px rgba(0,0,0,0.45);font-family:-apple-system,'PingFang SC',sans-serif;font-size:13px;line-height:1.45;display:flex;flex-direction:column;gap:8px;box-sizing:border-box;}",
      ".gt-picker-head{display:flex;align-items:center;justify-content:space-between;gap:8px;}",
      ".gt-picker-title{font-weight:600;font-size:13px;}",
      ".gt-picker-close{min-width:28px;min-height:28px;display:inline-flex;align-items:center;justify-content:center;border:0;border-radius:6px;background:transparent;color:#f5f5f7;font-size:16px;cursor:pointer;}",
      ".gt-picker-close:hover{background:rgba(255,255,255,0.14);}",
      ".gt-picker-drop{border:1px dashed rgba(255,255,255,0.34);border-radius:8px;padding:12px 10px;text-align:center;font-size:12px;color:#d2d2d7;cursor:pointer;}",
      ".gt-picker-drop.dragover{border-color:#3898ff;background:rgba(56,152,255,0.16);color:#fff;}",
      ".gt-picker-btn{min-height:32px;padding:6px 12px;border-radius:6px;border:1px solid rgba(255,255,255,0.2);background:#0071e3;color:#fff;font-size:12px;font-weight:500;cursor:pointer;}",
      ".gt-picker-btn:hover{background:#0a84ff;}",
      ".gt-picker-err{margin:0;font-size:12px;color:#f87171;}",
      ".gt-picker-err:empty{display:none;}"
    ].join("");

    const panel = document.createElement("div");
    panel.className = "gt-picker";
    panel.setAttribute("role", "dialog");
    panel.setAttribute("aria-label", "加载本地字幕 (SRT/VTT)");

    const head = document.createElement("div");
    head.className = "gt-picker-head";
    const title = document.createElement("span");
    title.className = "gt-picker-title";
    title.textContent = "加载本地字幕 (SRT/VTT)";
    const closeBtn = document.createElement("button");
    closeBtn.type = "button";
    closeBtn.className = "gt-picker-close";
    closeBtn.textContent = "×";
    closeBtn.setAttribute("aria-label", "关闭字幕选择器");
    head.appendChild(title);
    head.appendChild(closeBtn);

    const drop = document.createElement("div");
    drop.className = "gt-picker-drop";
    drop.textContent = "点击选择或将 .srt / .vtt 文件拖放到此处";

    const chooseBtn = document.createElement("button");
    chooseBtn.type = "button";
    chooseBtn.className = "gt-picker-btn";
    chooseBtn.textContent = "选择本地字幕文件";

    const input = document.createElement("input");
    input.type = "file";
    input.accept = ".srt,.vtt,text/vtt";
    input.style.display = "none";

    const errEl = document.createElement("p");
    errEl.className = "gt-picker-err";
    errEl.setAttribute("role", "alert");

    let pickerGen = 0;
    function readPickedFile(file) {
      errEl.textContent = "";
      if (!file) return;
      if (typeof file.size === "number" && file.size > MAX_SIDECAR_BYTES) {
        errEl.textContent = "字幕文件过大（最大支持 5MB）";
        return;
      }
      const gen = ++pickerGen;
      const reader = new FileReader();
      reader.onload = () => {
        if (gen !== pickerGen) return;
        const text = typeof reader.result === "string" ? reader.result : "";
        let parsed = [];
        try {
          parsed = Cues.parseSidecar(text, file.name);
        } catch (_error) {
          parsed = [];
        }
        if (parsed.length === 0) {
          errEl.textContent = "字幕文件格式无效或为空（仅支持 SRT/VTT）";
          return;
        }
        if (!Cues.hasForeignCues(parsed)) {
          errEl.textContent = "未检测到外语内容（当前字幕无需翻译）";
          return;
        }
        const sidecar = { name: file.name, text };
        applySidecar(sidecar);
        try {
          chrome.runtime.sendMessage({ type: "set-sidecar", sidecar }, () => {
            void (chrome.runtime && chrome.runtime.lastError);
          });
        } catch (_error) {}
        closeInPageSidecarPicker();
      };
      reader.onerror = () => {
        if (gen !== pickerGen) return;
        errEl.textContent = "读取本地字幕文件失败";
      };
      reader.readAsText(file);
    }

    closeBtn.addEventListener("click", () => closeInPageSidecarPicker());
    chooseBtn.addEventListener("click", () => {
      try { input.click(); } catch (_error) {}
    });
    drop.addEventListener("click", () => {
      try { input.click(); } catch (_error) {}
    });
    drop.addEventListener("dragover", (event) => {
      event.preventDefault();
      if (drop.classList) drop.classList.add("dragover");
    });
    drop.addEventListener("dragleave", () => {
      if (drop.classList) drop.classList.remove("dragover");
    });
    drop.addEventListener("drop", (event) => {
      event.preventDefault();
      if (drop.classList) drop.classList.remove("dragover");
      const file = event.dataTransfer && event.dataTransfer.files && event.dataTransfer.files[0];
      readPickedFile(file);
    });
    input.addEventListener("change", () => {
      const file = input.files && input.files[0];
      input.value = "";
      readPickedFile(file);
    });

    panel.appendChild(head);
    panel.appendChild(drop);
    panel.appendChild(chooseBtn);
    panel.appendChild(input);
    panel.appendChild(errEl);
    shadow.appendChild(style);
    shadow.appendChild(panel);
    parent.appendChild(host);
    pickerHost = host;

    pickerKeyHandler = (event) => {
      if (event && event.key === "Escape") {
        closeInPageSidecarPicker();
      }
    };
    if (typeof document.addEventListener === "function") {
      document.addEventListener("keydown", pickerKeyHandler);
    }
    return true;
  }

  function positionOverlay(record, video) {
    const rect = video.getBoundingClientRect();
    const host = record.host;
    const isPip = typeof document.pictureInPictureElement !== "undefined" && document.pictureInPictureElement === video;
    const vw = window.innerWidth || document.documentElement.clientWidth || 0;
    const vh = window.innerHeight || document.documentElement.clientHeight || 0;
    const offscreen = isPip || rect.width < 24 || rect.height < 24 ||
      rect.bottom < 8 || rect.top > vh - 8 || rect.right < 8 || rect.left > vw - 8;

    const visibleLeft = Math.max(0, rect.left);
    const visibleRight = Math.min(vw > 0 ? vw : rect.right, rect.right);
    const width = Math.max(0, Math.round(visibleRight - visibleLeft));
    let controlInset = Math.min(84, Math.max(52, Math.round(rect.height * 0.14)));
    if (Youtube && typeof Youtube.isActivePage === "function" && Youtube.isActivePage() && document.querySelector) {
      try {
        const bar = document.querySelector(".ytp-chrome-bottom");
        if (bar && typeof bar.getBoundingClientRect === "function") {
          const barRect = bar.getBoundingClientRect();
          if (barRect && barRect.height > 0 && barRect.top < rect.bottom && barRect.bottom >= rect.bottom - 16) {
            const barInset = Math.round(rect.bottom - barRect.top) + 12;
            controlInset = Math.min(Math.round(rect.height * 0.45), Math.max(controlInset, barInset));
          }
        }
      } catch (_error) {}
    }
    const boxHeight = Math.min(120, Math.max(40, Math.round(rect.height * 0.28)));
    const bottomY = Math.max(8, Math.round(rect.bottom - controlInset));
    const topY = Math.max(0, bottomY - boxHeight);

    const parent = host.parentNode;
    const useAbsolute = parent && parent !== document.documentElement && parent !== document.body;
    let x = Math.round(visibleLeft);
    let y = topY;
    let positionMode = "fixed";
    if (useAbsolute) {
      const parentRect = parent.getBoundingClientRect();
      positionMode = "absolute";
      x = Math.max(0, Math.round(visibleLeft - parentRect.left));
      y = Math.max(0, Math.round(topY - parentRect.top));
    }

    const layoutKey = [offscreen ? 1 : 0, positionMode, x, y, width, boxHeight].join(":");
    if (record.lastLayoutKey === layoutKey) return;
    record.lastLayoutKey = layoutKey;

    if (offscreen || width < 24) {
      host.style.setProperty("display", "none", "important");
      host.style.setProperty("opacity", "0", "important");
      host.style.setProperty("visibility", "hidden", "important");
      return;
    }

    host.style.setProperty("display", "block", "important");
    host.style.setProperty("position", positionMode, "important");
    host.style.setProperty("opacity", "1", "important");
    host.style.setProperty("visibility", "visible", "important");
    host.style.setProperty("left", "0px", "important");
    host.style.setProperty("top", "0px", "important");
    host.style.setProperty("width", width + "px", "important");
    host.style.setProperty("height", boxHeight + "px", "important");
    host.style.setProperty("transform", "translate3d(" + x + "px," + y + "px,0)", "important");
  }

  function cueWaitTimedOut(cues, time, translationsNow) {
    const cue = Cues.activeCue(cues, time);
    const source = cue ? Cues.normalizeCueText(cue.text) : "";
    const foreign = !!(source && Cues.shouldSendForVideoTranslate(source));
    const hasZh = !!(source && translationsNow[source]);
    if (!foreign || hasZh || serviceError) {
      cueWaitText = "";
      cueWaitSince = 0;
      return false;
    }
    if (cueWaitText !== source) {
      cueWaitText = source;
      cueWaitSince = Date.now();
    }
    return cueWaitSince > 0 && (Date.now() - cueWaitSince) >= CUE_WAIT_MS;
  }

  function renderVideo(video, mainVideo) {
    if (!enabled || !video || !video.isConnected) return;
    const record = ensureOverlay(video);
    positionOverlay(record, video);
    const cues = cuesFor(video);
    const time = video.currentTime || 0;
    const translationsNow = translationObject();
    const waitTimedOut = cueWaitTimedOut(cues, time, translationsNow);
    const isPrimary = !mainVideo || video === mainVideo;
    const state = Cues.overlayState({
      enabled: true,
      cues,
      time,
      translations: translationsNow,
      serviceError,
      waitTimedOut,
      probed,
      noForeignMessage: noForeignOverlayMessage(video),
      asrStatus: isPrimary ? asrStatus : "",
      asrMessage: isPrimary ? asrMessage : ""
    });
    const asrBit = Asr && Asr.overlayBits ? Asr.overlayBits(asrStatus) : "asr0";
    if (isDebugEnabled()) {
      let nextDebugAttr = asrBit;
      if (Youtube && typeof Youtube.overlayDebugBits === "function") {
        const bits = Youtube.overlayDebugBits({
          cues,
          time,
          translations: translationsNow,
          pageWorld: !!(Youtube.pageWorldAlive && Youtube.pageWorldAlive(document)),
          dom: !!(Youtube.collectDomCaptionText && Youtube.collectDomCaptionText(document))
        });
        nextDebugAttr = bits + " " + asrBit;
        if (record.lastDebugAttr !== nextDebugAttr) {
          record.host.setAttribute("data-gt-vt", nextDebugAttr);
          record.lastDebugAttr = nextDebugAttr;
          try { console.debug("[gt-vt]", bits, asrBit); } catch (_error) {}
        }
      } else if (record.lastDebugAttr !== nextDebugAttr) {
        record.host.setAttribute("data-gt-vt", nextDebugAttr);
        record.lastDebugAttr = nextDebugAttr;
      }
    } else if (record.lastDebugAttr !== null) {
      record.host.removeAttribute("data-gt-vt");
      record.lastDebugAttr = null;
    }

    const isNotice = !state.cueText && !!state.message;
    let noticeKind = "";
    if (isNotice) {
      if (serviceError || waitTimedOut) {
        noticeKind = "service_error";
      } else if (
        isPrimary &&
        ((Asr && typeof Asr.overlayBits === "function" && Asr.overlayBits(asrStatus) === "asrErr") ||
          asrStatus === "denied" ||
          asrStatus === "error")
      ) {
        noticeKind = "asr_error";
      } else {
        noticeKind = "no_foreign";
      }
    }
    record.lastNoticeKind = noticeKind;
    const suppressNotice = isNotice && (
      isNoticeDismissed(video, noticeKind) ||
      !isPrimary ||
      (!isSevereNoticeKind(noticeKind) && video.muted && video.paused)
    );
    if (!state.show || (!state.cueText && !state.message) || suppressNotice) {
      if (record.lastDisplay !== "none") {
        record.box.style.display = "none";
        record.lastDisplay = "none";
      }
      if (record.label.textContent !== "") {
        record.label.textContent = "";
      }
      return;
    }
    if (record.lastDisplay !== "flex") {
      record.box.style.display = "flex";
      record.lastDisplay = "flex";
    }
    const nextKind = state.cueText ? "cue" : "notice";
    if (record.lastKind !== nextKind) {
      record.pill.setAttribute("data-kind", nextKind);
      record.lastKind = nextKind;
    }
    const nextText = state.cueText || state.message;
    if (record.label.textContent !== nextText) {
      record.label.textContent = nextText;
    }
  }

  function renderAll() {
    const videos = listVideos();
    const main = primaryVideo(videos);
    for (let i = 0; i < videos.length; i++) {
      renderVideo(videos[i], main);
    }
  }

  function scheduleRenderAll() {
    if (rafId) return;
    rafId = requestAnimationFrame(() => {
      rafId = 0;
      safe(renderAll);
    });
  }

  function translateTexts(texts) {
    return new Promise((resolve) => {
      try {
        chrome.runtime.sendMessage({ type: "translate", texts, lane: "video" }, (response) => {
          if (chrome.runtime.lastError || !response || response.error) {
            resolve(null);
            return;
          }
          resolve({
            translations: response.translations || [],
            retry: Array.isArray(response.retry) ? response.retry : []
          });
        });
      } catch (_error) {
        resolve(null);
      }
    });
  }

  function pendingForeignTexts(video) {
    const cues = cuesFor(video);
    const time = video.currentTime || 0;
    const needed = [];
    const seen = {};
    const current = Cues.activeCue(cues, time);
    const startIndex = current ? cues.indexOf(current) : cues.findIndex((cue) => cue.start >= time);
    const from = startIndex >= 0 ? startIndex : 0;
    for (let i = from; i < cues.length && needed.length < PREFETCH; i++) {
      const text = Cues.normalizeCueText(cues[i] && cues[i].text);
      if (!text || seen[text] || translations.has(text)) continue;
      if (!Cues.shouldSendForVideoTranslate(text)) continue;
      seen[text] = true;
      needed.push(text);
    }
    return needed;
  }

  async function prefetch(video) {
    if (!enabled || runningTranslate) return;
    if (Date.now() < nextTranslateRetryAt) return;
    const texts = pendingForeignTexts(video);
    if (texts.length === 0) return;
    runningTranslate = true;
    try {
      let hadRetry = false;
      for (let offset = 0; offset < texts.length; offset += CHUNK_SIZE) {
        if (!enabled) return;
        const chunk = texts.slice(offset, offset + CHUNK_SIZE);
        const result = await translateTexts(chunk);
        if (!result) {
          serviceError = true;
          nextTranslateRetryAt = Date.now() + translateBackoffMs;
          translateBackoffMs = Math.min(translateBackoffMs * 2, 16000);
          renderAll();
          return;
        }
        serviceError = false;
        const retry = new Set(result.retry || []);
        for (let i = 0; i < chunk.length; i++) {
          if (retry.has(i)) continue;
          const translated = result.translations[i];
          if (typeof translated === "string" && translated.trim()) {
            setTranslation(chunk[i], translated.trim());
          }
        }
        if (retry.size > 0) {
          hadRetry = true;
          nextTranslateRetryAt = Date.now() + translateBackoffMs;
          translateBackoffMs = Math.min(translateBackoffMs * 2, 16000);
          break;
        }
      }
      if (!hadRetry) {
        translateBackoffMs = 1000;
        nextTranslateRetryAt = 0;
      }
      renderAll();
    } finally {
      runningTranslate = false;
    }
  }

  function onTimeUpdate(event) {
    safe(() => {
      const video = event.target;
      if (event.type === "emptied") {
        invalidateTrackCueCache(video);
      }
      renderVideo(video, primaryVideo());
      prefetch(video);
      if (!asrTimer && Date.now() - lastAsrSyncAt >= ASR_IDLE_SYNC_MS) {
        lastAsrSyncAt = Date.now();
        syncAsr();
      }
    });
  }

  function onVideoAudioOrPlaybackChange(event) {
    safe(() => {
      const video = event.target;
      syncAsr();
      renderVideo(video, primaryVideo());
    });
  }

  function bindVideo(video) {
    if (boundVideos.has(video)) return;
    boundVideos.add(video);
    boundList.push(video);
    video.addEventListener("timeupdate", onTimeUpdate);
    video.addEventListener("seeked", onTimeUpdate);
    video.addEventListener("loadedmetadata", onTimeUpdate);
    video.addEventListener("emptied", onTimeUpdate);
    video.addEventListener("volumechange", onVideoAudioOrPlaybackChange);
    video.addEventListener("play", onVideoAudioOrPlaybackChange);
    video.addEventListener("pause", onVideoAudioOrPlaybackChange);
    const onPipChange = () => safe(scheduleRenderAll);
    pipListeners.set(video, onPipChange);
    video.addEventListener("enterpictureinpicture", onPipChange);
    video.addEventListener("leavepictureinpicture", onPipChange);
    if (video.textTracks && video.textTracks.addEventListener) {
      const onAddTrack = () => safe(() => {
        invalidateTrackCueCache(video);
        renderVideo(video, primaryVideo());
        prefetch(video);
      });
      trackListeners.set(video, onAddTrack);
      video.textTracks.addEventListener("addtrack", onAddTrack);
    }
    if (resizeObserver) {
      try { resizeObserver.observe(video); } catch (_error) {}
    }
    renderVideo(video, primaryVideo());
    prefetch(video);
  }

  function unbindVideo(video) {
    video.removeEventListener("timeupdate", onTimeUpdate);
    video.removeEventListener("seeked", onTimeUpdate);
    video.removeEventListener("loadedmetadata", onTimeUpdate);
    video.removeEventListener("emptied", onTimeUpdate);
    video.removeEventListener("volumechange", onVideoAudioOrPlaybackChange);
    video.removeEventListener("play", onVideoAudioOrPlaybackChange);
    video.removeEventListener("pause", onVideoAudioOrPlaybackChange);
    const onPipChange = pipListeners.get(video);
    if (onPipChange) {
      video.removeEventListener("enterpictureinpicture", onPipChange);
      video.removeEventListener("leavepictureinpicture", onPipChange);
      pipListeners.delete(video);
    }
    const onAddTrack = trackListeners.get(video);
    if (onAddTrack && video.textTracks && video.textTracks.removeEventListener) {
      video.textTracks.removeEventListener("addtrack", onAddTrack);
      trackListeners.delete(video);
    }
    unbindTrackCueChanges(video);
    unbindTrackElements(video);
    if (resizeObserver) {
      try { resizeObserver.unobserve(video); } catch (_error) {}
    }
    restoreTrackModes(video);
    boundVideos.delete(video);
    const index = boundList.indexOf(video);
    if (index >= 0) boundList.splice(index, 1);
    const record = overlays.get(video);
    if (record && record.host && record.host.parentNode) {
      record.host.parentNode.removeChild(record.host);
    }
    overlays.delete(video);
  }

  function scan() {
    if (!enabled) return;
    listVideos().forEach(bindVideo);
    for (let i = boundList.length - 1; i >= 0; i--) {
      if (!boundList[i].isConnected) unbindVideo(boundList[i]);
    }
    syncAsr();
    renderAll();
  }

  function nodeHasVideo(node) {
    if (!node || node.nodeType !== 1) return false;
    if (node.hasAttribute && node.hasAttribute(HOST_ATTR)) return false;
    if (node.localName === "video" || node.tagName === "VIDEO") return true;
    if (typeof node.childElementCount === "number" && node.childElementCount === 0) return false;
    return !!(node.querySelector && node.querySelector("video"));
  }

  function mutationTouchesVideo(mutations) {
    for (let i = 0; i < mutations.length; i++) {
      const list = mutations[i].addedNodes;
      for (let j = 0; j < list.length; j++) {
        if (nodeHasVideo(list[j])) return true;
      }
      const removed = mutations[i].removedNodes;
      for (let j = 0; j < removed.length; j++) {
        if (nodeHasVideo(removed[j])) return true;
      }
    }
    return false;
  }

  function scheduleScan() {
    if (scanTimer || !enabled) return;
    scanTimer = setTimeout(() => {
      scanTimer = null;
      safe(scan);
    }, OBSERVER_DEBOUNCE_MS);
  }

  function startObserver() {
    if (observer) return;
    if (typeof ResizeObserver !== "undefined" && !resizeObserver) {
      resizeObserver = new ResizeObserver(() => safe(scheduleRenderAll));
    }
    observer = new MutationObserver((mutations) => {
      if (mutationTouchesVideo(mutations)) scheduleScan();
    });
    observer.observe(document.documentElement || document.body, {
      childList: true,
      subtree: true
    });
  }

  function stopObserver() {
    if (observer) observer.disconnect();
    observer = null;
    if (scanTimer) clearTimeout(scanTimer);
    scanTimer = null;
    if (resizeObserver) {
      try { resizeObserver.disconnect(); } catch (_error) {}
      resizeObserver = null;
    }
  }

  function paintTick() {
    if (!enabled || document.visibilityState !== "visible") return;
    if (boundList.length === 0) return;
    let hasPlaying = false;
    for (let i = 0; i < boundList.length; i++) {
      const video = boundList[i];
      if (video && video.isConnected && !video.paused && !video.ended) {
        hasPlaying = true;
        break;
      }
    }
    if (!hasPlaying) return;
    const main = primaryVideo(boundList);
    for (let i = 0; i < boundList.length; i++) {
      renderVideo(boundList[i], main);
    }
    if (main) prefetch(main);
  }

  function startPaintLoop() {
    if (paintTimer) return;
    paintTimer = setInterval(() => {
      safe(paintTick);
    }, PAINT_MS);
  }

  function stopPaintLoop() {
    if (paintTimer) clearInterval(paintTimer);
    paintTimer = null;
  }

  function clearOverlays() {
    boundList.slice().forEach((video) => {
      try { unbindVideo(video); } catch (_error) {}
    });
    boundList.length = 0;
    overlays.forEach((record) => {
      if (record.host && record.host.parentNode) {
        record.host.parentNode.removeChild(record.host);
      }
    });
    overlays.clear();
  }

  function probeDelay() {
    if (Youtube && Youtube.isActivePage() && Youtube.YOUTUBE_PROBE_MS) {
      return Youtube.YOUTUBE_PROBE_MS;
    }
    return PROBE_MS;
  }

  function hasImmediateCues() {
    if (sidecarCues.length > 0) return true;
    const videos = listVideos();
    for (let i = 0; i < videos.length; i++) {
      if (youtubeCues(videos[i]).length > 0) return true;
    }
    if (Youtube && Youtube.isActivePage()) return false;
    for (let i = 0; i < videos.length; i++) {
      if (collectTrackCues(videos[i]).length > 0) return true;
    }
    return false;
  }

  function markProbedSoon() {
    if (probeTimer) clearTimeout(probeTimer);
    probed = hasImmediateCues();
    if (probed) {
      renderAll();
      syncAsr();
      return;
    }
    probeTimer = setTimeout(() => {
      probed = true;
      renderAll();
      syncAsr();
    }, probeDelay());
  }

  function clearAsrState() {
    asrCues = [];
    asrSeenSeq = {};
    asrStatus = "";
    asrMessage = "";
  }

  function applyAsrSnapshot(payload, video) {
    if (!payload || typeof payload !== "object") return;
    asrStatus = typeof payload.status === "string" ? payload.status : "";
    asrMessage = Asr && Asr.messageFor
      ? Asr.messageFor(asrStatus, payload.message)
      : (payload.message || "");
    if (!video) return;
    const mapped = Asr && Asr.mapNewCues
      ? Asr.mapNewCues(asrCues, payload.cues, video.currentTime || 0, asrSeenSeq)
      : { cues: asrCues, seenSeq: asrSeenSeq };
    asrCues = mapped.cues;
    asrSeenSeq = mapped.seenSeq;
  }

  function postAsr(needed, video, immediate) {
    const wantNeeded = needed === true;
    if (immediate && !wantNeeded) {
      asrQueued = null;
      try {
        chrome.runtime.sendMessage({ type: "video-asr", needed: false }, () => {
          void (chrome.runtime && chrome.runtime.lastError);
        });
      } catch (_error) {}
      return;
    }
    if (asrInFlight) {
      asrQueued = { needed: wantNeeded, video };
      return;
    }
    asrInFlight = true;
    try {
      chrome.runtime.sendMessage({ type: "video-asr", needed: wantNeeded }, (response) => {
        asrInFlight = false;
        const queued = asrQueued;
        asrQueued = null;
        if (chrome.runtime.lastError) {
          if (queued) postAsr(queued.needed, queued.video);
          return;
        }
        safe(() => {
          applyAsrSnapshot(response, video || primaryVideo());
          renderAll();
          if (video) prefetch(video);
          else {
            const main = primaryVideo();
            if (main) prefetch(main);
          }
        });
        if (queued) postAsr(queued.needed, queued.video);
      });
    } catch (_error) {
      asrInFlight = false;
    }
  }

  function syncAsr(immediateStop) {
    if (!enabled) return;
    const video = primaryVideo();
    const captions = video ? captionCues(video) : [];
    const foreign = Cues.hasForeignCues(captions);
    const activeAudio = document.visibilityState === "visible" && isAudiblePlayingVideo(video);
    const want = activeAudio && (probed && Asr && Asr.shouldRequest ? Asr.shouldRequest(foreign) : (probed && !foreign));
    if (!want) {
      if (asrWanted) postAsr(false, video, immediateStop === true);
      asrWanted = false;
      clearAsrState();
      stopAsrPoll();
      return;
    }
    asrWanted = true;
    postAsr(true, video);
    startAsrPoll();
  }

  function startAsrPoll() {
    if (asrTimer) return;
    asrTimer = setInterval(() => {
      safe(() => {
        if (!enabled || !asrWanted || document.visibilityState !== "visible") return;
        syncAsr();
      });
    }, ASR_POLL_MS);
  }

  function stopAsrPoll() {
    if (asrTimer) clearInterval(asrTimer);
    asrTimer = null;
  }

  function onViewportChange() {
    safe(scheduleRenderAll);
  }

  function onVisibilityChange() {
    safe(() => {
      if (document.visibilityState !== "visible") {
        if (enabled) syncAsr(true);
        return;
      }
      desktopSyncDelayMs = DESKTOP_SYNC_MS;
      if (enabled) {
        syncAsr();
        scheduleRenderAll();
      }
      if (enabled || document.querySelector("video")) {
        syncDesktopPref();
      }
    });
  }

  function start() {
    const already = enabled;
    enabled = true;
    serviceError = false;
    if (Youtube && typeof Youtube.start === "function") {
      Youtube.start((info) => {
        if (!enabled) return;
        const reason = info && typeof info === "object" ? info.reason : "captions";
        if (reason === "navigate") {
          probed = false;
          clearDismissedNotices();
          cueWaitText = "";
          cueWaitSince = 0;
          clearAsrState();
          markProbedSoon();
          scan();
          renderAll();
          return;
        }
        if (hasImmediateCues()) {
          probed = true;
          if (probeTimer) {
            clearTimeout(probeTimer);
            probeTimer = null;
          }
        }
        scan();
        const main = primaryVideo();
        if (main) prefetch(main);
        renderAll();
      });
    }
    if (already) {
      scan();
      markProbedSoon();
      return;
    }
    startObserver();
    startPaintLoop();
    scan();
    markProbedSoon();
    window.addEventListener("scroll", onViewportChange, { capture: true, passive: true });
    window.addEventListener("resize", onViewportChange, { passive: true });
    document.addEventListener("fullscreenchange", onViewportChange);
  }

  function stop() {
    enabled = false;
    probed = false;
    serviceError = false;
    if (probeTimer) clearTimeout(probeTimer);
    probeTimer = null;
    if (rafId) cancelAnimationFrame(rafId);
    rafId = 0;
    stopObserver();
    stopPaintLoop();
    stopAsrPoll();
    if (asrWanted) postAsr(false, null, true);
    asrWanted = false;
    clearAsrState();
    closeInPageSidecarPicker();
    window.removeEventListener("scroll", onViewportChange, { capture: true });
    window.removeEventListener("resize", onViewportChange);
    document.removeEventListener("fullscreenchange", onViewportChange);
    if (Youtube && typeof Youtube.stop === "function") Youtube.stop();
    clearOverlays();
    clearDismissedNotices();
    clearTranslations();
    translateBackoffMs = 1000;
    nextTranslateRetryAt = 0;
    cueWaitText = "";
    cueWaitSince = 0;
  }

  function applySidecar(payload) {
    sidecarCues = [];
    if (!payload || typeof payload.text !== "string" || !payload.text) {
      if (enabled) markProbedSoon();
      renderAll();
      return;
    }
    try {
      sidecarCues = Cues.parseSidecar(payload.text, payload.name || "");
    } catch (_error) {
      sidecarCues = [];
    }
    if (enabled) {
      if (sidecarCues.length > 0) {
        probed = true;
        if (probeTimer) {
          clearTimeout(probeTimer);
          probeTimer = null;
        }
        scan();
        const main = primaryVideo();
        if (main) prefetch(main);
        renderAll();
      } else {
        markProbedSoon();
        scan();
        renderAll();
      }
    }
  }

  function applyDesktopVideoPref(on) {
    if (lastWrittenDesktopPref !== on) {
      lastWrittenDesktopPref = on;
      try {
        chrome.storage.local.set({ videoTranslateEnabled: on });
      } catch (_error) {}
    }
    if (on) {
      if (!enabled) start();
    } else if (enabled) {
      stop();
    }
  }

  function handleCacheRevision(revision) {
    if (typeof revision !== "number" || !Number.isFinite(revision)) return;
    if (lastSeenCacheRevision !== null && revision !== lastSeenCacheRevision) {
      clearTranslations();
      cueWaitText = "";
      cueWaitSince = 0;
      translateBackoffMs = 1000;
      nextTranslateRetryAt = 0;
      if (enabled) {
        renderAll();
        const main = primaryVideo();
        if (main) prefetch(main);
      }
    }
    lastSeenCacheRevision = revision;
  }

  function syncDesktopPref() {
    try {
      chrome.runtime.sendMessage({ type: "ping" }, (response) => {
        const lastError = chrome.runtime.lastError;
        if (lastError || !response || response.ok !== true) {
          desktopSyncDelayMs = Math.min(desktopSyncDelayMs * 2, DESKTOP_SYNC_MAX_MS);
        } else {
          desktopSyncDelayMs = DESKTOP_SYNC_MS;
          handleCacheRevision(response.cacheRevision);
        }
        const decision = Cues.desktopVideoPrefFromPing
          ? Cues.desktopVideoPrefFromPing(response, lastError)
          : null;
        if (!decision || !decision.write) return;
        applyDesktopVideoPref(decision.enabled === true);
      });
    } catch (_error) {
      desktopSyncDelayMs = Math.min(desktopSyncDelayMs * 2, DESKTOP_SYNC_MAX_MS);
      // Transient channel errors must not force the default-profile pref off.
    }
  }

  function scheduleDesktopSync() {
    if (syncTimer) clearTimeout(syncTimer);
    syncTimer = setTimeout(() => {
      syncTimer = null;
      safe(() => {
        if (document.visibilityState === "visible" && (enabled || document.querySelector("video"))) {
          syncDesktopPref();
        }
      });
      scheduleDesktopSync();
    }, desktopSyncDelayMs);
  }

  function readPrefs() {
    try {
      chrome.storage.local.get({ videoTranslateEnabled: false }, (prefs) => {
        const on = prefs && prefs.videoTranslateEnabled === true;
        lastWrittenDesktopPref = on;
        if (on) start();
        else stop();
      });
    } catch (_error) {
      stop();
    }
    try {
      chrome.runtime.sendMessage({ type: "get-sidecar" }, (response) => {
        if (chrome.runtime.lastError || !response) return;
        safe(() => applySidecar(response.sidecar || null));
      });
    } catch (_error) {}
    syncDesktopPref();
  }

  chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
    if (!message || typeof message !== "object") return false;
    if (message.type === "set-sidecar") {
      safe(() => applySidecar(message.sidecar));
      if (typeof sendResponse === "function") sendResponse({ ok: true });
      return false;
    }
    if (message.type === "open-sidecar-picker") {
      let opened = false;
      safe(() => { opened = openInPageSidecarPicker(); });
      if (typeof sendResponse === "function") sendResponse({ ok: opened });
      return false;
    }
    if (message.type === "clear-cache") {
      safe(() => {
        clearTranslations();
        cueWaitText = "";
        cueWaitSince = 0;
        translateBackoffMs = 1000;
        nextTranslateRetryAt = 0;
        if (typeof message.cacheRevision === "number" && Number.isFinite(message.cacheRevision)) {
          lastSeenCacheRevision = message.cacheRevision;
        }
        if (enabled) {
          renderAll();
          const main = primaryVideo();
          if (main) prefetch(main);
        }
      });
      if (typeof sendResponse === "function") sendResponse({ ok: true });
      return false;
    }
    return false;
  });

  chrome.storage.onChanged.addListener((changes, area) => {
    safe(() => {
      if (area === "local" && changes.videoTranslateEnabled) {
        const nextOn = changes.videoTranslateEnabled.newValue === true;
        lastWrittenDesktopPref = nextOn;
        desktopSyncDelayMs = DESKTOP_SYNC_MS;
        if (nextOn) start();
        else stop();
      }
    });
  });

  document.addEventListener("visibilitychange", onVisibilityChange);

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", () => safe(readPrefs));
  } else {
    readPrefs();
  }

  scheduleDesktopSync();

  window.addEventListener("pagehide", () => {
    if (syncTimer) clearTimeout(syncTimer);
    syncTimer = null;
    stop();
    try {
      chrome.runtime.sendMessage({ type: "cancel-tab" }, () => {
        void (chrome.runtime && chrome.runtime.lastError);
      });
    } catch (_error) {}
  });
})();
