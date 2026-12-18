import XCTest
@testable import Rctl

@MainActor
final class RCCollectionListTests: XCTestCase {
    private struct Entry: Identifiable, Hashable, Sendable {
        let id: String
        var title: String
        var detail: String
        var time: String
    }

    private var host: ListsTraitHost!

    override func setUp() async throws {
        host = ListsTraitHost(category: .large)
    }

    override func tearDown() async throws {
        host.tearDown()
        host = nil
    }

    private func makeList(frame: CGRect = CGRect(x: 0, y: 0, width: 402, height: 600)) -> RCCollectionList<Entry> {
        let list = RCCollectionList<Entry> { entry in
            RCListRow.Content(
                title: entry.title,
                detail: entry.detail,
                glyph: .activity,
                tileTone: .neutral,
                trailing: .captionAndChevron(entry.time)
            )
        }
        list.haptic = nil
        list.frame = frame
        host.host(list)
        list.layoutIfNeeded()
        return list
    }

    private func makeEntries(count: Int, prefix: String = "ev") -> [Entry] {
        (0..<count).map { index in
            Entry(id: "\(prefix)-\(index)", title: "Event \(index)", detail: "Controller action", time: "\(index)m")
        }
    }

    // MARK: Layout & visuals

    func testReadableColumnInsetAppliesOnWideScreens() {
        let wideFrame = CGRect(x: 0, y: 0, width: 1024, height: 600)
        let list = makeList(frame: wideFrame)
        list.apply(items: makeEntries(count: 5), animated: false)
        list.collectionView.layoutIfNeeded()

        guard let cell = list.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) else {
            return XCTFail("Expected first cell to be laid out")
        }
        let expectedInset = RCLayout.columnInset(width: 1024, safeArea: .zero)
        let expectedWidth = 1024 - expectedInset.left - expectedInset.right
        XCTAssertEqual(cell.frame.width, expectedWidth, accuracy: 1)
        XCTAssertEqual(cell.frame.minX, expectedInset.left, accuracy: 1)
        XCTAssertEqual(list.collectionView.keyboardDismissMode, .interactive)
    }

    func testCardDecorationAlignsWithItemsSection() {
        let list = makeList()
        list.apply(items: makeEntries(count: 3), animated: false)
        list.collectionView.layoutIfNeeded()

        let cells = (0..<3).compactMap { list.collectionView.cellForItem(at: IndexPath(item: $0, section: 0)) }
        XCTAssertEqual(cells.count, 3)

        let cardSurface = list.collectionView.subviews.first { $0.subviews.contains(where: { $0 is RCSurfaceView }) }
        XCTAssertNotNil(cardSurface, "Card decoration view should be present behind items")
        if let cardSurface, let first = cells.first, let last = cells.last {
            XCTAssertEqual(cardSurface.frame.minX, first.frame.minX, accuracy: 1)
            XCTAssertEqual(cardSurface.frame.width, first.frame.width, accuracy: 1)
            XCTAssertEqual(cardSurface.frame.minY, first.frame.minY - 4, accuracy: 1)
            XCTAssertEqual(cardSurface.frame.maxY, last.frame.maxY + 4, accuracy: 1)
        }
    }

    func testCaptionTrailingSupportsStackingAtAccessibilitySizes() {
        let axTraits = UITraitCollection(traitsFrom: [
            UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge),
            UITraitCollection(layoutDirection: .leftToRight),
        ])
        let content = RCListRow.Content(
            title: "Permissions updated",
            detail: "Added keyboard access",
            glyph: .shieldCheck,
            trailing: .captionAndChevron("2m ago")
        )
        let layout = RCListRow.layout(for: content, width: 362, traits: axTraits)
        XCTAssertTrue(layout.isStacked)
        XCTAssertGreaterThanOrEqual(layout.badgeFrame.minY, layout.detailFrame.maxY)
    }

    // MARK: Identity, pagination, footer, skeleton, empty

    func testRefreshWithStableIDsUpdatesCellsInPlaceWithoutRebuilding() {
        let list = makeList()
        var entries = makeEntries(count: 4)
        list.apply(items: entries, animated: false)
        list.collectionView.layoutIfNeeded()

        let indexPath = IndexPath(item: 0, section: 0)
        guard let originalCell = list.collectionView.cellForItem(at: indexPath) else {
            return XCTFail("Expected cell 0")
        }
        XCTAssertEqual(originalCell.accessibilityLabel, "Event 0")

        entries[0].title = "Updated event"
        entries[0].time = "now"
        list.apply(items: entries, animated: false)
        list.collectionView.layoutIfNeeded()

        let afterRefresh = list.collectionView.cellForItem(at: indexPath)
        XCTAssertTrue(afterRefresh === originalCell, "Stable ID update must diff in place rather than recreate/flash the cell")
        XCTAssertEqual(afterRefresh?.accessibilityLabel, "Updated event")
        XCTAssertEqual(afterRefresh?.accessibilityValue, "Controller action, now")
    }

    /// Actions can depend on state outside the item (a name that loads
    /// later); applying the same items again refreshes them on visible cells.
    func testVisibleCellsRefreshAccessibilityActions() {
        let list = makeList()
        var label = "Filter by Unknown"
        list.accessibilityActionsProvider = { _ in
            [UIAccessibilityCustomAction(name: label, target: nil, selector: #selector(NSObject.description))]
        }
        let entries = makeEntries(count: 3)
        list.apply(items: entries, animated: false)
        list.collectionView.layoutIfNeeded()
        label = "Filter by Studio iPhone"
        list.apply(items: entries, animated: false)
        let cell = list.collectionView.cellForItem(at: IndexPath(item: 0, section: 0))
        XCTAssertEqual(cell?.accessibilityCustomActions?.first?.name, "Filter by Studio iPhone")
    }

    func testOnReachEndFiresOncePerPageAndResetsForNextPage() {
        let list = makeList(frame: CGRect(x: 0, y: 0, width: 402, height: 320))
        var reachEndCalls = 0
        list.onReachEnd = { reachEndCalls += 1 }

        let page1 = makeEntries(count: 25)
        list.apply(items: page1, animated: false)
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(reachEndCalls, 0, "Should not fire while viewing the top of a multi-screen list")

        // Scroll to the bottom of page 1.
        let maxOffset1 = max(0, list.collectionView.contentSize.height - list.collectionView.bounds.height)
        list.collectionView.contentOffset = CGPoint(x: 0, y: maxOffset1)
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(reachEndCalls, 1, "Should fire once when reaching the end of page 1")

        // Wiggling around the bottom on the same page must not re-fire.
        list.collectionView.contentOffset = CGPoint(x: 0, y: max(0, maxOffset1 - 40))
        list.collectionView.layoutIfNeeded()
        list.collectionView.contentOffset = CGPoint(x: 0, y: maxOffset1)
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(reachEndCalls, 1)

        // Applying page 2 re-arms pagination.
        let page2 = page1 + makeEntries(count: 25, prefix: "p2")
        list.apply(items: page2, animated: false)
        list.collectionView.layoutIfNeeded()
        let maxOffset2 = max(0, list.collectionView.contentSize.height - list.collectionView.bounds.height)
        list.collectionView.contentOffset = CGPoint(x: 0, y: maxOffset2)
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(reachEndCalls, 2)

        // Setting footerState to `.end` suppresses future triggers even if items change.
        list.footerState = .end
        let page3 = page2 + makeEntries(count: 10, prefix: "p3")
        list.apply(items: page3, animated: false)
        list.collectionView.layoutIfNeeded()
        let maxOffset3 = max(0, list.collectionView.contentSize.height - list.collectionView.bounds.height)
        list.collectionView.contentOffset = CGPoint(x: 0, y: maxOffset3)
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(reachEndCalls, 2)
    }

    func testFooterStatesToggleLoadingSpinnerSection() {
        let list = makeList()
        list.apply(items: makeEntries(count: 3), animated: false)
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(list.collectionView.numberOfSections, 1)

        list.footerState = .loading
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(list.collectionView.numberOfSections, 2)
        XCTAssertEqual(list.collectionView.numberOfItems(inSection: 1), 1)
        let footerCell = list.collectionView.cellForItem(at: IndexPath(item: 0, section: 1))
        XCTAssertEqual(footerCell?.accessibilityLabel, "Loading more")

        list.footerState = .end
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(list.collectionView.numberOfSections, 1)
    }

    func testSkeletonAndEmptyStatesTransitionCleanly() {
        let list = makeList()
        list.setEmptyState(icon: .history, title: "No activity", message: "Events will appear here.")
        list.apply(items: [], animated: false)
        list.collectionView.layoutIfNeeded()

        XCTAssertFalse(list.isShowingSkeleton)
        XCTAssertEqual(list.collectionView.numberOfSections, 0)
        XCTAssertEqual(list.collectionView.backgroundView?.isHidden, false)

        list.showSkeleton(rows: 4, animated: false)
        list.collectionView.layoutIfNeeded()
        XCTAssertTrue(list.isShowingSkeleton)
        XCTAssertEqual(list.collectionView.numberOfItems(inSection: 0), 4)
        XCTAssertEqual(list.collectionView.backgroundView?.isHidden, true)
        XCTAssertTrue(list.collectionView.isAccessibilityElement)
        XCTAssertEqual(list.collectionView.accessibilityLabel, "Loading")

        list.apply(items: makeEntries(count: 2), animated: false)
        list.collectionView.layoutIfNeeded()
        XCTAssertFalse(list.isShowingSkeleton)
        XCTAssertEqual(list.collectionView.numberOfItems(inSection: 0), 2)
        XCTAssertEqual(list.collectionView.backgroundView?.isHidden, true)
        XCTAssertFalse(list.collectionView.isAccessibilityElement)
    }

    func testSelectionRefreshAndScrollDelegateForwarding() {
        let list = makeList()
        var selected: [String] = []
        list.onSelect = { selected.append($0.id) }
        list.apply(items: makeEntries(count: 3), animated: false)
        list.collectionView.layoutIfNeeded()

        let cell = list.collectionView.cellForItem(at: IndexPath(item: 1, section: 0))
        XCTAssertEqual(cell?.isAccessibilityElement, true)
        XCTAssertEqual(cell?.contentView.subviews.first(where: { $0 is RCListRow })?.accessibilityElementsHidden, true)
        XCTAssertEqual(cell?.accessibilityTraits.contains(.button), true)
        XCTAssertEqual(cell?.accessibilityActivate(), true)
        XCTAssertEqual(selected, ["ev-1"])

        list.collectionView(list.collectionView, didSelectItemAt: IndexPath(item: 2, section: 0))
        XCTAssertEqual(selected, ["ev-1", "ev-2"])

        let scrollSpy = ScrollDelegateSpy()
        list.scrollDelegate = scrollSpy
        let refresh = list.attachRefreshControl {}
        XCTAssertTrue(refresh.superview === list.scrollView)

        list.scrollViewDidScroll(list.scrollView)
        var target = CGPoint.zero
        list.scrollViewWillEndDragging(list.scrollView, withVelocity: .zero, targetContentOffset: &target)
        XCTAssertEqual(scrollSpy.didScrollCount, 1)
        XCTAssertEqual(scrollSpy.willEndDraggingCount, 1)
    }
}

@MainActor
private final class ScrollDelegateSpy: NSObject, UIScrollViewDelegate {
    var didScrollCount = 0
    var willEndDraggingCount = 0

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        didScrollCount += 1
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        willEndDraggingCount += 1
    }
}
