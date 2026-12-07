import Foundation

enum ChatImportAlert: Identifiable, Equatable {
    case originalModel(String)
    case switchModel(String)
    case modelMissing(String)
    case contextExceeded(modelID: String, tokenCount: Int, contextWindow: Int)
    case failed(String)

    var id: String {
        switch self {
        case .originalModel:
            "original-model"
        case .switchModel:
            "switch-model"
        case .modelMissing:
            "model-missing"
        case .contextExceeded:
            "context-exceeded"
        case .failed:
            "failed"
        }
    }

    var title: String {
        switch self {
        case .originalModel:
            String(localized: "Original model")
        case .switchModel:
            String(localized: "Switch models?")
        case .modelMissing:
            String(localized: "Model required")
        case .contextExceeded:
            String(localized: "Chat is too long to continue")
        case .failed:
            String(localized: "Couldn’t import chat")
        }
    }

    var message: String {
        switch self {
        case let .originalModel(modelID):
            String(localized: "This chat was created with \(modelID). You can continue with it or choose another downloaded model.")
        case let .switchModel(modelID):
            String(localized: "This chat was created with \(modelID). You can switch to it or continue with any downloaded model.")
        case let .modelMissing(modelID):
            String(localized: "This chat was created with \(modelID), which is not downloaded. You can find it in Models or continue with another downloaded model.")
        case let .contextExceeded(modelID, tokenCount, contextWindow):
            String(localized: "This chat uses \(tokenCount) tokens, which exceeds \(modelID)’s \(contextWindow)-token context window. You can view it, but not continue it.")
        case let .failed(message):
            message
        }
    }
}
