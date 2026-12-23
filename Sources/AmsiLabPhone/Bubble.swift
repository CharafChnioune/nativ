import QuickLook
import SwiftUI

/// One message, as the Mac app shows it: the user's in the accent colour, the model's as plain text, a tool's as a step.
struct Bubble: View {
    let message: ChatMessage
    let waiting: Bool
    /// The Mac's chat this message is of: where its files are, and where the answer to its question goes.
    var chat: String?
    /// The answer to a tool's question: yes or no, and the model that was picked.
    var answer: (Bool, String?) -> Void = { _, _ in }
    @Environment(Mac.self) private var mac
    @Environment(Player.self) private var player
    @Environment(Local.self) private var local

    var body: some View {
        if message.role == "user" {
            VStack(alignment: .trailing, spacing: 6) {
                if let photo = message.photo, let image = UIImage(data: photo) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 220, maxHeight: 220).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                files
                if !message.text.isEmpty {
                    Text(message.text).foregroundStyle(.white).textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
        } else if let tool = message.tool {
            if tool.asks { Question(message: message, tool: tool, answer: answer) } else { Step(message: message, tool: tool, files: files) }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if !message.thinking.isEmpty {
                    DisclosureGroup("Thinking") {
                        Text(message.thinking).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                if !message.text.isEmpty {
                    if waiting || message.role == "error" {
                        Text(Self.rich(message.text)).textSelection(.enabled).foregroundStyle(message.role == "error" ? .red : .primary)
                    } else {
                        AnswerText(source: message.text)
                    }
                } else if waiting, message.thinking.isEmpty {
                    ProgressView()
                }
                files
                if let failed = message.failed { Text(failed).font(.footnote).foregroundStyle(.red) }
                if !waiting, !message.text.isEmpty, message.role == "assistant" {
                    HStack(spacing: 18) {
                        let reading = player.reading == message.id.uuidString
                        Button(reading ? "Stop reading" : "Read aloud", systemImage: reading ? "stop.circle" : "speaker.wave.2") {
                            if reading { player.stop() } else {
                                player.read(message.id.uuidString) { part in try await local.speak(message.text, part: part, or: chat == nil ? nil : mac) }
                            }
                        }
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
                    }
                    .labelStyle(.iconOnly)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var files: some View {
        if let chat, let files = message.files {
            ForEach(files) { MacFile(file: $0, path: "/mac/chats/\(chat.plain)/file/\(message.id.uuidString)/\($0.id.plain)") }
        }
    }

    /// Bold, italics, code and links inside the lines; the lines stay as the model wrote them.
    private static func rich(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// Code and tables scroll independently of the conversation, even in a narrow split-screen window.
private struct AnswerText: View {
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(PhoneAnswer.blocks(source).enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let value):
                    Text(value)
                case .heading(let level, let value):
                    Text(value).font(level <= 2 ? .title3.bold() : .headline).accessibilityAddTraits(.isHeader)
                case .code(let language, let code):
                    VStack(spacing: 0) {
                        HStack {
                            Text(verbatim: language).font(.caption.monospaced()).lineLimit(1)
                            Spacer()
                            Button("Copy code", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }
                                .labelStyle(.iconOnly).frame(width: 44, height: 44)
                        }
                        .padding(.leading, 14)
                        .foregroundStyle(.secondary)
                        Divider()
                        ScrollView(.horizontal) {
                            Text(verbatim: code).font(.callout.monospaced()).fixedSize().padding(14)
                        }
                    }
                    .panel()
                case .table(let rows):
                    ScrollView(.horizontal) {
                        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                            ForEach(rows.indices, id: \.self) { i in
                                GridRow {
                                    ForEach(rows[i].indices, id: \.self) { j in
                                        Text(rows[i][j]).fontWeight(i == 0 ? .semibold : .regular)
                                            .frame(maxWidth: 250, alignment: .leading).padding(10)
                                    }
                                }
                                .background(Color.primary.opacity(i == 0 ? 0.08 : 0))
                                if i < rows.count - 1 { Divider().gridCellUnsizedAxes(.horizontal) }
                            }
                        }
                        .font(.subheadline)
                        .panel()
                    }
                }
            }
        }
        .textSelection(.enabled)
    }
}

/// What a tool did: its name and how it ended. What it was asked and what it gave open on a tap.
private struct Step<Files: View>: View {
    let message: ChatMessage
    let tool: ChatMessage.Tool
    let files: Files

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    if !tool.arguments.isEmpty { Text(tool.arguments).font(.caption.monospaced()).foregroundStyle(.secondary) }
                    if !message.text.isEmpty { Text(message.text).font(.caption.monospaced()) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            } label: {
                HStack(spacing: 8) {
                    switch tool.status {
                    case "succeeded": Image(systemName: "checkmark.circle").foregroundStyle(.green)
                    case "failed": Image(systemName: "xmark.circle").foregroundStyle(.red)
                    case "declined", "cancelled": Image(systemName: "minus.circle").foregroundStyle(.secondary)
                    default: ProgressView().controlSize(.small)
                    }
                    Text(verbatim: tool.name).font(.footnote.monospaced()).lineLimit(1)
                }
            }
            .padding(10)
            .panel()
            files
        }
        .accessibilityElement(children: .contain)
    }
}

/// A tool that waits for the user: a step that needs a yes, or a choice of image model. The Mac takes the answer
/// only with this phone's signature, and only for the words shown here.
private struct Question: View {
    let message: ChatMessage
    let tool: ChatMessage.Tool
    let answer: (Bool, String?) -> Void
    @Environment(Mac.self) private var mac
    @State private var scanning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(message.choices == nil ? "The Mac asks before it goes on" : "Choose an image model", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
            Text(verbatim: tool.name).font(.footnote.monospaced())
            // All of it, however long: the yes is for every word the Mac sent. What does not fit scrolls.
            ViewThatFits(in: .vertical) {
                words
                ScrollView { words }
            }
            .frame(maxHeight: 320)
            if !mac.hands {
                Text("Amsi Lab has restarted since this phone was paired. Scan a new code on the Mac to answer.").font(.footnote).foregroundStyle(.secondary)
                Button("Scan a new code") { scanning = true }.buttonStyle(.bordered)
            } else if let choices = message.choices {
                ForEach(choices) { choice in
                    Button(choice.name) { answer(true, choice.id) }.buttonStyle(.bordered)
                }
                Button("Cancel", role: .cancel) { answer(false, nil) }
            } else {
                HStack {
                    Button("Refuse", role: .destructive) { answer(false, nil) }.buttonStyle(.bordered)
                    Button("Allow") { answer(true, nil) }.buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.5), lineWidth: 0.75))
        .sheet(isPresented: $scanning) { PairView(done: { scanning = false }) }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !tool.arguments.isEmpty { Text(verbatim: tool.arguments).font(.caption.monospaced()).foregroundStyle(.secondary) }
            if !message.text.isEmpty { Text(verbatim: message.text).font(.callout) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A file of the Mac: a picture is shown, anything else opens in the system's own viewer, where it can be shared.
struct MacFile: View {
    let file: ChatMessage.Named
    let path: String
    @Environment(Mac.self) private var mac
    @State private var image: UIImage?
    @State private var opened: URL?
    @State private var loading = false
    @State private var problem = ""

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 280, maxHeight: 280).clipShape(RoundedRectangle(cornerRadius: 8))
                    .onTapGesture { Task { await open() } }
                    .accessibilityLabel(Text(verbatim: file.name))
                    .accessibilityAddTraits(.isButton)
            } else {
                Button { Task { await open() } } label: {
                    HStack(spacing: 8) {
                        if loading { ProgressView().controlSize(.small) } else { Image(systemName: file.type.hasPrefix("audio") ? "waveform" : file.type.hasPrefix("video") ? "film" : "doc") }
                        Text(verbatim: file.name).lineLimit(1)
                    }
                    .font(.footnote)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .panel()
                }
                .buttonStyle(.plain)
            }
            if !problem.isEmpty { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .quickLookPreview($opened)
        .task(id: path) {
            guard file.type.hasPrefix("image"), image == nil, let data = try? await fetch() else { return }
            image = UIImage(data: data)
        }
    }

    private func fetch() async throws -> Data { try await mac.data(mac.request("GET", path)).0 }

    /// Brings the file to the phone, under its own name, and shows it.
    private func open() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            opened = try await mac.download(path, named: file.name)
            problem = ""
        } catch { problem = error.localizedDescription }
    }
}
