#!/usr/bin/env node
"use strict";

const filter = require("./text-filter");

function assertEqual(actual, expected, label) {
  if (actual !== expected) {
    throw new Error(label + ": expected " + expected + ", got " + actual);
  }
}

const skipPage = [
  "这是简体中文",
  "你好世界",
  "API 设置",
  "使用 SwiftUI 构建 macOS 应用",
  "A",
  "123,!?",
  "https://example.com/a",
  "name@example.com",
  "/Users/example/file.txt",
  "timeout_ms",
  "getUserProfile",
  "TranslationSession",
  "package.json U",
  ".gitignore",
  "0xDEADBEEF",
  "v1.2.3",
  "32 GB",
  "60 FPS",
  "Swift 6 + SwiftUI + ScreenCaptureKit"
];

const sendPage = [
  "Translate this sentence",
  "Hello world",
  "Open",
  "SAVE",
  "Apply Settings",
  "Visit https://example.com/help for instructions.",
  "Bonjour le monde",
  "Guten Morgen, wie geht es dir?",
  "Hola mundo",
  "こんにちは世界",
  "日本語のテキスト",
  "안녕하세요 세계",
  "Привет, мир",
  "مرحبا بالعالم",
  "שלום עולם",
  "Γειά σου κόσμε",
  "สวัสดีชาวโลก",
  "Xin chào thế giới",
  "नमस्ते दुनिया",
  "請使用本地模型"
];

for (const text of skipPage) {
  assertEqual(filter.shouldSendForPageTranslate(text), false, "skip " + JSON.stringify(text));
}
for (const text of sendPage) {
  assertEqual(filter.shouldSendForPageTranslate(text), true, "send " + JSON.stringify(text));
}

// Page language disambiguates kanji-only nodes: 日本 is Chinese when the page
// declares nothing, but Japanese when the page declares ja.
assertEqual(filter.shouldSendForPageTranslate("日本", "ja"), true, "kanji-only japanese page");
assertEqual(filter.shouldSendForPageTranslate("日本"), false, "kanji-only without page lang");
assertEqual(filter.shouldSendForPageTranslate("中文", "zh-TW"), true, "traditional page");
assertEqual(filter.shouldSendForPageTranslate("这是简体中文", "zh-CN"), false, "simplified page");
assertEqual(filter.shouldSendForPageTranslate("日本", "en"), false, "kanji with unrelated page lang");

assertEqual(filter.shouldTranslate("https://example.com/a"), false, "url");
assertEqual(filter.shouldTranslate("name@example.com"), false, "email");
assertEqual(filter.shouldTranslate("timeout_ms"), false, "snake");
assertEqual(filter.shouldTranslate("Hello world"), true, "sentence");

console.log("extension/text-filter.test.js ok");

for (const tag of ["ja", "JA-jp", "ko-KR", "zh-TW", "zh-Hant-HK"]) {
  assertEqual(filter.shouldSendForPageTranslate("切手", tag), true, "Han source context " + tag);
}
for (const tag of [undefined, "java", "ja!", "ja_JP", "ja\n", "zh-Hans-TW", "zh-x-tw", "zh-CN"]) {
  assertEqual(filter.shouldSendForPageTranslate("普通中文", tag), false, "no prefix/invalid override " + tag);
}
for (const tag of ["", "ja\n", "ja_JP", null, {}, "ja-", "ja--JP", "a".repeat(64)]) {
  assertEqual(filter.normalizeSourceLanguage(tag), undefined, "invalid tag not relayed");
}
assertEqual(filter.normalizeSourceLanguage("JA-jp"), "ja-jp", "canonical hint");

// Icon glyphs, PUA symbols, keyboard shortcuts, and isolated math symbols are skipped.
for (const skipSymbol of [
  "\uE88A",
  "\uE000 home",
  "Ctrl+Shift+P",
  "Cmd+K",
  "⌘K",
  "8oz",
  "16:9",
  "1920x1080",
  "2x",
  "A / B",
  "x + y = z"
]) {
  assertEqual(filter.shouldSendForPageTranslate(skipSymbol, "en"), false, "skip symbol " + JSON.stringify(skipSymbol));
  assertEqual(filter.shouldTranslate(skipSymbol), false, "shouldTranslate skip " + JSON.stringify(skipSymbol));
}

assertEqual(filter.isIconFontFamily('"Material Symbols Outlined", sans-serif'), true, "material symbols font");
assertEqual(filter.isIconFontFamily("Material Icons"), true, "material icons font");
assertEqual(filter.isIconFontFamily('"Font Awesome 6 Free"'), true, "font awesome font");
assertEqual(filter.isIconFontFamily("Inter, -apple-system, sans-serif"), false, "normal UI font");

assertEqual(
  filter.isLikelySimplifiedChinesePage(
    ["所有媒体", "图片", "视频", "角色", "场景", "上传的内容", "创建工具", "回收站", "简体中文设置"],
    "en"
  ),
  true,
  "misdeclared English tag on Simplified Chinese page"
);
assertEqual(
  filter.isLikelySimplifiedChinesePage(
    ["所有媒体", "图片", "视频", "角色", "场景", "上传的内容", "创建工具", "回收站"],
    "zh-TW"
  ),
  true,
  "misdeclared zh-TW tag on Simplified Chinese page"
);
assertEqual(
  filter.isLikelySimplifiedChinesePage(["歡迎使用本系統進行設定與管理"], "zh-TW"),
  false,
  "genuine Traditional Chinese page stays eligible"
);
assertEqual(
  filter.isLikelySimplifiedChinesePage(["こんにちは世界", "設定を開く"], "ja"),
  false,
  "Japanese page stays eligible"
);
assertEqual(
  filter.isLikelySimplifiedChinesePage(["Qwen4 is coming.", "Built for real-world tasks.", "普通中文"], "en"),
  false,
  "English page with short Chinese snippet stays eligible"
);

// P3: High-frequency Traditional UI characters are detected and have zero overlap with SIMPLIFIED_ONLY.
for (const trad of ["顯示更多", "編輯內容", "刪除紀錄", "下載檔案", "發表評論", "訂閱頻道", "隱藏字幕", "檢查更新"]) {
  assertEqual(filter.hasTraditionalChinese(trad), true, "traditional UI detected: " + trad);
  assertEqual(filter.shouldSendForPageTranslate(trad), true, "traditional UI sent: " + trad);
  assertEqual(filter.shouldSendForPageTranslate(trad, "zh-CN"), true, "traditional UI sent on zh-CN: " + trad);
}
const tradChars = filter.TRADITIONAL_ONLY.source.slice(1, -1);
const simpChars = filter.SIMPLIFIED_ONLY.source.slice(1, -1);
for (const ch of tradChars) {
  if (simpChars.includes(ch)) {
    throw new Error("TRADITIONAL_ONLY overlaps SIMPLIFIED_ONLY on character: " + ch);
  }
}

// P1-EXT-7: Predominantly Simplified Chinese page still translates embedded foreign comments/paragraphs
// while skipping Han-only Simplified UI and isolated Latin brand names.
assertEqual(
  filter.shouldSendForPageTranslate("所有媒体", "zh-TW", { likelySimplifiedChinesePage: true }),
  false,
  "misdeclared zh-TW Simplified UI skipped"
);
assertEqual(
  filter.shouldSendForPageTranslate("Flow", "en", { likelySimplifiedChinesePage: true }),
  false,
  "isolated Latin brand skipped on Simplified Chinese page"
);
assertEqual(
  filter.shouldSendForPageTranslate("Fix memory leak when closing browser tab", "zh-CN", { likelySimplifiedChinesePage: true }),
  true,
  "English comment allowed on Chinese UI page"
);
assertEqual(
  filter.shouldSendForPageTranslate("すごくわかりやすい解説でした！", "zh-CN", { likelySimplifiedChinesePage: true }),
  true,
  "Japanese comment allowed on Chinese UI page"
);
assertEqual(
  filter.shouldSendForPageTranslate("정말 유익한 영상입니다", "zh-CN", { likelySimplifiedChinesePage: true }),
  true,
  "Korean comment allowed on Chinese UI page"
);
assertEqual(
  filter.shouldSendForPageTranslate("Отличное объяснение, спасибо!", "zh-CN", { likelySimplifiedChinesePage: true }),
  true,
  "Russian comment allowed on Chinese UI page"
);
assertEqual(
  filter.shouldSendForPageTranslate("請先訂閱本頻道並開啟通知", "zh-CN", { likelySimplifiedChinesePage: true }),
  true,
  "Traditional Chinese comment allowed on Chinese UI page"
);
