import CryptoKit
import Foundation

extension StudioStep {
    var sharedReceipt: StudioStep {
        var copy = self
        if dispatched, let arguments {
            copy.executedArgumentsDigest = SHA256.hash(data: Data(arguments.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        copy.arguments = nil
        copy.reviewScope = nil
        copy.reviewRevision = nil
        copy.access = nil
        copy.input = ""
        return copy
    }
}

struct StudioLibrary: Codable, Equatable {
    var teams: [StudioTeam]
    var memory: [StudioMemory]
    var runs: [StudioRun]
    var events: StudioEventJournal?
    var toolHost: String?
    var sharedTools: [StudioToolRelease]?
    var files: [StudioFile]?
    var availability: [StudioFileAvailability]?
    // Machine-local intentions survive a restart and never travel to a peer.
    var offlineTeams: Set<UUID>?
    var requestedFiles: Set<UUID>?

    // A conflicting edit can include a different schedule, scope or assignment.
    // Keep the entire alternative across restarts, separately from the active data.
    private var pendingTeams: [UUID: StudioTeam]?
    private var pendingMemory: [UUID: StudioMemory]?
    private var resolvedMemory: [UUID: [Date]]?

    init(teams: [StudioTeam] = [], memory: [StudioMemory] = [], runs: [StudioRun] = []) {
        self.teams = teams
        self.memory = memory
        self.runs = runs
    }

    var publication: Self {
        var copy = self
        copy.pendingTeams = nil
        copy.pendingMemory = nil
        copy.offlineTeams = nil
        copy.requestedFiles = nil
        copy.availability = nil
        // A receiving Mac uses the completed outputs and its own file vault.
        // A local draft tool call or approval is never valid on that Mac.
        for i in copy.runs.indices {
            copy.runs[i].chat = nil
            copy.runs[i].steps = copy.runs[i].steps.mapValues(\.sharedReceipt)
        }
        for i in copy.teams.indices {
            copy.teams[i].policy = StudioPolicy()
            copy.teams[i].base = nil
            copy.teams[i].conflict = nil
        }
        for i in copy.memory.indices {
            copy.memory[i].alternative = nil
            if copy.memory[i].removed {
                copy.memory[i].text = ""
                copy.memory[i].source = ""
            }
        }
        return copy
    }

    /// Only a confirmed, tool-free secondary computation may be reclaimed.
    /// Reusing the slot and clearing the takeover flag makes this a single
    /// primary attempt. A failed primary run remains available for review.
    mutating func reclaimComputations(from peers: [Self], host: String) {
        let reported = Set(peers.flatMap { $0.runs.filter(\.canReclaimComputation).map(\.id) })
        guard !reported.isEmpty else { return }
        for i in runs.indices where reported.contains(runs[i].id) {
            let run = runs[i]
            guard run.canReclaimComputation, run.host != host,
                  let team = teams.first(where: { $0.id == run.team }),
                  !team.archived, team.conflict == nil, team.schedule.enabled, team.schedule.takeover,
                  team.active == run.version, team.input == run.input else { continue }
            let superseded = team.schedule.catchUp == .latest && runs.contains {
                $0.team == run.team && ($0.slot ?? .distantPast) > (run.slot ?? .distantPast)
            }
            // Older failures remain visible. A never-started superseded item
            // must not block a newer report behind a queue on the offline Mac.
            if superseded && !run.untouchedSchedule { continue }
            runs[i].localTakeover = false
            runs[i].host = host
            runs[i].phase = superseded ? .merged : .queued
            runs[i].updated = Date()
            runs[i].detail = superseded ? "Samengevoegd met het nieuwste rapport." : "Berekening hervatten op de primaire Mac."
        }
    }

    mutating func receive(_ other: Self, host: String) {
        if let source = other.events {
            var journal = events ?? StudioEventJournal()
            journal.merge(source)
            events = journal
        }
        for incoming in other.teams { receiveTeam(incoming) }
        for item in other.memory {
            receiveMemory(item, resolved: other.resolvedMemory?[item.id] ?? [])
        }
        var indices: [String: Int] = [:]
        for (i, run) in runs.enumerated() { indices[run.key] = i }
        for run in other.runs where run.validHandoffs {
            if let i = indices[run.key] {
                runs[i] = Self.reconciled(runs[i], run, host: host)
            } else {
                var copy = run
                // A restored copy from the other Mac cannot restart local actions.
                if copy.host == host && !copy.untouchedEvent { copy.interrupted() }
                indices[copy.key] = runs.count
                runs.append(copy)
            }
        }
        if let incoming = other.files, !incoming.isEmpty {
            var known = Set((files ?? []).map(\.id))
            let additions = incoming.filter { item in
                item.valid && known.insert(item.id).inserted && runs.contains { item.belongs(to: $0) }
            }
            if !additions.isEmpty { files = (files ?? []) + additions }
        }
    }

    /// The user on the current owner explicitly releases one waiting run.
    /// The receiving Mac must resume it and evaluate its own current access rules.
    mutating func handoff(runID: UUID, nodeID: UUID, from host: String) throws {
        guard let i = runs.firstIndex(where: { $0.id == runID }) else {
            throw StudioProblem("Deze opdracht bestaat niet meer.")
        }
        var run = runs[i]
        guard run.host == host, !host.isEmpty, !run.simulated, !run.localTakeover,
              run.validHandoffs, run.phase == .waiting || run.phase == .paused,
              let team = teams.first(where: { $0.id == run.team }), !team.archived, team.conflict == nil,
              let node = run.graph.node(nodeID), node.kind == .tool, !node.tool.isEmpty,
              !node.target.isEmpty, node.target != host, run.ready(node) == .queued,
              run.steps[nodeID]?.phase == .waiting else {
            throw StudioProblem("Alleen een wachtende actie voor een andere Mac kan worden overgedragen.", nodeID)
        }
        guard run.steps.values.allSatisfy({
            [.queued, .waiting, .done, .skipped].contains($0.phase) && (!$0.dispatched || $0.phase == .done)
        }) else {
            throw StudioProblem("Controleer eerst de lopende, mislukte of onzekere acties.", nodeID)
        }
        var moves = run.handoffs ?? []
        let known = Set(moves.flatMap(\.receipts))
        let receipts = run.graph.nodes.map(\.id).filter { !known.contains($0) && run.steps[$0]?.dispatched == true }
        moves.append(StudioHandoff(id: UUID(), runID: run.id, versionID: run.version.id,
                                   nodeID: node.id, from: host, to: node.target, receipts: receipts))
        run.handoffs = moves
        run.host = node.target
        run.chat = nil
        run.phase = .paused
        run.detail = "Overgedragen. Kies Hervat op de doel-Mac om de toegangsregels opnieuw te controleren."
        for id in run.steps.keys where run.steps[id]?.phase == .waiting {
            run.steps[id]?.arguments = nil
        }
        run.steps[nodeID]?.detail = run.detail
        run.updated = Date()
        run.handoffRevision = 0
        guard run.validHandoffs else {
            throw StudioProblem("Rond de vorige overdracht eerst af op de doel-Mac.", nodeID)
        }
        runs[i] = run
    }

    func incomingTeam(_ id: UUID) -> StudioTeam? { pendingTeams?[id] }

    mutating func resolveConflict(teamID: UUID, preferIncoming: Bool) {
        guard let i = teams.firstIndex(where: { $0.id == teamID }),
              let incoming = pendingTeams?[teamID] else { return }
        let current = teams[i]
        var chosen = preferIncoming ? incoming : current
        chosen.policy = current.policy
        chosen.base = current.base
        chosen.conflict = nil
        chosen.recordMerge(with: preferIncoming ? current : incoming)
        teams[i] = chosen
        pendingTeams?[teamID] = nil
    }

    private mutating func receiveTeam(_ team: StudioTeam) {
        var incoming = team
        incoming.policy = StudioPolicy()
        incoming.base = nil
        incoming.conflict = nil
        guard let i = teams.firstIndex(where: { $0.id == incoming.id }) else {
            incoming.base = incoming.graph
            teams.append(incoming)
            return
        }
        var local = teams[i]
        if local.sameSchedule(as: incoming) {
            local.schedule.cursor = max(local.schedule.cursor, incoming.schedule.cursor)
            incoming.schedule.cursor = local.schedule.cursor
        }
        if incoming.revision == local.revision {
            local.base = local.graph
        } else if incoming.ancestors.contains(local.revision) {
            let alternative = pendingTeams?[local.id]
            // Only a revision that explicitly descends from both conflicting
            // edits can clear the other Mac's unresolved decision.
            if let alternative, !incoming.ancestors.contains(alternative.revision) {
                incoming.conflict = alternative.graph
            } else {
                pendingTeams?[local.id] = nil
            }
            incoming.policy = local.policy
            incoming.base = incoming.graph
            local = incoming
        } else if !local.ancestors.contains(incoming.revision) {
            // Out-of-order delivery cannot replace the more recent alternative.
            guard pendingTeams?[local.id]?.ancestors.contains(incoming.revision) != true else { return }
            if local.conflict == nil, let base = local.base,
                      local.title == incoming.title, local.input == incoming.input,
                      local.project == incoming.project, local.projectKey == incoming.projectKey,
                      local.active == incoming.active, local.versions == incoming.versions,
                      local.learnAfterRun == incoming.learnAfterRun, local.learnAfterFailure == incoming.learnAfterFailure,
                      local.learningControls == incoming.learningControls, local.learningFixtures == incoming.learningFixtures,
                      local.learningEvidence == incoming.learningEvidence, local.learningIncident == incoming.learningIncident,
                      local.learningFileProof == incoming.learningFileProof,
                      local.tests == incoming.tests, local.learning == incoming.learning,
                      local.pendingReview == incoming.pendingReview, local.evaluation == incoming.evaluation,
                      local.schedule == incoming.schedule, local.archived == incoming.archived,
                      let merged = try? local.graph.merging(incoming.graph, since: base) {
                // One author creates the revision so simultaneous pulls converge.
                if local.revision.uuidString < incoming.revision.uuidString {
                    local.graph = merged
                    local.recordMerge(with: incoming)
                }
            } else {
                local.conflict = incoming.graph
                if pendingTeams == nil { pendingTeams = [:] }
                pendingTeams?[local.id] = incoming
            }
        }
        teams[i] = local
    }

    func incomingMemory(_ id: UUID) -> StudioMemory? { pendingMemory?[id] }

    mutating func resolveMemory(id: UUID, preferIncoming: Bool) {
        guard let i = memory.firstIndex(where: { $0.id == id }), !memory[i].removed,
              let incoming = pendingMemory?[id] else { return }
        let current = memory[i]
        var chosen = preferIncoming ? incoming : current
        chosen.previous = current.updated
        chosen.updated = Date()
        chosen.alternative = nil
        if resolvedMemory == nil { resolvedMemory = [:] }
        let lineage = (resolvedMemory?[id] ?? []) + [current.updated, incoming.updated]
        resolvedMemory?[id] = Array(lineage.suffix(64))
        memory[i] = chosen
        pendingMemory?[id] = nil
    }

    private mutating func receiveMemory(_ incoming: StudioMemory, resolved: [Date]) {
        let id = incoming.id
        guard let i = memory.firstIndex(where: { $0.id == id }) else {
            memory.append(incoming)
            if !resolved.isEmpty {
                if resolvedMemory == nil { resolvedMemory = [:] }
                resolvedMemory?[id] = resolved
            }
            return
        }
        let current = memory[i]
        guard !current.removed, current != incoming else { return }
        if incoming.removed {
            memory[i] = incoming
            pendingMemory?[id] = nil
            return
        }
        guard resolvedMemory?[id]?.contains(incoming.updated) != true,
              current.previous != incoming.updated else { return }
        let addressesConflict = resolved.contains(current.updated)
        if addressesConflict || (current.alternative == nil && incoming.previous == current.updated) {
            memory[i] = incoming
            pendingMemory?[id] = nil
            if !resolved.isEmpty {
                if resolvedMemory == nil { resolvedMemory = [:] }
                resolvedMemory?[id] = resolved
            }
            return
        }
        // Never silently expand visibility when only the scope or owner changed.
        if current.text != incoming.text || current.scope != incoming.scope || current.team != incoming.team ||
            current.project != incoming.project || current.projectKey != incoming.projectKey ||
            current.agent != incoming.agent ||
            current.run != incoming.run || current.source != incoming.source {
            memory[i].alternative = incoming.text
            if pendingMemory == nil { pendingMemory = [:] }
            pendingMemory?[id] = incoming
        } else if current.alternative == nil, incoming.updated > current.updated {
            memory[i] = incoming
        }
    }

    private static func reconciled(_ current: StudioRun, _ incoming: StudioRun, host: String) -> StudioRun {
        if current.id == incoming.id {
            if current.canReclaimComputation, !incoming.localTakeover, incoming.host != current.host,
               current.sameComputation(as: incoming) { return incoming }
            // Only the executor can advance this run. A delayed replica cannot
            // undo a terminal state or erase evidence of a dispatched step.
            guard current.host != host, !current.finished, current.team == incoming.team,
                  current.version == incoming.version, current.input == incoming.input,
                  current.deliveryHost == incoming.deliveryHost, current.event == incoming.event,
                  current.simulated == incoming.simulated, current.single == incoming.single,
                  current.slot == incoming.slot else { return current }
            let existing = current.handoffs ?? []
            let offered = incoming.handoffs ?? []
            guard offered.starts(with: existing) else { return current }
            if offered.count > existing.count {
                guard offered[existing.count].from == current.host,
                      current.phase != .uncertain,
                      !current.steps.values.contains(where: { $0.phase == .uncertain }) else { return current }
            } else {
                guard current.host == incoming.host else { return current }
                if let revision = current.handoffRevision {
                    guard let next = incoming.handoffRevision, next > revision else { return current }
                } else if incoming.updated <= current.updated { return current }
            }
            for (id, step) in current.steps where step.phase == .done || step.phase == .skipped {
                guard incoming.steps[id]?.sharedReceipt == step.sharedReceipt else { return current }
            }
            for (id, step) in current.steps where step.dispatched {
                guard let next = incoming.steps[id],
                      next.sharedReceipt.executedArgumentsDigest == step.sharedReceipt.executedArgumentsDigest,
                      next.dispatched || next.phase == .done,
                      step.phase != .done || next.phase == .done,
                      step.phase != .uncertain || next.phase == .uncertain || next.phase == .done else { return current }
            }
            var copy = incoming
            if copy.host == host { copy.interrupted() }
            return copy
        }

        // Two hosts may have safely recomputed a disconnected read-only slot.
        // Never displace a live local run or an unconfirmed external action.
        guard current.sameComputation(as: incoming),
              current.handoffs == nil, incoming.handoffs == nil,
              current.phase != .uncertain, current.phase != .cancelled,
              !current.steps.values.contains(where: \.dispatched),
              !(current.host == host && [.running, .queued].contains(current.phase)) else { return current }
        if incoming.phase == .uncertain || incoming.steps.values.contains(where: \.dispatched) { return incoming }
        guard incoming.phase == .done else { return current }
        if current.phase != .done { return incoming }
        return current.id.uuidString < incoming.id.uuidString ? current : incoming
    }
}

extension StudioRun {
    var untouchedEvent: Bool {
        event != nil && phase == .queued && steps.isEmpty && handoffs == nil && !simulated
    }

    var untouchedSchedule: Bool {
        slot != nil && phase == .queued && steps.isEmpty && handoffs == nil && !simulated
    }

    var canReclaimComputation: Bool {
        localTakeover && slot != nil && (phase == .failed || untouchedSchedule) &&
            !simulated && handoffs == nil && !graph.nodes.contains { $0.kind == .tool } &&
            steps.values.allSatisfy { !$0.dispatched && [.done, .failed, .skipped].contains($0.phase) }
    }

    func sameComputation(as other: Self) -> Bool {
        team == other.team && slot != nil && slot == other.slot && version == other.version && input == other.input &&
            simulated == other.simulated && single == other.single &&
            !graph.nodes.contains { $0.kind == .tool } &&
            !other.steps.values.contains { $0.dispatched || $0.phase == .uncertain }
    }

    func localDestination(on local: String, teamChats: [UUID: UUID]) -> UUID? {
        if host == local, let chat { return chat }
        return slot != nil || event != nil ? teamChats[team] : nil
    }
}

private extension StudioTeam {
    func sameSchedule(as other: Self) -> Bool {
        var settings = other.schedule
        settings.cursor = schedule.cursor
        return schedule == settings
    }

    mutating func recordMerge(with other: Self) {
        ancestors = other.ancestors + ancestors + [other.revision]
        if sameSchedule(as: other) { schedule.cursor = max(schedule.cursor, other.schedule.cursor) }
        touch()
    }
}
