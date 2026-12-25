import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import GlobalTranslatorCapture
import GlobalTranslatorCore

struct VisionOCRTests {
    @Test
    func translatedTextGetsBudgetBeforeChineseAndNumericNoise() async throws {
        let noise = (0..<30).map { index in
            VisionTextObservation(text: "中文菜单 \(index)", boundingBox: CGRect(x: 0.01, y: 0.01, width: 0.1, height: 0.02), confidence: 0.9)
        }
        let text = VisionTextObservation(text: "Please save your changes", boundingBox: CGRect(x: 0.2, y: 0.4, width: 0.6, height: 0.04), confidence: 0.95)
        let service = VisionOCRService(recognizer: RecordingVisionRecognizer(fast: noise + [text], accurate: []))
        let result = try await service.recognize(image: try #require(makeTestImage()), window: ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1), revision: 1)
        #expect(result.first?.text == text.text)
        #expect(result.count <= 24)
    }

    @Test
    func fastRecognitionAvoidsAccurateWhenConfidenceIsGood() async throws {
        let recognizer = RecordingVisionRecognizer(fast: [
            VisionTextObservation(text: "  hello  world ", boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.2), confidence: 0.9)
        ], accurate: [])
        let service = VisionOCRService(recognizer: recognizer)

        let values = try await service.recognize(
            image: try #require(makeTestImage()),
            window: ActiveWindowDescriptor(pid: 1, bundleIdentifier: "foreign", frame: CGRect(x: 0, y: 0, width: 100, height: 100), revision: 1),
            revision: 1
        )

        #expect(values.map(\.text) == ["hello world"])
        #expect(await recognizer.levels() == [.fast])
    }

    @Test
    func lowConfidenceRecognitionRunsBoundedAccurateFallbackAndCapsResults() async throws {
        let low = VisionTextObservation(text: "low", boundingBox: CGRect(x: 0, y: 0, width: 0.1, height: 0.1), confidence: 0.1)
        let values = (0..<30).map { index in
            VisionTextObservation(
                text: "value-\(index)",
                boundingBox: CGRect(x: 0.01, y: 0.01, width: 0.1, height: 0.1),
                confidence: 0.8
            )
        }
        let recognizer = RecordingVisionRecognizer(fast: [low], accurate: values)
        let service = VisionOCRService(recognizer: recognizer)

        let result = try await service.recognize(
            image: try #require(makeTestImage()),
            window: ActiveWindowDescriptor(pid: 1, bundleIdentifier: "foreign", frame: CGRect(x: 0, y: 0, width: 100, height: 100), revision: 1),
            revision: 1
        )

        #expect(result.count == 24)
        #expect(await recognizer.levels() == [.fast, .accurate])
    }

    @Test
    func anyLowConfidenceFastObservationTriggersAccurateFallback() async throws {
        let recognizer = RecordingVisionRecognizer(
            fast: [
                VisionTextObservation(text: "high", boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), confidence: 0.95),
                VisionTextObservation(text: "low", boundingBox: CGRect(x: 0.4, y: 0.1, width: 0.2, height: 0.2), confidence: 0.2)
            ],
            accurate: [
                VisionTextObservation(text: "accurate", boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), confidence: 0.9)
            ]
        )
        let service = VisionOCRService(recognizer: recognizer)

        _ = try await service.recognize(
            image: try #require(makeTestImage()),
            window: ActiveWindowDescriptor(pid: 1, bundleIdentifier: "foreign", frame: CGRect(x: 0, y: 0, width: 100, height: 100), revision: 1),
            revision: 1
        )

        #expect(await recognizer.levels() == [.fast, .accurate])
    }

    @Test
    func e5rtCacheRepairDetectsEmptySkeletonBundlesAndPreservesHealthyBundles() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("e5rt-repair-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let healthyRoot = tempRoot.appendingPathComponent("healthy", isDirectory: true)
        let healthyANE = healthyRoot
            .appendingPathComponent("26B131/HASH1/MODEL1.bundle/H17G.bundle/main/main_ane", isDirectory: true)
        try fm.createDirectory(at: healthyANE, withIntermediateDirectories: true)
        try Data("hash".utf8).write(to: healthyANE.appendingPathComponent("model.anehash"))

        #expect(!VisionE5RTCacheRepair.hasCorruptedBundle(in: healthyRoot, fileManager: fm))
        #expect(!VisionE5RTCacheRepair.repairIfCorrupted(in: healthyRoot, fileManager: fm))
        #expect(fm.fileExists(atPath: healthyRoot.path))

        let brokenRoot = tempRoot.appendingPathComponent("broken", isDirectory: true)
        let brokenANE = brokenRoot
            .appendingPathComponent("26B131/HASH2/MODEL2.bundle/H17G.bundle/main/main_ane", isDirectory: true)
        try fm.createDirectory(at: brokenANE, withIntermediateDirectories: true)

        #expect(VisionE5RTCacheRepair.hasCorruptedBundle(in: brokenRoot, fileManager: fm))
        #expect(VisionE5RTCacheRepair.repairIfCorrupted(in: brokenRoot, fileManager: fm))
        #expect(!fm.fileExists(atPath: brokenRoot.path))
    }

    @Test
    func visionFrameworkRecognizerReadsDarkModeChineseAndEnglishText() async throws {
        let width = 760
        let height = 200
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        ("自动化" as NSString).draw(at: CGPoint(x: 28, y: 132), withAttributes: attrs)
        ("Connect an account so the agent can run automations." as NSString)
            .draw(at: CGPoint(x: 28, y: 74), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        let image = try #require(context.makeImage())
        let recognizer = VisionFrameworkRecognizer(recognitionLanguages: ScreenshotTranslateSupport.recognitionLanguages)
        let observations = try await recognizer.recognize(image: image, level: .accurate)
        let joined = ScreenshotOCRAssembler.joinedText(from: observations)
        #expect(joined.contains("自动化"))
        #expect(joined.contains("Connect an account"))
    }

    @Test
    func visionANEErrorClassifierMatchesOnlyE5RTOrANEFailures() {
        let e5rtError = NSError(
            domain: "com.apple.e5rt",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Failed to compile E5RT bundle"]
        )
        let espressoError = NSError(
            domain: "VNErrorDomain",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "Could not create espresso context for ANE"]
        )
        let genericError = NSError(
            domain: "VNErrorDomain",
            code: 11,
            userInfo: [NSLocalizedDescriptionKey: "Image dimensions are invalid"]
        )
        #expect(VisionFrameworkRecognizer.isE5RTOrANEError(e5rtError))
        #expect(VisionFrameworkRecognizer.isE5RTOrANEError(espressoError))
        #expect(!VisionFrameworkRecognizer.isE5RTOrANEError(genericError))
    }
}

actor RecordingVisionRecognizer: VisionTextRecognizing {
    let fast: [VisionTextObservation]
    let accurate: [VisionTextObservation]
    private var calls: [OCRRecognitionLevel] = []

    init(fast: [VisionTextObservation], accurate: [VisionTextObservation]) {
        self.fast = fast
        self.accurate = accurate
    }

    func recognize(image: CGImage, level: OCRRecognitionLevel) async throws -> [VisionTextObservation] {
        calls.append(level)
        return level == .fast ? fast : accurate
    }

    func levels() -> [OCRRecognitionLevel] { calls }
}
