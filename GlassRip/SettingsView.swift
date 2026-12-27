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
    @AppStorage(LosslessPolicy.storageKey) private var lossless = LosslessPolicy.Mode.wifi.rawValue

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
                } header: {
                    Text("Away from home")
                } footer: {
                    Text("In GlassRip on your computer, choose Away from Home, then scan its code with the Camera to fill these in. GlassRip uses this address only when the one above doesn't answer. No VPN is needed.")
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
                } header: {
                    Text("Lossless")
                } footer: {
                    Text("Plays your own FLAC and ALAC files when a song clearly matches one. Choose the folder in GlassRip's Settings on the computer. Sources you added are asked under the same setting. Lossless songs are about five times larger, so choose which networks may use them. Other songs play as usual.")
                }

                Section {
                    Toggle("Blur Animated Covers", isOn: $blurAnimatedCover)
                } header: {
                    Text("Player")
                } footer: {
                    Text("When a song has an animated cover, it plays behind the lyrics and the queue. Turn this off to see it clearly, dimmed so the words stay readable.")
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

                Section("If it can't connect") {
                    Label("Start the GlassRip server on the computer and keep it running.", systemImage: "terminal")
                    Label("Use the same Wi-Fi network on both devices.", systemImage: "wifi")
                    Label("Allow GlassRip in Settings › Privacy & Security › Local Network.", systemImage: "lock.shield")
                    Label("Allow Python through the computer's firewall on private networks.", systemImage: "network")
                    Label("If a VPN is on, enable its local network sharing or turn it off.", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .navigationTitle("Settings")
            .task { usage = Library.usage(keeping: model.keysInUse) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
