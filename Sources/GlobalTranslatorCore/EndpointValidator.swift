import Foundation

public enum EndpointValidationError: Error, Equatable, Sendable {
    case invalidScheme
    case credentialsNotAllowed
    case queryNotAllowed
    case fragmentNotAllowed
    case hostNotLoopback
    case reservedPort
}

public enum EndpointValidator {
    /// Port reserved by this app's local extension bridge (`ExtensionBridgeServer`).
    /// Pointing the local LLM endpoint at it creates a self-loop.
    public static let reservedBridgePort = 9_233

    public static func validateLocalBaseURL(_ url: URL) throws -> URL {
        guard let scheme = url.scheme, scheme.caseInsensitiveCompare("http") == .orderedSame else {
            throw EndpointValidationError.invalidScheme
        }
        guard url.user == nil, url.password == nil else {
            throw EndpointValidationError.credentialsNotAllowed
        }
        guard url.query == nil else {
            throw EndpointValidationError.queryNotAllowed
        }
        guard url.fragment == nil else {
            throw EndpointValidationError.fragmentNotAllowed
        }
        guard let host = url.host?.lowercased(), ["localhost", "127.0.0.1", "::1"].contains(host) else {
            throw EndpointValidationError.hostNotLoopback
        }
        if url.port == reservedBridgePort {
            throw EndpointValidationError.reservedPort
        }
        return url
    }
}
