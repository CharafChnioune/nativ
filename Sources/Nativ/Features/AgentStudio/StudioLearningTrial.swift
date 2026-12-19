import Foundation

extension StudioStore {
    /// Isolated runs use the same routing and readiness rules as live runs, but
    /// never read application memory and never dispatch a candidate's tool calls.
    func replayLearning(
        _ graph: StudioGraph, team: StudioTeam, input: String,
        role: (@MainActor (StudioNode, String) async throws -> String)? = nil,
        decide: (@MainActor (StudioNode, String) async throws -> String)? = nil,
        request: (@MainActor (StudioNode, String) async throws -> String)? = nil
    ) async throws -> StudioLearningTrace {
        let order = try graph.ordered()
        var trial = StudioRun(team: team.id, version: .init(graph: graph, reason: "Leerproef"), input: input,
                              host: StudioSync.nodeID, chat: teamChats[team.id], simulated: true)
        let execute = role ?? { [self] node, text in try await perform(node, input: text) }
        let choose = decide ?? { [self] node, text in
            try await completion("Beoordeel: \(node.prompt)\n\(text)\nAntwoord alleen met ja of nee.", modelID: node.model).content
        }
        if graph.mode != .fixed {
            let manager = StudioNode(kind: .agent, title: "AI-manager",
                prompt: graph.mode == .guided
                    ? "Verdeel het werk binnen de vaste fasen. Noem voor iedere rol een concrete deeltaak en controle."
                    : "Ontwerp een eigen stappenplan met rollen en controles voor dit doel. Houd alle verplichte controles intact.",
                x: 0, y: 0)
            trial.plan = try await execute(manager, input + "\n" + order.map(\.title).joined(separator: ", "))
        }
        var actions = [UUID]()
        var branches = [UUID: Bool]()
        var reached = [UUID]()
        for node in order {
            try Task.checkCancellation()
            switch trial.ready(node) {
            case .queued: break
            case .skipped:
                trial.steps[node.id] = StudioStep(phase: .skipped)
                continue
            default: throw StudioProblem("Onvolledige invoer voor \(node.title).")
            }
            let context = graph.edges.filter { $0.to == node.id }.compactMap { edge -> String? in
                guard let step = trial.steps[edge.from], step.phase == .done,
                      edge.branch == nil || step.branch == edge.branch else { return nil }
                return step.output
            }
            let text = ([input, trial.plan] + context).filter { !$0.isEmpty }.joined(separator: "\n\n")
            var step = StudioStep(phase: .done, input: text)
            reached.append(node.id)
            if let result = try StudioLearningSources.route(node, input: input, context: context) {
                step.output = result.output
                step.branch = result.branch
                if let choice = result.branch { branches[node.id] = choice }
                trial.steps[node.id] = step
                continue
            }
            switch node.kind {
            case .tool:
                let configured = team.learningFixtures?.first { $0.tool == node.tool }
                let response = configured?.response ?? node.fixture
                guard !response.isEmpty else { throw StudioProblem("Ontbrekend testantwoord voor \(node.title).") }
                let args: String
                if let request { args = try await request(node, text) }
                else { args = try await arguments(for: node, input: text, run: trial) }
                let owners = graph.predecessors(of: node.id).filter { trial.steps[$0]?.phase == .done }
                let allowed = team.policy.access(node: node, agents: Array(owners), host: node.target, arguments: args)
                guard allowed != .deny else { throw StudioProblem("Toegangsregels blokkeren \(node.title).") }
                if let configured, !configured.matches(args) {
                    return StudioLearningTrace(output: "", reached: reached, branches: branches, actions: actions,
                                               failure: "Andere aanroep dan vastgelegd bij \(node.title).")
                }
                actions.append(node.id)
                step.output = response
            case .condition:
                let answer = try await choose(node, text).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard answer == "ja" || answer == "nee" else {
                    return StudioLearningTrace(output: "", reached: reached, branches: branches, actions: actions,
                                               failure: "Geen geldig Ja of Nee bij \(node.title).")
                }
                branches[node.id] = answer == "ja"
                step.branch = answer == "ja"
                step.output = text + "\n" + answer
            case .task, .agent:
                var resolved = node
                if graph.mode == .autonomous {
                    let manager = StudioNode(kind: .agent, title: "AI-manager",
                        prompt: "Bepaal de volgende deeltaak voor \(node.title). Behoud deze eis: \(node.prompt)",
                        model: node.model, x: 0, y: 0)
                    resolved.prompt += "\n" + (try await execute(manager, text))
                }
                step.output = try await execute(resolved, text)
            }
            trial.steps[node.id] = step
        }
        let leaves = order.filter { node in
            trial.steps[node.id]?.phase == .done && !graph.edges.contains {
                $0.from == node.id && trial.steps[$0.to]?.phase == .done
            }
        }
        let output = leaves.compactMap { trial.steps[$0.id]?.output }.joined(separator: "\n\n")
        return .init(output: output, reached: reached, branches: branches, actions: actions)
    }
}

/// Only this owner-initiated probe writes files. Comparison runs and automatic
/// improvements do not call it. Both paths and operations are fixed by Amsi.
struct StudioLearningFileProof: Codable, Equatable {
    let host: String
    let version: UUID
    let date: Date
    let inputName: String
    let resultName: String
    let passed: Int
    let total: Int
    let digest: String
}

struct StudioLearningFileTrial: Identifiable {
    let id = UUID()
    let owner: UUID
    let revision: UUID
    let version: StudioVersion
    let key: String
    let root: URL
    let cases: [StudioTest]

    init(owner: UUID, revision: UUID, version: StudioVersion, key: String, root: URL, cases: [StudioTest]) throws {
        self.owner = owner
        self.revision = revision
        self.version = version
        self.key = key
        // Pin the same canonical folder the file tools use, including /private/var aliases.
        self.root = try FileReadAccessPolicy(rootPath: root.path).rootURL
        self.cases = cases
    }

    var inputName: String { "Amsi-bronnen-\(id.uuidString).json" }
    var resultName: String { "Amsi-uitkomsten-\(id.uuidString).json" }

    func preflight(_ team: StudioTeam, host: String, tools: Set<String>) throws {
        guard team.id == owner, team.revision == revision, team.active == version else {
            throw StudioProblem("De proef hoort bij een andere teamversie.")
        }
        for name in ["write_file", "read_file"] {
            let node = StudioNode(kind: .tool, title: "Bronproef", prompt: name, x: 0, y: 0,
                                  tool: name, target: host, readsMemory: false)
            guard tools.contains(name), team.policy.access(node: node, agents: version.graph.nodes.map(\.id),
                  host: host, arguments: "{}") != .deny else {
                throw StudioProblem("De toegangsregels blokkeren \(name) voor de bronproef.")
            }
        }
        let reader = try FileReadAccessPolicy(rootPath: root.path)
        let writer = try FileWriteAccessPolicy(rootPath: root.path)
        for name in [inputName, resultName] {
            let path = root.appendingPathComponent(name).path
            let target = try writer.resolve(path: path)
            guard target.approvalRequirement == nil, target.url.path == path,
                  try reader.resolve(path: path).url.path == path else {
                throw StudioProblem("De proefbestanden zijn niet veilig toegankelijk in deze map.")
            }
        }
    }

    struct Output: Codable, Equatable {
        let version: UUID
        let results: [String]
    }

    static func verify(_ content: String, version: UUID, cases: [StudioTest]) throws -> Int {
        let data = Data(content.utf8)
        guard let output = try? JSONDecoder().decode(Output.self, from: data),
              version == output.version, cases.count == output.results.count, !cases.isEmpty,
              cases.allSatisfy({ $0.sourceCheck != nil }) else {
            throw StudioProblem("Het resultaat mist een bronproef of hoort bij een andere teamversie.")
        }
        return zip(cases, output.results).filter { $0.passes($1) }.count
    }
}

extension StudioStore {
    func prepareSourceProof() throws -> StudioLearningFileTrial {
        guard let team = selectedTeam, let version = team.active, version.graph == team.graph,
              team.conflict == nil, team.pendingReview == nil, !preparing, team.learning != .off,
              let settings = model?.clientSettings else {
            throw StudioProblem("Publiceer het ontwerp en open Amsi vóór de bestandsproef.")
        }
        let cases = team.tests.filter { $0.sourceCheck != nil }
        guard !cases.isEmpty else { throw StudioProblem("Voeg eerst de bronproeven toe.") }
        let session = teamChats[team.id]
        let scope = scope(for: session)
        guard session == nil || scope != nil, scope?.isProject != true || scope?.projectToolsAreAvailable == true else {
            throw StudioProblem("De gekoppelde projectmap is niet beschikbaar.")
        }
        let read = scope?.isProject == true ? scope?.fileReadRootPath : settings.fileReadRootPath
        let write = scope?.isProject == true ? scope?.fileWriteRootPath : settings.fileWriteRootPath
        guard let read, let write, !read.isEmpty, !write.isEmpty else {
            throw StudioProblem("Kies een map waar dit team mag lezen en schrijven.")
        }
        func folder(_ path: String, _ tool: String) throws -> URL {
            let base = URL(filePath: path).standardizedFileURL.resolvingSymlinksInPath()
            guard let rule = team.policy.tools[tool], !rule.folder.isEmpty else { return base }
            let sub = URL(filePath: rule.folder).standardizedFileURL.resolvingSymlinksInPath()
            guard sub.path == base.path || sub.path.hasPrefix(base.path + "/") else {
                throw StudioProblem("De submap voor \(tool) ligt buiten het project.")
            }
            return sub
        }
        let root = try folder(write, "write_file")
        guard root == (try folder(read, "read_file")) else {
            throw StudioProblem("Kies dezelfde lees- en schrijfmap voor de bronproef.")
        }
        let trial = try StudioLearningFileTrial(owner: team.id, revision: team.revision, version: version,
                                                key: learningKey(team), root: root, cases: cases)
        try trial.preflight(team, host: StudioSync.nodeID, tools: Set(definitions(for: session).map(\.function.name)))
        return trial
    }

    func runSourceProof(_ trial: StudioLearningFileTrial) {
        guard !preparing, let team = selectedTeam, team.id == trial.owner else { return }
        let run = StudioRun(id: trial.id, team: team.id, version: trial.version, input: "Handmatige bronproef",
                            host: StudioSync.nodeID, chat: teamChats[team.id], simulated: false)
        preparing = true
        testing = "Bronnen opslaan en teruglezen…"
        Task {
            defer { preparing = false }
            do {
                @MainActor func check() throws {
                    try Task.checkCancellation()
                    guard let current = selectedTeam, current.id == trial.owner, current.revision == trial.revision,
                          current.conflict == nil, current.active == trial.version,
                          try learningKey(current) == trial.key, teamChats[team.id] == run.chat else {
                        throw StudioProblem("De toegang, teamversie of selectie is gewijzigd. Start de proef opnieuw.")
                    }
                    try trial.preflight(current, host: StudioSync.nodeID, tools: Set(definitions(for: run.chat).map(\.function.name)))
                }
                @MainActor func operation(_ name: String, _ payload: [String: String]) async throws -> [String: Any] {
                    try check()
                    let text = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
                    let node = StudioNode(kind: .tool, title: "Bronproef", prompt: name, x: 0, y: 0,
                                          tool: name, target: StudioSync.nodeID, readsMemory: false)
                    let owners = trial.version.graph.nodes.map(\.id)
                    guard team.policy.access(node: node, agents: owners, host: StudioSync.nodeID, arguments: text) != .deny else {
                        throw StudioProblem("De toegangsregels blokkeren \(name).")
                    }
                    let receipt = try await executeTool(node, run: run, policy: team.policy, args: text, markDispatch: check)
                    guard let json = try JSONSerialization.jsonObject(with: Data(receipt.content.utf8)) as? [String: Any],
                          json["ok"] as? Bool == true else { throw StudioProblem("Geen bevestiging van \(name).") }
                    return json
                }
                @MainActor func roundTrip(_ name: String, bytes: Data) async throws -> String {
                    let path = trial.root.appendingPathComponent(name).path
                    guard !FileManager.default.fileExists(atPath: path), bytes.count <= 12_000 else {
                        throw StudioProblem("Het proefbestand bestaat al of is te groot.")
                    }
                    let original = String(decoding: bytes, as: UTF8.self)
                    let saved = try await operation("write_file", ["path": path, "content": original])
                    guard saved["verified"] as? Bool == true else { throw StudioProblem("Schrijven is niet bevestigd.") }
                    let result = try await operation("read_file", ["path": path])
                    guard let numbered = result["content"] as? String, numbered == "1|" + original,
                          result["truncated"] as? Bool != true else { throw StudioProblem("Het teruggelezen bestand wijkt af.") }
                    return String(numbered.dropFirst(2))
                }
                let source = try await roundTrip(trial.inputName, bytes: JSONEncoder().encode(trial.cases.map(\.input)))
                let inputs = try JSONDecoder().decode([String].self, from: Data(source.utf8))
                var outputs = [String]()
                for (i, input) in inputs.enumerated() {
                    try check()
                    testing = "Bronproef · \(i + 1) van \(inputs.count)"
                    let trace = try await replayLearning(trial.version.graph, team: team, input: input)
                    outputs.append(trace.failure ?? trace.output)
                }
                let output = StudioLearningFileTrial.Output(version: trial.version.id, results: outputs)
                let content = try await roundTrip(trial.resultName, bytes: JSONEncoder().encode(output))
                let count = try StudioLearningFileTrial.verify(content, version: trial.version.id, cases: trial.cases)
                try check()
                let proof = StudioLearningFileProof(host: StudioSync.nodeID, version: trial.version.id, date: .now,
                    inputName: trial.inputName, resultName: trial.resultName, passed: count, total: inputs.count,
                    digest: try StudioLearningEvidence.digest(output))
                change { $0.learningFileProof = proof }
                testing = ""
            } catch {
                if selected == team.id { testing = error.localizedDescription }
            }
        }
    }
}
