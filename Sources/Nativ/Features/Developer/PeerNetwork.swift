import CryptoKit
import Foundation
import NativServerKit
import Observation

struct AmsiMemory: Decodable, Equatable {
    let physicalBytes, availableBytes, budgetBytes, reservedBytes, capacityBytes: Int64?
    let activeCount, idleSeconds: Int?
    let pressure: String
}

struct AmsiCatalog: Decodable, Equatable {
    struct Model: Decodable, Equatable {
        let id: String
        let capabilities: [String]
    }
    let models: [Model]
    let memory: AmsiMemory
    let media: [String]
    let version: String
}

struct AmsiDevice: Identifiable, Decodable, Equatable {
    let id, name: String
    let online: Bool
    let ips: [String]
    let catalog: AmsiCatalog?
}

struct AmsiPlacement: Decodable, Equatable {
    struct Rank: Identifiable, Decodable, Equatable {
        var id: Int { rank }
        let rank, startLayer, endLayer: Int
        let node: String?
        let estimatedBytes: Int64
        let fileBytes: Int64?
    }
    let mode, repo: String
    let device, revision, reason, code: String?
    let ranks: [Rank]
    let downloadBytes: Int64?
}

extension NativModel {
    func refreshPeerModels() {
        AmsiNetwork.shared.refresh(self)
    }
}

/// Secrets stay in a per-device Keychain entry. The app talks only to its own server over loopback.
@MainActor @Observable
final class AmsiNetwork {
    static let shared = AmsiNetwork()
    let session = UUID().uuidString + UUID().uuidString

    private struct Status: Decodable {
        let devices: [AmsiDevice]
        let memory: AmsiMemory
        let issue: String?
        let listening: Bool
    }

    private struct Configuration: Encodable {
        struct Model: Encodable {
            let id, path: String
            let bytes: Int64?
            let capabilities: [String]
        }
        let enabled: Bool
        let sequence: Int
        let target: String
        let keys, grants: [String: String]
        let models: [Model]
    }

    private struct Preview: Encodable {
        let model: String
        let manual: Bool
    }

    private struct Failure: Decodable {
        struct Reason: Decodable { let message: String }
        let error: Reason
    }

    private(set) var devices = [AmsiDevice]()
    private(set) var memory: AmsiMemory?
    private(set) var issue: String?
    private(set) var listening = false
    private(set) var enabled = UserDefaults.standard.bool(forKey: "amsi.sharing")
    private(set) var paired = UserDefaults.standard.dictionary(forKey: "amsi.devices") as? [String: String] ?? [:]
    private(set) var grants = UserDefaults.standard.dictionary(forKey: "amsi.grants") as? [String: String] ?? [:]
    private(set) var target = UserDefaults.standard.string(forKey: "amsi.target") ?? "auto"
    private(set) var generation = 0

    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var current: GenerationConnection?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastFetch = Date.distantPast
    @ObservationIgnored private var lastInventory = Date.distantPast
    @ObservationIgnored private let client: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    func setEnabled(_ newValue: Bool, on model: NativModel) {
        enabled = newValue
        UserDefaults.standard.set(newValue, forKey: "amsi.sharing")
        if !enabled {
            devices = []
            LocalModelLibrary.setPeerModels([])
        }
        refresh(model, configure: true)
    }

    func select(_ value: String, on model: NativModel) {
        target = value
        UserDefaults.standard.set(value, forKey: "amsi.target")
        refresh(model, configure: true)
    }

    func allow(_ placement: AmsiPlacement, on model: NativModel) {
        guard let revision = placement.revision, placement.mode == "split" else { return }
        grants[placement.repo] = revision
        UserDefaults.standard.set(grants, forKey: "amsi.grants")
        refresh(model, configure: true)
    }

    func forget(_ repo: String, on model: NativModel) {
        grants[repo] = nil
        UserDefaults.standard.set(grants, forKey: "amsi.grants")
        refresh(model, configure: true)
    }

    private func key(_ id: String) -> ServerAPIKeychain {
        ServerAPIKeychain(service: NativBuildIdentity.identifier("mlx-pairing"), account: id)
    }

    func pair(_ device: AmsiDevice, on model: NativModel) {
        do {
            try key(device.id).save(Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString())
            paired[device.id] = device.name
            UserDefaults.standard.set(paired, forKey: "amsi.devices")
            refresh(model, configure: true)
        } catch { issue = error.localizedDescription }
    }

    func remove(_ id: String, on model: NativModel) {
        paired[id] = nil
        UserDefaults.standard.set(paired, forKey: "amsi.devices")
        if target == id { select("auto", on: model) }
        do { try key(id).save(nil) } catch { issue = error.localizedDescription }
        refresh(model, configure: true)
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        current = nil
        devices = []
        memory = nil
        listening = false
        lastInventory = .distantPast
        lastFetch = .distantPast
        LocalModelLibrary.setPeerModels([])
    }

    func refresh(_ model: NativModel, configure: Bool = false, visible: Bool = false) {
        guard let connection = model.generationConnection() else { return }
        let initial = current != connection
        if initial { stop() }
        guard configure || initial || ((enabled || visible) && refreshTask == nil && Date().timeIntervalSince(lastFetch) > 5) else { return }
        current = connection
        lastFetch = Date()
        refreshTask?.cancel()
        let paths = model.clientSettings.localModelSearchPaths
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { refreshTask = nil } }
            do {
                let snapshot: Status
                if configure || initial || Date().timeIntervalSince(lastInventory) > 60 {
                    let local = enabled ? (try? await LocalModelDiscovery.scan(searchPaths: paths)) ?? [] : []
                    try Task.checkCancellation()
                    let records = local.compactMap { model -> Configuration.Model? in
                        guard let path = model.snapshotURL?.path else { return nil }
                        return .init(id: model.repoID, path: path, bytes: model.sizeBytes,
                                     capabilities: model.capabilities.map(\.rawValue).sorted())
                    }
                    var keys = [String: String]()
                    if enabled {
                        for id in paired.keys { keys[id] = try key(id).load() }
                    }
                    sequence += 1
                    let data = Configuration(enabled: enabled, sequence: sequence, target: enabled ? target : "auto", keys: keys,
                                             grants: enabled ? grants : [:], models: records)
                    snapshot = try await request("configure", body: JSONEncoder().encode(data))
                    lastInventory = Date()
                } else {
                    snapshot = try await request("network")
                }
                try Task.checkCancellation()
                let changed = devices != snapshot.devices || configure || initial
                devices = snapshot.devices
                memory = snapshot.memory
                listening = snapshot.listening
                switch snapshot.issue {
                case "tailscale": issue = String(localized: "Open Tailscale and connect this Mac.")
                case "bind": issue = String(localized: "A Tailscale address could not listen on port 32490.")
                default: issue = nil
                }
                if changed {
                    generation += 1
                    var remote = devices.flatMap { $0.catalog?.models ?? [] }.map {
                        LocalModel.peer(repoID: $0.id, capabilities: Set($0.capabilities.compactMap(LocalModelCapability.init(rawValue:))))
                    }
                    if enabled {
                        remote += grants.keys.map { LocalModel.peer(repoID: $0, capabilities: [.text]) }
                    }
                    LocalModelLibrary.setPeerModels(remote)
                }
            } catch {
                if !Task.isCancelled {
                    issue = error.localizedDescription
                    devices = []
                    LocalModelLibrary.setPeerModels([])
                    lastInventory = .distantPast
                }
            }
        }
    }

    func preview(_ modelID: String, manual: Bool = false) async throws -> AmsiPlacement {
        try await request("preview", body: JSONEncoder().encode(Preview(model: modelID, manual: manual)))
    }

    func unload() async {
        struct Reply: Decodable { let unloaded: Bool }
        do { let _: Reply = try await request("unload-idle", body: Data("{}".utf8)) }
        catch { issue = error.localizedDescription }
    }

    private func request<T: Decodable>(_ path: String, body: Data? = nil) async throws -> T {
        guard let current, ["localhost", "127.0.0.1", "::1"].contains(current.baseURL.host(percentEncoded: false)) else {
            throw URLError(.cannotConnectToHost)
        }
        var request = URLRequest(url: current.baseURL.appendingPathComponent("v1/amsi/" + path), timeoutInterval: 45)
        request.setValue(session, forHTTPHeaderField: "X-Amsi-Control")
        request.setValue("Bearer " + current.apiKey, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await client.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            if let error = try? JSONDecoder().decode(Failure.self, from: data) {
                throw NSError(domain: "Amsi", code: 1, userInfo: [NSLocalizedDescriptionKey: error.error.message.uiLocalized])
            }
            throw URLError(.badServerResponse)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }
}
