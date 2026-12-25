// Lightweight port of GlobalTranslatorCore.TextFilter skip rules.
// Used by the content script before a loopback POST, and by Node tests.
(function (root) {
  const TECHNICAL_ABBREVIATIONS = {
    AI: true, API: true, CPU: true, GPU: true, USB: true, HTTP: true,
    HTTPS: true, JSON: true, HTML: true, CSS: true, PDF: true, PNG: true,
    JPG: true, JPEG: true, URL: true, IP: true, DNS: true, RAM: true,
    SSD: true, SDK: true, CLI: true, SQL: true, UTF: true
  };
  const MODIFIER_WORDS = {
    cmd: true, command: true, ctrl: true, control: true, alt: true,
    option: true, opt: true, shift: true, fn: true, win: true, windows: true
  };
  const GLUE_WORDS = {
    and: true, or: true, with: true, for: true, to: true, of: true,
    in: true, on: true, vs: true, versus: true, plus: true
  };
  const IDENTIFIER_PATTERNS = [
    /^\.[A-Za-z][A-Za-z0-9_.-]*$/,
    /^[A-Za-z_][A-Za-z0-9_]*_[A-Za-z0-9_]+$/,
    /^[a-z]+(?:[A-Z][A-Za-z0-9]*)+$/,
    /^[A-Z][a-z0-9]+(?:[A-Z][A-Za-z0-9]*)+$/,
    /^\.?[A-Za-z0-9_.-]+\.(?:swift|tsx?|jsx?|json|ya?ml|toml|md|plist|lock|sh|css|html)(?:\s+[AMUDR?]|\s+\d+)?$/i,
    /^0x[0-9a-f]+$/i,
    /^v?\d+(?:\.\d+){2,}(?:[-+][a-z0-9.-]+)?$/i,
    /^\d+(?:\.\d+)?\s*(?:[kmgt]i?b|bytes?|fps|hz|khz|mhz|ghz|px|pt|em|rem|vh|vw|dpi|ppi|db|mah|wh|mbps|gbps|ms|sec|min|oz|ml|cl|kg|mg|cm|mm|m|g|s|w|v|a|x|k|p|%)$/i,
    /^\d+(?:\.\d+)?\s*[x×]\s*\d+(?:\.\d+)?$/i,
    /^\d+\s*[:/]\s*\d+$/,
    /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i,
    /^[A-Za-z_][A-Za-z0-9_.]*\(\)$/
  ];

  const PUA_RE = /[\uE000-\uF8FF\u{F0000}-\u{FFFFD}\u{100000}-\u{10FFFD}]/u;
  const MULTI_LETTER_WORD_RE = /\p{L}[\p{M}]*\p{L}/u;
  const ICON_FONT_FAMILY_RE = /material\s*(?:icons|symbols)|google\s*(?:symbols|material\s*icons)|font\s*awesome|fontawesome|icomoon|codicon|iconfont|icon-font|remixicon|bootstrap-icons|ionicons|glyphicons|feather|lucide|anticon|el-icon|tabler-icons|octicons/i;

  const CJK = /[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]/;
  const CJK_GLOBAL = /[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]/g;
  const KANA = /[\u3040-\u30FF\u31F0-\u31FF]/;
  const HANGUL = /[\u1100-\u11FF\u3130-\u318F\uAC00-\uD7AF]/;
  // Characters used only in Traditional Chinese. A hit means the node still
  // needs translation so the bridge can convert it to Simplified Chinese.
  const TRADITIONAL_ONLY = /[們這說時個學國為會來對開關於與機樣點電話見覺認識讓從麼兒頭實現發變邊過還進運遠選門問間隊際陸隨險難雖靜響頁項順須預領題顏風飛飯飲館馬驗體車東語讀寫書錢買賣資產給帶張場廠廣樓臺灣萬專師傳價億優儲兩內網線組織統經維護軟應該誰請謝歡樂愛錯權確證據庫檔設計畫圖標簽範圍環瀏覽擴縮啟動執誤訊號碼輸連斷續聽講聲錄製複雜亂鐘顯編輯刪載評論頻訂閱隱閉紀帳轉換單籤鏈備條報導檢測試鍵盤歷贊譯簡無詢聯繫員議協業務處總結擊]/;
  // Simplified counterparts exclusively used in Simplified Chinese (zero overlap with TRADITIONAL_ONLY).
  const SIMPLIFIED_ONLY = /[们这说时个学国为会来对开关与机样点电话见觉认识让从么儿头实现发变边过还进运远选门问间队际陆随险难虽静响页项顺须预领题颜风飞饭饮馆马验体车东语读写书钱买卖资产给带张场厂广楼台湾万专师传价亿优储两内网线组织统经维护软应该谁请谢欢乐爱错权确证据库档设计画图标签范围环浏览扩缩启动执误讯号码输连断续听讲声录制复杂乱钟显编辑删载评论频订阅隐闭纪账转换单链备条报导检测试键盘历赞译简无询联员议协业务处总结击]/;

  // Any Unicode letter counts, so Cyrillic, Arabic, Hebrew, Greek, Thai,
  // Devanagari, kana, hangul, ... are no longer dropped before the bridge.
  function hasLetter(value) {
    return /\p{L}/u.test(value);
  }

  function isURL(value) {
    if (/\s/.test(value)) return false;
    const lower = value.toLowerCase();
    if (lower.indexOf("http://") === 0 || lower.indexOf("https://") === 0 ||
        lower.indexOf("ftp://") === 0 || lower.indexOf("www.") === 0) {
      return true;
    }
    return /^(?:[a-z0-9-]+\.)+[a-z]{2,}(?:[/:?#].*)?$/i.test(value);
  }

  function isEmail(value) {
    return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);
  }

  function isFilePath(value) {
    const prefixPath = value.indexOf("/") === 0 || value.indexOf("~/") === 0 ||
      value.indexOf("./") === 0 || value.indexOf("../") === 0 ||
      value.indexOf(".\\") === 0 || value.indexOf("..\\") === 0;
    const windowsPath = /^[A-Za-z]:[\\/]/.test(value);
    const nestedPath = !/\s/.test(value) && (value.indexOf("/") !== -1 || value.indexOf("\\") !== -1) &&
      /[/\\][^/\\]+(?:[/\\]|\.[a-z0-9]+$)/i.test(value);
    return prefixPath || windowsPath || nestedPath;
  }

  function isShortcutOnly(value) {
    const compact = value.replace(/ /g, "").toLowerCase();
    if (MODIFIER_WORDS[compact]) return true;
    const symbols = /[⌘⌃⌥⇧⇪]/g;
    const symbolCount = (compact.match(symbols) || []).length;
    const nonSymbols = compact.replace(/[⌘⌃⌥⇧⇪+\-]/g, "");
    if (symbolCount > 0 && nonSymbols.length <= 1) return true;
    const pieces = compact.split(/[+\-]/).filter(Boolean);
    if (pieces.length < 2 || pieces.length > 5) return false;
    for (let i = 0; i < pieces.length - 1; i++) {
      if (!MODIFIER_WORDS[pieces[i]]) return false;
    }
    return /^(?:[a-z0-9]|f[0-9]{1,2}|tab|enter|return|space|escape|esc|delete|backspace)$/i.test(pieces[pieces.length - 1]);
  }

  function isIdentifierOrUnit(value) {
    if (value.length === 1 && /^[\x00-\x7F]$/.test(value)) return true;
    for (let i = 0; i < IDENTIFIER_PATTERNS.length; i++) {
      if (IDENTIFIER_PATTERNS[i].test(value)) return true;
    }
    return false;
  }

  function isVersionToken(token) {
    return /^v?\d+(?:\.\d+)*[A-Za-z]?$/.test(token);
  }

  function hasInternalCamelCase(token) {
    const letters = token.replace(/[^A-Za-z]/g, "");
    if (letters.length < 2) return false;
    const upperCount = (letters.match(/[A-Z]/g) || []).length;
    return /[a-z]/.test(letters) && upperCount >= 2;
  }

  function isAllCapsAbbreviation(token) {
    const letters = token.replace(/[^A-Za-z]/g, "");
    if (letters.length < 2 || letters.length > 8) return false;
    if (letters !== letters.toUpperCase()) return false;
    return /^[A-Za-z0-9]+$/.test(token);
  }

  function isCapitalizedProductWord(token) {
    return /^[A-Z][a-zA-Z0-9]*$/.test(token);
  }

  function isTechnicalToken(token) {
    return isVersionToken(token) ||
      hasInternalCamelCase(token) ||
      isIdentifierOrUnit(token) ||
      isAllCapsAbbreviation(token) ||
      TECHNICAL_ABBREVIATIONS[token.toUpperCase()] ||
      isCapitalizedProductWord(token);
  }

  function isTechnicalTokenPhrase(value) {
    if (/[?!。？]/.test(value)) return false;
    if (/[\u3400-\u9FFF\u3040-\u30FF\u1100-\u11FF\uAC00-\uD7AF]/.test(value)) return false;
    const tokens = value.split(/[\s+/|&,]+/).filter(Boolean);
    if (tokens.length < 2 || tokens.length > 8) return false;
    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      if (!isTechnicalToken(token) && !GLUE_WORDS[token.toLowerCase()]) return false;
    }
    if (tokens.some(hasInternalCamelCase)) return true;
    const hasAllCaps = tokens.some(isAllCapsAbbreviation);
    const hasPeerName = tokens.some((token) => (
      !isVersionToken(token) &&
      !isAllCapsAbbreviation(token) &&
      (hasInternalCamelCase(token) || isCapitalizedProductWord(token) || isIdentifierOrUnit(token))
    ));
    return hasAllCaps && hasPeerName;
  }

  function isLatinProductWord(token) {
    return isVersionToken(token) ||
      hasInternalCamelCase(token) ||
      isAllCapsAbbreviation(token) ||
      isCapitalizedProductWord(token) ||
      TECHNICAL_ABBREVIATIONS[token.toUpperCase()] === true;
  }

  // Pages that declare a CJK-but-not-Simplified-Chinese language still need
  // kanji-only nodes translated: 東京 (ja), hanja (ko), 繁體 (zh-TW).
  function normalizeSourceLanguage(value) {
    if (typeof value !== "string" || value.length > 63) return undefined;
    const match = /^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{1,8})*$/.exec(value);
    if (!match || match[0] !== value) return undefined;
    return value.toLowerCase();
  }

  const MAX_CJK_PAGE_CACHE = 64;
  const foreignCJKPageCache = new Map();

  function isForeignCJKPage(pageLanguage) {
    const key = typeof pageLanguage === "string" ? pageLanguage : "";
    if (foreignCJKPageCache.has(key)) {
      return foreignCJKPageCache.get(key);
    }
    const tag = normalizeSourceLanguage(pageLanguage);
    let result = false;
    if (tag) {
      const parts = tag.split("-");
      if (parts[0] === "ja" || parts[0] === "ko") {
        result = true;
      } else if (parts[0] === "zh" && parts.length >= 2) {
        const script = parts[1].length === 4 ? parts[1] : null;
        if (script === "hant") {
          result = true;
        } else if (script !== "hans") {
          result = ["tw", "hk", "mo"].includes(parts[script ? 2 : 1]);
        }
      }
    }
    if (foreignCJKPageCache.size >= MAX_CJK_PAGE_CACHE) {
      foreignCJKPageCache.clear();
    }
    foreignCJKPageCache.set(key, result);
    return result;
  }

  // Simplified-Chinese detection for the page bridge. Kana/hangul always mean
  // a foreign source (Japanese/Korean); a few embedded product names are fine,
  // and a strong CJK majority still counts as Chinese.
  function isAlreadyTargetLanguage(value, pageLanguage) {
    if (isForeignCJKPage(pageLanguage)) return false;
    if (KANA.test(value) || HANGUL.test(value)) return false;
    const cjk = (value.match(CJK_GLOBAL) || []).length;
    if (cjk === 0) return false;
    if (TRADITIONAL_ONLY.test(value)) return false;
    const nonCjkLetters = value.replace(CJK_GLOBAL, "").match(/\p{L}/gu) || [];
    if (nonCjkLetters.length === 0) return true;
    const latinWords = value.match(/[A-Za-z][A-Za-z0-9]*/g) || [];
    const onlyAsciiLetters = nonCjkLetters.every((char) => /[A-Za-z]/.test(char));
    if (onlyAsciiLetters && latinWords.length > 0 && latinWords.every(isLatinProductWord)) {
      return true;
    }
    return cjk / (cjk + nonCjkLetters.length) >= 0.6;
  }

  function shouldTranslate(text) {
    const value = String(text || "").trim();
    if (!value) return false;
    if (PUA_RE.test(value)) return false;
    if (isURL(value) || isEmail(value) || isFilePath(value) || isShortcutOnly(value) || isIdentifierOrUnit(value)) {
      return false;
    }
    if (!hasLetter(value)) return false;
    if (!CJK.test(value) && !KANA.test(value) && !HANGUL.test(value) && !MULTI_LETTER_WORD_RE.test(value)) {
      return false;
    }
    if (isTechnicalTokenPhrase(value)) return false;
    return true;
  }

  function isIconFontFamily(fontFamily) {
    return ICON_FONT_FAMILY_RE.test(String(fontFamily || ""));
  }

  function isSimplifiedDeclaredLang(pageLanguage) {
    const tag = normalizeSourceLanguage(pageLanguage);
    if (!tag) return false;
    return tag === "zh" || tag === "zh-cn" || tag === "zh-sg" || tag.startsWith("zh-hans");
  }

  function isLikelySimplifiedChinesePage(sampleTexts, declaredLang) {
    if (!Array.isArray(sampleTexts) || sampleTexts.length === 0) return false;
    let hanCount = 0;
    let simpOnlyCount = 0;
    let tradOnlyCount = 0;
    let otherLetterCount = 0;
    for (let i = 0; i < sampleTexts.length; i++) {
      const sample = String(sampleTexts[i] || "");
      if (!sample || PUA_RE.test(sample)) continue;
      if (KANA.test(sample) || HANGUL.test(sample)) return false;
      const cjkMatches = sample.match(CJK_GLOBAL);
      if (cjkMatches) {
        hanCount += cjkMatches.length;
        for (let j = 0; j < cjkMatches.length; j++) {
          const ch = cjkMatches[j];
          if (TRADITIONAL_ONLY.test(ch)) {
            tradOnlyCount++;
          } else if (SIMPLIFIED_ONLY.test(ch)) {
            simpOnlyCount++;
          }
        }
      }
      const nonCjkLetters = sample.replace(CJK_GLOBAL, "").match(/\p{L}/gu);
      if (nonCjkLetters) {
        otherLetterCount += nonCjkLetters.length;
      }
    }
    const totalLetters = hanCount + otherLetterCount;
    if (totalLetters === 0) return false;
    const hanRatio = hanCount / totalLetters;
    if (isSimplifiedDeclaredLang(declaredLang) && hanCount >= 6 && tradOnlyCount === 0 && hanRatio >= 0.6) {
      return true;
    }
    return hanCount >= 12 && simpOnlyCount >= 3 && tradOnlyCount * 3 <= simpOnlyCount && hanRatio >= 0.65;
  }

  function hasTraditionalChinese(value) {
    return TRADITIONAL_ONLY.test(String(value || ""));
  }

  // Page-bridge gate: every script is eligible (Latin, CJK, Cyrillic, Arabic,
  // Hebrew, Greek, Thai, Devanagari, kana, hangul, ...). Only Simplified
  // Chinese and Core's non-translatable fragments stay as the source text.
  // When options.likelySimplifiedChinesePage is true, treat the page as
  // Simplified Chinese for Han-only disambiguation and skip isolated Latin
  // brand/product words (e.g. "Flow"), while allowing genuine foreign phrases
  // and non-Han foreign scripts (English sentences, kana, hangul, Cyrillic...)
  // to translate normally.
  function shouldSendForPageTranslate(text, pageLanguage, options) {
    const value = String(text || "").trim();
    if (value.length < 2) return false;
    if (PUA_RE.test(value)) return false;
    if (!hasLetter(value)) return false;
    const likelySimplified = Boolean(options && options.likelySimplifiedChinesePage);
    const effectiveLang = likelySimplified ? "zh-cn" : pageLanguage;
    if (isAlreadyTargetLanguage(value, effectiveLang)) return false;
    if (likelySimplified && isLatinProductWord(value)) return false;
    return shouldTranslate(value);
  }

  const api = {
    normalizeSourceLanguage,
    shouldTranslate,
    shouldSendForPageTranslate,
    isIconFontFamily,
    isLikelySimplifiedChinesePage,
    hasTraditionalChinese,
    isForeignCJKPage,
    TRADITIONAL_ONLY,
    SIMPLIFIED_ONLY
  };
  root.GlobalTranslatorTextFilter = api;
  if (typeof module !== "undefined" && module.exports) {
    module.exports = api;
  }
})(typeof globalThis !== "undefined" ? globalThis : this);
