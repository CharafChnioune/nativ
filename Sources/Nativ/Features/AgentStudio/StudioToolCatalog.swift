import Foundation
import NativServerKit
import Observation

@MainActor @Observable
final class StudioToolCatalog {
    typealias Evaluator = @Sendable (StudioToolRequest) async throws -> Data
    typealias Permission = @MainActor (_ tool: String) -> Bool

    static let shared = StudioToolCatalog(
        url: NativBuildIdentity.applicationSupportDirectory().appendingPathComponent("AgentStudio/tools.json"),
        host: StudioSync.nodeID
    )

    struct Rejection: Codable, Identifiable {
        let candidate: StudioToolRelease
        let reason: String
        var id: String { candidate.id }
    }

    private struct Archive: Codable {
        var releases: [StudioToolRelease] = []
        var blocked: Set<String> = []
        var rejected: [Rejection] = []
    }

    private var archive = Archive()
    private(set) var peers: [String: Set<String>] = [:]
    private(set) var warning = ""
    private var damaged = false
    private let url: URL
    let host: String
    private let evaluator: Evaluator

    init(url: URL, host: String, evaluator: @escaping Evaluator = { request in
        try await StudioToolClient.shared.evaluate(request)
    }) {
        self.url = url
        self.host = host
        self.evaluator = evaluator
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let restored = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
                for release in restored.releases {
                    try validate(release)
                    archive.releases.append(release)
                }
                archive = restored
            } catch {
                damaged = true
                archive = Archive()
                warning = "De opgeslagen toolbibliotheek is beschadigd. De oorspronkelijke gegevens zijn bewaard."
            }
        }
    }

    var publication: [StudioToolRelease] { archive.releases }
    var rejected: [Rejection] { archive.rejected }
    var current: [StudioToolRelease] {
        let latest = Dictionary(grouping: publication, by: \.name).compactMap { $0.value.last }
        return latest.sorted { $0.name < $1.name }
    }

    func blocked(_ name: String) -> Bool { archive.blocked.contains(name) }

    func block(_ name: String, _ shouldBlock: Bool) throws {
        var next = archive
        if shouldBlock { next.blocked.insert(name) } else { next.blocked.remove(name) }
        try save(next)
    }

    private func save(_ next: Archive) throws {
        guard !damaged else { throw StudioToolFailure.storage }
        do {
            let bytes = try JSONEncoder().encode(next)
            guard bytes.count <= 4 * 1024 * 1024 else { throw StudioToolFailure.storage }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: url, options: .atomic)
            archive = next
        } catch { throw StudioToolFailure.storage }
    }

    var definitions: [MLXChatToolDefinition] { definitions(pins: versions) }
    var versions: [String: String] {
        Dictionary(uniqueKeysWithValues: current.map { ($0.name, $0.id) })
    }

    func definitions(pins: [String: String]) -> [MLXChatToolDefinition] {
        guard !damaged else { return [] }
        let installed = publication.filter { release in
            pins[release.name] == release.id && release.manifest.dependencies.keys.allSatisfy { !blocked($0) }
        }.map(\.definition)
        return ([StudioToolSchema.inventory, StudioToolSchema.builder] + installed)
            .filter { !blocked($0.function.name) }
    }

    func handles(_ name: String) -> Bool {
        name == StudioToolSchema.make || name == StudioToolSchema.list || versions[name] != nil
    }

    func version(_ name: String) -> String? {
        if name == StudioToolSchema.make || name == StudioToolSchema.list { return "studio-v1" }
        return versions[name]
    }

    /// The caller checks project, team, agent and tool rules for the outer
    /// action. Composition additionally requires explicit access to each child.
    func execute(_ name: String, arguments: String, version: String? = nil,
                 canUse: Permission? = nil) async throws -> String {
        try Task.checkCancellation()
        guard !damaged, !blocked(name), canUse?(name) != false else { throw StudioToolFailure.disabled }
        guard arguments.utf8.count <= StudioToolRequest.inputLimit else { throw StudioToolFailure.failed }
        let payload = Data(arguments.utf8)
        switch name {
        case StudioToolSchema.list:
            guard try MLXJSONValue(jsonData: payload) == .object([:]) else { throw StudioToolFailure.failed }
            let listing = current.filter { !blocked($0.name) && canUse?($0.name) != false }.map {
                ["name": $0.name, "version": $0.id, "summary": $0.manifest.draft.summary]
            }
            return String(decoding: try JSONEncoder().encode(listing), as: UTF8.self)
        case StudioToolSchema.make:
            let draft = try JSONDecoder().decode(StudioToolDraft.self, from: payload)
            try draft.validate()
            if let current = publication.last(where: { $0.name == draft.toolName }), current.manifest.draft == draft {
                return try receipt(current)
            }
            let release = try prepare(draft)
            try await install(release, canUse: canUse)
            return try receipt(release)
        default:
            let pin = version ?? versions[name]
            guard let release = publication.first(where: { $0.name == name && $0.id == pin }) else {
                throw StudioToolFailure.changed
            }
            let result = try await run(release, input: MLXJSONValue(jsonData: payload), canUse: canUse)
            return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        }
    }

    private func receipt(_ release: StudioToolRelease) throws -> String {
        let details = ["name": release.name, "version": release.id, "tests": String(release.manifest.draft.tests.count)]
        return String(decoding: try JSONEncoder().encode(details), as: UTF8.self)
    }

    private func prepare(_ draft: StudioToolDraft) throws -> StudioToolRelease {
        let parent = publication.last { $0.name == draft.toolName }
        guard parent?.id == draft.replaces else { throw StudioToolFailure.changed }
        var dependencies: [String: String] = [:]
        for name in draft.steps ?? [] {
            guard let version = versions[name] else { throw StudioToolFailure.changed }
            dependencies[name] = version
        }
        return try StudioToolRelease(.init(draft: draft, host: host,
                                            revision: (parent?.manifest.revision ?? 0) + 1,
                                            dependencies: dependencies))
    }

    private func validate(_ release: StudioToolRelease) throws {
        try release.verifyDigest()
        let manifest = release.manifest
        let parent = publication.last { $0.name == release.name }
        guard parent?.id == manifest.draft.replaces, manifest.revision == (parent?.manifest.revision ?? 0) + 1,
              Set(manifest.dependencies.keys) == Set(manifest.draft.steps ?? []) else {
            throw StudioToolFailure.changed
        }
        if let source = manifest.restoredFrom {
            guard let original = publication.first(where: { $0.name == release.name && $0.id == source }),
                  original.manifest.dependencies == manifest.dependencies else { throw StudioToolFailure.changed }
            var restored = original.manifest.draft
            restored.replaces = parent?.id
            guard restored == manifest.draft else { throw StudioToolFailure.changed }
        }
        for (index, name) in (manifest.draft.steps ?? []).enumerated() {
            guard let child = publication.first(where: { $0.name == name && $0.id == manifest.dependencies[name] }),
                  child.manifest.draft.source != nil,
                  index != 0 || child.manifest.draft.parameters == manifest.draft.parameters,
                  child.manifest.draft.output == (index + 1 == manifest.draft.steps?.count ? manifest.draft.output : .object)
            else { throw StudioToolFailure.invalid("De invoer, uitvoer of versie van een onderliggende functie past niet.") }
        }
    }

    private func run(_ release: StudioToolRelease, input: MLXJSONValue, canUse: Permission?) async throws -> MLXJSONValue {
        try Task.checkCancellation()
        let draft = release.manifest.draft
        guard !blocked(release.name), case let .object(fields) = input, draft.accepts(fields) else {
            throw StudioToolFailure.invalid("Controleer de verplichte invoervelden, hun type en de toegangsregels.")
        }
        var result = input
        if let source = draft.source {
            let bytes = try JSONEncoder().encode(input)
            guard bytes.count <= StudioToolRequest.inputLimit else { throw StudioToolFailure.failed }
            let request = StudioToolRequest(source: source, input: String(decoding: bytes, as: UTF8.self))
            let output = try await evaluator(request)
            guard output.count <= StudioToolRequest.outputLimit else { throw StudioToolFailure.failed }
            result = try MLXJSONValue(jsonData: output)
        } else {
            for name in draft.steps ?? [] {
                guard !blocked(release.name), !blocked(name), canUse?(name) == true,
                      let child = publication.first(where: {
                          $0.name == name && $0.id == release.manifest.dependencies[name]
                      }) else { throw StudioToolFailure.disabled }
                result = try await run(child, input: result, canUse: canUse)
                guard canUse?(name) == true else { throw StudioToolFailure.disabled }
            }
        }
        try Task.checkCancellation()
        guard !blocked(release.name), draft.output.accepts(result) else { throw StudioToolFailure.failed }
        return result
    }

    private func install(_ release: StudioToolRelease, canUse: Permission?) async throws {
        guard !blocked(StudioToolSchema.make), !blocked(release.name) else { throw StudioToolFailure.disabled }
        try validate(release)
        do {
            let draft = release.manifest.draft
            var checks = draft.tests
            if release.manifest.restoredFrom == nil, let previous = publication.last(where: { $0.name == release.name }) {
                checks += previous.manifest.draft.tests.filter { !checks.contains($0) }
            }
            for (index, test) in checks.enumerated() {
                let actual = try await run(release, input: .object(test.input), canUse: canUse)
                guard actual == test.expected else {
                    throw StudioToolFailure.invalid("De verwachte uitkomst van controle \(index + 1) ontbreekt.")
                }
            }
            // Validation suspends. Re-check the active branch and local rules
            // immediately before making a release callable.
            try Task.checkCancellation()
            try validate(release)
            guard !blocked(StudioToolSchema.make), !blocked(release.name), canUse?(StudioToolSchema.make) != false,
                  release.manifest.dependencies.keys.allSatisfy({ !blocked($0) && canUse?($0) == true })
            else { throw StudioToolFailure.disabled }
            var next = archive
            next.releases.append(release)
            next.rejected.removeAll { $0.id == release.id }
            try save(next)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            var next = archive
            next.rejected.removeAll { $0.id == release.id }
            next.rejected = Array(([Rejection(candidate: release, reason: error.localizedDescription)] + next.rejected).prefix(8))
            try? save(next)
            throw error
        }
    }

    func restore(_ previous: StudioToolRelease) async throws {
        guard let latest = publication.last(where: { $0.name == previous.name }), latest.id != previous.id else {
            throw StudioToolFailure.changed
        }
        var draft = previous.manifest.draft
        draft.replaces = latest.id
        let release = try StudioToolRelease(.init(draft: draft, host: host, revision: latest.manifest.revision + 1,
                                                  dependencies: previous.manifest.dependencies, restoredFrom: previous.id))
        try await install(release, canUse: { !self.blocked($0) })
    }

    func receive(_ releases: [StudioToolRelease], host: String? = nil) async {
        if let host { peers[host] = Set(releases.map(\.id)) }
        for release in releases.prefix(256) {
            if Task.isCancelled { return }
            if publication.contains(where: { $0.id == release.id }) { continue }
            do {
                try await install(release, canUse: { !self.blocked($0) })
            } catch {
                warning = "Ontvangen tool \(release.name) wacht op controle. \(error.localizedDescription)"
            }
        }
    }
}
