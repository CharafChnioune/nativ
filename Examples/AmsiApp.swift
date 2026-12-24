import Foundation

/// Compile with AmsiAppClient.swift and AmsiPhoneWire.swift. See Docs/features/app-api.md.
@main
struct ExampleApp {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard !arguments.isEmpty else {
            print("Gebruik amsi-app --models, --status of amsi-app \"Open Rekenmachine en tel 7 en 8 op\".")
            return
        }
        let models = arguments == ["--models"]
        let status = arguments == ["--status"]
        do {
            let client = try AmsiAppClient(name: "Amsi API Voorbeeld", scope: models ? .models : status ? .workspace : .computer,
                                           server: ProcessInfo.processInfo.environment["AMSI_SERVER"].flatMap { URL(string: $0) },
                                           apiKey: ProcessInfo.processInfo.environment["AMSI_API_KEY"])
            print("Vergelijk deze code met die op de Mac en geef alleen bij overeenkomst toestemming.")
            print(client.mark)
            let session = try await client.connect()
            do {
                if models || status {
                    let bytes = try await session.send("GET", models ? "app" : "mac/status")
                    let value = try JSONSerialization.jsonObject(with: bytes)
                    let json = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
                    print(String(decoding: json, as: UTF8.self))
                } else {
                    try await session.start(arguments.joined(separator: " "))
                    try await watch(session)
                }
            } catch {
                try? await session.disconnect()
                throw error
            }
            try await session.disconnect()
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }

    private static func watch(_ session: AmsiAppClient.Session) async throws {
        var lastStatus = "", lastQuestion = ""
        while true {
            let state = try await session.state()
            if !state.busy {
                print(printable(state.error.isEmpty ? state.answer : state.error))
                return
            }
            if state.status != lastStatus {
                lastStatus = state.status
                print(printable(lastStatus))
            }
            if let question = state.question, question.id != lastQuestion {
                lastQuestion = question.id
                let visible = printable(question.text)
                print(visible)
                if visible == question.text {
                    print("Deze stap toestaan? Typ JA om te bevestigen. Elk ander antwoord weigert.")
                    let agreed = readLine() == "JA"
                    try await session.answer(question, allow: agreed)
                } else {
                    print("Geweigerd omdat de vraag onzichtbare stuurtekens bevat.")
                    try await session.answer(question, allow: false)
                }
            }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private static func printable(_ text: String) -> String {
        String(text.unicodeScalars.map { scalar in
            (CharacterSet.controlCharacters.contains(scalar) && scalar != "\n" && scalar != "\t") ? "�" : Character(scalar)
        })
    }
}
