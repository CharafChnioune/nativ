import Foundation
import Network

/// The phone's Teams page: the Mac's own agent teams (`StudioStore`), given a task from the phone and followed there.
extension AmsiPhone {
    /// Everything under `/mac/teams`. The door has checked the kept key, and the phone's signature for all but GET.
    func teams(_ request: AmsiTaskServer.Request, _ parts: [String], device: String?, on connection: NWConnection) async {
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        let refuse = { [self] (text: String) in send(["ok": false, "error": text], "409 Conflict", on: connection) }
        let store = StudioStore.shared
        // With no window open nobody gave the store the app's model: the door lends its own chat engine, as a window does.
        if request.method != "GET", store.model == nil || store.chat == nil, let model, let phoneChat, let shared {
            store.attach(model, chat: phoneChat, mcp: shared.mcpHost)
        }
        let run = parts.count > 3 && parts[2] == "runs" ? UUID(uuidString: parts[3]).flatMap({ store.run($0) }) : nil
        switch (request.method, parts.count) {
        case ("GET", 2):
            let list = store.library.teams.filter { !$0.archived }
            // "Naamloos team" is the Mac's own word for a team without a name.
            let names = Dictionary(list.map { ($0.id, $0.title.isEmpty ? "Naamloos team" : $0.title) }, uniquingKeysWith: { first, _ in first })
            // Real work only: a test on the Mac uses made-up tool results.
            let runs = store.library.runs.filter { !$0.simulated && names[$0.team] != nil }.sorted { $0.created > $1.created }.prefix(50)
            send(["ok": true,
                  "teams": list.map {
                      ["id": $0.id.uuidString, "name": names[$0.id] ?? "", "task": $0.input, "blocks": $0.graph.nodes.map(\.title)] as [String: Any]
                  },
                  "runs": runs.map { Self.teamRun($0, name: names[$0.team] ?? "") }], on: connection)
        case ("GET", 4) where parts[2] == "runs":
            guard let run else { return missing() }
            var answer = Self.teamRun(run, name: store.library.teams.first { $0.id == run.team }?.title ?? "")
            answer["ok"] = true
            answer["task"] = run.input
            answer["detail"] = run.detail
            // Only the Mac that holds a run can stop it or take a yes for it.
            answer["here"] = run.host == StudioSync.nodeID
            answer["steps"] = run.graph.nodes.filter { run.single == nil || run.single == $0.id }.map { node -> [String: Any] in
                let step = run.steps[node.id] ?? StudioStep()
                return ["id": node.id.uuidString, "title": node.title, "tool": node.tool, "state": String(describing: step.phase),
                        "label": step.phase.rawValue, "detail": step.detail, "output": String(step.output.prefix(4000))]
            }
            // The question goes whole, however long: the yes is for every word of it.
            if let asked = Self.teamQuestion(run) { answer["question"] = asked.words }
            if run.phase == .done { answer["result"] = Self.teamResult(run) }
            send(answer, on: connection)
        case ("POST", 4) where parts[3] == "start":
            // Without a window the Teams page has never asked the server which media models are ready.
            await store.refreshModels()
            guard let device, appKeys.device(request.key) == device, hands[device]?.known == true else {
                return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection)
            }
            guard let team = UUID(uuidString: parts[2]).flatMap({ id in store.library.teams.first { $0.id == id && !$0.archived } }),
                  let input = Self.field("input", request) as? String else { return missing() }
            guard input.count <= 100_000, input.utf8.count <= 400_000 else {
                return send(["ok": false, "error": String(localized: "The task is too long.")], "413 Payload Too Large", on: connection)
            }
            let known = Set(store.library.runs.map(\.id))
            // The store starts the team its page shows. For the length of this call that is the phone's team; then the
            // Mac's page shows what the owner had there. (`select` would empty what the owner typed, and the next
            // "/team" on the Mac would steer the phone's run.)
            let view = (store.selected, store.focusRun, store.panel, store.message, store.selection)
            store.selected = team.id
            // A team that has no chat yet gets none from the phone: `start` would tie it to whichever chat the engine
            // has open, and that chat's project decides where the team's file tools read and write.
            let chat = store.chat
            if store.teamChats[team.id] == nil { store.chat = nil }
            store.start(simulated: false, input: input.isEmpty ? nil : input)
            store.chat = chat
            // `start` says nothing: a new run in view means it started, else the store's message says why not.
            let begun = store.focusRun, problem = store.message
            (store.selected, store.focusRun, store.panel, store.message, store.selection) = view
            guard let made = begun, !known.contains(made) else {
                return refuse(problem.isEmpty ? String(localized: "The team did not start.") : problem)
            }
            send(["ok": true, "id": made.uuidString], on: connection)
        case ("POST", 5) where parts[2] == "runs" && parts[4] == "answer":
            guard let run else { return missing() }
            // The phone says which words it showed: a yes counts for the question the user read.
            guard let ok = Self.field("ok", request) as? Bool, let asked = Self.teamQuestion(run),
                  Self.field("node", request) as? String == asked.node.uuidString,
                  Self.field("shown", request) as? String == Self.teamShown(asked.words) else {
                return refuse(String(localized: "That question is no longer open."))
            }
            guard ok else {
                // As "Weiger" on the Mac's page: the run stops.
                store.pause(run.id, stop: true)
                return send(["ok": true], on: connection)
            }
            // The store takes a yes only while the run waits, as the button on the Mac's page.
            guard store.jobs[run.id] == nil else { return refuse(String(localized: "The team is still at work. Answer when it waits for you.")) }
            store.approve(run.id, nodeID: asked.node)
            // `approve` says nothing either: the run going on is the sign. (When the team's rules changed it asks again.)
            guard store.jobs[run.id] != nil else {
                // The yes is taken back: it must not count when the run goes on later for another reason.
                store.approvals[run.id] = nil
                return refuse(String(localized: "The Mac could not go on with this run. Look at it on the Mac."))
            }
            send(["ok": true], on: connection)
        case ("POST", 5) where parts[2] == "runs" && parts[4] == "stop":
            guard let run, run.host == StudioSync.nodeID, !run.finished else { return missing() }
            store.pause(run.id, stop: true)
            send(["ok": true], on: connection)
        default:
            missing()
        }
    }

    /// A run as the lists show it. `state` is the store's name for the phase, `label` the word the Mac's page shows.
    private static func teamRun(_ run: StudioRun, name: String) -> [String: Any] {
        ["id": run.id.uuidString, "team": run.team.uuidString, "name": name, "state": String(describing: run.phase),
         "label": run.phase.rawValue, "at": run.created.ISO8601Format(), "task": String(run.input.prefix(200))]
    }

    /// The step of a run that waits for a yes, where the Mac's own page shows "Sta één keer toe", and its words.
    private static func teamQuestion(_ run: StudioRun) -> (node: UUID, words: [String: String])? {
        guard run.host == StudioSync.nodeID, !run.finished else { return nil }
        for node in run.graph.nodes where node.target == StudioSync.nodeID {
            guard let step = run.steps[node.id], step.phase == .waiting, let arguments = step.arguments else { continue }
            return (node.id, ["node": node.id.uuidString, "name": node.tool, "arguments": arguments,
                              "text": [node.title, step.detail].filter { !$0.isEmpty }.joined(separator: "\n")])
        }
        return nil
    }

    /// The name of a question as the phone shows it: its words, hashed. The same rule as `question(_:)` for a chat.
    private static func teamShown(_ words: [String: String]) -> String {
        digest([words["name"] ?? "", words["arguments"] ?? "", words["text"] ?? ""].joined(separator: "\n"))
    }

    /// What the team made: the answers of its last steps, as the store writes them into the team's chat.
    private static func teamResult(_ run: StudioRun) -> String {
        ((try? run.graph.ordered()) ?? []).filter { node in
            run.steps[node.id]?.phase == .done && !run.graph.edges.contains { $0.from == node.id && run.steps[$0.to]?.phase == .done }
        }.compactMap { run.steps[$0.id]?.output }.joined(separator: "\n\n")
    }
}
