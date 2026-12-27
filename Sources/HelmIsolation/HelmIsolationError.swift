import Foundation
import HelmCore

public enum HelmIsolationError: Error, Sendable, LocalizedError, Equatable {
    case invalidWorkspace(String)
    case emptyCommand
    case seatbeltFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidWorkspace(let detail):
            return "Invalid workspace path: \(detail)"
        case .emptyCommand:
            return "Sandbox command must not be empty."
        case .seatbeltFailed(let detail):
            return "Seatbelt sandbox execution failed: \(detail)"
        }
    }
}
