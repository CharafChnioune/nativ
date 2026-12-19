import CryptoKit
import Foundation

enum StudioBudgetStop: String, Codable, LocalizedError {
    case time, steps, tools, repairs, attempts, repeated

    var canExtend: Bool { self != .attempts && self != .repeated }

    var errorDescription: String? {
        switch self {
        case .time: "De actieve uitvoeringstijd is op."
        case .steps: "Het maximale aantal stappen is bereikt."
        case .tools: "Het maximale aantal toolaanroepen is bereikt."
        case .repairs: "Het maximale aantal herstelpogingen is bereikt."
        case .attempts: "Deze stap is drie keer uitgevoerd."
        case .repeated: "Dezelfde actie is al mislukt. Pas de opdracht aan voordat je hervat."
        }
    }
}

/// Stored on the run so handoffs, repairs and relaunches share one allowance.
/// Only the journaled active time counts. Review, offline and paused time are free.
struct StudioBudget: Codable, Equatable {
    var steps = 0
    var tools = 0
    var repairs = 0
    var seconds: TimeInterval = 0
    var extended = false
    var stopped: StudioBudgetStop?
    var lastAction: String?
    var failedActions = [String: String]()

    var maxSteps: Int { extended ? 192 : 128 }
    var maxTools: Int { extended ? 72 : 48 }
    var maxRepairs: Int { extended ? 18 : 12 }
    var maxSeconds: TimeInterval { extended ? 10800 : 7200 }
    var canExtend: Bool { stopped?.canExtend == true && !extended }
    var summary: String {
        "\(steps)/\(maxSteps) stappen · \(tools)/\(maxTools) toolaanroepen · \(repairs)/\(maxRepairs) herstelpogingen · \(Int(seconds / 60))/\(Int(maxSeconds / 60)) min actief"
    }

    /// Older snapshots predate counters. Reconstruct the recorded work once.
    static func recovered(_ run: StudioRun) -> Self {
        if let existing = run.budget { return existing }
        var budget = Self()
        for (id, step) in run.steps where step.phase != .skipped {
            let attempts = min(3, max(step.attempts ?? 0, step.dispatched ? 1 : 0))
            budget.steps += max(1, attempts)
            budget.tools += attempts
            budget.repairs += max(0, attempts - 1)
            if let start = step.started, let finish = step.finished {
                budget.seconds += max(0, finish.timeIntervalSince(start))
            }
            if step.phase == .failed, let node = run.graph.node(id), let args = step.arguments,
               attempts > 0 || !step.output.isEmpty {
                budget.failedActions[action(node, args)] = node.tool
            }
        }
        return budget
    }

    static func action(_ node: StudioNode, _ args: String) -> String {
        let input = Data(args.utf8)
        let canonical = (try? JSONSerialization.jsonObject(with: input) as? [String: Any])
            .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        var data = Data((node.target + "\u{0}" + node.tool + "\u{0}").utf8)
        data.append(canonical ?? input)
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func checkTime(since checkpoint: Date) throws {
        guard seconds + max(0, Date().timeIntervalSince(checkpoint)) < maxSeconds else { throw StudioBudgetStop.time }
    }

    mutating func chargeStep(repair: Bool) throws {
        guard seconds < maxSeconds else { throw StudioBudgetStop.time }
        guard steps < maxSteps else { throw StudioBudgetStop.steps }
        guard !repair || repairs < maxRepairs else { throw StudioBudgetStop.repairs }
        steps += 1
        if repair { repairs += 1 }
    }

    func checkTool(attempts: Int, action: String? = nil) throws {
        guard seconds < maxSeconds else { throw StudioBudgetStop.time }
        guard attempts < 3 else { throw StudioBudgetStop.attempts }
        guard tools < maxTools else { throw StudioBudgetStop.tools }
        if let action, failedActions[action] != nil { throw StudioBudgetStop.repeated }
    }

    mutating func recordVerifiedEdit() {
        // A compiler/test command may be retried after a real file edit.
        // Terminal still requires explicit approval for each invocation.
        failedActions = failedActions.filter { $0.value != "terminal" }
    }

    mutating func chargeTool(attempts: Int, action: String) throws {
        try checkTool(attempts: attempts, action: action)
        tools += 1
        lastAction = action
    }
}

extension StudioStore {
    func chargeStep(_ id: UUID, repair: Bool = false) throws {
        let current = try checkedRun(id)
        var budget = StudioBudget.recovered(current)
        try budget.checkTime(since: current.updated)
        try budget.chargeStep(repair: repair)
        guard update(id, { $0.budget = budget }) else { throw CancellationError() }
    }

    func extendBudget(_ id: UUID) {
        guard jobs[id] == nil, let value = run(id), value.phase == .paused,
              value.budget?.canExtend == true, value.host == StudioSync.nodeID else { return }
        guard update(id, {
            $0.budget?.extended = true
            $0.budget?.stopped = nil
            $0.detail = "Uitvoeringsbudget eenmalig verhoogd."
        }) else { return }
        resume(id)
    }

    func pauseForBudget(_ id: UUID, _ reason: StudioBudgetStop) {
        guard run(id)?.phase == .running else { return }
        // Keep the normal handling for unresolved actions and in-flight media.
        pause(id)
        update(id) { value in
            value.budget?.stopped = reason
            var explanation = reason.localizedDescription
            if value.phase == .uncertain || !value.outstandingMedia.isEmpty {
                explanation += " " + value.detail
            } else if reason != .repeated {
                explanation += value.budget?.canExtend == true
                    ? " Controleer het resultaat en verhoog zo nodig het budget."
                    : " Controleer de resultaten en start een aangepaste opdracht voor het resterende werk."
            }
            value.detail = explanation
        }
    }

    /// Bound both long model calls and media polling. Checkpoint active time
    /// while no step finishes, without charging downtime after a crash.
    func watchBudget(_ id: UUID, budget: StudioBudget) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(max(0, budget.maxSeconds - budget.seconds)))
        while !Task.isCancelled, run(id)?.phase == .running {
            let now = ContinuousClock.now
            if now >= deadline || (run(id)?.budget?.seconds ?? 0) >= budget.maxSeconds {
                pauseForBudget(id, .time)
                return
            }
            do { try await Task.sleep(until: min(deadline, now.advanced(by: .seconds(30))), clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, run(id)?.phase == .running else { return }
            if !update(id, { _ in }) {
                pause(id)
                return
            }
        }
    }
}
