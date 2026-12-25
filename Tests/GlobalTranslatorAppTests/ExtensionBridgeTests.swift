import Darwin
import Foundation
import os
import Testing
@testable import GlobalTranslatorApp
import GlobalTranslatorCapture
import GlobalTranslatorCore
import GlobalTranslatorEngine
import GlobalTranslatorRuntime

/// Pins why the extension bridge gets its own coordinator: the window
/// pipeline's revision gate rejects unversioned (revision 0) requests once
/// any real window revision has been translated.
struct ExtensionBridgeRevisionGateTests {
    @Test
    func unversionedRequestIsRejectedAfterWindowTranslation() async throws {
        let coordinator = TranslationCoordinator(
            backends: [StubBackend(kind: .local)],
            permissions: FakePermissionController(snapshot: .allGranted)
        )
        await coordinator.selectBackend(kind: .local, modelIdentifier: "test")
        _ = try await coordinator.translate(
            snapshot: snapshot(revision: 100), backend: .local,
            modelIdentifier: "test", visionFallbackEnabled: false)
        await #expect(throws: TranslationCoordinatorError.staleRevision) {
            _ = try await coordinator.translate(
                snapshot: snapshot(revision: 0), backend: .local,
                modelIdentifier: "test", visionFallbackEnabled: false)
        }
    }

    private func snapshot(revision: UInt64) -> CaptureSnapshot {
        let region = TextRegion(id: UUID(), sourceText: "Hello world", screenFrame: .zero,
                                confidence: 1, source: .accessibility, windowRevision: revision)
        let descriptor = ActiveWindowDescriptor(pid: 1, bundleIdentifier: "qa.bridge", windowID: nil,
                                                frame: .zero, revision: revision, invalidatesOverlay: false)
        return CaptureSnapshot(window: CapturedWindow(descriptor: descriptor, regions: [region], source: .accessibility))
    }
}

struct ExtensionBridgeServerTests {
    @Test
    func contentScriptUsesSmallChunksForLocalOllama() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("extension/content.js")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("const CHUNK_SIZE = 3;"))
        #expect(!source.contains("const CHUNK_SIZE = 30;"))
        #expect(source.contains("GlobalTranslatorTextFilter.shouldSendForPageTranslate"))
        #expect(source.contains("retry.has(i)"))
        #expect(source.contains("let retryPending = false;"))
        #expect(source.contains("retryPending = true;"))
        #expect(source.contains("scheduleRetry();"))
    }

    @Test
    func contentScriptTextFilterSkipsNonTranslatableFragments() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("extension/text-filter.js")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("function shouldSendForPageTranslate"))
        #expect(source.contains("function isURL("))
        #expect(source.contains("function isEmail("))
        #expect(source.contains("function isIdentifierOrUnit("))
        #expect(source.contains("function isTechnicalTokenPhrase("))
    }

    @Test
    func backgroundScriptSerializesLoopbackFetches() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("extension/background.js")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("function enqueueBridgeFetch("))
        #expect(source.contains("importScripts(\"bridge-queue.js\")"))
        #expect(source.contains("message.lane === \"video\""))
        #expect(source.contains("enqueueBridgeFetch((signal) =>"))
        #expect(source.contains("retry: Array.isArray(payload.retry) ? payload.retry : []"))
        #expect(source.contains("payload.videoTranslateEnabled === true"))
        #expect(source.contains("message.type === \"ping\""))
        #expect(!source.contains("enqueueBridgeFetch(() =>\n      fetch(ENDPOINT + \"/health\""))
        #expect(!source.contains("enqueueBridgeFetch((signal) =>\n      fetch(ENDPOINT + \"/health\""))
    }

    @Test
    func extensionManifestBumpsWhenBackgroundQueueChanges() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("extension/manifest.json")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("\"version\": \"1.1.0\""))
        #expect(!source.contains("\"version\": \"1.0.12\""))
        #expect(source.contains("\"js\": [\"text-filter.js\", \"subtitle-cues.js\", \"youtube-captions.js\", \"video-asr.js\", \"content.js\", \"video-translate.js\"]"))
        #expect(source.contains("youtube-captions-page.js"))
        #expect(source.contains("\"world\": \"MAIN\""))
    }

    @Test
    func videoTranslatePhaseAIsOffByDefaultAndSkipsAsr() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let popup = try String(contentsOf: root.appendingPathComponent("extension/popup.html"), encoding: .utf8)
        let popupJs = try String(contentsOf: root.appendingPathComponent("extension/popup.js"), encoding: .utf8)
        let videoJs = try String(contentsOf: root.appendingPathComponent("extension/video-translate.js"), encoding: .utf8)
        let cuesJs = try String(contentsOf: root.appendingPathComponent("extension/subtitle-cues.js"), encoding: .utf8)
        let settings = try String(
            contentsOf: root.appendingPathComponent("Sources/GlobalTranslatorUI/SettingsSections.swift"),
            encoding: .utf8
        )
        let visual = try String(
            contentsOf: root.appendingPathComponent("Sources/GlobalTranslatorCapture/WindowVisualUpdates.swift"),
            encoding: .utf8
        )
        let youtubeJs = try String(contentsOf: root.appendingPathComponent("extension/youtube-captions.js"), encoding: .utf8)
        let youtubePage = try String(contentsOf: root.appendingPathComponent("extension/youtube-captions-page.js"), encoding: .utf8)
        let contentJs = try String(contentsOf: root.appendingPathComponent("extension/content.js"), encoding: .utf8)
        let audio = try String(
            contentsOf: root.appendingPathComponent("Sources/GlobalTranslatorCapture/SystemAudioCapture.swift"),
            encoding: .utf8
        )
        let asr = try String(
            contentsOf: root.appendingPathComponent("Sources/GlobalTranslatorCapture/VideoAudioASRController.swift"),
            encoding: .utf8
        )
        #expect(settings.contains("\"划词翻译\""))
        #expect(settings.contains("\"视频翻译\""))
        #expect(!popup.contains("id=\"videoTranslate\""))
        #expect(popup.contains("id=\"videoTranslateToggle\""))
        #expect(popup.contains("视频"))
        #expect(popupJs.contains("videoTranslateEnabled: false"))
        #expect(popupJs.contains("response.videoTranslateEnabled === true"))
        #expect(videoJs.contains("videoTranslateEnabled: false"))
        #expect(videoJs.contains("videoTranslateEnabled === true"))
        #expect(videoJs.contains("type: \"translate\""))
        #expect(!videoJs.contains("getUserMedia"))
        #expect(!videoJs.contains("mediaDevices"))
        #expect(!videoJs.contains("SpeechRecognition"))
        #expect(!videoJs.lowercased().contains("whisper"))
        #expect(cuesJs.contains("翻译服务不可用"))
        #expect(cuesJs.contains("未检测到外语内容"))
        #expect(cuesJs.contains("videoTranslateEnabled: false"))
        #expect(visual.contains("configuration.capturesAudio = false"))
        #expect(!visual.contains("capturesAudio = true"))
        #expect(audio.contains("capturesAudio = true"))
        #expect(audio.contains("captureMicrophone = false"))
        #expect(!audio.contains(".microphone"))
        #expect(asr.contains("enabled && needed"))
        #expect(asr.contains("OSAllocatedUnfairLock"))
        #expect(!asr.contains("NSLock()"))
        #expect(!asr.contains(".lock()"))
        #expect(!asr.contains(".unlock()"))
        #expect(videoJs.contains("type: \"video-asr\""))
        #expect(videoJs.contains("GlobalTranslatorVideoASR"))
        #expect(videoJs.contains("GlobalTranslatorYouTubeCaptions"))
        #expect(videoJs.contains("data-gt-video-translate"))
        #expect(!videoJs.contains("#movie_player"))
        #expect(!videoJs.contains("html5-main-video, video"))
        #expect(videoJs.contains("syncFromDom"))
        #expect(videoJs.contains("lane: \"video\""))
        #expect(videoJs.contains("desktopVideoPrefFromPing"))
        #expect(videoJs.contains("CUE_WAIT_MS"))
        #expect(cuesJs.contains("desktopVideoPrefFromPing"))
        #expect(youtubeJs.contains("\"skip\""))
        #expect(!videoJs.contains("all:initial"))
        #expect(youtubePage.contains("data-gt-ytcap"))
        #expect(youtubeJs.contains("adoptLiveCaption"))
        #expect(contentJs.contains("ytp-caption-segment"))
        #expect(!youtubeJs.lowercased().contains("whisper"))
        #expect(!youtubePage.contains("setOption"))
        #expect(!youtubePage.contains("loadModule"))
        #expect(!youtubePage.contains("getUserMedia"))
        #expect(youtubePage.contains("response.clone()"))
        #expect(popup.contains("YouTube 请先开启播放器原生字幕"))
        #expect(popupJs.contains("set-video-translate"))
    }

    @Test
    func setVideoTranslateEndpointRejectsForeignOriginAndInvalidPayload() async throws {
        let current = OSAllocatedUnfairLock(initialState: false)
        let session = URLSession(configuration: .ephemeral)
        let server = ExtensionBridgeServer(
            port: 0,
            videoTranslateEnabled: { current.withLock { $0 } },
            setVideoTranslateEnabled: { next in
                current.withLock {
                    $0 = next
                    return $0
                }
            }
        ) { texts, _ in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))

        let badOrigin = request(
            port,
            method: "POST",
            path: "/video-translate",
            origin: "https://evil.example",
            body: Data("{\"enabled\":true}".utf8)
        )
        let (_, badOriginRes) = try await session.data(for: badOrigin)
        #expect((badOriginRes as? HTTPURLResponse)?.statusCode == 403)
        #expect(!current.withLock { $0 })

        let badBody = request(
            port,
            method: "POST",
            path: "/video-translate",
            origin: ExtensionBridgeServer.allowedOrigin,
            body: Data("{\"enabled\":\"yes\"}".utf8)
        )
        let (_, badBodyRes) = try await session.data(for: badBody)
        #expect((badBodyRes as? HTTPURLResponse)?.statusCode == 400)

        let valid = request(
            port,
            method: "POST",
            path: "/video-translate",
            origin: ExtensionBridgeServer.allowedOrigin,
            body: Data("{\"enabled\":true}".utf8)
        )
        let (validData, validRes) = try await session.data(for: valid)
        #expect((validRes as? HTTPURLResponse)?.statusCode == 200)
        let json = try JSONSerialization.jsonObject(with: validData) as? [String: Any]
        #expect(json?["videoTranslateEnabled"] as? Bool == true)
        #expect(current.withLock { $0 })
    }

    @Test
    func allowedOriginStaysPinnedToTheShippedExtensionId() {
        #expect(ExtensionBridgeServer.allowedOrigin == "chrome-extension://fjggaipmhcfmgikhkjppkdliaoopaefc")
        #expect(ExtensionBridgeServer.allowedOrigins == [ExtensionBridgeServer.allowedOrigin])
    }
    private func waitForPort(_ server: ExtensionBridgeServer) async -> UInt16? {
        for _ in 0..<200 {
            if let port = server.boundPort { return port }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private func request(_ port: UInt16, method: String, path: String, origin: String?, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    @Test
    func translateRoundTripsAndKeepsNullsAligned() async throws {
        let server = ExtensionBridgeServer(port: 0) { texts in
            ExtensionBridgeTranslation(translations: texts.map { $0 == "skip" ? nil : "译:" + $0 })
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))

        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello", "skip", "world"]])
        let urlRequest = request(port, method: "POST", path: "/translate",
                                 origin: ExtensionBridgeServer.allowedOrigin, body: body)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: urlRequest)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let translations = try #require(object["translations"] as? [Any])
        #expect(translations.count == 3)
        #expect(translations[0] as? String == "译:hello")
        #expect(translations[1] is NSNull)
        #expect(translations[2] as? String == "译:world")
        let retry = object["retry"] as? [Any]
        #expect(retry?.isEmpty == true)
        #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == ExtensionBridgeServer.allowedOrigin)
    }

    @Test
    func translateResponseListsTransientFailureIndexesForRetry() async throws {
        let server = ExtensionBridgeServer(port: 0) { texts in
            ExtensionBridgeTranslation(
                translations: texts.map { $0 == "fail" ? nil : "译:" + $0 },
                retryIndexes: texts.enumerated().compactMap { $0.element == "fail" ? $0.offset : nil }
            )
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello", "fail", "world"]])
        let urlRequest = request(port, method: "POST", path: "/translate",
                                 origin: ExtensionBridgeServer.allowedOrigin, body: body)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: urlRequest)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let translations = try #require(object["translations"] as? [Any])
        #expect(translations[0] as? String == "译:hello")
        #expect(translations[1] is NSNull)
        #expect(translations[2] as? String == "译:world")
        let retryNumbers = try #require(object["retry"] as? [NSNumber])
        #expect(retryNumbers.map(\.intValue) == [1])
    }

    @Test
    func missingOrForeignOriginIsRejected() async throws {
        let server = ExtensionBridgeServer(port: 0) { texts in ExtensionBridgeTranslation(translations: texts.map { $0 }) }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello"]])
        let session = URLSession(configuration: .ephemeral)

        let noOrigin = request(port, method: "POST", path: "/translate", origin: nil, body: body)
        #expect(((try await session.data(for: noOrigin)).1 as? HTTPURLResponse)?.statusCode == 403)

        let website = request(port, method: "POST", path: "/translate", origin: "https://evil.example", body: body)
        #expect(((try await session.data(for: website)).1 as? HTTPURLResponse)?.statusCode == 403)

        let preflight = request(port, method: "OPTIONS", path: "/translate", origin: ExtensionBridgeServer.allowedOrigin)
        let (_, preflightResponse) = try await session.data(for: preflight)
        #expect((preflightResponse as? HTTPURLResponse)?.statusCode == 204)

        let foreignPreflight = request(port, method: "OPTIONS", path: "/translate", origin: "https://evil.example")
        #expect(((try await session.data(for: foreignPreflight)).1 as? HTTPURLResponse)?.statusCode == 403)
    }

    @Test
    func legacySideloadOriginIsRejected() async throws {
        let server = ExtensionBridgeServer(port: 0) { texts in ExtensionBridgeTranslation(translations: texts.map { "译:" + $0 }) }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello"]])
        // The extension now ships with exactly one whitelisted origin; the old
        // sideload ID must no longer reach the bridge.
        let legacy = "chrome-extension://fignfifoniblkonapihmkfakmlgkbkcf"
        let urlRequest = request(port, method: "POST", path: "/translate", origin: legacy, body: body)
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: urlRequest)
        #expect((response as? HTTPURLResponse)?.statusCode == 403)

        let preflight = request(port, method: "OPTIONS", path: "/translate", origin: legacy)
        let (_, preflightResponse) = try await URLSession(configuration: .ephemeral).data(for: preflight)
        #expect((preflightResponse as? HTTPURLResponse)?.statusCode == 403)
    }

    @Test
    func healthEndpointAnswersForExtensionOnly() async throws {
        let server = ExtensionBridgeServer(port: 0) { texts in ExtensionBridgeTranslation(translations: texts.map { $0 }) }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let session = URLSession(configuration: .ephemeral)

        let ok = request(port, method: "GET", path: "/health", origin: ExtensionBridgeServer.allowedOrigin)
        #expect(((try await session.data(for: ok)).1 as? HTTPURLResponse)?.statusCode == 200)

        let denied = request(port, method: "GET", path: "/health", origin: nil)
        #expect(((try await session.data(for: denied)).1 as? HTTPURLResponse)?.statusCode == 403)

        // The extension pings with POST because browsers omit Origin on GET.
        let post = request(port, method: "POST", path: "/health", origin: ExtensionBridgeServer.allowedOrigin)
        let (postData, postResponse) = try await session.data(for: post)
        #expect((postResponse as? HTTPURLResponse)?.statusCode == 200)
        let health = try #require(try JSONSerialization.jsonObject(with: postData) as? [String: Any])
        #expect(health["ok"] as? Bool == true)
        #expect(health["videoTranslateEnabled"] as? Bool == false)
        #expect(health["videoAsrStatus"] as? String == "idle")

        let postDenied = request(port, method: "POST", path: "/health", origin: "https://evil.example")
        #expect(((try await session.data(for: postDenied)).1 as? HTTPURLResponse)?.statusCode == 403)
    }

    @Test
    func healthReportsVideoTranslateToggle() async throws {
        let server = ExtensionBridgeServer(port: 0, videoTranslateEnabled: { true }) { texts in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let post = request(port, method: "POST", path: "/health", origin: ExtensionBridgeServer.allowedOrigin)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: post)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["ok"] as? Bool == true)
        #expect(object["videoTranslateEnabled"] as? Bool == true)
    }

    @Test
    func videoAsrEndpointIsOriginGatedAndReportsSnapshot() async throws {
        let neededFlag = OSAllocatedUnfairLock(initialState: false)
        let server = ExtensionBridgeServer(
            port: 0,
            videoTranslateEnabled: { true },
            videoASRSnapshot: {
                let needed = neededFlag.withLock { $0 }
                return VideoASRSnapshot(
                    enabled: true,
                    needed: needed,
                    running: needed,
                    status: needed ? .running : .idle,
                    message: "",
                    target: needed ? "display" : nil,
                    cues: needed ? [VideoASRCue(seq: 1, text: "Hello from the speaker", durationMs: 2500)] : []
                )
            },
            videoASRSetNeeded: { value in
                neededFlag.withLock { $0 = value }
            }
        ) { texts in ExtensionBridgeTranslation(translations: texts.map { $0 }) }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let session = URLSession(configuration: .ephemeral)

        let denied = request(port, method: "POST", path: "/video-asr", origin: nil,
                             body: try JSONSerialization.data(withJSONObject: ["needed": true]))
        #expect(((try await session.data(for: denied)).1 as? HTTPURLResponse)?.statusCode == 403)

        let body = try JSONSerialization.data(withJSONObject: ["needed": true])
        let ok = request(port, method: "POST", path: "/video-asr",
                         origin: ExtensionBridgeServer.allowedOrigin, body: body)
        let (data, response) = try await session.data(for: ok)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["ok"] as? Bool == true)
        #expect(object["enabled"] as? Bool == true)
        #expect(object["needed"] as? Bool == true)
        #expect(object["status"] as? String == "running")
        #expect(object["audio"] == nil)
        let cues = try #require(object["cues"] as? [[String: Any]])
        #expect(cues.first?["text"] as? String == "Hello from the speaker")
        #expect((cues.first?["durationMs"] as? NSNumber)?.intValue == 2500)
    }

    @Test
    func inactiveTranslatorMapsTo503() async throws {
        let server = ExtensionBridgeServer(port: 0) { _ in
            throw ExtensionBridgeError.translatorInactive
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello"]])
        let urlRequest = request(port, method: "POST", path: "/translate",
                                 origin: ExtensionBridgeServer.allowedOrigin, body: body)
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: urlRequest)
        #expect((response as? HTTPURLResponse)?.statusCode == 503)
    }

    @Test
    func oversizedPayloadIsRejected() async throws {
        let server = ExtensionBridgeServer(port: 0) { texts in ExtensionBridgeTranslation(translations: texts.map { $0 }) }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))
        let tooMany = try JSONSerialization.data(withJSONObject: ["texts": Array(repeating: "hi", count: 401)])
        let urlRequest = request(port, method: "POST", path: "/translate",
                                 origin: ExtensionBridgeServer.allowedOrigin, body: tooMany)
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: urlRequest)
        #expect((response as? HTTPURLResponse)?.statusCode == 400)
    }

    @Test
    func translateTimeoutReturns504AndClearsConnectionTable() async throws {
        let server = ExtensionBridgeServer(port: 0) { _ in
            try await Task.sleep(for: .seconds(30))
            return ExtensionBridgeTranslation(translations: [])
        }
        server.setTranslateTimeoutForTesting(0.15)
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))

        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello"]])
        let urlRequest = request(
            port,
            method: "POST",
            path: "/translate",
            origin: ExtensionBridgeServer.allowedOrigin,
            body: body
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: urlRequest)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 504)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["error"] as? String == "timeout")
        #expect(object["code"] as? String == "translate_timeout")

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if server.trackedConnectionCount == 0,
               server.activeTranslateTaskCount == 0,
               server.activeTranslateCount == 0 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.trackedConnectionCount == 0)
        #expect(server.activeTranslateTaskCount == 0)
        #expect(server.activeTranslateCount == 0)
    }

    @Test
    func clientDisconnectCancelsInFlightTranslateAndClearsConnectionTable() async throws {
        actor DisconnectSignal {
            private(set) var started = false
            private(set) var cancelled = false
            private var startWaiters: [CheckedContinuation<Void, Never>] = []

            func markStarted() {
                started = true
                let waiters = startWaiters
                startWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }

            func markCancelled() {
                cancelled = true
            }

            func waitUntilStarted() async {
                if started { return }
                await withCheckedContinuation { continuation in
                    startWaiters.append(continuation)
                }
            }
        }

        let signal = DisconnectSignal()
        let server = ExtensionBridgeServer(port: 0) { _ in
            await signal.markStarted()
            do {
                try await Task.sleep(for: .seconds(30))
                return ExtensionBridgeTranslation(translations: [])
            } catch {
                await signal.markCancelled()
                throw error
            }
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))

        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello"]])
        let urlRequest = request(
            port,
            method: "POST",
            path: "/translate",
            origin: ExtensionBridgeServer.allowedOrigin,
            body: body
        )
        let session = URLSession(configuration: .ephemeral)
        let clientTask = Task {
            _ = try? await session.data(for: urlRequest)
        }
        await signal.waitUntilStarted()
        clientTask.cancel()
        session.invalidateAndCancel()
        await clientTask.value

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if await signal.cancelled,
               server.trackedConnectionCount == 0,
               server.activeTranslateTaskCount == 0,
               server.activeTranslateCount == 0 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await signal.cancelled)
        #expect(server.trackedConnectionCount == 0)
        #expect(server.activeTranslateTaskCount == 0)
        #expect(server.activeTranslateCount == 0)
    }

    @Test(arguments: [true, false])
    func captureErrorMapsTo503AndClearsConnectionTable(secureInput: Bool) async throws {
        let server = ExtensionBridgeServer(port: 0) { _ in
            throw CaptureError.protected(secureInput ? .secureInput : .sessionLocked)
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForPort(server))

        let body = try JSONSerialization.data(withJSONObject: ["texts": ["hello"]])
        let urlRequest = request(
            port,
            method: "POST",
            path: "/translate",
            origin: ExtensionBridgeServer.allowedOrigin,
            body: body
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: urlRequest)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 503)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["error"] as? String == "capture blocked")

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if server.trackedConnectionCount == 0,
               server.activeTranslateTaskCount == 0,
               server.activeTranslateCount == 0 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.trackedConnectionCount == 0)
        #expect(server.activeTranslateTaskCount == 0)
        #expect(server.activeTranslateCount == 0)
    }
}

extension ApplicationControllerTests {
    @Test
    func bridgeTranslatesEligibleTextsKeepingInputOrder() async throws {
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, coordinator: TranslatingCoordinator())
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        let session = try #require(controller.session)
        #expect(session.isBridgeActive)
        let result = try await session.translateBridgeTexts(["Hello there", "已经是中文", "General Kenobi"])
        #expect(result.translations == ["你好 Hello there", "已经是中文", "你好 General Kenobi"])
        #expect(result.retryIndexes.isEmpty)
        await controller.stop()
    }

    @Test
    func bridgeThrowsInactiveWhenMasterSwitchOff() async throws {
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: false, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, coordinator: TranslatingCoordinator())
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        #expect(!session.isBridgeActive)
        await #expect(throws: ExtensionBridgeError.translatorInactive) {
            _ = try await session.translateBridgeTexts(["Hello"])
        }
        await controller.stop()
    }

    @Test
    func bridgeSurvivesStopAndStartWithoutReconfigure() async throws {
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, coordinator: TranslatingCoordinator())
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        #expect(session.isBridgeActive)
        session.start()
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        session.stop()
        #expect(!session.isRunning)
        #expect(session.isBridgeActive)
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        session.start()
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        await controller.stop()
    }

    @Test
    func permissionRefreshRestartKeepsBridgeTranslator() async throws {
        let permission = FakePermissionController(snapshot: .allGranted)
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: permission,
                coordinator: TranslatingCoordinator()
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        #expect(session.isRunning)
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])

        permission.update(PermissionSnapshot(
            accessibilityTrusted: true,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        ))
        controller.refreshPermissions()
        #expect(session.isRunning)
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        await controller.stop()
    }

    @Test
    func bridgeTranslatesWithoutCapturePermissionsWhileSessionNotRunning() async throws {
        let denied = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        let permission = FakePermissionController(snapshot: denied)
        let monitor = FakeWindowMonitor()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: permission,
                monitor: monitor,
                coordinator: TranslatingCoordinator()
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        #expect(controller.viewModel.backendReady)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(session.isBridgeActive)
        #expect(!session.isRunning)
        #expect(monitor.startCount == 0)
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        await controller.stop()
    }

    @Test
    func enablingAutoTranslateWithoutCapturePermissionsServesBridge() async throws {
        let denied = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        let permission = FakePermissionController(snapshot: denied)
        let monitor = FakeWindowMonitor()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: false, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: permission,
                monitor: monitor,
                coordinator: TranslatingCoordinator()
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(controller.viewModel.canEnableAutomaticTranslation)
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        controller.viewModel.setAutomaticTranslation(true)
        try await waitForCapture(timeout: 2) { controller.viewModel.isAutomaticTranslationEnabled }
        let session = try #require(controller.session)
        #expect(session.isBridgeActive)
        #expect(!session.isRunning)
        #expect(monitor.startCount == 0)
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        await controller.stop()
    }

    @Test
    func windowOverlayRefusesWithoutCapturePermissionsWhileBridgeWorks() async throws {
        let denied = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        let permission = FakePermissionController(snapshot: denied)
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["qa.editor"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: permission,
                monitor: monitor,
                overlay: overlay,
                coordinator: TranslatingCoordinator(),
                capture: SingleRegionCapturePipeline()
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        #expect(monitor.startCount == 0)
        #expect(!session.isRunning)
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])

        session.start()
        monitor.emit(ActiveWindowDescriptor(
            pid: 42, bundleIdentifier: "qa.editor",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1
        ))
        try await waitForCapture { controller.viewModel.status == .missingPermission }
        #expect(overlay.lastTranslations.isEmpty)
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        await controller.stop()
    }

    @Test
    func localBridgeTranslatesThirtyStringsWithoutABulkCoordinatorCall() async throws {
        let denied = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        let coordinator = OneItemCoordinator()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: FakePermissionController(snapshot: denied),
                coordinator: coordinator
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        let texts = (0..<30).map { "Hello from page \($0) now" }
        let result = try await session.translateBridgeTexts(texts)
        #expect(result.translations == texts.map { "你好 " + $0 })
        #expect(result.retryIndexes.isEmpty)
        #expect(await coordinator.itemCounts == Array(repeating: 3, count: 10))
        #expect(!session.isRunning)
        await controller.stop()
    }

    @Test
    func localBridgeKeepsIneligibleFragmentsWithoutCallingBackend() async throws {
        let coordinator = RecordingBridgeCoordinator()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: FakePermissionController(snapshot: PermissionSnapshot(
                    accessibilityTrusted: false, screenCaptureAuthorized: false,
                    secureInputEnabled: false, sessionLocked: false)),
                coordinator: coordinator
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        let result = try await session.translateBridgeTexts([
            "https://example.com/a",
            "name@example.com",
            "timeout_ms",
            "Hello there friends now",
            "已经是中文",
            "getUserProfile"
        ])
        #expect(result.translations == [
            "https://example.com/a",
            "name@example.com",
            "timeout_ms",
            "你好 Hello there friends now",
            "已经是中文",
            "getUserProfile"
        ])
        #expect(result.retryIndexes.isEmpty)
        #expect(await coordinator.sources == [["Hello there friends now"]])
        await controller.stop()
    }

    @Test
    func localBridgeKeepsCopiedSourceAsSuccessfulOriginal() async throws {
        let coordinator = EchoingCoordinator()
        let logger = RecordingLogger()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: FakePermissionController(snapshot: PermissionSnapshot(
                    accessibilityTrusted: false, screenCaptureAuthorized: false,
                    secureInputEnabled: false, sessionLocked: false)),
                coordinator: coordinator,
                logger: logger
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        let result = try await session.translateBridgeTexts(["Hello world from the page"])
        #expect(result.translations == ["Hello world from the page"])
        #expect(result.retryIndexes.isEmpty)
        #expect(!logger.records.contains { $0.0 == "bridge_item_failed" })
        await controller.stop()
    }

    @Test
    func localBridgeKeepsGoingAfterATransientItemFailure() async throws {
        let coordinator = FlakySecondItemCoordinator()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: FakePermissionController(snapshot: PermissionSnapshot(
                    accessibilityTrusted: false, screenCaptureAuthorized: false,
                    secureInputEnabled: false, sessionLocked: false)),
                coordinator: coordinator
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        let result = try await session.translateBridgeTexts([
            "Hello from page one now",
            "Hello from page two now",
            "Hello from page three now",
            "Hello from page four now",
            "Hello from page five now",
            "Hello from page six now"
        ])
        #expect(result.translations == [
            "你好 Hello from page one now",
            "你好 Hello from page two now",
            "你好 Hello from page three now",
            nil, nil, nil
        ])
        #expect(result.retryIndexes == [3, 4, 5])
        await controller.stop()
    }

    @Test
    func deepSeekBridgeInvalidJSONReturnsRetryInsteadOfThrowing() async throws {
        let coordinator = ThrowingJSONCoordinator()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .deepSeekCloud, localModel: "test"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                permission: FakePermissionController(snapshot: PermissionSnapshot(
                    accessibilityTrusted: false, screenCaptureAuthorized: false,
                    secureInputEnabled: false, sessionLocked: false)),
                coordinator: coordinator
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        let result = try await session.translateBridgeTexts(["Hello from a youtube cue now"])
        #expect(result.translations == [nil])
        #expect(result.retryIndexes == [0])
        await controller.stop()
    }

    @Test
    func chromeWindowSkipsOverlayCaptureWhenBridgeIsActive() async throws {
        let monitor = FakeWindowMonitor()
        let capture = CountingCapturePipeline()
        let overlay = FakeOverlay()
        let schedulerBox = SchedulerBox()
        let logger = RecordingLogger()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                monitor: monitor,
                overlay: overlay,
                coordinator: TranslatingCoordinator(),
                capture: capture,
                schedulerBox: schedulerBox,
                logger: logger
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        #expect(session.isBridgeActive)
        session.start()
        monitor.emit(ActiveWindowDescriptor(
            pid: 42, bundleIdentifier: "com.google.Chrome",
            windowID: 17, frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1, invalidatesOverlay: true
        ))
        try await Task.sleep(for: .milliseconds(300))
        #expect(await capture.count == 0)
        #expect(schedulerBox.value?.submitCount == 0)
        #expect(overlay.lastTranslations.isEmpty)
        #expect(logger.records.contains { $0.0 == "window_skipped_for_bridge" })
        #expect(try await session.translateBridgeTexts(["Hello there"]).translations == ["你好 Hello there"])
        await controller.stop()
    }

    @Test
    func editorWindowStillCapturesWhenBridgeIsActive() async throws {
        let monitor = FakeWindowMonitor()
        let capture = CountingCapturePipeline()
        let schedulerBox = SchedulerBox()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["qa.editor"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                monitor: monitor,
                coordinator: TranslatingCoordinator(),
                capture: capture,
                schedulerBox: schedulerBox
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        session.start()
        monitor.emit(ActiveWindowDescriptor(
            pid: 42, bundleIdentifier: "qa.editor",
            windowID: 17, frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1, invalidatesOverlay: true
        ))
        try await waitForCapture { await capture.count == 1 }
        #expect(await capture.count == 1)
        #expect(schedulerBox.value?.submitCount == 1)
        await controller.stop()
    }

    @Test
    func chromeWindowCapturesWhenBridgeIsInactive() async throws {
        let monitor = FakeWindowMonitor()
        let capture = CountingCapturePipeline()
        let schedulerBox = SchedulerBox()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                monitor: monitor,
                coordinator: TranslatingCoordinator(),
                capture: capture,
                schedulerBox: schedulerBox
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        session.start()
        session.setBridgeActive(false)
        monitor.emit(ActiveWindowDescriptor(
            pid: 42, bundleIdentifier: "com.google.Chrome",
            windowID: 17, frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1, invalidatesOverlay: true
        ))
        try await waitForCapture { await capture.count == 1 }
        #expect(await capture.count == 1)
        #expect(schedulerBox.value?.submitCount == 1)
        await controller.stop()
    }

    @Test
    func bridgeKeepsTranslatingWhileChromeWindowRevisionsKeepRising() async throws {
        let monitor = FakeWindowMonitor()
        let capture = CountingCapturePipeline()
        let schedulerBox = SchedulerBox()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["com.google.Chrome"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                monitor: monitor,
                coordinator: TranslatingCoordinator(),
                capture: capture,
                schedulerBox: schedulerBox
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let session = try #require(controller.session)
        session.start()
        for revision in 1...8 {
            monitor.emit(ActiveWindowDescriptor(
                pid: 42, bundleIdentifier: "com.google.Chrome",
                windowID: 17, frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                revision: UInt64(revision), invalidatesOverlay: true
            ))
            let result = try await session.translateBridgeTexts([
                "Hello from explore \(revision) now"
            ])
            #expect(result.translations == ["你好 Hello from explore \(revision) now"])
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await capture.count == 0)
        #expect(schedulerBox.value?.submitCount == 0)
        await controller.stop()
    }
}

struct BridgeRateLimiterTests {
    @Test
    func burstIsAllowedThenThrottled() {
        let limiter = BridgeRateLimiter(capacity: 3, refillPerSecond: 0, now: { 0 })
        #expect(limiter.allow())
        #expect(limiter.allow())
        #expect(limiter.allow())
        #expect(!limiter.allow())
    }

    @Test
    func tokensRefillOverTime() {
        var clock: TimeInterval = 0
        let limiter = BridgeRateLimiter(capacity: 2, refillPerSecond: 1, now: { clock })
        #expect(limiter.allow())
        #expect(limiter.allow())
        #expect(!limiter.allow())
        clock = 1
        #expect(limiter.allow())
        #expect(!limiter.allow())
    }

    @Test
    func refillIsCappedAtCapacity() {
        var clock: TimeInterval = 0
        let limiter = BridgeRateLimiter(capacity: 2, refillPerSecond: 10, now: { clock })
        #expect(limiter.allow())
        #expect(limiter.allow())
        #expect(!limiter.allow())
        clock = 100
        #expect(limiter.allow())
        #expect(limiter.allow())
        #expect(!limiter.allow())
    }
}

struct ExtensionBridgeSecurityHardeningTests {
    @Test
    func setVideoTranslateRequiresAutoTranslateEnabled() async throws {
        let current = OSAllocatedUnfairLock(initialState: false)
        let session = URLSession(configuration: .ephemeral)
        let server = ExtensionBridgeServer(
            port: 0,
            videoTranslateEnabled: { current.withLock { $0 } },
            setVideoTranslateEnabled: { next in
                current.withLock {
                    $0 = next
                    return $0
                }
            },
            autoTranslateEnabled: { false }
        ) { texts, _ in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        server.start()
        defer { server.stop() }
        var port: UInt16?
        for _ in 0..<200 where port == nil {
            port = server.boundPort
            if port == nil { try? await Task.sleep(for: .milliseconds(10)) }
        }
        let resolvedPort = try #require(port)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(resolvedPort)/video-translate")!)
        req.httpMethod = "POST"
        req.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{\"enabled\":true}".utf8)
        let (_, response) = try await session.data(for: req)
        #expect((response as? HTTPURLResponse)?.statusCode == 503)
        #expect(!current.withLock { $0 })
    }

    @Test
    func bridgeRejectsInvalidHostAndMalformedVideoAsrPayload() async throws {
        let session = URLSession(configuration: .ephemeral)
        let server = ExtensionBridgeServer(port: 0) { texts in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        server.start()
        defer { server.stop() }
        var port: UInt16?
        for _ in 0..<200 where port == nil {
            port = server.boundPort
            if port == nil { try? await Task.sleep(for: .milliseconds(10)) }
        }
        let resolvedPort = try #require(port)

        var badAsr = URLRequest(url: URL(string: "http://127.0.0.1:\(resolvedPort)/video-asr")!)
        badAsr.httpMethod = "POST"
        badAsr.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        badAsr.setValue("application/json", forHTTPHeaderField: "Content-Type")
        badAsr.httpBody = Data("{\"needed\":\"yes\"}".utf8)
        let (_, badAsrRes) = try await session.data(for: badAsr)
        #expect((badAsrRes as? HTTPURLResponse)?.statusCode == 400)

        var badHost = URLRequest(url: URL(string: "http://127.0.0.1:\(resolvedPort)/health")!)
        badHost.httpMethod = "POST"
        badHost.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        badHost.setValue("evil.example:9233", forHTTPHeaderField: "Host")
        let (_, badHostRes) = try await session.data(for: badHost)
        #expect((badHostRes as? HTTPURLResponse)?.statusCode == 403)
    }

    @Test
    func cdpTranslatorValidatesWebSocketLoopbackAndHandlesDuplicateNodeIDsSafely() async throws {
        #expect(CDPInPageTranslator.validatedWebSocketURL("ws://127.0.0.1:9222/devtools/page/1", port: 9222) != nil)
        #expect(CDPInPageTranslator.validatedWebSocketURL("wss://evil.example/ws", port: 9222) == nil)
        #expect(CDPInPageTranslator.validatedWebSocketURL("ws://127.0.0.1:9999/devtools/page/1", port: 9222) == nil)
        #expect(CDPInPageTranslator.validatedWebSocketURL("ws://127.0.0.1:9222/not-devtools", port: 9222) == nil)

        let translator = CDPInPageTranslator(port: 9222)
        // Unknown PID must fail closed even before probing.
        let applicable = await translator.isApplicable(bundleIdentifier: "com.apple.Safari", windowPID: 0)
        #expect(!applicable)
    }

    @Test
    func bridgeSupportsHTTP11KeepAliveAndCorsMaxAge() async throws {
        let server = ExtensionBridgeServer(port: 0) { texts, _ in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        server.start()
        defer { server.stop() }
        var port: UInt16?
        for _ in 0..<200 where port == nil {
            port = server.boundPort
            if port == nil { try? await Task.sleep(for: .milliseconds(10)) }
        }
        let resolvedPort = try #require(port)

        // Two sequential HTTP/1.1 requests over one ephemeral URLSession should reuse
        // the keep-alive connection and expose Keep-Alive / Access-Control-Max-Age headers.
        let session = URLSession(configuration: .ephemeral)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(resolvedPort)/health")!)
        req.httpMethod = "POST"
        req.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        let (d1, r1) = try await session.data(for: req)
        let http1 = try #require(r1 as? HTTPURLResponse)
        #expect(http1.statusCode == 200)
        #expect(http1.value(forHTTPHeaderField: "Connection")?.lowercased() == "keep-alive")
        #expect(http1.value(forHTTPHeaderField: "Access-Control-Max-Age") == "86400")
        let json1 = try #require(try JSONSerialization.jsonObject(with: d1) as? [String: Any])
        #expect(json1["ok"] as? Bool == true)

        let (d2, r2) = try await session.data(for: req)
        let http2 = try #require(r2 as? HTTPURLResponse)
        #expect(http2.statusCode == 200)
        let json2 = try #require(try JSONSerialization.jsonObject(with: d2) as? [String: Any])
        #expect(json2["ok"] as? Bool == true)
    }

    @MainActor
    @Test
    func localBridgeSplitsInvalidResponseBatchIntoSingleItemsAndRescuesHealthySiblings() async throws {
        actor PartialInvalidJSONCoordinator: TranslationCoordinating {
            func selectBackend(kind: BackendKind, modelIdentifier: String) async {}
            func clearCache() async {}
            func cancelPendingRequests() async {}
            func translate(
                snapshot: CaptureSnapshot,
                backend: BackendKind,
                modelIdentifier: String,
                visionFallbackEnabled: Bool
            ) async throws -> EngineOutput {
                if snapshot.regions.count > 1 || snapshot.regions.first?.sourceText == "Bad JSON item" {
                    throw TranslationError.invalidResponse("translation JSON is invalid")
                }
                let translations = snapshot.regions.map { region in
                    RenderedTranslation(region: region, text: "译：" + region.sourceText)
                }
                return EngineOutput(
                    windowRevision: snapshot.descriptor.revision,
                    translations: translations,
                    metrics: EngineMetrics(
                        inputRegionCount: translations.count,
                        eligibleRegionCount: translations.count,
                        cacheHitCount: 0,
                        batchCount: 1,
                        translatedRegionCount: translations.count,
                        durationMilliseconds: 1,
                        status: .success
                    )
                )
            }
        }

        let coordinator = PartialInvalidJSONCoordinator()
        let permissions = FakePermissionController(snapshot: PermissionSnapshot(
            accessibilityTrusted: false, screenCaptureAuthorized: false,
            secureInputEnabled: false, sessionLocked: false))
        let session = TranslationSession(
            monitor: FakeWindowMonitor(),
            capture: FakeCapturePipeline(),
            overlay: FakeOverlay(),
            permissions: permissions,
            coordinatorFactory: { _, _ in coordinator },
            schedulerFactory: { _, _, _ in NoopTranslationScheduler() },
            logger: NullAppRuntimeLogger(),
            statusHandler: { _ in }
        )
        session.configure(
            backends: [],
            backend: .local,
            model: "test",
            visionFallbackEnabled: false
        )
        session.setBridgeActive(true)
        let result = try await session.translateBridgeTexts([
            "First valid line",
            "Bad JSON item",
            "Third valid line"
        ])
        #expect(result.translations == [
            "译：First valid line",
            nil,
            "译：Third valid line"
        ])
        #expect(result.retryIndexes == [1])
        session.stop()
    }

    @MainActor
    @Test(arguments: [true, false])
    func bridgeTextsBlockSecureInputAndSessionLockForLocalAndCloud(secureInput: Bool) async {
        actor CountingCoordinator: TranslationCoordinating {
            private(set) var calls = 0
            func selectBackend(kind: BackendKind, modelIdentifier: String) async {}
            func clearCache() async {}
            func cancelPendingRequests() async {}
            func translate(
                snapshot: CaptureSnapshot,
                backend: BackendKind,
                modelIdentifier: String,
                visionFallbackEnabled: Bool
            ) async throws -> EngineOutput {
                calls += 1
                return EngineOutput(
                    windowRevision: snapshot.descriptor.revision,
                    translations: [],
                    metrics: EngineMetrics(
                        inputRegionCount: 0,
                        eligibleRegionCount: 0,
                        cacheHitCount: 0,
                        batchCount: 0,
                        translatedRegionCount: 0,
                        durationMilliseconds: 0,
                        status: .success
                    )
                )
            }
        }

        let expectedError = CaptureError.protected(secureInput ? .secureInput : .sessionLocked)
        for kind in [BackendKind.local, .deepSeekCloud] {
            let coordinator = CountingCoordinator()
            let permissions = FakePermissionController(snapshot: PermissionSnapshot(
                accessibilityTrusted: true,
                screenCaptureAuthorized: true,
                secureInputEnabled: secureInput,
                sessionLocked: !secureInput
            ))
            let session = TranslationSession(
                monitor: FakeWindowMonitor(),
                capture: FakeCapturePipeline(),
                overlay: FakeOverlay(),
                permissions: permissions,
                coordinatorFactory: { _, _ in coordinator },
                schedulerFactory: { _, _, _ in NoopTranslationScheduler() },
                logger: NullAppRuntimeLogger(),
                statusHandler: { _ in }
            )
            session.configure(
                backends: [],
                backend: kind,
                model: "test",
                visionFallbackEnabled: false
            )
            session.setBridgeActive(true)

            await #expect(throws: expectedError) {
                _ = try await session.translateBridgeTexts(["Hello world"])
            }
            await #expect(throws: expectedError) {
                _ = try await session.translateBridgeTexts(["已经是中文"])
            }
            #expect(await coordinator.calls == 0)
            session.stop()
        }
    }

    @MainActor
    @Test(arguments: [true, false])
    func bridgeTextsPropagateMidFlightProtectionError(secureInput: Bool) async {
        let expectedError = CaptureError.protected(secureInput ? .secureInput : .sessionLocked)
        actor ProtectedThrowingCoordinator: TranslationCoordinating {
            let error: CaptureError
            init(error: CaptureError) { self.error = error }
            func selectBackend(kind: BackendKind, modelIdentifier: String) async {}
            func clearCache() async {}
            func cancelPendingRequests() async {}
            func translate(
                snapshot: CaptureSnapshot,
                backend: BackendKind,
                modelIdentifier: String,
                visionFallbackEnabled: Bool
            ) async throws -> EngineOutput {
                throw error
            }
        }

        for kind in [BackendKind.local, .deepSeekCloud] {
            let coordinator = ProtectedThrowingCoordinator(error: expectedError)
            let permissions = FakePermissionController(snapshot: PermissionSnapshot(
                accessibilityTrusted: false,
                screenCaptureAuthorized: false,
                secureInputEnabled: false,
                sessionLocked: false
            ))
            let session = TranslationSession(
                monitor: FakeWindowMonitor(),
                capture: FakeCapturePipeline(),
                overlay: FakeOverlay(),
                permissions: permissions,
                coordinatorFactory: { _, _ in coordinator },
                schedulerFactory: { _, _, _ in NoopTranslationScheduler() },
                logger: NullAppRuntimeLogger(),
                statusHandler: { _ in }
            )
            session.configure(
                backends: [],
                backend: kind,
                model: "test",
                visionFallbackEnabled: false
            )
            session.setBridgeActive(true)

            await #expect(throws: expectedError) {
                _ = try await session.translateBridgeTexts(["Hello world"])
            }
            session.stop()
        }
    }

    @MainActor
    @Test(arguments: [true, false])
    func inPageTranslationBlocksSecureInputAndSessionLock(secureInput: Bool) async throws {
        actor SpyInPageTranslator: InPageTranslating {
            private(set) var extractCount = 0
            private(set) var applyCount = 0

            func isApplicable(bundleIdentifier: String, windowPID: Int32) async -> Bool {
                true
            }

            func extract(windowRevision: UInt64) async throws -> [InPageText] {
                extractCount += 1
                return [InPageText(nodeID: "n1", id: UUID(), text: "Hello page")]
            }

            func apply(_ replacements: [InPageReplacement]) async throws {
                applyCount += 1
            }
        }

        let inPage = SpyInPageTranslator()
        let capture = CountingCapturePipeline()
        let logger = RecordingLogger()
        let permissions = FakePermissionController(snapshot: PermissionSnapshot(
            accessibilityTrusted: true,
            screenCaptureAuthorized: true,
            secureInputEnabled: secureInput,
            sessionLocked: !secureInput
        ))
        let session = TranslationSession(
            monitor: FakeWindowMonitor(),
            capture: capture,
            overlay: FakeOverlay(),
            permissions: permissions,
            coordinatorFactory: { _, _ in TranslatingCoordinator() },
            schedulerFactory: { _, _, _ in NoopTranslationScheduler() },
            logger: logger,
            statusHandler: { _ in },
            inPage: inPage,
            translatedBundleIdentifiers: ["com.google.Chrome"]
        )
        session.configure(
            backends: [],
            backend: .local,
            model: "test",
            visionFallbackEnabled: false
        )
        session.start()
        defer { session.stop() }
        session.handleWindow(ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.google.Chrome",
            windowID: 1,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1
        ))

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if logger.records.contains(where: { $0.0 == "capture_protected" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(logger.records.contains(where: { $0.0 == "capture_protected" }))
        #expect(await inPage.extractCount == 0)
        #expect(await inPage.applyCount == 0)
        #expect(await capture.count == 0)
    }

    @Test
    func healthReportsDynamicCacheRevisionAndBridgeHardeningEnforcesRFCStrictParsing() async throws {
        let revisionBox = OSAllocatedUnfairLock(initialState: 7)
        let server = ExtensionBridgeServer(
            port: 0,
            cacheRevision: { revisionBox.withLock { $0 } }
        ) { texts in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForBridgePort(server))

        // 1. /health exposes dynamic cacheRevision
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var healthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        healthReq.httpMethod = "POST"
        healthReq.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        let (hData1, hRes1) = try await session.data(for: healthReq)
        #expect((hRes1 as? HTTPURLResponse)?.statusCode == 200)
        let hJson1 = try #require(try JSONSerialization.jsonObject(with: hData1) as? [String: Any])
        #expect(hJson1["cacheRevision"] as? Int == 7)

        revisionBox.withLock { $0 = 12 }
        let (hData2, _) = try await session.data(for: healthReq)
        let hJson2 = try #require(try JSONSerialization.jsonObject(with: hData2) as? [String: Any])
        #expect(hJson2["cacheRevision"] as? Int == 12)

        // 2. Reject HTTP/2.0 request line with structured application/json error
        let badVersion = try #require(sendRawHTTP(
            port: port,
            raw: Data("GET /health HTTP/2.0\r\nHost: 127.0.0.1:\(port)\r\nOrigin: \(ExtensionBridgeServer.allowedOrigin)\r\n\r\n".utf8)
        ))
        #expect(badVersion.status == 400)
        #expect(badVersion.contentType == "application/json")
        #expect(badVersion.json?["code"] as? String == "bad_request")

        // 3. Reject whitespace before colon in header name (RFC 9112 §5.1)
        let badHeaderSpace = try #require(sendRawHTTP(
            port: port,
            raw: Data("GET /health HTTP/1.1\r\nHost : 127.0.0.1:\(port)\r\nOrigin: \(ExtensionBridgeServer.allowedOrigin)\r\n\r\n".utf8)
        ))
        #expect(badHeaderSpace.status == 400)
        #expect(badHeaderSpace.contentType == "application/json")
        #expect(badHeaderSpace.json?["code"] as? String == "bad_request")

        // 4. Reject NUL byte in header block
        var nulRaw = Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nX-Test: a".utf8)
        nulRaw.append(0x00)
        nulRaw.append(Data("b\r\nOrigin: \(ExtensionBridgeServer.allowedOrigin)\r\n\r\n".utf8))
        let nulRes = try #require(sendRawHTTP(port: port, raw: nulRaw))
        #expect(nulRes.status == 400)
        #expect(nulRes.contentType == "application/json")
        #expect(nulRes.json?["code"] as? String == "bad_request")

        // 5. Reject portless Host: 127.0.0.1 when bound to a concrete port
        let portlessHost = try #require(sendRawHTTP(
            port: port,
            raw: Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: \(ExtensionBridgeServer.allowedOrigin)\r\n\r\n".utf8)
        ))
        #expect(portlessHost.status == 403)
        #expect(portlessHost.contentType == "application/json")
        #expect(portlessHost.json?["error"] as? String == "forbidden")
        #expect(portlessHost.json?["code"] as? String == "invalid_host")
    }

    @Test
    func translateEnforcesTotalCharacterCapWeightedRateLimitOptionsRateLimitAndKeepAliveCap() async throws {
        #expect(ExtensionBridgeServer.translateRateLimitCost(textCount: 1, totalCharacters: 50) == 1.0)
        #expect(ExtensionBridgeServer.translateRateLimitCost(textCount: 8, totalCharacters: 32_000) >= 20.0)

        let server = ExtensionBridgeServer(port: 0) { texts in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        server.setMaxRequestsPerConnectionForTesting(2)
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForBridgePort(server))

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Total characters > 32,000 rejected with 413 JSON error
        let oversizedTexts = Array(repeating: String(repeating: "a", count: 3_500), count: 10) // 35,000 chars
        var tooManyCharsReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/translate")!)
        tooManyCharsReq.httpMethod = "POST"
        tooManyCharsReq.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        tooManyCharsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        tooManyCharsReq.httpBody = try JSONSerialization.data(withJSONObject: ["texts": oversizedTexts])
        let (overData, overRes) = try await session.data(for: tooManyCharsReq)
        let overHTTP = try #require(overRes as? HTTPURLResponse)
        #expect(overHTTP.statusCode == 413)
        let overJSON = try #require(try JSONSerialization.jsonObject(with: overData) as? [String: Any])
        #expect(overJSON["code"] as? String == "payload_too_large")

        // 2. Character-weighted token bucket throttles back-to-back 30k-char payloads
        let heavyTexts = Array(repeating: String(repeating: "b", count: 3_000), count: 10) // 30,000 chars -> cost ~20
        var heavyReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/translate")!)
        heavyReq.httpMethod = "POST"
        heavyReq.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        heavyReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        heavyReq.httpBody = try JSONSerialization.data(withJSONObject: ["texts": heavyTexts])
        let (_, firstHeavyRes) = try await session.data(for: heavyReq)
        #expect((firstHeavyRes as? HTTPURLResponse)?.statusCode == 200)
        let (secondHeavyData, secondHeavyRes) = try await session.data(for: heavyReq)
        #expect((secondHeavyRes as? HTTPURLResponse)?.statusCode == 429)
        let secondHeavyJSON = try #require(try JSONSerialization.jsonObject(with: secondHeavyData) as? [String: Any])
        #expect(secondHeavyJSON["code"] as? String == "rate_limited")

        // 3. Keep-alive connection closes on the 2nd request when maxRequestsPerConnection == 2
        let twoRequests = Data(
            "POST /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: \(ExtensionBridgeServer.allowedOrigin)\r\nContent-Length: 0\r\n\r\n"
            .utf8
        )
        let (firstConnHeader, secondConnHeader) = try #require(sendTwoKeepAliveRequests(port: port, request: twoRequests))
        #expect(firstConnHeader == "keep-alive")
        #expect(secondConnHeader == "close")

        // 4. OPTIONS preflight bursts hit lightweight rate limit
        server.setPreflightRateLimiterForTesting(capacity: 3, refillPerSecond: 0)
        let preflightRaw = Data(
            "OPTIONS /translate HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: \(ExtensionBridgeServer.allowedOrigin)\r\nConnection: close\r\n\r\n"
            .utf8
        )
        for _ in 0..<3 {
            let okPreflight = try #require(sendRawHTTP(port: port, raw: preflightRaw))
            #expect(okPreflight.status == 204)
        }
        let throttledPreflight = try #require(sendRawHTTP(port: port, raw: preflightRaw))
        #expect(throttledPreflight.status == 429)
        #expect(throttledPreflight.contentType == "application/json")
        #expect(throttledPreflight.json?["error"] as? String == "too many requests")
        #expect(throttledPreflight.json?["code"] as? String == "rate_limited")
    }

    @Test
    func portCollisionNotifiesOnStartFailureClearsListenerAndLogsFixedTokens() async throws {
        let holder = ExtensionBridgeServer(port: 0) { texts in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        holder.start()
        defer { holder.stop() }
        let busyPort = try await #require(waitForBridgePort(holder))

        let logger = LockedBridgeLogger()
        let failureMessage = OSAllocatedUnfairLock<String?>(initialState: nil)
        let colliding = ExtensionBridgeServer(
            port: busyPort,
            logger: logger,
            onStartFailure: { reason in
                failureMessage.withLock { $0 = reason }
            }
        ) { texts in
            ExtensionBridgeTranslation(translations: texts.map { $0 })
        }
        colliding.start()
        defer { colliding.stop() }

        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if failureMessage.withLock({ $0 != nil }) && !colliding.isListening {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!colliding.isListening)
        let message = try #require(failureMessage.withLock { $0 })
        #expect(message.contains(String(busyPort)))
        let failedLogs = logger.snapshot().filter { $0.0 == "bridge_failed" }
        #expect(!failedLogs.isEmpty)
        #expect(failedLogs.allSatisfy { $0.1["status"] == "address_in_use" })
    }

    @Test
    func translateFailureLogsFixedTokenWithoutRawErrorString() async throws {
        struct SecretLeakError: Error, CustomStringConvertible {
            var description: String { "Bearer secret-raw-error-payload" }
        }
        let logger = LockedBridgeLogger()
        let server = ExtensionBridgeServer(port: 0, logger: logger) { _ in
            throw SecretLeakError()
        }
        server.start()
        defer { server.stop() }
        let port = try await #require(waitForBridgePort(server))

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/translate")!)
        req.httpMethod = "POST"
        req.setValue(ExtensionBridgeServer.allowedOrigin, forHTTPHeaderField: "Origin")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["texts": ["hello"]])
        let (data, res) = try await session.data(for: req)
        #expect((res as? HTTPURLResponse)?.statusCode == 500)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["error"] as? String == "translation failed")
        #expect(json["code"] as? String == "translation_failed")

        let failureLogs = logger.snapshot().filter { $0.0 == "bridge_translate_failed" }
        #expect(failureLogs.first?.1["reason"] == "translation_failed")
        #expect(!failureLogs.contains { ($0.1["reason"] ?? "").contains("secret-raw-error-payload") })
    }

    @MainActor
    @Test
    func configurationPersistenceInvokesOnWriteErrorImmediatelyOnDrainFailure() async {
        let store = FailingSaveStore()
        let persistence = ConfigurationPersistence(store: store)
        var capturedError: ConfigStoreError?
        persistence.onWriteError = { error in
            capturedError = error as? ConfigStoreError
        }
        persistence.enqueue(AppConfiguration(autoTranslateEnabled: true))
        do {
            try await persistence.flush()
            Issue.record("expected flush to throw writeFailure")
        } catch let error as ConfigStoreError {
            #expect(error == .writeFailure)
        } catch {
            Issue.record("unexpected error type")
        }
        #expect(capturedError == .writeFailure)
    }

    private func waitForBridgePort(_ server: ExtensionBridgeServer) async -> UInt16? {
        for _ in 0..<200 {
            if let port = server.boundPort { return port }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private struct RawHTTPResponse {
        let status: Int
        let contentType: String?
        let connectionHeader: String?
        let body: Data
        var json: [String: Any]? {
            try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
    }

    private func sendRawHTTP(port: UInt16, raw: Data) -> RawHTTPResponse? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var noSig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        let written = raw.withUnsafeBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.send(fd, base, buf.count, 0)
        }
        guard written == raw.count else { return nil }
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                received.append(contentsOf: chunk.prefix(n))
            } else {
                break
            }
        }
        return parseRawHTTPResponse(received)
    }

    private func sendTwoKeepAliveRequests(port: UInt16, request: Data) -> (String?, String?)? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var noSig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }

        func readOneResponse(buffer: inout Data) -> RawHTTPResponse? {
            let delimiter = Data("\r\n\r\n".utf8)
            var chunk = [UInt8](repeating: 0, count: 4_096)
            while true {
                if let range = buffer.range(of: delimiter),
                   let headText = String(data: buffer[..<range.lowerBound], encoding: .utf8) {
                    let lines = headText.components(separatedBy: "\r\n")
                    var contentLength = 0
                    for line in lines.dropFirst() {
                        if let sep = line.firstIndex(of: ":"),
                           line[..<sep].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                           let parsed = Int(line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)) {
                            contentLength = parsed
                        }
                    }
                    let totalEnd = range.upperBound + contentLength
                    if buffer.count >= totalEnd {
                        let responseData = buffer.subdata(in: 0..<totalEnd)
                        buffer = buffer.count > totalEnd ? Data(buffer[totalEnd...]) : Data()
                        return parseRawHTTPResponse(responseData)
                    }
                }
                let n = Darwin.recv(fd, &chunk, chunk.count, 0)
                if n > 0 {
                    buffer.append(contentsOf: chunk.prefix(n))
                } else {
                    return nil
                }
            }
        }

        var readBuffer = Data()
        let sent1 = request.withUnsafeBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.send(fd, base, buf.count, 0)
        }
        guard sent1 == request.count, let first = readOneResponse(buffer: &readBuffer) else { return nil }
        let sent2 = request.withUnsafeBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.send(fd, base, buf.count, 0)
        }
        guard sent2 == request.count, let second = readOneResponse(buffer: &readBuffer) else { return nil }
        return (first.connectionHeader?.lowercased(), second.connectionHeader?.lowercased())
    }

    private func parseRawHTTPResponse(_ data: Data) -> RawHTTPResponse? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter),
              let head = String(data: data[..<range.lowerBound], encoding: .utf8) else {
            return nil
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var contentType: String?
        var connectionHeader: String?
        for line in lines.dropFirst() {
            guard let sep = line.firstIndex(of: ":") else { continue }
            let key = line[..<sep].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
            if key == "content-type" { contentType = val }
            if key == "connection" { connectionHeader = val }
        }
        return RawHTTPResponse(
            status: status,
            contentType: contentType,
            connectionHeader: connectionHeader,
            body: Data(data[range.upperBound...])
        )
    }
}

private final class LockedBridgeLogger: AppRuntimeLogger, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [(String, [String: String])]())
    func event(_ code: String, fields: [String: String]) {
        lock.withLock { $0.append((code, fields)) }
    }
    func snapshot() -> [(String, [String: String])] {
        lock.withLock { $0 }
    }
}

private actor FailingSaveStore: ConfigurationStoring {
    func load() async throws -> AppConfiguration { AppConfiguration() }
    func save(_ configuration: AppConfiguration) async throws {
        throw ConfigStoreError.writeFailure
    }
}
