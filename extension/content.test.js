#!/usr/bin/env node
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

function makeTextNode(text) {
  return {
    nodeType: 3,
    nodeValue: text,
    isConnected: true,
    parentElement: {
      tagName: "P",
      closest() { return null; },
      getBoundingClientRect() { return { width: 120, height: 20 }; }
    }
  };
}

(async () => {
  const textNode = makeTextNode("Hello world");
  const storageListeners = [];
  let messageHandler = null;
  let visibility = "visible";

  class FakeMutationObserver {
    constructor(cb) { this.cb = cb; }
    observe() {}
    disconnect() {}
  }

  const context = vm.createContext({
    GlobalTranslatorTextFilter: require("./text-filter.js"),
    MutationObserver: FakeMutationObserver,
    NodeFilter: { SHOW_TEXT: 4 },
    getComputedStyle() { return { visibility: "visible", display: "block", opacity: "1" }; },
    document: {
      documentElement: { lang: "en" },
      body: {},
      get visibilityState() { return visibility; },
      createTreeWalker() {
        let done = false;
        return {
          nextNode() {
            if (done) return null;
            done = true;
            return textNode;
          }
        };
      },
      addEventListener() {}
    },
    chrome: {
      storage: {
        local: {
          get(_defaults, cb) { cb({ enabled: true }); }
        },
        onChanged: {
          addListener(fn) { storageListeners.push(fn); }
        }
      },
      runtime: {
        lastError: null,
        sendMessage(msg, cb) {
          messageHandler = msg;
          setTimeout(() => cb({ translations: ["你好，世界"], retry: [] }), 0);
        }
      }
    },
    setTimeout,
    clearTimeout
  });

  vm.runInContext(fs.readFileSync(path.join(__dirname, "content.js"), "utf8"), context);
  await new Promise((r) => setTimeout(r, 30));
  assert.ok(messageHandler && messageHandler.type === "translate");
  assert.equal(textNode.nodeValue, "你好，世界");

  // Disabling page translation restores the original text immediately.
  for (const listener of storageListeners) {
    listener({ enabled: { newValue: false } }, "local");
  }
  assert.equal(textNode.nodeValue, "Hello world");

  // Material Symbols / icon classes / translate="no" / aria-hidden icon spans are skipped,
  // and Simplified Chinese pages misdeclared as lang="en" send zero bridge requests.
  async function runDomFixture({ lang, nodes }) {
    const sentMessages = [];
    const ctx = vm.createContext({
      GlobalTranslatorTextFilter: require("./text-filter.js"),
      MutationObserver: FakeMutationObserver,
      NodeFilter: {
        SHOW_ELEMENT: 1,
        SHOW_TEXT: 4,
        FILTER_REJECT: 2,
        FILTER_ACCEPT: 1,
        FILTER_SKIP: 3
      },
      getComputedStyle(el) {
        return {
          visibility: "visible",
          display: "block",
          opacity: "1",
          fontFamily: el && el._fontFamily ? el._fontFamily : "Inter, sans-serif"
        };
      },
      document: {
        documentElement: { lang },
        body: {},
        visibilityState: "visible",
        createTreeWalker() {
          let idx = 0;
          return {
            nextNode() {
              if (idx >= nodes.length) return null;
              return nodes[idx++];
            }
          };
        },
        addEventListener() {}
      },
      chrome: {
        storage: {
          local: { get(_defaults, cb) { cb({ enabled: true }); } },
          onChanged: { addListener() {} }
        },
        runtime: {
          lastError: null,
          sendMessage(msg, cb) {
            sentMessages.push(msg);
            setTimeout(() => cb({ translations: msg.texts.map((t) => "译:" + t), retry: [] }), 0);
          }
        }
      },
      setTimeout,
      clearTimeout
    });
    vm.runInContext(fs.readFileSync(path.join(__dirname, "content.js"), "utf8"), ctx);
    await new Promise((r) => setTimeout(r, 30));
    return sentMessages;
  }

  function makeRichTextNode(text, opts = {}) {
    const parent = {
      tagName: opts.tagName || "SPAN",
      className: opts.className || "",
      translate: opts.translate !== undefined ? opts.translate : true,
      _fontFamily: opts.fontFamily || "",
      getAttribute(name) {
        if (name === "aria-hidden" && opts.ariaHidden) return "true";
        if (name === "translate" && opts.translateAttr) return opts.translateAttr;
        if (name === "class") return parent.className;
        return null;
      },
      closest(selector) {
        if (opts.noTranslateAncestor && selector.includes("notranslate")) return {};
        return null;
      },
      getBoundingClientRect() { return { width: 24, height: 24 }; }
    };
    return { nodeType: 3, nodeValue: text, isConnected: true, parentElement: parent };
  }

  const iconHome = makeRichTextNode("home", { className: "material-symbols-outlined", ariaHidden: true });
  const iconFontSpan = makeRichTextNode("delete", { fontFamily: '"Material Symbols Outlined"' });
  const noTransSpan = makeRichTextNode("Do not translate me", { noTranslateAncestor: true });
  const ariaIcon = makeRichTextNode("video_library", { ariaHidden: true });
  const realEnglish = makeRichTextNode("Create new project");
  const iconFilterMsgs = await runDomFixture({
    lang: "en",
    nodes: [iconHome, iconFontSpan, noTransSpan, ariaIcon, realEnglish]
  });
  assert.equal(iconFilterMsgs.length, 1);
  assert.deepEqual(Array.from(iconFilterMsgs[0].texts), ["Create new project"]);
  assert.equal(iconHome.nodeValue, "home");
  assert.equal(iconFontSpan.nodeValue, "delete");
  assert.equal(noTransSpan.nodeValue, "Do not translate me");
  assert.equal(ariaIcon.nodeValue, "video_library");
  assert.equal(realEnglish.nodeValue, "译:Create new project");

  const chinesePageNodes = [
    makeRichTextNode("所有媒体"),
    makeRichTextNode("图片"),
    makeRichTextNode("视频"),
    makeRichTextNode("角色"),
    makeRichTextNode("场景"),
    makeRichTextNode("上传的内容"),
    makeRichTextNode("创建工具"),
    makeRichTextNode("回收站"),
    makeRichTextNode("home", { fontFamily: '"Material Symbols Outlined"' }),
    makeRichTextNode("Flow")
  ];
  const chinesePageMsgs = await runDomFixture({ lang: "en", nodes: chinesePageNodes });
  assert.equal(chinesePageMsgs.length, 0, "misdeclared Simplified Chinese page sends zero translate calls");

  // P1-EXT-7: Chinese UI page (60+ Simplified Chinese UI nodes) with embedded English/Japanese/Korean/Russian
  // comments MUST still translate the foreign comments while skipping Chinese UI & brand words!
  const chineseUiWithComments = [];
  for (let i = 0; i < 65; i++) {
    chineseUiWithComments.push(makeRichTextNode("简体中文导航菜单项目" + i));
  }
  const brandNode = makeRichTextNode("GitHub");
  const enComment = makeRichTextNode("Please fix this race condition in the extension.");
  const jaComment = makeRichTextNode("とてもわかりやすい解説ありがとうございます");
  const koComment = makeRichTextNode("정말 유용한 정보네요 감사합니다");
  const ruComment = makeRichTextNode("Отличное объяснение, спасибо!");
  chineseUiWithComments.push(brandNode, enComment, jaComment, koComment, ruComment);

  const mixedMsgs = await runDomFixture({ lang: "zh-CN", nodes: chineseUiWithComments });
  const mixedSentTexts = mixedMsgs.flatMap((m) => m.texts);
  assert.ok(mixedSentTexts.includes("Please fix this race condition in the extension."), "English comment translated on Chinese UI page");
  assert.ok(mixedSentTexts.includes("とてもわかりやすい解説ありがとうございます"), "Japanese comment translated on Chinese UI page");
  assert.ok(mixedSentTexts.includes("정말 유용한 정보네요 감사합니다"), "Korean comment translated on Chinese UI page");
  assert.ok(mixedSentTexts.includes("Отличное объяснение, спасибо!"), "Russian comment translated on Chinese UI page");
  assert.ok(!mixedSentTexts.includes("GitHub"), "isolated Latin brand name skipped on Chinese UI page");
  assert.equal(enComment.nodeValue, "译:Please fix this race condition in the extension.");
  assert.equal(brandNode.nodeValue, "GitHub");

  // P2-1, P2-2, P2-7, P3: Offscreen quota convergence + scroll continuation, hidden element WeakMap cache,
  // clear-cache message, sourceLanguage change invalidation, and open Shadow DOM traversal.
  {
    let currentLang = "en";
    let runtimeMessageListener = null;
    const windowListeners = new Map();
    const sent = [];
    let hiddenRectCalls = 0;
    let scrolledDown = false;

    const hiddenParent = {
      tagName: "DIV",
      className: "",
      translate: true,
      getAttribute() { return null; },
      closest() { return null; },
      getBoundingClientRect() {
        hiddenRectCalls++;
        return { width: 0, height: 0, top: 0, bottom: 0 };
      }
    };
    const hiddenNode = { nodeType: 3, nodeValue: "Hidden text should cache null", isConnected: true, parentElement: hiddenParent };

    const farOffscreenNodes = [];
    for (let i = 0; i < 20; i++) {
      const idx = i;
      const parent = {
        tagName: "P",
        className: "",
        translate: true,
        getAttribute() { return null; },
        closest() { return null; },
        getBoundingClientRect() {
          const top = scrolledDown ? 100 + idx * 20 : 5000 + idx * 40;
          return { width: 200, height: 24, top, bottom: top + 24 };
        }
      };
      farOffscreenNodes.push({ nodeType: 3, nodeValue: "Far paragraph number " + idx, isConnected: true, parentElement: parent });
    }

    const kanjiNode = makeRichTextNode("日本");
    const shadowText = makeRichTextNode("Hello from open shadow DOM");
    const shadowRoot = { _isShadow: true, _nodes: [shadowText] };
    const shadowHost = {
      nodeType: 1,
      tagName: "MY-WIDGET",
      className: "",
      translate: true,
      shadowRoot,
      hasAttribute() { return false; },
      getAttribute() { return null; },
      closest() { return null; }
    };

    const lightNodes = [hiddenNode, kanjiNode, shadowHost, ...farOffscreenNodes];
    const observedTargets = [];

    class FakeIntersectionObserver {
      constructor(cb) { this.cb = cb; }
      observe(el) { observedTargets.push(el); }
      unobserve() {}
      disconnect() {}
    }

    const ctx = vm.createContext({
      GlobalTranslatorTextFilter: require("./text-filter.js"),
      MutationObserver: FakeMutationObserver,
      IntersectionObserver: FakeIntersectionObserver,
      NodeFilter: {
        SHOW_ELEMENT: 1,
        SHOW_TEXT: 4,
        FILTER_REJECT: 2,
        FILTER_ACCEPT: 1,
        FILTER_SKIP: 3
      },
      window: {
        innerHeight: 800,
        addEventListener(type, fn) {
          if (!windowListeners.has(type)) windowListeners.set(type, []);
          windowListeners.get(type).push(fn);
        },
        removeEventListener() {}
      },
      getComputedStyle() { return { visibility: "visible", display: "block", opacity: "1", fontFamily: "Inter" }; },
      document: {
        documentElement: {
          get lang() { return currentLang; },
          set lang(v) { currentLang = v; }
        },
        body: { _nodes: lightNodes },
        visibilityState: "visible",
        createTreeWalker(root, _what, filter) {
          const list = (root && root._nodes) || lightNodes;
          let idx = 0;
          return {
            nextNode() {
              while (idx < list.length) {
                const candidate = list[idx++];
                if (filter && typeof filter.acceptNode === "function") {
                  const res = filter.acceptNode(candidate);
                  if (res === 1) return candidate;
                  continue;
                }
                if (candidate.nodeType === 3) return candidate;
              }
              return null;
            }
          };
        },
        addEventListener() {}
      },
      chrome: {
        storage: {
          local: { get(_d, cb) { cb({ enabled: true }); } },
          onChanged: { addListener() {} }
        },
        runtime: {
          lastError: null,
          onMessage: { addListener(fn) { runtimeMessageListener = fn; } },
          sendMessage(msg, cb) {
            sent.push(msg);
            if (msg.type === "translate") {
              setTimeout(() => cb({ translations: msg.texts.map((t) => "译(" + (msg.sourceLanguage || "") + "):" + t), retry: [] }), 0);
            } else if (cb) {
              cb({ ok: true });
            }
          }
        }
      },
      setTimeout,
      clearTimeout
    });

    vm.runInContext(fs.readFileSync(path.join(__dirname, "content.js"), "utf8"), ctx);
    await new Promise((r) => setTimeout(r, 40));

    // Open Shadow DOM translated!
    assert.equal(shadowText.nodeValue, "译(en):Hello from open shadow DOM", "open Shadow DOM text is translated");
    // Far-offscreen nodes were NOT dumped into queue before scrolling, and were registered on IntersectionObserver!
    assert.equal(farOffscreenNodes[0].nodeValue, "Far paragraph number 0", "far offscreen waits for scroll");
    assert.ok(observedTargets.length > 0, "offscreen elements registered with IntersectionObserver");
    // Kanji-only "日本" skipped under lang="en"
    assert.equal(kanjiNode.nodeValue, "日本");

    const rectCallsAfterInitial = hiddenRectCalls;

    // P3: Switching lang from "en" to "ja" + scrolling down triggers translation of both "日本" and now-visible bottom nodes!
    currentLang = "ja";
    scrolledDown = true;
    for (const fn of (windowListeners.get("scroll") || [])) fn();
    await new Promise((r) => setTimeout(r, 320));
    assert.equal(kanjiNode.nodeValue, "译(ja):日本", "sourceLanguage change re-evaluates kanji node");
    assert.equal(farOffscreenNodes[0].nodeValue, "译(ja):Far paragraph number 0", "scroll continuation translates bottom of long page");
    // P2-2: Hidden element used WeakMap cache instead of re-measuring getBoundingClientRect within 1200ms TTL!
    assert.equal(hiddenRectCalls, rectCallsAfterInitial, "hidden element WeakMap cache avoids repeated layout measurement");

    // P2-7: clear-cache restores nodes and clears textCache, then re-translates on schedule!
    const sentBeforeClear = sent.length;
    let clearAck = null;
    runtimeMessageListener({ type: "clear-cache", cacheRevision: 2 }, {}, (res) => { clearAck = res; });
    assert.equal(clearAck && clearAck.ok, true);
    assert.equal(shadowText.nodeValue, "Hello from open shadow DOM", "clear-cache restores before re-translating");
    await new Promise((r) => setTimeout(r, 900));
    assert.ok(sent.length > sentBeforeClear, "clear-cache triggers fresh translation after cache clear");
  }

  console.log("extension/content.test.js ok");
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
