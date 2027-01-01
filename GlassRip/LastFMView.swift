import SwiftUI

/// Settings → Last.fm: the user's own API account, signing in on Last.fm's page, and the switch.
struct LastFMView: View {
    @State private var lastFM = LastFM.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            if lastFM.isSignedIn { connected } else { account }
            if let notice = lastFM.notice { Section { NoticeView(notice: notice) } }
        }
        .navigationTitle("Last.fm")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, lastFM.isWaiting { Task { await lastFM.finishSignIn(quietly: true) } }
        }
    }

    @ViewBuilder
    private var connected: some View {
        Section {
            LabeledContent("Account", value: lastFM.user ?? "Connected")
            Toggle("Scrobble Songs", isOn: $lastFM.isOn)
            if !lastFM.pending.isEmpty {
                LabeledContent("Waiting to be sent", value: lastFM.pending.count.formatted())
                Button("Send Now") { Task { await lastFM.sendPending() } }
            }
        } footer: {
            Text("A song counts once you have heard half of it, or four minutes. Songs you play without internet are sent later.")
        }
        Section {
            if let user = lastFM.user?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), let page = URL(string: "https://www.last.fm/user/\(user)") {
                Link("Open Your Last.fm Page", destination: page)
            }
            Button("Sign Out", role: .destructive, action: lastFM.signOut)
        }
    }

    @ViewBuilder
    private var account: some View {
        Section {
            Text("Keep a history of everything you play. Later, GlassRip can use it to suggest songs just for you.")
            if let page = URL(string: "https://www.last.fm/api/account/create") { Link("Get a Free API Account", destination: page) }
        } footer: {
            Text("It is free for your own use. Give it any name and leave the callback address empty. Last.fm then shows an API key and a shared secret.")
        }
        Section {
            TextField("API key", text: $lastFM.apiKey)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Shared secret", text: $lastFM.secret)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } footer: {
            Text("Both are 32 characters. They stay on this iPhone and are sent only to Last.fm.")
        }
        Section {
            Button {
                Task { if let page = await lastFM.startSignIn() { openURL(page) } }
            } label: {
                HStack {
                    Text(lastFM.isWaiting ? "Open Last.fm Again" : "Sign In with Last.fm")
                    Spacer()
                    if lastFM.isBusy { ProgressView() }
                }
            }
            .disabled(!lastFM.canSignIn || lastFM.isBusy)
            if lastFM.isWaiting {
                Button("I Allowed Access") { Task { await lastFM.finishSignIn() } }.disabled(lastFM.isBusy)
            }
        } footer: {
            Text("This opens Last.fm in Safari. Sign in there, choose “Yes, allow access”, then come back. GlassRip never sees your password.")
        }
    }
}
