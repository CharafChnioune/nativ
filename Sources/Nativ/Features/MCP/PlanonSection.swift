import AppKit
import NativServerKit
import SwiftUI

struct PlanonSection: View {
    var model: NativModel
    @State private var opened = false
    private var server: MCPServerConfig? {
        model.settings.mcpServers.first { $0.name == "Planon" }
    }
    private var client: PlanonClient? { server.flatMap { try? PlanonClient(server: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Vastgoed in Chrome", systemImage: "building.2")
                Spacer()
                if client != nil {
                    Button("Portefeuille en rapporten") { opened = true }.buttonStyle(.borderedProminent)
                }
            }
            Text("Alleen lezen. Vraag in de chat bijvoorbeeld om een pandrapport met bronnen, resterende levensduur en openstaande meldingen.")
                .foregroundStyle(.secondary).font(.callout)
        }
        .padding(.vertical, 8)
        .sheet(isPresented: $opened) {
            if let client { PlanonDashboard(client: client, model: model) }
        }
    }
}

private struct PlanonDashboard: View {
    var client: PlanonClient
    var model: NativModel
    @State private var draft = ""
    @State private var question = ""
    @State private var picks = ""
    @State private var answer: PlanonClient.Answer?
    @State private var generating = false
    @Environment(\.dismiss) private var dismiss
    @State private var status: PlanonClient.Status?
    @State private var document: PlanonClient.Report?
    @State private var selected = ""
    @State private var query = ""
    @State private var filter = ""
    @State private var table = "Signalen"
    @State private var error: String?
    @State private var busy = false
    @State private var removing: PlanonClient.Property?
    @State private var serial = 0
    @State private var pollFailed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Planon", systemImage: "building.2").font(.title2.bold())
                Text("Alleen lezen").foregroundStyle(.secondary)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Sluiten") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            HSplitView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        controls
                    }.padding()
                }.frame(minWidth: 250, idealWidth: 280, maxWidth: 370)
                VStack(alignment: .leading) {
                    if let document, document.code == selected {
                        reportView(document)
                    } else {
                        ContentUnavailableView("Pandrapport", systemImage: "building.2",
                            description: Text(status?.connected == true
                                ? "Kies een object en start een controle. Bevestigde gegevens verschijnen hier vanzelf."
                                : "Open Planon in Chrome en controleer de aanmelding."))
                    }
                }.padding().frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Circle().fill(status?.connected == true ? Color.green : Color.secondary).frame(width: 8)
                Text(error ?? status?.note ?? "Verbinding controleren…").font(.callout)
                Spacer()
                Button("Vernieuwen") { Task { await refresh() } }
            }.padding(10)
        }
        .frame(minWidth: 905, idealWidth: 1040, minHeight: 575, idealHeight: 710)
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .task(id: [question, document?.version ?? ""]) {
            answer = nil
            picks = ""
            generating = false
            guard let report = document, !question.isEmpty else { return }
            await compose(report, question)
        }
        .alert(item: $removing) { property in
            Alert(title: Text("Lokale historie van \(property.code) verwijderen?"),
                  message: Text("Het pand verdwijnt uit jouw portefeuille. In Planon blijft alles ongewijzigd."),
                  primaryButton: .destructive(Text("Verwijder lokaal")) {
                      act("forget", ["code": property.code, "confirm": property.code])
                  }, secondaryButton: .cancel())
        }
    }

    @ViewBuilder private var controls: some View {
        if let status, status.connected {
            Text("Pand zoeken").font(.headline)
            HStack {
                TextField("Naam, straat of code", text: $query).onSubmit { search() }
                Button("Zoek") { search() }.disabled(query.isEmpty || busy)
            }
            ForEach(status.candidates) { p in
                VStack(alignment: .leading) {
                    Text(p.code + " · " + p.name).textSelection(.enabled)
                    if let kind = p.kind { Text(kind).font(.caption).foregroundStyle(.secondary) }
                    HStack {
                        Button("Eenmalig") { select(p.code); act("sync", ["code": p.code]) }
                        if !status.properties.contains(where: { $0.code == p.code }) {
                            Button("Volgen") { select(p.code); act("choose", ["code": p.code, "confirm": p.code]) }
                        }
                    }
                }
            }
            Divider()
            Text("Mijn portefeuille").font(.headline)
            ForEach(status.properties) { p in
                HStack {
                    Button(p.code + " · " + p.name) { select(p.code) }
                        .buttonStyle(.plain).foregroundStyle(selected == p.code ? Color.accentColor : Color.primary)
                    Spacer()
                    Button { removing = p } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                        .help("Uit portefeuille verwijderen")
                }
            }
            ForEach(status.available.filter { code in !status.properties.contains { $0.code == code } }, id: \.self) { code in
                Button("Tijdelijk · " + code) { select(code) }
            }
            if !status.properties.isEmpty { Button("Controleer portefeuille") { act("all") } }
            Divider()
            Text("Voortgang").font(.headline)
            ForEach(Array(status.jobs.reversed().prefix(12))) { job in
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.code + " · " + job.status).font(.subheadline.bold())
                    Text(job.label).font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: Double(job.done), total: Double(job.total))
                    if ["bezig", "wacht"].contains(job.status) {
                        HStack {
                            Button("Pauze") { act("pause", ["task": job.task]) }
                            Button("Stop") { act("cancel", ["task": job.task]) }
                        }
                    } else if job.status == "onderbroken" {
                        Button("Hervat") { act("resume", ["task": job.task]) }
                    }
                }
            }
        } else {
            Text("Wachten op Chrome").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func reportView(_ report: PlanonClient.Report) -> some View {
        Text(report.code + " · " + report.name).font(.title2.bold())
        Text(report.state + " · " + report.checked).font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("Actualiseren") { act("sync", ["code": report.code]) }
            Spacer()
            ForEach(["pdf","docx","xlsx"], id: \.self) { ext in
                Button(ext.uppercased()) { export(report, ext) }
            }
        }.disabled(busy)
        HStack {
            TextField("Vraag over dit pand, bijvoorbeeld wanneer installaties aflopen", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { question = draft }
            if generating { ProgressView().controlSize(.small) }
            Button("Vraag Amsi Lab") { question = draft }
                .disabled(draft.isEmpty || generating)
            if !question.isEmpty {
                Button("Wis") { question = ""; draft = "" }
            }
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if let answer, answer.version == report.version {
                    Text(question).font(.headline)
                    if answer.lines.isEmpty { Text("Geen aantoonbaar antwoord in deze selectie.") }
                    ForEach(answer.lines.indices, id: \.self) { i in Text(answer.lines[i]).textSelection(.enabled) }
                    Divider()
                }
                ForEach(report.summary, id: \.self) { line in Text(line).textSelection(.enabled) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(minHeight: 75, maxHeight: 165)
        Divider()
        HStack {
            Picker("Onderdeel", selection: $table) {
                ForEach(report.tables.keys.sorted(), id: \.self) { key in
                    Text("\(key) (\(report.tables[key]?.count ?? 0))").tag(key)
                }
            }.labelsHidden()
            TextField("Filter op bron, code of tekst", text: $filter)
        }
        let headers = report.headers[table] ?? []
        let rows = (report.tables[table] ?? []).filter { row in
            filter.isEmpty || row.contains { $0.text.localizedCaseInsensitiveContains(filter) }
        }
        if rows.isEmpty {
            Text("Geen bevestigde regels in deze selectie. Bekijk ook de dekking.").foregroundStyle(.secondary)
            Spacer()
        } else {
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(rows.indices, id: \.self) { i in
                            line(rows[i].map(\.text)).textSelection(.enabled)
                            Divider()
                        }
                    } header: {
                        line(headers).fontWeight(.semibold).background(.regularMaterial)
                    }
                }
            }.id(table)
        }
        Text("Versie " + report.version).foregroundStyle(.secondary).font(.caption.monospaced())
    }

    private func line(_ cells: [String]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(cells.indices, id: \.self) { i in
                Text(cells[i]).frame(width: i == 0 ? 110 : i == 2 ? 300 : 170, alignment: .leading)
            }
        }.padding(.vertical, 6)
    }

    private func search() {
        guard !query.isEmpty else { return }
        act("search", ["query": query])
    }

    private func select(_ code: String) {
        selected = code
        draft = ""
        question = ""
        document = nil
        filter = ""
        table = "Signalen"
        Task { await refresh() }
    }

    private func refresh() async {
        serial += 1
        let latest = serial
        do {
            let next = try await client.request("status", as: PlanonClient.Status.self)
            guard latest == serial, !Task.isCancelled else { return }
            if status?.session != next.session || !next.connected {
                document = nil
                selected = ""
                filter = ""
                query = ""
                draft = ""
                question = ""
            }
            status = next
            if pollFailed { pollFailed = false; self.error = nil }
            if selected.isEmpty { selected = next.available.first ?? "" }
            guard next.connected, next.available.contains(selected) else { document = nil; return }
            if document?.revision != next.revision || document?.code != selected {
                let report = try await client.request("report", ["code": selected], as: PlanonClient.Report.self)
                guard latest == serial, report.code == selected else { return }
                document = report
            }
        } catch {
            if latest == serial { status = nil; document = nil; pollFailed = true; self.error = error.localizedDescription }
        }
    }

    private func act(_ action: String, _ args: [String: String] = [:]) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { _ = try await client.request(action, args, as: PlanonClient.OK.self) }
            catch { self.error = error.localizedDescription }
            await refresh()
        }
    }

    private func compose(_ report: PlanonClient.Report, _ prompt: String) async {
        let settings = model.settings
        guard let modelID = settings.languageModelID,
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(settings.serverBaseURL.host ?? "") else {
            error = "Kies een lokaal chatmodel in Amsi Lab."
            return
        }
        generating = true
        defer { if !Task.isCancelled { generating = false } }
        do {
            let args = ["code": report.code, "version": report.version, "question": prompt]
            let input = try await client.request("editor", args, as: PlanonClient.Evidence.self)
            try Task.checkCancellation()
            let evidence = try JSONEncoder().encode(input.evidence)
            let local = NativChatClient(baseURL: settings.serverBaseURL, apiKey: settings.serverAPIKey,
                idleTimeout: settings.chatResponseTimeout.idleTimeout,
                resourceTimeout: settings.chatResponseTimeout.resourceTimeout)
            let completion = try await local.completeChat(MLXChatCompletionRequest(
                model: modelID, messages: [
                    MLXChatMessage(role: "system", content: input.system),
                    MLXChatMessage(role: "user", content: prompt + "\n" + String(decoding: evidence, as: UTF8.self))
                ], maxTokens: 650, temperature: 0, topK: 0, topP: 1, minP: 0, enableThinking: false))
            try Task.checkCancellation()
            let ids = try PlanonClient.parseChoice(completion.content)
            let result = try await client.request("compose", args.merging(["picks": ids]) { _, new in new },
                as: PlanonClient.Answer.self)
            guard !Task.isCancelled, result.version == document?.version, prompt == question else { return }
            picks = ids
            answer = result
            error = nil
        } catch {
            if !Task.isCancelled { self.error = "Bronselectie niet beschikbaar. Controleer het lokale model en de gegevensstand." }
        }
    }

    private func export(_ report: PlanonClient.Report, _ ext: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Planon-\(report.version).\(ext)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                var args = ["code": report.code, "format": ext, "version": report.version]
                if report.version == answer?.version {
                    args["question"] = question
                    args["picks"] = picks
                }
                let file = try await client.request("export", args, as: PlanonClient.File.self)
                guard file.version == report.version, selected == report.code else { return }
                try file.data.write(to: url, options: .atomic)
            } catch { self.error = error.localizedDescription }
        }
    }
}
