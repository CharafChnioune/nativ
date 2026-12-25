import Foundation
import NativServerKit
import Network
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
        let bytes: Int64?
        let resident: Bool?
        var contextSize: Int?
        var reasoningEfforts: [String]?
        var supportsThinkingToggle: Bool?
        var defaults: ModelCardDefaults?
        var defaultsWithoutThinking: ModelCardDefaults?

        var peerModel: LocalModel {
            var model = LocalModel.peer(
                repoID: id, capabilities: Set(capabilities.compactMap(LocalModelCapability.init(rawValue:))),
                contextSize: contextSize, reasoningEfforts: reasoningEfforts ?? [],
                supportsThinkingToggle: supportsThinkingToggle
            )
            model.peerDefaults = defaults?.validated
            model.peerDefaultsWithoutThinking = defaultsWithoutThinking?.validated
            return model
        }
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

/// A pairing launch accepts a stable Tailscale device ID and a literal tailnet address.
struct AmsiPairLaunch: Equatable {
    enum Failure: String, Error {
        case arguments = "invalid-arguments", ambiguous = "ambiguous-peer", mismatch = "identity-address-mismatch"
        case otherPeers = "other-saved-peers", discovery = "peer-not-online", server = "server-unavailable"
        case timeout = "catalog-timeout", revoked = "pairing-revoked"
    }

    let id: String
    let ip: String
    var renew = false

    static func parse(_ args: [String]) throws -> Self? {
        guard let index = args.firstIndex(where: { $0 == "--amsi-pair" || $0 == "--amsi-renew-pair" }) else { return nil }
        let prefix = args[..<index].drop(while: { $0.hasPrefix("-psn_") })
        let verifiedUpdate = prefix.count == 2 && prefix.first == "--amsi-verify-update"
            && prefix.last?.count == 40 && prefix.last?.allSatisfy({ "0123456789abcdef".contains($0) }) == true
        guard args.count == index + 3, prefix.isEmpty || verifiedUpdate else { throw Failure.arguments }
        let id = args[index + 1], ip = args[index + 2]
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        guard (1...128).contains(id.utf8.count), id.unicodeScalars.allSatisfy(allowed.contains),
              bytes(ip) != nil else { throw Failure.arguments }
        return Self(id: id, ip: ip, renew: args[index] == "--amsi-renew-pair")
    }

    private static func bytes(_ ip: String) -> Data? {
        let literals = CharacterSet(charactersIn: "0123456789abcdefABCDEF.:")
        guard (2...45).contains(ip.utf8.count), ip.unicodeScalars.allSatisfy(literals.contains) else { return nil }
        if let address = IPv4Address(ip) {
            let bytes = address.rawValue
            return bytes[0] == 100 && (64...127).contains(bytes[1]) ? bytes : nil
        }
        if let address = IPv6Address(ip) {
            let bytes = address.rawValue
            return bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) ? bytes : nil
        }
        return nil
    }

    func onlineDevice(in devices: [AmsiDevice]) throws -> AmsiDevice? {
        guard let expected = Self.bytes(ip) else { throw Failure.arguments }
        let byID = devices.filter { $0.id == id }
        let byIP = devices.filter { device in device.ips.contains { Self.bytes($0) == expected } }
        guard byID.count <= 1, byIP.count <= 1 else { throw Failure.ambiguous }
        if byID.isEmpty && byIP.isEmpty { return nil }
        guard let device = byID.first, byIP.first?.id == id else { throw Failure.mismatch }
        return device.online ? device : nil
    }

    func connected(in devices: [AmsiDevice], listening: Bool) throws -> Bool {
        guard listening else { return false }
        return try onlineDevice(in: devices)?.catalog != nil
    }

    func checkSharing(enabled: Bool, pairedIDs: Set<String>) throws {
        if renew && (!enabled || pairedIDs != [id]) { throw Failure.otherPeers }
        if !enabled && !pairedIDs.subtracting([id]).isEmpty { throw Failure.otherPeers }
    }

    static func report(_ state: String) {
        FileHandle.standardOutput.write(Data(("AMSI_PAIR " + state + "\n").utf8))
    }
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

/// Only the approved Tailscale IDs and display names persist. The embedded server owns
/// the ephemeral X25519 keys and exchanges public keys with the other Macs.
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

    struct Configuration: Encodable {
        struct OfflineChat: Encodable, Equatable {
            let selected, path: String
        }
        struct Model: Encodable, Equatable {
            let id, path: String
            let bytes: Int64?
            let capabilities: [String]
            var contextSize: Int?
            var reasoningEfforts: [String]?
            var supportsThinkingToggle: Bool?
            var defaults: ModelCardDefaults?
            var defaultsWithoutThinking: ModelCardDefaults?

            static func record(for model: LocalModel, allowNetwork: Bool = false) async -> Self? {
                guard let path = model.snapshotURL?.path else { return nil }
                var record = Self(
                    id: model.repoID, path: path, bytes: model.sizeBytes,
                    capabilities: model.capabilities.map(\.rawValue).sorted(), contextSize: model.contextSize,
                    reasoningEfforts: model.reasoningEfforts, supportsThinkingToggle: model.supportsThinkingToggle
                )
                // Use the installed revision. A peer may be offline or only know an external model's alias.
                guard model.isEligibleForLanguageModelPicker else { return record }
                func sampling(_ thinking: Bool) async -> ModelCardDefaults {
                    if !allowNetwork, let cached = await ModelCardDefaults.cached(
                        modelID: model.repoID, snapshot: model.snapshotURL, thinking: thinking
                    ) { return cached }
                    return await ModelCardDefaults.load(
                        modelID: model.repoID, snapshot: model.snapshotURL, thinking: thinking, allowNetwork: allowNetwork
                    )
                }
                record.defaults = await sampling(true)
                record.defaultsWithoutThinking = await sampling(false)
                return record
            }
        }
        let enabled: Bool
        let sequence: Int
        let target: String
        let paired: [String]
        let grants: [String: String]
        let models: [Model]
        let offlineChat: OfflineChat?

        init(enabled: Bool, sequence: Int, target: String = "auto", paired: [String: String] = [:],
             grants: [String: String] = [:], models: [Model] = [], offlineChat: OfflineChat? = nil) {
            self.enabled = enabled
            self.sequence = sequence
            self.target = enabled ? target : "auto"
            self.paired = enabled ? paired.keys.sorted() : []
            self.grants = enabled ? grants : [:]
            self.models = enabled ? models : []
            self.offlineChat = enabled && target.hasPrefix("prefer:") ? offlineChat : nil
        }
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
    private(set) var selection = UserDefaults.standard.string(forKey: "amsi.target") ?? "auto"
    private(set) var offlineModels: [LocalModel] = []
    private(set) var offlineChoice = UserDefaults.standard.string(forKey: "amsi.offlineChat") ?? ""
    private(set) var checkedDestination = false
    var preferredID: String? {
        guard enabled, selection.hasPrefix("prefer:") else { return nil }
        let id = String(selection.dropFirst("prefer:".count))
        return paired[id] == nil ? nil : id
    }

    var computeDevices: [AmsiDevice] {
        guard let preferredID else { return devices }
        return devices.filter { $0.id == preferredID && $0.catalog != nil }
    }

    var target: String {
        guard let preferredID else { return selection }
        return checkedDestination && computeDevices.isEmpty ? "local" : preferredID
    }

    static func offlineModel(_ models: [LocalModel], selected: String?, choice: String) -> LocalModel? {
        let chat = models.filter { $0.isEligibleForLanguageModelPicker && $0.source != .peer }
        return chat.first { $0.represents(selected) } ?? chat.first { $0.represents(choice) }
            ?? chat.min { ($0.sizeBytes ?? .max, $0.repoID) < ($1.sizeBytes ?? .max, $1.repoID) }
    }

    func effectiveSettings(_ settings: NativSettings) -> NativSettings {
        guard preferredID != nil, target == "local", settings.languageModelID != nil,
              let local = Self.offlineModel(offlineModels, selected: settings.languageModelID, choice: offlineChoice)
        else { return settings }
        var result = settings
        result.setModelID(local.repoID, for: .language)
        return result
    }

    func chooseOfflineChat(_ id: String, on model: NativModel) {
        offlineChoice = id
        UserDefaults.standard.set(id, forKey: "amsi.offlineChat")
        refresh(model, configure: true)
    }
    private(set) var generation = 0

    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var current: GenerationConnection?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var cardTask: Task<Void, Never>?
    @ObservationIgnored private var lastCardRefresh = Date.distantPast
    @ObservationIgnored private var lastFetch = Date.distantPast
    @ObservationIgnored private var lastInventory = Date.distantPast
    @ObservationIgnored private var renewingPair = false
    @ObservationIgnored private var pairingRevision = 0
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    @ObservationIgnored private let client: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    func setEnabled(_ newValue: Bool, on model: NativModel) {
        if enabled != newValue { pairingRevision += 1 }
        enabled = newValue
        UserDefaults.standard.set(newValue, forKey: "amsi.sharing")
        if !enabled {
            devices = []
            LocalModelLibrary.setPeerModels([])
        }
        refresh(model, configure: true)
    }

    func select(_ value: String, on model: NativModel) {
        selection = value
        checkedDestination = false
        UserDefaults.standard.set(value, forKey: "amsi.target")
        refresh(model, configure: true)
    }

    func allow(_ placement: AmsiPlacement, on model: NativModel) {
        guard let revision = placement.revision, placement.mode == "split" else { return }
        allow(repo: placement.repo, revision: revision, on: model)
    }

    func allow(repo: String, revision: String, on model: NativModel) {
        grants[repo] = revision
        UserDefaults.standard.set(grants, forKey: "amsi.grants")
        refresh(model, configure: true)
    }

    func forget(_ repo: String, on model: NativModel) {
        grants[repo] = nil
        UserDefaults.standard.set(grants, forKey: "amsi.grants")
        refresh(model, configure: true)
    }

    func pair(_ device: AmsiDevice, on model: NativModel) {
        guard enabled, let current = devices.first(where: { $0.id == device.id }) else { return }
        pairingRevision += 1
        remember(current)
        refresh(model, configure: true)
    }

    private func remember(_ device: AmsiDevice) {
        paired[device.id] = device.name
        UserDefaults.standard.set(paired, forKey: "amsi.devices")
    }

    func remove(_ id: String, on model: NativModel) {
        pairingRevision += 1
        UserDefaults.standard.removeObject(forKey: "amsi.command.image." + id)
        paired[id] = nil
        UserDefaults.standard.set(paired, forKey: "amsi.devices")
        if selection == id || selection == "prefer:" + id {
            select("auto", on: model)
        } else {
            refresh(model, configure: true)
        }
    }

    func stop() {
        pairingRevision += 1
        launchTask?.cancel()
        launchTask = nil
        renewingPair = false
        resetConnection()
    }

    private func resetConnection() {
        refreshTask?.cancel()
        refreshTask = nil
        resetCardRefresh()
        current = nil
        devices = []
        checkedDestination = false
        offlineModels = []
        memory = nil
        listening = false
        lastInventory = .distantPast
        lastFetch = .distantPast
        LocalModelLibrary.setPeerModels([])
    }

    private func resetCardRefresh() {
        cardTask?.cancel()
        cardTask = nil
        lastCardRefresh = .distantPast
    }

    /// Fetch missing public recommendations separately from pairing. The cache keeps both
    /// modes together. Re-publishing a result must never trigger another fetch on each heartbeat.
    private func refreshSharedDefaults(_ models: [LocalModel], records: [Configuration.Model]) {
        guard !models.isEmpty, cardTask == nil, Date().timeIntervalSince(lastCardRefresh) >= 60 else { return }
        lastCardRefresh = Date()
        cardTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.cardTask = nil } }
            for entry in models where entry.isEligibleForLanguageModelPicker {
                guard !Task.isCancelled else { return }
                let full = await Configuration.Model.record(for: entry, allowNetwork: true)
                guard !Task.isCancelled else { return }
                if full != records.first(where: { $0.id == entry.repoID }) {
                    self?.lastInventory = .distantPast
                }
            }
        }
    }

    func refresh(_ model: NativModel, configure: Bool = false, visible: Bool = false) {
        if !enabled || paired.isEmpty { resetCardRefresh() }
        guard !renewingPair, let connection = model.generationConnection() else { return }
        let initial = current != connection
        if initial { resetConnection() }
        guard configure || initial || ((enabled || visible)
            && refreshTask == nil && Date().timeIntervalSince(lastFetch) > 5) else { return }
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
                    let local = enabled && !paired.isEmpty
                        ? (try? await LocalModelDiscovery.scan(searchPaths: paths)) ?? [] : []
                    var records: [Configuration.Model] = []
                    for entry in local {
                        try Task.checkCancellation()
                        if let record = await Configuration.Model.record(for: entry) { records.append(record) }
                    }
                    try Task.checkCancellation()
                    sequence += 1
                    let chats = local.filter(\.isEligibleForLanguageModelPicker)
                    var fallback: Configuration.OfflineChat?
                    if preferredID != nil, let selected = model.settings.languageModelID,
                       let offline = Self.offlineModel(chats, selected: selected, choice: offlineChoice),
                       let path = offline.snapshotURL?.path {
                        fallback = .init(selected: selected, path: path)
                    }
                    let data = Configuration(enabled: enabled, sequence: sequence, target: selection,
                                             paired: paired, grants: grants, models: records, offlineChat: fallback)
                    snapshot = try await request("configure", body: JSONEncoder().encode(data))
                    try Task.checkCancellation()
                    offlineModels = chats
                    lastInventory = Date()
                    refreshSharedDefaults(local, records: records)
                } else {
                    snapshot = try await request("network")
                }
                try Task.checkCancellation()
                let changed = devices != snapshot.devices || configure || initial
                let wasOffline = preferredID != nil && target == "local"
                devices = snapshot.devices
                checkedDestination = true
                if wasOffline && target != "local" { model.unloadIdleModels() }
                memory = snapshot.memory
                listening = snapshot.listening
                switch snapshot.issue {
                case "tailscale": issue = String(localized: "Open Tailscale and connect this Mac.")
                case "bind": issue = String(localized: "A Tailscale address could not listen on port 32490.")
                default: issue = nil
                }
                if changed {
                    generation += 1
                    var remote = computeDevices.flatMap { $0.catalog?.models ?? [] }.map(\.peerModel)
                    if enabled && preferredID == nil {
                        remote += grants.keys.map { LocalModel.peer(repoID: $0, capabilities: [.text]) }
                    }
                    LocalModelLibrary.setPeerModels(remote, exclusive: preferredID != nil && target != "local")
                }
            } catch {
                if !Task.isCancelled {
                    listening = false
                    issue = error.localizedDescription
                    devices = []
                    LocalModelLibrary.setPeerModels([])
                    lastInventory = .distantPast
                }
            }
        }
    }

    /// Discovery with an empty device list does not open a gateway or persist a sharing preference.
    /// Only the exact validated peer is added to the paired-device list.
    func pairAtLaunch(_ launch: AmsiPairLaunch, on model: NativModel) {
        // A renewal starts with discovery only so the gateway drops any previous session.
        guard launchTask == nil else { return }
        renewingPair = launch.renew
        let revision = pairingRevision
        launchTask = Task { await runPairing(launch, revision: revision, on: model) }
    }

    private func runPairing(_ launch: AmsiPairLaunch, revision: Int, on model: NativModel) async {
        var discoveryOnly = false
        defer {
            if !Task.isCancelled {
                let restore = renewingPair || discoveryOnly
                renewingPair = false
                launchTask = nil
                if restore { refresh(model, configure: true) }
            }
        }
        do {
            try launch.checkSharing(enabled: enabled, pairedIDs: Set(paired.keys))
            let discoveryDeadline = ContinuousClock.now.advanced(by: .seconds(60))
            var device: AmsiDevice?
            var reachedServer = false
            while device == nil && ContinuousClock.now < discoveryDeadline {
                guard pairingRevision == revision else { throw AmsiPairLaunch.Failure.revoked }
                if let connection = model.generationConnection() {
                    let snapshot: Status?
                    if enabled && !launch.renew {
                        snapshot = try? await request("network", connection: connection, timeout: 5)
                    } else {
                        sequence += 1
                        let probe = Configuration(enabled: true, sequence: sequence)
                        discoveryOnly = true
                        snapshot = try? await request("configure", body: JSONEncoder().encode(probe), connection: connection, timeout: 5)
                    }
                    if let snapshot {
                        reachedServer = true
                        device = try launch.onlineDevice(in: snapshot.devices)
                    }
                }
                if device == nil { try await Task.sleep(for: .seconds(1)) }
            }
            guard let device else { throw reachedServer ? AmsiPairLaunch.Failure.discovery : .server }
            guard pairingRevision == revision else { throw AmsiPairLaunch.Failure.revoked }
            try launch.checkSharing(enabled: enabled, pairedIDs: Set(paired.keys))
            try Task.checkCancellation()
            remember(device)
            renewingPair = false
            if !enabled {
                setEnabled(true, on: model)
            } else {
                refresh(model, configure: true)
            }
            discoveryOnly = false
            AmsiPairLaunch.report("paired \(launch.id) \(launch.ip)")

            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            while ContinuousClock.now < deadline {
                guard enabled, paired[launch.id] != nil else { throw AmsiPairLaunch.Failure.revoked }
                if let connection = model.generationConnection(),
                   let status: Status = try? await request("network", connection: connection, timeout: 5),
                   try launch.connected(in: status.devices, listening: status.listening) {
                    guard enabled, paired[launch.id] != nil, !Task.isCancelled else {
                        throw AmsiPairLaunch.Failure.revoked
                    }
                    AmsiPairLaunch.report("connected \(launch.id) \(launch.ip)")
                    return
                }
                try await Task.sleep(for: .seconds(1))
            }
            throw AmsiPairLaunch.Failure.timeout
        } catch let failure as AmsiPairLaunch.Failure {
            AmsiPairLaunch.report("failed " + failure.rawValue)
        } catch {
            AmsiPairLaunch.report("failed cancelled")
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

    func request<T: Decodable>(_ path: String, body: Data? = nil, connection: GenerationConnection? = nil,
                               timeout: TimeInterval = 45) async throws -> T {
        guard let current = connection ?? current, ["localhost", "127.0.0.1", "::1"].contains(current.baseURL.host(percentEncoded: false)) else {
            throw URLError(.cannotConnectToHost)
        }
        var request = URLRequest(url: current.baseURL.appendingPathComponent("v1/amsi/" + path), timeoutInterval: timeout)
        request.setValue(session, forHTTPHeaderField: "X-Amsi-Control")
        request.setValue("Bearer " + current.apiKey, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        var (data, response) = try await client.data(for: request)
        // A cancelled Discover page can still be finishing a bounded metadata batch.
        if path == "discover-fit" {
            for _ in 0..<15 {
                guard (response as? HTTPURLResponse)?.statusCode == 429 else { break }
                try await Task.sleep(for: .seconds(1))
                (data, response) = try await client.data(for: request)
            }
        }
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
