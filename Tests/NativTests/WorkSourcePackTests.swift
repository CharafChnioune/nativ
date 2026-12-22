import Foundation
import NativServerKit
import XCTest

final class WorkSourcePackTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pack-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// A zip whose installer writes `marker` and its argument to the file `ran`, then exits with `status`.
    private func makePack(_ name: String, folders: [String] = WorkSourcePack.folders, status: Int = 0) throws -> URL {
        let source = scratch.appendingPathComponent(name)
        for folder in folders {
            let directory = source.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: directory.appendingPathComponent("manifest.json"))
        }
        let script = "#!/bin/sh\necho \"\(name) ${1:-first}\" > \"$(dirname \"$0\")/ran\"\necho \"klaar \(name)\"\nexit \(status)\n"
        try Data(script.utf8).write(to: source.appendingPathComponent(WorkSourcePack.installerName))
        let zip = scratch.appendingPathComponent(name + ".zip")
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        tool.currentDirectoryURL = source
        tool.arguments = ["-r", "-q", zip.path, "."]
        try tool.run()
        tool.waitUntilExit()
        XCTAssertEqual(tool.terminationStatus, 0)
        return zip
    }

    private func ran(in root: URL) -> String? {
        (try? String(contentsOf: root.appendingPathComponent("ran"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testInstallRunsThePackInItsFinalPlaceAndKeepsThePreviousVersionOnFailure() throws {
        let files = FileManager.default
        let root = scratch.appendingPathComponent("installed/werkbronnen")
        let leftovers = [root.appendingPathExtension("new"), root.appendingPathExtension("previous")]

        XCTAssertFalse(WorkSourcePack.isInstalled(at: root))
        let report = try WorkSourcePack.install(zip: try makePack("een"), to: root, searchPath: nil)
        XCTAssertEqual(report, "klaar een")
        XCTAssertTrue(WorkSourcePack.isInstalled(at: root))
        XCTAssertEqual(ran(in: root), "een first")
        XCTAssertTrue(files.fileExists(atPath: root.appendingPathComponent("planon/manifest.json").path))

        // An update hands the installer the previous version, so it can keep what is costly to rebuild.
        try WorkSourcePack.install(zip: try makePack("twee"), to: root, searchPath: nil)
        XCTAssertEqual(ran(in: root), "twee \(leftovers[1].path)")
        XCTAssertTrue(leftovers.allSatisfy { !files.fileExists(atPath: $0.path) })

        XCTAssertThrowsError(try WorkSourcePack.install(zip: try makePack("stuk", status: 3), to: root, searchPath: nil)) {
            XCTAssertEqual($0.localizedDescription, "klaar stuk")
        }
        XCTAssertEqual(ran(in: root), "twee \(leftovers[1].path)")

        XCTAssertThrowsError(try WorkSourcePack.install(zip: try makePack("half", folders: ["afis"]), to: root, searchPath: nil)) {
            XCTAssertEqual($0.localizedDescription, "This file is not a work sources pack.")
        }
        XCTAssertEqual(ran(in: root), "twee \(leftovers[1].path)")
        XCTAssertTrue(leftovers.allSatisfy { !files.fileExists(atPath: $0.path) })
    }

    func testWorkSourceToolsRunOnlyWithTheModelServerOnThisMac() throws {
        let here = try XCTUnwrap(URL(string: "http://127.0.0.1:8181"))
        let elsewhere = try XCTUnwrap(URL(string: "http://192.168.1.20:8181"))
        for tool in ["mcp__Planon__rapport", "mcp__planon_2__status", "mcp__AFIS__scherm", "mcp__TOPdesk__dekking", "mcp__Normtijden__view_site"] {
            XCTAssertTrue(WorkSourcePack.mayRun(tool, modelServer: here), tool)
            XCTAssertFalse(WorkSourcePack.mayRun(tool, modelServer: elsewhere), tool)
        }
        XCTAssertTrue(WorkSourcePack.mayRun("mcp__fetch__fetch", modelServer: elsewhere))
    }

    func testAnInstallThatWasCutOffRestoresTheLastGoodVersion() throws {
        let files = FileManager.default
        let root = scratch.appendingPathComponent("installed/werkbronnen")
        try WorkSourcePack.install(zip: try makePack("goed"), to: root, searchPath: nil)
        // The app quit while the installer of a newer pack ran: the good version waits beside it.
        let previous = root.appendingPathExtension("previous")
        try files.moveItem(at: root, to: previous)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: root.appendingPathComponent("ran"))

        XCTAssertThrowsError(try WorkSourcePack.install(zip: try makePack("stuk", status: 3), to: root, searchPath: nil))
        XCTAssertEqual(ran(in: root), "goed first")
        XCTAssertFalse(files.fileExists(atPath: previous.path))
    }

    func testConfigureMovesExistingServersToThePackWithoutDoublingThem() throws {
        let files = FileManager.default
        guard ["/opt/homebrew/bin/node", "/usr/local/bin/node"].contains(where: files.isExecutableFile) else {
            throw XCTSkip("AFIS and TOPdesk need Node on this Mac.")
        }
        let root = scratch.appendingPathComponent("werkbronnen")
        for folder in ["afis", "topdesk"] {
            let helper = root.appendingPathComponent(folder + "/helper")
            try files.createDirectory(at: helper, withIntermediateDirectories: true)
            for file in ["manifest.json", "helper/tools.mjs", "helper/mcp.mjs"] {
                try Data().write(to: root.appendingPathComponent(folder + "/" + file))
            }
        }
        let planon = root.appendingPathComponent("planon")
        try files.createDirectory(at: planon.appendingPathComponent(".venv/bin"), withIntermediateDirectories: true)
        try files.createDirectory(at: planon.appendingPathComponent("helper"), withIntermediateDirectories: true)
        for file in ["helper/bridge.py", "helper/mcp.py"] {
            try Data().write(to: planon.appendingPathComponent(file))
        }
        try Data("bbpnjmafohnckmfgfhjgdcifdikldglf\n".utf8).write(to: planon.appendingPathComponent("helper/extension_id"))
        let python = planon.appendingPathComponent(".venv/bin/python3")
        try Data("#!/bin/sh\n".utf8).write(to: python)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)

        // What the owner had before the pack: sources started from a development folder, one switched off.
        let old = MCPServerConfig(name: "AFIS", command: "/usr/bin/true", arguments: ["/elders/afis/helper/mcp.mjs"], isEnabled: false)
        let other = MCPServerConfig(name: "fetch", command: "uvx", arguments: ["mcp-server-fetch"])
        // Its quotations folder is gone. That must not keep the other three from being set.
        let normtijden = NormtijdenMCP.makeConfiguration(
            .init(python: "/usr/bin/true", helper: "/elders/normtijden/helper/mcp.py", folder: "/elders/offertes"),
            isEnabled: true)
        var servers = [other, old, normtijden]

        XCTAssertNotNil(try WorkSourcePack.configure(&servers, root: root))
        try WorkSourcePack.configure(&servers, root: root)

        XCTAssertEqual(servers.map(\.name), ["fetch", "AFIS", "Normtijden", "TOPdesk", "Planon"])
        XCTAssertEqual(servers[2], normtijden)
        servers.remove(at: 2)
        XCTAssertEqual(servers[0], other)
        XCTAssertEqual(servers[1].id, old.id)
        XCTAssertFalse(servers[1].isEnabled)
        XCTAssertEqual(servers[1].arguments, [root.appendingPathComponent("afis/helper/mcp.mjs").path])
        XCTAssertTrue(servers[2].isEnabled)
        XCTAssertEqual(servers[3].command, python.path)
        // Without a Normtijden connection there is nothing to move: its owner sets it up with a folder.
        XCTAssertNil(try WorkSourcePack.configure(&servers, root: root))
        XCTAssertNil(NormtijdenMCP.configuredServer(in: servers))
    }
}
