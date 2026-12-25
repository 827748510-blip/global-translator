import CoreGraphics
import Foundation
import Testing
@testable import GlobalTranslatorCapture

struct ScreenshotOCRTests {
    @Test
    func assemblerJoinsTopToBottomThenLeftToRight() {
        let hello = VisionTextObservation(
            text: "Hello",
            boundingBox: CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.05),
            confidence: 0.9
        )
        let world = VisionTextObservation(
            text: "world",
            boundingBox: CGRect(x: 0.35, y: 0.7, width: 0.2, height: 0.05),
            confidence: 0.9
        )
        let next = VisionTextObservation(
            text: "Next line",
            boundingBox: CGRect(x: 0.1, y: 0.4, width: 0.4, height: 0.05),
            confidence: 0.9
        )
        let joined = ScreenshotOCRAssembler.joinedText(from: [next, world, hello])
        #expect(joined == "Hello world\nNext line")
    }

    @Test
    func assemblerSkipsEmptyObservations() {
        let empty = VisionTextObservation(text: "   ", boundingBox: CGRect(x: 0, y: 0, width: 0.1, height: 0.1), confidence: 1)
        #expect(ScreenshotOCRAssembler.joinedText(from: [empty]) == "")
    }

    @Test
    func regionOCRUsesSingleAccuratePass() async throws {
        let recognizer = RecordingVisionRecognizer(
            fast: [
                VisionTextObservation(
                    text: "Fast text",
                    boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1),
                    confidence: 0.99
                )
            ],
            accurate: [
                VisionTextObservation(
                    text: "Please save",
                    boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1),
                    confidence: 0.9
                )
            ]
        )
        let service = RegionVisionOCRService(recognizer: recognizer)
        let text = try await service.recognizeJoinedText(image: try #require(makeTestImage()))
        #expect(text == "Please save")
        #expect(await recognizer.levels() == [.accurate])
    }

    @Test
    func regionOCRKeepsChineseAndEnglish() async throws {
        let recognizer = RecordingVisionRecognizer(
            fast: [],
            accurate: [
                VisionTextObservation(
                    text: "Hello 世界",
                    boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.5, height: 0.1),
                    confidence: 0.92
                )
            ]
        )
        let service = RegionVisionOCRService(recognizer: recognizer)
        let text = try await service.recognizeJoinedText(image: try #require(makeTestImage()))
        #expect(text == "Hello 世界")
        #expect(await recognizer.levels() == [.accurate])
    }

    @Test
    func regionOCRDownsamplesOversizedScreenshotTo2560() async throws {
        let capturingRecognizer = ImageSizeCapturingRecognizer()
        let service = RegionVisionOCRService(recognizer: capturingRecognizer)
        let oversized = try #require(makeTestImage(width: 5_120, height: 2_560))
        _ = try await service.recognizeJoinedText(image: oversized)
        let seen = try #require(await capturingRecognizer.firstSize)
        #expect(seen.width == 2_560)
        #expect(seen.height == 1_280)
    }

    @Test
    func regionOCRRetriesPaddedImageWhenInitialPassIsEmpty() async throws {
        let capturingRecognizer = ImageSizeCapturingRecognizer()
        let service = RegionVisionOCRService(recognizer: capturingRecognizer)
        let smallCrop = try #require(makeTestImage(width: 120, height: 40))
        _ = try await service.recognizeJoinedText(image: smallCrop)
        let sizes = await capturingRecognizer.allSizes
        #expect(sizes.count == 2)
        #expect(sizes[0] == CGSize(width: 120, height: 40))
        #expect(sizes[1].width > sizes[0].width)
        #expect(sizes[1].height > sizes[0].height)
    }

    @Test
    func readingOrderIsStrictWeakOrderAcrossDenseLines() {
        let items = (0..<30).map { idx in
            let row = idx / 5
            let col = idx % 5
            return VisionTextObservation(
                text: "r\(row)c\(col)",
                boundingBox: CGRect(
                    x: 0.1 + Double(4 - col) * 0.15,
                    y: 0.8 - Double(row) * 0.1 - Double(col % 2) * 0.005,
                    width: 0.1,
                    height: 0.03
                ),
                confidence: 0.95
            )
        }
        let ordered = ScreenshotOCRAssembler.readingOrder(items)
        #expect(ordered.count == 30)
        #expect(ordered.prefix(5).map(\.text) == ["r0c4", "r0c3", "r0c2", "r0c1", "r0c0"])
    }

    @Test
    func assembleBlocksSplitsColumnsAndMergesParagraphLines() {
        let leftLine1 = VisionTextObservation(
            text: "Hello",
            boundingBox: CGRect(x: 0.05, y: 0.70, width: 0.14, height: 0.04),
            confidence: 0.95
        )
        let leftLine1b = VisionTextObservation(
            text: "world",
            boundingBox: CGRect(x: 0.20, y: 0.70, width: 0.14, height: 0.04),
            confidence: 0.95
        )
        let leftLine2 = VisionTextObservation(
            text: "second line",
            boundingBox: CGRect(x: 0.05, y: 0.64, width: 0.26, height: 0.04),
            confidence: 0.92
        )
        let rightButton = VisionTextObservation(
            text: "Cancel",
            boundingBox: CGRect(x: 0.75, y: 0.70, width: 0.16, height: 0.04),
            confidence: 0.98
        )
        let blocks = ScreenshotOCRAssembler.assembleBlocks(from: [rightButton, leftLine2, leftLine1b, leftLine1])
        #expect(blocks.count == 2)
        #expect(blocks.contains { $0.text == "Hello world second line" && $0.lineCount == 2 })
        #expect(blocks.contains { $0.text == "Cancel" && $0.lineCount == 1 })
    }

    @Test
    func remapBoundingBoxInvertsPaddedLayoutAccurately() {
        let contentRect = CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.6)
        let paddedBox = CGRect(x: 0.3, y: 0.35, width: 0.4, height: 0.3)
        let remapped = ScreenshotOCRAssembler.remapBoundingBox(paddedBox, fromContentRect: contentRect)
        #expect(remapped != nil)
        if let remapped {
            #expect(abs(remapped.minX - 0.25) < 0.001)
            #expect(abs(remapped.minY - 0.25) < 0.001)
            #expect(abs(remapped.width - 0.5) < 0.001)
            #expect(abs(remapped.height - 0.5) < 0.001)
        }
    }
}

private actor ImageSizeCapturingRecognizer: VisionTextRecognizing {
    private(set) var firstSize: CGSize?
    private(set) var allSizes: [CGSize] = []

    func recognize(image: CGImage, level _: OCRRecognitionLevel) async throws -> [VisionTextObservation] {
        let size = CGSize(width: image.width, height: image.height)
        if firstSize == nil {
            firstSize = size
        }
        allSizes.append(size)
        return []
    }
}
