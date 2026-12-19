import Foundation
import XCTest

@MainActor
final class StudioCalendarTests: XCTestCase {
    let payload = #"{"title":"Controle","start":"2030-03-12T10:00:00+01:00","end":"2030-03-12T09:30:00Z"}"#

    func testMissingEndCannotBeInferredFromAWebPage() throws {
        let request = try StudioCalendar.Request(payload)
        XCTAssertEqual(request.zone.secondsFromGMT(), 3600)
        XCTAssertThrowsError(try request.verifySource("2030-03-12T10:00:00+01:00"))
        XCTAssertNoThrow(try request.verifySource(payload))
    }

    func testCalendarInputHasOnlyExplicitIntervalAndTitle() throws {
        let request = try StudioCalendar.Request(payload)
        XCTAssertEqual(request.end.timeIntervalSince(request.start), 1800)
        XCTAssertTrue(request.matches(title: "Controle", start: request.start, end: request.end))
        XCTAssertFalse(request.matches(title: "Anders", start: request.start, end: request.end))
        for invalid in [
            payload.replacingOccurrences(of: "+01:00", with: ""),
            payload.replacingOccurrences(of: "+01:00", with: "+33:00"),
            payload.replacingOccurrences(of: "03-12", with: "02-30"),
            payload.replacingOccurrences(of: "09:30", with: "09:00"),
            payload.replacingOccurrences(of: "Controle", with: " "),
            payload.replacingOccurrences(of: "}", with: #","attendees":["someone"]}"#),
            payload.replacingOccurrences(of: "}", with: #","calendar":"privé"}"#)
        ] {
            XCTAssertThrowsError(try StudioCalendar.Request(invalid), invalid)
        }
    }

    func testInterruptedWriteNeverRepeatsOrChangesTarget() throws {
        let request = try StudioCalendar.Request(payload)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var commits = 0
        func commit(_ id: String = "Agenda A", exists: Bool, allow: Bool = true) throws -> Bool {
            try StudioCalendar.insertOnce(request, calendarID: id, receipt: "r1", directory: root, exists: exists,
                                          markDispatch: { if !allow { throw CancellationError() } }) {
                commits += 1
                throw CancellationError()
            }
        }
        XCTAssertThrowsError(try commit(exists: false, allow: false))
        XCTAssertEqual(commits, 0)
        XCTAssertThrowsError(try commit(exists: false))
        XCTAssertThrowsError(try commit(exists: false))
        XCTAssertThrowsError(try commit("Agenda B", exists: true))
        XCTAssertFalse(try commit(exists: true))
        XCTAssertEqual(commits, 1)
    }

    func testExistingAppointmentNeverDispatches() throws {
        let request = try StudioCalendar.Request(payload)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(try StudioCalendar.insertOnce(request, calendarID: "A", receipt: "r2", directory: root,
                                                    exists: true, markDispatch: { XCTFail() }, save: { XCTFail() }))
    }
}
