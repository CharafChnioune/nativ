import Foundation
import XCTest

final class StudioMontageTests: XCTestCase {
    func testProductionTemplateDeliversFilmFromAllSixScenesAndMusic() throws {
        let graph = StudioTemplate.production.make(host: "mac").graph
        let export = try XCTUnwrap(graph.nodes.last)
        let sources = try StudioMontageTool.inputs(export, in: graph)
        XCTAssertEqual(sources.map(\.title), (1...6).map { "Scène \($0)" } + ["Componist"])
        var disconnected = graph
        disconnected.edges.removeAll { $0.from == sources.last?.id && $0.to == export.id }
        XCTAssertThrowsError(try StudioMontageTool.inputs(export, in: disconnected))
        XCTAssertEqual(try StudioMontageTool.seconds(#"{"seconds":30}"#), 30)
        var run = StudioRun(team: UUID(), version: .init(graph: graph, reason: "Film"),
                            input: "Film", host: "mac", simulated: false)
        var approved = StudioStep(phase: .done)
        approved.arguments = #"{"seconds":30}"#
        run.steps[export.id] = approved
        XCTAssertTrue(StudioMontageTool.initialDurations(run).isEmpty)
        run.steps[export.id]?.dispatched = true
        let trimmed = StudioMontageTool.initialDurations(run)
        XCTAssertEqual(trimmed.count, 6)
        XCTAssertTrue(trimmed.values.allSatisfy { $0 == 5 })
        for json in [#"{"seconds":30,"path":"a"}"#, #"{"seconds":0}"#, #"{"seconds":true}"#, #"{"seconds":601}"#] {
            XCTAssertThrowsError(try StudioMontageTool.seconds(json))
        }
    }

    func testAutomaticEditTrimsSourcesAndRejectsShortOrMissingClips() throws {
        let clips = (1...6).map { clip(name: "Zee\($0)", seconds: 121.0 / 24) }
        let music = clip(name: "Piano", seconds: 30)
        let project = try StudioMontageTool.assemble(scenes: clips, music: music, seconds: 30)
        XCTAssertEqual(project.clips.map(\.id), clips.map(\.id))
        XCTAssertEqual(project.clips.map(\.duration), Array(repeating: 5, count: 6))
        XCTAssertEqual(project.music, music)
        XCTAssertEqual(project.seconds, 30)
        XCTAssertThrowsError(try StudioMontageTool.assemble(scenes: [], music: music, seconds: 30))
        XCTAssertThrowsError(try StudioMontageTool.assemble(scenes: clips, music: music, seconds: 31))
    }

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
