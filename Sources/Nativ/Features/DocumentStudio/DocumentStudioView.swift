import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Documents section: the templates you uploaded, the documents made from them, and the open document.
struct DocumentStudioView: View {
    @Bindable var store: DocumentStudioStore
    @State private var isChoosingTemplate = false
    @State private var isDropTarget = false
    @State private var templateToDelete: DocumentTemplate?
    @State private var documentToDelete: DocumentDraft?

    static let templateTypes = ["docx", "dotx", "pptx", "potx", "xlsx", "xltx", "xlsm"].compactMap { UTType(filenameExtension: $0) }

    var body: some View {
        Group {
            if store.document != nil {
                DocumentWorkspaceView(store: store)
            } else {
                overview
            }
        }
        .padding(.top, 44)
        .alert("Documents", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Documents").font(.largeTitle.weight(.semibold))
                    Text("Draft a document from your own template. Type, speak, or let the app listen along with a meeting: the team fills in the template, with tables, charts and diagrams.")
                        .foregroundStyle(.secondary)
                }
                if let message = store.library.lastErrorMessage {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if let listening = store.listening,
                    let title = store.library.documents.first(where: { $0.id == listening.document })?.title {
                    // In view for as long as the app listens, also when its document is not open.
                    HStack(spacing: 8) {
                        Image(systemName: "record.circle.fill").foregroundStyle(.red)
                        Text("Listening for: \(title)").font(.callout.weight(.medium))
                        Spacer()
                        Button("Open") { store.selectedID = listening.document }
                        Button("Stop listening") { store.stopListening() }
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }
                documents
                templates
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $isChoosingTemplate) {
            NewDocumentSheet(store: store, addTemplate: chooseTemplates)
        }
        .confirmationDialog(
            "Delete this template?", isPresented: Binding(get: { templateToDelete != nil }, set: { if !$0 { templateToDelete = nil } }),
            presenting: templateToDelete
        ) { template in
            Button("Delete template", role: .destructive) { store.deleteTemplate(template.id) }
        } message: { _ in
            Text("Documents made from it keep their own copy and stay as they are.")
        }
        .confirmationDialog(
            "Delete this document?", isPresented: Binding(get: { documentToDelete != nil }, set: { if !$0 { documentToDelete = nil } }),
            presenting: documentToDelete
        ) { document in
            Button("Delete document", role: .destructive) { store.deleteDocument(document.id) }
        } message: { _ in
            Text("The document and its chat are removed from this Mac. Files you saved stay where they are.")
        }
    }

    private var documents: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Your documents").font(.title3.weight(.semibold))
                Spacer()
                Button {
                    isChoosingTemplate = true
                } label: {
                    Label("New document", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            if store.library.documents.isEmpty {
                Text("No documents yet. Start one from a template.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            }
            ForEach(store.library.documents) { document in
                HStack(spacing: 12) {
                    Image(systemName: "doc.richtext").font(.title2).foregroundStyle(.secondary).frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(document.title).fontWeight(.medium).lineLimit(1)
                        Text("\(document.templateName) · \(document.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button("Open") { store.selectedID = document.id }
                    Button(role: .destructive) {
                        documentToDelete = document
                    } label: {
                        // The button's own text names it for VoiceOver; a separate label on it can crash the app.
                        Label("Delete document", systemImage: "trash").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Delete document")
                }
                .padding(12)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { store.selectedID = document.id }
            }
        }
    }

    private var templates: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Templates").font(.title3.weight(.semibold))
                Spacer()
                Button {
                    chooseTemplates()
                } label: {
                    Label("Add template…", systemImage: "square.and.arrow.down")
                }
            }
            Text("Upload the empty template once. The app keeps it, so later you only pick it.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(store.library.templates) { template in
                HStack(spacing: 12) {
                    Image(systemName: "doc.badge.gearshape").font(.title2).foregroundStyle(.secondary).frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(template.name).fontWeight(.medium).lineLimit(1)
                        Text(Self.summary(of: template)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        templateToDelete = template
                    } label: {
                        // The button's own text names it for VoiceOver; a separate label on it can crash the app.
                        Label("Delete template", systemImage: "trash").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Delete template")
                }
                .padding(12)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            }
            Text("Drop a Word, PowerPoint or Excel template here")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(18)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5]))
                        .foregroundStyle(isDropTarget ? Color.accentColor : Color.secondary.opacity(0.5)))
                .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
                    for provider in providers {
                        _ = provider.loadObject(ofClass: URL.self) { url, _ in
                            guard let url else { return }
                            Task { @MainActor in store.addTemplates(from: [url]) }
                        }
                    }
                    return true
                }
        }
    }

    static func summary(of template: DocumentTemplate) -> String {
        if template.format == .questionnaire { return String(localized: "The agents write the questions; Forms imports the file") }
        let outline = template.outline
        if let sheets = outline.sheets {
            let cells = sheets.reduce(0) { $0 + $1.cells.filter { !$0.locked }.count }
            return String(localized: "Tabs: \(sheets.count)") + " · " + String(localized: "Cells to fill in: \(cells)")
        }
        var parts: [String] = []
        if !outline.sections.isEmpty { parts.append(String(localized: "\(outline.sections.count) sections")) }
        if !outline.tables.isEmpty { parts.append(String(localized: "\(outline.tables.count) form tables")) }
        if !outline.fields.isEmpty { parts.append(String(localized: "\(outline.fields.count) fields")) }
        if parts.isEmpty { parts.append(String(localized: "House style without headings")) }
        return parts.joined(separator: " · ")
    }

    private func chooseTemplates() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.templateTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = String(localized: "Choose one or more empty Word, PowerPoint or Excel templates.")
        guard panel.runModal() == .OK else { return }
        store.addTemplates(from: panel.urls)
    }
}

/// Pick a template and name the document.
private struct NewDocumentSheet: View {
    @Bindable var store: DocumentStudioStore
    let addTemplate: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var templateID: UUID?
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New document").font(.title2.weight(.semibold))
            Text("Template").font(.headline)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(store.library.templates + [.questionnaire]) { template in
                        Button {
                            templateID = template.id
                        } label: {
                            HStack {
                                Image(systemName: templateID == template.id ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(templateID == template.id ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(template.name).lineLimit(1)
                                    Text(DocumentStudioView.summary(of: template)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(8)
                            .background(.quaternary.opacity(templateID == template.id ? 0.8 : 0.3), in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(templateID == template.id ? .isSelected : [])
                    }
                }
            }
            .frame(maxHeight: 260)
            if store.library.templates.isEmpty {
                Text("For a Word, PowerPoint or Excel document, add your template first. You upload it once; the app keeps it.")
                    .foregroundStyle(.secondary)
            }
            Text("Title").font(.headline)
            TextField("For example: PID Zonnedak stadhuis", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
            HStack {
                Button("Add template…", action: addTemplate)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Create", action: create)
                    .buttonStyle(.borderedProminent)
                    .disabled(templateID == nil || title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 520)
        .onAppear { templateID = templateID ?? store.library.templates.first?.id ?? DocumentTemplate.questionnaire.id }
        // A template added from here is the one meant.
        .onChange(of: store.library.templates.count) { old, new in if new > old { templateID = store.library.templates.last?.id } }
    }

    private func create() {
        guard let templateID, !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        store.createDocument(templateID: templateID, title: title)
        dismiss()
    }
}
