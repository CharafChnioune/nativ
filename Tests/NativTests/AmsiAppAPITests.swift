import CryptoKit
import NativServerKit
import XCTest
@testable import Nativ

@MainActor
final class AmsiAppAPITests: XCTestCase {
    func testScopesDoNotOpenPairingOrArbitraryServerPaths() {
        let routes: [(String, String, Set<String>)] = [
            ("GET", "computer/state", ["computer", "workspace"]),
            ("POST", "computer/task", ["computer", "workspace"]),
            ("GET", "computer/frame/mine", ["computer", "workspace"]),
            ("POST", "computer/answer", ["computer", "workspace"]),
            ("GET", "api/v1/music/models", ["models", "workspace"]),
            ("POST", "api/v1/video/generations", ["models", "workspace"]),
            ("POST", "api/v1/images/generations", ["models", "workspace"]),
            ("POST", "chat/v1/chat/completions", ["models", "workspace"]),
            ("POST", "hear", ["models", "workspace", "computer"]),
            ("POST", "speak", ["models", "workspace", "computer"]),
            ("POST", "api/v1/audio/speech", ["models", "workspace"]),
            ("POST", "realtime", ["models", "workspace"]),
            ("POST", "realtime/events", ["models", "workspace"]),
            ("GET", "realtime/events", []), ("POST", "api/v1/amsi/voice/events", []),
            ("POST", "mac/chats", ["workspace"]),
            ("GET", "mac/files", ["workspace"]),
            ("POST", "model", ["workspace"]),
            ("POST", "pair", []), ("POST", "unpair", []), ("GET", "api/v1/settings", []),
            ("POST", "api/v1/amsi/configure", []), ("POST", "computer/../pair", []),
            ("POST", "computer/%2e%2e/pair", []), ("GET", "mac//files", []), ("GET", "computer/task", [])
        ]
        for (method, path, allowed) in routes {
            for scope in AmsiAppAPI.Scope.allCases {
                XCTAssertEqual(scope.route(method, AmsiAppAPI.prefix + path) != nil, allowed.contains(scope.rawValue), "\(scope) \(method) \(path)")
            }
        }
        XCTAssertNil(AmsiAppAPI.Offer.parse(Data(#"{"sign":"bad","name":"Test","scope":"workspace"}"#.utf8)))
        XCTAssertThrowsError(try AmsiAppClient(name: "Test", scope: .models, server: URL(string: "https://example.com")!, apiKey: "test"))
    }

    private func local(_ body: (NativModel, URL, URL) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiAppTest-\(UUID().uuidString).json")
        let model = NativModel(), server = AmsiTaskServer(model: model, descriptor: file)
        defer { server.stop() }
        server.start()
        for _ in 0..<120 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(20)) }
        let data = try Data(contentsOf: file)
        let endpoint = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let port = try XCTUnwrap(endpoint["port"] as? Int)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)" + AmsiAppAPI.prefix))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        try await body(model, file, url)
    }

    private func status(_ request: URLRequest, _ expected: Int, line: UInt = #line) async throws {
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, expected, line: line)
    }

    func testPendingPairingLeavesSignedRequestsResponsiveAndResetsAfterDenial() async throws {
        try await local { model, file, url in
            model.appAPI.consent = { $0.scope == .computer }
            let existing = try await AmsiAppClient(name: "Existing", scope: .computer, descriptor: file).connect()
            model.appAPI.consent = nil
            var presented: AmsiPairingPanel?
            model.appAPI.present = { presented = $0 }
            for attempt in 0..<3 {
                presented = nil
                let client = try AmsiAppClient(name: "Model Test", scope: .models, descriptor: file)
                let waiting = Task { try await client.connect() }
                defer { waiting.cancel() }
                for _ in 0..<100 where presented == nil { try await Task.sleep(for: .milliseconds(20)) }
                let panel = try XCTUnwrap(presented)
                XCTAssertGreaterThan(panel.window.frame.height, 220)
                XCTAssertTrue(panel.deny.isEnabled && panel.allow.isEnabled)
                XCTAssertEqual(model.appAPI.connected.count, 1)
                try await status(existing.request("GET", "computer/state"), 200)
                try await status(URLRequest(url: url.appendingPathComponent("capabilities")), 200)
                do {
                    _ = try await client.connect()
                    XCTFail("Another request cannot replace a visible code")
                } catch let failure as AmsiAppClient.Failure { XCTAssertEqual(failure.status, 409) }
                if attempt == 0 {
                    panel.deny.performClick(nil)
                } else if attempt == 1 {
                    panel.window.close()
                } else {
                    waiting.cancel()
                }
                do {
                    _ = try await waiting.value
                    XCTFail("Declined, closed or cancelled pairing must not grant access")
                } catch let failure as AmsiAppClient.Failure {
                    XCTAssertEqual(failure.status, 403)
                } catch {
                    XCTAssertEqual(attempt, 2)
                }
                if attempt == 2 {
                    for _ in 0..<100 where panel.window.delegate != nil { try await Task.sleep(for: .milliseconds(20)) }
                    XCTAssertNil(panel.window.delegate)
                }
                // A stale event from an old window must never grant the next request.
                panel.allow.performClick(nil)
                XCTAssertEqual(model.appAPI.connected.count, 1)
            }
            try await existing.disconnect()
            XCTAssertTrue(model.appAPI.connected.isEmpty)
        }
    }

    func testConsentReplayBindingRevocationAndNoPhoneKey() async throws {
        try await local { model, file, url in
            var request = URLRequest(url: url.appendingPathComponent("capabilities"))
            try await status(request, 200)
            request.setValue("https://example.org", forHTTPHeaderField: "Origin")
            try await status(request, 403)
            request = URLRequest(url: url.appendingPathComponent("connect"))
            request.httpMethod = "POST"
            try await status(request, 401)
            let client = try AmsiAppClient(name: "Test App", scope: .computer, descriptor: file)
            model.appAPI.consent = { _ in false }
            do { _ = try await client.connect(); XCTFail("Denied app was admitted") }
            catch let failure as AmsiAppClient.Failure { XCTAssertEqual(failure.status, 403) }
            XCTAssertTrue(model.appAPI.connected.isEmpty)
            model.appAPI.consent = { offer in offer.mark == client.mark && offer.scope == .computer }
            model.appAPI.configure = { app, _ in XCTAssertNil(app.appKeys.file); XCTAssertTrue(app.isLocalApp) }
            let session = try await client.connect()
            let once = try session.request("GET", "computer/state")
            try await status(once, 200)
            try await status(once, 403)
            var changed = try session.request("GET", "computer/state?from=1")
            changed.url = URL(string: url.absoluteString + "computer/state?from=2")
            try await status(changed, 403)
            var header = try session.request("GET", "computer/state", headers: ["Idempotency-Key": "abc"])
            header.setValue("xyz", forHTTPHeaderField: "Idempotency-Key")
            try await status(header, 403)
            var modified = try session.request("POST", "computer/stop")
            modified.httpBody = Data("{}".utf8)
            try await status(modified, 403)
            try await status(session.request("GET", "mac/files"), 403)
            try await status(session.request("GET", "api/v1/music/info"), 403)
            try await status(session.request("POST", "computer/stop"), 409)
            let revoked = try session.request("GET", "computer/state")
            try await session.disconnect()
            try await status(revoked, 401)
            XCTAssertTrue(model.appAPI.connected.isEmpty)
        }
    }

    func testAppConversationIsBoundedAndIsolatedByConnection() async throws {
        try await local { model, file, _ in
            model.appAPI.consent = { _ in true }
            var clients: [AmsiPhone] = []
            model.appAPI.configure = { app, _ in
                clients.append(app)
                app.work = { text, _, _ in "Answer to " + text }
            }
            let one = try await AmsiAppClient(name: "One", scope: .computer, descriptor: file).connect()
            let two = try await AmsiAppClient(name: "Two", scope: .workspace, descriptor: file).connect()
            let shared = UUID()
            @MainActor func finish() async throws {
                for _ in 0..<100 where AmsiTaskServer.busy { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertFalse(AmsiTaskServer.busy)
            }
            for index in 1...8 {
                try await one.start("turn \(index)", conversation: shared)
                try await finish()
            }
            XCTAssertEqual(clients[0].dialogue?.messages.count, 12)
            XCTAssertEqual(clients[0].dialogue?.exchanges.first?.user, "turn 3")
            try await two.start("private", conversation: shared)
            try await finish()
            XCTAssertEqual(clients[1].dialogue?.exchanges.count, 1)
            XCTAssertEqual(clients[0].dialogue?.exchanges.last?.answer, "Answer to turn 8")
            let invalid = Data(#"{"text":"do nothing","conversation":"invalid"}"#.utf8)
            try await status(one.request("POST", "computer/task", body: invalid), 400)
            XCTAssertEqual(clients[0].dialogue?.exchanges.count, 6)
            try await one.start("next", conversation: UUID())
            try await finish()
            XCTAssertEqual(clients[0].dialogue?.exchanges.count, 1)
            try await one.start("one-off")
            try await finish()
            XCTAssertNil(clients[0].dialogue)
            try await two.disconnect()
            XCTAssertNil(clients[1].dialogue)
        }
    }

    func testAppConversationPrunesLongExchangesInPairs() {
        var dialogue = AmsiPhone.Dialogue(id: UUID())
        dialogue.record(String(repeating: "A", count: 4_000), answer: String(repeating: "B", count: 6_000))
        XCTAssertEqual(dialogue.exchanges.first?.answer.count, 2_000)
        dialogue.record(String(repeating: "C", count: 4_000), answer: "D")
        XCTAssertEqual(dialogue.messages.count, 2)
        XCTAssertEqual(dialogue.exchanges.first?.answer, "D")
    }

    func testSeparateClientsAndExplicitSignedReviewOverHTTP() async throws {
        try await local { model, file, _ in
            model.appAPI.consent = { _ in true }
            var expectedPhoto = Data([0xFF, 0xD8, 0xFF])
            expectedPhoto.append(Data(repeating: 3, count: 170_000))
            model.appAPI.configure = { app, _ in
                app.work = { text, photo, confirm in
                    XCTAssertEqual(text, "fixture")
                    XCTAssertEqual(photo, expectedPhoto)
                    return await confirm("Send this test?") ? "confirmed" : "denied"
                }
            }
            let first = try await AmsiAppClient(name: "One", scope: .computer, descriptor: file).connect()
            let other = try await AmsiAppClient(name: "Two", scope: .workspace, descriptor: file).connect()
            _ = try await first.send("POST", "computer/photo", body: expectedPhoto, type: "image/jpeg")
            try await first.start("fixture")
            var state = try await first.state()
            for _ in 0..<100 where state.question == nil {
                try await Task.sleep(for: .milliseconds(10))
                state = try await first.state()
            }
            let question = try XCTUnwrap(state.question)
            XCTAssertEqual(question.text, "Send this test?")
            let separate = try await other.state()
            XCTAssertFalse(separate.busy)
            XCTAssertNil(separate.question)
            try await status(other.request("POST", "computer/stop"), 409)
            try await status(other.request("POST", "computer/task", body: Data(#"{"text":"other"}"#.utf8)), 409)
            let fake = try JSONSerialization.data(withJSONObject: ["id": question.id, "shown": "wrong", "ok": true])
            try await status(first.request("POST", "computer/answer", body: fake), 409)
            try await status(first.request("POST", "computer/steer", body: Data(#"{"text":"skip"}"#.utf8)), 409)
            try await first.answer(question, allow: true)
            for _ in 0..<100 where state.busy {
                try await Task.sleep(for: .milliseconds(10))
                state = try await first.state()
            }
            XCTAssertFalse(state.busy)
            XCTAssertEqual(state.answer, "confirmed")
            let otherDone = try await other.state()
            XCTAssertTrue(otherDone.answer.isEmpty)
            do { try await first.answer(question, allow: true); XCTFail("Repeated decision accepted") }
            catch let failure as AmsiAppClient.Failure { XCTAssertEqual(failure.status, 409) }
            try await first.disconnect()
            try await other.disconnect()
        }
    }

    func testPauseSteerStopAndRevokeWithoutApproval() async throws {
        try await local { model, file, _ in
            model.appAPI.consent = { _ in true }
            model.appAPI.configure = { app, _ in
                app.work = { _, _, _ in try await Task.sleep(for: .seconds(15)); return "unexpected" }
            }
            let session = try await AmsiAppClient(name: "Controller", scope: .computer, descriptor: file).connect()
            try await session.start("fixture")
            _ = try await session.send("POST", "computer/pause")
            _ = ComputerChatTurn(vision: false, model: "ordinary-chat", isCurrent: { true })
            let paused = try await session.state()
            XCTAssertTrue(paused.paused)
            _ = try await session.send("POST", "computer/steer", body: Data(#"{"text":"change direction"}"#.utf8))
            _ = try await session.send("POST", "computer/resume")
            _ = try await session.send("POST", "computer/stop")
            for _ in 0..<100 where AmsiTaskServer.busy { try await Task.sleep(for: .milliseconds(10)) }
            let stopped = try await session.state()
            XCTAssertFalse(stopped.busy)
            XCTAssertFalse(stopped.error.isEmpty)
            try await session.start("again")
            model.appAPI.disconnect(try XCTUnwrap(model.appAPI.connected.first?.id))
            for _ in 0..<100 where AmsiTaskServer.busy { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(AmsiTaskServer.busy)
            try await status(session.request("GET", "computer/state"), 401)
        }
    }

    func testSignedVoiceWithInstalledMLXModels() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let hub = home.appendingPathComponent(".cache/huggingface/hub")
        guard let python = try? Nativ.distributionURL().appendingPathComponent("python/bin/python3"),
              FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: hub.appendingPathComponent("models--gradium--phonon-40m-nl/refs/main").path),
              FileManager.default.fileExists(atPath: hub.appendingPathComponent("nativ-translation/abliter8-ai--lfm3-2b-omni-abliter8-mlx").path)
        else { throw XCTSkip("Requires the packaged runtime and both voice models locally") }
        try await local { model, file, _ in
            let root = file.deletingPathExtension(), portFile = root.appendingPathComponent("port")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let key = UUID().uuidString
            let server = Process()
            server.executableURL = python
            server.environment = ProcessInfo.processInfo.environment.merging([
                "NATIV_APP_DESCRIPTOR": file.path, "NATIV_PEER_SESSION": AmsiNetwork.shared.session,
                "NATIV_GENERATION_API_KEY": key, "MLX_VLM_SERVER_API_KEY": key,
                "NATIV_GENERATION_ROOT": root.appendingPathComponent("library").path,
                "NATIV_COMPUTE_LEASE_PATH": root.appendingPathComponent("compute.lock").path,
                "MLX_PLATFORM_ANALYTICS_DB_PATH": root.appendingPathComponent("analytics.db").path,
                "HF_HUB_CACHE": hub.path, "HF_HUB_OFFLINE": "1", "PYTHONDONTWRITEBYTECODE": "1"
            ]) { _, new in new }
            server.arguments = ["-I", "-B", "-c", """
            import runpy, socket, sys
            from pathlib import Path
            with socket.socket() as sock:
                sock.bind(("127.0.0.1", 0))
                port = str(sock.getsockname()[1])
            Path(sys.argv[1]).write_text(port)
            sys.argv = ["nativ_server", "--host", "127.0.0.1", "--port", port, "--max-tokens", "2048"]
            runpy.run_module("nativ_server", run_name="__main__")
            """, portFile.path]
            try server.run()
            defer { if server.isRunning { server.terminate() } }
            for _ in 0..<200 where server.isRunning && !FileManager.default.fileExists(atPath: portFile.path) {
                try await Task.sleep(for: .milliseconds(50))
            }
            let port = try XCTUnwrap(UInt16(String(contentsOf: portFile, encoding: .utf8)))
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
            var health = URLRequest(url: url.appendingPathComponent("health"))
            health.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            for _ in 0..<200 where server.isRunning {
                if let (_, reply) = try? await URLSession.shared.data(for: health),
                   (reply as? HTTPURLResponse)?.statusCode == 200 { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            model.appAPI.consent = { $0.scope == .models }
            model.appAPI.configure = { app, _ in app.voiceConnection = GenerationConnection(baseURL: url, apiKey: key) }
            let owner = try await AmsiAppClient(name: "Voice", scope: .models, server: url, apiKey: key).connect()
            let other = try await AmsiAppClient(name: "Other", scope: .models, server: url, apiKey: key).connect()
            let audio = try await owner.speakStream("Vandaag is het mooi weer.")
            var bytes = Data()
            for try await byte in audio { bytes.append(byte) }
            XCTAssertGreaterThan(bytes.count, 8000)
            XCTAssertTrue(bytes.count.isMultiple(of: 2))
            XCTAssertFalse(bytes.starts(with: Data("RIFF".utf8)))
            let alias = try await owner.send("POST", "api/v1/audio/speech", body: Data(#"{"input":"Goedemorgen.","stream":true}"#.utf8))
            XCTAssertGreaterThan(alias.count, 1000)
            let stream = try await owner.realtime()
            defer { stream.task.cancel() }
            let timeout = Task {
                try await Task.sleep(for: .seconds(45))
                stream.task.cancel()
            }
            defer { timeout.cancel() }
            var lines = stream.lines.makeAsyncIterator()
            let first = try await lines.next()
            let info = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((first ?? "").utf8)) as? [String: Any])
            XCTAssertEqual(info["type"] as? String, "session.created")
            let session = try XCTUnwrap(info["session"] as? [String: Any])
            let id = try XCTUnwrap(session["id"] as? String)
            XCTAssertEqual(session["model"] as? String, "abliter8-ai/lfm3-2b-omni-abliter8-mlx")
            XCTAssertEqual(session["model_running"] as? Bool, false)
            let host = try XCTUnwrap(session["host"] as? [String: Any])
            XCTAssertEqual(host["route"] as? String, "local")
            model.appAPI.consent = nil
            var prompt: AmsiPairingPanel?
            model.appAPI.present = { prompt = $0 }
            let incoming = Task { try await AmsiAppClient(name: "New App", scope: .models, server: url, apiKey: key).connect() }
            defer { incoming.cancel() }
            for _ in 0..<100 where prompt == nil { try await Task.sleep(for: .milliseconds(20)) }
            let pending = try XCTUnwrap(prompt)
            let close = try JSONEncoder().encode(["session_id": id, "type": "session.close"])
            try await status(other.request("POST", "realtime/events", body: close), 404)
            let item = #"{"type":"conversation.item.create","item":{"type":"message","role":"user","content":[{"type":"input_text","text":"Zeg hallo."}]}}"#
            try await owner.event(Data(item.utf8), sessionID: id)
            try await owner.event(Data(#"{"type":"response.create"}"#.utf8), sessionID: id)
            incoming.cancel()
            _ = await incoming.result
            for _ in 0..<150 where pending.window.delegate != nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(pending.window.delegate, "The proxy must dismiss a cancelled app's pairing request")
            XCTAssertEqual(model.appAPI.connected.count, 2)
            var running = false, spoken = false
            while let line = try await lines.next() {
                let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                switch event["type"] as? String {
                case "response.model_running":
                    running = true
                    XCTAssertEqual((event["host"] as? [String: Any])?["identifier"] as? String, host["identifier"] as? String)
                case "response.output_audio.delta":
                    spoken = true
                    XCTAssertTrue(running)
                case "response.done":
                    try await owner.event(close, sessionID: id)
                default: break
                }
            }
            XCTAssertTrue(spoken)
            try await owner.disconnect()
            try await other.disconnect()
        }
    }

    func testEmbeddedFastAPIAndNativeListenerTogether() async throws {
        guard let python = try? Nativ.distributionURL().appendingPathComponent("python/bin/python3"),
              FileManager.default.isExecutableFile(atPath: python.path) else { throw XCTSkip("Requires the packaged Python runtime") }
        try await local { model, file, _ in
            let portFile = file.appendingPathExtension("port")
            model.appAPI.consent = { $0.scope == .computer }
            model.appAPI.configure = { app, _ in
                app.work = { text, _, _ in "received " + text }
            }
            let server = Process()
            server.executableURL = python
            server.arguments = ["-I", "-B", "-c", """
            import os, socket, sys, uvicorn
            from pathlib import Path
            from fastapi import FastAPI
            from nativ_generation import apps
            os.environ["NATIV_APP_DESCRIPTOR"] = sys.argv[1]
            os.environ["MLX_VLM_SERVER_API_KEY"] = "test-api"
            app = FastAPI()
            apps.install(app)
            sock = socket.socket()
            sock.bind(("127.0.0.1", 0))
            sock.listen(16)
            Path(sys.argv[2]).write_text(str(sock.getsockname()[1]))
            uvicorn.Server(uvicorn.Config(app, log_level="error")).run(sockets=[sock])
            """, file.path, portFile.path]
            try server.run()
            defer {
                if server.isRunning { server.terminate() }
                try? FileManager.default.removeItem(at: portFile)
            }
            for _ in 0..<600 where server.isRunning && !FileManager.default.fileExists(atPath: portFile.path) {
                try await Task.sleep(for: .milliseconds(50))
            }
            let port = try XCTUnwrap(UInt16(String(contentsOf: portFile, encoding: .utf8)))
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
            let client = try AmsiAppClient(name: "Via HTTP", scope: .computer, server: url, apiKey: "test-api")
            let session = try await client.connect()
            try await session.start("fixture")
            var state = try await session.state()
            for _ in 0..<20 where state.busy { state = try await session.state() }
            XCTAssertEqual(state.answer, "received fixture")
            let signed = try session.request("GET", "computer/state?from=a%20b", headers: ["Idempotency-Key": "abc"])
            try await status(signed, 200)
            try await status(signed, 403)
            try await session.disconnect()
            XCTAssertTrue(model.appAPI.connected.isEmpty)
        }
    }
}
