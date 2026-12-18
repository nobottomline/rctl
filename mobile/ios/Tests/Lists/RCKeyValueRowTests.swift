import XCTest
@testable import Rctl

@MainActor
final class RCKeyValueRowTests: XCTestCase {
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

    func testStandardLayoutIsSingleLineAndStableAcrossMonospaceAndCopyFeedback() {
        let row = host.host(RCKeyValueRow(
            label: "Controller ID",
            value: "ctrl_0195f2c8-9a4e-7c30-8f41-b71d8a39e204",
            valueIsMonospaced: false,
            isCopyable: true
        ))
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let plain = row.sizeThatFits(fit)
        let plainLayout = row.layout(forWidth: width)
        XCTAssertFalse(plainLayout.isStacked)
        XCTAssertEqual(plainLayout.labelFrame.minY, plainLayout.valueFrame.minY)
        XCTAssertGreaterThanOrEqual(plain.height, RCLayout.minimumHitTarget)

        row.valueIsMonospaced = true
        XCTAssertEqual(row.sizeThatFits(fit).height, plain.height, "Monospaced values must share line height")

        let spy = SpyPasteboard()
        row.pasteboard = spy
        row.haptic = nil
        row.copyValue()
        XCTAssertEqual(row.sizeThatFits(fit).height, plain.height, "Copy check glyph must not change row height")
    }

    func testAccessibilitySizeStacksLabelAboveWrappingValue() {
        let axTraits = UITraitCollection(traitsFrom: [
            standard,
            UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge),
        ])
        let content = RCKeyValueRow.Content(
            label: "Controller ID",
            value: "ctrl_0195f2c8-9a4e-7c30-8f41-b71d8a39e204",
            valueIsMonospaced: true,
            isCopyable: true
        )
        let inlineLayout = RCKeyValueRow.layout(for: content, width: width, traits: standard)
        let axLayout = RCKeyValueRow.layout(for: content, width: width, traits: axTraits)

        XCTAssertFalse(inlineLayout.isStacked)
        XCTAssertTrue(axLayout.isStacked)
        XCTAssertGreaterThanOrEqual(axLayout.valueFrame.minY, axLayout.labelFrame.maxY)
        XCTAssertEqual(axLayout.valueFrame.minX, axLayout.labelFrame.minX)
        XCTAssertGreaterThan(axLayout.size.height, inlineLayout.size.height)
    }

    func testRightToLeftMirrorsFrames() {
        let rtl = UITraitCollection(traitsFrom: [standard, UITraitCollection(layoutDirection: .rightToLeft)])
        let content = RCKeyValueRow.Content(label: "Origin", value: "relay.example", isCopyable: true)
        let ltrLayout = RCKeyValueRow.layout(for: content, width: width, traits: standard)
        let rtlLayout = RCKeyValueRow.layout(for: content, width: width, traits: rtl)
        XCTAssertEqual(rtlLayout.labelFrame.maxX, width - ltrLayout.labelFrame.minX, accuracy: 0.001)
        XCTAssertEqual(rtlLayout.copyIconFrame.minX, width - ltrLayout.copyIconFrame.maxX, accuracy: 0.001)
        XCTAssertEqual(rtlLayout.size, ltrLayout.size)
    }

    // MARK: Behavior

    func testEmptyValueDisplaysEmDashAndDisablesCopy() {
        let row = host.host(RCKeyValueRow(label: "Last heartbeat", value: nil, isCopyable: true))
        let spy = SpyPasteboard()
        row.pasteboard = spy
        row.haptic = nil

        XCTAssertEqual(row.valueTextForTesting, RCKeyValueRow.emptyPlaceholder)
        XCTAssertEqual(row.accessibilityValue, "—")
        XCTAssertFalse(row.canCopy)
        XCTAssertFalse(row.copyValue())
        XCTAssertTrue(spy.writes.isEmpty)

        row.value = ""
        XCTAssertEqual(row.valueTextForTesting, "—")
        XCTAssertFalse(row.canCopy)
    }

    func testCopyWritesFullValueWithLocalExpiringItemAndShowsCheckBriefly() {
        let fullValue = "ctrl_0195f2c8-9a4e-7c30-8f41-b71d8a39e204"
        let row = host.host(RCKeyValueRow(
            label: "Controller ID",
            value: fullValue,
            valueIsMonospaced: true,
            isCopyable: true
        ))
        let spy = SpyPasteboard()
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        row.pasteboard = spy
        row.now = { fixedNow }
        row.copyFeedbackDuration = 0.05
        row.haptic = nil

        var copiedValues: [String] = []
        row.onCopy = { copiedValues.append($0) }

        XCTAssertEqual(row.copyGlyphForTesting, .copy)
        row.sendActions(for: .touchUpInside)

        XCTAssertEqual(spy.writes.count, 1)
        XCTAssertEqual(spy.writes.first?.value, fullValue)
        XCTAssertEqual(
            spy.writes.first?.expirationDate.timeIntervalSince1970 ?? 0,
            fixedNow.addingTimeInterval(RCKeyValueRow.defaultCopyExpiration).timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(copiedValues, [fullValue])
        XCTAssertTrue(row.isShowingCopiedFeedback)
        XCTAssertEqual(row.copyGlyphForTesting, .check)

        // Feedback reverts back to `.copy` after `copyFeedbackDuration`.
        let deadline = Date().addingTimeInterval(1)
        while row.isShowingCopiedFeedback && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(row.isShowingCopiedFeedback)
        XCTAssertEqual(row.copyGlyphForTesting, .copy)
    }

    func testSystemPasteboardWriterStoresExpiringItemOnDisposablePasteboard() {
        let unique = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: unique.name) }
        let writer = RCSystemPasteboard(pasteboard: unique)
        writer.setExpiringLocalString("ctrl_test_value", expirationDate: Date().addingTimeInterval(60))
        XCTAssertEqual(unique.string, "ctrl_test_value")
    }

    // MARK: Accessibility

    func testAccessibilityExposesFullValueAndCopyActionOnlyWhenCopyable() {
        let fullValue = "ctrl_0195f2c8-9a4e-7c30-8f41-b71d8a39e204"
        let copyable = host.host(RCKeyValueRow(
            label: "Controller ID",
            value: fullValue,
            valueIsMonospaced: true,
            isCopyable: true
        ))
        let spy = SpyPasteboard()
        copyable.pasteboard = spy
        copyable.haptic = nil

        XCTAssertTrue(copyable.isAccessibilityElement)
        XCTAssertEqual(copyable.accessibilityLabel, "Controller ID")
        XCTAssertEqual(copyable.accessibilityValue, fullValue)
        XCTAssertTrue(copyable.accessibilityTraits.contains(.button))
        XCTAssertEqual(copyable.accessibilityHint, "Double-tap to copy")
        XCTAssertEqual(copyable.accessibilityCustomActions?.map(\.name), ["Copy"])

        XCTAssertTrue(copyable.accessibilityActivate())
        XCTAssertEqual(spy.writes.map(\.value), [fullValue])

        let readOnly = host.host(RCKeyValueRow(label: "Presence", value: "Online", tone: .success, isCopyable: false))
        XCTAssertTrue(readOnly.accessibilityTraits.contains(.staticText))
        XCTAssertFalse(readOnly.accessibilityTraits.contains(.button))
        XCTAssertNil(readOnly.accessibilityCustomActions)
        XCTAssertFalse(readOnly.accessibilityActivate())
    }
}

@MainActor
private final class SpyPasteboard: RCPasteboardWriting {
    struct Write: Equatable {
        let value: String
        let expirationDate: Date
    }

    private(set) var writes: [Write] = []

    func setExpiringLocalString(_ value: String, expirationDate: Date) {
        writes.append(Write(value: value, expirationDate: expirationDate))
    }
}
