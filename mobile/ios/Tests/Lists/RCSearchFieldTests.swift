import XCTest
@testable import Rctl

@MainActor
final class RCSearchFieldTests: XCTestCase {
    private let size = CGSize(width: 362, height: CGFloat.greatestFiniteMagnitude)
    private var host: ListsTraitHost!

    override func setUp() async throws {
        host = ListsTraitHost(category: .large)
    }

    override func tearDown() async throws {
        host.tearDown()
        host = nil
    }

    // MARK: Layout

    func testHeightMeetsMinimumHitTargetAndGrowsWithDynamicType() {
        let field = host.host(RCSearchField(placeholder: "Find a permission…"))
        let standardHeight = field.sizeThatFits(size).height
        XCTAssertEqual(standardHeight, RCSearchField.boxHeight(compatibleWith: field.traitCollection))
        XCTAssertGreaterThanOrEqual(standardHeight, RCLayout.minimumHitTarget)

        let largeHost = ListsTraitHost(category: .accessibilityExtraExtraExtraLarge)
        defer { largeHost.tearDown() }
        let largeField = largeHost.host(RCSearchField(placeholder: "Find a permission…"))
        XCTAssertGreaterThan(largeField.sizeThatFits(size).height, standardHeight)
    }

    // MARK: Behavior

    func testClearButtonAppearsOnlyWithTextAndClearsViaOnChange() {
        let field = host.host(RCSearchField(placeholder: "Find a permission…"))
        field.frame = CGRect(x: 0, y: 0, width: 362, height: field.sizeThatFits(size).height)
        field.layoutIfNeeded()

        var changes: [String] = []
        field.onChange = { changes.append($0) }

        XCTAssertFalse(field.isClearButtonShown)
        XCTAssertEqual(field.clearButtonForTesting.alpha, 0)
        XCTAssertFalse(field.clearButtonForTesting.isUserInteractionEnabled)

        // Programmatic assignment shows clear button without calling `onChange`.
        field.text = "terminal"
        XCTAssertTrue(field.isClearButtonShown)
        XCTAssertEqual(field.clearButtonForTesting.alpha, 1)
        XCTAssertTrue(field.clearButtonForTesting.isUserInteractionEnabled)
        XCTAssertTrue(changes.isEmpty)

        // Tapping clear button clears text, hides button, and triggers `onChange("")`.
        field.clearButtonForTesting.sendActions(for: .touchUpInside)
        XCTAssertEqual(field.text, "")
        XCTAssertFalse(field.isClearButtonShown)
        XCTAssertEqual(changes, [""])

        // Typing updates visibility and triggers `onChange`.
        field.textField.text = "camera"
        field.textField.sendActions(for: .editingChanged)
        XCTAssertTrue(field.isClearButtonShown)
        XCTAssertEqual(changes, ["", "camera"])
    }

    func testReturnKeyIsSearchAndSubmitCallbackFires() {
        let field = host.host(RCSearchField(placeholder: "Search"))
        XCTAssertEqual(field.textField.returnKeyType, .search)
        var submitted: [String] = []
        field.onSubmit = { submitted.append($0) }

        field.text = "revoked"
        _ = field.textFieldShouldReturn(field.textField)
        XCTAssertEqual(submitted, ["revoked"])
    }

    func testDisabledFieldHidesClearButtonAndRefusesFocus() {
        let field = host.host(RCSearchField(placeholder: "Search"))
        field.text = "audit"
        XCTAssertTrue(field.isClearButtonShown)

        field.isEnabled = false
        XCTAssertFalse(field.textField.isEnabled)
        XCTAssertFalse(field.isClearButtonShown)
        XCTAssertFalse(field.becomeFirstResponder())
        XCTAssertTrue(field.textField.accessibilityTraits.contains(.notEnabled))
    }

    func testBecomeFirstResponderForwardsToTextField() {
        let field = host.host(RCSearchField(placeholder: "Search"))
        field.frame = CGRect(x: 0, y: 0, width: 362, height: 44)
        field.layoutIfNeeded()
        XCTAssertTrue(field.becomeFirstResponder())
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertTrue(field.textField.isFirstResponder)
        XCTAssertTrue(field.resignFirstResponder())
        XCTAssertFalse(field.isFirstResponder)
    }

    // MARK: Accessibility

    func testVoiceOverExposesSearchFieldTraitLabelAndElements() {
        let field = host.host(RCSearchField(placeholder: "Find a permission…"))
        XCTAssertFalse(field.isAccessibilityElement)
        XCTAssertTrue(field.textField.accessibilityTraits.contains(.searchField))
        XCTAssertEqual(field.textField.accessibilityLabel, "Find a permission…")
        XCTAssertEqual(field.accessibilityElements?.count, 1)

        field.accessibilityLabel = "Search permissions"
        XCTAssertEqual(field.textField.accessibilityLabel, "Search permissions")

        field.text = "screen"
        XCTAssertEqual(field.accessibilityElements?.count, 2)
    }
}
