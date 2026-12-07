import NativExtensionSDK
import SwiftUI

/// The Knowledge page in the sidebar (fork feature).
@MainActor
final class KnowledgeExtension: NativHostExtension {
    static let identifier = "io.github.charafchnioune.nativ.knowledge"
    static let pageID = identifier + ".page"

    // The sidebar shows these titles as they are, so they are translated here.
    let manifest = NativExtensionManifest(
        id: identifier, version: "1.0.0", minimumNativVersion: "1.0.0", displayName: String(localized: "Knowledge"),
        summary: String(localized: "Search your own files, folders, web pages and recordings from any chat."), developer: "Amsi Nativ fork contributors",
        systemImage: "books.vertical", included: true, enabledByDefault: true, runtime: .builtIn,
        contributions: .init(sidebar: [.init(id: pageID, title: String(localized: "Knowledge"), systemImage: "books.vertical", order: 240)])
    )

    private let projects: ChatProjectStore

    init(projects: ChatProjectStore) {
        self.projects = projects
    }

    func activate(context: NativExtensionHostContext) {}
    func deactivate() {}

    func makePage(id: String, context: NativExtensionPageContext) -> AnyView? {
        guard id == Self.pageID else { return nil }
        return AnyView(KnowledgeView(model: context.model, projects: projects))
    }
}
