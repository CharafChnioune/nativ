import CryptoKit
import EventKit
import Foundation
import NativServerKit

/// The calendar and execution receipt come from the native runner, never from model output.
@MainActor
enum StudioCalendar {
    static let definition = MLXChatToolDefinition(function: .init(
        name: "studio_calendar_event",
        description: "Maak één afspraak in de vooraf gekozen agenda, zonder deelnemers. Neem alleen de opgegeven titel en tijden over.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "title": .object(["type": .string("string"), "description": .string("Titel van de afspraak")]),
                "start": .object(["type": .string("string"), "format": .string("date-time"),
                                  "description": .string("Starttijd in RFC 3339 met tijdzone, bijvoorbeeld 2030-03-12T10:00:00+01:00")]),
                "end": .object(["type": .string("string"), "format": .string("date-time"),
                                "description": .string("Eindtijd in RFC 3339 met tijdzone, na de starttijd")])
            ]),
            "required": .array([.string("title"), .string("start"), .string("end")]),
            "additionalProperties": .bool(false)
        ])
    ))

    private static let accessError = StudioProblem("Geef Amsi Nativ volledige toegang tot Agenda en kies een beschrijfbare agenda.")

    /// This is the only permission request. The owner invokes it from the calendar picker.
    static func calendars() async throws -> [(id: String, title: String)] {
        let store = EKEventStore()
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined, .writeOnly:
            guard try await store.requestFullAccessToEvents() else { throw accessError }
        case .fullAccess: break
        default: throw accessError
        }
        let choices = store.calendars(for: .event).filter(\.allowsContentModifications).map { calendar in
            (id: calendar.calendarIdentifier, title: [calendar.title, calendar.source?.title].compactMap { $0 }.joined(separator: " · "))
        }
        guard !choices.isEmpty else { throw StudioProblem("Er is geen beschrijfbare agenda op deze Mac.") }
        return choices.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    struct Request {
        let title: String
        let start: Date
        let end: Date
        let zone: TimeZone
        let originalStart: String
        let originalEnd: String

        init(_ arguments: String) throws {
            guard arguments.utf8.count <= 8192,
                  let fields = try? JSONDecoder().decode([String: String].self, from: Data(arguments.utf8)),
                  fields.count == 3, let title = fields["title"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.rangeOfCharacter(from: .controlCharacters) == nil,
                  let from = fields["start"], let to = fields["end"],
                  let start = Self.parse(from), let end = Self.parse(to), end > start else {
                throw StudioProblem("Geef één titel, start en einde met tijdzone op. Het einde moet na de start liggen.")
            }
            self.title = title
            self.start = start
            self.end = end
            originalStart = from
            originalEnd = to
            let offset = String(from.suffix(6))
            if from.uppercased().hasSuffix("Z") {
                zone = .gmt
            } else if let hours = Int(offset.dropFirst().prefix(2)), let minutes = Int(offset.suffix(2)),
                      let value = TimeZone(secondsFromGMT: (hours * 60 + minutes) * 60 * (offset.hasPrefix("-") ? -1 : 1)) {
                zone = value
            } else { throw StudioProblem("Ongeldige tijdzone.") }
        }

        func verifySource(_ text: String) throws {
            guard text.contains(originalStart), text.contains(originalEnd) else {
                throw StudioProblem("De bron bevestigt geen volledige begin- en eindtijd met tijdzone. Geef beide tijden expliciet op.")
            }
        }

        private static func parse(_ text: String) -> Date? {
            let pattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?([Zz]|[+-][0-9]{2}:[0-5][0-9])\z"#
            guard text.range(of: pattern, options: .regularExpression) != nil else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.isLenient = false
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss" + (text.contains(".") ? ".SSS" : "") + "XXXXX"
            return formatter.date(from: text.uppercased())
        }

        func matches(title: String?, start: Date?, end: Date?) -> Bool {
            guard let start, let end else { return false }
            return self.title == title && abs(self.start.timeIntervalSince(start)) < 1
                && abs(self.end.timeIntervalSince(end)) < 1
        }
    }

    static func add(arguments: String, calendarID: String, receipt: String, markDispatch: () throws -> Void) throws -> String {
        let request = try Request(arguments)
        guard !calendarID.isEmpty else { throw StudioProblem("Kies eerst een agenda voor deze stap.") }
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw accessError }
        let store = EKEventStore()
        guard let calendar = store.calendars(for: .event).first(where: {
            $0.calendarIdentifier == calendarID && $0.allowsContentModifications
        }) else { throw StudioProblem("De gekozen agenda is niet meer beschrijfbaar. Kies de agenda opnieuw.") }

        let predicate = store.predicateForEvents(withStart: request.start.addingTimeInterval(-60),
                                                  end: request.start.addingTimeInterval(60), calendars: [calendar])
        let matches = store.events(matching: predicate).filter {
            !$0.isAllDay && $0.status != .canceled && request.matches(title: $0.title, start: $0.startDate, end: $0.endDate)
        }
        guard matches.count < 2 else { throw StudioProblem("Er bestaan al meerdere afspraken met deze titel en tijden.") }
        let directory = NativBuildIdentity.applicationSupportDirectory().appending(path: "AgentStudio/Calendar")
        let added = try insertOnce(request, calendarID: calendarID, receipt: receipt, directory: directory,
                                   exists: !matches.isEmpty, markDispatch: markDispatch) {
            let event = EKEvent(eventStore: store)
            event.calendar = calendar
            event.title = request.title
            event.startDate = request.start
            event.endDate = request.end
            event.timeZone = request.zone
            try store.save(event, span: .thisEvent, commit: true)
        }
        let reader = EKEventStore()
        guard let target = reader.calendar(withIdentifier: calendarID) else { throw accessError }
        let query = reader.predicateForEvents(withStart: request.start.addingTimeInterval(-60),
                                              end: request.start.addingTimeInterval(60), calendars: [target])
        let checked = reader.events(matching: query).filter {
            !$0.isAllDay && $0.status != .canceled && request.matches(title: $0.title, start: $0.startDate, end: $0.endDate)
        }
        guard checked.count == 1, let verified = checked.first, verified.attendees?.isEmpty != false,
              verified.timeZone?.secondsFromGMT(for: request.start) == request.zone.secondsFromGMT(for: request.start)
        else { throw StudioProblem("Controleer de afspraak, tijdzone en deelnemers in Agenda. Niet opnieuw opgeslagen.") }
        let action = added ? "Afspraak toegevoegd" : "Afspraak bestond al"
        return "\(action) in \(calendar.title) · \(request.title) · \(request.start.ISO8601Format()) – \(request.end.ISO8601Format())"
    }

    /// Keep a private reservation even if EventKit throws after commit. A missing
    /// result after interruption is not proof that the write never occurred.
    static func insertOnce(_ request: Request, calendarID: String, receipt: String, directory: URL,
                           exists: Bool, markDispatch: () throws -> Void, save: () throws -> Void) throws -> Bool {
        guard !receipt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !calendarID.isEmpty else { throw StudioProblem("De opdracht of agenda ontbreekt.") }
        let key = SHA256.hash(data: Data(receipt.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appending(path: key)
        let fields = [calendarID, request.title, String(request.start.timeIntervalSince1970), String(request.end.timeIntervalSince1970)]
        let fingerprint = Data(SHA256.hash(data: try JSONEncoder().encode(fields)))
        if FileManager.default.fileExists(atPath: file.path) {
            guard try Data(contentsOf: file) == fingerprint else {
                throw StudioProblem("De agenda of afspraak is gewijzigd. Controleer de oorspronkelijke opdracht.")
            }
            guard exists else { throw StudioProblem("Eerdere uitvoering onzeker. Controleer de gekozen agenda op deze Mac.") }
            return false
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try fingerprint.write(to: file, options: .withoutOverwriting)
        if exists { return false }
        do { try markDispatch() }
        catch {
            // Dispatch was refused before we could call EventKit.
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        try save()
        return true
    }
}
