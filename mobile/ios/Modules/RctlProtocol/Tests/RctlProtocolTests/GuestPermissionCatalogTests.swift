import Foundation
import Testing
@testable import RctlProtocol

@Suite("Guest permission catalog")
struct GuestPermissionCatalogTests {
    @Test("Generated catalog matches the contract file")
    func matchesContract() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("../../../../protocol/guest-permissions.json").standardizedFileURL
        struct Contract: Decodable {
            struct Permission: Decodable { let id: String; let label: String; let group: String }
            let permissions: [Permission]
            let basic_permissions: [String]
        }
        let contract = try JSONDecoder().decode(Contract.self, from: Data(contentsOf: url))
        #expect(GuestPermissionCatalog.permissions.map(\.id) == contract.permissions.map(\.id))
        #expect(GuestPermissionCatalog.permissions.map(\.label) == contract.permissions.map(\.label))
        #expect(GuestPermissionCatalog.basic == Set(contract.basic_permissions))
    }

    @Test("Groups keep contract order and cover every permission once")
    func groups() {
        let groups = GuestPermissionCatalog.groups
        #expect(groups.first?.title == "Screen")
        #expect(groups.last?.title == "Automation")
        #expect(groups.flatMap(\.permissions).count == GuestPermissionCatalog.permissions.count)
        #expect(Set(groups.map(\.title)).count == groups.count)
        #expect(groups.allSatisfy { !$0.permissions.isEmpty })
    }

    @Test("Basic set is a subset of permission ids")
    func basicSubset() {
        #expect(GuestPermissionCatalog.basic.allSatisfy { GuestPermissionCatalog.permission(id: $0) != nil })
        #expect(GuestPermissionCatalog.basic.contains("screen.view"))
    }

    @Test("Operations requirement mirrors the relay rule")
    func operationsRule() {
        #expect(!GuestPermissionCatalog.requiresOperations(["screen.view"]))
        #expect(!GuestPermissionCatalog.requiresOperations(["screen.view", "input.touch", "input.button.home"]))
        #expect(GuestPermissionCatalog.requiresOperations(["input.touch"]), "A grant without screen.view needs operations")
        #expect(GuestPermissionCatalog.requiresOperations(["screen.view", "device.info"]))
        #expect(GuestPermissionCatalog.requiresOperations([String]()))
    }
}
