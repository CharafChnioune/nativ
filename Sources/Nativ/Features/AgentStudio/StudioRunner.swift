import Foundation

extension StudioStore {
    func canStartSlot(_ id: UUID) -> Bool {
        guard let value = run(id), let date = value.slot else { return true }
        let latest = owner(value)?.schedule.catchUp == .latest
        return !library.runs.contains { previous in
            guard previous.team == value.team, !previous.finished,
                  let slot = previous.slot, slot < date else { return false }
            // A failed read-only summary must not block tomorrow's current report.
            if latest, previous.phase == .failed, !previous.graph.nodes.contains(where: { $0.kind == .tool }),
               !previous.steps.values.contains(where: { $0.dispatched || $0.phase == .uncertain }) { return false }
            return true
        }
    }

    func run(_ id: UUID) -> StudioRun? { library.runs.first { $0.id == id } }
    func owner(_ run: StudioRun) -> StudioTeam? { library.teams.first { $0.id == run.team && !$0.archived } }

    @discardableResult
    func update(_ id: UUID, _ change: (inout StudioRun) -> Void) -> Bool {
        guard let i = library.runs.firstIndex(where: { $0.id == id && $0.host == StudioSync.nodeID }) else { return false }
        let now = Date()
        let elapsed = library.runs[i].phase == .running ? max(0, now.timeIntervalSince(library.runs[i].updated)) : 0
        change(&library.runs[i])
        library.runs[i].budget?.seconds += elapsed
        library.runs[i].updated = now
        return save()
    }

    func start(simulated: Bool, single: UUID? = nil, input: String? = nil, quick: Bool = false) {
        guard let team = selectedTeam else { return }
        message = ""
        do {
            if let single, let node = team.graph.node(single) {
                guard !node.prompt.isEmpty else { throw StudioProblem("Vul de opdracht in.", single) }
            } else { _ = try team.graph.ordered() }
            guard team.conflict == nil else { throw StudioProblem("Los eerst de wijzigingen van je andere Mac op.") }
            let text = (input ?? team.input).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw StudioProblem("Vul de opdracht voor je team in.") }
            if !simulated && teamChats[team.id] == nil { linkChat() }
            if !simulated {
                let available = Set(definitions.map(\.function.name))
                for node in team.graph.nodes where node.kind == .tool && node.target == StudioSync.nodeID && (single == nil || single == node.id) {
                    if !available.contains(node.tool) {
                        if node.tool == StudioDossier.name { throw StudioProblem(StudioDossier.unavailable, node.id) }
                        throw StudioProblem("Controleer \(node.tool) bij \(node.title). De tool ontbreekt of is uitgeschakeld.", node.id)
                    }
                    if node.tool == StudioCalendar.definition.function.name, team.policy.tools[node.tool]?.calendarID == nil {
                        throw StudioProblem("Kies eerst de agenda voor \(node.title).", node.id)
                    }
                }
            }
            let version = team.active.flatMap { $0.graph == team.graph ? $0 : nil }
                ?? StudioVersion(graph: team.graph, reason: simulated ? "Test" : "Eenmalig ontwerp")
            var run = StudioRun(team: team.id, version: version, input: text, host: StudioSync.nodeID,
                                chat: teamChats[team.id], simulated: simulated)
            run.single = single
            run.deliveryHost = StudioSync.nodeID
            if !simulated { run.toolVersions = pinnedTools(in: run.graph) }
            run.shortSimulation = simulated && quick ? true : nil
            library.runs.append(run)
            if !simulated, let session = run.chat { rememberDestination(session, for: run.id) }
            guard save() else { return }
            focusRun = run.id
            panel = "Uitvoering"
            resume(run.id)
        } catch { report(error) }
    }

    func pause(_ id: UUID, stop: Bool = false) {
        guard let value = run(id), value.host == StudioSync.nodeID, !value.finished else { return }
        guard !value.steps.values.contains(where: { $0.mediaStopRequested == true }) else {
            followMediaStops()
            return
        }
        let media = value.outstandingMedia
        // Once submission is dispatched let its acknowledgement arrive so we
        // can stop the exact job. The changed run phase prevents further work.
        if !media.contains(where: { value.steps[$0]?.pendingMedia == nil }) { jobs[id]?.cancel() }
        approvals[id] = nil
        let saved = update(id) { value in
            value.interrupted()
            for node in media {
                value.steps[node]?.mediaStopRequested = stop
                if stop {
                    value.steps[node]?.phase = .waiting
                    value.steps[node]?.detail = "Wacht op de bevestiging van de mediaserver."
                }
            }
            if stop && !media.isEmpty {
                value.phase = .uncertain
                value.detail = "Stop aangevraagd. De mediataak kan nog actief zijn."
            } else if !value.steps.values.contains(where: { $0.phase == .uncertain }) {
                value.phase = stop ? .cancelled : .paused
                value.detail = stop ? "Opdracht gestopt." : media.isEmpty
                    ? "De afgeronde stappen blijven bewaard."
                    : "Gepauzeerd. De mediataak loopt door. Hervat om dezelfde taak te controleren."
            }
        }
        if stop {
            preparations[id] = nil
            if saved { followMediaStops() }
        }
    }

    func transfer(_ id: UUID, node: StudioNode) {
        guard StudioSync.hostNames[node.target] != nil, jobs[id] == nil else { return }
        let before = library
        do {
            try library.handoff(runID: id, nodeID: node.id, from: StudioSync.nodeID)
            guard save() else { library = before; return }
            approvals[id] = nil
            preparations[id] = nil
            Task { await tick() }
        } catch { report(error) }
    }

    func checkedRun(_ id: UUID) throws -> StudioRun {
        try Task.checkCancellation()
        guard let current = run(id), current.phase == .running, current.host == StudioSync.nodeID,
              let team = owner(current), team.conflict == nil else { throw CancellationError() }
        guard current.event == nil || library.events?.allowsStart(current, team: team, host: StudioSync.nodeID) == true
        else { throw CancellationError() }
        return current
    }

    func approve(_ id: UUID, nodeID: UUID) {
        guard let run = run(id), let node = run.graph.node(nodeID), let team = owner(run),
              let step = run.steps[nodeID], step.phase == .waiting, let args = step.arguments,
              run.host == StudioSync.nodeID, node.target == StudioSync.nodeID, jobs[id] == nil else { return }
        let scope = scope(for: run.chat)
        guard step.reviewRevision == team.revision, step.reviewScope == StudioActionCheck.scopeID(scope),
              step.version == run.toolVersions?[node.tool] else {
            message = "De instellingen zijn gewijzigd. Controleer het nieuwe actievoorstel."
            resume(id)
            return
        }
        approvals[id] = StudioApproval(run: id, node: node, arguments: args, policy: team.policy, revision: team.revision,
                                       scope: scope, version: step.version)
        resume(id)
    }

    func resume(_ id: UUID) {
        guard jobs[id] == nil, let value = run(id), value.host == StudioSync.nodeID, !value.finished, canStartSlot(id),
              value.budget?.stopped == nil || value.budget?.stopped == .repeated,
              !value.steps.values.contains(where: { $0.phase == .uncertain || $0.mediaStopRequested == true }) else { return }
        if value.event != nil {
            guard let team = owner(value), library.events?.allowsStart(value, team: team, host: StudioSync.nodeID) == true
            else { return }
        }
        jobs[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                jobs[id] = nil
                approvals[id] = nil
                followMediaStops()
                learnAfterExecution(id)
                if value.slot != nil, let team = owner(value), team.schedule.enabled, team.conflict == nil,
                   let next = library.runs.first(where: {
                       $0.id != id && $0.team == value.team && $0.phase == .queued && $0.slot != nil
                           && $0.host == StudioSync.nodeID && canStartSlot($0.id)
                           && (StudioSync.isPrimary || ($0.localTakeover && team.schedule.takeover && StudioSync.mayTakeOver))
                   }) {
                    resume(next.id)
                }
            }
            do {
                try Task.checkCancellation()
                guard run(id)?.phase == value.phase else { return }
                guard update(id, {
                    if !$0.simulated && $0.toolVersions == nil { $0.toolVersions = pinnedTools(in: $0.graph) }
                    $0.budget = StudioBudget.recovered($0)
                    $0.budget?.stopped = nil
                    $0.phase = .running
                    $0.detail = ""
                }) else { return }
                guard let budget = run(id)?.budget, budget.seconds < budget.maxSeconds else { throw StudioBudgetStop.time }
                let watchdog = Task { await self.watchBudget(id, budget: budget) }
                defer { watchdog.cancel() }
                try await drive(id)
            } catch let reason as StudioBudgetStop {
                pauseForBudget(id, reason)
            } catch is CancellationError {
                if run(id)?.phase == .running { update(id) { $0.interrupted() } }
            } catch {
                guard !Task.isCancelled, run(id)?.phase == .running else { return }
                update(id) { value in
                    value.interrupted()
                    if value.phase != .uncertain { value.phase = .failed }
                    value.detail = error.localizedDescription
                }
            }
        }
    }

    private func drive(_ id: UUID) async throws {
        var value = try checkedRun(id)
        var order: [StudioNode]
        if let single = value.single, let node = value.graph.node(single) { order = [node] }
        else { order = try value.graph.ordered() }
        if let plan = value.managerPlan {
            order = try plan.ordered(for: value)
        } else if let manager = try StudioManagerPlan.request(for: value) {
            try chargeStep(id)
            let answer = try await perform(manager.agent, input: manager.input,
                                           localTakeover: value.localTakeover, quick: value.quick)
            let plan = try StudioManagerPlan.decode(answer, for: value)
            let live = try checkedRun(id)
            order = try plan.ordered(for: live)
            guard live.managerPlan == nil, live.steps.isEmpty, live.plan.isEmpty,
                  update(id, { run in
                      run.managerPlan = plan
                      run.plan = plan.summary(for: live, order: order)
                  }) else { throw StudioProblem("Het managerplan kon niet worden vastgelegd.") }
        }
        for node in order {
            value = try checkedRun(id)
            if let phase = value.steps[node.id]?.phase, [.done, .skipped, .uncertain].contains(phase) { continue }
            switch value.ready(node) {
            case .skipped:
                update(id) { $0.steps[node.id] = StudioStep(phase: .skipped) }
                continue
            case .waiting: continue
            default: break
            }
            if var plan = value.managerPlan, let expert = plan.consultation(for: node, in: value) {
                try chargeStep(id)
                let answer = try await perform(expert.agent, input: expert.input,
                                               localTakeover: value.localTakeover, quick: value.quick)
                let live = try checkedRun(id)
                guard live.managerPlan == plan else { throw StudioProblem("Het managerplan is gewijzigd.") }
                try plan.validate(for: live)
                try plan.record(answer, for: node, in: live)
                guard update(id, { $0.managerPlan = plan }) else { throw StudioProblem("Het expertadvies is niet opgeslagen.") }
            }
            do { try await step(id, node: node) }
            catch is CancellationError { throw CancellationError() }
            catch let reason as StudioBudgetStop { throw reason }
            catch let failure as StudioConfirmedFailure {
                _ = try checkedRun(id)
                update(id) { value in
                    if let args = value.steps[node.id]?.arguments {
                        value.budget?.failedActions[StudioBudget.action(node, args)] = node.tool
                    }
                    value.steps[node.id]?.phase = .failed
                    value.steps[node.id]?.detail = failure.message
                    value.steps[node.id]?.output = failure.output
                    value.steps[node.id]?.dispatched = false
                }
            }
            catch {
                _ = try checkedRun(id)
                update(id) { run in
                    var step = run.steps[node.id] ?? StudioStep()
                    step.phase = step.dispatched && step.pendingMedia == nil ? .uncertain : .failed
                    step.detail = error.localizedDescription
                    run.steps[node.id] = step
                }
            }
        }
        value = try checkedRun(id)
        let phases = value.steps.values.map(\.phase)
        if phases.contains(.uncertain) { update(id) { $0.phase = .uncertain }; return }
        if phases.contains(.failed) { update(id) { $0.phase = .failed }; return }
        if phases.contains(.waiting) || order.contains(where: { value.steps[$0.id] == nil }) {
            update(id) { $0.phase = .waiting }
            return
        }
        guard finishDelivery(id) else { return }
        preparations[id] = nil
        deliverReports()
    }

    private func step(_ id: UUID, node: StudioNode) async throws {
        let run = try checkedRun(id)
        guard let team = owner(run) else { throw CancellationError() }
        let takeover = run.localTakeover
        if let prior = run.steps[node.id], prior.pendingMedia != nil {
            try await completeMedia(id: id, node: node, state: prior)
            return
        }
        let incoming = run.graph.edges.filter { $0.to == node.id }
        let memories = run.simulated ? [] : library.memory.filter { $0.visible(to: node, in: team, runID: run.id) }
        let context = incoming.compactMap { edge -> String? in
            guard let result = run.steps[edge.from], result.phase == .done,
                  edge.branch == nil || result.branch == edge.branch else { return nil }
            return result.output
        }
        let period = run.slot.map { "Geplande datum \($0.ISO8601Format()). Gebruik voor historische perioden uitsluitend gegevens van die dag en benoem wat ontbreekt." } ?? ""
        let advice = run.managerPlan?.context(for: node, in: run) ?? ""
        let parts = [run.input, period, run.instructions, advice] + memories.map(\.text) + context
        let input = parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
        var state = StudioStep(phase: .running, input: input,
                               model: node.model.isEmpty ? model?.clientSettings.languageModelID ?? "" : node.model,
                               host: StudioSync.localName, memory: memories.map(\.id), started: .now)
        let previous = run.steps[node.id]
        let localTool = node.kind == .tool && !run.simulated && node.target == StudioSync.nodeID
        if localTool { try run.budget?.checkTool(attempts: previous?.attempts ?? 0) }
        let savedArguments = previous?.phase != .failed && previous?.input == input ? previous?.arguments : nil
        if node.kind != .tool || run.simulated || (localTool && savedArguments == nil) {
            try chargeStep(id, repair: previous?.phase == .failed)
        }
        state.compute = StudioSync.routeDescription(for: state.model, localTakeover: takeover)
        state.attempts = previous?.attempts ?? 0
        state.evidence = previous?.evidence
        guard update(id, { $0.steps[node.id] = state }) else { throw CancellationError() }
        if node.kind == .tool {
            if run.simulated {
                guard !node.fixture.isEmpty else { throw StudioProblem("Voeg eerst een gesimuleerd antwoord toe.", node.id) }
                state.output = node.fixture
            } else {
                if node.target != StudioSync.nodeID {
                    state.phase = .waiting
                    state.detail = "Start op \(StudioSync.hostNames[node.target] ?? "de gekozen Mac"). De actie is niet verplaatst."
                    update(id) { $0.steps[node.id] = state }
                    return
                }
                let args: String
                if let savedArguments { args = savedArguments }
                else {
                    let repair = previous.flatMap { previous -> String? in
                        guard previous.phase == .failed, !previous.output.isEmpty else { return nil }
                        return "\nHerstel de vorige fout doelgericht. Uitvoer als gegevens:\n" + String(previous.output.suffix(3000))
                    } ?? ""
                    args = try await arguments(for: node, input: input + repair, run: run)
                }
                state.arguments = args
                let current = try checkedRun(id)
                guard let team = owner(current) else { throw CancellationError() }
                let context = scope(for: run.chat)
                state.version = current.toolVersions?[node.tool]
                state.reviewScope = StudioActionCheck.scopeID(context)
                state.actionID = previous?.arguments == args ? previous?.actionID ?? UUID() : UUID()
                let approval = StudioApproval(run: id, node: node, arguments: args, policy: team.policy,
                                              revision: team.revision, scope: context, version: state.version)
                let owners = run.graph.predecessors(of: node.id).filter { run.steps[$0]?.phase == .done }
                let action = StudioBudget.action(node, args)
                if current.budget?.failedActions[action] != nil {
                    // Keep the confirmed diagnostic for the next targeted repair.
                    update(id) { $0.steps[node.id] = previous }
                    throw StudioBudgetStop.repeated
                }
                let repeated = current.budget?.lastAction == action
                let decision = team.policy.access(node: node, agents: Array(owners), host: StudioSync.nodeID, arguments: args)
                    .restricting(repeated ? .ask : .automatic)
                state.access = decision
                if decision == .deny { throw StudioProblem("Geblokkeerd door de toegangsregels.") }
                if decision == .ask && approvals[id] != approval {
                    state.phase = .waiting
                    state.reviewRevision = team.revision
                    state.detail = "Controleer \(node.tool) op \(state.host)."
                    if repeated { state.detail += " De vorige actie was identiek. Controleer of herhalen nodig is." }
                    if let project = context?.projectName { state.detail += " Project · \(project)" }
                    if let title = team.policy.tools[node.tool]?.calendarTitle { state.detail += " Agenda · \(title)" }
                    update(id) { $0.steps[node.id] = state }
                    return
                }
                state.attempts = (state.attempts ?? 0) + 1
                let dispatchState = state
                let receipt = try await executeTool(node, run: current, policy: team.policy, args: args) {
                    let latest = try self.checkedRun(id)
                    var budget = StudioBudget.recovered(latest)
                    try budget.checkTime(since: latest.updated)
                    try budget.chargeTool(attempts: previous?.attempts ?? 0, action: action)
                    guard self.owner(latest)?.revision == approval.revision,
                          self.scope(for: latest.chat) == approval.scope, self.update(id, {
                        var journal = dispatchState
                        journal.dispatched = true
                        $0.budget = budget
                        $0.steps[node.id] = journal
                    }) else { throw StudioProblem("Regels gewijzigd of voortgang niet opgeslagen.") }
                }
                state.output = receipt.content
                state.dispatched = true
                state.evidence = (state.evidence ?? []) + [receipt.evidence(for: node.tool)]
                if let ref = GenerationChatJobReference.parse(state.output),
                   ref.modality == ChatGenerationToolRegistry.modality(for: node.tool) {
                    state.pendingMedia = ref
                    if keepLateMediaReceipt(id: id, node: node, receipt: state) { throw CancellationError() }
                    try await completeMedia(id: id, node: node, state: state)
                    return
                }
                if !receipt.files.isEmpty {
                    _ = try checkedRun(id)
                    guard update(id, { $0.steps[node.id] = state }) else { throw CancellationError() }
                }
                for file in receipt.files {
                    _ = try checkedRun(id)
                    let item = try await publishFile(file, runID: id, nodeID: node.id, final: true)
                    state.evidence = (state.evidence ?? []) + [item.name + " · " + item.digest]
                }
            }
        } else if let result = try StudioLearningSources.route(node, input: run.input, context: context) {
            state.output = result.output
            state.branch = result.branch
        } else if node.kind == .condition {
            let answer = try await completion("Beoordeel: \(node.prompt)\n\(input)\nAntwoord alleen met ja of nee.",
                                              modelID: state.model, localTakeover: takeover, quick: run.quick).content
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["ja", "nee"].contains(answer) else { throw StudioProblem("Voorwaarde gaf geen ja of nee.") }
            state.branch = answer == "ja"
            state.output = input + "\n" + answer
        } else {
            var resolved = node
            resolved.model = state.model
            state.output = try await perform(resolved, input: input, localTakeover: takeover, quick: run.quick)
        }
        _ = try checkedRun(id)
        state.finished = .now
        state.phase = .done
        guard update(id, {
            $0.steps[node.id] = state
            if state.dispatched && ["write_file", "patch"].contains(node.tool) {
                $0.budget?.recordVerifiedEdit()
            }
        }) else { throw CancellationError() }
    }

    func rememberDestination(_ session: UUID, for id: UUID) {
        UserDefaults.standard.set(session.uuidString, forKey: "studio.destination.\(id)")
    }

    func deliverReports() {
        followMediaStops()
        guard let chat else { return }
        for value in library.runs where value.phase == .done && !value.simulated {
            guard canReportDelivery(value) else { continue }
            let original = UserDefaults.standard.string(forKey: "studio.destination.\(value.id)").flatMap(UUID.init(uuidString:))
            guard let session = original ?? (value.host == StudioSync.nodeID ? value.chat : nil), let team = owner(value),
                  let ordered = try? value.graph.ordered() else { continue }
            let outputs = ordered.filter { node in
                value.steps[node.id]?.phase == .done && !value.graph.edges.contains { edge in
                    edge.from == node.id && value.steps[edge.to]?.phase == .done
                }
            }.compactMap { value.steps[$0.id]?.output }
            guard !outputs.isEmpty else { continue }
            let key = "studio.report.\(value.key)"
            guard !UserDefaults.standard.bool(forKey: key) else { continue }
            let files = (library.files ?? []).filter { $0.belongs(to: value) && $0.final }
            let list = files.map { "• \($0.name) (\($0.bytes) bytes) · \(String($0.digest.prefix(12)))" }
            let delivery = list.isEmpty ? "" : "\n\n**Bestanden**\n" + list.joined(separator: "\n")
            if chat.appendStudioMessage("**\(team.title)**\n\n" + outputs.joined(separator: "\n\n") + delivery, to: session, id: value.id) {
                UserDefaults.standard.set(true, forKey: key)
            }
        }
    }
}
