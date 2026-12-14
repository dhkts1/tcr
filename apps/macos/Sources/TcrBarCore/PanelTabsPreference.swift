import Combine
import Foundation

/// Which optional tabs the panel shows (Settings → General → "Panel tabs").
/// Same shape as ``DefaultTabPreference``, for its reason: no `App`/`View` to
/// hang an `@AppStorage` off, and the switch that set it must see the change.
///
/// Accounts, Sessions and Tools always show. Disk and Peers are each a switch,
/// Disk on and Peers off by default (Gil, 2026-12-15), which is the four-tab
/// strip the Disk mockup draws. Both on is five tabs, which the strip fits
/// (`SegmentedTabsFitTests.testFiveTabsWithTheirInsetsAgainstTheStrip`). A
/// hidden tab is not drawn, so it starts nothing.
///
/// The names are `PanelTab`'s raw values, kept as strings for the boundary
/// ``DefaultTabPreference`` describes.
@MainActor
public final class PanelTabsPreference: ObservableObject {
    /// The `UserDefaults` keys. Do not change them.
    public static let showsDiskKey = "panelShowsDiskTab"
    public static let showsPeersKey = "panelShowsPeersTab"

    private let defaults: UserDefaults

    @Published public var showsDisk: Bool {
        didSet { defaults.set(showsDisk, forKey: Self.showsDiskKey) }
    }

    @Published public var showsPeers: Bool {
        didSet { defaults.set(showsPeers, forKey: Self.showsPeersKey) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsDisk = defaults.object(forKey: Self.showsDiskKey) as? Bool ?? true
        showsPeers = defaults.object(forKey: Self.showsPeersKey) as? Bool ?? false
    }

    /// The tab names to show, in the strip's order, from every name the panel has.
    public func shown(from all: [String]) -> [String] {
        all.filter { name in
            switch name {
            case "disk": return showsDisk
            case "peers": return showsPeers
            default: return true
            }
        }
    }
}
