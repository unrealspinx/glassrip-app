import Foundation
import Network
import Observation

/// Picks the computer's address: the one at home while it answers, otherwise the online one, if there is one.
@MainActor
@Observable
final class ServerRoute {
    /// The code shown in GlassRip on the computer: `glassrip://pair?address=…&key=…`.
    struct Pairing: Identifiable {
        let address: String
        let key: String
        var id: String { address }
        var host: String { URL(string: address)?.host() ?? address }

        init?(_ url: URL) {
            guard url.scheme == "glassrip", url.host() == "pair",
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let address = items.first(where: { $0.name == "address" })?.value,
                  let key = items.first(where: { $0.name == "key" })?.value,
                  ServerRoute.onlineClient(address: address, key: key) != nil else { return nil }
            self.address = address
            self.key = key
        }
    }

    /// Away from home, as far as the last check could tell. Remembered, so the first song after opening
    /// the app away from home doesn't wait for a check.
    private(set) var isAway = UserDefaults.standard.bool(forKey: "routeIsAway")
    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.usesInterfaceType(.cellular)
            MainActor.assumeIsolated { self?.networkChanged(cellular: cellular) }
        }
        monitor.start(queue: .main)
    }

    private static func saved(_ key: String) -> String { UserDefaults.standard.string(forKey: key) ?? "" }

    /// The online address needs a key and HTTPS: the key opens the computer from anywhere.
    nonisolated static func onlineClient(address: String, key: String) -> ServerClient? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !key.isEmpty,
              let client = ServerClient(address: text.contains("://") ? text : "https://" + text, token: key),
              client.base.scheme?.lowercased() == "https" else { return nil }
        return client
    }

    var home: ServerClient? { ServerClient(address: Self.saved("serverAddress"), token: Self.saved("serverToken")) }
    var online: ServerClient? { Self.onlineClient(address: Self.saved("onlineAddress"), key: Self.saved("onlineKey")) }

    /// The address to use now.
    var client: ServerClient? {
        guard let online else { return home }
        guard let home else { return online }
        return isAway ? online : home
    }

    /// The same, after a running check has finished. No need to wait while away: the online address
    /// also works at home.
    func settled() async -> ServerClient? {
        if !isAway { await check?.value }
        return client
    }

    /// The other address, if that is the one that works now that `failed` couldn't be reached.
    func alternative(to failed: ServerClient) async -> ServerClient? {
        guard home != nil, online != nil else { return nil }
        await refresh()
        guard let client, client.base != failed.base else { return nil }
        return client
    }

    func pair(_ pairing: Pairing) {
        UserDefaults.standard.set(pairing.address, forKey: "onlineAddress")
        UserDefaults.standard.set(pairing.key, forKey: "onlineKey")
    }

    /// Asks the address at home for an answer.
    func refresh() async {
        check?.cancel()
        let task = Task {
            var away = false
            if online != nil, let home { away = !(await home.answers()) }
            if !Task.isCancelled { setAway(away) }
        }
        check = task
        await task.value
    }

    private func networkChanged(cellular: Bool) {
        if cellular, online != nil { setAway(true) }  // the check below corrects this if home does answer
        Task { await refresh() }
    }

    private func setAway(_ away: Bool) {
        guard away != isAway else { return }
        isAway = away
        UserDefaults.standard.set(away, forKey: "routeIsAway")
        Diagnostics.log("computer: using the \(away ? "online address" : "address at home")")
    }
}
