import XCTest
@testable import Rctl

@MainActor
final class RCToggleRowTests: XCTestCase {
    private let width: CGFloat = 362
    private let standard = UITraitCollection(traitsFrom: [
        UITraitCollection(preferredContentSizeCategory: .large),
        UITraitCollection(layoutDirection: .leftToRight),
    ])
    private var host: ListsTraitHost!

    override func setUp() async throws {
        host = ListsTraitHost(category: .large)
    }

    override func tearDown() async throws {
        host.tearDown()
        host = nil
    }

    // MARK: Layout

    func testHeightIsStableAcrossToggleAndBusyChanges() {
        let row = host.host(RCToggleRow(
            title: "Require approval",
            detail: "Hold new controllers until approved",
            glyph: .shieldCheck,
            isOn: false
        ))
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let initial = row.sizeThatFits(fit)
        XCTAssertGreaterThanOrEqual(initial.height, RCLayout.minimumHitTarget)

        row.setOn(true, animated: false)
        XCTAssertEqual(row.sizeThatFits(fit).height, initial.height, "Toggling on/off must not change row height")

        row.setBusy(true, animated: false)
        XCTAssertEqual(row.sizeThatFits(fit).height, initial.height, "Showing busy spinner must not change row height")

        row.setBusy(false, animated: false)
        XCTAssertEqual(row.sizeThatFits(fit).height, initial.height)
    }

    func testMinimalToggleRowMeetsMinimumHitTarget() {
        let row = host.host(RCToggleRow(title: "Auto-approve"))
        let height = row.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        XCTAssertGreaterThanOrEqual(height, RCLayout.minimumHitTarget)
    }

    func testRightToLeftMirrorsLayout() {
        let rtl = UITraitCollection(traitsFrom: [standard, UITraitCollection(layoutDirection: .rightToLeft)])
        let content = RCToggleRow.Content(title: "Require approval", detail: "Policy", glyph: .shieldCheck, isOn: true)
        let ltrLayout = RCToggleRow.layout(for: content, width: width, traits: standard)
        let rtlLayout = RCToggleRow.layout(for: content, width: width, traits: rtl)
        XCTAssertEqual(rtlLayout.tileFrame.maxX, width - ltrLayout.tileFrame.minX, accuracy: 0.001)
        XCTAssertEqual(rtlLayout.switchFrame.minX, width - ltrLayout.switchFrame.maxX, accuracy: 0.001)
        XCTAssertEqual(rtlLayout.spinnerFrame.midX, rtlLayout.switchFrame.midX, accuracy: 1)
        XCTAssertEqual(rtlLayout.size, ltrLayout.size)
    }

    func testWorksInsideListGroupView() {
        let group = host.host(RCListGroupView())
        group.frame = CGRect(x: 0, y: 0, width: width, height: 0)
        var reportedHeight: CGFloat?
        group.onHeightChange = { reportedHeight = $0 }
        let r1 = RCToggleRow(title: "Require approval", glyph: .shieldCheck, isOn: true)
        let r2 = RCToggleRow(title: "Allow guest tokens", glyph: .keyRound, isOn: false)
        group.setItems([.init(id: "a", view: r1), .init(id: "b", view: r2)], animated: false)
        XCTAssertNotNil(reportedHeight)
        XCTAssertEqual(group.items.count, 2)
        XCTAssertEqual(group.contentView.subviews.compactMap { $0 as? RCSeparator }.count, 1)
    }

    // MARK: Behavior

    func testRowTapAndSwitchTapEachToggleExactlyOnce() {
        let row = host.host(RCToggleRow(title: "Require approval", isOn: false))
        row.haptic = nil
        var events: [Bool] = []
        row.onChange = { events.append($0) }

        // Row tap toggles once and updates the UISwitch.
        row.sendActions(for: .touchUpInside)
        XCTAssertTrue(row.isOn)
        XCTAssertTrue(row.toggleSwitch.isOn)
        XCTAssertEqual(events, [true])

        // Direct UISwitch tap emits `.valueChanged` on the switch and notifies once.
        row.toggleSwitch.setOn(false, animated: false)
        row.toggleSwitch.sendActions(for: .valueChanged)
        XCTAssertFalse(row.isOn)
        XCTAssertFalse(row.toggleSwitch.isOn)
        XCTAssertEqual(events, [true, false])

        // Programmatic `setOn` does not fire `onChange`.
        row.setOn(true, animated: false)
        XCTAssertTrue(row.isOn)
        XCTAssertTrue(row.toggleSwitch.isOn)
        XCTAssertEqual(events, [true, false])
    }

    func testDisabledAndBusyRowsIgnoreInteraction() {
        let row = host.host(RCToggleRow(title: "Policy", isOn: false))
        row.haptic = nil
        var events: [Bool] = []
        row.onChange = { events.append($0) }

        row.isEnabled = false
        row.sendActions(for: .touchUpInside)
        XCTAssertFalse(row.accessibilityActivate())
        XCTAssertFalse(row.isOn)
        XCTAssertFalse(row.toggleSwitch.isEnabled)
        XCTAssertTrue(events.isEmpty)

        row.isEnabled = true
        row.setBusy(true, animated: false)
        row.sendActions(for: .touchUpInside)
        XCTAssertFalse(row.accessibilityActivate())
        XCTAssertFalse(row.isOn)
        XCTAssertTrue(row.toggleSwitch.isHidden)
        XCTAssertTrue(events.isEmpty)

        row.setBusy(false, animated: false)
        XCTAssertFalse(row.toggleSwitch.isHidden)
        XCTAssertTrue(row.accessibilityActivate())
        XCTAssertTrue(row.isOn)
        XCTAssertEqual(events, [true])
    }

    /// Re-enabling a row that was never busy makes its switch tappable again.
    func testReenablingRestoresSwitchInteraction() {
        let row = host.host(RCToggleRow(title: "Automatic updates", isOn: false))
        XCTAssertTrue(row.toggleSwitch.isUserInteractionEnabled)
        row.isEnabled = false
        XCTAssertFalse(row.toggleSwitch.isUserInteractionEnabled)
        XCTAssertFalse(row.toggleSwitch.isEnabled)
        row.isEnabled = true
        XCTAssertTrue(row.toggleSwitch.isUserInteractionEnabled)
        XCTAssertTrue(row.toggleSwitch.isEnabled)

        row.setBusy(true, animated: false)
        XCTAssertFalse(row.toggleSwitch.isUserInteractionEnabled)
        row.setBusy(false, animated: false)
        XCTAssertTrue(row.toggleSwitch.isUserInteractionEnabled)
    }

    // MARK: Accessibility

    func testAccessibilityIsSingleButtonElementWithOnOffValue() {
        let row = host.host(RCToggleRow(title: "Require approval", detail: "New controllers", isOn: false))
        row.accessibilityHintText = "Toggles approval requirement"

        XCTAssertTrue(row.isAccessibilityElement)
        XCTAssertFalse(row.toggleSwitch.isAccessibilityElement)
        XCTAssertEqual(row.accessibilityLabel, "Require approval, New controllers")
        XCTAssertEqual(row.accessibilityValue, "Off")
        XCTAssertEqual(row.accessibilityHint, "Toggles approval requirement")
        XCTAssertTrue(row.accessibilityTraits.contains(.button))
        XCTAssertFalse(row.accessibilityTraits.contains(.notEnabled))

        row.setOn(true, animated: false)
        XCTAssertEqual(row.accessibilityValue, "On")

        row.setBusy(true, animated: false)
        XCTAssertTrue(row.accessibilityTraits.contains(.notEnabled))
        XCTAssertTrue(row.accessibilityTraits.contains(.updatesFrequently))

        row.setBusy(false, animated: false)
        row.isEnabled = false
        XCTAssertTrue(row.accessibilityTraits.contains(.notEnabled))
        XCTAssertFalse(row.accessibilityTraits.contains(.updatesFrequently))
    }
}
