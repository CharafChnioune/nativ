import Foundation
import NativServerKit
import Observation

struct StudioProposal {
    let teamID: UUID
    let original: StudioGraph
    let graph: StudioGraph
    let reason: String
    var benchmark: String?
    var testedRevision: UUID?
}

@MainActor @Observable
final class StudioStore {
    static let shared = StudioStore()
    var library = StudioLibrary()
    var selected: UUID?
    var selection: Set<UUID> = []
    var zoom = 0.9
    var inspector = true
    var panel = "Ontwerp"
    var message = ""
    var syncStatus = ""
    let transfers = StudioTransfers()
    private var draftProposal: StudioProposal?
    var proposal: StudioProposal? {
        get {
            if let draftProposal { return draftProposal }
            guard let team = selectedTeam, let review = team.pendingReview, team.learning != .off else { return nil }
            var candidate = review.candidate ?? team.graph
            if review.candidate == nil {
                guard let index = candidate.nodes.firstIndex(where: { $0.id == review.node }) else { return nil }
                candidate.nodes[index].prompt = review.instruction
            }
            return StudioProposal(teamID: team.id, original: team.graph, graph: candidate, reason: review.instruction,
                                  benchmark: team.evaluation, testedRevision: review.revision)
        }
        set { draftProposal = newValue }
    }

    func dismissProposal() {
        draftProposal = nil
        if selectedTeam?.pendingReview != nil { change { $0.pendingReview = nil } }
    }
    var preparing = false
    var prompt = ""
    var undoStack = [StudioGraph]()
    var redoStack = [StudioGraph]()
    var focusRun: UUID?
    var models = [String]()
    var mediaProfiles = [GenerationProfile]()
    var mediaIssues = [String]()
    var testing = ""
    var steering: StudioChange?
    var selectedTeam: StudioTeam? { library.teams.first { $0.id == selected && !$0.archived } }
    var runs: [StudioRun] { library.runs.filter { $0.team == selected }.sorted { $0.created > $1.created } }
    var current: StudioRun? { runs.first { $0.id == focusRun } ?? runs.first }
    var activeSelection: UUID? { selection.count == 1 ? selection.first : nil }
    var teamChats: [UUID: UUID] = [:]
    @ObservationIgnored weak var model: NativModel?
    @ObservationIgnored weak var chat: ChatViewModel?
    @ObservationIgnored weak var mcp: MCPHostManager?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored var jobs = [UUID: Task<Void, Never>]()
    @ObservationIgnored var preparations = [UUID: ComputerChatTurn]()
    @ObservationIgnored var approvals = [UUID: StudioApproval]()
    @ObservationIgnored var busy = false
    @ObservationIgnored private var unavailable = false
    @ObservationIgnored let url: URL

    init(url: URL? = nil) {
        self.url = url ?? URL.applicationSupportDirectory
            .appendingPathComponent(NativBuildIdentity.applicationSupportDirectoryName)
            .appendingPathComponent("AgentStudio/teams.json")
        do {
            guard let restored = try StudioJournal(source: self.url).load() else { return }
            library = restored
            for i in library.runs.indices where library.runs[i].host == StudioSync.nodeID &&
                    !library.runs[i].untouchedSchedule && !library.runs[i].untouchedEvent {
                library.runs[i].interrupted()
            }
            if url == nil {
                selected = UserDefaults.standard.string(forKey: "studio.team").flatMap(UUID.init(uuidString:))
                if let data = UserDefaults.standard.data(forKey: "studio.chats") {
                    teamChats = (try? JSONDecoder().decode([UUID: UUID].self, from: data)) ?? [:]
                }
                restoreView()
            }
        } catch {
            unavailable = true
            message = "De studiobibliotheek kon niet worden geopend. Het bestand is bewaard. \(error.localizedDescription)"
        }
    }

    func attach(_ model: NativModel, chat: ChatViewModel, mcp: MCPHostManager) {
        self.model = model
        self.chat = chat
        self.mcp = mcp
        guard timer == nil, !unavailable else { return }
        #if DEBUG
        StudioQualification.start(self)
        #endif
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func refreshModels() async {
        guard let model else { return }
        let installed = try? await LocalModelLibrary.availableModels(searchPaths: model.clientSettings.localModelSearchPaths)
        models = Set((installed ?? []).filter(\.isEligibleForLanguageModelPicker).map(\.repoID)).sorted()
        await refreshMediaProfiles()
    }

    func refreshMediaProfiles() async {
        guard let connection = model?.generationConnection(), let host = connection.baseURL.host,
              ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) else { mediaProfiles = []; return }
        var profiles = [GenerationProfile]()
        var issues = [String]()
        for kind in GenerationModality.allCases {
            let client = NativGenerationClient(modality: kind, connection: connection)
            do {
                let available = try await client.models().filter { $0.deployment == "local" }
                profiles += available.filter { $0.readiness == "ready" }
                if !available.contains(where: { $0.readiness == "ready" }) {
                    let reasons = Set(available.compactMap(\.unavailableReason))
                    issues.append(kind.rawValue + " · " + (reasons.isEmpty
                        ? "Geen lokaal model gereed." : reasons.sorted().joined(separator: " ")))
                }
            } catch { issues.append(kind.rawValue + " · " + error.localizedDescription) }
        }
        if !Task.isCancelled { mediaProfiles = profiles; mediaIssues = issues }
    }

    func encoded(_ state: StudioLibrary) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(state)
    }

    @discardableResult func save() -> Bool {
        guard !unavailable else { return false }
        do {
            try StudioJournal(source: url).save(encoded(library))
            return true
        } catch { message = "Opslaan mislukt. \(error.localizedDescription)"; return false }
    }

    func tick(now: Date = Date()) async {
        guard !unavailable, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            refreshTransfers()
            var publication = library.publication
            publication.availability = transfers.availability(library.files ?? [])
            publication.toolHost = StudioSync.nodeID
            publication.sharedTools = StudioToolCatalog.shared.publication
            let peers = try await StudioSync.exchange(encoded(publication), files: transfers.offers)
            let snapshots = try peers.map { try JSONDecoder().decode(StudioLibrary.self, from: $0) }
            transfers.receive(snapshots)
            for peer in snapshots { await StudioToolCatalog.shared.receive(peer.sharedTools ?? [], host: peer.toolHost) }
            let before = library
            for peer in snapshots {
                library.receive(peer, host: StudioSync.nodeID)
            }
            syncStatus = StudioSync.waitingForPeers ? "Wacht op de andere Mac" :
                (StudioSync.connectedCount == 0 ? "Deze Mac" : "\(StudioSync.connectedCount + 1) Macs verbonden")
            for i in library.teams.indices {
                let team = library.teams[i]
                guard !team.archived, team.conflict == nil, let version = team.active, team.schedule.enabled,
                      !team.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let safe = !version.graph.nodes.contains { $0.kind == .tool }
                guard StudioSync.isPrimary || (safe && team.schedule.takeover && StudioSync.mayTakeOver) else { continue }
                let slots = library.teams[i].schedule.due(now: now)
                for slot in slots {
                    var run = StudioRun(team: team.id, version: version, input: team.input, host: StudioSync.nodeID,
                                        chat: teamChats[team.id], simulated: false, slot: slot.date)
                    guard !library.runs.contains(where: { $0.key == run.key }) else { continue }
                    run.localTakeover = !StudioSync.isPrimary
                    run.deliveryHost = team.schedule.workHost ?? run.host
                    if slot.merged { run.phase = .merged }
                    library.runs.append(run)
                }
            }
            if StudioSync.isPrimary {
                library.reclaimComputations(from: snapshots, host: StudioSync.nodeID)
            }
            if library != before, !save() { library = before; return }
            let existing = Set(before.runs.map(\.id))
            for run in library.runs where (run.slot != nil || run.event != nil) && !existing.contains(run.id) {
                if let destination = run.localDestination(on: StudioSync.nodeID, teamChats: teamChats) {
                    rememberDestination(destination, for: run.id)
                }
            }
            try processEvents()
            refreshTransfers()
            finishReadyDeliveries()
            for value in library.runs where value.slot != nil && value.phase == .queued && value.host == StudioSync.nodeID {
                guard let team = owner(value), team.schedule.enabled, team.conflict == nil, canStartSlot(value.id),
                      StudioSync.isPrimary || (value.localTakeover && team.schedule.takeover && StudioSync.mayTakeOver)
                else { continue }
                resume(value.id)
            }
            deliverReports()
        } catch {
            transfers.receive([])
            syncStatus = "Synchronisatie wacht · \(error.localizedDescription)"
        }
    }

    func select(_ id: UUID?) {
        rememberView()
        selected = id
        UserDefaults.standard.set(id?.uuidString, forKey: "studio.team")
        undoStack = []
        redoStack = []
        proposal = nil
        panel = "Ontwerp"
        focusRun = nil
        prompt = ""
        testing = ""
        steering = nil
        message = ""
        restoreView()
    }

    func rememberView() {
        guard let selected else { return }
        UserDefaults.standard.set(zoom, forKey: "studio.zoom.\(selected)")
        UserDefaults.standard.set(selection.map(\.uuidString), forKey: "studio.selection.\(selected)")
    }

    func restoreView() {
        selection = []
        zoom = 0.9
        guard let selected else { return }
        let saved = UserDefaults.standard.double(forKey: "studio.zoom.\(selected)")
        if saved > 0 { zoom = saved }
        selection = Set((UserDefaults.standard.stringArray(forKey: "studio.selection.\(selected)") ?? [])
            .compactMap(UUID.init(uuidString:)).filter { selectedTeam?.graph.node($0) != nil })
    }

    func linkChat() {
        guard let selected, let session = chat?.currentSessionID else { return }
        teamChats[selected] = session
        saveChatLinks()
    }

    func create(_ team: StudioTeam) {
        library.teams.insert(team, at: 0)
        select(team.id)
        linkChat()
        selection = Set(team.graph.nodes.prefix(1).map(\.id))
        save()
    }

    func change(_ update: (inout StudioTeam) -> Void) {
        guard let index = library.teams.firstIndex(where: { $0.id == selected }) else { return }
        let previous = library.teams[index]
        update(&library.teams[index])
        guard previous != library.teams[index] else { return }
        library.teams[index].touch()
        save()
    }

    func edit(_ graph: StudioGraph, undoable: Bool = true) {
        guard let team = selectedTeam, graph != team.graph else { return }
        if undoable {
            undoStack = Array((undoStack + [team.graph]).suffix(100))
            redoStack = []
        }
        change { $0.graph = graph }
        selection.formIntersection(graph.nodes.map(\.id))
    }

    func undo(redo: Bool = false) {
        guard let graph = selectedTeam?.graph else { return }
        if redo, let next = redoStack.popLast() {
            undoStack.append(graph)
            edit(next, undoable: false)
        } else if !redo, let prev = undoStack.popLast() {
            redoStack.append(graph)
            edit(prev, undoable: false)
        }
    }

    func add(_ kind: StudioKind, at point: CGPoint) {
        guard var graph = selectedTeam?.graph else { return }
        let node = StudioNode(kind: kind, title: kind.title, x: point.x, y: point.y, target: StudioSync.nodeID)
        graph.nodes.append(node)
        edit(graph)
        selection = [node.id]
        inspector = true
    }

    func publish(_ reason: String = "Handmatig gepubliceerd") {
        guard var team = selectedTeam else { return }
        do {
            try team.publish(reason)
            change { $0 = team }
        } catch { report(error) }
    }

    func report(_ error: Error) {
        message = error.localizedDescription
        if let node = (error as? StudioProblem)?.node {
            selection = [node]
            inspector = true
            panel = "Ontwerp"
        }
    }
}
