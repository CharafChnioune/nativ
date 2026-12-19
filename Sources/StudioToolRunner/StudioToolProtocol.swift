import Foundation

/// A Data-only XPC boundary. The helper has no callback into app services.
@objc(AMSIStudioToolProtocol)
protocol StudioToolProtocol {
    func evaluate(_ request: Data, reply: @escaping (Data?) -> Void)
}

struct StudioToolRequest: Codable, Sendable {
    let source: String
    let input: String

    static let sourceLimit = 12 * 1024
    static let inputLimit = 128 * 1024
    static let outputLimit = 64 * 1024
}
