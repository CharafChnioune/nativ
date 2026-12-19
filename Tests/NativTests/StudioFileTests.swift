import XCTest

@MainActor
final class StudioFileTests: XCTestCase {
    private func sample(_ folder: URL, bytes: Data) async throws -> StudioFile {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Film.mp4")
        try bytes.write(to: file)
        return try await StudioFileVault(root: folder.appending(path: "pro")).importFile(
            file, project: UUID(), run: UUID(), version: UUID(), node: nil,
            source: "pro", destination: "air", final: true, parent: nil)
    }

    func testLargerThanSnapshotResumesAcrossRestartAndNeverPublishesPartial() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data(repeating: 19, count: 17 * 1024 * 1024 + 317)
        let file = try await sample(folder, bytes: bytes)
        let root = folder.appending(path: "air")
        let chunk = StudioFileVault.chunkSize
        let vault = StudioFileVault(root: root)
        do {
            _ = try await vault.download(file, load: { offset in
                if offset >= 2 * chunk { throw URLError(.networkConnectionLost) }
                return bytes.subdata(in: Int(offset)..<(Int(offset) + chunk))
            })
            XCTFail("Expected interruption")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.location(in: root).path))
        let restarted = StudioFileVault(root: root)
        let remaining = try await restarted.remaining(file)
        XCTAssertEqual(remaining, file.bytes - Int64(2 * chunk))
        let result = try await restarted.download(file, load: { offset in
            XCTAssertGreaterThanOrEqual(offset, Int64(2 * chunk))
            return bytes.subdata(in: Int(offset)..<min(Int(offset) + chunk, bytes.count))
        })
        XCTAssertEqual(try Data(contentsOf: result), bytes)
        let metadata = try JSONEncoder().encode(file)
        XCTAssertLessThan(metadata.count, 2048)
        XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains(folder.path))
    }

    func testShortageMismatchAndLocalChangeLeaveOriginalAlone() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try await sample(folder, bytes: Data("First".utf8))
        let root = folder.appending(path: "air")
        let small = StudioFileVault(root: root, capacity: { _ in 512 * 1024 * 1024 + 4 })
        do { try await small.checkRoom(for: [file]); XCTFail("Insufficient space") }
        catch StudioTransferError.capacity(let missing) { XCTAssertEqual(missing, 1) }
        let vault = StudioFileVault(root: root)
        do {
            _ = try await vault.download(file, load: { _ in Data("Other".utf8) })
            XCTFail("Wrong digest")
        } catch StudioTransferError.damaged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.location(in: root).path))
        let result = try await vault.download(file, load: { _ in Data("First".utf8) })
        try Data("Local".utf8).write(to: result)
        do {
            _ = try await vault.download(file, load: { _ in Data("First".utf8) })
            XCTFail("Preserve local edit")
        } catch StudioTransferError.conflict {}
        XCTAssertEqual(try Data(contentsOf: result), Data("Local".utf8))
        for name in ["..", ".hidden", "../outside", "child/file", "file\n", "A:B", ""] {
            XCTAssertFalse(StudioFile.validName(name))
        }
    }

    func testCompetingEditsAndMachineLocalIntentsSurviveMerge() throws {
        let run = StudioRun(team: UUID(), version: StudioVersion(graph: StudioGraph(), reason: "v1"),
                            input: "Maak film", host: "pro", simulated: false)
        let parent = UUID()
        func edit(_ source: String, _ letter: String) -> StudioFile {
            StudioFile(id: UUID(), project: run.team, run: run.id, version: run.version.id, node: nil, name: "Film.mp4",
                       bytes: 42, digest: String(repeating: letter, count: 64), source: source,
                       destination: "air", final: false, parent: parent)
        }
        var local = StudioLibrary(runs: [run])
        var remote = local
        let first = edit("air", "1")
        let second = edit("pro", "2")
        local.files = [first]
        remote.files = [second]
        local.offlineTeams = [run.team]
        local.requestedFiles = [first.id]
        local.receive(remote, host: "air")
        local.receive(remote, host: "air")
        XCTAssertEqual(local.files, [first, second])
        XCTAssertNil(local.publication.offlineTeams)
        XCTAssertNil(local.publication.requestedFiles)
        XCTAssertEqual(local.offlineTeams, [run.team])
    }

    func testReleaseOnlyUnpinnedRefetchableAndUnmodifiedCache() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data("Bronbestand".utf8)
        let root = folder.appending(path: "air")
        let original = try await sample(folder, bytes: bytes)
        let file = StudioFile(id: original.id, project: original.project, run: original.run, version: original.version,
                              node: nil, name: original.name, bytes: original.bytes, digest: original.digest, source: "pro",
                              destination: "air", final: false, parent: nil)
        let verified = StudioFileAvailability(id: file.id, digest: file.digest, transferred: file.bytes, complete: true)
        let progress = StudioFileAvailability(id: file.id, digest: file.digest, transferred: 3, complete: false)
        let vault = StudioFileVault(root: root)
        let local = try await vault.download(file, load: { _ in bytes })
        for (host, replica, pin) in [("air", verified, true), ("air", progress, false), ("pro", verified, false)] {
            do {
                try await vault.releaseCache(file, host: host, replica: replica, pinned: pin)
                XCTFail("Protected copy")
            } catch StudioTransferError.invalid {}
        }
        XCTAssertEqual(try Data(contentsOf: local), bytes)
        try await vault.releaseCache(file, host: "air", replica: verified, pinned: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
        _ = try await vault.download(file, load: { _ in bytes })
        try Data("Bewerkt".utf8).write(to: local)
        do {
            try await vault.releaseCache(file, host: "air", replica: verified, pinned: false)
            XCTFail("Changed local copy")
        } catch StudioTransferError.conflict {}
        XCTAssertEqual(try Data(contentsOf: local), Data("Bewerkt".utf8))
    }

    func testVerifiedReplicaServesOriginalDescriptorAndRevalidatesSelectedMac() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data("Replica".utf8)
        let file = try await sample(folder, bytes: bytes)
        let vault = StudioFileVault(root: folder.appending(path: "replica"))
        let local = try await vault.download(file, load: { _ in bytes })
        let transfers = StudioTransfers()
        try transfers.confirm(local, for: file)
        XCTAssertEqual(transfers.offers.first?.file, file)
        XCTAssertEqual(transfers.offers.first?.path, local.path)
        XCTAssertEqual(transfers.availability([file]).first?.complete, true)
        let data = try await StudioSync.requestChunk(file, replicas: ["replica"],
                                                      peers: { ["known": "replica"] }) { identity in
            XCTAssertEqual(identity, "known")
            return bytes
        }
        XCTAssertEqual(data, bytes)
        for replacement in [[:], ["known": file.source], ["other": "replica"]] {
            var peers = ["known": "replica"]
            do {
                _ = try await StudioSync.requestChunk(file, replicas: ["replica"], peers: { peers }) { _ in
                    peers = replacement
                    return bytes
                }
                XCTFail("The selected Mac or pair changed during transfer")
            } catch StudioTransferError.unavailable {}
        }
        try Data("Changed local copy".utf8).write(to: local)
        XCTAssertTrue(transfers.offers.isEmpty)
        XCTAssertTrue(transfers.availability([file]).isEmpty)
    }

    func testCompletionWaitsForFinalFileAtDestinationAcrossRestartWithoutReplayingTool() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "teams.json")
        let host = StudioSync.nodeID
        let node = StudioNode(kind: .tool, title: "Test", x: 0, y: 0, tool: "write_file", target: host)
        var team = StudioTeam(title: "Montage")
        team.learning = .off
        team.graph.nodes = [node]
        var run = StudioRun(team: team.id, version: StudioVersion(graph: team.graph, reason: "Test"),
                            input: "Film", host: host, simulated: false)
        run.phase = .running
        run.deliveryHost = "air"
        run.steps[node.id] = StudioStep(phase: .done, output: "OK", dispatched: true)
        let file = StudioFile(id: UUID(), project: run.team, run: run.id, version: run.version.id,
                              node: node.id, name: "Film.mp4", bytes: 42, digest: String(repeating: "a", count: 64),
                              source: host, destination: "air", final: true, parent: nil)
        let store = StudioStore(url: path)
        store.library = StudioLibrary(teams: [team], runs: [run])
        store.library.files = [file]
        XCTAssertFalse(store.finishDelivery(run.id))
        XCTAssertEqual(store.run(run.id)?.phase, .waiting)
        let restored = StudioStore(url: path)
        var peer = StudioLibrary()
        peer.files = [file]
        peer.toolHost = "replica"
        let valid = StudioFileAvailability(id: file.id, digest: file.digest, transferred: file.bytes, complete: true)
        peer.availability = [valid]
        restored.transfers.receive([peer])
        restored.finishReadyDeliveries()
        XCTAssertEqual(restored.run(run.id)?.phase, .waiting)
        peer.toolHost = "air"
        peer.availability = [StudioFileAvailability(id: file.id, digest: file.digest, transferred: 10, complete: false)]
        restored.transfers.receive([peer])
        restored.finishReadyDeliveries()
        XCTAssertEqual(restored.run(run.id)?.phase, .waiting)
        peer.availability = [valid]
        restored.transfers.receive([peer])
        restored.finishReadyDeliveries()
        let finished = try XCTUnwrap(restored.run(run.id))
        XCTAssertEqual(finished.phase, .done)
        XCTAssertEqual(finished.steps, run.steps)
        XCTAssertTrue(restored.jobs.isEmpty)
        restored.finishReadyDeliveries()
        XCTAssertEqual(restored.run(run.id), finished)
    }
}
