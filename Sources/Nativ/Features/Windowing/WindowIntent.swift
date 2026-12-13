import Foundation

enum NativWindowIntent: Equatable {
    case activate
    case newChat
    case openChat(UUID)
    case openTab(ControlPanelTab)
    case openExtensionPage(String)
    case openModel(String)
    case openSpeechModels
    case toggleSidebar
    case collapseSidebarSections
}

extension ControlPanelNavigation {
    func perform(_ intent: NativWindowIntent) {
        switch intent {
        case .activate:
            break
        case .newChat:
            createChat()
        case .openChat(let sessionID):
            openChatSession(sessionID)
        case .openTab(let tab):
            open(tab)
        case .openExtensionPage(let pageID):
            openExtensionPage(pageID)
        case .openModel(let repoID):
            openModelDiscovery(repoID: repoID)
        case .openSpeechModels:
            openSpeechModelDiscovery()
        case .toggleSidebar:
            toggleSidebar()
        case .collapseSidebarSections:
            collapseAllSections()
        }
    }
}

extension NativWindowIntent {
    init?(modelURL url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "amsi-nativ", parts.host?.lowercased() == "model",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 3, path[0].isEmpty,
              let owner = String(path[1]).removingPercentEncoding,
              let name = String(path[2]).removingPercentEncoding,
              [owner, name].allSatisfy(Self.isValidModelLinkComponent) else { return nil }
        self = .openModel("\(owner)/\(name)")
    }

    private static func isValidModelLinkComponent(_ component: String) -> Bool {
        guard (1...96).contains(component.utf8.count),
              let first = component.first, let last = component.last,
              !".-".contains(first), !".-".contains(last),
              !component.contains(".."), !component.contains("--") else { return false }
        return component.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte)
                || (48...57).contains(byte) || [45, 46, 95].contains(byte)
        }
    }
}
