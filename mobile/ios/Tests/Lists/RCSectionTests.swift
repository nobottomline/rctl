import XCTest
@testable import Rctl

@MainActor
final class RCSectionTests: XCTestCase {
    private let width: CGFloat = 362
    private var host: ListsTraitHost!

    override func setUp() async throws {
        host = ListsTraitHost(category: .large)
    }

    override func tearDown() async throws {
        host.tearDown()
        host = nil
    }

    private func row(_ title: String) -> RCListRow {
        RCListRow(content: .init(title: title, glyph: .shieldCheck, trailing: .chevron))
    }

    // MARK: Layout

    func testPureLayoutMatchesSizeThatFitsWithAndWithoutFootnote() {
        let accessory = RCIconButton(icon: .plus, variant: .ghost, diameter: 32, iconSize: 16, accessibilityLabel: "Add")
        let section = host.host(RCSection(
            title: "Policy",
            subtitle: "2 rules",
            accessoryView: accessory,
            footnote: "Changes apply on the next heartbeat."
        ))
        section.setItems([.init(id: "a", view: row("Require approval"))], animated: false)

        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let computed = section.layout(width: width)
        XCTAssertEqual(section.sizeThatFits(fit), computed.size)
        XCTAssertGreaterThanOrEqual(computed.headerFrame.height, RCLayout.minimumHitTarget)
        XCTAssertGreaterThan(computed.groupFrame.minY, 0)
        XCTAssertGreaterThan(computed.footnoteFrame.minY, computed.groupFrame.maxY)
        XCTAssertGreaterThan(computed.footnoteFrame.height, 0)

        section.setFootnote(nil, animated: false)
        let withoutFootnote = section.layout(width: width)
        XCTAssertEqual(withoutFootnote.footnoteFrame, .zero)
        XCTAssertLessThan(withoutFootnote.size.height, computed.size.height)
    }

    // MARK: Behavior

    func testHeightChangesPropagateFromGroupRowsAndFootnote() {
        let section = host.host(RCSection(title: "Permissions"))
        section.frame = CGRect(x: 0, y: 0, width: width, height: 0)
        var reported: [CGFloat] = []
        section.onHeightChange = { height in
            reported.append(height)
            section.frame.size.height = height
            section.layoutIfNeeded()
        }

        let r1 = row("View screen")
        let r2 = row("Touch input")
        section.setItems([.init(id: "1", view: r1)], animated: false)
        XCTAssertEqual(reported.count, 1)
        let oneRowHeight = reported[0]

        section.setItems([.init(id: "1", view: r1), .init(id: "2", view: r2)], animated: false)
        XCTAssertEqual(reported.count, 2)
        XCTAssertGreaterThan(reported[1], oneRowHeight)

        section.setFootnote("Input access can operate other apps and change their settings.", animated: false)
        XCTAssertEqual(reported.count, 3)
        XCTAssertGreaterThan(reported[2], reported[1])

        // Removing the footnote shrinks the section and notifies again.
        section.setFootnote(nil, animated: false)
        XCTAssertEqual(reported.count, 4)
        XCTAssertEqual(reported[3], reported[1], accuracy: 0.5)
    }

    func testHeaderOutsetExtendsHitArea() {
        let accessory = RCIconButton(icon: .plus, variant: .ghost, diameter: 32, iconSize: 16, accessibilityLabel: "Add")
        let section = host.host(RCSection(title: "Policy", accessoryView: accessory))
        section.setItems([.init(id: "a", view: row("Require approval"))], animated: false)
        let height = section.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        section.frame = CGRect(x: 0, y: 20, width: width, height: height)
        section.layoutIfNeeded()

        XCTAssertLessThan(section.header.frame.minY, 0, "Header outsets above y = 0 for a 44 pt hit band")
        XCTAssertTrue(section.point(inside: CGPoint(x: width - 16, y: section.header.frame.minY + 1), with: nil))
    }

    // MARK: Accessibility

    func testAccessibilityIncludesFootnoteOnlyWhenVisible() {
        let section = host.host(RCSection(title: "Policy"))
        XCTAssertFalse(section.isAccessibilityElement)
        XCTAssertEqual(section.accessibilityElements?.count, 2)
        XCTAssertTrue(section.footnoteLabel.accessibilityElementsHidden)

        section.setFootnote("Managed by relay", animated: false)
        XCTAssertEqual(section.accessibilityElements?.count, 3)
        XCTAssertFalse(section.footnoteLabel.accessibilityElementsHidden)
        XCTAssertEqual(section.footnoteLabel.accessibilityLabel, "Managed by relay")
    }
}
