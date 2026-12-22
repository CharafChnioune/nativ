import SwiftUI
import WebKit

/// The open document on the left, the chat with the agents on the right.
struct DocumentWorkspaceView: View {
    @Bindable var store: DocumentStudioStore
    @State private var message = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        if let draft = store.document {
            VStack(spacing: 0) {
                header(draft)
                Divider()
                HSplitView {
                    DocumentPreview(draft: draft)
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    chat(draft)
                        .frame(minWidth: 300, idealWidth: 380, maxWidth: 520, maxHeight: .infinity)
                }
            }
            .onAppear { isTyping = true }
        }
    }

    private func header(_ draft: DocumentDraft) -> some View {
        HStack(spacing: 12) {
            Button {
                store.selectedID = nil
            } label: {
                Label("Documents", systemImage: "chevron.left")
            }
            .buttonStyle(.borderless)
            Divider().frame(height: 17)
            VStack(alignment: .leading, spacing: 0) {
                Text(draft.title).font(.headline).lineLimit(1)
                Text(draft.templateName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let role = store.busy, store.busyDocument == draft.id {
                ProgressView().controlSize(.small)
                Text(Self.activity(of: role)).font(.callout).foregroundStyle(.secondary)
                if store.tokens > 0 {
                    Text("\(store.tokens.formatted()) tokens").font(.callout).monospacedDigit().foregroundStyle(.tertiary)
                }
                Button("Stop") { store.stop() }
            }
            Button("Listen along") { store.startListening() }
                .disabled(store.listening != nil || store.listeningStarting)
                .help("Records the meeting on this Mac, both sides, and builds the document from what is said")
            Button("Finish document") { store.finish() }
                .disabled(store.busyDocument != nil)
                .help("The Editor checks the whole document against the template")
            exportMenu(draft)
            Button(Self.saveTitle(draft.format)) { store.saveAs() }
                .help(draft.format == .questionnaire ? Text("In Forms, choose Quick import and pick this file") : Text(verbatim: ""))
            Button(Self.openTitle(draft.format)) { store.openFile() }
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private func chat(_ draft: DocumentDraft) -> some View {
        VStack(spacing: 0) {
            if let listening = store.listening, listening.document == draft.id {
                // In view for as long as the app listens.
                HStack(spacing: 8) {
                    Image(systemName: store.listeningPaused ? "pause.circle.fill" : "record.circle.fill")
                        .foregroundStyle(.red)
                    Text(
                        !listening.meeting
                            ? "Listening to your microphone"
                            : store.listeningPaused ? "Listening is paused" : "Listening along with the meeting"
                    )
                    .font(.callout.weight(.medium))
                    Spacer()
                    if listening.meeting {
                        Button(store.listeningPaused ? "Resume" : "Pause") { store.toggleListeningPause() }
                    }
                    Button("Update now") { store.updateNow() }
                        .help("The Writer puts what was said so far in the document")
                    Button("Stop listening") { store.stopListening() }
                }
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.10))
                Divider()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if draft.messages.isEmpty {
                            Text("Tell what the document is about, or paste your notes. The Writer puts it in the right sections, the Designer adds tables, charts and diagrams, and the Editor checks the whole when you choose Finish document.")
                                .foregroundStyle(.secondary)
                                .font(.callout)
                        }
                        if !draft.questions.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Open questions").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                ForEach(draft.questions) { question in
                                    Text("• " + question.text).font(.callout).textSelection(.enabled)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        ForEach(draft.messages) { message in
                            bubble(message).id(message.id)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(14)
                }
                .onChange(of: draft.messages.count) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
                // A bubble that grows while someone speaks.
                .onChange(of: draft.messages.last?.text.count) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message to the team", text: $message, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($isTyping)
                    .onSubmit(send)
                Button {
                    if store.listening == nil { store.startSpeaking() } else { store.stopListening() }
                } label: {
                    Label(
                        store.listening == nil ? "Speak" : "Stop listening",
                        systemImage: store.listening == nil ? "mic.circle" : "mic.circle.fill"
                    )
                    .labelStyle(.iconOnly).font(.title2)
                }
                .buttonStyle(.borderless)
                .disabled(store.listeningStarting || (store.listening != nil && store.listening?.document != draft.id))
                .help("Speak to the team: what you say is written out and put in the document")
                Button(action: send) {
                    Label("Send", systemImage: "arrow.up.circle.fill").labelStyle(.iconOnly).font(.title2)
                }
                .buttonStyle(.borderless)
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(12)
        }
        .background(Color.nativMainContentBackground)
    }

    /// A model answers with **bold**. Only such marks inside a line are read, and a link is shown as plain text.
    private static func styled(_ text: String) -> AttributedString {
        guard var styled = try? AttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return AttributedString(text) }
        styled.link = nil
        return styled
    }

    @ViewBuilder
    private func bubble(_ message: DocumentDraft.Message) -> some View {
        switch message.role {
        case .user:
            Text(message.text)
                .textSelection(.enabled)
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 11))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .others:
            VStack(alignment: .leading, spacing: 2) {
                Text("Others").font(.caption2).foregroundStyle(.secondary)
                Text(message.text).textSelection(.enabled)
            }
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            .frame(maxWidth: .infinity, alignment: .leading)
        case .assistant:
            Text(Self.styled(message.text))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .activity:
            Text(message.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func send() {
        let text = message
        message = ""
        store.send(text)
    }

    /// Only what this document holds is offered.
    @ViewBuilder
    private func exportMenu(_ draft: DocumentDraft) -> some View {
        let numbers = !ExcelExport.datasets(of: draft).isEmpty
        let charts = !draft.diagrams(["flowchart", "graph"]).isEmpty
        let planning = !draft.diagrams(["gantt"]).isEmpty
        if numbers || charts || planning {
            Menu("Export") {
                if numbers {
                    Button("Numbers as Excel…") { store.exportNumbers() }
                        .help("The tables, charts and planning as a workbook, for Power BI")
                }
                if charts { Button("Flowcharts as Visio…") { store.exportVisio() } }
                if planning { Button("Planning as Project…") { store.exportProject() } }
            }
            .fixedSize()
        }
    }

    private static func saveTitle(_ format: DocumentTemplate.Format) -> LocalizedStringKey {
        switch format {
        case .word: "Save as Word…"
        case .powerPoint: "Save as PowerPoint…"
        case .excel, .excelMacro: "Save as Excel…"
        case .questionnaire: "Save for Forms…"
        }
    }

    private static func openTitle(_ format: DocumentTemplate.Format) -> LocalizedStringKey {
        switch format {
        case .word, .questionnaire: "Open in Word"
        case .powerPoint: "Open in PowerPoint"
        case .excel, .excelMacro: "Open in Excel"
        }
    }

    static func activity(of role: DocumentAgentRole) -> String {
        switch role {
        case .writer: String(localized: "The Writer is writing…")
        case .designer: String(localized: "The Designer looks for tables and charts…")
        case .editor: String(localized: "The Editor checks the document…")
        }
    }
}

/// The draft as a page, drawn by the bundled page in a web view that loads nothing from a network.
private struct DocumentPreview: NSViewRepresentable {
    let draft: DocumentDraft

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let view = DocumentVisualRenderer.makeWebView(delegate: context.coordinator)
        context.coordinator.view = view
        if let page = DocumentVisualRenderer.page {
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.show(draft)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var view: WKWebView?
        private var isLoaded = false
        private var shown: DocumentDraft?
        private var wanted: DocumentDraft?

        func show(_ draft: DocumentDraft) {
            var content = draft
            // The page shows the document, not the chat, and not the slides that are left out.
            content.messages = []
            content.sections.removeAll { $0.leftOut == true }
            guard content != shown else { return }
            wanted = content
            draw()
        }

        private func draw() {
            guard isLoaded, let view, let draft = wanted,
                let object = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(draft))
            else { return }
            shown = draft
            wanted = nil
            let texts = ["empty": String(localized: "not filled in yet")]
            view.callAsyncJavaScript(
                "return await renderDocument(draft, texts)", arguments: ["draft": object, "texts": texts],
                in: nil, in: .page, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            DocumentVisualRenderer.allows(navigationAction) ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoaded = true
            if wanted == nil { wanted = shown }
            shown = nil
            draw()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            isLoaded = false
            webView.reload()
        }
    }
}
