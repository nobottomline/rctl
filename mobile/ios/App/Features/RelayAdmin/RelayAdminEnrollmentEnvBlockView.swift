import UIKit

/// Monospaced `relay.env` card with selectable text and visually emphasized token.
@MainActor
final class EnrollmentEnvBlockView: RCSurfaceView {
    private let headerIcon = RCIconView(.keyRound, pointSize: 14)
    private let headerLabel = RCLabel("relay.env", style: .monoSmall, color: RCColor.textTertiary)
    private let separator = RCSeparator()
    /// Selectable, but Copy stays on this phone and expires.
    let textView = AdminSecretTextView()

    private var relayURL = ""
    private var token = ""

    private static let headerInsets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
    private static let bodyInsets = UIEdgeInsets(top: 12, left: 14, bottom: 14, right: 14)
    private static let iconGap: CGFloat = 6

    init() {
        super.init(style: .card, cornerRadius: RCRadius.lg)
    }

    override func setUp() {
        super.setUp()
        headerIcon.isAccessibilityElement = false
        headerLabel.accessibilityTraits = .header
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.dataDetectorTypes = []
        textView.accessibilityIdentifier = "admin-enrollment-token-env"
        textView.accessibilityLabel = "relay.env configuration"
        [headerIcon, headerLabel, separator, textView].forEach(contentView.addSubview)
    }

    func configure(relayURL: String, token: String) {
        self.relayURL = relayURL
        self.token = token
        rebuildAttributedText()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    /// Removes the secret from memory and the view when the screen closes.
    func clearSecret() {
        relayURL = ""
        token = ""
        textView.attributedText = nil
        textView.text = ""
    }

    override func updateAppearance() {
        super.updateAppearance()
        headerIcon.tintColor = RCColor.textTertiary
        rebuildAttributedText()
    }

    override func updateTypography() {
        super.updateTypography()
        rebuildAttributedText()
    }

    private func rebuildAttributedText() {
        guard !relayURL.isEmpty || !token.isEmpty else {
            textView.attributedText = nil
            return
        }
        let regularFont = RCTypography.font(.mono, compatibleWith: traitCollection)
        let emphasizedFont = emphasizedMonoFont()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.lineSpacing = 4
        paragraph.paragraphSpacing = 4

        let keyAttrs: [NSAttributedString.Key: Any] = [
            .font: regularFont,
            .foregroundColor: RCColor.textTertiary,
            .paragraphStyle: paragraph,
        ]
        let urlAttrs: [NSAttributedString.Key: Any] = [
            .font: regularFont,
            .foregroundColor: RCColor.text,
            .paragraphStyle: paragraph,
        ]
        let tokenAttrs: [NSAttributedString.Key: Any] = [
            .font: emphasizedFont,
            .foregroundColor: RCColor.accentText,
            .paragraphStyle: paragraph,
        ]

        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: "RELAY_URL=", attributes: keyAttrs))
        result.append(NSAttributedString(string: relayURL, attributes: urlAttrs))
        result.append(NSAttributedString(string: "\n", attributes: keyAttrs))
        result.append(NSAttributedString(string: "ENROLL_TOKEN=", attributes: keyAttrs))
        result.append(NSAttributedString(string: token, attributes: tokenAttrs))
        textView.attributedText = result
    }

    private func emphasizedMonoFont() -> UIFont {
        let spec = RCTextStyle.mono.spec
        let weight: UIFont.Weight = traitCollection.legibilityWeight == .bold ? .bold : .semibold
        let base = UIFont.monospacedSystemFont(ofSize: spec.size, weight: weight)
        let category = traitCollection.preferredContentSizeCategory == .unspecified
            ? UIScreen.main.traitCollection.preferredContentSizeCategory
            : traitCollection.preferredContentSizeCategory
        return UIFontMetrics(forTextStyle: spec.textStyle).scaledFont(
            for: base,
            maximumPointSize: spec.maximumSize,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category == .unspecified ? .large : category)
        )
    }

    private func headerHeight(width: CGFloat) -> CGFloat {
        let iconSide = headerIcon.pointSize
        let labelWidth = max(0, width - Self.headerInsets.left - iconSide - Self.iconGap - Self.headerInsets.right)
        let labelHeight = ceil(headerLabel.sizeThatFits(CGSize(width: labelWidth, height: .greatestFiniteMagnitude)).height)
        return Self.headerInsets.top + max(iconSide, labelHeight) + Self.headerInsets.bottom
    }

    private func bodyHeight(width: CGFloat) -> CGFloat {
        let inner = max(0, width - Self.bodyInsets.left - Self.bodyInsets.right)
        let textHeight = ceil(textView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        return Self.bodyInsets.top + textHeight + Self.bodyInsets.bottom
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let width = max(0, size.width)
        let height = headerHeight(width: width) + RCLayout.hairline + bodyHeight(width: width)
        return CGSize(width: width, height: ceil(height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        let headerH = headerHeight(width: width)
        let iconSide = headerIcon.pointSize
        let labelX = Self.headerInsets.left + iconSide + Self.iconGap
        let labelWidth = max(0, width - labelX - Self.headerInsets.right)
        let labelHeight = ceil(headerLabel.sizeThatFits(CGSize(width: labelWidth, height: .greatestFiniteMagnitude)).height)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        headerIcon.frame = place(CGRect(x: Self.headerInsets.left, y: (headerH - iconSide) / 2, width: iconSide, height: iconSide))
        headerLabel.frame = place(CGRect(x: labelX, y: (headerH - labelHeight) / 2, width: labelWidth, height: labelHeight))
        separator.frame = CGRect(x: 0, y: headerH, width: width, height: RCLayout.hairline)
        let bodyY = separator.frame.maxY + Self.bodyInsets.top
        let inner = max(0, width - Self.bodyInsets.left - Self.bodyInsets.right)
        let textHeight = ceil(textView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        textView.frame = CGRect(x: Self.bodyInsets.left, y: bodyY, width: inner, height: textHeight)
    }
}
