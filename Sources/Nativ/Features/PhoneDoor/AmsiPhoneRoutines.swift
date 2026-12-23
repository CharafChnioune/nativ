import Foundation
import Network

// Scheduled tasks for the phone app: the Mac's own tasks under `/mac/routines…`.
//
// Reading takes the kept key. Running a task now, switching it on or off and making one are signed by the phone.
// A task made on the phone gets no tools: the Mac's chat model answers at the set time, and the answer is kept as a chat.
extension AmsiPhone {
    /// How many of a task's last runs the phone gets with their whole answer.
    nonisolated static let routineRuns = 5

    /// A run. The store keeps one line of the answer; the run's chat holds all of it.
    static func runRow(_ run: RoutineRun, whole: Bool = false) -> [String: Any] {
        // `chat` is the chat that holds the run's answer: the phone's Chat page lists it under the task's name.
        var row: [String: Any] = ["id": run.id, "at": run.startedAt.ISO8601Format(), "status": run.status.rawValue, "summary": run.resultSummary,
                                  "chat": run.sessionID?.uuidString ?? ""]
        if whole {
            let answer = run.sessionID.flatMap { ChatSessionStore().loadSession(id: $0) }?.messages
                .last(where: { ($0.role == .assistant || $0.role == .error) && !$0.content.isEmpty })
            row["text"] = answer?.content ?? run.resultSummary
        }
        return row
    }

    /// A task as the Mac's own list shows it. `runs` are its runs, the newest first.
    static func routineRow(_ task: Routine, runs: [RoutineRun]) -> [String: Any] {
        let last: [String: Any] = runs.first.map { runRow($0) } ?? [:]
        return ["id": task.id, "name": task.name.isEmpty ? String(localized: "Untitled scheduled task") : task.name,
                "schedule": RoutineFormatting.summary(task), "on": task.isEnabled,
                // As the Mac's page counts it: every run that has not ended.
                "running": runs.contains(where: { $0.status == .running }),
                "last": last, "next": task.nextFireDate()?.ISO8601Format() ?? ""]
    }

    func routines(_ request: AmsiTaskServer.Request, _ parts: [String], device: String?, on connection: NWConnection) async {
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        let store = RoutineStore.shared
        let found = parts.count > 2 ? parts[2].removingPercentEncoding.flatMap { store.routine(id: $0) } : nil
        let runs = found.map { store.runs(forRoutine: $0.id) } ?? []

        switch (request.method, parts.count) {
        case ("GET", 2):
            // The order of the Mac's page: what is on first, then the newest.
            let tasks = store.routines.sorted { $0.isEnabled != $1.isEnabled ? $0.isEnabled : $0.createdAt > $1.createdAt }
            send(["ok": true, "routines": tasks.map { Self.routineRow($0, runs: store.runs(forRoutine: $0.id)) }], on: connection)

        case ("GET", 3):
            guard let found else { return missing() }
            var answer = Self.routineRow(found, runs: runs)
            answer.merge(["ok": true, "prompt": found.instructions, "model": found.modelID,
                          "runs": runs.prefix(Self.routineRuns).map { Self.runRow($0, whole: true) }]) { $1 }
            send(answer, on: connection)

        case ("POST", 4) where parts[3] == "run":
            guard let found else { return missing() }
            // The Mac's own "Run Now" is off while the task runs.
            guard !runs.contains(where: { $0.status == .running }) else {
                return send(["ok": false, "error": String(localized: "This task is already running.")], "409 Conflict", on: connection)
            }
            RoutineRunCoordinator.shared.run(found, source: .manual)
            send(["ok": true], on: connection)

        case ("POST", 4) where parts[3] == "enabled":
            guard let found, let on = Self.field("on", request) as? Bool else { return missing() }
            store.setEnabled(on, id: found.id)
            send(["ok": true], on: connection)

        case ("POST", 2):
            // What the Mac's own form asks: a name, what to do, and a chat model to do it with.
            let name = (Self.field("name", request) as? String ?? "").trimmingCharacters(in: .whitespaces)
            let prompt = Self.field("prompt", request) as? String ?? ""
            guard !name.isEmpty, name.utf8.count <= 800, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= 80_000 else {
                return send(["ok": false, "error": String(localized: "Give the task a name and say what it must do.")], "400 Bad Request", on: connection)
            }
            guard let chosen = model?.settings.normalized().languageModelID, !chosen.isEmpty else {
                return send(["ok": false, "error": String(localized: "Choose a chat model on the Mac first.")], "409 Conflict", on: connection)
            }
            // The schedule keeps its own bounds: days 1 to 7 (none: every day), an hour and a minute that exist.
            let schedule = RoutineSchedule(weekdays: Set(Self.field("days", request) as? [Int] ?? []),
                                           hour: Self.field("hour", request) as? Int ?? 9, minute: Self.field("minute", request) as? Int ?? 0)
            // The id is the Mac's: it becomes a file name in LaunchAgents.
            let made = Routine(name: name, instructions: prompt, modelID: chosen, schedule: schedule)
            store.upsert(made)
            send(["ok": true, "id": made.id], on: connection)

        case ("DELETE", 3):
            // As the Mac's own page removes a task: its run is stopped and its run history goes. The chats of its runs
            // stay, as plain chats without the mark of a task that is gone.
            guard let found else { return missing() }
            RoutineRunCoordinator.shared.cancel(routineID: found.id)
            store.delete(id: found.id)
            try? await phoneChat?.handleScheduledTaskDeletion(taskID: found.id, linkedSessionIDs: Set(runs.compactMap(\.sessionID)), disposition: .keepChats)
            send(["ok": true], on: connection)

        default:
            missing()
        }
    }
}
