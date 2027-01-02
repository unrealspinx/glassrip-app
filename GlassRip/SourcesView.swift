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
    /// The source being tested, and how the last test of each one ended: shown on its button for a moment.
    @State private var testing: AudioSource.ID?
    @State private var tested: [AudioSource.ID: Bool] = [:]
    @State private var fading: [AudioSource.ID: Task<Void, Never>] = [:]
    /// The same for the Dolby Atmos check. It can take a minute, so it holds up nothing else.
    @State private var checking: Set<AudioSource.ID> = []
    @State private var checked: [AudioSource.ID: Bool] = [:]
    @State private var fadingChecks: [AudioSource.ID: Task<Void, Never>] = [:]

    var body: some View {
        Form {
            if let problem {
                Section { NoticeView(notice: problem) }
            }
            if let list {
                if list.sources.count > 1 {
                    Section {
                        PriorityRows(sources: list.sources, order: order)
                    } header: {
                        Text("Priority")
                    } footer: {
                        Text("Touch and hold one to move it. Your computer tries your music folder first, then these from the top down.")
                    }
                }

                if !list.sources.isEmpty {
                    Section {
                        ForEach(list.sources) { source in
                            SourceRow(source: source, isBusy: isBusy, isTesting: testing == source.id, tested: tested[source.id],
                                      isChecking: checking.contains(source.id), checked: checked[source.id],
                                      rename: { name in change { try await $0.updateSource(source.id, name: name) } },
                                      enable: { on in change { try await $0.updateSource(source.id, enabled: on) } },
                                      test: { test(source) },
                                      checkAtmos: list.atmosOrder == nil ? nil : { checkAtmos(source) },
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
                    if list.atmosOrder != nil {
                        Section {
                            if list.atmosSources.isEmpty {
                                Text("No sources with Dolby Atmos yet").foregroundStyle(.secondary)
                            } else {
                                PriorityRows(sources: list.atmosSources, order: orderAtmos)
                            }
                        } header: {
                            Text("Dolby Atmos Priority")
                        } footer: {
                            Text("Tap a source's Dolby button to check it: your computer fetches a song from it, and a source that sends Dolby Atmos joins this list. Songs are asked for here first, from the top down. Those without Dolby Atmos play in your normal format. Settings › Dolby Atmos chooses the networks.")
                        }
                    }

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
                        Text("Fast Start waits up to 3 seconds for a source, Lossless Preferred up to 30. A copy that takes longer stays on your computer for later. Sources are used only on networks that Settings allows for Lossless or Dolby Atmos.")
                    }
                }
            } else if problem == nil {
                Section { ProgressView().frame(maxWidth: .infinity).accessibilityLabel("Loading sources") }
            }
        }
        #if DEBUG
        .defaultScrollAnchor(UserDefaults.standard.bool(forKey: "previewScrollEnd") ? .bottom : .top)
        #endif
        .navigationTitle("Sources")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await reload()
            #if DEBUG
            for source in list?.sources ?? [] where UserDefaults.standard.bool(forKey: "previewTests") {  // screenshot workflow
                checkAtmos(source)
                while isBusy { try? await Task.sleep(for: .milliseconds(100)) }
                test(source)
            }
            #endif
        }
        .sensoryFeedback(trigger: tested) { old, now in  // only for the test that just ended
            now.first { old[$0.key] != $0.value }.map { $0.value ? .success : .error }
        }
        .sensoryFeedback(trigger: checked) { old, now in
            now.first { old[$0.key] != $0.value }.map { $0.value ? .success : .error }
        }
        .onChange(of: list) { _, now in if let now { model.sourcesChanged(now) } }
        .refreshable { await reload() }
        .sheet(isPresented: $isAdding) {
            AddSourceView(model: model) { list = $0 }
        }
        .alert("Remove \(removing?.name ?? "this source")?", isPresented: Binding(
            get: { removing != nil },
            set: { if !$0 { removing = nil } }
        ), presenting: removing) { source in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { change { try await $0.removeSource(source.id) } }
        } message: { _ in
            Text("The computer forgets its URL. Audio it already prepared from it is kept, and songs saved on this iPhone stay.")
        }
    }

    /// Shows the new order at once; the computer's answer then says how it really is.
    private func order(_ ids: [String]) {
        guard !isBusy else { return }
        list?.sources.sort { (ids.firstIndex(of: $0.id) ?? 0) < (ids.firstIndex(of: $1.id) ?? 0) }
        change(reloadOnFailure: true) { try await $0.orderSources(ids) }
    }

    private func orderAtmos(_ ids: [String]) {
        guard !isBusy else { return }
        list?.atmosOrder = ids
        change(reloadOnFailure: true) { try await $0.orderAtmosSources(ids) }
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

    private func test(_ source: AudioSource) {
        guard !isBusy else { return }
        fading[source.id]?.cancel()
        testing = source.id
        tested[source.id] = nil
        change(reloadOnFailure: true) {
            try await $0.testSource(source.id)
        } ended: { answered, isFresh in
            testing = nil
            let failed = isFresh && list?.sources.first { $0.id == source.id }?.status?.state == "error"
            tested[source.id] = answered && !failed
            if failed, source.enabled { problem = nil }  // its own line says what went wrong
            fading[source.id] = Task {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { tested[source.id] = nil }
            }
        }
    }

    /// Checks whether a source sends Dolby Atmos; the computer's answer adds it to the list for that, or takes it out.
    private func checkAtmos(_ source: AudioSource) {
        guard checking.insert(source.id).inserted else { return }
        fadingChecks[source.id]?.cancel()
        checked[source.id] = nil
        Task {
            do {
                list = try await model.reach { try await $0.checkAtmos(source.id) }.answer
                problem = nil
                checked[source.id] = list?.sources.first { $0.id == source.id }?.atmos == true
            } catch {
                await reload()
                let state = list?.sources.first { $0.id == source.id }?.status?.state
                let saysWhy = problem == nil && source.enabled && (state == "error" || state == "limited")
                problem = saysWhy ? nil : ServerClient.describe(error)
                checked[source.id] = false
            }
            checking.remove(source.id)
            fadingChecks[source.id] = Task {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { checked[source.id] = nil }
            }
        }
    }

    /// Runs a change on the computer and shows its answer: the whole list as it is now.
    private func change(reloadOnFailure: Bool = false, _ send: @escaping (ServerClient) async throws -> SourceList,
                        ended: @escaping (_ worked: Bool, _ isFresh: Bool) -> Void = { _, _ in }) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                list = try await model.reach(send).answer
                problem = nil
                ended(true, true)
            } catch {
                problem = nil
                if reloadOnFailure { await reload() }  // the source's status says what went wrong
                let isFresh = reloadOnFailure && problem == nil
                problem = ServerClient.describe(error)
                ended(false, isFresh)
            }
        }
    }
}

/// Sources in the order they are asked in, to touch and hold and move.
private struct PriorityRows: View {
    let sources: [AudioSource]
    let order: ([String]) -> Void

    var body: some View {
        ForEach(sources) { source in
            let place = (sources.firstIndex(of: source) ?? 0) + 1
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
            var ids = sources.map(\.id)
            ids.move(fromOffsets: from, toOffset: to)
            order(ids)
        }
    }

    private func move(_ source: AudioSource, to index: Int) {
        var ids = sources.map(\.id)
        guard ids.indices.contains(index), let from = ids.firstIndex(of: source.id) else { return }
        ids.swapAt(from, index)
        order(ids)
    }
}

/// One source: its name, where it is and how it is doing, then a Dolby Atmos check, a test, Remove and its switch.
private struct SourceRow: View {
    let source: AudioSource
    let isBusy: Bool
    let isTesting: Bool
    /// How the test that just ended went.
    let tested: Bool?
    let isChecking: Bool
    /// How the Dolby Atmos check that just ended went.
    let checked: Bool?
    let rename: (String) -> Void
    let enable: (Bool) -> Void
    let test: () -> Void
    /// Nil when the computer can't check for Dolby Atmos.
    let checkAtmos: (() -> Void)?
    let remove: () -> Void
    @State private var name = ""
    @Environment(\.dynamicTypeSize) private var textSize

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
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                TextField("Name", text: $name)
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                    .accessibilityLabel("Source name")
                    .submitLabel(.done)
                    .onSubmit {
                        let new = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if new.isEmpty { name = source.name } else if new != source.name { rename(new) }
                    }
                if let address = source.shortAddress {
                    Text(address)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(source.address ?? address)
                }
                Text(source.statusText)
                    .foregroundStyle(source.status?.state == "error" && source.enabled ? Color.red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Status of \(source.name)")
                    .accessibilityValue(spokenStatus)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                if let checkAtmos {
                    RoundButton(title: "Check \(source.name) for Dolby Atmos", symbol: checked.map { $0 ? "checkmark" : "xmark" },
                                mark: LosslessIcon.atmos, color: .dolby, isWorking: isChecking, action: checkAtmos)
                        .accessibilityValue(isChecking ? "Checking" : (checked ?? source.atmos).map { $0 ? "Has Dolby Atmos" : "No Dolby Atmos" } ?? "")
                }
                RoundButton(title: "Test connection to \(source.name)",
                            symbol: tested.map { $0 ? "checkmark" : "xmark" } ?? "antenna.radiowaves.left.and.right",
                            color: tested == false ? .halt : .go, isWorking: isTesting, action: test)
                    .accessibilityValue(tested.map { $0 ? "Connected" : "Failed" } ?? "")
                RoundButton(title: "Remove \(source.name)", symbol: "trash", color: .halt, action: remove)
                Toggle("Enabled", isOn: Binding(get: { source.enabled }, set: enable))
                    .labelsHidden()
                    .padding(.leading, 6)
                    .accessibilityLabel("Use \(source.name)")
            }
            .allowsHitTesting(!isBusy)  // not dimmed: a test is over in a moment
        }
        .onAppear { name = source.name }
        .onChange(of: source.name) { _, new in name = new }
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
