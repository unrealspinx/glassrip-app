import Foundation
import Observation

/// Last.fm with the user's own API account: what is playing, and each song that was listened to. The key, the shared
/// secret and the session stay on this iPhone and go only to Last.fm. GlassRip never sees the password: signing in
/// happens on Last.fm's own page.
@MainActor
@Observable
final class LastFM {
    static let shared = LastFM()

    var apiKey: String { didSet { UserDefaults.standard.set(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "lastfmKey") } }
    var secret: String { didSet { UserDefaults.standard.set(secret.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "lastfmSecret") } }
    var isOn: Bool { didSet { UserDefaults.standard.set(isOn, forKey: "lastfmOn") } }
    private(set) var user: String?
    private(set) var isBusy = false
    private(set) var notice: Notice?
    /// Waiting for the user to allow GlassRip on Last.fm's page.
    private(set) var isWaiting = false
    /// Songs Last.fm doesn't have yet, kept until it does.
    private(set) var pending: [Scrobble] = []

    @ObservationIgnored private var session: String?
    @ObservationIgnored private var token: String?
    /// The start of the song that was counted last: one start is one scrobble.
    @ObservationIgnored private var counted: Date?
    @ObservationIgnored private var sending = false

    private static var file: URL { URL.applicationSupportDirectory.appending(path: "scrobbles.json") }

    var isSignedIn: Bool { session != nil }
    var canSignIn: Bool { apiKey.trimmingCharacters(in: .whitespaces).count == 32 && secret.trimmingCharacters(in: .whitespaces).count == 32 }

    private init() {
        let defaults = UserDefaults.standard
        apiKey = defaults.string(forKey: "lastfmKey") ?? ""
        secret = defaults.string(forKey: "lastfmSecret") ?? ""
        isOn = defaults.object(forKey: "lastfmOn") as? Bool ?? true
        session = defaults.string(forKey: "lastfmSession")
        user = defaults.string(forKey: "lastfmUser")
        pending = (try? Data(contentsOf: Self.file)).flatMap { try? JSONDecoder().decode([Scrobble].self, from: $0) } ?? []
    }

    // MARK: Signing in

    /// The page where the user allows GlassRip, or nil with a notice.
    func startSignIn() async -> URL? {
        isBusy = true
        defer { isBusy = false }
        notice = nil
        do {
            let answer = try await send(["method": "auth.getToken"])
            guard let token = answer["token"] as? String else { throw Problem(code: 0, message: "Last.fm gave no token.") }
            self.token = token
            isWaiting = true
            var page = URLComponents(string: "https://www.last.fm/api/auth/")
            page?.queryItems = [URLQueryItem(name: "api_key", value: apiKey.trimmingCharacters(in: .whitespaces)), URLQueryItem(name: "token", value: token)]
            return page?.url
        } catch {
            notice = describe(error)
            return nil
        }
    }

    /// Back from Last.fm's page. Says nothing when the user hasn't allowed it yet.
    func finishSignIn(quietly: Bool = false) async {
        guard let token, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let answer = try await send(["method": "auth.getSession", "token": token])
            guard let found = answer["session"] as? [String: Any], let key = found["key"] as? String else {
                throw Problem(code: 0, message: "Last.fm didn't confirm the sign-in.")
            }
            session = key
            user = found["name"] as? String
            UserDefaults.standard.set(key, forKey: "lastfmSession")
            UserDefaults.standard.set(user, forKey: "lastfmUser")
            self.token = nil
            isWaiting = false
            notice = nil
            await sendPending()
        } catch {
            if (error as? Problem)?.code == 14 {  // not allowed yet
                if !quietly { notice = Notice(kind: .warning, message: "Last.fm hasn't heard from you yet. Choose “Yes, allow access” on its page, then come back.") }
                return
            }
            if (error as? Problem)?.code == 15 || (error as? Problem)?.code == 4 {
                self.token = nil
                isWaiting = false
            }
            notice = describe(error)
        }
    }

    func signOut() {
        session = nil
        user = nil
        token = nil
        isWaiting = false
        notice = nil
        UserDefaults.standard.removeObject(forKey: "lastfmSession")
        UserDefaults.standard.removeObject(forKey: "lastfmUser")
    }

    // MARK: Listening

    /// Shows the song as playing now on the user's Last.fm page. Best effort.
    func started(_ track: Track) {
        guard isOn, let session, let artist = track.info.artists?.first ?? track.artist else { return }
        var fields = ["method": "track.updateNowPlaying", "sk": session, "artist": artist, "track": track.title]
        fields["album"] = track.album
        fields["duration"] = track.info.duration.map { String(Int($0)) }
        Task { _ = try? await send(fields) }
    }

    func heard(_ track: Track, listened: Double, of duration: Double, since started: Date) {
        guard isOn, user != nil, counted != started, Scrobble.counts(listened: listened, of: duration),
              let artist = track.info.artists?.first ?? track.artist else { return }
        counted = started
        pending.append(Scrobble(artist: artist, title: track.title, album: track.album, duration: Int(duration), time: Int(started.timeIntervalSince1970)))
        keep()
        Task { await sendPending() }
    }

    /// Sends what Last.fm doesn't have yet. What can't be sent now stays for the next time.
    func sendPending() async {
        guard let session, !sending, !pending.isEmpty else { return }
        sending = true
        defer { sending = false }
        while !pending.isEmpty {
            let batch = Array(pending.prefix(50))
            do {
                _ = try await send(Scrobble.fields(batch).merging(["method": "track.scrobble", "sk": session]) { first, _ in first })
            } catch let problem as Problem where problem.code == 9 {
                self.session = nil  // the name stays, so what is heard meanwhile is kept
                UserDefaults.standard.removeObject(forKey: "lastfmSession")
                notice = Notice(kind: .error, message: "Last.fm signed GlassRip out. Sign in again; the songs you heard since are kept.")
                return
            } catch let problem as Problem where !LastFMRequest.isTemporary(problem.code) {
                notice = describe(problem)
                return
            } catch {
                return  // no network, or Last.fm is down
            }
            pending.removeAll { batch.contains($0) }
            keep()
        }
    }

    private func keep() {
        if pending.count > 2000 { pending.removeFirst(pending.count - 2000) }
        try? FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(pending).write(to: Self.file, options: .atomic)
    }

    // MARK: Requests

    private struct Problem: Error {
        var code: Int
        var message: String
    }

    private func send(_ fields: [String: String]) async throws -> [String: Any] {
        var fields = fields
        fields["api_key"] = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        fields["api_sig"] = LastFMRequest.signature(fields, secret: secret.trimmingCharacters(in: .whitespacesAndNewlines))
        fields["format"] = "json"
        var post = URLRequest(url: URL(string: "https://ws.audioscrobbler.com/2.0/")!, timeoutInterval: 20)
        post.httpMethod = "POST"
        post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        post.setValue("GlassRip", forHTTPHeaderField: "User-Agent")
        post.httpBody = LastFMRequest.body(fields)
        let (data, response) = try await URLSession.shared.data(for: post)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let code = answer?["error"] as? Int { throw Problem(code: code, message: answer?["message"] as? String ?? "Error \(code)") }
        guard let answer else { throw Problem(code: 16, message: "Last.fm answered with HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).") }
        return answer
    }

    private func describe(_ error: Error) -> Notice {
        guard let problem = error as? Problem else { return Notice(kind: .error, message: "Couldn't reach Last.fm.", detail: error.localizedDescription) }
        switch problem.code {
        case 10: return Notice(kind: .error, message: "Last.fm doesn't know this API key. Copy it again from your API account page.")
        case 13: return Notice(kind: .error, message: "The shared secret doesn't belong to this API key. Copy it again from your API account page.")
        case 15: return Notice(kind: .error, message: "That took too long for Last.fm. Sign in again.")
        default: return Notice(kind: .error, message: "Last.fm refused this.", detail: "\(problem.message) (error \(problem.code))")
        }
    }
}
