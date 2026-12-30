import CoreGraphics
import CoreML
import Foundation
import NaturalLanguage
import os
import Vision

public enum OCRRecognitionLevel: String, Codable, Equatable, Sendable {
    case fast
    case accurate
}

public struct VisionTextObservation: Codable, Equatable, Sendable {
    public let text: String
    public let boundingBox: CGRect
    public let confidence: Float
    public let rotationDegrees: Float?

    public init(
        text: String,
        boundingBox: CGRect,
        confidence: Float,
        rotationDegrees: Float? = nil
    ) {
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
        self.rotationDegrees = rotationDegrees
    }
}

public protocol VisionTextRecognizing: Sendable {
    func recognize(image: CGImage, level: OCRRecognitionLevel) async throws -> [VisionTextObservation]
}

public protocol VisionOCRProviding: Sendable {
    func recognize(
        image: CGImage,
        window: ActiveWindowDescriptor,
        revision: UInt64
    ) async throws -> [VisionTextObservation]
}

public final class VisionOCRService: VisionOCRProviding, @unchecked Sendable {
    public let recognizer: any VisionTextRecognizing
    public let maxRegions: Int
    public let lowConfidenceThreshold: Float

    public init(
        recognizer: any VisionTextRecognizing = VisionFrameworkRecognizer(),
        maxRegions: Int = 24,
        lowConfidenceThreshold: Float = 0.65
    ) {
        self.recognizer = recognizer
        self.maxRegions = min(max(maxRegions, 0), 24)
        self.lowConfidenceThreshold = min(max(lowConfidenceThreshold, 0), 1)
    }

    public func recognize(
        image: CGImage,
        window: ActiveWindowDescriptor,
        revision: UInt64
    ) async throws -> [VisionTextObservation] {
        let fast = try await recognizer.recognize(image: image, level: .fast)
        let selected: [VisionTextObservation]
        if fast.isEmpty || fast.contains(where: { $0.confidence < lowConfidenceThreshold }) {
            selected = try await recognizer.recognize(image: image, level: .accurate)
        } else {
            selected = fast
        }
        return normalized(selected)
    }

    public static func detectLanguage(in text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage?.rawValue
    }

    private func normalized(_ observations: [VisionTextObservation]) -> [VisionTextObservation] {
        var seen = Set<String>()
        let normalized = observations.compactMap { observation -> VisionTextObservation? in
            let text = observation.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let box = observation.boundingBox.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !text.isEmpty, !box.isNull, !box.isEmpty, observation.confidence >= 0,
                  seen.insert(text + "|\(box.minX)|\(box.minY)|\(box.width)|\(box.height)").inserted else { return nil }
            return VisionTextObservation(
                text: text,
                boundingBox: box,
                confidence: min(max(observation.confidence, 0), 1),
                rotationDegrees: observation.rotationDegrees
            )
        }
        var eligible: [VisionTextObservation] = []
        var other: [VisionTextObservation] = []
        for observation in normalized {
            if TextFilter.shouldTranslate(observation.text) {
                eligible.append(observation)
            } else {
                other.append(observation)
            }
        }
        return Array((eligible + other).prefix(maxRegions))
    }
}

public enum VisionE5RTCacheRepair {
    public static func defaultCacheRoot(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let bundleIdentifier = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleIdentifier.isEmpty,
              let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return cachesURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)
    }

    public static func hasCorruptedBundle(in root: URL, fileManager: FileManager = .default) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        var outerBundles: [URL] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "bundle" else { continue }
            let parentExt = url.deletingLastPathComponent().pathExtension
            if parentExt != "bundle" {
                outerBundles.append(url)
                enumerator.skipDescendants()
            }
        }
        for bundleURL in outerBundles {
            if !containsRegularFile(in: bundleURL, fileManager: fileManager) {
                return true
            }
        }
        return false
    }

    private static func containsRegularFile(in directory: URL, fileManager: FileManager) -> Bool {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return false
        }
        for case let item as URL in enumerator {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                return true
            }
        }
        return false
    }

    @discardableResult
    public static func repairIfCorrupted(in root: URL?, fileManager: FileManager = .default) -> Bool {
        guard let root, hasCorruptedBundle(in: root, fileManager: fileManager) else {
            return false
        }
        do {
            try fileManager.removeItem(at: root)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    public static func purgeCache(in root: URL?, fileManager: FileManager = .default) -> Bool {
        guard let root, fileManager.fileExists(atPath: root.path) else {
            return false
        }
        do {
            try fileManager.removeItem(at: root)
            return true
        } catch {
            return false
        }
    }
}

@available(macOS 14.0, *)
public final class VisionFrameworkRecognizer: VisionTextRecognizing, @unchecked Sendable {
    private enum ComputePreference {
        case automatic
        case gpu
        case cpu
    }

    private struct FallbackState: Sendable {
        var didCheckStartupCache = false
        var preferNonANE = false
    }

    private static let ocrQueue = DispatchQueue(
        label: "global-translator.vision-ocr",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let ocrConcurrencyLimiter = DispatchSemaphore(value: 2)
    private static let fallbackState = OSAllocatedUnfairLock(initialState: FallbackState())

    public let recognitionLanguages: [String]

    public init(recognitionLanguages: [String] = []) {
        self.recognitionLanguages = recognitionLanguages
    }

    public func recognize(image: CGImage, level: OCRRecognitionLevel) async throws -> [VisionTextObservation] {
        try Task.checkCancellation()
        let languages = recognitionLanguages
        let sendableImage = SendableCGImage(image)
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                Self.ocrQueue.async {
                    Self.ocrConcurrencyLimiter.wait()
                    defer { Self.ocrConcurrencyLimiter.signal() }
                    if cancelledFlag.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    autoreleasepool {
                        let shouldCheckCache = Self.fallbackState.withLock { state -> Bool in
                            if !state.didCheckStartupCache {
                                state.didCheckStartupCache = true
                                return true
                            }
                            return false
                        }
                        if shouldCheckCache {
                            VisionE5RTCacheRepair.repairIfCorrupted(in: VisionE5RTCacheRepair.defaultCacheRoot())
                        }

                        let preferNonANE = Self.fallbackState.withLock { $0.preferNonANE }
                        var attempts: [(ComputePreference, OCRRecognitionLevel)] = preferNonANE
                            ? [(.gpu, level), (.cpu, level)]
                            : [(.automatic, level), (.gpu, level), (.cpu, level)]
                        if level == .accurate {
                            attempts.append((.cpu, .fast))
                        }

                        var lastError: Error?
                        var normalizedImage: CGImage?
                        var didNormalize = false
                        for (index, attempt) in attempts.enumerated() {
                            if cancelledFlag.withLock({ $0 }) {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            let targetImage: CGImage
                            if index == 0 {
                                targetImage = sendableImage.image
                            } else {
                                if !didNormalize {
                                    didNormalize = true
                                    normalizedImage = CGImageUtilities.normalizedSRGB(sendableImage.image)
                                }
                                targetImage = normalizedImage ?? sendableImage.image
                            }
                            do {
                                let observations = try Self.performVisionRequest(
                                    image: targetImage,
                                    level: attempt.1,
                                    languages: languages,
                                    compute: attempt.0
                                )
                                continuation.resume(returning: observations)
                                return
                            } catch {
                                lastError = error
                                if attempt.0 == .automatic && Self.isE5RTOrANEError(error) {
                                    VisionE5RTCacheRepair.purgeCache(in: VisionE5RTCacheRepair.defaultCacheRoot())
                                    Self.fallbackState.withLock { state in
                                        state.preferNonANE = true
                                    }
                                }
                            }
                        }
                        continuation.resume(throwing: lastError ?? CaptureError.captureFailed)
                    }
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
        }
    }

    static func isE5RTOrANEError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 6 {
            depth += 1
            let haystack = "\(nsError.domain) \(nsError.localizedDescription) \(String(describing: nsError.userInfo))"
                .lowercased()
            if haystack.contains("e5rt")
                || haystack.contains("e5bundle")
                || haystack.contains("espresso")
                || haystack.contains("neural engine")
                || haystack.contains("com.apple.ane")
                || haystack.contains("anecompiler")
                || haystack.contains("anef") {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private static func performVisionRequest(
        image: CGImage,
        level: OCRRecognitionLevel,
        languages: [String],
        compute: ComputePreference
    ) throws -> [VisionTextObservation] {
        var output: [VisionTextObservation] = []
        let request = VNRecognizeTextRequest { request, _ in
            guard let observations = request.results as? [VNRecognizedTextObservation] else { return }
            output = observations.compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return VisionTextObservation(
                    text: candidate.string,
                    boundingBox: observation.boundingBox,
                    confidence: candidate.confidence,
                    rotationDegrees: Self.rotationDegrees(for: observation, imageWidth: image.width, imageHeight: image.height)
                )
            }
        }
        request.recognitionLevel = level == .fast ? .fast : .accurate
        request.usesLanguageCorrection = (level == .accurate)
        if languages.isEmpty {
            request.automaticallyDetectsLanguage = true
        } else {
            request.recognitionLanguages = languages
            request.automaticallyDetectsLanguage = false
        }
        if compute != .automatic,
           let stageDevices = try? request.supportedComputeStageDevices[.main] {
            let selected: MLComputeDevice? = switch compute {
            case .automatic:
                nil
            case .gpu:
                stageDevices.first {
                    if case .gpu = $0 { return true }
                    return false
                }
            case .cpu:
                stageDevices.first {
                    if case .cpu = $0 { return true }
                    return false
                }
            }
            if let selected {
                request.setComputeDevice(selected, for: .main)
            }
        }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        return output
    }

    private static func rotationDegrees(
        for observation: VNRecognizedTextObservation,
        imageWidth: Int,
        imageHeight: Int
    ) -> Float? {
        let dx = (observation.topRight.x - observation.topLeft.x) * CGFloat(max(1, imageWidth))
        let dy = (observation.topRight.y - observation.topLeft.y) * CGFloat(max(1, imageHeight))
        guard abs(dx) > 0.5 || abs(dy) > 0.5 else { return nil }
        return Float(atan2(dy, dx) * 180.0 / .pi)
    }
}

private struct SendableCGImage: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}
