import Foundation

enum StudioAccess: String, Codable, CaseIterable {
    case automatic = "Automatisch", ask = "Eerst vragen", deny = "Blokkeren"

    func restricting(_ other: Self) -> Self {
        if self == .deny || other == .deny { return .deny }
        return self == .ask || other == .ask ? .ask : .automatic
    }
}

struct StudioRule: Codable, Equatable {
    var access = StudioAccess.ask
    var folder = ""
    var recipient = ""
    var host = ""
    var action = ""
    var calendarID: String?
    var calendarTitle: String?
}

struct StudioPolicy: Codable, Equatable {
    var team = StudioAccess.automatic
    var tools: [String: StudioRule] = [:]
    var agents: [UUID: StudioAccess] = [:]

    func access(node: StudioNode, agents owners: [UUID], host: String, arguments: String) -> StudioAccess {
        let rule = tools[node.tool] ?? StudioRule()
        guard host == node.target, !host.isEmpty, rule.host.isEmpty || rule.host == host,
              let args = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
        else { return .deny }
        let access = (owners + [node.id]).reduce(team.restricting(rule.access)) {
            $0.restricting(agents[$1] ?? .automatic)
        }
        guard access != .deny else { return .deny }
        if node.tool == PublicSourceTool.name {
            guard let request = try? PublicSourceTool.Request(arguments: arguments),
                  rule.action.isEmpty || request.source == rule.action else { return .deny }
        } else if !rule.action.isEmpty, args["action"] as? String != rule.action { return .deny }
        if !rule.folder.isEmpty, !["write_file", "patch", "read_file", "search_files", "studio_download", "studio_deliver", StudioDossier.name].contains(node.tool) {
            return .deny
        }
        if node.tool == StudioDossier.name {
            guard rule.recipient.isEmpty else { return .deny }
            return StudioDossier.requiredTools.reduce(access) { decision, tool in
                var underlying = node
                underlying.tool = tool
                return decision.restricting(self.access(node: underlying, agents: owners, host: host, arguments: arguments))
            }
        }
        if node.tool == "studio_deliver" || node.tool == "studio_download" {
            guard rule.recipient.isEmpty else { return .deny }
            var underlying = node
            underlying.tool = node.tool == "studio_deliver" ? "read_file" : "write_file"
            return access.restricting(self.access(node: underlying, agents: owners, host: host, arguments: arguments))
        }
        if !rule.recipient.isEmpty {
            guard args["to"] as? String == rule.recipient, args["cc"] == nil, args["bcc"] == nil else { return .deny }
            // An opaque provider can reinterpret recipient fields. Show the real payload.
            return .ask
        }
        if ["terminal", "chat_work", "computer_use"].contains(node.tool) { return .ask }
        return access
    }
}

enum StudioScope: String, CaseIterable, Codable {
    case run = "Opdracht", agent = "Agent", team = "Team", project = "Project", personal = "Persoonlijk"

    static func suggested(_ text: String) -> Self {
        let s = text.lowercased()
        if s.contains("mijn voorkeur") || s.contains("voor alle teams") { return .personal }
        if s.contains("dit project") { return .project }
        if s.contains("dit team") || s.contains("voortaan") { return .team }
        if s.contains("deze agent") { return .agent }
        return .run
    }
}

struct StudioMemory: Codable, Identifiable, Equatable {
    var id = UUID()
    var team: UUID
    var project: String
    var projectKey: UUID?
    var run: UUID?
    var agent: UUID?
    var scope: StudioScope
    var text: String
    var source: String
    var updated = Date()
    var removed = false
    var previous: Date?
    var alternative: String?

    func visible(to node: StudioNode, in owner: StudioTeam, runID: UUID) -> Bool {
        guard node.readsMemory, !removed, alternative == nil else { return false }
        switch scope {
        case .agent: return team == owner.id && agent == node.id
        case .run: return team == owner.id && run == runID
        case .team: return team == owner.id
        case .project: return belongs(to: owner)
        case .personal: return true
        }
    }

    func belongs(to owner: StudioTeam) -> Bool {
        guard !owner.project.isEmpty, !project.isEmpty else { return false }
        // Legacy records have no stable identity. Only the original team may
        // see them until the owner explicitly attaches them to a project.
        return (projectKey ?? team) == (owner.projectKey ?? owner.id)
    }
}

enum StudioLearning: String, Codable, CaseIterable {
    case off = "Uit", review = "Eerst beoordelen", auto = "Na geslaagde proef"
}

struct StudioTest: Codable, Identifiable, Equatable {
    var id = UUID()
    var input: String
    var expected: String
    var forbidden = ""
    var holdout = false
    var sourceCheck: StudioLearningSources.Check?

    func passes(_ output: String) -> Bool {
        if let sourceCheck { return sourceCheck.matches(output) }
        func contains(_ phrase: String) -> Bool {
            if phrase.allSatisfy(\.isNumber) {
                return output.range(of: #"(?<!\d)(?<!\d[.,])"# + phrase + #"(?!\d|[.,]\d)"#,
                                    options: .regularExpression) != nil
            }
            return output.localizedCaseInsensitiveContains(phrase)
        }
        return !expected.isEmpty && contains(expected) && (forbidden.isEmpty || !contains(forbidden))
    }
}

struct StudioVersion: Codable, Identifiable, Equatable {
    var id = UUID()
    var graph: StudioGraph
    var date = Date()
    var reason: String
    var learningEvidence: StudioLearningEvidence?
}

struct StudioTeam: Codable, Identifiable, Equatable {
    struct Review: Codable, Equatable {
        let revision: UUID
        let node: UUID
        let instruction: String
        // Old libraries stored just the first agent's replacement prompt.
        var candidate: StudioGraph?
    }

    var id = UUID()
    var title: String
    var project = ""
    var projectKey: UUID?
    var input = ""
    var graph = StudioGraph()
    var active: StudioVersion?
    var versions: [StudioVersion] = []
    var policy = StudioPolicy()
    var schedule = StudioSchedule()
    var learning = StudioLearning.review
    var learnAfterRun: Bool?
    var learnAfterFailure: Bool?
    var learningControls: [UUID]?
    var learningFixtures: [StudioLearningFixture]?
    var learningEvidence: StudioLearningEvidence?
    var learningIncident: StudioLearningIncident?
    var learningFileProof: StudioLearningFileProof?
    var evaluation: String?
    var pendingReview: Review?
    var tests: [StudioTest] = []
    var modified = Date()
    var revision = UUID()
    var ancestors: [UUID] = []
    var conflict: StudioGraph?
    var base: StudioGraph?
    var archived = false

    mutating func touch() {
        ancestors = Array((ancestors + [revision]).suffix(128))
        revision = UUID()
        modified = Date()
    }

    mutating func publish(_ reason: String) throws {
        _ = try graph.ordered()
        guard conflict == nil else { throw StudioProblem("Los eerst de wijzigingen van je andere Mac op.") }
        guard active?.graph != graph else { return }
        let version = StudioVersion(graph: graph, reason: reason)
        active = version
        versions.append(version)
    }

    // Roles, drafts and benchmarks travel. Permissions, credentials, saved sessions
    // and automatic execution are never granted by an imported project.
    struct Archive: Codable {
        var title: String
        var project: String
        var input: String
        var graph: StudioGraph
        var tests: [StudioTest]
        var schedule: StudioSchedule
    }

    var archive: Archive {
        var disabled = schedule
        disabled.enabled = false
        return Archive(title: title, project: project, input: input, graph: graph, tests: tests, schedule: disabled)
    }

    static func importing(_ archive: Archive) throws -> StudioTeam {
        guard archive.graph.nodes.count <= 500, archive.graph.edges.count <= 2500,
              Set(archive.graph.nodes.map(\.id)).count == archive.graph.nodes.count,
              Set(archive.graph.edges.map(\.id)).count == archive.graph.edges.count,
              archive.graph.nodes.allSatisfy({ abs($0.x) < 1e6 && abs($0.y) < 1e6 }) else {
            throw StudioProblem("Dit ontwerp bevat ongeldige blokken.")
        }
        var copy = StudioTeam(title: archive.title, project: archive.project, input: archive.input, graph: archive.graph)
        copy.tests = archive.tests
        copy.schedule = archive.schedule
        copy.schedule.enabled = false
        copy.policy.team = .ask
        return copy
    }
}

enum StudioPhase: String, Codable {
    case queued = "In de rij", running = "Bezig", waiting = "Wacht", done = "Klaar"
    case failed = "Mislukt", skipped = "Overgeslagen", paused = "Gepauzeerd"
    case cancelled = "Gestopt", uncertain = "Controle nodig", merged = "Samengevoegd"
}

struct StudioStep: Codable, Equatable {
    var phase = StudioPhase.queued
    var input = ""
    var output = ""
    var detail = ""
    var model = ""
    var host = ""
    var arguments: String?
    var memory: [UUID] = []
    var started: Date?
    var finished: Date?
    var branch: Bool?
    var dispatched = false
    var reviewRevision: UUID?
    var reviewScope: String?
    var version: String?
    var compute: String?
    var pendingMedia: GenerationChatJobReference?
    var mediaStopRequested: Bool?
    var actionID: UUID?
    var attempts: Int?
    var evidence: [String]?
    var access: StudioAccess?
    var executedArgumentsDigest: String?
}

/// Each transfer names the exact run, immutable design and waiting action.
/// The chain order, rather than either Mac's wall clock, determines ownership.
struct StudioHandoff: Codable, Equatable {
    let id: UUID
    let runID: UUID
    let versionID: UUID
    let nodeID: UUID
    let from: String
    let to: String
    let receipts: [UUID]
}

struct StudioRun: Codable, Identifiable, Equatable {
    var id = UUID()
    var team: UUID
    var version: StudioVersion
    var input: String
    var host: String
    var chat: UUID?
    var simulated: Bool
    var shortSimulation: Bool?
    var quick: Bool { simulated && shortSimulation == true }
    var slot: Date?
    var deliveryHost: String?
    var event: StudioEventContext?
    var toolVersions: [String: String]?
    var created = Date()
    var updated = Date() {
        didSet {
            // StudioRunner journals each change by assigning updated. Count those
            // writes after a transfer even if the new owner's clock is behind.
            if let revision = handoffRevision, revision < UInt64.max { handoffRevision = revision + 1 }
        }
    }
    var phase = StudioPhase.queued
    var steps: [UUID: StudioStep] = [:]
    var instructions = ""
    var plan = ""
    var managerPlan: StudioManagerPlan?
    var detail = ""
    var single: UUID?
    // Optional on disk so pre-transfer snapshots continue to load.
    var handoffs: [StudioHandoff]?
    var handoffRevision: UInt64?
    var localTakeoverFlag: Bool?
    var budget: StudioBudget?
    var localTakeover: Bool {
        get { localTakeoverFlag == true }
        set { localTakeoverFlag = newValue ? true : nil }
    }

    var validHandoffs: Bool {
        guard let handoffs, !handoffs.isEmpty else { return handoffRevision == nil }
        guard handoffRevision != nil, !simulated, !localTakeover, handoffs.last?.to == host,
              handoffs.count <= graph.nodes.count else { return false }
        var previous: StudioHandoff?
        var seen = Set<UUID>()
        for move in handoffs {
            guard move.runID == id, move.versionID == version.id,
                  !move.from.isEmpty, !move.to.isEmpty, move.from != move.to,
                  seen.insert(move.nodeID).inserted, let node = graph.node(move.nodeID),
                  node.kind == .tool, node.target == move.to, steps[move.nodeID] != nil,
                  move.receipts.allSatisfy({ steps[$0]?.dispatched == true && steps[$0]?.phase == .done })
            else { return false }
            if let previous {
                guard previous.to == move.from, steps[previous.nodeID]?.phase == .done,
                      steps[previous.nodeID]?.dispatched == true else { return false }
            }
            previous = move
        }
        return true
    }

    var graph: StudioGraph { version.graph }
    var finished: Bool { [.done, .cancelled, .merged].contains(phase) }
    var key: String {
        if let event { return event.key }
        guard let slot else { return id.uuidString }
        return team.uuidString + "/" + String(Int(slot.timeIntervalSince1970))
    }

    mutating func interrupted() {
        guard phase == .running || phase == .queued else { return }
        phase = .paused
        for (id, step) in steps where step.phase == .running {
            let uncertain = step.dispatched && step.pendingMedia == nil
            steps[id]?.phase = uncertain ? .uncertain : .queued
            if uncertain { phase = .uncertain }
        }
        detail = "Onderbroken. Controleer de voortgang voor je hervat."
        // Recovery at launch occurs outside StudioRunner.update.
        updated = Date()
    }

    func ready(_ node: StudioNode) -> StudioPhase {
        if single != nil { return single == node.id ? .queued : .skipped }
        let incoming = graph.edges.filter { $0.to == node.id }
        if incoming.isEmpty { return .queued }
        var active = false
        for edge in incoming {
            guard let step = steps[edge.from], [.skipped, .done].contains(step.phase) else { return .waiting }
            if step.phase == .done && (edge.branch == nil || step.branch == edge.branch) { active = true }
        }
        return active ? .queued : .skipped
    }
}
