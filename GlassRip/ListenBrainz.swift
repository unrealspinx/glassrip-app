import Foundation
import Observation

/// ListenBrainz with the user's own token: what is playing, and each song that was listened to. The token stays on
/// this iPhone and goes only to ListenBrainz.
@MainActor
@Observable
final class ListenBrainz {
    static let shared = ListenBrainz()

    var isOn: Bool { didSet { UserDefaults.standard.set(isOn, forKey: "listenBrainzOn") } }
    private(set) var user: String?
    private(set) var isBusy = false
    private(set) var notice: Notice?
    /// Songs ListenBrainz doesn't have yet, kept until it does.
    private(set) var pending: [Listen] = []
    private var token: String?

    /// The start of the song that was counted last: one start is one listen.
    @ObservationIgnored private var counted: Date?
    @ObservationIgnored private var sending = false

    private static var file: URL { URL.applicationSupportDirectory.appending(path: "scrobbles.json") }
    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"

    private static var api: URL {
        #if DEBUG
        if let text = UserDefaults.standard.string(forKey: "listenBrainzAddress"), let url = URL(string: text) { return url }  // screenshot workflow
        #endif
        return URL(string: "https://api.listenbrainz.org")!
    }

    var isConnected: Bool { token != nil }

    private init() {
        let defaults = UserDefaults.standard
        isOn = defaults.object(forKey: "listenBrainzOn") as? Bool ?? true
        token = defaults.string(forKey: "listenBrainzToken")
        user = defaults.string(forKey: "listenBrainzUser")
        pending = (try? Data(contentsOf: Self.file)).flatMap { try? JSONDecoder().decode([Listen].self, from: $0) } ?? []
        for old in ["Key", "Secret", "Session", "User", "On"] { defaults.removeObject(forKey: "lastfm" + old) }  // from 1.7.4
    }

    // MARK: Connecting

    /// Asks ListenBrainz whose token this is, and keeps it if it is somebody's.
    func connect(with text: String) async {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !isBusy else { return }
        isBusy = true
        notice = nil
        do {
            let answer = try await send("validate-token", token: token)
            if answer["valid"] as? Bool == true, let name = answer["user_name"] as? String {
                self.token = token
                user = name
                UserDefaults.standard.set(token, forKey: "listenBrainzToken")
                UserDefaults.standard.set(name, forKey: "listenBrainzUser")
            } else {
                notice = Notice(kind: .error, message: "ListenBrainz doesn't know this token. Copy it again from your settings page there.")
            }
        } catch {
            notice = describe(error)
        }
        isBusy = false
        await sendPending()
    }

    func disconnect() {
        token = nil
        user = nil
        notice = nil
        UserDefaults.standard.removeObject(forKey: "listenBrainzToken")
        UserDefaults.standard.removeObject(forKey: "listenBrainzUser")
    }

    // MARK: Listening

    /// Shows the song as playing now on the user's ListenBrainz page. Best effort.
    func started(_ track: Track) {
        guard isOn, let token, let song = listen(track, duration: track.info.duration) else { return }
        Task { _ = try? await send("submit-listens", Listen.body([song], playing: true, version: Self.version), token: token) }
    }

    func heard(_ track: Track, listened: Double, of duration: Double, since started: Date) {
        guard isOn, user != nil, counted != started, Listen.counts(listened: listened, of: duration),
              var song = listen(track, duration: duration) else { return }
        counted = started
        song.time = Int(started.timeIntervalSince1970)
        pending.append(song)
        keep()
        Task { await sendPending() }
    }

    private func listen(_ track: Track, duration: Double?) -> Listen? {
        guard let artist = track.info.artists?.joined(separator: ", ") ?? track.artist, !artist.isEmpty else { return nil }
        return Listen(artist: artist, title: track.title, album: track.album, duration: duration.map { Int($0) },
                      artists: track.info.artists, isrc: track.info.isrc)
    }

    /// Sends what ListenBrainz doesn't have yet. What can't be sent now stays for the next time.
    func sendPending() async {
        guard let token, !sending, !pending.isEmpty else { return }
        sending = true
        defer { sending = false }
        var size = 50
        while !pending.isEmpty {
            let batch = Array(pending.prefix(size))
            do {
                _ = try await send("submit-listens", Listen.body(batch, version: Self.version), token: token)
            } catch let problem as Problem where problem.status == 401 {
                self.token = nil  // the name stays, so what is heard meanwhile is kept
                UserDefaults.standard.removeObject(forKey: "listenBrainzToken")
                notice = Notice(kind: .error, message: "ListenBrainz no longer accepts your token. Paste a new one; the songs you heard since are kept.")
                return
            } catch let problem as Problem where problem.status == 400 {
                if batch.count > 1 {  // one of them is the trouble: one at a time finds it
                    size = 1
                    continue
                }
                Diagnostics.log("listenbrainz: refused a song: \(problem.message)")
            } catch {
                if let problem = error as? Problem, !Listen.isTemporary(problem.status) { notice = describe(problem) }
                return  // no network, or ListenBrainz is busy or down
            }
            pending.removeFirst(min(batch.count, pending.count))
            keep()
            Diagnostics.log("listenbrainz: sent \(batch.count), \(pending.count) waiting")
        }
        notice = nil
    }

    private func keep() {
        if pending.count > 2000 { pending.removeFirst(pending.count - 2000) }
        try? FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(pending).write(to: Self.file, options: .atomic)
    }

    // MARK: Requests

    private struct Problem: Error {
        var status: Int
        var message: String
    }

    /// Asks with GET, or sends `body` with POST.
    private func send(_ path: String, _ body: [String: Any]? = nil, token: String) async throws -> [String: Any] {
        var request = URLRequest(url: Self.api.appending(path: "1/" + path), timeoutInterval: 20)
        request.setValue("Token " + token, forHTTPHeaderField: "Authorization")
        request.setValue("GlassRip/" + Self.version, forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let answer else { throw Problem(status: status, message: answer?["error"] as? String ?? "HTTP \(status)") }
        return answer
    }

    private func describe(_ error: Error) -> Notice {
        guard let problem = error as? Problem else { return Notice(kind: .error, message: "Couldn't reach ListenBrainz.", detail: error.localizedDescription) }
        return Listen.isTemporary(problem.status)
            ? Notice(kind: .warning, message: "ListenBrainz is busy right now. Try again in a minute.", detail: problem.message)
            : Notice(kind: .error, message: "ListenBrainz refused this.", detail: problem.message)
    }
}
