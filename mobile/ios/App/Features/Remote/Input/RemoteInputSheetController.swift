import UIKit

/// Shared frame for the stage's quick sheets (Macros, Orientation): a title
/// row with Done, scrolling content measured in one pass so the `.fitting`
/// detent always matches, and the dark stage appearance.
@MainActor
class RemoteInputSheetController: UIViewController, RCSheetScrollable {
    let scrollView = UIScrollView()
    let contentView = UIView()
    private let titleLabel: RCLabel
    private let subtitleLabel: RCLabel
    private let doneButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Done")

    static let gutter: CGFloat = 20

    var sheetScrollView: UIScrollView? { scrollView }

    init(title: String, subtitle: String) {
        titleLabel = RCLabel(title, style: .title2)
        subtitleLabel = RCLabel(subtitle, style: .subheadline, color: RCColor.textSecondary, lines: 0)
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        titleLabel.accessibilityTraits = .header
        doneButton.haptic = .selection
        doneButton.onTap = { [weak self] in self?.close() }
        [titleLabel, subtitleLabel, doneButton].forEach(contentView.addSubview)
        scrollView.addSubview(contentView)
        view.addSubview(scrollView)
    }

    func close(then action: (@MainActor () -> Void)? = nil) {
        RCSheet.dismiss(self, completion: action)
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    /// Subclasses place their rows below `top` and return the content bottom.
    func layoutBody(x: CGFloat, width: CGFloat, top: CGFloat, apply: Bool) -> CGFloat { top }

    func relayout() {
        guard isViewLoaded else { return }
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let width = view.bounds.width
        let height = layout(width: width, apply: true)
        contentView.frame = CGRect(x: 0, y: 0, width: width, height: height)
        scrollView.contentSize = CGSize(width: width, height: height + view.safeAreaInsets.bottom)
        if abs(preferredContentSize.height - height) > 0.5 {
            preferredContentSize = CGSize(width: width, height: height)
            RCSheet.contentSizeDidChange(for: self)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    private func layout(width: CGFloat, apply: Bool) -> CGFloat {
        let available = max(0, width - Self.gutter * 2)
        let inner = min(available, RCLayout.maxFormWidth)
        let x = Self.gutter + (available - inner) / 2
        var y: CGFloat = 24
        let titleHeight = RCTypography.lineHeight(.title2, compatibleWith: traitCollection)
        if apply {
            doneButton.frame = CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36)
            titleLabel.frame = CGRect(x: x, y: y, width: inner - 48, height: titleHeight)
        }
        y += titleHeight + 2
        let subtitleHeight = subtitleLabel.sizeThatFits(CGSize(width: inner - 48, height: .greatestFiniteMagnitude)).height
        if apply { subtitleLabel.frame = CGRect(x: x, y: y, width: inner - 48, height: subtitleHeight) }
        y += subtitleHeight + 20
        return ceil(layoutBody(x: x, width: inner, top: y, apply: apply) + 20)
    }
}
