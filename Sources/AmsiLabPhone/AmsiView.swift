import SwiftUI

/// Amsi from the phone: give a task, watch the screen, answer the brake, stop. The phone never sends clicks or keys.
struct AmsiView: View {
    @Environment(Mac.self) private var mac
    @Environment(Player.self) private var player
    @State private var busy = false
    @State private var status = ""
    @State private var answer = ""
    @State private var failure = ""
    @State private var heard = ""
    @State private var voice = 0
    @State private var question: (id: String, text: String)?
    @State private var picture: UIImage?
    @State private var mine = false
    @State private var text = ""
    @State private var photo: Data?
    @State private var problem = ""
    @State private var scanning = false
    /// The task was spoken, so its answer is read aloud when it comes.
    @State private var spoke = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if mac.hands { work } else { fresh }
                }
                .padding()
                .frame(maxWidth: 870)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Offline()
                    if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
                    if mac.hands {
                        Composer(text: $text, photo: $photo, placeholder: "A task for Amsi", busy: busy, closes: true, said: say, send: send, stop: {
                            Task { await ask { try await mac.json("POST", "/stop", signed: true) } }
                        })
                    }
                }
                .background(Theme.background)
            }
            .navigationTitle("Amsi")
            .workspaceToolbar()
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $scanning) { PairView(done: { scanning = false }) }
            // Both stop when the page is left or Amsi asks for a fresh code.
            .task(id: mac.hands) { await watch() }
            .task(id: "\(mac.hands) \(mine)") { await look() }
            // The photo waits on the Mac for the next task; an empty body takes it back.
            .onChange(of: photo) {
                let photo = photo
                Task { await ask { _ = try await mac.data(mac.request("POST", "/photo", body: photo ?? Data(), type: "image/jpeg", signed: true)) } }
            }
        }
    }

    /// After Amsi Lab restarts it knows no phone: nothing kept on the Mac may steer Amsi.
    private var fresh: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Amsi needs a fresh code", systemImage: "qrcode.viewfinder").font(.headline)
            Text("Amsi Lab has restarted since you scanned. On the Mac, choose Connect Phone in the Amsi Lab menu and scan the new code. Chat and your models keep working without it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Scan code") { scanning = true }.buttonStyle(.borderedProminent)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel()
    }

    @ViewBuilder private var work: some View {
        Picker("Screen", selection: $mine) {
            Text("Amsi's screen").tag(false)
            Text("My screen").tag(true)
        }
        .pickerStyle(.segmented)
        Group {
            if let picture {
                Image(uiImage: picture).resizable().scaledToFit()
            } else {
                Text(mine ? "Your Mac's screen appears here." : "Amsi's screen appears here when Amsi starts working.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).frame(height: 180)
            }
        }
        .frame(maxWidth: .infinity)
        .background(.black.opacity(0.25))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityLabel(mine ? "Your Mac's screen" : "Amsi's screen")
        if let question {
            VStack(alignment: .leading, spacing: 10) {
                Label("Amsi asks before it goes on", systemImage: "hand.raised.fill").font(.headline)
                Text(question.text)
                HStack {
                    Button("Refuse", role: .destructive) { decide(false, question) }.buttonStyle(.bordered)
                    Button("Confirm") { decide(true, question) }.buttonStyle(.borderedProminent)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panel()
        }
        if !heard.isEmpty { Text("Heard: \(heard)").font(.footnote).foregroundStyle(.secondary) }
        if busy || !status.isEmpty {
            HStack(spacing: 8) {
                if busy { ProgressView() }
                Text(status).font(.footnote).foregroundStyle(.secondary)
            }
        }
        if !answer.isEmpty {
            Text(answer).textSelection(.enabled)
            if voice > 0 {
                let reading = player.reading == "amsi"
                Button(reading ? "Stop reading" : "Read aloud", systemImage: reading ? "stop.circle" : "speaker.wave.2") {
                    if reading { player.stop() } else { read() }
                }
                .font(.footnote)
            }
        }
        if !failure.isEmpty { Text(failure).font(.footnote).foregroundStyle(.red) }
    }

    /// Asks the Mac how Amsi is doing, once a second.
    private func watch() async {
        while mac.hands, !Task.isCancelled {
            if let state = try? await mac.json("GET", "/state", signed: true) {
                let was = busy
                busy = state["busy"] as? Bool ?? false
                status = state["status"] as? String ?? ""
                answer = state["answer"] as? String ?? ""
                failure = state["error"] as? String ?? ""
                heard = state["heard"] as? String ?? ""
                voice = state["voice"] as? Int ?? 0
                let asked = state["question"] as? [String: Any]
                question = (asked?["id"] as? String).flatMap { id in (asked?["text"] as? String).map { (id, $0) } }
                if was, !busy, spoke, voice > 0 {
                    spoke = false
                    read()
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Fetches the next picture of the screen when the last one is shown.
    private func look() async {
        picture = nil
        while mac.hands, !Task.isCancelled {
            if let data = try? await mac.data(mac.request("GET", mine ? "/frame/mine" : "/frame/amsi", signed: true)).0, let image = UIImage(data: data) {
                picture = image
                try? await Task.sleep(for: .milliseconds(200))
            } else {
                // No picture yet: Amsi's screen is made when Amsi starts its first task.
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func send() {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else {
            problem = String(localized: "Say or type what Amsi should do with the photo.")
            return
        }
        Task {
            guard await ask({ try await mac.json("POST", "/task", ["text": task], signed: true) }) else { return }
            (text, photo, busy, spoke) = ("", nil, true, false)
        }
    }

    /// The Mac writes out the recording and gives Amsi the task that was said.
    private func say(_ wav: Data) async {
        if await ask({ _ = try await mac.data(mac.request("POST", "/say", body: wav, type: "audio/wav", signed: true)) }) {
            (photo, busy, spoke) = (nil, true, true)
        }
    }

    /// The answer names the words shown here, so a yes counts for this question and no other.
    private func decide(_ ok: Bool, _ question: (id: String, text: String)) {
        Task {
            if await ask({ try await mac.json("POST", "/answer", ["id": question.id, "ok": ok, "shown": Mac.digest(question.text)], signed: true) }) {
                self.question = nil
            }
        }
    }

    private func read() {
        let pieces = voice
        player.read("amsi") { part in
            part < pieces ? try await mac.data(mac.request("GET", "/voice/\(part)", signed: true)).0 : nil
        }
    }

    @discardableResult
    private func ask(_ request: () async throws -> Void) async -> Bool {
        do {
            try await request()
            problem = ""
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}
