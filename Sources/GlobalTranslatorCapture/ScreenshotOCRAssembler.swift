import CoreGraphics
import Foundation

public struct RegionOCRBlock: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    /// Normalized lower-left coordinates in `[0, 1] x [0, 1]` of the original cropped image.
    public let boundingBox: CGRect
    /// Estimated number of visual lines merged into this block (`>= 1`).
    public let lineCount: Int
    public let confidence: Float

    public init(
        id: UUID = UUID(),
        text: String,
        boundingBox: CGRect,
        lineCount: Int = 1,
        confidence: Float = 1.0
    ) {
        self.id = id
        self.text = text
        self.boundingBox = boundingBox
        self.lineCount = max(1, lineCount)
        self.confidence = confidence
    }
}

public struct RegionOCRResult: Equatable, Sendable {
    public let joinedText: String
    public let blocks: [RegionOCRBlock]

    public init(joinedText: String, blocks: [RegionOCRBlock]) {
        self.joinedText = joinedText
        self.blocks = blocks
    }
}

/// Joins Vision observations into reading-order text and spatial blocks for
/// screenshot translate. Overlay OCR still uses `VisionOCRService` (24-region budget).
public enum ScreenshotOCRAssembler {
    /// Normalized Vision Y distance treated as the same line.
    public static let lineTolerance: CGFloat = 0.02

    public static func joinedText(from observations: [VisionTextObservation]) -> String {
        let lines = groupedLines(readingOrder(observations))
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func assembleBlocks(from observations: [VisionTextObservation]) -> [RegionOCRBlock] {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let cleaned: [(text: String, box: CGRect, confidence: Float)] = observations.compactMap { obs in
            let text = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let box = obs.boundingBox.standardized.intersection(unit)
            guard !text.isEmpty, !box.isNull, !box.isEmpty, box.width > 0.001, box.height > 0.001 else {
                return nil
            }
            return (text, box, min(max(obs.confidence, 0), 1))
        }
        guard !cleaned.isEmpty else { return [] }

        // Step 1: group into visual lines, keeping horizontally separated columns/buttons split.
        let orderedObs = readingOrder(cleaned.map {
            VisionTextObservation(text: $0.text, boundingBox: $0.box, confidence: $0.confidence)
        })
        var lineBlocks: [RegionOCRBlock] = []
        var activeText = ""
        var activeBox = CGRect.zero
        var activeConfidenceSum: Float = 0
        var activeCount = 0

        func flushLineSegment() {
            guard activeCount > 0, !activeText.isEmpty else { return }
            lineBlocks.append(RegionOCRBlock(
                text: activeText,
                boundingBox: activeBox,
                lineCount: 1,
                confidence: activeConfidenceSum / Float(activeCount)
            ))
            activeText = ""
            activeBox = .zero
            activeConfidenceSum = 0
            activeCount = 0
        }

        for obs in orderedObs {
            let text = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let box = obs.boundingBox.standardized
            guard !text.isEmpty else { continue }
            if activeCount == 0 {
                activeText = text
                activeBox = box
                activeConfidenceSum = obs.confidence
                activeCount = 1
                continue
            }
            let sameLine = abs(activeBox.midY - box.midY) <= max(lineTolerance, min(activeBox.height, box.height) * 0.55)
            let gap = box.minX - activeBox.maxX
            let maxInlineGap = max(min(activeBox.height, box.height) * 1.5, 0.035)
            if sameLine && gap >= -0.015 && gap <= maxInlineGap {
                activeText = joinInlineText(activeText, text)
                activeBox = activeBox.union(box)
                activeConfidenceSum += obs.confidence
                activeCount += 1
            } else {
                flushLineSegment()
                activeText = text
                activeBox = box
                activeConfidenceSum = obs.confidence
                activeCount = 1
            }
        }
        flushLineSegment()

        // Step 2: merge tightly stacked consecutive paragraph lines with aligned edges & matching font height.
        // Scan existing merged blocks so multi-column layouts (left col line 1 -> right col line 1 -> left col line 2)
        // still attach each line to the right column instead of only checking `merged.last`.
        var merged: [RegionOCRBlock] = []
        for candidate in lineBlocks {
            let candHeight = candidate.boundingBox.height
            var matchedIndex: Int?
            for index in merged.indices.reversed() {
                let previous = merged[index]
                let prevLineHeight = previous.boundingBox.height / CGFloat(max(1, previous.lineCount))
                let minH = min(prevLineHeight, candHeight)
                let maxH = max(prevLineHeight, candHeight)
                let heightSimilar = maxH > 0 && (minH / maxH) >= 0.72
                let avgLineHeight = (prevLineHeight + candHeight) * 0.5
                let verticalGap = previous.boundingBox.minY - candidate.boundingBox.maxY
                let tightVerticalGap = verticalGap >= -avgLineHeight * 0.25 && verticalGap <= avgLineHeight * 0.65
                let leftAligned = abs(previous.boundingBox.minX - candidate.boundingBox.minX) <= 0.03
                let centerAligned = abs(previous.boundingBox.midX - candidate.boundingBox.midX) <= 0.03
                    && abs(previous.boundingBox.width - candidate.boundingBox.width) <= max(previous.boundingBox.width, candidate.boundingBox.width) * 0.45
                let horizontalOverlap = min(previous.boundingBox.maxX, candidate.boundingBox.maxX) - max(previous.boundingBox.minX, candidate.boundingBox.minX)
                let hasOverlap = horizontalOverlap > 0
                let prevLineWidthOK = candidate.boundingBox.width <= previous.boundingBox.width * 1.45
                    && previous.boundingBox.width <= candidate.boundingBox.width * 2.2
                if heightSimilar && tightVerticalGap && (leftAligned || centerAligned) && hasOverlap && prevLineWidthOK {
                    matchedIndex = index
                    break
                }
            }
            if let matchIndex = matchedIndex {
                let previous = merged[matchIndex]
                let totalLines = previous.lineCount + candidate.lineCount
                let combinedConfidence = (previous.confidence * Float(previous.lineCount) + candidate.confidence * Float(candidate.lineCount))
                    / Float(totalLines)
                let combinedText = joinWrappedLines(previous.text, candidate.text)
                merged[matchIndex] = RegionOCRBlock(
                    id: previous.id,
                    text: combinedText,
                    boundingBox: previous.boundingBox.union(candidate.boundingBox),
                    lineCount: totalLines,
                    confidence: combinedConfidence
                )
            } else {
                merged.append(candidate)
            }
        }
        return merged
    }

    public static func remapBoundingBox(_ box: CGRect, fromContentRect contentRect: CGRect) -> CGRect? {
        guard contentRect.width > 0, contentRect.height > 0 else { return nil }
        let remapped = CGRect(
            x: (box.minX - contentRect.minX) / contentRect.width,
            y: (box.minY - contentRect.minY) / contentRect.height,
            width: box.width / contentRect.width,
            height: box.height / contentRect.height
        ).standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !remapped.isNull, !remapped.isEmpty, remapped.width > 0.001, remapped.height > 0.001 else {
            return nil
        }
        return remapped
    }

    private static func joinInlineText(_ lhs: String, _ rhs: String) -> String {
        guard let last = lhs.last, let first = rhs.first else { return lhs + rhs }
        if isCJK(last) && isCJK(first) {
            return lhs + rhs
        }
        return lhs + " " + rhs
    }

    private static func joinWrappedLines(_ lhs: String, _ rhs: String) -> String {
        guard let last = lhs.last, let first = rhs.first else { return lhs + rhs }
        if isCJK(last) && isCJK(first) {
            return lhs + rhs
        }
        if lhs.hasSuffix("-") && lhs.count >= 2 && first.isASCII && first.isLetter {
            return String(lhs.dropLast()) + rhs
        }
        return lhs + " " + rhs
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
        }
    }

    public static func readingOrder(_ observations: [VisionTextObservation]) -> [VisionTextObservation] {
        guard observations.count > 1 else { return observations }
        let items = observations.map { (observation: $0, box: $0.boundingBox.standardized) }
        let byVertical = items.sorted { lhs, rhs in
            if lhs.box.midY != rhs.box.midY {
                return lhs.box.midY > rhs.box.midY
            }
            return lhs.box.minX < rhs.box.minX
        }

        var ordered: [VisionTextObservation] = []
        ordered.reserveCapacity(items.count)
        var currentLine: [(observation: VisionTextObservation, box: CGRect)] = []
        var anchorY: CGFloat = 0

        for item in byVertical {
            if currentLine.isEmpty {
                currentLine.append(item)
                anchorY = item.box.midY
            } else if abs(anchorY - item.box.midY) <= lineTolerance {
                currentLine.append(item)
            } else {
                appendSortedLine(&currentLine, into: &ordered)
                currentLine.append(item)
                anchorY = item.box.midY
            }
        }
        if !currentLine.isEmpty {
            appendSortedLine(&currentLine, into: &ordered)
        }
        return ordered
    }

    private static func appendSortedLine(
        _ line: inout [(observation: VisionTextObservation, box: CGRect)],
        into ordered: inout [VisionTextObservation]
    ) {
        if line.count > 1 {
            line.sort { lhs, rhs in
                if lhs.box.minX != rhs.box.minX {
                    return lhs.box.minX < rhs.box.minX
                }
                return lhs.box.midY > rhs.box.midY
            }
        }
        for item in line {
            ordered.append(item.observation)
        }
        line.removeAll(keepingCapacity: true)
    }

    public static func groupedLines(_ observations: [VisionTextObservation]) -> [String] {
        var lines: [String] = []
        var current: [String] = []
        var currentY: CGFloat?
        for observation in observations {
            let text = observation.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let y = observation.boundingBox.standardized.midY
            if let lastY = currentY, abs(lastY - y) > lineTolerance {
                let line = current.joined(separator: " ")
                if !line.isEmpty { lines.append(line) }
                current = [text]
                currentY = y
            } else {
                current.append(text)
                if currentY == nil { currentY = y }
            }
        }
        let last = current.joined(separator: " ")
        if !last.isEmpty { lines.append(last) }
        return lines
    }
}

public protocol RegionTextRecognizing: Sendable {
    func recognizeJoinedText(image: CGImage) async throws -> String
    func recognizeStructured(image: CGImage) async throws -> RegionOCRResult
}

public extension RegionTextRecognizing {
    func recognizeStructured(image: CGImage) async throws -> RegionOCRResult {
        let joined = try await recognizeJoinedText(image: image)
        return RegionOCRResult(joinedText: joined, blocks: [])
    }
}

public struct NullRegionOCR: RegionTextRecognizing {
    public init() {}
    public func recognizeJoinedText(image: CGImage) async throws -> String { "" }
}

public final class RegionVisionOCRService: RegionTextRecognizing, @unchecked Sendable {
    public let recognizer: any VisionTextRecognizing
    public let lowConfidenceThreshold: Float
    public let maximumDimension: Int

    public init(
        recognizer: any VisionTextRecognizing = VisionFrameworkRecognizer(
            recognitionLanguages: ScreenshotTranslateSupport.recognitionLanguages
        ),
        lowConfidenceThreshold: Float = 0.65,
        maximumDimension: Int = 2_560
    ) {
        self.recognizer = recognizer
        self.lowConfidenceThreshold = min(max(lowConfidenceThreshold, 0), 1)
        self.maximumDimension = max(256, maximumDimension)
    }

    public func recognizeJoinedText(image: CGImage) async throws -> String {
        try await recognizeStructured(image: image).joinedText
    }

    public func recognizeStructured(image: CGImage) async throws -> RegionOCRResult {
        let ocrImage = CGImageUtilities.downsample(image, maximumDimension: maximumDimension) ?? image
        let observations = try await recognizer.recognize(image: ocrImage, level: .accurate)
        let joined = ScreenshotOCRAssembler.joinedText(from: observations)
        if !joined.isEmpty {
            let blocks = ScreenshotOCRAssembler.assembleBlocks(from: observations)
            return RegionOCRResult(joinedText: joined, blocks: blocks)
        }
        guard max(image.width, image.height) < 1_600,
              image.width >= 8,
              image.height >= 8,
              let padded = CGImageUtilities.paddedForOCRWithLayout(image) else {
            return RegionOCRResult(joinedText: joined, blocks: [])
        }
        let retryObservations = try await recognizer.recognize(image: padded.image, level: .accurate)
        let remapped: [VisionTextObservation] = retryObservations.compactMap { obs in
            guard let mapped = ScreenshotOCRAssembler.remapBoundingBox(
                obs.boundingBox,
                fromContentRect: padded.contentNormalizedRect
            ) else {
                return nil
            }
            return VisionTextObservation(
                text: obs.text,
                boundingBox: mapped,
                confidence: obs.confidence
            )
        }
        let retryJoined = ScreenshotOCRAssembler.joinedText(from: remapped)
        let retryBlocks = ScreenshotOCRAssembler.assembleBlocks(from: remapped)
        return RegionOCRResult(joinedText: retryJoined, blocks: retryBlocks)
    }
}
