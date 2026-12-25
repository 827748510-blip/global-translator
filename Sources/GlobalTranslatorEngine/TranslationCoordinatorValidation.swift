import Foundation
import GlobalTranslatorCore

func validateTranslationResult(
    _ result: TranslationResult,
    expectedRequest: TranslationRequest
) throws {
    guard result.windowRevision == expectedRequest.windowRevision else {
        throw TranslationError.invalidResponse("translation revision does not match request")
    }
    let expectedIDs = Set(expectedRequest.items.map(\.id))
    guard result.translations.count == expectedIDs.count else {
        throw TranslationError.invalidResponse("translation IDs do not match request")
    }
    var actualSet = Set<UUID>()
    actualSet.reserveCapacity(result.translations.count)
    for translation in result.translations {
        guard actualSet.insert(translation.segmentId).inserted else {
            throw TranslationError.invalidResponse("translation IDs do not match request")
        }
    }
    guard actualSet == expectedIDs else {
        throw TranslationError.invalidResponse("translation IDs do not match request")
    }
    let sourceCountByID = Dictionary(
        expectedRequest.items.map { ($0.id, $0.sourceText.count) },
        uniquingKeysWith: { max($0, $1) }
    )
    guard result.translations.allSatisfy({
        let text = $0.simplifiedChineseText.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = TranslationRequestValidator.outputCharacterLimit(
            sourceCharacters: sourceCountByID[$0.segmentId] ?? 0
        )
        return !text.isEmpty && text.count <= limit
    }) else {
        throw TranslationError.invalidResponse("translation text is empty or too long")
    }
}

func engineFailureStatus(for error: TranslationError) -> EngineFailureStatus {
    switch error {
    case .missingCredential: return .missingCredential
    case .unauthorized: return .unauthorized
    case .forbidden: return .forbidden
    case .rateLimited: return .rateLimited
    case .serverFailure: return .serverFailure
    case .timeout: return .timeout
    case .networkFailure: return .networkFailure
    case .redirectRejected: return .redirectRejected
    case .modelUnavailable: return .modelUnavailable
    case .invalidConfiguration: return .invalidConfiguration
    case .invalidRequest: return .invalidRequest
    case .invalidResponse: return .invalidResponse
    }
}
