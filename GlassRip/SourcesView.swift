import SwiftUI

/// Settings › Sources: HTTPS sources the computer asks for a song's audio. The computer keeps their manifest
/// URLs, which can contain a personal key. The app sends a URL once, never stores it, and never gets it back.
struct SourcesView: View {
    let model: AppModel
    @State private var list: SourceList?
    @State private var problem: Notice?
    @State private var isBusy = false
    @State private var isAdding = false
    @State private var removing: AudioSource?

    var body: some View {
        Form {
            if let problem {
                Section { NoticeView(notice: problem) }
            }
            if let list {
                if list.sources.count > 1 {
                    Section {
                        ForEach(list.sources) { source in
                            let place = (list.sources.firstIndex(of: source) ?? 0) + 1
                            HStack {
                                Text("\(place). \(source.name)")
                                    .foregroundStyle(source.enabled ? .primary : .secondary)
                                Spacer()
                                Image(systemName: "line.3.horizontal")
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAction(named: "Move up") { move(source, to: place - 2) }
                            .accessibilityAction(named: "Move down") { move(source, to: place) }
                        }
                        .onMove { from, to in
                            var ids = list.sources.map(\.id)
                            ids.move(fromOffsets: from, toOffset: to)
                            order(ids)
                        }
                    } header: {
                        Text("Priority")
                    } footer: {
                        Text("Touch and hold a source, then drag it. Your computer asks them from the top down and moves on when one doesn't have the song or fails. A file in your music folder still comes first.")
                    }
                }

                if !list.sources.isEmpty {
                    Section {
                        ForEach(list.sources) { source in
                            SourceRow(source: source, isBusy: isBusy,
                                      rename: { name in change { try await $0.updateSource(source.id, name: name) } },
                                      enable: { on in change { try await $0.updateSource(source.id, enabled: on) } },
                                      test: { change(reloadOnFailure: true) { try await $0.testSource(source.id) } },
                                      remove: { removing = source })
                        }
                    }
                }

                Section {
                    Button("Add HTTPS Source", systemImage: "plus") { isAdding = true }
                } footer: {
                    if list.sources.isEmpty {
                        Text("A source is an address of your own that your computer asks for a song's audio. GlassRip comes with none, and plays from JioSaavn and YouTube Music without one.")
                    }
                }

                if !list.sources.isEmpty {
                    Section {
                        Picker("When you play", selection: Binding(
                            get: { list.mode },
                            set: { mode in change { try await $0.setSourceMode(mode) } }
                        )) {
                            Text("Fast Start").tag("fast")
                            Text("Lossless Preferred").tag("lossless")
                        }
                        .disabled(isBusy)
                    } footer: {
                        Text("Fast Start waits up to 3 seconds for a source, and not at all if the usual audio is ready. The source's copy is still finished on the computer for the next time. Lossless Preferred waits up to 30 seconds. Sources are used only when Settings › Lossless allows it on the current network.")
                    }
                }
            } else if problem == nil {
                Section { ProgressView().frame(maxWidth: .infinity).accessibilityLabel("Loading sources") }
            }
        }
        .navigationTitle("Sources")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .refreshable { await reload() }
        .sheet(isPresented: $isAdding) {
            AddSourceView(model: model) { list = $0 }
        }
        .confirmationDialog("Remove \(removing?.name ?? "this source")?", isPresented: Binding(
            get: { removing != nil },
            set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { source in
            Button("Remove", role: .destructive) { change { try await $0.removeSource(source.id) } }
        } message: { _ in
            Text("The computer forgets its URL. Audio it already prepared from it is kept, and songs saved on this iPhone stay.")
        }
    }

    private func move(_ source: AudioSource, to index: Int) {
        var ids = list?.sources.map(\.id) ?? []
        guard ids.indices.contains(index), let from = ids.firstIndex(of: source.id) else { return }
        ids.swapAt(from, index)
        order(ids)
    }

    /// Shows the new order at once; the computer's answer then says how it really is.
    private func order(_ ids: [String]) {
        guard !isBusy else { return }
        list?.sources.sort { (ids.firstIndex(of: $0.id) ?? 0) < (ids.firstIndex(of: $1.id) ?? 0) }
        change(reloadOnFailure: true) { try await $0.orderSources(ids) }
    }

    private func reload() async {
        do {
            list = try await model.reach { try await $0.sources() }.answer
            problem = nil
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            problem = ServerClient.describe(error)
        }
    }

    /// Runs a change on the computer and shows its answer: the whole list as it is now.
    private func change(reloadOnFailure: Bool = false, _ send: @escaping (ServerClient) async throws -> SourceList) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                list = try await model.reach(send).answer
                problem = nil
            } catch {
                if reloadOnFailure { await reload() }  // the source's status says what went wrong
                problem = ServerClient.describe(error)
            }
        }
    }
}

/// One source in a few lines: its name and switch, what and where it is, how it is doing, a test, and Remove.
private struct SourceRow: View {
    let source: AudioSource
    let isBusy: Bool
    let rename: (String) -> Void
    let enable: (Bool) -> Void
    let test: () -> Void
    let remove: () -> Void
    @State private var name = ""

    /// The status with what its color shows on screen.
    private var spokenStatus: String {
        guard source.enabled else { return source.statusText }
        switch source.status?.state {
        case "error": return "Failed. " + source.statusText
        case "limited": return "Limited. " + source.statusText
        default: return source.statusText
        }
    }

    // Every source has the same controls, so VoiceOver hears which source each one belongs to.
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Name", text: $name)
                    .font(.headline)
                    .accessibilityLabel("Source name")
                    .submitLabel(.done)
                    .onSubmit {
                        let new = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if new.isEmpty { name = source.name } else if new != source.name { rename(new) }
                    }
                Toggle("Enabled", isOn: Binding(get: { source.enabled }, set: enable))
                    .labelsHidden()
                    .disabled(isBusy)
                    .accessibilityLabel("Use \(source.name)")
            }
            Text([source.roleName, source.address].compactMap { $0 }.joined(separator: " · "))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("Status: \(source.statusText)")
                .font(.footnote)
                .foregroundStyle(source.status?.state == "error" ? Color.red : .secondary)
                .accessibilityLabel("Status of \(source.name)")
                .accessibilityValue(spokenStatus)
            ViewThatFits(in: .horizontal) {  // one above the other with very large text
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
        }
        .padding(.vertical, 2)
        .onAppear { name = source.name }
        .onChange(of: source.name) { _, new in name = new }
    }

    @ViewBuilder private var buttons: some View {
        Button("Test Connection", systemImage: "antenna.radiowaves.left.and.right", action: test)
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .tint(.blue)
            .disabled(isBusy)
            .accessibilityLabel("Test connection to \(source.name)")
        Button("Remove", systemImage: "trash", role: .destructive, action: remove)
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .tint(.red)
            .disabled(isBusy)
            .accessibilityLabel("Remove \(source.name)")
    }
}

/// Settings › Sources › Add HTTPS Source.
private struct AddSourceView: View {
    let model: AppModel
    let added: (SourceList) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var name = ""
    @State private var suggestedName = ""   // the manifest's, until the user types another
    @State private var notice: Notice?
    @State private var isBusy = false

    private var address: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Manifest URL", text: $url, prompt: Text(verbatim: "https://…/manifest.json"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: url) { notice = nil }
                    TextField("Name", text: $name, prompt: Text("From the manifest"))
                    LabeledContent("Role", value: "Audio Resolver")
                } footer: {
                    Text("Paste your personal manifest URL. It can contain your key, so it is hidden here, kept only on your computer and left out of its logs.")
                }

                Section {
                    Button("Test Connection", systemImage: "antenna.radiowaves.left.and.right") { run(adding: false) }
                        .disabled(isBusy || address.isEmpty)
                    if isBusy { ProgressView().accessibilityLabel("Connecting") }
                    if let notice { NoticeView(notice: notice) }
                }
            }
            .navigationTitle("Add HTTPS Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { run(adding: true) }
                        .disabled(isBusy || address.isEmpty)
                }
            }
        }
    }

    private func run(adding: Bool) {
        isBusy = true
        notice = nil
        let manifestURL = address
        let chosen = name == suggestedName ? "" : name
        Task {
            defer { isBusy = false }
            do {
                if adding {
                    let list = try await model.reach { try await $0.addSource(manifestURL, name: chosen) }.answer
                    added(list)
                    dismiss()
                } else {
                    let manifest = try await model.reach { try await $0.testSource(url: manifestURL) }.answer
                    if name.isEmpty || name == suggestedName { name = manifest.name }
                    suggestedName = manifest.name
                    let offers = (manifest.capabilities ?? []).joined(separator: ", ")
                    notice = Notice(kind: .success, message: "Connected to \(manifest.name).", detail: "Offers " + offers)
                }
            } catch {
                notice = ServerClient.describe(error)
            }
        }
    }
}
