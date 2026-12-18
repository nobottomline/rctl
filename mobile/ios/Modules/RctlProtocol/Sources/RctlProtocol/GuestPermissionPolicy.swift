import Foundation

public extension GuestPermissionCatalog {
    private static let byID: [String: GuestPermission] = Dictionary(uniqueKeysWithValues: permissions.map { ($0.id, $0) })

    static func permission(id: String) -> GuestPermission? {
        byID[id]
    }

    /// Whether a grant with these permissions needs the device feature
    /// `guest.operations_v1`. Mirrors the relay: anything beyond the basic set,
    /// or a grant without `screen.view`, needs it (409
    /// `device_guest_operations_not_supported` otherwise).
    static func requiresOperations<Permissions: Sequence>(_ permissions: Permissions) -> Bool where Permissions.Element == String {
        var viewsScreen = false
        for permission in permissions {
            if permission == "screen.view" {
                viewsScreen = true
            } else if !basic.contains(permission) {
                return true
            }
        }
        return !viewsScreen
    }
}
