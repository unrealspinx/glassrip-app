import Foundation
import Network

/// When the app asks the computer for a song's lossless copy. Every song starts in Opus: only a song set to
/// Lossless in the player's ··· menu is asked for in lossless, and only on the networks chosen in Settings,
/// because lossless files are several times larger.
enum LosslessPolicy {
    static let storageKey = "losslessNetwork"
    /// Which lossless format to ask the computer for: `automatic`, or a name from its `losslessCodecs`.
    static let codecKey = "losslessCodec"
    static let automatic = "automatic"
    private static let songsKey = "losslessSongs"

    private static let atmosSongsKey = "atmosSongs"

    /// A copy of a song other than its ordinary one.
    enum Copy {
        case lossless, atmos

        var name: String { self == .lossless ? "lossless" : "Dolby Atmos" }

        func matches(_ quality: AudioQuality?) -> Bool {
            self == .atmos ? quality?.atmos == true : quality?.losslessBadge != nil && quality?.atmos != true
        }
    }

    /// The copy chosen for this song in its ··· menu. Remembered for each song.
    static func copy(for key: String?) -> Copy? {
        guard let key else { return nil }
        if UserDefaults.standard.stringArray(forKey: atmosSongsKey)?.contains(key) == true { return .atmos }
        return UserDefaults.standard.stringArray(forKey: songsKey)?.contains(key) == true ? .lossless : nil
    }

    static func choose(_ copy: Copy?, for key: String) {
        for (list, kind) in [(songsKey, Copy.lossless), (atmosSongsKey, Copy.atmos)] {
            var songs = (UserDefaults.standard.stringArray(forKey: list) ?? []).filter { $0 != key }
            if copy == kind { songs.append(key) }
            UserDefaults.standard.set(songs, forKey: list)
        }
    }

    static var codec: String? {
        let chosen = UserDefaults.standard.string(forKey: codecKey) ?? automatic
        return chosen == automatic ? nil : chosen
    }

    enum Mode: String, CaseIterable, Identifiable {
        case off, wifi, both, cellular

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: return "Off"
            case .wifi: return "Wi-Fi Only"
            case .both: return "Wi-Fi & Cellular"
            case .cellular: return "Cellular Only"
            }
        }
    }

    private static let monitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "glassrip.network", qos: .utility))
        return monitor
    }()

    /// Starts watching the network at launch, so the first song already knows which one it is on.
    static func start() {
        _ = monitor
    }

    static var mode: Mode {
        Mode(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .wifi
    }

    /// Whether the current setting allows lossless on the network in use right now.
    static var allowedNow: Bool {
        let path = monitor.currentPath
        guard path.status == .satisfied else { return false }
        let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
        let cellular = !wifi && path.usesInterfaceType(.cellular)
        switch mode {
        case .off: return false
        case .wifi: return wifi
        case .both: return wifi || cellular
        case .cellular: return cellular
        }
    }
}
