#!/usr/bin/env node
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const path = require("node:path");

(async () => {
  let listener;
  const requests = [];
  const context = vm.createContext({
    chrome: { runtime: { onMessage: { addListener(fn) { listener = fn; } } } },
    fetch: async (url, options) => {
      requests.push({ url, options });
      return { ok: true, json: async () => ({ translations: ["邮票"], retry: [] }) };
    }
  });
  context.importScripts = (file) => vm.runInContext(fs.readFileSync(path.join(__dirname, file), "utf8"), context);
  vm.runInContext(fs.readFileSync(path.join(__dirname, "background.js"), "utf8"), context);
  const send = (message) => new Promise(resolve => assert.equal(listener(message, {}, resolve), true));
  assert.deepEqual(JSON.parse(JSON.stringify(await send({ type: "translate", texts: ["切手"], sourceLanguage: "ja" }))),
    { translations: ["邮票"], retry: [] });
  assert.deepEqual(JSON.parse(requests[0].options.body), { texts: ["切手"], sourceLanguage: "ja" });
  await send({ type: "translate", texts: ["Hello"], lane: "video" });
  assert.deepEqual(JSON.parse(requests[1].options.body), { texts: ["Hello"] });
  await send({ type: "translate", texts: ["普通中文"] });
  assert.deepEqual(JSON.parse(requests[2].options.body), { texts: ["普通中文"] });
  for (const { url, options } of requests) {
    assert.equal(url, "http://127.0.0.1:9233/translate");
    assert.equal(options.method, "POST");
  }
  const translateListener = listener;

  const healthContext = vm.createContext({
    chrome: { runtime: { onMessage: { addListener(fn) { listener = fn; } } } },
    fetch: async (url, options) => {
      requests.push({ url, options });
      if (url.endsWith("/health")) {
        return {
          ok: true,
          json: async () => ({
            ok: true,
            videoTranslateEnabled: true,
            autoTranslateEnabled: false,
            backendReady: true,
            blockedReason: "桌面端未开启“自动翻译”",
            videoAsrStatus: "idle"
          })
        };
      }
      return { ok: true, json: async () => ({ ok: true, videoTranslateEnabled: true }) };
    }
  });
  healthContext.importScripts = (file) => vm.runInContext(fs.readFileSync(path.join(__dirname, file), "utf8"), healthContext);
  vm.runInContext(fs.readFileSync(path.join(__dirname, "background.js"), "utf8"), healthContext);
  const sendHealth = (message) => new Promise(resolve => assert.equal(listener(message, {}, resolve), true));
  const ping = await sendHealth({ type: "ping" });
  assert.equal(ping.ok, true);
  assert.equal(ping.autoTranslateEnabled, false);
  assert.equal(ping.backendReady, true);
  assert.equal(ping.blockedReason, "桌面端未开启“自动翻译”");
  const toggleRes = await sendHealth({ type: "set-video-translate", enabled: true });
  assert.equal(toggleRes.ok, true);
  assert.equal(toggleRes.videoTranslateEnabled, true);

  // Security regressions: pageOrigin isolation & inactive/muted tab ASR block
  const sendWithSender = (message, sender) =>
    new Promise(resolve => assert.equal(listener(message, sender, resolve), true));
  const preCount = requests.length;
  await sendWithSender(
    { type: "translate", texts: ["Hello"] },
    { tab: { url: "https://bank.example/login" } }
  );
  const postedBody = JSON.parse(requests[preCount].options.body);
  assert.equal(postedBody.pageOrigin, "https://bank.example");

  const blockedAsr = await sendWithSender(
    { type: "video-asr", needed: true },
    { tab: { url: "https://evil.example/watch", active: true, audible: false, mutedInfo: { muted: true } } }
  );
  assert.equal(blockedAsr.needed, false);
  assert.equal(blockedAsr.running, false);
  assert.equal(requests.length, preCount + 1);

  const sendCached = (message, sender) =>
    new Promise(resolve => assert.equal(translateListener(message, sender, resolve), true));
  const cacheStart = requests.length;
  const firstSiteRes = await sendCached(
    { type: "translate", texts: ["CacheMe"], sourceLanguage: "en" },
    { tab: { url: "https://site-a.example/one" } }
  );
  assert.deepEqual(Array.from(firstSiteRes.translations), ["邮票"]);
  assert.equal(requests.length, cacheStart + 1);

  const cachedSameOrigin = await sendCached(
    { type: "translate", texts: ["CacheMe"], sourceLanguage: "en" },
    { tab: { url: "https://site-a.example/two" } }
  );
  assert.deepEqual(Array.from(cachedSameOrigin.translations), ["邮票"]);
  assert.equal(requests.length, cacheStart + 1, "same pageOrigin hits background LRU cache");

  const otherOriginRes = await sendCached(
    { type: "translate", texts: ["CacheMe"], sourceLanguage: "en" },
    { tab: { url: "https://site-b.example/one" } }
  );
  assert.deepEqual(Array.from(otherOriginRes.translations), ["邮票"]);
  assert.equal(requests.length, cacheStart + 2, "different pageOrigin bypasses cache for origin isolation");

  const dedupRes = await sendCached(
    { type: "translate", texts: ["BatchDup", "BatchDup"], sourceLanguage: "en" },
    { tab: { url: "https://site-b.example/one" } }
  );
  assert.deepEqual(Array.from(dedupRes.translations), ["邮票", "邮票"]);
  assert.deepEqual(JSON.parse(requests[cacheStart + 2].options.body).texts, ["BatchDup"]);

  // =========================================================================
  // Wave 2 full-fix regressions: P1-EXT-1, P1-EXT-2, P1-EXT-3, P1-EXT-5, P2-7
  // =========================================================================
  function createFullBackgroundHarness(customFetch) {
    let msgListener = null;
    let removedListener = null;
    let updatedListener = null;
    const sessionStore = {};
    const tabMessages = [];
    const openTabs = [{ id: 10 }, { id: 20 }];
    const fetchCalls = [];

    const chromeMock = {
      runtime: {
        lastError: null,
        onMessage: { addListener(fn) { msgListener = fn; } }
      },
      storage: {
        session: {
          get(defaults, cb) {
            const out = {};
            for (const key of Object.keys(defaults)) {
              out[key] = Object.prototype.hasOwnProperty.call(sessionStore, key) ? sessionStore[key] : defaults[key];
            }
            cb(out);
          },
          set(obj, cb) {
            Object.assign(sessionStore, obj);
            if (cb) cb();
          },
          remove(key, cb) {
            delete sessionStore[key];
            if (cb) cb();
          }
        }
      },
      tabs: {
        onRemoved: { addListener(fn) { removedListener = fn; } },
        onUpdated: { addListener(fn) { updatedListener = fn; } },
        query(_q, cb) { cb(openTabs.slice()); },
        sendMessage(tabId, msg, cb) {
          tabMessages.push({ tabId, msg });
          if (cb) cb({ ok: true });
        }
      }
    };

    const ctx = vm.createContext({
      chrome: chromeMock,
      AbortController,
      TextEncoder,
      URL,
      setTimeout,
      clearTimeout,
      fetch: async (url, options) => {
        fetchCalls.push({ url, options });
        return customFetch(url, options);
      }
    });
    ctx.importScripts = (file) => vm.runInContext(fs.readFileSync(path.join(__dirname, file), "utf8"), ctx);
    vm.runInContext(fs.readFileSync(path.join(__dirname, "background.js"), "utf8"), ctx);

    return {
      send(message, sender = {}) {
        return new Promise((resolve) => {
          const isAsync = msgListener(message, sender, resolve);
          assert.equal(isAsync, true);
        });
      },
      triggerRemoved(tabId) { removedListener(tabId); },
      triggerUpdated(tabId, changeInfo) { updatedListener(tabId, changeInfo); },
      sessionStore,
      tabMessages,
      fetchCalls
    };
  }

  // 1. P1-EXT-1: Unified sidecar storage per tabId + session restore + tab removal/navigation cleanup
  {
    const h = createFullBackgroundHarness(async () => ({ ok: true, status: 200, json: async () => ({}) }));
    const saved = await h.send(
      { type: "set-sidecar", tabId: 10, sidecar: { name: "ep1.srt", text: "1\n00:00:01,000 --> 00:00:02,000\nHello" } }
    );
    assert.equal(saved.ok, true);
    assert.equal(h.sessionStore.videoSidecarTab_10.name, "ep1.srt");

    const loadedByContent = await h.send({ type: "get-sidecar" }, { tab: { id: 10 } });
    assert.equal(loadedByContent.ok, true);
    assert.equal(loadedByContent.sidecar.name, "ep1.srt");

    // Simulate SW restart: preload sessionStore for tab 33 not yet in memory Map
    h.sessionStore.videoSidecarTab_33 = { name: "restored.vtt", text: "WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nHi" };
    const restored = await h.send({ type: "get-sidecar" }, { tab: { id: 33 } });
    assert.equal(restored.sidecar.name, "restored.vtt");

    // Navigation (status: "loading" without url) clears tab sidecar
    h.triggerUpdated(10, { status: "loading" });
    assert.equal(h.sessionStore.videoSidecarTab_10, undefined);
    const afterNav = await h.send({ type: "get-sidecar", tabId: 10 });
    assert.equal(afterNav.sidecar, null);

    // Tab close clears tab sidecar
    h.triggerRemoved(33);
    assert.equal(h.sessionStore.videoSidecarTab_33, undefined);
  }

  // 2. P1-EXT-2: set-video-translate forwards 503/429 HTTP status + server JSON error/code
  {
    let nextStatus = 503;
    let nextBody = { error: "inactive", code: "translator_inactive" };
    const h = createFullBackgroundHarness(async () => ({
      ok: nextStatus >= 200 && nextStatus < 300,
      status: nextStatus,
      json: async () => nextBody
    }));
    const res503 = await h.send({ type: "set-video-translate", enabled: true });
    assert.equal(res503.ok, false);
    assert.equal(res503.status, 503);
    assert.equal(res503.error, "inactive");
    assert.equal(res503.code, "translator_inactive");

    nextStatus = 429;
    nextBody = { error: "too many requests", code: "rate_limited" };
    const res429 = await h.send({ type: "set-video-translate", enabled: true });
    assert.equal(res429.ok, false);
    assert.equal(res429.status, 429);
    assert.equal(res429.code, "rate_limited");
  }

  // 3. P1-EXT-3: ASR Set<tabId> lease — background/muted tab needed:false never kills active tab;
  // only empty->non-empty sends needed:true and non-empty->empty (incl. tabs.onRemoved) sends needed:false.
  {
    const asrBodies = [];
    const h = createFullBackgroundHarness(async (url, options) => {
      if (url.endsWith("/video-asr")) {
        asrBodies.push(JSON.parse(options.body));
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, enabled: true, running: true, status: "running", cues: [] })
        };
      }
      return { ok: true, status: 200, json: async () => ({}) };
    });

    const tab1 = { tab: { id: 101, url: "https://video.example/1", active: true, audible: true, mutedInfo: { muted: false } } };
    const tab2 = { tab: { id: 102, url: "https://video.example/2", active: true, audible: true, mutedInfo: { muted: false } } };
    const mutedTab = { tab: { id: 103, url: "https://video.example/3", active: false, audible: false, mutedInfo: { muted: true } } };

    // First active tab transitions empty -> non-empty: sends needed:true
    await h.send({ type: "video-asr", needed: true }, tab1);
    assert.deepEqual(asrBodies, [{ needed: true }]);

    // Subsequent poll from tab1 stays non-empty: sends {} (poll only)
    await h.send({ type: "video-asr", needed: true }, tab1);
    assert.deepEqual(asrBodies, [{ needed: true }, {}]);

    // Muted/background tab sending needed:false MUST NOT stop desktop ASR!
    const mutedStop = await h.send({ type: "video-asr", needed: false }, mutedTab);
    assert.equal(mutedStop.needed, false);
    assert.equal(asrBodies.length, 2, "unrelated tab needed:false does not post needed:false to desktop");

    // Second active tab joins lease; tab1 leaving does NOT stop ASR while tab2 remains
    await h.send({ type: "video-asr", needed: true }, tab2);
    assert.deepEqual(asrBodies[2], {});
    await h.send({ type: "video-asr", needed: false }, tab1);
    assert.equal(asrBodies.length, 3, "tab1 stop does not kill tab2 ASR lease");

    // Closing last active tab (tab2) transitions non-empty -> empty: posts needed:false!
    h.triggerRemoved(102);
    await new Promise((r) => setTimeout(r, 10));
    assert.deepEqual(asrBodies[3], { needed: false });
  }

  // 4. P1-EXT-5 & P2-7: tabs.onUpdated status:"loading" aborts in-flight fetch via AbortController,
  // lane isolation prevents video from sharing page lane, and multi-tab shared flight survives 1 tab closing.
  {
    const pendingFetches = [];
    const h = createFullBackgroundHarness((url, options) => {
      if (url.endsWith("/translate")) {
        return new Promise((resolve, reject) => {
          const entry = { body: JSON.parse(options.body), signal: options.signal, resolve, reject };
          pendingFetches.push(entry);
          if (options.signal) {
            options.signal.addEventListener("abort", () => reject(new Error("aborted")));
          }
        });
      }
      return Promise.resolve({ ok: true, status: 200, json: async () => ({}) });
    });

    const senderA = { tab: { id: 501, url: "https://docs.example/a" } };
    const senderB = { tab: { id: 502, url: "https://docs.example/b" } };

    // Shared inFlightTranslations across tab 501 & tab 502 (same origin + same lane)
    const pA = h.send({ type: "translate", texts: ["SharedText"], lane: "page" }, senderA);
    const pB = h.send({ type: "translate", texts: ["SharedText"], lane: "page" }, senderB);
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(pendingFetches.length, 1, "two tabs with same lane & text share one in-flight fetch");

    // Video lane with identical text does NOT coalesce onto page lane!
    const pVideo = h.send({ type: "translate", texts: ["SharedText"], lane: "video" }, senderB);

    // Tab 501 navigates (status: "loading", NO url): cancels ONLY tab 501, does NOT abort fetch for tab 502!
    h.triggerUpdated(501, { status: "loading" });
    const resA = await pA;
    assert.equal(resA.error, "tab cancelled");
    assert.equal(pendingFetches[0].signal.aborted, false, "shared fetch stays alive for tab 502");

    // Resolve shared fetch -> tab 502 succeeds!
    pendingFetches[0].resolve({ ok: true, status: 200, json: async () => ({ translations: ["共享文本"], retry: [] }) });
    const resB = await pB;
    assert.deepEqual(Array.from(resB.translations), ["共享文本"]);

    // Wait for video lane fetch to start (distinct lane didn't coalesce onto page lane, now runs)
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(pendingFetches.length, 2, "video lane enqueued separately from page lane");
    // Now tab 502 closes -> sole owner of video fetch -> AbortController immediately aborts in-flight fetch!
    h.triggerRemoved(502);
    assert.equal(pendingFetches[1].signal.aborted, true, "sole owner close aborts in-flight fetch");
    const resVideo = await pVideo;
    assert.equal(resVideo.error, "tab cancelled");
  }

  // 5. P2-7: cacheRevision increment in /health clears background cache and broadcasts clear-cache to tabs
  {
    let rev = 1;
    let translateCount = 0;
    const h = createFullBackgroundHarness(async (url) => {
      if (url.endsWith("/health")) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            videoTranslateEnabled: true,
            autoTranslateEnabled: true,
            backendReady: true,
            videoAsrStatus: "idle",
            cacheRevision: rev
          })
        };
      }
      translateCount++;
      return {
        ok: true,
        status: 200,
        json: async () => ({ translations: ["译文-" + translateCount], retry: [] })
      };
    });

    const sender = { tab: { id: 10, url: "https://news.example/story" } };
    const ping1 = await h.send({ type: "ping" });
    assert.equal(ping1.cacheRevision, 1);

    const t1 = await h.send({ type: "translate", texts: ["Breaking"], sourceLanguage: "en" }, sender);
    assert.deepEqual(Array.from(t1.translations), ["译文-1"]);
    const t1Cached = await h.send({ type: "translate", texts: ["Breaking"], sourceLanguage: "en" }, sender);
    assert.deepEqual(Array.from(t1Cached.translations), ["译文-1"]);
    assert.equal(translateCount, 1);

    // Desktop bumps cacheRevision to 2 -> clears background cache & broadcasts clear-cache to all tabs
    rev = 2;
    const ping2 = await h.send({ type: "ping" });
    assert.equal(ping2.cacheRevision, 2);
    assert.equal(h.tabMessages.filter((m) => m.msg && m.msg.type === "clear-cache" && m.msg.cacheRevision === 2).length, 2);

    const t2 = await h.send({ type: "translate", texts: ["Breaking"], sourceLanguage: "en" }, sender);
    assert.deepEqual(Array.from(t2.translations), ["译文-2"]);
    assert.equal(translateCount, 2, "background cache cleared on cacheRevision bump");
  }

  console.log("extension/background.test.js ok");
})().catch(error => { console.error(error); process.exitCode = 1; });
