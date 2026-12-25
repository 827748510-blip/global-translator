// Global Translator Bridge — content script.
// Extracts visible text nodes in any language, asks the desktop app (via the
// background worker) for translations and replaces the DOM text in place.
// Restores original source text immediately when toggled off.
(() => {
  const SKIPPED_TAGS = new Set([
    "SCRIPT", "STYLE", "NOSCRIPT", "CODE", "PRE", "TEXTAREA",
    "SVG", "MATH", "CANVAS", "VIDEO", "AUDIO", "IFRAME",
    "KBD", "SAMP", "VAR", "OPTION"
  ]);
  const ICON_CLASS_RE = /(?:^|\s)(?:material-icons(?:-[\w-]+)?|material-symbols(?:-[\w-]+)?|google-symbols|google-material-icons|fa|fas|far|fab|fal|fad|fa-[\w-]+|codicon|codicon-[\w-]+|iconfont|icon-font|ri-[\w-]+|bi|bi-[\w-]+|ti-[\w-]+|lucide|lucide-[\w-]+|anticon|el-icon[\w-]*|glyphicon[\w-]*|ion-[\w-]+|feather-[\w-]+|octicon[\w-]*|svg-inline--fa)(?:\s|$)/i;
  const ICON_LIGATURE_TEXT_RE = /^[a-z0-9_ -]{1,32}$/i;
  const NO_TRANSLATE_SELECTOR = '[translate="no"], [translate="NO"], .notranslate, [data-notranslate]';
  // Keep this aligned with TranslationCoordinator.localPageTextBatchSize.
  const CHUNK_SIZE = 3;
  const MAX_PER_ROUND = 120;
  const MAX_DEFERRED_PER_ROUND = 12;
  const MAX_ROUNDS = 5;
  const OBSERVER_DEBOUNCE_MS = 800;
  const SCROLL_THROTTLE_MS = 250;
  const ELIGIBILITY_CACHE_MS = 1200;
  const RETRY_INITIAL_MS = 1500;
  const RETRY_MAX_MS = 15000;
  const MAX_TEXT_CACHE = 2000;
  const MAX_SHADOW_DEPTH = 6;

  // id -> { node, source, translation, sourceLanguage, retryUntil }
  const store = { entries: new Map(), next: 0 };
  const nodeIds = typeof WeakMap !== "undefined" ? new WeakMap() : null;
  const eligibilityCache = typeof WeakMap !== "undefined" ? new WeakMap() : null;
  const observedOffscreen = typeof WeakSet !== "undefined" ? new WeakSet() : null;
  const textCache = new Map();
  let enabled = true;
  let running = false;
  let mutatingOwnDom = false;
  let observer = null;
  let intersectionObserver = null;
  let scrollBound = false;
  let scrollThrottleTimer = null;
  let debounceTimer = null;
  let retryTimer = null;
  let retryDelay = RETRY_INITIAL_MS;
  let retryPending = false;
  let layoutEpoch = 0;

  function textOf(node) {
    return (node.nodeValue || "").trim();
  }

  function cacheGet(key) {
    if (!textCache.has(key)) return undefined;
    const value = textCache.get(key);
    textCache.delete(key);
    textCache.set(key, value);
    return value;
  }

  function cacheSet(key, value) {
    if (typeof value !== "string" || !value) return;
    if (textCache.has(key)) {
      textCache.delete(key);
    } else if (textCache.size >= MAX_TEXT_CACHE) {
      const oldest = textCache.keys().next().value;
      if (oldest !== undefined) textCache.delete(oldest);
    }
    textCache.set(key, value);
  }

  function drainOwnMutations() {
    if (observer && typeof observer.takeRecords === "function") {
      try { observer.takeRecords(); } catch (_error) {}
    }
  }

  function pageLanguage() {
    return GlobalTranslatorTextFilter.normalizeSourceLanguage(
      (document.documentElement && document.documentElement.lang) || ""
    );
  }

  function hasIconClass(element) {
    if (!element) return false;
    const rawClass = typeof element.className === "string"
      ? element.className
      : (element.getAttribute ? element.getAttribute("class") : "");
    return typeof rawClass === "string" && rawClass.length > 0 && ICON_CLASS_RE.test(rawClass);
  }

  function isNoTranslateElement(element) {
    if (!element) return false;
    if (element.translate === false) return true;
    if (element.getAttribute) {
      const translateAttr = String(element.getAttribute("translate") || "").toLowerCase();
      if (translateAttr === "no") return true;
    }
    if (element.classList && element.classList.contains("notranslate")) return true;
    return Boolean(element.closest && element.closest(NO_TRANSLATE_SELECTOR));
  }

  function isAriaHiddenIconElement(element, text) {
    if (!element || !element.getAttribute) return false;
    if (element.getAttribute("aria-hidden") !== "true") return false;
    const sample = String(text || (element.textContent || "")).trim();
    if (!sample) return true;
    if (/[\u3400-\u9FFF\u3040-\u30FF\u1100-\u11FF\uAC00-\uD7AF]/.test(sample)) return false;
    if (!ICON_LIGATURE_TEXT_RE.test(sample)) return false;
    const words = sample.split(/\s+/).filter(Boolean);
    return words.length <= 2;
  }

  function shouldSkipElement(element, text) {
    if (!element) return true;
    if (SKIPPED_TAGS.has(element.tagName)) return true;
    if (element.isContentEditable) return true;
    if (isNoTranslateElement(element)) return true;
    if (hasIconClass(element)) return true;
    if (isAriaHiddenIconElement(element, text)) return true;
    if (element.closest && element.closest('[contenteditable="true"], [contenteditable=""]')) return true;
    if (element.closest && element.closest("[data-gt-video-translate], .ytp-caption-window-container, .ytp-caption-segment, .caption-window")) return true;
    return false;
  }

  function measureEligibility(element, now) {
    if (eligibilityCache) {
      const cached = eligibilityCache.get(element);
      if (cached && (now - cached.ts) < ELIGIBILITY_CACHE_MS) {
        if (cached.result === null) return null;
        if (cached.epoch === layoutEpoch) return cached.result;
      }
    }
    const rect = element.getBoundingClientRect();
    if (rect.width < 4 || rect.height < 4) {
      if (eligibilityCache) eligibilityCache.set(element, { ts: now, epoch: layoutEpoch, result: null });
      return null;
    }
    const style = getComputedStyle(element);
    if (style.visibility === "hidden" || style.display === "none" || Number(style.opacity) === 0) {
      if (eligibilityCache) eligibilityCache.set(element, { ts: now, epoch: layoutEpoch, result: null });
      return null;
    }
    if (typeof GlobalTranslatorTextFilter.isIconFontFamily === "function" &&
        GlobalTranslatorTextFilter.isIconFontFamily(style.fontFamily)) {
      if (eligibilityCache) eligibilityCache.set(element, { ts: now, epoch: layoutEpoch, result: null });
      return null;
    }
    const vh = typeof window !== "undefined" ? (window.innerHeight || 0) : 0;
    const hasVerticalCoords = Number.isFinite(rect.top) && Number.isFinite(rect.bottom);
    const inViewport = vh <= 0 || !hasVerticalCoords || (rect.bottom >= 0 && rect.top <= vh);
    const nearViewport = vh <= 0 || !hasVerticalCoords || (rect.bottom >= -vh * 0.5 && rect.top <= vh * 2.0);
    const result = { inViewport, nearViewport };
    if (eligibilityCache) eligibilityCache.set(element, { ts: now, epoch: layoutEpoch, result });
    return result;
  }

  function observeOffscreenElement(element) {
    if (!intersectionObserver || !element || !observedOffscreen) return;
    if (observedOffscreen.has(element)) return;
    try {
      observedOffscreen.add(element);
      intersectionObserver.observe(element);
    } catch (_error) {}
  }

  function pruneDisconnectedEntries() {
    for (const [id, entry] of store.entries) {
      if (!entry.node || !entry.node.isConnected) {
        store.entries.delete(id);
      }
    }
  }

  function peekEntry(node) {
    if (nodeIds) {
      const existing = nodeIds.get(node);
      return existing ? store.entries.get(existing) || null : null;
    }
    for (const entry of store.entries.values()) {
      if (entry.node === node) return entry;
    }
    return null;
  }

  function nodeId(node) {
    if (nodeIds) {
      const existing = nodeIds.get(node);
      if (existing && store.entries.has(existing)) return existing;
      const id = String(store.next++);
      nodeIds.set(node, id);
      store.entries.set(id, { node, source: null, translation: null, sourceLanguage: undefined, retryUntil: 0 });
      return id;
    }
    for (const [id, entry] of store.entries) {
      if (entry.node === node) return id;
    }
    const id = String(store.next++);
    store.entries.set(id, { node, source: null, translation: null, sourceLanguage: undefined, retryUntil: 0 });
    return id;
  }

  function makeWalker(root, onShadowRoot) {
    const canFilterElements = typeof NodeFilter !== "undefined" &&
      typeof NodeFilter.SHOW_ELEMENT === "number" &&
      typeof NodeFilter.FILTER_REJECT === "number" &&
      typeof NodeFilter.FILTER_ACCEPT === "number" &&
      typeof NodeFilter.FILTER_SKIP === "number";
    if (!canFilterElements) {
      return document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    }
    return document.createTreeWalker(
      root,
      NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT,
      {
        acceptNode(node) {
          if (node.nodeType === 1) {
            if (SKIPPED_TAGS.has(node.tagName) || node.isContentEditable || isNoTranslateElement(node) || hasIconClass(node)) {
              return NodeFilter.FILTER_REJECT;
            }
            if (node.hasAttribute && (node.hasAttribute("data-gt-video-translate") || node.hasAttribute("contenteditable"))) {
              const ce = node.getAttribute("contenteditable");
              if (node.hasAttribute("data-gt-video-translate") || ce === "true" || ce === "") {
                return NodeFilter.FILTER_REJECT;
              }
            }
            if (
              node.classList &&
              (node.classList.contains("ytp-caption-window-container") ||
                node.classList.contains("ytp-caption-segment") ||
                node.classList.contains("caption-window"))
            ) {
              return NodeFilter.FILTER_REJECT;
            }
            if (node.shadowRoot && typeof onShadowRoot === "function") {
              onShadowRoot(node.shadowRoot);
            }
            return NodeFilter.FILTER_SKIP;
          }
          return NodeFilter.FILTER_ACCEPT;
        }
      }
    );
  }

  function parentElementOf(node) {
    if (!node) return null;
    if (node.parentElement) return node.parentElement;
    if (node.parentNode && node.parentNode.host) return node.parentNode.host;
    return null;
  }

  function filterSegmentsForSimplifiedPage(segments, sourceLanguage) {
    const kept = [];
    for (let i = 0; i < segments.length; i++) {
      const seg = segments[i];
      if (GlobalTranslatorTextFilter.shouldSendForPageTranslate(seg.source, sourceLanguage, { likelySimplifiedChinesePage: true })) {
        kept.push(seg);
      } else if (seg.item) {
        seg.item.remaining--;
      }
    }
    return kept;
  }

  // Two-phase extract: read DOM & collect cached re-applications first, then
  // write all cached translations in one batch so reads and writes never interleave.
  function extract(sourceLanguage) {
    const now = Date.now();
    const viewportResults = [];
    const deferredResults = [];
    const cacheReapply = [];
    const samples = [];
    const root = document.body || document.documentElement;
    if (!root) return { segments: [], effectiveSourceLanguage: sourceLanguage };

    const rootQueue = [{ node: root, depth: 0 }];
    const visitedRoots = new Set([root]);
    let stopScanning = false;

    while (rootQueue.length > 0 && !stopScanning) {
      const current = rootQueue.shift();
      const walker = makeWalker(current.node, (shadowRoot) => {
        if (!shadowRoot || current.depth >= MAX_SHADOW_DEPTH || visitedRoots.has(shadowRoot)) return;
        visitedRoots.add(shadowRoot);
        rootQueue.push({ node: shadowRoot, depth: current.depth + 1 });
      });
      let node;
      while ((node = walker.nextNode())) {
        const text = textOf(node);
        if (text.length < 2) continue;
        const parentEl = parentElementOf(node);
        const existingEntry = peekEntry(node);
        if (samples.length < 60 && !shouldSkipElement(parentEl, text)) {
          const sampleText = existingEntry && existingEntry.translation === text && existingEntry.source
            ? existingEntry.source
            : text;
          samples.push(sampleText);
        }
        if (existingEntry) {
          const sameLang = existingEntry.sourceLanguage === sourceLanguage;
          if (sameLang) {
            if (existingEntry.translation === text) continue;
            if (existingEntry.source === text && existingEntry.translation) {
              cacheReapply.push({
                node,
                text,
                translation: existingEntry.translation,
                sources: [text]
              });
              continue;
            }
            if (existingEntry.source === text) continue;
            if (existingEntry.retryUntil && now < existingEntry.retryUntil) continue;
          } else {
            if (existingEntry.source && existingEntry.translation === text) {
              // Language tag changed while node holds old translation; restore before re-evaluating.
              mutatingOwnDom = true;
              try {
                node.nodeValue = node.nodeValue.replace(existingEntry.translation, () => existingEntry.source);
              } finally {
                drainOwnMutations();
                mutatingOwnDom = false;
              }
            }
            existingEntry.source = null;
            existingEntry.translation = null;
            existingEntry.sourceLanguage = sourceLanguage;
            existingEntry.retryUntil = 0;
          }
        }
        const currentText = textOf(node);
        if (currentText.length < 2) continue;
        if (shouldSkipElement(parentEl, currentText)) continue;

        const parts = currentText.split(/(\r\n|[\n\r\u2028\u2029])/);
        const segments = [];
        for (let index = 0; index < parts.length; index += 2) {
          const source = parts[index].trim();
          if (GlobalTranslatorTextFilter.shouldSendForPageTranslate(source, sourceLanguage)) {
            segments.push({ index, source });
          }
        }
        if (segments.length === 0) continue;

        const layout = measureEligibility(parentEl, now);
        if (!layout) continue;

        const id = nodeId(node);
        const entry = store.entries.get(id);
        let allCached = true;
        for (let i = 0; i < segments.length; i++) {
          const cached = cacheGet((sourceLanguage || "") + "\0" + segments[i].source);
          if (!cached) {
            allCached = false;
            break;
          }
        }
        if (allCached) {
          for (let i = 0; i < segments.length; i++) {
            const seg = segments[i];
            const cached = cacheGet((sourceLanguage || "") + "\0" + seg.source);
            parts[seg.index] = parts[seg.index].replace(seg.source, () => cached);
          }
          const translated = parts.join("");
          entry.source = currentText;
          entry.translation = translated === currentText ? null : translated;
          entry.sourceLanguage = sourceLanguage;
          entry.retryUntil = 0;
          if (entry.translation) {
            cacheReapply.push({
              node,
              text: currentText,
              translation: entry.translation,
              sources: segments.map((s) => s.source)
            });
          }
          continue;
        }

        if (!layout.inViewport) {
          if (!layout.nearViewport || deferredResults.length >= MAX_DEFERRED_PER_ROUND) {
            observeOffscreenElement(parentEl);
            continue;
          }
        }

        const item = { id, text: currentText, parts, remaining: segments.length, retry: false };
        const target = layout.inViewport ? viewportResults : deferredResults;
        for (const segment of segments) {
          target.push({ item, ...segment });
        }
        if (viewportResults.length >= MAX_PER_ROUND) {
          stopScanning = true;
          break;
        }
      }
    }

    const likelySimplified =
      typeof GlobalTranslatorTextFilter.isLikelySimplifiedChinesePage === "function" &&
      GlobalTranslatorTextFilter.isLikelySimplifiedChinesePage(samples, sourceLanguage);

    let effectiveSourceLanguage = sourceLanguage;
    let finalViewport = viewportResults;
    let finalDeferred = deferredResults;
    let finalCacheReapply = cacheReapply;

    if (likelySimplified) {
      if (typeof GlobalTranslatorTextFilter.isForeignCJKPage === "function" &&
          GlobalTranslatorTextFilter.isForeignCJKPage(sourceLanguage)) {
        effectiveSourceLanguage = undefined;
      }
      finalViewport = filterSegmentsForSimplifiedPage(viewportResults, sourceLanguage);
      finalDeferred = filterSegmentsForSimplifiedPage(deferredResults, sourceLanguage);
      finalCacheReapply = cacheReapply.filter((entry) => {
        const sources = Array.isArray(entry.sources) ? entry.sources : [entry.text];
        return sources.some((src) =>
          GlobalTranslatorTextFilter.shouldSendForPageTranslate(src, sourceLanguage, { likelySimplifiedChinesePage: true })
        );
      });
    }

    if (finalCacheReapply.length > 0) {
      mutatingOwnDom = true;
      try {
        for (const item of finalCacheReapply) {
          item.node.nodeValue = item.node.nodeValue.replace(item.text, () => item.translation);
        }
      } finally {
        drainOwnMutations();
        mutatingOwnDom = false;
      }
    }

    if (finalViewport.length >= MAX_PER_ROUND) {
      return {
        segments: finalViewport.slice(0, MAX_PER_ROUND),
        effectiveSourceLanguage
      };
    }
    const deferredQuota = Math.min(MAX_DEFERRED_PER_ROUND, MAX_PER_ROUND - finalViewport.length);
    return {
      segments: finalViewport.concat(finalDeferred.slice(0, deferredQuota)),
      effectiveSourceLanguage
    };
  }

  function translateChunk(texts, sourceLanguage) {
    return new Promise((resolve) => {
      chrome.runtime.sendMessage({ type: "translate", texts, sourceLanguage }, (response) => {
        if (chrome.runtime.lastError || !response || response.error) {
          resolve(null);
          return;
        }
        resolve({
          translations: response.translations || [],
          retry: Array.isArray(response.retry) ? response.retry : []
        });
      });
    });
  }

  function apply(segments, translations, retryIndexes, sourceLanguage, cacheLanguage) {
    const retry = new Set(retryIndexes || []);
    const writes = [];
    const cacheLang = cacheLanguage !== undefined ? cacheLanguage : sourceLanguage;
    for (let i = 0; i < segments.length; i++) {
      const { item, index, source } = segments[i];
      const rawTranslation = translations[i];
      const translation = typeof rawTranslation === "string" ? rawTranslation.trim() : "";
      if (retry.has(i)) {
        item.retry = true;
      } else if (translation) {
        if (cacheLang !== undefined) {
          cacheSet((cacheLang || "") + "\0" + source, translation);
        } else {
          cacheSet("\0" + source, translation);
        }
        item.parts[index] = item.parts[index].replace(source, () => translation);
      }

      item.remaining--;
      if (item.remaining !== 0) continue;
      const entry = store.entries.get(item.id);
      if (item.retry) {
        if (entry) entry.retryUntil = Date.now() + Math.max(0, retryDelay - 50);
        continue;
      }
      const node = entry && entry.node;
      if (!node || !node.isConnected || textOf(node) !== item.text) continue;
      const translated = item.parts.join("");
      entry.source = item.text;
      entry.translation = translated === item.text ? null : translated;
      entry.sourceLanguage = cacheLang;
      entry.retryUntil = 0;
      if (entry.translation) {
        writes.push({ node, original: item.text, translated });
      }
    }
    if (writes.length > 0) {
      mutatingOwnDom = true;
      try {
        for (const w of writes) {
          w.node.nodeValue = w.node.nodeValue.replace(w.original, () => w.translated);
        }
      } finally {
        drainOwnMutations();
        mutatingOwnDom = false;
      }
    }
  }

  function restoreAll(resetEntries) {
    mutatingOwnDom = true;
    try {
      for (const [id, entry] of store.entries) {
        const node = entry && entry.node;
        if (!node || !node.isConnected) {
          store.entries.delete(id);
          continue;
        }
        if (entry.source && entry.translation && textOf(node) === entry.translation) {
          node.nodeValue = node.nodeValue.replace(entry.translation, () => entry.source);
        }
        if (resetEntries) {
          entry.source = null;
          entry.translation = null;
          entry.sourceLanguage = undefined;
          entry.retryUntil = 0;
        }
      }
    } finally {
      drainOwnMutations();
      mutatingOwnDom = false;
    }
  }

  function clearAllCaches() {
    textCache.clear();
    restoreAll(true);
    if (enabled && document.visibilityState === "visible") {
      retryDelay = RETRY_INITIAL_MS;
      scheduleRun();
    }
  }

  async function translateChunkDedup(chunk, sourceLanguage) {
    const uniqueTexts = [];
    const slotMap = new Map();
    const indices = new Array(chunk.length);
    for (let i = 0; i < chunk.length; i++) {
      const src = chunk[i].source;
      let idx = slotMap.get(src);
      if (idx === undefined) {
        idx = uniqueTexts.length;
        uniqueTexts.push(src);
        slotMap.set(src, idx);
      }
      indices[i] = idx;
    }
    const result = await translateChunk(uniqueTexts, sourceLanguage);
    if (!result) return null;
    const retrySet = new Set(result.retry || []);
    const expandedTranslations = new Array(chunk.length);
    const expandedRetry = [];
    for (let i = 0; i < chunk.length; i++) {
      const idx = indices[i];
      if (retrySet.has(idx)) {
        expandedTranslations[i] = "";
        expandedRetry.push(i);
      } else {
        expandedTranslations[i] = result.translations[idx];
      }
    }
    return { translations: expandedTranslations, retry: expandedRetry };
  }

  async function run() {
    if (!enabled || running) return;
    if (document.visibilityState !== "visible") return;
    running = true;
    try {
      pruneDisconnectedEntries();
      for (let round = 0; round < MAX_ROUNDS; round++) {
        if (!enabled || document.visibilityState !== "visible") break;
        const sourceLanguage = pageLanguage();
        const extracted = extract(sourceLanguage);
        const segments = extracted.segments;
        const requestLanguage = extracted.effectiveSourceLanguage;
        if (segments.length === 0) break;
        for (let offset = 0; offset < segments.length; offset += CHUNK_SIZE) {
          const chunk = segments.slice(offset, offset + CHUNK_SIZE);
          const result = await translateChunkDedup(chunk, requestLanguage);
          if (!enabled || document.visibilityState !== "visible") return;
          if (!result) {
            retryPending = true;
            return;
          }
          apply(chunk, result.translations, result.retry, requestLanguage, sourceLanguage);
          if (result.retry.length > 0) {
            retryPending = true;
          }
        }
      }
      if (!retryPending) retryDelay = RETRY_INITIAL_MS;
    } finally {
      running = false;
      if (retryPending && enabled && document.visibilityState === "visible") {
        retryPending = false;
        scheduleRetry();
      }
    }
  }

  function scheduleRun() {
    if (mutatingOwnDom || !enabled) return;
    if (debounceTimer) clearTimeout(debounceTimer);
    debounceTimer = setTimeout(run, OBSERVER_DEBOUNCE_MS);
  }

  function onScrollOrResize() {
    layoutEpoch++;
    if (!enabled || document.visibilityState !== "visible") return;
    if (scrollThrottleTimer) return;
    scrollThrottleTimer = setTimeout(() => {
      scrollThrottleTimer = null;
      if (!enabled || document.visibilityState !== "visible") return;
      if (running) {
        scheduleRun();
      } else {
        run();
      }
    }, SCROLL_THROTTLE_MS);
  }

  function scheduleRetry() {
    if (!enabled || retryTimer) return;
    const delay = retryDelay;
    retryDelay = Math.min(retryDelay * 2, RETRY_MAX_MS);
    retryTimer = setTimeout(() => {
      retryTimer = null;
      if (running) {
        retryPending = true;
        return;
      }
      run();
    }, delay);
  }

  function startObserver() {
    if (!observer) {
      observer = new MutationObserver(scheduleRun);
      observer.observe(document.body || document.documentElement, {
        childList: true,
        subtree: true,
        characterData: true
      });
    }
    if (!intersectionObserver && typeof IntersectionObserver === "function") {
      try {
        intersectionObserver = new IntersectionObserver((entries) => {
          let anyVisible = false;
          for (let i = 0; i < entries.length; i++) {
            const entry = entries[i];
            if (entry && entry.isIntersecting) {
              anyVisible = true;
              try { intersectionObserver.unobserve(entry.target); } catch (_error) {}
              if (observedOffscreen) observedOffscreen.delete(entry.target);
            }
          }
          if (anyVisible && enabled && document.visibilityState === "visible") {
            layoutEpoch++;
            scheduleRun();
          }
        }, { rootMargin: "300px 0px" });
      } catch (_error) {
        intersectionObserver = null;
      }
    }
    if (!scrollBound && typeof window !== "undefined" && typeof window.addEventListener === "function") {
      scrollBound = true;
      window.addEventListener("scroll", onScrollOrResize, { capture: true, passive: true });
      window.addEventListener("resize", onScrollOrResize, { passive: true });
    }
  }

  function stopObserver() {
    if (observer) observer.disconnect();
    observer = null;
    if (intersectionObserver) {
      try { intersectionObserver.disconnect(); } catch (_error) {}
      intersectionObserver = null;
    }
    if (scrollBound && typeof window !== "undefined" && typeof window.removeEventListener === "function") {
      scrollBound = false;
      window.removeEventListener("scroll", onScrollOrResize, { capture: true });
      window.removeEventListener("resize", onScrollOrResize);
    }
    if (scrollThrottleTimer) clearTimeout(scrollThrottleTimer);
    scrollThrottleTimer = null;
    if (debounceTimer) clearTimeout(debounceTimer);
    debounceTimer = null;
    if (retryTimer) clearTimeout(retryTimer);
    retryTimer = null;
    retryPending = false;
  }

  chrome.storage.local.get({ enabled: true }, (prefs) => {
    enabled = prefs.enabled !== false;
    if (enabled) {
      startObserver();
      run();
    }
  });

  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== "local" || !("enabled" in changes)) return;
    enabled = changes.enabled.newValue !== false;
    if (enabled) {
      startObserver();
      retryDelay = RETRY_INITIAL_MS;
      run();
    } else {
      stopObserver();
      restoreAll(false);
    }
  });

  if (chrome.runtime && chrome.runtime.onMessage && typeof chrome.runtime.onMessage.addListener === "function") {
    chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
      if (!message || typeof message !== "object") return false;
      if (message.type === "clear-cache") {
        clearAllCaches();
        if (typeof sendResponse === "function") sendResponse({ ok: true });
        return false;
      }
      return false;
    });
  }

  document.addEventListener("visibilitychange", () => {
    if (!enabled || document.visibilityState !== "visible") return;
    retryDelay = RETRY_INITIAL_MS;
    scheduleRun();
  });

  if (typeof window !== "undefined" && typeof window.addEventListener === "function") {
    window.addEventListener("pagehide", () => {
      stopObserver();
      try {
        chrome.runtime.sendMessage({ type: "cancel-tab" }, () => {
          void (chrome.runtime && chrome.runtime.lastError);
        });
      } catch (_error) {}
    });
  }
})();
