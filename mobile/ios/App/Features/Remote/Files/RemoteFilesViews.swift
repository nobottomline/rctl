import RctlRealtime
import UIKit

enum RemoteFilePresentation {
    static func glyph(for entry: DeviceFileEntry) -> RCIconGlyph {
        if entry.isDirectory { return .folder }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tiff", "svg":
            return .fileImage
        case "mov", "mp4", "m4v", "mkv", "avi", "webm":
            return .fileVideo
        case "m4a", "mp3", "wav", "aac", "flac", "ogg", "opus", "caf":
            return .fileAudio
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "deb", "ipa", "dmg":
            return .fileArchive
        case "swift", "m", "mm", "h", "c", "cpp", "ts", "tsx", "js", "jsx", "py", "go", "sh", "json", "plist", "xml", "yaml", "yml":
            return .fileCode
        case "txt", "md", "log", "csv", "conf", "cfg", "ini", "rtf", "pdf":
            return .fileText
        default:
            return .file
        }
    }

    static func tileTone(for entry: DeviceFileEntry) -> RCIconTile.Tone {
        entry.isDirectory ? .accent : .neutral
    }

    static func rowContent(for item: RemoteFileRowItem) -> RCListRow.Content {
        let entry = item.entry
        return RCListRow.Content(
            title: entry.name,
            detail: entry.isDirectory ? "Folder" : RemoteFormatters.byteCount(entry.size),
            glyph: glyph(for: entry),
            tileTone: tileTone(for: entry),
            trailing: entry.isDirectory ? .chevron : .none
        )
    }
}

/// Horizontally scrollable breadcrumb strip for the current remote path.
@MainActor
final class RemoteBreadcrumbBarView: RCView {
    var onSelectPath: ((String) -> Void)?

    private let scrollView = UIScrollView()
    private var segments: [(name: String, path: String)] = []
    private var buttons: [BreadcrumbChip] = []
    private var separators: [RCIconView] = []

    override func setUp() {
        backgroundColor = .clear
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.alwaysBounceVertical = false
        addSubview(scrollView)
    }

    func setPath(_ path: String) {
        let next = DeviceFilePath.breadcrumbs(for: path)
        guard next.count != segments.count || zip(next, segments).contains(where: { $0.path != $1.path }) else {
            return
        }
        segments = next
        rebuildChips()
        setNeedsLayout()
        layoutIfNeeded()
        scrollToEnd()
    }

    private func rebuildChips() {
        buttons.forEach { $0.removeFromSuperview() }
        separators.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        separators.removeAll()

        for (index, segment) in segments.enumerated() {
            if index > 0 {
                let chevron = RCIconView(.chevronRight, pointSize: 12)
                chevron.tintColor = RCColor.textQuaternary
                chevron.isAccessibilityElement = false
                scrollView.addSubview(chevron)
                separators.append(chevron)
            }
            let isCurrent = index == segments.count - 1
            let chip = BreadcrumbChip(title: segment.name, isCurrent: isCurrent)
            chip.accessibilityLabel = segment.path == "/" ? "Root folder" : segment.name
            chip.accessibilityTraits = isCurrent ? [.button, .selected] : .button
            let targetPath = segment.path
            chip.addTapAction { [weak self] in
                RCHaptics.play(.light)
                self?.onSelectPath?(targetPath)
            }
            scrollView.addSubview(chip)
            buttons.append(chip)
        }
    }

    private func scrollToEnd() {
        let overflow = scrollView.contentSize.width - scrollView.bounds.width
        guard overflow > 0 else {
            scrollView.setContentOffset(.zero, animated: false)
            return
        }
        scrollView.setContentOffset(CGPoint(x: overflow, y: 0), animated: false)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let chipHeight = max(32, ceil(RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection)) + 14)
        return CGSize(width: size.width, height: max(RCLayout.minimumHitTarget, chipHeight + 6))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        let chipHeight = max(32, ceil(RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection)) + 14)
        let centerY = bounds.height / 2
        var x: CGFloat = 0

        for (index, chip) in buttons.enumerated() {
            if index > 0 {
                let sep = separators[index - 1]
                let sepSide: CGFloat = 12
                sep.frame = RCLayout.pixelAligned(CGRect(x: x + 2, y: centerY - sepSide / 2, width: sepSide, height: sepSide))
                x = sep.frame.maxX + 2
            }
            let fit = chip.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: chipHeight))
            chip.frame = RCLayout.pixelAligned(CGRect(x: x, y: centerY - chipHeight / 2, width: ceil(fit.width), height: chipHeight))
            x = chip.frame.maxX
        }
        scrollView.contentSize = CGSize(width: x, height: bounds.height)
    }
}

@MainActor
private final class BreadcrumbChip: RCControl {
    private let label = RCLabel(style: .footnoteStrong, lines: 1)
    private let isCurrent: Bool

    init(title: String, isCurrent: Bool) {
        self.isCurrent = isCurrent
        super.init(frame: .zero)
        label.text = title
        addSubview(label)
        applyCornerRadius(RCRadius.sm)
        updateAppearance()
    }

    override func setUp() {
        isAccessibilityElement = true
        label.isUserInteractionEnabled = false
    }

    override var isHighlighted: Bool {
        didSet {
            alpha = isHighlighted ? 0.65 : 1
        }
    }

    override func updateAppearance() {
        backgroundColor = isCurrent ? RCColor.elevated : RCColor.surfaceSunken
        layer.borderWidth = isCurrent ? RCLayout.hairline : 0
        layer.borderColor = RCColor.lineStrong.cgColor(for: self)
        label.color = isCurrent ? RCColor.text : RCColor.textSecondary
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fit = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: size.height))
        return CGSize(width: max(32, ceil(fit.width) + 20), height: max(32, ceil(fit.height) + 12))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let fit = label.sizeThatFits(CGSize(width: max(0, bounds.width - 16), height: bounds.height))
        label.frame = RCLayout.pixelAligned(CGRect(
            x: (bounds.width - fit.width) / 2,
            y: (bounds.height - fit.height) / 2,
            width: ceil(fit.width),
            height: ceil(fit.height)
        ))
    }
}

/// Bottom sheet showing a remote file's exact metadata and actions.
@MainActor
final class RemoteFileDetailSheetController: UIViewController, RCSheetScrollable {
    var onDownloadShare: (() -> Void)?
    var onSaveToFiles: (() -> Void)?
    var onCopyPath: (() -> Void)?
    var onDelete: (() -> Void)?

    private let item: RemoteFileRowItem
    private let canWrite: Bool

    private let scrollView = UIScrollView()
    private let iconTile: RCIconTile
    private let titleLabel = RCLabel(style: .title2, lines: 0)
    private let subtitleLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 1)
    private let factsGroup = RCListGroupView()
    private let pathRow: RCKeyValueRow
    private let sizeRow: RCKeyValueRow

    private let shareButton = RCButton(title: "Download and share", icon: .share, variant: .accent, size: .large)
    private let saveButton = RCButton(title: "Save to Files", icon: .download, variant: .secondary, size: .medium)
    private let copyPathButton = RCButton(title: "Copy path", icon: .copy, variant: .secondary, size: .medium)
    private let deleteButton = RCButton(title: "Delete file", icon: .trash2, variant: .destructiveSoft, size: .medium)

    var sheetScrollView: UIScrollView? { scrollView }

    init(item: RemoteFileRowItem, canWrite: Bool) {
        self.item = item
        self.canWrite = canWrite
        self.iconTile = RCIconTile(
            glyph: RemoteFilePresentation.glyph(for: item.entry),
            tone: RemoteFilePresentation.tileTone(for: item.entry),
            side: 44
        )
        self.pathRow = RCKeyValueRow(content: RCKeyValueRow.Content(
            label: "Path",
            value: item.fullPath,
            valueIsMonospaced: true,
            isCopyable: true,
            wrapsValue: true
        ))
        self.sizeRow = RCKeyValueRow(content: RCKeyValueRow.Content(
            label: "Size",
            value: "\(RemoteFormatters.byteCount(item.size)) (\(item.size) bytes)",
            valueIsMonospaced: true
        ))
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RCColor.surface
        scrollView.alwaysBounceVertical = false
        view.addSubview(scrollView)

        titleLabel.text = item.name
        titleLabel.accessibilityTraits = .header
        subtitleLabel.text = RemoteFormatters.byteCount(item.size)

        factsGroup.separatorInset = RCKeyValueRow.insets.left
        factsGroup.setItems([
            RCListGroupView.Item(id: "path", view: pathRow),
            RCListGroupView.Item(id: "size", view: sizeRow),
        ], animated: false)

        shareButton.accessibilityIdentifier = "file-detail-share"
        shareButton.onTap = { [weak self] in
            guard let self else { return }
            let action = self.onDownloadShare
            RCSheet.dismiss(self) { action?() }
        }
        saveButton.accessibilityIdentifier = "file-detail-save"
        saveButton.onTap = { [weak self] in
            guard let self else { return }
            let action = self.onSaveToFiles
            RCSheet.dismiss(self) { action?() }
        }
        copyPathButton.accessibilityIdentifier = "file-detail-copy-path"
        copyPathButton.onTap = { [weak self] in
            guard let self else { return }
            let action = self.onCopyPath
            RCSheet.dismiss(self) { action?() }
        }
        deleteButton.accessibilityIdentifier = "file-detail-delete"
        deleteButton.isHidden = !canWrite
        deleteButton.onTap = { [weak self] in
            guard let self else { return }
            let action = self.onDelete
            RCSheet.dismiss(self) { action?() }
        }

        for subview in [iconTile, titleLabel, subtitleLabel, factsGroup, shareButton, saveButton, copyPathButton, deleteButton] as [UIView] {
            scrollView.addSubview(subview)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let width = view.bounds.width > 0 ? view.bounds.width : 375
        let contentHeight = layoutContent(width: width)
        scrollView.contentSize = CGSize(width: width, height: contentHeight + view.safeAreaInsets.bottom)
        let targetSize = CGSize(width: width, height: ceil(contentHeight))
        if abs(preferredContentSize.height - targetSize.height) > 0.5 {
            preferredContentSize = targetSize
            RCSheet.contentSizeDidChange(for: self)
        }
    }

    @discardableResult
    private func layoutContent(width: CGFloat) -> CGFloat {
        let inset = RCLayout.gutter
        let columnWidth = max(120, width - inset * 2)
        var y: CGFloat = RCSpace.xl + RCSpace.xs

        let tileSide: CGFloat = 44
        iconTile.frame = CGRect(x: inset, y: y, width: tileSide, height: tileSide)
        let textX = inset + tileSide + RCSpace.md
        let textW = max(80, width - inset - textX)
        let titleH = ceil(titleLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        let subH = ceil(subtitleLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        titleLabel.frame = RCLayout.pixelAligned(CGRect(x: textX, y: y, width: textW, height: titleH))
        subtitleLabel.frame = RCLayout.pixelAligned(CGRect(x: textX, y: titleLabel.frame.maxY + 2, width: textW, height: subH))
        y = max(iconTile.frame.maxY, subtitleLabel.frame.maxY) + RCSpace.lg

        let factsH = ceil(factsGroup.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
        factsGroup.frame = RCLayout.pixelAligned(CGRect(x: inset, y: y, width: columnWidth, height: factsH))
        y = factsGroup.frame.maxY + RCSpace.lg

        let visibleButtons = [shareButton, saveButton, copyPathButton, deleteButton].filter { !$0.isHidden }
        for (idx, button) in visibleButtons.enumerated() {
            if idx > 0 { y += RCSpace.sm }
            let h = ceil(button.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            button.frame = RCLayout.pixelAligned(CGRect(x: inset, y: y, width: columnWidth, height: h))
            y = button.frame.maxY
        }

        return y + RCSpace.lg
    }
}
