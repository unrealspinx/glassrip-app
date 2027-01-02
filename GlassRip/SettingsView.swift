import SwiftUI

/// Server address, optional token, a connection test and storage.
struct SettingsView: View {
    let model: AppModel
    @Binding var server: String
    @Binding var token: String
    @Binding var onlineAddress: String
    @Binding var onlineKey: String
    @Environment(\.dismiss) private var dismiss
    @State private var usage: Library.Usage?
    @AppStorage("blurAnimatedCover") private var blurAnimatedCover = true
    @AppStorage("darkenPlayer") private var darkenPlayer = true
    @AppStorage(LosslessPolicy.storageKey) private var lossless = LosslessPolicy.Mode.wifi.rawValue
    @AppStorage(LosslessPolicy.atmosStorageKey) private var atmos = LosslessPolicy.Mode.wifi.rawValue
    @AppStorage(StreamFormat.storageKey) private var format = StreamFormat.opus.rawValue
    @State private var scanning = false
    /// Scanned here: asked about once the camera has closed.
    @State private var scanned: ServerRoute.Pairing?
    @State private var pairing: ServerRoute.Pairing?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server address", text: $server, prompt: Text(verbatim: "http://192.168.1.20:8000"))
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Token (optional)", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Computer")
                } footer: {
                    Text("Use the address your computer's GlassRip server shows. Leave the token empty unless you set one there.")
                }

                Section {
                    TextField("Online address", text: $onlineAddress, prompt: Text(verbatim: "https://my-pc.example.ts.net"))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Online key", text: $onlineKey, prompt: Text("Key: none yet, scan the code"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Scan QR…", systemImage: "qrcode.viewfinder") { scanning = true }
                } header: {
                    Text("Away from home")
                } footer: {
                    Text("In GlassRip on your computer, choose Away from Home, then scan its code here to fill these in. GlassRip uses this address only when the one above doesn't answer. No VPN is needed.")
                }

                Section {
                    Button {
                        Task { await model.checkServer() }
                    } label: {
                        HStack {
                            Label("Test connection", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            if model.isChecking { ProgressView() }
                        }
                    }
                    .disabled(model.isChecking)
                    if let notice = model.connectionNotice {
                        NoticeView(notice: notice)
                    }
                }

                Section {
                    let missing = model.tracks.filter(\.needsDetails).count
                    Button {
                        Task { await model.updateDetails(of: model.tracks, onlyMissing: true) }
                    } label: {
                        HStack {
                            Label("Update Songs Missing Details", systemImage: "arrow.clockwise")
                            Spacer()
                            if model.updateProgress != nil {
                                ProgressView()
                            } else {
                                Text("\(missing)").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    .disabled(model.updateProgress != nil || missing == 0)
                    .accessibilityValue("\(missing) songs")
                    Button("Update Every Song", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await model.updateDetails(of: model.tracks) }
                    }
                    .disabled(model.updateProgress != nil || model.tracks.isEmpty)
                    if let progress = model.updateProgress {
                        Text(progress).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    } else if let notice = model.updateNotice {
                        NoticeView(notice: notice)
                    }
                } header: {
                    Text("Songs on this iPhone")
                } footer: {
                    Text("Gets Spotify titles, lyrics and lock screen artwork for songs you already saved. The first button skips songs that already have artwork, lyrics and animated artwork, or were looked up in the last week. To update one song, touch and hold it in the Library, or use … in the player. The audio stays the same. Keep GlassRip open while it runs.")
                }

                Section {
                    NavigationLink {
                        SourcesView(model: model)
                    } label: {
                        Label("Sources", systemImage: "externaldrive.connected.to.line.below")
                    }
                } footer: {
                    Text("Your own HTTPS sources for audio, kept on your computer.")
                }

                Section {
                    Picker("Lossless", selection: $lossless) {
                        ForEach(LosslessPolicy.Mode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    Picker("Dolby Atmos", selection: $atmos) {
                        ForEach(LosslessPolicy.Mode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                } header: {
                    Text("Lossless and Dolby Atmos")
                } footer: {
                    Text("Songs play in the format below unless you turn on Lossless in a song's ··· menu while it plays. A song plays in Dolby Atmos when a source you checked for it in Sources has it. Your computer then looks in the music folder chosen in GlassRip's Settings there, and in the sources you added. Lossless is about five times larger and Dolby Atmos is larger too, so choose which networks may use each.")
                }

                Section {
                    Picker("Format", selection: $format) {
                        ForEach(StreamFormat.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    if let playing = model.player.formatText {
                        LabeledContent("Playing now", value: playing)
                    }
                } header: {
                    Text("Opus and AAC")
                } footer: {
                    Text("Applies to the next song you play; songs already saved stay as they are. Both come as M4A files. The rates are typical: each song's own is at the end of its ··· menu. A song without an Opus version comes in AAC.")
                }

                Section {
                    NavigationLink {
                        EqualizerView()
                    } label: {
                        LabeledContent {
                            Text(Equalizer.shared.isOn ? (Equalizer.shared.preset?.rawValue ?? "Custom") : "Off")
                        } label: {
                            Label("Equalizer", systemImage: "slider.vertical.3")
                        }
                    }
                } header: {
                    Text("Sound")
                }

                Section {
                    NavigationLink {
                        ListenBrainzView()
                    } label: {
                        LabeledContent {
                            Text(ListenBrainz.shared.isConnected ? (ListenBrainz.shared.isOn ? "On" : "Off") : "Not Connected")
                        } label: {
                            Label("ListenBrainz", systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                } header: {
                    Text("Listening history")
                }

                Section {
                    Toggle("Darken Bottom of Player", isOn: $darkenPlayer)
                    Toggle("Blur Animated Covers", isOn: $blurAnimatedCover)
                } header: {
                    Text("Player")
                } footer: {
                    Text("Darkening keeps the title and controls readable over bright covers. Turn it off to keep the cover's own colours; the title and controls then turn black over light ones.\n\nAn animated cover also plays behind the lyrics and the queue. Turn blurring off to see it clearly there, dimmed so the words stay readable.")
                }

                Section {
                    LabeledContent("Saved on iPhone") {
                        Text(usage.map { "\($0.savedTracks) tracks · \($0.savedBytes.formatted(.byteCount(style: .file)))" } ?? "…")
                    }
                    LabeledContent("Streaming and incomplete") {
                        Text(usage.map { $0.incompleteBytes.formatted(.byteCount(style: .file)) } ?? "…")
                    }
                    Button("Clear Incomplete Downloads", role: .destructive) {
                        model.clearIncomplete()
                        usage = Library.usage(keeping: model.keysInUse)
                    }
                    .disabled((usage?.incompleteBytes ?? 0) == 0)
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Songs you stream aren't kept. Choose Download in the player's ··· menu to save one, and it plays without the computer. Delete songs in the Library. Clearing removes streamed songs you didn't download; the song playing now and transfers still arriving stay.")
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $scanning, onDismiss: {
                pairing = scanned
                scanned = nil
            }) {
                QRScannerView { scanned = $0 }
            }
            .modifier(PairingQuestion(offer: $pairing) { offer in
                model.route.pair(offer)
                Task { await model.checkServer() }
            })
            .task { usage = Library.usage(keeping: model.keysInUse) }
            .navigationBarTitleDisplayMode(.inline)
            .modifier(RestartAlert(model: model))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if model.isRestarting {
                        ProgressView().accessibilityLabel("Restarting GlassRip on your computer")
                    } else if let worked = model.restartResult {  // white on a green or red circle
                        restartButton(Image(uiImage: Self.white(worked ? "checkmark" : "xmark")))
                            .buttonStyle(.glassProminent)
                            .tint(worked ? .go : .halt)
                            .accessibilityValue(worked ? "Restarted" : "Failed")
                    } else {
                        restartButton(Image(systemName: "arrow.clockwise"))
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func restartButton(_ icon: Image) -> some View {
        Button {
            Task { await model.restartServer() }
        } label: {
            Label { Text("Restart GlassRip on Your Computer") } icon: { icon }
        }
        .labelStyle(.iconOnly)
    }

    /// A bold symbol that stays white: a toolbar gives an ordinary one a shade of the button's own colour.
    private static func white(_ symbol: String) -> UIImage {
        let bold = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium).applying(UIImage.SymbolConfiguration(weight: .bold))
        return UIImage(systemName: symbol, withConfiguration: bold)?.withTintColor(.white, renderingMode: .alwaysOriginal) ?? UIImage()
    }
}

/// Why the computer's server couldn't be restarted, in the middle of the screen; a restart that worked is only felt.
struct RestartAlert: ViewModifier {
    let model: AppModel
    /// False while another view shows it.
    var isActive = true

    func body(content: Content) -> some View {
        content.alert("Couldn't Restart GlassRip",
                      isPresented: Binding(get: { isActive && model.restartNotice != nil }, set: { if !$0 { model.restartNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.restartNotice?.message ?? "")
        }
        .sensoryFeedback(.success, trigger: model.restartResult == true) { _, now in isActive && now }
    }
}
