import Foundation
import Network

/// When the app asks the computer for a song's lossless copy, from the music folder set up in GlassRip
/// on the computer. Lossless files are several times larger, so this depends on the network the iPhone
/// is on now. Songs without a lossless file play as usual either way.
enum LosslessPolicy {
    static let storageKey = "losslessNetwork"
    /// Which lossless format to ask the computer for: `automatic`, or a name from its `losslessCodecs`.
    static let codecKey = "losslessCodec"
    static let automatic = "automatic"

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
