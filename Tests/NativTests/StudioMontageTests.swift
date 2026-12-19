import Foundation
import XCTest

final class StudioMontageTests: XCTestCase {
    @MainActor
    func testPreviewRequiresAtLeastOneScene() async throws {
        do {
            _ = try await StudioMontageProject().preview()
            XCTFail("Geen film zonder scènes")
        } catch let error as StudioProblem {
            XCTAssertTrue(error.message.contains("scène"))
        }
    }

    private func clip(name: String, seconds: Double) -> StudioMontageClip {
        .init(file: URL(fileURLWithPath: "/tmp/\(name).mp4"), name: name,
              sourceDuration: seconds, duration: seconds)
    }

    func testReplacingASceneKeepsOtherEditsAndNeverExtendsShorterSource() throws {
        let start = clip(name: "Zee", seconds: 10)
        let middle = clip(name: "Vogel", seconds: 10)
        let end = clip(name: "Duinen", seconds: 10)
        var montage = StudioMontageProject(clips: [start, middle, end], music: clip(name: "Piano", seconds: 40))
        montage.replace(middle.id, with: clip(name: "Strand", seconds: 22))
        XCTAssertEqual(montage.seconds, 30)
        XCTAssertEqual(montage.clips[1].id, middle.id)
        XCTAssertEqual(montage.clips[1].name, "Strand")
        montage.replace(middle.id, with: clip(name: "Meeuw", seconds: 4))
        XCTAssertEqual(montage.seconds, 24)
        XCTAssertEqual(montage.clips.first, start)
        XCTAssertEqual(montage.clips.last, end)
        XCTAssertEqual(montage.music?.name, "Piano")
        XCTAssertEqual(try JSONDecoder().decode(StudioMontageProject.self, from: JSONEncoder().encode(montage)), montage)
    }

    func testNoRemoteAssets() {
        XCTAssertThrowsError(try StudioMontageClip.asset(URL(string: "https://example.invalid/video.mp4")!))
    }

    @MainActor
    func testExportRefusesToOverwriteSource() async throws {
        let source = clip(name: "Kust", seconds: 12)
        do {
            try await StudioMontageProject(clips: [source]).export(to: source.file)
            XCTFail("Bronbestand mag niet worden overschreven")
        } catch let error as StudioProblem {
            XCTAssertTrue(error.message.contains("andere naam"))
        }
    }
}
