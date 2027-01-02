import Foundation
import Network

/// When the app asks the computer for a song's lossless copy. Every song starts in Opus: only a song set to
/// Lossless in the player's ··· menu is asked for in lossless, and only on the networks chosen in Settings,
/// because lossless files are several times larger.
enum LosslessPolicy {
    static let storageKey = "losslessNetwork"
    /// The networks Dolby Atmos may use, chosen apart from Lossless.
    static let atmosStorageKey = "atmosNetwork"
    /// Whether a source in Settings › Sources passed its Dolby Atmos check and is on: songs are then asked for in it first.
    static let prefersAtmosKey = "hasAtmosSource"
    /// Which lossless format to ask the computer for: `automatic`, or a name from its `losslessCodecs`.
    static let codecKey = "losslessCodec"
    static let automatic = "automatic"

    /// A copy of a song. `ordinary` is the Opus stream, for a song whose switches were turned off.
    enum Copy: String, CaseIterable {
        case lossless, atmos, ordinary

        var name: String { self == .atmos ? "Dolby Atmos" : rawValue }

        /// Where the songs set to this copy are kept.
        fileprivate var listKey: String { rawValue + "Songs" }

        func matches(_ quality: AudioQuality?) -> Bool {
            switch self {
            case .lossless: quality?.losslessBadge != nil && quality?.atmos != true
            case .atmos: quality?.atmos == true
            case .ordinary: quality?.losslessBadge == nil && quality?.atmos != true
            }
        }
    }

    /// The copy chosen for this song in its ··· menu, remembered for each song. Nil for a song never chosen for,
    /// which follows the Dolby Atmos settings.
    static func copy(for key: String?) -> Copy? {
        guard let key else { return nil }
        return Copy.allCases.first { UserDefaults.standard.stringArray(forKey: $0.listKey)?.contains(key) == true }
    }

    static func choose(_ copy: Copy?, for key: String) {
        for (list, kind) in Copy.allCases.map({ ($0.listKey, $0) }) {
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
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: atmosStorageKey) == nil else { return }
        // Before 1.7.5 (41) Dolby Atmos was only on or off: on now starts with the networks chosen for Lossless.
        let wasOn = defaults.object(forKey: "dolbyAtmos") as? Bool ?? true
        defaults.set((wasOn ? (mode == .off ? .wifi : mode) : Mode.off).rawValue, forKey: atmosStorageKey)
    }

    /// Why a playlist's switch to Lossless waits, when it does.
    static var waiting: String? {
        if mode == .off { return "Lossless is off in Settings. Turn it on there to go on." }
        return allowedNow ? nil : "Waiting for a network that Settings allows for Lossless."
    }

    static var mode: Mode {
        Mode(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .wifi
    }

    static var atmosMode: Mode {
        Mode(rawValue: UserDefaults.standard.string(forKey: atmosStorageKey) ?? "") ?? .wifi
    }

    /// Whether the settings allow lossless, and Dolby Atmos, on the network in use right now.
    static var allowedNow: Bool { allows(mode) }
    static var atmosAllowedNow: Bool { allows(atmosMode) }

    static var prefersAtmos: Bool {
        get { UserDefaults.standard.bool(forKey: prefersAtmosKey) }
        set { UserDefaults.standard.set(newValue, forKey: prefersAtmosKey) }
    }

    private static func allows(_ mode: Mode) -> Bool {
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
