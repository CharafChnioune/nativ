import XCTest
@testable import NativServerKit

final class StudioScheduleTests: XCTestCase {
    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    func testCatchUpThreeDaysInOrderOrOneReportAndTwoMergedSlots() throws {
        var job = StudioSchedule(enabled: true, timeZone: "Europe/Amsterdam",
                                 cursor: date("2026-12-10T08:00:00Z"))
        var daily = job
        daily.catchUp = .all
        let now = date("2026-12-13T08:00:00Z")
        let latest = job.due(now: now)
        let all = daily.due(now: now)
        XCTAssertEqual(latest.map(\.merged), [true, true, false])
        XCTAssertEqual(all.map(\.merged), [false, false, false])
        XCTAssertEqual(all.map(\.date), (11...13).map { date("2026-12-\($0)T08:00:00Z") })
        let team = UUID()
        XCTAssertEqual(latest.map { $0.id(for: team) }, all.map { $0.id(for: team) })
        XCTAssertNotEqual(latest[0].id(for: team), latest[0].id(for: UUID()))

        var restored = try JSONDecoder().decode(StudioSchedule.self, from: JSONEncoder().encode(job))
        XCTAssertTrue(restored.due(now: now.addingTimeInterval(-3600)).isEmpty)
        XCTAssertTrue(restored.due(now: now).isEmpty)
        XCTAssertTrue(restored.due(now: now.addingTimeInterval(86399)).isEmpty)
        XCTAssertEqual(restored.due(now: now.addingTimeInterval(86400)).count, 1)
    }

    func testDaylightSavingRunsOncePerCivilDay() {
        var job = StudioSchedule(enabled: true, hour: 2, minute: 30, timeZone: "Europe/Amsterdam",
                                 catchUp: .all, cursor: date("2026-03-27T06:00:00Z"))
        let spring = job.due(now: date("2026-03-30T06:00:00Z"))
        XCTAssertEqual(spring.map(\.date), [
            date("2026-03-28T01:30:00Z"), date("2026-03-29T01:00:00Z"), date("2026-03-30T00:30:00Z")
        ])
        job.cursor = date("2026-10-23T06:00:00Z")
        let autumn = job.due(now: date("2026-10-25T00:40:00Z"))
        XCTAssertEqual(autumn.map(\.date), [date("2026-10-24T00:30:00Z"), date("2026-10-25T00:30:00Z")])
        XCTAssertTrue(job.due(now: date("2026-10-25T01:40:00Z")).isEmpty)
        XCTAssertEqual(job.due(now: date("2026-10-26T01:30:00Z")).map(\.date), [date("2026-10-26T01:30:00Z")])
    }

    func testDisabledOrInvalidScheduleDoesNotMoveCursor() {
        let start = date("2026-01-01T22:00:00Z")
        for var job in [StudioSchedule(cursor: start), StudioSchedule(enabled: true, hour: -1, cursor: start),
                        StudioSchedule(enabled: true, minute: 60, cursor: start),
                        StudioSchedule(enabled: true, timeZone: "Unknown/Zone", cursor: start)] {
            XCTAssertTrue(job.due(now: start.addingTimeInterval(4 * 86400)).isEmpty)
            XCTAssertEqual(job.cursor, start)
        }
    }

    func testBoundedCatchUpNeverCreatesMultipleLatestReports() {
        let start = date("2024-01-01T00:00:00Z")
        let now = date("2026-01-01T00:00:00Z")
        var job = StudioSchedule(enabled: true, timeZone: "UTC", cursor: start)
        let first = job.due(now: now)
        XCTAssertEqual(first.count, 366)
        XCTAssertTrue(first.allSatisfy(\.merged))
        let second = job.due(now: now)
        XCTAssertEqual(second.count, 365)
        XCTAssertEqual(second.filter { !$0.merged }.count, 1)
        XCTAssertEqual(second.last?.date, date("2025-12-31T09:00:00Z"))
        XCTAssertTrue(job.due(now: now).isEmpty)
    }

    func testPrimaryPersistsOfflineAndOnlyOneEligibleSecondaryTakesOver() {
        let pro = StudioHostRank(node: "pro", memory: 128 << 30)
        let air = StudioHostRank(node: "air", memory: 16 << 30)
        let mini = StudioHostRank(node: "mini", memory: 16 << 30)
        let primary = StudioRoles(local: pro, paired: ["a"], known: ["a": air], online: [])
        XCTAssertTrue(primary.isPrimary)
        XCTAssertFalse(primary.canTakeOver)
        let secondary = StudioRoles(local: air, paired: ["p"], known: ["p": pro], online: ["p"])
        XCTAssertTrue(secondary.primaryOnline)
        XCTAssertFalse(secondary.canTakeOver)
        let offline = StudioRoles(local: air, paired: ["p"], known: ["p": pro], online: [])
        XCTAssertFalse(offline.isPrimary)
        XCTAssertFalse(offline.primaryOnline)
        XCTAssertTrue(offline.canTakeOver)
        let candidates = [
            StudioRoles(local: air, paired: ["p", "m"], known: ["p": pro, "m": mini], online: ["m"]),
            StudioRoles(local: mini, paired: ["p", "a"], known: ["p": pro, "a": air], online: ["a"])
        ]
        XCTAssertEqual(candidates.filter(\.canTakeOver).count, 1)

        for unknown in [StudioRoles(local: air, paired: ["p"], known: [:], online: []),
                        StudioRoles(local: air, paired: ["p"], known: ["p": air], online: ["p"])] {
            XCTAssertFalse(unknown.isPrimary)
            XCTAssertFalse(unknown.canTakeOver)
        }
    }

    func testGraceOnStartupReconfigurationAndWakeEndsOnlyAfterExchangeOrTimeout() {
        let start = ContinuousClock.now
        var grace = StudioSyncGrace()
        grace.record(paired: [], online: [], at: start)
        XCTAssertFalse(grace.waiting)
        grace.record(paired: ["air"], online: [], at: start)
        XCTAssertTrue(grace.waiting)
        grace.record(paired: ["air"], online: [], at: start.advanced(by: .seconds(15)))
        XCTAssertTrue(grace.waiting)
        grace.record(paired: ["air"], online: ["air"], at: start.advanced(by: .seconds(20)))
        XCTAssertFalse(grace.waiting)

        let wake = start.advanced(by: .seconds(3 * 86400))
        grace.record(paired: ["air"], online: [], at: wake)
        XCTAssertTrue(grace.waiting)
        grace.record(paired: ["air"], online: [], at: wake.advanced(by: .seconds(30)))
        XCTAssertFalse(grace.waiting)
        grace.record(paired: ["air", "mini"], online: ["air"], at: wake.advanced(by: .seconds(35)))
        XCTAssertTrue(grace.waiting)
    }

    func testInferencePrefersPrimaryOnlyWhenAvailableAndLocalTakeoverDoesNotNeedIt() {
        let destination = StudioRoles.inferenceDestination
        XCTAssertEqual(destination("auto", "pro", true, false), "pro")
        for mode in ["local", "split", "another-peer"] {
            XCTAssertNil(destination(mode, "pro", true, false))
        }
        XCTAssertNil(destination("auto", "pro", false, false))
        XCTAssertNil(destination("auto", nil, true, false))
        XCTAssertEqual(destination("pro", "pro", false, true), "local")
    }

    func testManualAndAutomaticRoutesAreNotMislabelledAsLocal() {
        let label = StudioRoles.routeDescription
        let devices = ["primary": "Pro"]
        XCTAssertEqual(label("primary", true, devices, "Air"), "Pro")
        XCTAssertEqual(label("auto", true, devices, "Air"), "Automatisch")
        XCTAssertEqual(label("primary", false, devices, "Air"), "Air")
        XCTAssertEqual(label("local", true, devices, "Air"), "Air")
        XCTAssertNotEqual(label("split", true, devices, "Air"), "Air")
    }

    func testRoutingHeadersAreScopedToOneLoopbackInferenceRequest() throws {
        let payload = MLXChatCompletionRequest(
            model: "org/model", messages: [MLXChatMessage(role: "user", content: "Hallo")],
            maxTokens: 64, temperature: 0.6, topK: 20, topP: 0.95, minP: 0
        )
        let route = NativChatClient.PairedRoute(destination: "pro", control: "session")
        let client = NativChatClient()
        let routed = try client.makeURLRequest(payload: payload, accepts: "application/json", route: route)
        let ordinary = try client.makeURLRequest(payload: payload, accepts: "application/json")
        XCTAssertEqual(routed.httpBody, ordinary.httpBody)
        XCTAssertEqual(routed.value(forHTTPHeaderField: "X-Amsi-Control"), "session")
        XCTAssertEqual(routed.value(forHTTPHeaderField: "X-Amsi-Computer-Route"), "pro")
        XCTAssertNil(ordinary.value(forHTTPHeaderField: "X-Amsi-Control"))
        XCTAssertNil(ordinary.value(forHTTPHeaderField: "X-Amsi-Computer-Route"))
        for base in ["https://example.org", "http://localhost.example.org", "http://100.64.10.2"] {
            let remote = NativChatClient(baseURL: try XCTUnwrap(URL(string: base)))
            XCTAssertThrowsError(try remote.makeURLRequest(payload: payload, accepts: "application/json", route: route))
        }
        XCTAssertThrowsError(try client.makeURLRequest(payload: payload, accepts: "application/json",
                                                       route: .init(destination: "", control: "session")))
    }
}

extension StudioScheduleTests {
    private func scheduledLibrary() -> StudioLibrary {
        let reader = StudioNode(kind: .agent, title: "Nieuws", prompt: "Vergelijk", x: 0, y: 0)
        let version = StudioVersion(graph: StudioGraph(nodes: [reader]), reason: "Test")
        var team = StudioTeam(title: "Redactie", input: "Nieuws", graph: version.graph, active: version)
        team.schedule.enabled = true
        var run = StudioRun(team: team.id, version: version, input: team.input, host: "Air",
                            chat: UUID(), simulated: false, slot: .now)
        run.localTakeover = true
        return StudioLibrary(teams: [team], runs: [run])
    }

    func testScheduledRepliesUseOnlyLocalDestinations() {
        let library = scheduledLibrary()
        let run = library.runs[0]
        let proSession = UUID()
        let map = [run.team: proSession]
        XCTAssertNil(library.publication.runs[0].chat)
        XCTAssertEqual(run.localDestination(on: "Pro", teamChats: map), proSession)
        XCTAssertEqual(run.localDestination(on: "Air", teamChats: map), run.chat)
        XCTAssertNil(run.localDestination(on: "Pro", teamChats: [:]))
        var manual = run
        manual.slot = nil
        XCTAssertNil(manual.localDestination(on: "Pro", teamChats: map))
    }

    func testOnlyConfirmedUntouchedOrFailedComputationsCanReturnToPrimaryOnce() {
        for phase in [StudioPhase.queued, .failed] {
            var air = scheduledLibrary()
            air.runs[0].phase = phase
            XCTAssertEqual(air.runs[0].untouchedSchedule, phase == .queued)
            var pro = air.publication
            pro.reclaimComputations(from: [], host: "Pro")
            XCTAssertEqual(pro.runs[0].host, "Air")
            pro.reclaimComputations(from: [air.publication], host: "Pro")
            XCTAssertEqual(pro.runs[0].host, "Pro")
            XCTAssertEqual(pro.runs[0].key, air.runs[0].key)
            XCTAssertFalse(pro.runs[0].localTakeover)
            air.receive(pro.publication, host: "Air")
            XCTAssertEqual(air.runs[0].host, "Pro")
            pro.runs[0].phase = .failed
            pro.reclaimComputations(from: [air.publication], host: "Pro")
            XCTAssertEqual(pro.runs[0].phase, .failed)
        }
    }

    func testReclaimDoesNotRepeatActionsOrReplaceDifferentPendingApproval() {
        var air = scheduledLibrary()
        air.runs[0].phase = .failed
        air.runs[0].steps[UUID()] = StudioStep(phase: .done, dispatched: true)
        XCTAssertFalse(air.runs[0].canReclaimComputation)
        var pro = air.publication
        pro.reclaimComputations(from: [air.publication], host: "Pro")
        XCTAssertEqual(pro.runs[0].host, "Air")
        pro.runs[0].host = "Pro"
        pro.runs[0].phase = .waiting
        pro.runs[0].localTakeover = false
        pro.runs[0].version.graph.nodes[0].kind = .tool
        pro.runs[0].steps = [UUID(): StudioStep(phase: .waiting, arguments: "afspraak")]
        let pending = pro.runs[0]
        air.runs[0].id = UUID()
        air.runs[0].phase = .done
        air.runs[0].steps = [:]
        pro.receive(air.publication, host: "Pro")
        XCTAssertEqual(pro.runs, [pending])
    }

    func testOlderUntouchedTakeoverMergesInsteadOfBlockingTheLatestReport() {
        let air = scheduledLibrary()
        var pro = air.publication
        var newer = pro.runs[0]
        newer.id = UUID()
        newer.host = "Pro"
        newer.localTakeover = false
        newer.slot = newer.slot?.addingTimeInterval(86400)
        pro.runs.append(newer)
        pro.reclaimComputations(from: [air.publication], host: "Pro")
        XCTAssertEqual(pro.runs.map(\.phase), [.merged, .queued])
    }
}
