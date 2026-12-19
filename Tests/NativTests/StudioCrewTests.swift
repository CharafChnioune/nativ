import XCTest

@MainActor
final class StudioCrewTests: XCTestCase {
    func testRealCrewKickoffWithLocalCallbackAndLongMultilineText() async throws {
        let input = String(repeating: "Eén {bron} met een meting.\n", count: 4_000)
        var calls = 0
        let result = try await StudioCrew.perform(role: "Controleur", goal: "Controleer iedere bron", input: input) { prompt in
            calls += 1
            XCTAssertTrue(prompt.contains("Controleur"))
            XCTAssertTrue(prompt.contains("Controleer iedere bron"))
            XCTAssertTrue(prompt.contains(input))
            return #"{"bronnen":1,"meting":"α"}"#
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result, #"{"bronnen":1,"meting":"α"}"#)
    }

    func testCancellationNeverStartsAnotherModel() async throws {
        let job = Task {
            try await StudioCrew.perform(role: "Controleur", goal: "Broncontrole", input: "Test") { _ in
                try await Task.sleep(for: .seconds(10))
                return "Onverwacht"
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        job.cancel()
        do {
            _ = try await job.value
            XCTFail("De opdracht moest worden geannuleerd")
        } catch is CancellationError {}
    }

    func testMLXErrorStopsWorkerWithoutFallback() async throws {
        struct ModelNotAvailable: Error {}
        var calls = 0
        do {
            _ = try await StudioCrew.perform(role: "Controleur", goal: "Broncontrole", input: "Test") { _ in
                calls += 1
                throw ModelNotAvailable()
            }
            XCTFail("De lokale modelfout werd niet doorgegeven")
        } catch is ModelNotAvailable {}
        XCTAssertEqual(calls, 1)
    }
}
