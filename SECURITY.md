# 安全策略与隐私边界 / Security Policy

Global Translator 需要申请 macOS **辅助功能（Accessibility）** 与 **屏幕录制（Screen Recording）** 权限，并在使用云端后端时访问 **系统钥匙串（Keychain）**。我们把本地数据边界视为最高优先级工程红线。

## 核心安全不变量

任何代码变更均不得违背以下安全设计约束：

1. **凭据零明文落盘与最小驻留**：API Key 仅保存在 macOS Keychain（写入 Data Protection Keychain 成功后自动清理旧 Login Keychain 遗留项；Login 回退路径同样强制 `kSecAttrSynchronizable = false`），严禁写入 `config.json`、进程命令行参数、环境变量、缓存或日志文件；内存读取缓存受 TTL 限制，并在删除或显式失效时以 `memset_s` 清零缓冲；写入前必须过滤首尾空白并拒绝控制字符与非 ASCII 字符，防止 HTTP Header 注入。
2. **配置文件与本地套接字最小权限**：`config.json` 与截图文件采用 `O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW` + `fchmod(0600)` + `fsync` + `rename` 原子落盘，父目录校验属主与 `0700` 权限并拒绝符号链接；损坏配置在报错前先原子备份为 `config.json.corrupt`（`0600`）。Unix 控制套接字（`control.sock`）在 `0700` 私有暂存目录内创建并设为 `0600` 后再原子链接发布，且入口通过 `getpeereid()` 强制校验对端 `euid == geteuid()`。
3. **画面与截图不出本机**：截图翻译仅在本机内存调用 Apple Vision OCR 提取文字，严禁向任何云端或本地大模型上传原始截图；窗口变化检测仅在内存中比对低分辨率量化帧，不落盘。
4. **音频严格隔离**：常规视觉流强制 `capturesAudio = false`；无字幕视频转写仅采集系统/窗口音频（`captureMicrophone = false`），交由本地 `whisper.cpp` 转写，临时切片使用 `0600` 权限并在转写完成后立即删除。
5. **安全输入、实时锁屏与剪贴板保护**：实时监听系统锁屏/解锁/会话切换回调并实时探测聚焦控件的 `AXSecureTextField` / `AXPasswordField`（配合 `IsSecureEventInputEnabled()`），触发时立即清空覆盖层、中断采集并阻断桥接与划词；剪贴板借用兜底仅在确认原剪贴板可完整备份时触发，并保证原样恢复。
6. **日志脱敏与有界轮转**：`runtime.log` 与 `cli.log` 均采用 `O_NOFOLLOW`（`0600`）写入，所有字段经 `RuntimeRedactor` 脱敏并受 `1 MiB × 3` 轮转上限约束；守护进程 `stdout`/`stderr` 与 `runtime.log` 解耦，避免绕过脱敏/轮转或写入孤儿 inode。

## `:9233` 本地扩展桥威胁模型与单用户边界

为保持零配置即装即用的桌面体验，桌面端保留 `127.0.0.1:9233` 本地回环 HTTP 桥，并按以下纵深策略加固：

- **跨站网页强隔离**：仅绑定回环接口；严格执行 RFC 9112 请求行（精确 3 段且仅限 `HTTP/1.0` / `HTTP/1.1`）与 Header 解析（禁止冒号前空白、NUL 及控制字符）；绑定端口后强制 `Host` 匹配精确回环主机与端口（拒绝无端口 `127.0.0.1`）；强制单扩展 `Origin` 白名单（`chrome-extension://fjggaipmhcfmgikhkjppkdliaoopaefc`）；对 `/translate` 施加单请求 `32,000` 总字符上限与按字符加权的令牌桶限流，对 `OPTIONS` 预检接入限流，并限制单 keep-alive 连接最多 `100` 次请求与最大并发数；按 `pageOrigin` 隔离译文缓存。
- **单用户本机桌面信任边界**：与可通过 `getpeereid()` 校验对端 UID 的 Unix 控制套接字不同，标准回环 TCP/HTTP 连接本身不携带操作系统进程凭据。`:9233` 面向**单用户个人 macOS 桌面环境**设计——在本机自动翻译处于开启状态期间，本机已具备代码执行能力且可自行伪造 `Origin` 请求头的非浏览器进程（或在共享多用户 Mac 上的其他本地登录用户进程）理论上可访问 `127.0.0.1:9233`。若你在共享多用户设备上使用，建议在离开或切换用户时保持系统锁屏（自动阻断翻译）或关闭自动翻译开关。
- **Chrome Web Store 上架提示**：仓库内 `extension/manifest.json` 当前包含固定公钥 `"key"`，目的是让本地「加载已解压的扩展程序」跨路径保持稳定扩展 ID。**正式提交 Chrome Web Store 上架前，必须先从 `extension/manifest.json` 移除 `"key"` 字段**（由商店签发正式密钥），并将 `ExtensionBridgeServer.allowedOrigin` 同步更新为商店分配的正式扩展 ID。

## 报告安全漏洞 / Reporting a Vulnerability

如果你发现了可能导致凭据泄露、本地端口越权调用、剪贴板污染或隐私数据落盘的安全漏洞：

- **请勿直接在公开 Issue 中披露完整利用细节。**
- 请优先通过仓库的 **GitHub Security Advisories（Report a vulnerability）** 私密通道提交复现步骤与影响范围。
- 我们会在收到报告后尽快确认影响、完成补丁修复并发布安全更新说明。
