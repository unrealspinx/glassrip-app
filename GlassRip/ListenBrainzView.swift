import SwiftUI

/// Settings → ListenBrainz: the user's own token, and the switch.
struct ListenBrainzView: View {
    @State private var service = ListenBrainz.shared
    @State private var token = ""

    var body: some View {
        Form {
            if service.isConnected { connected } else { account }
            if let notice = service.notice { Section { NoticeView(notice: notice) } }
        }
        .navigationTitle("ListenBrainz")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var connected: some View {
        Section {
            LabeledContent("Account", value: service.user ?? "Connected")
            Toggle("Send Songs You Play", isOn: $service.isOn)
            if !service.pending.isEmpty {
                LabeledContent("Waiting to be sent", value: service.pending.count.formatted())
                Button("Send Now") { Task { await service.sendPending() } }
            }
        } footer: {
            Text("A song counts once you have heard half of it, or four minutes. Songs you play without internet are sent later.")
        }
        Section {
            if let user = service.user?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), let page = URL(string: "https://listenbrainz.org/user/\(user)/") {
                Link("Open Your ListenBrainz Page", destination: page)
            }
            Button("Disconnect", role: .destructive, action: service.disconnect)
        }
    }

    @ViewBuilder
    private var account: some View {
        Section {
            Text("Keep a history of everything you play. Later, GlassRip can use it to suggest songs just for you.")
            if let page = URL(string: "https://listenbrainz.org/settings/") { Link("Get Your User Token", destination: page) }
        } footer: {
            Text("ListenBrainz is free. Sign in with a MusicBrainz account, or make one, then copy the user token on that page. Anyone can see the listening history on a ListenBrainz page.")
        }
        Section {
            SecureField("User token", text: $token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit(connect)
            Button(action: connect) {
                HStack {
                    Text("Connect")
                    Spacer()
                    if service.isBusy { ProgressView() }
                }
            }
            .disabled(service.isBusy || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } footer: {
            Text("The token stays on this iPhone and is sent only to ListenBrainz.")
        }
    }

    private func connect() {
        Task {
            await service.connect(with: token)
            if service.isConnected { token = "" }
        }
    }
}
