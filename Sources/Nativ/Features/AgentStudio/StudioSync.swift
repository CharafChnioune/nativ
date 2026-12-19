import Foundation

/// Election is based on installed memory, not currently available memory. A busy
/// Pro, a dropped connection or a stale UI heartbeat must never promote the Air
/// to the owner of irreversible actions. The ID breaks ties on identical Macs.
struct StudioHostRank: Codable, Equatable, Comparable {
    let node: String
    let memory: UInt64

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.memory == rhs.memory ? lhs.node < rhs.node : lhs.memory < rhs.memory
    }
}

struct StudioRoles {
    let local: StudioHostRank
    let paired: Set<String>
    /// Keys are approved Tailscale IDs, values are the last known Studio installations.
    let known: [String: StudioHostRank]
    let online: Set<String>

    private var members: [String: StudioHostRank] { known.filter { paired.contains($0.key) } }

    var resolved: Bool {
        members.count == paired.count &&
            Set(members.values.map(\.node) + [local.node]).count == paired.count + 1
    }

    var primaryPeerID: String? {
        guard resolved, let strongest = members.max(by: { $0.value < $1.value }),
              strongest.value > local else { return nil }
        return strongest.key
    }

    var isPrimary: Bool { resolved && primaryPeerID == nil }
    var primaryOnline: Bool { isPrimary || primaryPeerID.map(online.contains) == true }

    /// The strongest available secondary may only repeat side-effect-free work.
    var canTakeOver: Bool {
        resolved && !primaryOnline &&
            members.allSatisfy { !online.contains($0.key) || $0.value < local }
    }

    /// Respect manual routing outside a scheduled takeover. A nil destination
    /// leaves the standard model router in charge (including distributed MLX).
    static func inferenceDestination(target: String, primary: String?, available: Bool,
                                     localTakeover: Bool) -> String? {
        if localTakeover { return "local" }
        return target == "auto" && available ? primary : nil
    }

    static func routeDescription(target: String, enabled: Bool, paired: [String: String], local: String) -> String {
        guard enabled, target != "local" else { return local }
        if target == "split" { return "Verdeeld over gekoppelde Macs" }
        if target == "auto" { return "Automatisch" }
        return paired[target] ?? "Gekozen Mac niet beschikbaar"
    }
}

/// After launch, wake or a new pairing, give the other Mac two polling
/// intervals to publish its journal. A complete exchange ends the wait early.
struct StudioSyncGrace {
    private var paired: Set<String> = []
    private var lastPoll: ContinuousClock.Instant?
    private var deadline: ContinuousClock.Instant?
    private(set) var waiting = false

    mutating func record(paired: Set<String>, online: Set<String>, at now: ContinuousClock.Instant = .now) {
        if self.paired != paired || lastPoll.map({ $0.duration(to: now) >= .seconds(45) }) != false {
            deadline = now.advanced(by: .seconds(30))
        }
        self.paired = paired
        lastPoll = now
        if paired.isSubset(of: online) { deadline = nil }
        waiting = deadline.map { now < $0 } ?? false
    }
}

@MainActor
enum StudioSync {
    private struct Publication: Encodable {
        let node: String
        let paired: [String]
        let snapshot: Data
        let files: [StudioFileOffer]
        let seen: [String: String]
    }

    private struct Exchange: Decodable {
        struct Peer: Decodable {
            let id, node, tag: String
            let memory: UInt64
            let snapshot: Data?
        }
        let peers: [Peer]
    }

    private enum SyncError: LocalizedError {
        case tooLarge, pairingChanged, invalidReply

        var errorDescription: String? {
            switch self {
            case .tooLarge: "Studio bevat meer dan 16 MB. Synchronisatie wacht tot het archief kleiner is."
            case .pairingChanged: "De Mac-koppeling is gewijzigd. Studio probeert het opnieuw."
            case .invalidReply: "Studio kon de gegevens van de andere Mac niet controleren."
            }
        }
    }

    private static let rankKey = "amsi.studio.hosts"
    private static var known = UserDefaults.standard.data(forKey: rankKey)
        .flatMap { try? JSONDecoder().decode([String: StudioHostRank].self, from: $0) } ?? [:]
    private static var cached: [String: Exchange.Peer] = [:]
    private static var grace = StudioSyncGrace()
    private static var lastPrimaryContact = ContinuousClock.now
    private static var network: AmsiNetwork { .shared }

    static let nodeID: String = {
        let key = "amsi.studio.node"
        if let id = UserDefaults.standard.string(forKey: key), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    static let localName = Host.current().localizedName ?? String(localized: "This Mac")

    private static var roles: StudioRoles {
        StudioRoles(local: StudioHostRank(node: nodeID, memory: ProcessInfo.processInfo.physicalMemory),
                    paired: Set(network.paired.keys), known: known,
                    online: network.enabled ? Set(cached.keys) : [])
    }

    static var waitingForPeers: Bool { grace.waiting || !roles.resolved }
    static var isPrimary: Bool { !grace.waiting && roles.isPrimary }
    static var primaryOnline: Bool { roles.primaryOnline }
    static var primaryPeerID: String? { roles.primaryPeerID }
    static var connectedCount: Int { roles.online.intersection(roles.paired).count }
    static var mayTakeOver: Bool {
        !grace.waiting && roles.canTakeOver && lastPrimaryContact.duration(to: .now) >= .seconds(45)
    }

    static var hostNames: [String: String] {
        var names = [nodeID: localName]
        for (id, name) in network.paired {
            if let peer = known[id], peer.node != nodeID { names[peer.node] = name }
        }
        return names
    }

    /// Publish under the existing loopback control session and pull only from
    /// active pairs. A 304 saves tailnet bandwidth but still confirms liveness.
    static func exchange(_ data: Data, files: [StudioFileOffer] = []) async throws -> [Data] {
        let paired = network.paired.keys.sorted()
        var ranks = known.filter { network.paired[$0.key] != nil }
        defer {
            if ranks != known {
                known = ranks
                UserDefaults.standard.set(try? JSONEncoder().encode(ranks), forKey: rankKey)
            }
            grace.record(paired: roles.paired, online: roles.online)
            if primaryOnline { lastPrimaryContact = .now }
        }
        guard network.enabled, !paired.isEmpty else {
            cached = [:]
            return []
        }
        do {
            guard data.count <= 16 * 1024 * 1024 else { throw SyncError.tooLarge }
            let publication = Publication(node: nodeID, paired: paired, snapshot: data, files: files,
                                          seen: cached.filter { ranks[$0.key] != nil }.mapValues(\.tag))
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let reply: Exchange = try await network.request(
                "studio-sync", body: encoder.encode(publication), timeout: 8
            )
            try Task.checkCancellation()
            guard network.enabled, network.paired.keys.sorted() == paired else { throw SyncError.pairingChanged }
            var next: [String: Exchange.Peer] = [:]
            var snapshots: [Data] = []
            for peer in reply.peers {
                guard network.paired[peer.id] != nil, next[peer.id] == nil,
                      peer.node != nodeID, UUID(uuidString: peer.node) != nil, peer.memory > 0 else {
                    throw SyncError.invalidReply
                }
                let match = cached[peer.id]
                guard let payload = peer.snapshot ?? (match?.tag == peer.tag ? match?.snapshot : nil) else {
                    throw SyncError.invalidReply
                }
                struct Origin: Decodable { let toolHost: String? }
                if let origin = try? JSONDecoder().decode(Origin.self, from: payload).toolHost, origin != peer.node {
                    throw SyncError.invalidReply
                }
                next[peer.id] = Exchange.Peer(id: peer.id, node: peer.node, tag: peer.tag,
                                              memory: peer.memory, snapshot: payload)
                snapshots.append(payload)
            }
            for peer in next.values {
                ranks[peer.id] = StudioHostRank(node: peer.node, memory: peer.memory)
            }
            cached = next
            return snapshots
        } catch {
            cached = [:]
            throw error
        }
    }

    static func chunk(_ file: StudioFile, offset: Int64, replicas: [String] = []) async throws -> Data {
        struct Request: Encodable {
            let id: String
            let file: StudioFile
            let offset: Int64
        }
        struct Reply: Decodable {
            let chunk: Data
            let offset: Int64
        }
        return try await requestChunk(file, replicas: replicas, peers: {
            guard network.enabled else { return [:] }
            return cached.filter { network.paired[$0.key] != nil }.mapValues(\.node)
        }) { identity in
            let query = Request(id: identity, file: file, offset: offset)
            let reply: Reply = try await network.request(
                "studio-file", body: JSONEncoder().encode(query), timeout: 15
            )
            guard reply.offset == offset else { throw StudioTransferError.unavailable }
            return reply.chunk
        }
    }

    /// The immutable producer is part of the descriptor. The serving Mac
    /// can be any verified replica, but it must stay paired for this request.
    static func requestChunk(_ file: StudioFile, replicas: [String], peers: () -> [String: String],
                             fetch: (String) async throws -> Data) async throws -> Data {
        let eligible = replicas.isEmpty ? [file.source] : replicas
        guard let (identity, node) = peers().first(where: { eligible.contains($0.value) }) else {
            throw StudioTransferError.unavailable
        }
        let bytes = try await fetch(identity)
        guard peers()[identity] == node else { throw StudioTransferError.unavailable }
        return bytes
    }
}
