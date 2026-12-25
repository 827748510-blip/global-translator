const checkbox = document.getElementById("enabled");
const videoToggle = document.getElementById("videoTranslateToggle");
const status = document.getElementById("status");
const retryConnect = document.getElementById("retryConnect");
const pageNotice = document.getElementById("pageNotice");
const videoHint = document.getElementById("videoHint");
const videoExtras = document.getElementById("videoExtras");
const sidecarDropzone = document.getElementById("sidecarDropzone");
const pickSidecar = document.getElementById("pickSidecar");
const sidecarFile = document.getElementById("sidecarFile");
const sidecarName = document.getElementById("sidecarName");
const clearSidecar = document.getElementById("clearSidecar");
const actionError = document.getElementById("actionError");

const Cues = (typeof GlobalTranslatorSubtitleCues !== "undefined")
  ? GlobalTranslatorSubtitleCues
  : null;

const hasStorage = typeof chrome !== "undefined" && Boolean(chrome.storage && chrome.storage.local);
const MAX_SIDECAR_BYTES = 5 * 1024 * 1024;

let activeTabId = null;
let activeTabUrl = "";
let unsupportedReason = "";
let pingInFlight = false;
let toggleInFlight = false;
let sidecarBusy = false;
let sidecarOpGen = 0;
let desktopConnected = false;
let desktopAutoTranslateEnabled = false;
let desktopPrefApplied = false;

// Guard against initial ping race before desktop state resolves.
videoToggle.disabled = true;

function unsupportedPageReason(rawUrl) {
  if (typeof rawUrl !== "string" || !rawUrl) return "";
  const lower = rawUrl.toLowerCase();
  if (
    lower.startsWith("chrome://") ||
    lower.startsWith("chrome-extension://") ||
    lower.startsWith("edge://") ||
    lower.startsWith("brave://") ||
    lower.startsWith("about:") ||
    lower.startsWith("devtools://") ||
    lower.startsWith("view-source:")
  ) {
    return "当前为浏览器内置页面，不支持注入翻译或加载字幕。";
  }
  if (lower.startsWith("file://")) {
    return "当前为本地文件页面（file://），默认不支持注入翻译或加载字幕。";
  }
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase();
    const pathname = parsed.pathname.toLowerCase();
    if (
      host === "chromewebstore.google.com" ||
      (host === "chrome.google.com" && pathname.startsWith("/webstore"))
    ) {
      return "Chrome 应用商店页面受浏览器安全限制，不支持注入翻译或加载字幕。";
    }
    if (pathname.endsWith(".pdf")) {
      return "当前为 PDF 预览页面，不支持注入翻译或加载字幕。";
    }
  } catch (_error) {}
  return "";
}

function isStandalonePopup() {
  try {
    if (typeof location !== "undefined" && typeof URLSearchParams === "function") {
      const params = new URLSearchParams(location.search || "");
      if (params.get("standalone") === "1") return true;
    }
    if (typeof window !== "undefined" && window.opener) return true;
  } catch (_error) {}
  return false;
}

function updateVideoToggleDisabled() {
  videoToggle.disabled = pingInFlight || toggleInFlight || !desktopConnected || !desktopAutoTranslateEnabled;
}

function updateSidecarControlsDisabled() {
  const blocked = sidecarBusy || Boolean(unsupportedReason);
  if (pickSidecar) pickSidecar.disabled = blocked;
  if (clearSidecar) clearSidecar.disabled = sidecarBusy;
  if (sidecarDropzone) {
    sidecarDropzone.setAttribute("aria-disabled", blocked ? "true" : "false");
  }
}

function updateVideoHintText(on) {
  if (desktopConnected && !desktopAutoTranslateEnabled) {
    videoHint.textContent = "请先在桌面端开启自动翻译，然后再启用视频字幕叠中文。";
    return;
  }
  videoHint.textContent = on
    ? "视频翻译已开启：优先读取当前网页/YouTube 字幕或加载本地 SRT/VTT；无外语字幕时使用本机音频转写。"
    : "视频字幕翻译当前已关闭；开启后会在网页视频底部叠加简体中文译文（YouTube 请先开启播放器原生字幕）。";
}

function setVideoExtrasVisible(on) {
  videoExtras.hidden = !on;
  videoToggle.checked = !!on;
  updateVideoHintText(!!on);
}

function showSidecarMeta(name) {
  sidecarName.textContent = name ? ("当前标签页已选：" + name) : "";
  clearSidecar.hidden = !name;
}

function setActionError(message) {
  actionError.textContent = message || "";
}

function setPageNotice(message) {
  if (!pageNotice) return;
  pageNotice.textContent = message || "";
  pageNotice.hidden = !message;
}

function applyDesktopVideoPref(on) {
  desktopPrefApplied = true;
  if (hasStorage) {
    chrome.storage.local.set({ videoTranslateEnabled: on });
  }
  setVideoExtrasVisible(on);
}

function notifyActiveTabSidecar(sidecar) {
  if (unsupportedReason) {
    return Promise.resolve({ ok: false, error: unsupportedReason });
  }
  if (activeTabId == null || typeof chrome === "undefined" || !chrome.tabs || !chrome.tabs.sendMessage) {
    return Promise.resolve({ ok: false, error: "未找到当前活跃标签页，无法应用本地字幕。" });
  }
  return new Promise((resolve) => {
    try {
      chrome.tabs.sendMessage(activeTabId, { type: "set-sidecar", sidecar }, (response) => {
        const lastError = chrome.runtime && chrome.runtime.lastError;
        if (lastError) {
          resolve({ ok: false, error: "无法应用到当前页面（页面不支持或尚未刷新加载扩展）。" });
          return;
        }
        if (!response || response.ok !== true) {
          resolve({ ok: false, error: "当前页面未响应字幕设置，请刷新网页后重试。" });
          return;
        }
        resolve({ ok: true });
      });
    } catch (_error) {
      resolve({ ok: false, error: "向当前页面发送字幕失败，请刷新网页后重试。" });
    }
  });
}

function saveSidecarToBackground(sidecar) {
  if (activeTabId == null || typeof chrome === "undefined" || !chrome.runtime || !chrome.runtime.sendMessage) {
    return Promise.resolve({ ok: false, error: "扩展后台服务不可用。" });
  }
  return new Promise((resolve) => {
    try {
      chrome.runtime.sendMessage({ type: "set-sidecar", tabId: activeTabId, sidecar }, (response) => {
        const lastError = chrome.runtime && chrome.runtime.lastError;
        if (lastError || !response || response.ok !== true) {
          resolve({ ok: false, error: (response && response.error) || "保存本地字幕到后台失败。" });
          return;
        }
        resolve({ ok: true, sidecar: response.sidecar || null });
      });
    } catch (_error) {
      resolve({ ok: false, error: "保存本地字幕到后台失败。" });
    }
  });
}

function loadActiveTabSidecar() {
  if (activeTabId == null || typeof chrome === "undefined" || !chrome.runtime || !chrome.runtime.sendMessage) {
    showSidecarMeta("");
    return;
  }
  try {
    chrome.runtime.sendMessage({ type: "get-sidecar", tabId: activeTabId }, (response) => {
      const lastError = chrome.runtime && chrome.runtime.lastError;
      if (lastError || !response || response.ok !== true) {
        showSidecarMeta("");
        return;
      }
      const sidecar = response.sidecar;
      showSidecarMeta(sidecar && sidecar.name);
    });
  } catch (_error) {
    showSidecarMeta("");
  }
}

function handleSidecarFile(file) {
  setActionError("");
  if (!file) return;
  if (unsupportedReason) {
    setActionError(unsupportedReason);
    return;
  }
  if (typeof file.size === "number" && file.size > MAX_SIDECAR_BYTES) {
    setActionError("字幕文件过大（最大支持 5MB）");
    return;
  }
  const opGen = ++sidecarOpGen;
  sidecarBusy = true;
  updateSidecarControlsDisabled();

  const reader = new FileReader();
  reader.onload = () => {
    if (opGen !== sidecarOpGen) return;
    const text = typeof reader.result === "string" ? reader.result : "";
    if (!Cues) {
      sidecarBusy = false;
      updateSidecarControlsDisabled();
      setActionError("字幕解析组件未加载");
      return;
    }
    let parsed = [];
    try {
      parsed = Cues.parseSidecar(text, file.name);
    } catch (_error) {
      parsed = [];
    }
    if (parsed.length === 0) {
      sidecarBusy = false;
      updateSidecarControlsDisabled();
      setActionError("字幕文件格式无效或为空（仅支持 SRT/VTT）");
      return;
    }
    if (!Cues.hasForeignCues(parsed)) {
      sidecarBusy = false;
      updateSidecarControlsDisabled();
      setActionError("未检测到外语内容（当前字幕无需翻译）");
      return;
    }
    const sidecar = { name: file.name, text };
    notifyActiveTabSidecar(sidecar).then((tabRes) => {
      if (opGen !== sidecarOpGen) return;
      if (!tabRes || !tabRes.ok) {
        sidecarBusy = false;
        updateSidecarControlsDisabled();
        setActionError((tabRes && tabRes.error) || "无法将字幕应用到当前标签页。");
        return;
      }
      saveSidecarToBackground(sidecar).then((bgRes) => {
        if (opGen !== sidecarOpGen) return;
        sidecarBusy = false;
        updateSidecarControlsDisabled();
        if (!bgRes || !bgRes.ok) {
          setActionError((bgRes && bgRes.error) || "字幕已发送，但后台保存失败。");
          return;
        }
        setActionError("");
        showSidecarMeta(file.name);
      });
    });
  };
  reader.onerror = () => {
    if (opGen !== sidecarOpGen) return;
    sidecarBusy = false;
    updateSidecarControlsDisabled();
    setActionError("读取本地字幕文件失败");
  };
  reader.readAsText(file);
}

function triggerSidecarPick() {
  if (sidecarBusy) return;
  if (unsupportedReason) {
    setActionError(unsupportedReason);
    return;
  }
  if (isStandalonePopup()) {
    sidecarFile.click();
    return;
  }
  if (activeTabId == null || typeof chrome === "undefined" || !chrome.tabs || !chrome.tabs.sendMessage) {
    setActionError("未找到当前活跃标签页，请将 .srt/.vtt 字幕文件直接拖入上方拖放区。");
    return;
  }
  const opGen = ++sidecarOpGen;
  sidecarBusy = true;
  updateSidecarControlsDisabled();
  setActionError("");
  try {
    chrome.tabs.sendMessage(activeTabId, { type: "open-sidecar-picker" }, (response) => {
      if (opGen !== sidecarOpGen) return;
      sidecarBusy = false;
      updateSidecarControlsDisabled();
      const lastError = chrome.runtime && chrome.runtime.lastError;
      if (lastError || !response || response.ok !== true) {
        setActionError("当前页面不支持或尚未刷新加载扩展，无法打开页面选框（请刷新页面，或直接将 .srt/.vtt 拖入上方拖放区）。");
        return;
      }
      setActionError("");
    });
  } catch (_error) {
    if (opGen !== sidecarOpGen) return;
    sidecarBusy = false;
    updateSidecarControlsDisabled();
    setActionError("无法在当前页面打开字幕选择器，请直接将 .srt/.vtt 拖入上方拖放区。");
  }
}

function formatToggleError(lastError, response) {
  if (response && (response.status === 503 || response.code === "translator_inactive" || response.error === "inactive")) {
    return "请先在桌面端开启自动翻译，再启用视频字幕叠中文。";
  }
  if (response && (response.status === 429 || response.code === "rate_limited")) {
    return "操作过于频繁，请稍后再试。";
  }
  if (lastError || !response || response.status === 0 || response.code === "network_error") {
    return "未能同步到桌面端，请确认桌面应用正在运行。";
  }
  const detail = response.error || (response.status ? ("HTTP " + response.status) : "未知错误");
  return "桌面端同步失败（" + detail + "），请稍后重试。";
}

function runPing() {
  if (typeof chrome === "undefined" || !chrome.runtime || !chrome.runtime.sendMessage) {
    return;
  }
  pingInFlight = true;
  updateVideoToggleDisabled();
  if (retryConnect) retryConnect.disabled = true;
  status.textContent = "检查桌面端连接…";
  status.className = "";

  chrome.runtime.sendMessage({ type: "ping" }, (response) => {
    pingInFlight = false;
    if (retryConnect) retryConnect.disabled = false;
    const lastError = chrome.runtime && chrome.runtime.lastError;
    if (lastError || !response || !response.ok) {
      desktopConnected = false;
      desktopAutoTranslateEnabled = false;
      status.textContent = "未连接：请确认菜单栏的 Global Translator 正在运行";
      status.className = "bad";
      if (retryConnect) retryConnect.hidden = false;
      updateVideoHintText(videoToggle.checked);
      updateVideoToggleDisabled();
      return;
    }
    desktopConnected = true;
    desktopAutoTranslateEnabled = response.autoTranslateEnabled === true;
    applyDesktopVideoPref(response.videoTranslateEnabled === true);
    updateVideoToggleDisabled();
    if (!response.autoTranslateEnabled) {
      const reason = response.blockedReason ? ("（" + response.blockedReason + "）") : "";
      status.textContent = "已连接，但桌面端“自动翻译”未开启" + reason;
      status.className = "warn";
      updateVideoHintText(videoToggle.checked);
      if (retryConnect) retryConnect.hidden = false;
      return;
    }
    if (!response.backendReady) {
      status.textContent = "已连接，但桌面端翻译服务未就绪，请先测试连接";
      status.className = "warn";
      if (retryConnect) retryConnect.hidden = false;
      return;
    }
    status.textContent = "已连接桌面端，网页翻译就绪";
    status.className = "ok";
    if (retryConnect) retryConnect.hidden = true;
    setActionError("");
  });
}

if (hasStorage) {
  chrome.storage.local.get({ enabled: true, videoTranslateEnabled: false }, (prefs) => {
    checkbox.checked = prefs.enabled !== false;
    if (!desktopPrefApplied) {
      setVideoExtrasVisible(prefs.videoTranslateEnabled === true);
    }
  });
  if (chrome.storage.onChanged && typeof chrome.storage.onChanged.addListener === "function") {
    chrome.storage.onChanged.addListener((changes, area) => {
      if (area !== "local" || !changes) return;
      if ("enabled" in changes) {
        checkbox.checked = changes.enabled.newValue !== false;
      }
      if ("videoTranslateEnabled" in changes) {
        setVideoExtrasVisible(changes.videoTranslateEnabled.newValue === true);
      }
    });
  }
}

if (typeof chrome !== "undefined" && chrome.tabs && chrome.tabs.query) {
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    void (chrome.runtime && chrome.runtime.lastError);
    const activeTab = tabs && tabs[0];
    activeTabId = activeTab && typeof activeTab.id === "number" ? activeTab.id : null;
    activeTabUrl = activeTab && typeof activeTab.url === "string" ? activeTab.url : "";
    unsupportedReason = unsupportedPageReason(activeTabUrl);
    setPageNotice(unsupportedReason);
    updateSidecarControlsDisabled();
    if (!unsupportedReason) {
      loadActiveTabSidecar();
    } else {
      showSidecarMeta("");
    }
  });
} else {
  loadActiveTabSidecar();
}

checkbox.addEventListener("change", () => {
  if (hasStorage) {
    chrome.storage.local.set({ enabled: checkbox.checked });
  }
});

videoToggle.addEventListener("change", () => {
  const desired = videoToggle.checked;
  if (typeof chrome === "undefined" || !chrome.runtime || !chrome.runtime.sendMessage) {
    return;
  }
  toggleInFlight = true;
  updateVideoToggleDisabled();
  chrome.runtime.sendMessage({ type: "set-video-translate", enabled: desired }, (response) => {
    toggleInFlight = false;
    const lastError = chrome.runtime && chrome.runtime.lastError;
    if (lastError || !response || !response.ok) {
      videoToggle.checked = !desired;
      if (response && (response.status === 503 || response.code === "translator_inactive" || response.error === "inactive")) {
        desktopAutoTranslateEnabled = false;
        if (retryConnect) retryConnect.hidden = false;
        updateVideoHintText(videoToggle.checked);
      } else if (lastError || !response || response.status === 0 || response.code === "network_error") {
        desktopConnected = false;
        if (retryConnect) retryConnect.hidden = false;
      }
      setActionError(formatToggleError(lastError, response));
      updateVideoToggleDisabled();
      return;
    }
    setActionError("");
    applyDesktopVideoPref(response.videoTranslateEnabled === true);
    updateVideoToggleDisabled();
  });
});

pickSidecar.addEventListener("click", () => {
  triggerSidecarPick();
});

if (sidecarDropzone) {
  sidecarDropzone.addEventListener("dragenter", (event) => {
    event.preventDefault();
    if (!sidecarBusy && !unsupportedReason && sidecarDropzone.classList) {
      sidecarDropzone.classList.add("dragover");
    }
  });
  sidecarDropzone.addEventListener("dragover", (event) => {
    event.preventDefault();
    if (!sidecarBusy && !unsupportedReason && sidecarDropzone.classList) {
      sidecarDropzone.classList.add("dragover");
    }
  });
  sidecarDropzone.addEventListener("dragleave", () => {
    if (sidecarDropzone.classList) sidecarDropzone.classList.remove("dragover");
  });
  sidecarDropzone.addEventListener("drop", (event) => {
    event.preventDefault();
    if (sidecarDropzone.classList) sidecarDropzone.classList.remove("dragover");
    const file = event.dataTransfer && event.dataTransfer.files && event.dataTransfer.files[0];
    handleSidecarFile(file);
  });
  sidecarDropzone.addEventListener("click", () => {
    triggerSidecarPick();
  });
  sidecarDropzone.addEventListener("keydown", (event) => {
    if (event && (event.key === "Enter" || event.key === " ")) {
      event.preventDefault();
      triggerSidecarPick();
    }
  });
}

sidecarFile.addEventListener("change", () => {
  const file = sidecarFile.files && sidecarFile.files[0];
  sidecarFile.value = "";
  handleSidecarFile(file);
});

clearSidecar.addEventListener("click", () => {
  ++sidecarOpGen;
  sidecarBusy = false;
  updateSidecarControlsDisabled();
  saveSidecarToBackground(null);
  if (!unsupportedReason && activeTabId != null && typeof chrome !== "undefined" && chrome.tabs && chrome.tabs.sendMessage) {
    try {
      chrome.tabs.sendMessage(activeTabId, { type: "set-sidecar", sidecar: null }, () => {
        void (chrome.runtime && chrome.runtime.lastError);
      });
    } catch (_error) {}
  }
  showSidecarMeta("");
  setActionError("");
});

if (retryConnect) {
  retryConnect.addEventListener("click", () => {
    if (pingInFlight) return;
    runPing();
  });
}

runPing();
