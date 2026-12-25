import SwiftUI

private func memorySize(_ bytes: Int64?) -> String {
    guard let bytes else { return "—" }
    let amount = Double(bytes) / 1_073_741_824
    return amount.formatted(.number.precision(.fractionLength(0...2))) + " GiB"
}

private struct MemoryLine: View {
    let value: AmsiMemory

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let budget = value.budgetBytes, budget > 0 {
                ProgressView(value: Double(min(budget, value.reservedBytes ?? 0)), total: Double(budget))
                    .tint(value.pressure == "normal" ? .accentColor : .orange)
            }
            Text("\(memorySize(value.capacityBytes)) available for new work · \(memorySize(value.reservedBytes)) reserved · \(memorySize(value.budgetBytes)) MLX limit")
            Text("\(memorySize(value.physicalBytes)) installed · \(value.activeCount ?? 0) active · \(value.pressure.uiLocalized)")
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}

struct AmsiRouteBadge: View {
    let modelID: String
    private var network: AmsiNetwork { .shared }
    @State private var placement: AmsiPlacement?
    @State private var warning: String?

    private var label: String {
        if let warning { return warning }
        guard let placement else { return String(localized: "Checking Macs…") }
        switch placement.mode {
        case "peer": return network.paired[placement.device ?? ""] ?? String(localized: "Other Mac")
        case "split": return String(localized: "Distributed · \(placement.ranks.count) Macs")
        case "local": return String(localized: "This Mac")
        default: return placement.reason ?? String(localized: "Unavailable")
        }
    }

    var body: some View {
        if network.enabled {
            Label(label, systemImage: warning == nil ? "point.3.connected.trianglepath.dotted" : "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(warning == nil ? Color.secondary : .orange)
                .lineLimit(1)
                .help(label)
                .task(id: modelID + ":" + String(network.generation)) {
                    do {
                        let value = try await network.preview(modelID)
                        try Task.checkCancellation()
                        placement = value
                        warning = value.reason?.uiLocalized
                    } catch { if !Task.isCancelled { warning = error.localizedDescription } }
                }
        }
    }
}

struct ClusterPanel: View {
    @Bindable var model: NativModel
    private var network: AmsiNetwork { .shared }
    @State private var repo = "mlx-community/GLM-4.7-Flash-4bit"
    @State private var plan: AmsiPlacement?
    @State private var planning = false
    @State private var problem: String?
    @State private var showApproval = false
    @State private var billions = 1000
    @State private var bits = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("MLX over Tailscale", systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
                Spacer()
                Button("Refresh") { network.refresh(model, configure: true) }.disabled(!model.isRunning)
            }
            if let memory = network.memory {
                MemoryLine(value: memory)
                HStack {
                    Text("Idle models leave memory after 15 minutes. Files stay on disk.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Unload idle models") {
                        Task {
                            await network.unload()
                            network.refresh(model, configure: true)
                        }
                    }
                }
            }
            if !model.isRunning {
                Text("Start the local server to view memory and paired Macs.").font(.caption)
            }
            Divider()
            Toggle("Share models with my paired Macs", isOn: Binding(
                get: { network.enabled }, set: { network.setEnabled($0, on: model) }
            ))
            Text("Pair on both Macs. Inference sends the requested input to the selected Macs. They can use your installed models and request the files needed for their layers.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let issue = network.issue { warning(issue) }
            if network.enabled {
                devices
                Divider()
                destination
                DisclosureGroup("Plan a distributed chat model") { planner.padding(.top, 8) }
            }
            DisclosureGroup("Estimate model capacity") { calculator.padding(.top, 8) }
        }
        .textSelection(.disabled)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .task(id: model.isRunning) {
            guard model.isRunning else { return }
            network.refresh(model, configure: true)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                if !network.enabled { network.refresh(model, visible: true) }
            }
        }
    }

    @ViewBuilder private var devices: some View {
        ForEach(network.devices.sorted { $0.name < $1.name }) { device in
            Divider()
            HStack {
                Image(systemName: "laptopcomputer")
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: device.name).fontWeight(.medium)
                    Text(verbatim: device.ips.joined(separator: "  ·  ")).font(.caption.monospaced()).textSelection(.enabled)
                }
                Spacer()
                if network.paired[device.id] != nil {
                    if device.catalog != nil {
                        Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Text(device.online ? "Waiting for pairing" : "Offline").foregroundStyle(.secondary)
                    }
                    Button("Revoke", role: .destructive) { network.remove(device.id, on: model) }
                } else {
                    Button("Pair") { network.pair(device, on: model) }
                }
            }
            if let catalog = device.catalog {
                MemoryLine(value: catalog.memory)
                DisclosureGroup("\(catalog.models.count + catalog.media.count) models · Amsi Lab \(catalog.version)") {
                    let names = catalog.models.map(\.id) + catalog.media
                    ForEach(names.sorted(), id: \.self) { name in
                        Text(verbatim: name).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        ForEach(network.paired.keys.filter { id in !network.devices.contains { $0.id == id } }.sorted(), id: \.self) { id in
            HStack {
                Text(verbatim: network.paired[id] ?? id)
                Spacer()
                Text("Offline").foregroundStyle(.secondary)
                Button("Revoke", role: .destructive) { network.remove(id, on: model) }
            }
        }
        if network.devices.isEmpty && network.paired.isEmpty {
            Text("No other Macs found on this Tailscale account.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Run inference on", selection: Binding(
                get: { network.selection }, set: { network.select($0, on: model) }
            )) {
                Text("Automatic").tag("auto")
                Text("This Mac").tag("local")
                ForEach(network.paired.keys.sorted(), id: \.self) { id in
                    Text(verbatim: network.paired[id] ?? id).tag(id)
                    Text("\(network.paired[id] ?? id) · local when offline").tag("prefer:" + id)
                }
                Text("Distributed chat").tag("split")
            }
            if let id = network.preferredID {
                let name = network.paired[id] ?? id
                Group {
                    if !network.checkedDestination {
                        Label("Checking Macs…", systemImage: "network")
                    } else if network.target == "local" {
                        Label("\(name) is offline. Using models on this Mac.", systemImage: "laptopcomputer")
                    } else {
                        Label("All model requests run on \(name).", systemImage: "checkmark.circle")
                    }
                }.font(.caption).foregroundStyle(.secondary)
                Picker("Offline chat model", selection: Binding(
                    get: { network.offlineChoice }, set: { network.chooseOfflineChat($0, on: model) }
                )) {
                    Text("Smallest installed model").tag("")
                    ForEach(network.offlineModels, id: \.repoID) { entry in
                        Text(verbatim: entry.displayName).tag(entry.repoID)
                    }
                }
                Text("If the selected chat model is missing here, use this model until the preferred Mac reconnects.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Automatic tries this Mac, then a paired Mac, then a layer split. Only supported chat models can split. Other tasks run on one Mac.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var planner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Hugging Face model ID", text: $repo).textFieldStyle(.roundedBorder)
                    .onChange(of: repo) { _, _ in plan = nil; problem = nil }
                Button("Check split") {
                    let input = repo
                    planning = true
                    plan = nil
                    problem = nil
                    Task {
                        defer { planning = false }
                        do {
                            let placement = try await network.preview(input, manual: true)
                            if input == repo { plan = placement }
                        } catch { problem = error.localizedDescription }
                    }
                }.disabled(planning || !model.isRunning || repo.isEmpty)
                if planning { ProgressView().controlSize(.small) }
            }
            Text("Checks 4,096 tokens using checkpoint metadata. No model weights are loaded.").font(.caption).foregroundStyle(.secondary)
            if let problem { warning(problem) }
            if let plan {
                if let reason = plan.reason { warning(reason.uiLocalized) }
                ForEach(plan.ranks) { rank in
                    let name = network.devices.first { d in d.ips.contains { rank.node?.contains($0) == true } }?.name
                    Text("\(name ?? String(localized: "This Mac")) · layers \(rank.startLayer)–\(rank.endLayer - 1) · \(memorySize(rank.estimatedBytes)) RAM · \(memorySize(rank.fileBytes)) files")
                        .font(.caption.monospacedDigit())
                }
                if let revision = plan.revision, plan.mode == "split" {
                    Text(verbatim: revision).textSelection(.enabled).font(.caption.monospaced())
                    if network.grants[plan.repo] != revision && (plan.downloadBytes ?? 0) > 0 {
                        Button("Allow missing files on first use…") { showApproval = true }
                            .confirmationDialog("Allow this revision from Hugging Face?", isPresented: $showApproval) {
                                Button("Allow download") { network.allow(plan, on: model) }
                            } message: {
                                Text("\(plan.repo) · up to \(memorySize(plan.downloadBytes ?? plan.ranks.compactMap(\.fileBytes).reduce(0, +))) of model files. Approval stays active for this revision until revoked.")
                            }
                    }
                }
            }
            ForEach(network.grants.keys.sorted(), id: \.self) { id in
                HStack {
                    Text(verbatim: id).font(.caption).textSelection(.enabled)
                    Spacer()
                    Button("Revoke download") { network.forget(id, on: model) }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var calculator: some View {
        let raw = Int64(max(0, min(1_000_000, billions))) * 1_000_000_000 * Int64(bits) / 8
        let capacity = (network.memory?.capacityBytes ?? 0) + network.devices.compactMap { $0.catalog?.memory.capacityBytes }.reduce(0, +)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Billions of parameters")
                TextField("Billions", value: $billions, format: .number.grouping(.never)).frame(width: 80)
                Picker("Bits", selection: $bits) {
                    ForEach([2, 3, 4, 6, 8, 16], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }.frame(width: 105)
            }
            Text("\(memorySize(raw)) minimum weights · \(memorySize(capacity)) available across connected Macs")
            if capacity < raw {
                warning(String(localized: "At least \(memorySize(raw - capacity)) more memory needed."))
            }
            Text("The actual requirement also includes quantization scales, shared layers, context and temporary buffers.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
    }
}
