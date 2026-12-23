import SwiftUI

/// Two people, two languages, one turn at a time: say it, read both, hear the translation. Hearing and speaking
/// happen on this device when its models are there; the translation is the Mac's model, or the small one here
/// when no Mac answers.
struct TranslateView: View {
    private struct Turn: Identifiable {
        let id = UUID()
        let said: String
        let translated: String
        let mine: Bool
    }

    static let languages = ["nl", "en", "de", "fr", "es", "it", "pt", "tr", "ar", "pl"]

    @Environment(Mac.self) private var mac
    @Environment(Local.self) private var local
    @Environment(Player.self) private var player
    @AppStorage("translate.mine") private var mine = "nl"
    @AppStorage("translate.theirs") private var theirs = "en"
    @AppStorage("translate.localOnly") private var localOnly = false
    @State private var recorder = Recorder()
    @State private var turns: [Turn] = []
    @State private var speaking: Bool?
    @State private var working = false
    @State private var problem = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                picker($mine, label: "My language")
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(.secondary)
                picker($theirs, label: "Their language")
            }
            .padding(.horizontal)
            .disabled(working || recorder.recording)
            if mac.paired && (localOnly || (local.ready.contains(.chat) && local.ready.contains(.hear))) {
                Toggle("On this device", isOn: $localOnly)
                    .font(.subheadline)
                    .padding(.horizontal)
                    .disabled(working || recorder.recording)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if turns.isEmpty {
                            Text("Tap a microphone, speak, then pause or tap again.").foregroundStyle(.secondary).padding(.top, 40)
                        }
                        ForEach(turns) { turn in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: turn.said).font(.callout).foregroundStyle(.secondary)
                                Text(verbatim: turn.translated).font(.title3).textSelection(.enabled)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .panel()
                            .id(turn.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: turns.count) { if let last = turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } } }
            }
            if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
            HStack(spacing: 12) {
                speak(true)
                speak(false)
            }
            .padding()
        }
        .background(Theme.background)
        .onDisappear { _ = recorder.stop(); if player.reading == "translate" { player.stop() } }
        .navigationTitle("Translate")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func name(_ code: String) -> String { Locale.current.localizedString(forLanguageCode: code) ?? code }

    private func picker(_ choice: Binding<String>, label: LocalizedStringKey) -> some View {
        Picker(label, selection: choice) { ForEach(Self.languages, id: \.self) { Text(verbatim: Self.name($0).capitalized).tag($0) } }
            .frame(maxWidth: .infinity)
    }

    /// The button for one of the two speakers: tap to start, tap again to stop.
    private func speak(_ own: Bool) -> some View {
        let live = speaking == own && recorder.recording
        return Button { Task { await toggle(own) } } label: {
            VStack(spacing: 6) {
                if working && speaking == own && !live { ProgressView() } else { Image(systemName: live ? "stop.circle.fill" : "mic.circle.fill").font(.system(size: 38)) }
                Text(verbatim: Self.name(own ? mine : theirs).capitalized).font(.footnote)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(live ? Color.red : Color.accentColor)
            .panel()
        }
        .buttonStyle(.plain)
        .disabled(working || (recorder.recording && speaking != own))
        .accessibilityLabel(live ? Text("Stop") : Text("Speak \(Self.name(own ? mine : theirs))"))
    }

    private func toggle(_ own: Bool) async {
        problem = ""
        guard recorder.recording else {
            player.stop()
            speaking = own
            if !(await recorder.start(onEnd: { await toggle(own) })) { problem = String(localized: "Allow the microphone for Amsi Lab in Settings.") }
            return
        }
        guard let wav = recorder.stop() else { return }
        working = true
        defer { working = false }
        do {
            let source = own ? mine : theirs, destination = own ? theirs : mine
            let host = mac.host
            let fallback = localOnly || !mac.paired ? nil : mac
            let said = try await local.hear(wav, or: fallback)
            guard !said.isEmpty, host == mac.host else { return }
            let translated = try await translate(said, from: source, into: destination, using: fallback)
            guard host == mac.host else { return }
            turns.append(Turn(said: said, translated: translated, mine: own))
            player.read("translate") { part in
                guard host == mac.host else { return nil }
                return try await local.speak(translated, part: part, or: fallback, languageCode: destination)
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    /// By the Mac's chat model, without thinking: a turn must come back fast. By the model on this device when no Mac answers.
    private func translate(_ text: String, from source: String, into language: String, using mac: Mac?) async throws -> String {
        let turn = PhoneTranslation(text: text, source: source, target: language)
        if let mac, mac.online != false, !mac.model.isEmpty {
            do { return try turn.checked(await mac.translation(turn.prompt)) }
            catch {
                guard local.ready.contains(.chat), !(error is CancellationError) else { throw error }
                try Task.checkCancellation()
            }
        }
        return try turn.checked(await local.translation(turn.prompt))
    }
}
