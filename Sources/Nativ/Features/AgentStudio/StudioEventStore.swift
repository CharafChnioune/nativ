import CryptoKit
import Foundation
import NativServerKit

extension StudioStore {
    /// Separate durable commits make it safe to quit after any transition.
    /// The loss simulation deliberately omits only the last acknowledgement.
    func processEvents(loseAck: Bool = false) throws {
        guard var journal = library.events else { return }
        let host = StudioSync.nodeID
        journal.enqueue(on: host)
        try commitEvents(journal)
        var runs = library.runs
        try journal.apply(on: host, teams: library.teams, runs: &runs)
        try commitEvents(journal, runs: runs)
        if loseAck { return }
        journal.acknowledge(on: host, runs: runs)
        try commitEvents(journal)
        // Keep a burst of human replies bounded. Remaining deliveries wait in
        // the persistent queue and are retried on the next poll.
        guard !runs.contains(where: { $0.event != nil && jobs[$0.id] != nil }) else { return }
        guard let next = runs.first(where: { run in
            guard run.untouchedEvent, run.host == host, let team = owner(run) else { return false }
            return journal.allowsStart(run, team: team, host: host)
        }) else { return }
        if let session = next.localDestination(on: host, teamChats: teamChats) {
            rememberDestination(session, for: next.id)
        }
        resume(next.id)
    }

    func commitEvents(_ events: StudioEventJournal, runs: [StudioRun]? = nil) throws {
        let before = library
        guard events != before.events || (runs != nil && runs != before.runs) else { return }
        library.events = events
        if let runs { library.runs = runs }
        guard save() else {
            library = before
            throw StudioProblem("De wijziging is niet opgeslagen. De vorige toestand is behouden.")
        }
    }
}

@MainActor
enum StudioPracticeTool {
    static let definition = MLXChatToolDefinition(function: .init(
        name: "studio_ticket",
        description: "Lees een lokaal oefenticket of markeer de laatste melding als verwerkt. Gebruik bij markeren het event_id uit het leesresultaat.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "action": .object(["type": .string("string"), "enum": .array([.string("read"), .string("mark")])]),
                "ticket": .object(["type": .string("string")]),
                "event_id": .object(["type": .string("string")])
            ]),
            "required": .array([.string("action"), .string("ticket")]),
            "additionalProperties": .bool(false)
        ])
    ))

    static func execute(arguments: String, actionID: String, runID: UUID? = nil) throws -> String {
        struct Arguments: Decodable {
            let action: String
            let ticket: String
            let event_id: UUID?
        }
        let input = try JSONDecoder().decode(Arguments.self, from: Data(arguments.utf8))
        guard ["read", "mark"].contains(input.action), !actionID.isEmpty else {
            throw StudioProblem("Onbekende ticketactie of ontbrekend actienummer.")
        }
        let store = StudioStore.shared
        let host = StudioSync.nodeID
        var journal = store.library.events ?? StudioEventJournal()
        let run = runID.flatMap { store.run($0) }
        if let runID {
            guard let run, run.id == runID, !run.simulated, run.host == host, let owner = store.owner(run),
                  run.event == nil || journal.allowsStart(run, team: owner, host: host) else {
                throw StudioProblem("Deze werkstroom mag de melding niet verwerken.")
            }
        }
        let bytes = Array(SHA256.hash(data: Data(actionID.utf8)))
        let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                             bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        let result = try journal.ticket(input.ticket, on: host, event: input.event_id, mark: input.action == "mark",
                                        actionID: id, runContext: run?.event)
        if input.action == "mark" { try store.commitEvents(journal) }
        let object = ["event_id": (result.cause?.eventID ?? result.id).uuidString, "ticket": result.ticket,
                      "status": result.cause == nil ? "Open" : "Verwerkt", "tekst": result.body]
        return String(decoding: try JSONEncoder().encode(object), as: UTF8.self)
    }
}
