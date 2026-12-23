import Foundation
import NativServerKit
import Network

// The Mac's status for the phone app, under `/mac/status…`.
//
// Reading takes the kept key. One thing acts, signed by the phone: Repair of a music or video runtime, the same
// call as the Repair button of the Mac's own Create pages. Nothing here restarts, unloads or sets anything.

/// The memory figures of the server's own status route, which the Developer page shows.
private struct AmsiPhoneMemory: Decodable { let memory: AmsiMemory }

extension AmsiPhone {
    /// The runtimes of one kind (music or video) that this Mac holds, is setting up, or whose model its owner
    /// switched on: from the three lists the Mac's own setup page reads. The server's list holds every model it
    /// knows; the ones the owner never chose stay off the phone.
    static func runtimeRows(_ client: NativGenerationClient) async -> [[String: Any]] {
        guard let profiles = try? await client.models(),
              let items = (try? await client.runtimes())?["items"]?.arrayValue?.compactMap(\.objectValue) else { return [] }
        let chosen = (try? await client.configuration())?["profiles"]?.objectValue ?? [:]
        return profiles.compactMap { profile -> [String: Any]? in
            guard profile.deployment == "local", let runtime = profile.runtime,
                  let item = items.first(where: { $0["profile_id"]?.stringValue == profile.id }) else { return nil }
            let status = item["status"]?.stringValue
            let installed = status == "ready"
            // An installed runtime keeps the word "ready" during a Repair: then only its stage says that one runs.
            let working = status == "installing" || (installed && !["installed", "stopped"].contains(item["stage"]?.stringValue ?? "stopped"))
            guard installed || working || chosen[profile.id]?.objectValue?["enabled"]?.boolValue == true else { return nil }
            let state: String
            if !installed {
                state = "missing"
            } else if profile.readiness == "ready" {
                state = "ready"
            } else if profile.unavailableReason == "Repair this runtime: it holds worker code from another Nativ build." {
                // The server's only sign of a runtime left by an older build is this reason; `StudioCreativeQualification` reads it the same way.
                state = "outdated"
            } else {
                state = "unavailable"
            }
            var row: [String: Any] = ["kind": client.modality.rawValue, "profile": profile.id, "runtime": runtime,
                                      "name": profile.localizedName, "state": state, "working": working,
                                      "bytes": item["required_model_bytes"]?.integerValue ?? 0]
            if working, let part = item["progress"]?.numberValue { row["progress"] = part }
            let failure = item["error"]?.objectValue?["message"]?.stringValue?.uiLocalized
            if let note = failure ?? (state == "ready" ? nil : profile.localizedUnavailableReason) { row["note"] = note }
            return row
        }
    }

    /// The last answer of the status page, for two seconds.
    private static var statusKept: (at: Date, answer: [String: Any])?

    func status(_ request: AmsiTaskServer.Request, _ parts: [String], device: String?, on connection: NWConnection) async {
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        let unready = { [self] in
            send(["ok": false, "error": String(localized: "Amsi Lab is not ready yet.")], "503 Service Unavailable", on: connection)
        }
        guard let model else { return unready() }
        // Nil while the model server is off: then there is nothing to ask it and nothing to repair.
        let server = model.isRunning ? model.generationConnection() : nil
        switch (request.method, parts.count) {
        case ("GET", 2):
            // One answer asks the model server nine things: a page that polls, or two devices, share it for two seconds.
            if let kept = Self.statusKept, Date().timeIntervalSince(kept.at) < 2 { return send(kept.answer, on: connection) }
            var answer: [String: Any] = [
                "ok": true,
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                "revision": Bundle.main.object(forInfoDictionaryKey: "NativForkRevision") as? String ?? "",
                "server": model.isRunning,
                "model": model.isRunning ? model.metrics?.server.loadedModel ?? "" : "",
                "chosen": model.settings.normalized().languageModelID ?? "",
            ]
            if let part = model.modelLoadingProgress { answer["loading"] = part }
            var busy: [String] = []
            // The server's own count also holds requests that no window of the app made: other programs, and the phone.
            if shared?.inferenceActivity.hasActiveOperations == true || turning || (model.metrics?.summary.inFlight ?? 0) > 0 {
                busy.append("chat")
            }
            if AmsiTaskServer.busy { busy.append("amsi") }
            if library?.working().isEmpty == false { busy.append("recording") }
            var runtimes: [[String: Any]] = []
            if let server {
                if let now: AmsiPhoneMemory = try? await AmsiNetwork.shared.request("network", connection: server, timeout: 5) {
                    // "Available for new tasks", "reserved" and "MLX limit", as the Developer page names them.
                    answer["memory"] = ["available": now.memory.capacityBytes ?? 0, "reserved": now.memory.reservedBytes ?? 0,
                                        "limit": now.memory.budgetBytes ?? 0]
                }
                for kind in GenerationModality.allCases {
                    let client = NativGenerationClient(modality: kind, connection: server)
                    if ((try? await client.serverState())?["active_count"]?.integerValue ?? 0) > 0 { busy.append(kind.rawValue) }
                    runtimes += await Self.runtimeRows(client)
                }
            }
            answer["busy"] = busy
            answer["runtimes"] = runtimes
            Self.statusKept = (Date(), answer)
            send(answer, on: connection)
        case ("POST", 3) where parts[2] == "repair":
            guard let server else { return unready() }
            guard let kind = (Self.field("kind", request) as? String).flatMap(GenerationModality.init(rawValue:)),
                  let wanted = Self.field("profile", request) as? String else { return missing() }
            let client = NativGenerationClient(modality: kind, connection: server)
            // The phone only names the model. Its runtime comes from this Mac's own list, and only a model that
            // the phone's page shows is repaired.
            guard let row = await Self.runtimeRows(client).first(where: { $0["profile"] as? String == wanted }), let runtime = row["runtime"] as? String else {
                return missing()
            }
            // For the server, Repair of a runtime that is not there is a download of gigabytes: that is begun on the Mac.
            guard row["state"] as? String != "missing" else {
                return send(["ok": false, "error": String(localized: "This model is not on the Mac. Install it there.")], "409 Conflict", on: connection)
            }
            Self.statusKept = nil
            do {
                // The server takes a change only from a client that names its media library, as the Mac's own pages do.
                let store = try await client.info().storeID
                guard let device, appKeys.device(request.key) == device, hands[device]?.known == true else {
                    return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection)
                }
                try await NativGenerationClient(modality: kind, connection: server.bound(to: store))
                    .runtimeAction(id: runtime, action: "repair", profileID: wanted)
                send(["ok": true], on: connection)
            } catch {
                send(["ok": false, "error": error.localizedDescription.uiLocalized], "409 Conflict", on: connection)
            }
        default:
            missing()
        }
    }
}
