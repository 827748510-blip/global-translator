// Relays translation requests from content scripts to the desktop app's
// loopback bridge. Runs in the extension origin, so page CSP never applies;
// the app authenticates us by this extension's stable chrome-extension://
// origin (pinned via the manifest key).
importScripts("bridge-queue.js");

const ENDPOINT = "http://127.0.0.1:9233";

// One in-flight loopback call at a time. Multiple tabs (or ping overlapping
// a translate) used to POST concurrently; the Mac app then raced window
// overlay + bridge on the same local Ollama process. Video-cue translates
// use lane "video" so they jump ahead of queued whole-page batches.
const TRANSLATE_TIMEOUT_MS = 120000;
const CONTROL_TIMEOUT_MS = 5000;
const MAX_CACHE_ENTRIES = 2000;
const MAX_SIDECAR_BYTES = 5 * 1024 * 1024;
const MAX_SIDECAR_TABS = 8;

const bridgeQueue = GlobalTranslatorBridgeQueue.createBridgeQueue({ maxSize: 64 });
const translationCache = new Map();
const inFlightTranslations = new Map();
const activeAsrTabs = new Set();
const tabSidecars = new Map();
let nextSubscriberId = 1;
let lastCacheRevision = null;

function enqueueBridgeFetch(work, lane, tabId) {
  return bridgeQueue.enqueue(work, lane, tabId);
}

function fetchWithTimeout(url, options, timeoutMs, externalSignal) {
  if (typeof AbortController !== "function") {
    return fetch(url, options);
  }
  const controller = new AbortController();
  let timer = null;
  let onExternalAbort = null;
  if (externalSignal) {
    if (externalSignal.aborted) {
      try { controller.abort(); } catch (_error) {}
    } else if (typeof externalSignal.addEventListener === "function") {
      onExternalAbort = () => {
        try { controller.abort(); } catch (_error) {}
      };
      externalSignal.addEventListener("abort", onExternalAbort, { once: true });
    }
  }
  if (typeof setTimeout === "function") {
    timer = setTimeout(() => {
      try { controller.abort(); } catch (_error) {}
    }, timeoutMs);
  }
  const nextOptions = Object.assign({}, options, { signal: controller.signal });
  return fetch(url, nextOptions).finally(() => {
    if (timer !== null && typeof clearTimeout === "function") clearTimeout(timer);
    if (externalSignal && onExternalAbort && typeof externalSignal.removeEventListener === "function") {
      try { externalSignal.removeEventListener("abort", onExternalAbort); } catch (_error) {}
    }
  });
}

function cacheKey(pageOrigin, sourceLanguage, text) {
  return (pageOrigin || "") + "\0" + (sourceLanguage || "") + "\0" + text;
}

function cacheGet(key) {
  if (!translationCache.has(key)) return undefined;
  const value = translationCache.get(key);
  translationCache.delete(key);
  translationCache.set(key, value);
  return value;
}

function cacheSet(key, value) {
  if (typeof value !== "string" || !value) return;
  if (translationCache.has(key)) {
    translationCache.delete(key);
  } else if (translationCache.size >= MAX_CACHE_ENTRIES) {
    const oldestKey = translationCache.keys().next().value;
    if (oldestKey !== undefined) translationCache.delete(oldestKey);
  }
  translationCache.set(key, value);
}

function clearTranslationCache() {
  translationCache.clear();
}

function broadcastClearCache(cacheRevision) {
  if (typeof chrome === "undefined" || !chrome.tabs) return;
  if (typeof chrome.tabs.query !== "function" || typeof chrome.tabs.sendMessage !== "function") return;
  try {
    chrome.tabs.query({}, (tabs) => {
      void (chrome.runtime && chrome.runtime.lastError);
      if (!Array.isArray(tabs)) return;
      for (let i = 0; i < tabs.length; i++) {
        const tab = tabs[i];
        if (!tab || typeof tab.id !== "number") continue;
        try {
          chrome.tabs.sendMessage(tab.id, { type: "clear-cache", cacheRevision }, () => {
            void (chrome.runtime && chrome.runtime.lastError);
          });
        } catch (_error) {}
      }
    });
  } catch (_error) {}
}

function hasSessionStorage() {
  return typeof chrome !== "undefined" && Boolean(chrome.storage && chrome.storage.session);
}

function sidecarSessionKey(tabId) {
  return "videoSidecarTab_" + tabId;
}

function utf8ByteLength(str) {
  if (typeof str !== "string") return 0;
  if (typeof TextEncoder === "function") {
    return new TextEncoder().encode(str).length;
  }
  return str.length * 2;
}

function clearTabSidecar(tabId) {
  if (tabId === undefined || tabId === null) return;
  tabSidecars.delete(tabId);
  if (hasSessionStorage() && typeof chrome.storage.session.remove === "function") {
    try {
      chrome.storage.session.remove(sidecarSessionKey(tabId), () => {
        void (chrome.runtime && chrome.runtime.lastError);
      });
    } catch (_error) {}
  }
}

function saveTabSidecar(tabId, sidecar) {
  if (tabId === undefined || tabId === null) {
    return Promise.resolve({ ok: false, error: "missing tab id" });
  }
  if (!sidecar) {
    clearTabSidecar(tabId);
    return Promise.resolve({ ok: true, sidecar: null });
  }
  if (typeof sidecar.name !== "string" || typeof sidecar.text !== "string" || !sidecar.text) {
    return Promise.resolve({ ok: false, error: "invalid sidecar payload" });
  }
  if (utf8ByteLength(sidecar.text) > MAX_SIDECAR_BYTES) {
    return Promise.resolve({ ok: false, error: "sidecar too large" });
  }
  const clean = { name: sidecar.name, text: sidecar.text };
  if (tabSidecars.has(tabId)) {
    tabSidecars.delete(tabId);
  }
  while (tabSidecars.size >= MAX_SIDECAR_TABS) {
    const oldestTabId = tabSidecars.keys().next().value;
    if (oldestTabId === undefined) break;
    clearTabSidecar(oldestTabId);
  }
  tabSidecars.set(tabId, clean);
  if (!hasSessionStorage() || typeof chrome.storage.session.set !== "function") {
    return Promise.resolve({ ok: true, sidecar: clean });
  }
  const key = sidecarSessionKey(tabId);
  return new Promise((resolve) => {
    try {
      chrome.storage.session.set({ [key]: clean }, () => {
        const err = chrome.runtime && chrome.runtime.lastError;
        if (!err) {
          resolve({ ok: true, sidecar: clean });
          return;
        }
        // Evict other tabs' session entries if quota was reached and retry once.
        for (const otherTabId of Array.from(tabSidecars.keys())) {
          if (otherTabId !== tabId) clearTabSidecar(otherTabId);
        }
        try {
          chrome.storage.session.set({ [key]: clean }, () => {
            void (chrome.runtime && chrome.runtime.lastError);
            resolve({ ok: true, sidecar: clean });
          });
        } catch (_retryError) {
          resolve({ ok: true, sidecar: clean });
        }
      });
    } catch (_error) {
      resolve({ ok: true, sidecar: clean });
    }
  });
}

function loadTabSidecar(tabId) {
  if (tabId === undefined || tabId === null) {
    return Promise.resolve(null);
  }
  if (tabSidecars.has(tabId)) {
    return Promise.resolve(tabSidecars.get(tabId));
  }
  if (!hasSessionStorage() || typeof chrome.storage.session.get !== "function") {
    return Promise.resolve(null);
  }
  const key = sidecarSessionKey(tabId);
  return new Promise((resolve) => {
    try {
      chrome.storage.session.get({ [key]: null }, (value) => {
        const err = chrome.runtime && chrome.runtime.lastError;
        if (err || !value || !value[key]) {
          resolve(null);
          return;
        }
        const loaded = value[key];
        if (typeof loaded.name === "string" && typeof loaded.text === "string" && loaded.text) {
          tabSidecars.set(tabId, { name: loaded.name, text: loaded.text });
          resolve(tabSidecars.get(tabId));
        } else {
          resolve(null);
        }
      });
    } catch (_error) {
      resolve(null);
    }
  });
}

function releaseAsrTab(tabKey) {
  if (!activeAsrTabs.delete(tabKey)) return false;
  return activeAsrTabs.size === 0;
}

function postAsrNeededFalseAsync() {
  fetchWithTimeout(ENDPOINT + "/video-asr", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ needed: false })
  }, CONTROL_TIMEOUT_MS).catch(() => {});
}

function cancelTranslationsForTab(tabId) {
  if (tabId === undefined || tabId === null) return;
  for (const [batchKey, entry] of Array.from(inFlightTranslations.entries())) {
    let touched = false;
    for (const [subId, sub] of Array.from(entry.subscribers.entries())) {
      if (sub.tabId === tabId) {
        entry.subscribers.delete(subId);
        touched = true;
        try { sub.resolve({ error: "tab cancelled" }); } catch (_error) {}
      }
    }
    if (touched) {
      let hasTabStill = false;
      for (const sub of entry.subscribers.values()) {
        if (sub.tabId === tabId) {
          hasTabStill = true;
          break;
        }
      }
      if (!hasTabStill && entry.queuePromise && typeof bridgeQueue.detachTab === "function") {
        bridgeQueue.detachTab(entry.queuePromise, tabId);
      }
      if (entry.subscribers.size === 0) {
        inFlightTranslations.delete(batchKey);
      }
    }
  }
  bridgeQueue.cancelByTab(tabId);
}

function handleTabReset(tabId) {
  cancelTranslationsForTab(tabId);
  if (releaseAsrTab(tabId)) {
    postAsrNeededFalseAsync();
  }
  clearTabSidecar(tabId);
}

if (typeof chrome !== "undefined" && chrome.tabs) {
  if (chrome.tabs.onRemoved && typeof chrome.tabs.onRemoved.addListener === "function") {
    chrome.tabs.onRemoved.addListener((tabId) => {
      handleTabReset(tabId);
    });
  }
  if (chrome.tabs.onUpdated && typeof chrome.tabs.onUpdated.addListener === "function") {
    chrome.tabs.onUpdated.addListener((tabId, changeInfo) => {
      if (changeInfo && (changeInfo.status === "loading" || changeInfo.url)) {
        handleTabReset(tabId);
      }
    });
  }
}

function extractPageOrigin(sender) {
  const rawUrl = sender && (sender.url || (sender.tab && sender.tab.url));
  if (typeof rawUrl !== "string" || !rawUrl) return null;
  if (typeof URL === "function") {
    try {
      const parsed = new URL(rawUrl);
      if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
      if (!parsed.origin || parsed.origin === "null") return null;
      return parsed.origin;
    } catch (_error) {
      return null;
    }
  }
  const match = /^(https?):\/\/([^/?#@]+)(?:[/?#]|$)/i.exec(rawUrl);
  return match ? `${match[1].toLowerCase()}://${match[2].toLowerCase()}` : null;
}

function resolveTabId(message, sender) {
  if (message && typeof message.tabId === "number") return message.tabId;
  if (sender && sender.tab && typeof sender.tab.id === "number") return sender.tab.id;
  return null;
}

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (!message || typeof message !== "object") return false;
  if (message.type === "cancel-tab") {
    const tabId = resolveTabId(message, sender);
    if (tabId !== null) {
      cancelTranslationsForTab(tabId);
    }
    sendResponse({ ok: true });
    return true;
  }
  if (message.type === "get-sidecar") {
    const tabId = resolveTabId(message, sender);
    loadTabSidecar(tabId).then((sidecar) => {
      sendResponse({ ok: true, sidecar: sidecar || null });
    });
    return true;
  }
  if (message.type === "set-sidecar") {
    const tabId = resolveTabId(message, sender);
    saveTabSidecar(tabId, message.sidecar || null).then((res) => {
      sendResponse(res);
    });
    return true;
  }
  if (message.type === "clear-sidecar") {
    const tabId = resolveTabId(message, sender);
    clearTabSidecar(tabId);
    sendResponse({ ok: true, sidecar: null });
    return true;
  }
  if (message.type === "translate" && Array.isArray(message.texts)) {
    const lane = message.lane === "video" ? "video" : "page";
    const tabId = sender && sender.tab && typeof sender.tab.id === "number" ? sender.tab.id : null;
    const pageOrigin = extractPageOrigin(sender);
    const sourceLanguage = message.sourceLanguage;
    const texts = message.texts;
    const cachedTranslations = new Array(texts.length);
    const missingTexts = [];
    const missingSlots = [];
    const missingMap = new Map();

    for (let i = 0; i < texts.length; i++) {
      const text = texts[i];
      const key = typeof text === "string" ? cacheGet(cacheKey(pageOrigin, sourceLanguage, text)) : undefined;
      if (key !== undefined) {
        cachedTranslations[i] = key;
      } else {
        let dedupIndex = typeof text === "string" ? missingMap.get(text) : undefined;
        if (dedupIndex === undefined) {
          dedupIndex = missingTexts.length;
          missingTexts.push(text);
          if (typeof text === "string") missingMap.set(text, dedupIndex);
        }
        missingSlots.push({ originalIndex: i, missingIndex: dedupIndex });
      }
    }

    if (missingTexts.length === 0) {
      sendResponse({ translations: cachedTranslations, retry: [] });
      return true;
    }

    const batchKey = lane + "\0" + cacheKey(pageOrigin, sourceLanguage, missingTexts.join("\u0001"));
    let flight = inFlightTranslations.get(batchKey);
    const subId = nextSubscriberId++;
    const subscriberPromise = new Promise((resolve) => {
      if (!flight) {
        const bodyObject = { texts: missingTexts, sourceLanguage };
        if (pageOrigin) bodyObject.pageOrigin = pageOrigin;
        flight = {
          queuePromise: null,
          subscribers: new Map()
        };
        flight.subscribers.set(subId, { tabId, resolve });
        inFlightTranslations.set(batchKey, flight);
        const currentFlight = flight;
        currentFlight.queuePromise = enqueueBridgeFetch((signal) =>
          fetchWithTimeout(ENDPOINT + "/translate", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(bodyObject)
          }, TRANSLATE_TIMEOUT_MS, signal)
            .then(async (response) => {
              if (!response.ok) {
                return { error: "http " + response.status };
              }
              const payload = await response.json();
              const translations = Array.isArray(payload.translations) ? payload.translations : [];
              const batchResult = {
                translations,
                retry: Array.isArray(payload.retry) ? payload.retry : []
              };
              const retrySet = new Set(batchResult.retry);
              for (let i = 0; i < missingTexts.length; i++) {
                if (!retrySet.has(i) && typeof missingTexts[i] === "string" && typeof translations[i] === "string" && translations[i]) {
                  cacheSet(cacheKey(pageOrigin, sourceLanguage, missingTexts[i]), translations[i]);
                }
              }
              return batchResult;
            })
            .catch((error) => ({ error: String(error) })),
        lane, tabId);

        currentFlight.queuePromise
          .catch((error) => ({ error: String(error) }))
          .then((result) => {
            if (inFlightTranslations.get(batchKey) === currentFlight) {
              inFlightTranslations.delete(batchKey);
            }
            for (const sub of currentFlight.subscribers.values()) {
              try { sub.resolve(result); } catch (_error) {}
            }
            currentFlight.subscribers.clear();
          });
      } else {
        flight.subscribers.set(subId, { tabId, resolve });
        if (flight.queuePromise && typeof bridgeQueue.attachTab === "function") {
          bridgeQueue.attachTab(flight.queuePromise, tabId);
        }
      }
    });

    subscriberPromise.then((result) => {
      if (!result || result.error) {
        sendResponse({ error: (result && result.error) || "bridge error" });
        return;
      }
      const out = cachedTranslations.slice();
      const outRetry = [];
      const retrySet = new Set(result.retry || []);
      for (let i = 0; i < missingSlots.length; i++) {
        const slot = missingSlots[i];
        if (retrySet.has(slot.missingIndex)) {
          out[slot.originalIndex] = "";
          outRetry.push(slot.originalIndex);
        } else {
          const translated = result.translations[slot.missingIndex];
          out[slot.originalIndex] = typeof translated === "string" ? translated : "";
        }
      }
      sendResponse({ translations: out, retry: outRetry });
    });
    return true; // async sendResponse
  }
  if (message.type === "ping") {
    // POST so Chrome attaches `Origin: chrome-extension://<id>` — the app
    // rejects origin-less GETs, which is exactly what a plain fetch is.
    // Health does not touch Ollama/DeepSeek; never queue it behind page or
    // video /translate or Chrome's sendResponse channel times out.
    fetchWithTimeout(ENDPOINT + "/health", { method: "POST" }, CONTROL_TIMEOUT_MS)
      .then(async (response) => {
        let videoTranslateEnabled = false;
        let autoTranslateEnabled = false;
        let backendReady = false;
        let blockedReason = "";
        let videoAsrStatus = "idle";
        let cacheRevision = null;
        try {
          const payload = await response.json();
          videoTranslateEnabled = payload.videoTranslateEnabled === true;
          autoTranslateEnabled = payload.autoTranslateEnabled === true;
          backendReady = payload.backendReady === true;
          blockedReason = typeof payload.blockedReason === "string" ? payload.blockedReason : "";
          videoAsrStatus = typeof payload.videoAsrStatus === "string" ? payload.videoAsrStatus : "idle";
          if (typeof payload.cacheRevision === "number" && Number.isFinite(payload.cacheRevision)) {
            cacheRevision = payload.cacheRevision;
          }
        } catch (_error) {}
        if (!response.ok || !backendReady) {
          clearTranslationCache();
        }
        if (cacheRevision !== null) {
          if (lastCacheRevision !== null && cacheRevision !== lastCacheRevision) {
            clearTranslationCache();
            broadcastClearCache(cacheRevision);
          }
          lastCacheRevision = cacheRevision;
        }
        sendResponse({
          ok: response.ok,
          videoTranslateEnabled,
          autoTranslateEnabled,
          backendReady,
          blockedReason,
          videoAsrStatus,
          cacheRevision
        });
      })
      .catch(() => {
        clearTranslationCache();
        sendResponse({
          ok: false,
          videoTranslateEnabled: false,
          autoTranslateEnabled: false,
          backendReady: false,
          blockedReason: "",
          videoAsrStatus: "idle",
          cacheRevision: null
        });
      });
    return true;
  }
  if (message.type === "set-video-translate") {
    const enabled = message.enabled === true;
    fetchWithTimeout(ENDPOINT + "/video-translate", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ enabled })
    }, CONTROL_TIMEOUT_MS)
      .then(async (response) => {
        let payload = null;
        try {
          payload = await response.json();
        } catch (_error) {}
        if (!response.ok) {
          const serverError = payload && typeof payload.error === "string" && payload.error
            ? payload.error
            : ("http " + response.status);
          const serverCode = payload && typeof payload.code === "string" ? payload.code : "";
          sendResponse({
            ok: false,
            status: response.status,
            videoTranslateEnabled: !enabled,
            error: serverError,
            code: serverCode
          });
          return;
        }
        const resolved = Boolean(payload && payload.videoTranslateEnabled === true);
        if (!resolved) {
          activeAsrTabs.clear();
        }
        sendResponse({
          ok: !payload || payload.ok !== false,
          status: response.status,
          videoTranslateEnabled: resolved
        });
      })
      .catch((error) => sendResponse({
        ok: false,
        status: 0,
        videoTranslateEnabled: !enabled,
        error: String(error),
        code: "network_error"
      }));
    return true;
  }
  if (message.type === "video-asr") {
    const needed = message.needed === true;
    const tabKey = sender && sender.tab && typeof sender.tab.id === "number"
      ? sender.tab.id
      : "__anonymous__";
    const idlePayload = {
      ok: true,
      enabled: false,
      needed: false,
      running: false,
      status: "idle",
      message: "",
      cues: []
    };
    if (needed) {
      if (sender && sender.tab) {
        const tab = sender.tab;
        const muted = Boolean(tab.mutedInfo && tab.mutedInfo.muted === true);
        if (tab.active === false || tab.audible === false || muted || !extractPageOrigin(sender)) {
          if (releaseAsrTab(tabKey)) {
            postAsrNeededFalseAsync();
          }
          sendResponse(idlePayload);
          return true;
        }
      }
      const wasEmpty = activeAsrTabs.size === 0;
      activeAsrTabs.add(tabKey);
      const body = wasEmpty ? { needed: true } : {};
      fetchWithTimeout(ENDPOINT + "/video-asr", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body)
      }, CONTROL_TIMEOUT_MS)
        .then(async (response) => {
          if (!response.ok) {
            if (wasEmpty) activeAsrTabs.delete(tabKey);
            sendResponse({ error: "http " + response.status, status: "error" });
            return;
          }
          const payload = await response.json();
          if (payload && payload.enabled === false) {
            activeAsrTabs.delete(tabKey);
          }
          sendResponse(payload);
        })
        .catch((error) => {
          if (wasEmpty) activeAsrTabs.delete(tabKey);
          sendResponse({ error: String(error), status: "error" });
        });
      return true;
    }

    const becameEmpty = releaseAsrTab(tabKey);
    if (!becameEmpty) {
      sendResponse(idlePayload);
      return true;
    }
    fetchWithTimeout(ENDPOINT + "/video-asr", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ needed: false })
    }, CONTROL_TIMEOUT_MS)
      .then(async (response) => {
        if (!response.ok) {
          sendResponse({ error: "http " + response.status, status: "error" });
          return;
        }
        const payload = await response.json();
        sendResponse(payload);
      })
      .catch((error) => sendResponse({ error: String(error), status: "error" }));
    return true;
  }
  return false;
});
