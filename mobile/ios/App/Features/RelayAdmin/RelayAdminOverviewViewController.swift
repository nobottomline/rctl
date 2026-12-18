import RctlClient
import UIKit

/// Status tiles and relay details, built from pure values so the mapping is
/// unit-tested.
struct RelayAdminOverviewState: Equatable {
    struct Tile: Equatable {
        let id: String
        let title: String
        let value: String
        let caption: String?
    }

    struct Detail: Equatable {
        let key: String
        let value: String
        var isMonospaced = false
    }

    var tiles: [Tile]
    var details: [Detail]

    init(status: RelayAdminStatus, now: Date, locale: Locale = .current, timeZone: TimeZone = .current) {
        let offline = status.devicesTotal - status.devicesOnline
        tiles = [
            Tile(id: "online", title: "Devices online", value: "\(status.devicesOnline) / \(status.devicesTotal)",
                 caption: offline > 0 ? "\(offline) offline" : "All connected"),
            Tile(id: "pending", title: "Awaiting approval", value: String(status.devicesPending),
                 caption: status.devicesPending > 0 ? "Review in Devices" : "Nothing to review"),
            Tile(id: "sessions", title: "Browser sessions", value: String(status.sessions), caption: "In browser admin"),
            Tile(id: "version", title: "Relay version", value: status.version, caption: "Up \(RelayAdminFormat.uptime(status.uptimeSeconds))"),
            Tile(id: "protocol", title: "Protocol", value: "\(status.protocolMajor).\(status.protocolMinor)", caption: nil),
            Self.targetTile(id: "rootful", title: "Rootful device target", configured: status.updateConfigured, version: status.updateTargetVersion),
            Self.targetTile(id: "rootless", title: "Rootless device target", configured: status.rootlessUpdateConfigured,
                            version: status.rootlessUpdateTargetVersion),
            Tile(id: "retention", title: "History retention",
                 value: status.historyRetentionSeconds > 0 ? RelayAdminFormat.durationWords(status.historyRetentionSeconds) : "Kept",
                 caption: status.historyRetentionSeconds > 0 ? "For ended items" : "Until cleared"),
        ]
        var details: [Detail] = []
        if let started = status.startedAt {
            details.append(Detail(key: "Started", value: RelayAdminFormat.absolute(started, locale: locale, timeZone: timeZone)))
        }
        if let go = status.goVersion { details.append(Detail(key: "Runtime", value: go, isMonospaced: true)) }
        if let allocated = status.memoryAllocatedBytes {
            let system = status.memorySystemBytes.map { " of \(RelayAdminFormat.bytes($0))" } ?? ""
            details.append(Detail(key: "Memory in use", value: RelayAdminFormat.bytes(allocated) + system))
        }
        if status.devicePackageAvailable {
            let packages = status.devicePackages.map { package -> String in
                let kind = switch package.architecture {
                case .rootful: "Rootful"
                case .rootless: "Rootless"
                case let .unrecognized(value): value
                }
                return "\(kind) \(package.version)"
            }
            details.append(Detail(key: "Device packages", value: packages.isEmpty ? (status.devicePackageVersion ?? "Available") : packages.joined(separator: ", ")))
        } else {
            details.append(Detail(key: "Device packages", value: "Token only"))
        }
        details.append(Detail(key: "Relay features", value: String(status.features.count)))
        self.details = details
    }

    private static func targetTile(id: String, title: String, configured: Bool, version: String?) -> Tile {
        guard configured else { return Tile(id: id, title: title, value: "Off", caption: "Not configured") }
        return Tile(id: id, title: title, value: version ?? "Catalog", caption: version == nil ? "Custom catalog" : "Remote updates on")
    }
}

/// Relay status at a glance. The reference implementation of an
/// administration section: one store, polling while visible, skeleton,
/// error with Retry, stale notice, pull to refresh, frame layout that diffs
/// into long-lived views.
@MainActor
final class RelayAdminOverviewViewController: AdminSectionViewController {
    private let grid = AdminTileGridView()
    private let details = RCSection(title: "Relay")
    private var tileViews: [String: AdminStatTileView] = [:]
    private var detailRows: [String: RCKeyValueRow] = [:]
    private var state: RelayAdminOverviewState?

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.overview), section: .overview,
                   title: RelayAdminSection.overview.title, presentation: presentation)
        contentView.addSubview(grid)
        contentView.addSubview(details)
        details.group.separatorInset = RCKeyValueRow.insets.left
        details.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
    }

    override var observedStores: [any RelayAdminStoring] { [admin.overview] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.overview.state)
    }

    override func staleResourceDate() -> Date? {
        admin.overview.state.failure != nil ? admin.overview.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        guard let status = admin.overview.value else { return }
        let next = RelayAdminOverviewState(status: status, now: Date())
        guard next != state else { return }
        state = next
        grid.tiles = next.tiles.map { tile in
            let view = tileViews[tile.id] ?? AdminStatTileView(title: tile.title)
            tileViews[tile.id] = view
            view.accessibilityIdentifier = "overview-tile-\(tile.id)"
            view.configure(value: tile.value, caption: tile.caption)
            return view
        }
        let rows = next.details.map { detail -> RCListGroupView.Item in
            let row = detailRows[detail.key] ?? RCKeyValueRow(label: detail.key)
            detailRows[detail.key] = row
            // Long values (package lists, memory figures) wrap in full under
            // their label instead of being cut in the middle.
            row.configure(RCKeyValueRow.Content(label: detail.key, value: detail.value, valueIsMonospaced: detail.isMonospaced,
                                                wrapsValue: detail.value.count > Self.wrappingValueLength), animated: animated)
            return RCListGroupView.Item(id: detail.key, view: row)
        }
        details.setRows(rows, animated: animated)
    }

    static let wrappingValueLength = 28

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        return grid.sizeThatFits(fit).height + RCSpace.xl + details.sizeThatFits(fit).height
    }

    override func layoutContent(width: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let gridHeight = grid.sizeThatFits(fit).height
        grid.frame = CGRect(x: 0, y: 0, width: width, height: gridHeight)
        grid.layoutIfNeeded()
        details.frame = CGRect(x: 0, y: gridHeight + RCSpace.xl, width: width, height: details.sizeThatFits(fit).height)
        details.layoutIfNeeded()
    }
}
