import XCTest
@testable import Rctl

@MainActor
final class RCCheckRowTests: XCTestCase {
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

    func testHeightIsStableAcrossCheckTogglesAndMeetsMinimumHitTarget() {
        let row = host.host(RCCheckRow(title: "View screen", detail: "Screen", isChecked: false))
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let unchecked = row.sizeThatFits(fit)
        XCTAssertGreaterThanOrEqual(unchecked.height, RCLayout.minimumHitTarget)

        row.setChecked(true, animated: false)
        XCTAssertEqual(row.sizeThatFits(fit).height, unchecked.height)

        let minimal = host.host(RCCheckRow(title: "Touch"))
        XCTAssertGreaterThanOrEqual(minimal.sizeThatFits(fit).height, RCLayout.minimumHitTarget)
    }

    func testTrailingCaptionStacksAtAccessibilitySizesAndNarrowWidths() {
        let content = RCCheckRow.Content(
            title: "Root terminal",
            detail: "Operations",
            trailingCaption: "Device update required",
            isChecked: true,
            availability: .disabledRemovable
        )
        let axTraits = UITraitCollection(traitsFrom: [
            standard,
            UITraitCollection(preferredContentSizeCategory: .accessibilityLarge),
        ])
        let axLayout = RCCheckRow.layout(for: content, width: width, traits: axTraits)
        XCTAssertTrue(axLayout.isStacked)
        XCTAssertGreaterThanOrEqual(axLayout.trailingCaptionFrame.minY, axLayout.detailFrame.maxY)
        XCTAssertEqual(axLayout.trailingCaptionFrame.minX, axLayout.titleFrame.minX)

        let shortCaption = RCCheckRow.Content(title: "Files", trailingCaption: "Beta", isChecked: false)
        let inlineLayout = RCCheckRow.layout(for: shortCaption, width: width, traits: standard)
        XCTAssertFalse(inlineLayout.isStacked)
        XCTAssertGreaterThan(inlineLayout.trailingCaptionFrame.minX, inlineLayout.titleFrame.maxX)
    }

    func testRightToLeftMirrorsFrames() {
        let rtl = UITraitCollection(traitsFrom: [standard, UITraitCollection(layoutDirection: .rightToLeft)])
        let content = RCCheckRow.Content(title: "Files", trailingCaption: "Beta", isChecked: true)
        let ltrLayout = RCCheckRow.layout(for: content, width: width, traits: standard)
        let rtlLayout = RCCheckRow.layout(for: content, width: width, traits: rtl)
        XCTAssertEqual(rtlLayout.checkBoxFrame.maxX, width - ltrLayout.checkBoxFrame.minX, accuracy: 0.001)
        XCTAssertEqual(rtlLayout.trailingCaptionFrame.minX, width - ltrLayout.trailingCaptionFrame.maxX, accuracy: 0.001)
        XCTAssertEqual(rtlLayout.size, ltrLayout.size)
    }

    // MARK: Behavior

    func testEnabledRowTogglesAndProgrammaticSetDoesNotNotify() {
        let row = host.host(RCCheckRow(title: "Touch input", isChecked: false))
        row.haptic = nil
        var toggles: [Bool] = []
        row.onToggle = { toggles.append($0) }

        row.sendActions(for: .touchUpInside)
        XCTAssertTrue(row.isChecked)
        XCTAssertEqual(toggles, [true])

        row.sendActions(for: .touchUpInside)
        XCTAssertFalse(row.isChecked)
        XCTAssertEqual(toggles, [true, false])

        row.setChecked(true, animated: false)
        XCTAssertTrue(row.isChecked)
        XCTAssertEqual(toggles, [true, false])
    }

    func testDisabledRowNeverToggles() {
        let checkedDisabled = host.host(RCCheckRow(
            title: "Screen view",
            trailingCaption: "Required",
            isChecked: true,
            availability: .disabled
        ))
        checkedDisabled.haptic = nil
        var toggles = 0
        checkedDisabled.onToggle = { _ in toggles += 1 }
        XCTAssertFalse(checkedDisabled.canToggle)
        checkedDisabled.sendActions(for: .touchUpInside)
        XCTAssertFalse(checkedDisabled.accessibilityActivate())
        XCTAssertTrue(checkedDisabled.isChecked)
        XCTAssertEqual(toggles, 0)

        let uncheckedDisabled = host.host(RCCheckRow(
            title: "File upload",
            trailingCaption: "Device update required",
            isChecked: false,
            availability: .disabled
        ))
        uncheckedDisabled.haptic = nil
        uncheckedDisabled.onToggle = { _ in toggles += 1 }
        XCTAssertFalse(uncheckedDisabled.canToggle)
        uncheckedDisabled.sendActions(for: .touchUpInside)
        XCTAssertFalse(uncheckedDisabled.isChecked)
        XCTAssertEqual(toggles, 0)
    }

    func testDisabledRemovableRowAllowsRemovingOnceThenLocks() {
        let row = host.host(RCCheckRow(
            title: "Root terminal",
            detail: "Operations",
            trailingCaption: "Device update required",
            isChecked: true,
            availability: .disabledRemovable
        ))
        row.haptic = nil
        var toggles: [Bool] = []
        row.onToggle = { toggles.append($0) }

        XCTAssertTrue(row.canToggle, "Checked disabled-removable row can be unchecked")
        XCTAssertFalse(row.accessibilityTraits.contains(.notEnabled))

        row.sendActions(for: .touchUpInside)
        XCTAssertFalse(row.isChecked)
        XCTAssertEqual(toggles, [false])
        XCTAssertFalse(row.canToggle, "Once unchecked, it cannot be re-selected")
        XCTAssertTrue(row.accessibilityTraits.contains(.notEnabled))

        // Second tap does nothing.
        row.sendActions(for: .touchUpInside)
        XCTAssertFalse(row.accessibilityActivate())
        XCTAssertFalse(row.isChecked)
        XCTAssertEqual(toggles, [false])
    }

    // MARK: Accessibility

    func testAccessibilityExposesSelectedTraitValueAndDisabledHints() {
        let enabled = host.host(RCCheckRow(title: "View screen", detail: "Screen", isChecked: true))
        XCTAssertTrue(enabled.isAccessibilityElement)
        XCTAssertEqual(enabled.accessibilityLabel, "View screen")
        XCTAssertEqual(enabled.accessibilityValue, "Screen, Checked")
        XCTAssertTrue(enabled.accessibilityTraits.contains(.button))
        XCTAssertTrue(enabled.accessibilityTraits.contains(.selected))
        XCTAssertFalse(enabled.accessibilityTraits.contains(.notEnabled))

        enabled.setChecked(false, animated: false)
        XCTAssertFalse(enabled.accessibilityTraits.contains(.selected))
        XCTAssertEqual(enabled.accessibilityValue, "Screen, Unchecked")

        let disabled = host.host(RCCheckRow(
            title: "File upload",
            trailingCaption: "Device update required",
            isChecked: false,
            availability: .disabled
        ))
        XCTAssertTrue(disabled.accessibilityTraits.contains(.notEnabled))
        XCTAssertEqual(disabled.accessibilityValue, "Device update required, Unchecked")
        XCTAssertEqual(disabled.accessibilityHint, "Unavailable. Device update required")

        let removable = host.host(RCCheckRow(
            title: "Root terminal",
            trailingCaption: "Device update required",
            isChecked: true,
            availability: .disabledRemovable
        ))
        XCTAssertTrue(removable.accessibilityTraits.contains(.selected))
        XCTAssertFalse(removable.accessibilityTraits.contains(.notEnabled))
        XCTAssertNotNil(removable.accessibilityHint)
        XCTAssertTrue(removable.accessibilityHint?.contains("remove") == true)
    }
}
