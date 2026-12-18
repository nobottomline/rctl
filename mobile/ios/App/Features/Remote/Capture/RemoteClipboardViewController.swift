import UIKit

/// Dark-stage Clipboard tool sheet: read the remote device's clipboard, edit
/// text, copy to this phone, or send this phone's clipboard to the device
/// (LAN HTTP, or `clipboard.*` operations over the relay).
@MainActor
final class RemoteClipboardViewController: UIViewController, RCSheetScrollable {
    private let viewModel: RemoteClipboardViewModel
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private let scrollView = UIScrollView()
    private let content = RemoteClipboardContentView()
    private var keyboardOverlap: CGFloat = 0
    private var sendActionTask: Task<Void, Never>?

    var sheetScrollView: UIScrollView? { scrollView }

    init(viewModel: RemoteClipboardViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        sendActionTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        view.addSubview(scrollView)

        content.subtitleText = viewModel.deviceName
        content.onDone = { [weak self] in self?.close() }
        content.onRefresh = { [weak self] in self?.viewModel.refresh() }
        content.onTextChange = { [weak self] text in self?.viewModel.draftText = text }
        content.onSendDraft = { [weak self] in self?.handleSendDraft() }
        content.onCopyToPhone = { [weak self] in self?.handleCopyToPhone() }
        content.onSendFromPhone = { [weak self] in self?.handleSendFromPhone() }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardWillChange(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillChange(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)

        renderer.observe(viewModel)
        renderer.renderNow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.refresh()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            finishDismissal()
        }
    }

    func finishDismissal() {
        sendActionTask?.cancel()
        sendActionTask = nil
        viewModel.cleanup()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let width = view.bounds.width
        let height = content.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        if content.frame.size != CGSize(width: width, height: height) {
            content.frame = CGRect(x: 0, y: 0, width: width, height: height)
        }
        let bottomInset = max(view.safeAreaInsets.bottom, keyboardOverlap)
        scrollView.contentSize = CGSize(width: width, height: height + bottomInset)
        let preferred = CGSize(width: width, height: height)
        if abs(preferredContentSize.height - preferred.height) > 0.5 {
            preferredContentSize = preferred
            RCSheet.contentSizeDidChange(for: self)
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    private func close() {
        content.resignEditor()
        RCSheet.dismiss(self)
    }

    private func render() {
        content.apply(viewModel)
        view.setNeedsLayout()
    }

    @objc private func keyboardWillChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let overlap = notification.name == UIResponder.keyboardWillHideNotification
            ? 0
            : RCKeyboardObserver.overlap(of: endFrame, in: view)
        guard abs(overlap - keyboardOverlap) > 0.5 else { return }
        keyboardOverlap = overlap
        view.setNeedsLayout()
    }

    private func handleSendDraft() {
        guard sendActionTask == nil else { return }
        content.resignEditor()
        sendActionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sendActionTask = nil }
            let ok = await self.viewModel.sendDraft()
            guard !Task.isCancelled else { return }
            if ok {
                RCHaptics.play(.success)
                RCToast.show("Sent to \(self.viewModel.deviceName)", tone: .success, icon: .clipboardCheck, duration: 2)
            } else {
                RCHaptics.play(.error)
            }
        }
    }

    private func handleCopyToPhone() {
        if viewModel.copyToPhone() {
            RCHaptics.play(.success)
            let localName = UIDevice.current.model
            RCToast.show("Copied to \(localName)", tone: .success, icon: .clipboardCopy, duration: 2)
        } else {
            RCHaptics.play(.warning)
        }
    }

    private func handleSendFromPhone() {
        guard sendActionTask == nil else { return }
        content.resignEditor()
        sendActionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sendActionTask = nil }
            let ok = await self.viewModel.sendFromPhone()
            guard !Task.isCancelled else { return }
            if ok {
                RCHaptics.play(.success)
                RCToast.show("Sent clipboard to \(self.viewModel.deviceName)", tone: .success, icon: .clipboardCheck, duration: 2)
            } else {
                RCHaptics.play(.warning)
            }
        }
    }
}

// MARK: - Content view

@MainActor
private final class RemoteClipboardContentView: RCView, UITextViewDelegate {
    var onDone: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onTextChange: ((String) -> Void)?
    var onSendDraft: (() -> Void)?
    var onCopyToPhone: (() -> Void)?
    var onSendFromPhone: (() -> Void)?

    var subtitleText: String? {
        didSet { subtitleLabel.text = subtitleText }
    }

    private let titleLabel = RCLabel("Clipboard", style: .title2)
    private let subtitleLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary)
    private let refreshButton = RCIconButton(icon: .refreshCw, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Refresh clipboard")
    private let doneButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Done")

    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let editorCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let editorHeaderLabel = RCLabel("Device clipboard", style: .caption, color: RCColor.textTertiary)
    private let byteCountLabel = RCLabel(style: .caption, color: RCColor.textTertiary, alignment: .right)
    private let textView = UITextView()
    private let placeholderLabel = RCLabel("Clipboard is empty", style: .body, color: RCColor.textQuaternary)
    private let loadingSpinner = RCSpinner(diameter: 18, lineWidth: 2)

    private let sendButton = RCButton(title: "Send to device", icon: .send, variant: .accent, size: .large)
    private let copyHereButton: RCButton
    private let sendFromHereButton: RCButton
    private let noteLabel = RCLabel("Plain text up to 64 KB.", style: .footnote, color: RCColor.textTertiary, lines: 0)

    private var updatingTextProgrammatically = false
    private static let gutter: CGFloat = 20

    override init(frame: CGRect) {
        copyHereButton = RCButton(title: "Copy here", icon: .clipboardCopy, variant: .secondary, size: .medium)
        sendFromHereButton = RCButton(title: "Paste & send", icon: .clipboardPaste, variant: .secondary, size: .medium)
        super.init(frame: frame)
    }

    override func setUp() {
        titleLabel.accessibilityTraits = .header
        refreshButton.haptic = .light
        refreshButton.onTap = { [weak self] in self?.onRefresh?() }
        doneButton.haptic = .selection
        doneButton.onTap = { [weak self] in self?.onDone?() }

        errorCallout.isHidden = true
        byteCountLabel.usesMonospacedDigits = true

        textView.backgroundColor = .clear
        textView.textColor = RCColor.text
        textView.tintColor = RCColor.accent
        textView.font = RCTypography.font(.body, compatibleWith: traitCollection)
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.autocorrectionType = .no
        textView.keyboardAppearance = .dark
        textView.delegate = self
        textView.accessibilityLabel = "Device clipboard text"

        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false

        [editorHeaderLabel, byteCountLabel, loadingSpinner, textView, placeholderLabel].forEach(editorCard.contentView.addSubview)

        sendButton.onTap = { [weak self] in self?.onSendDraft?() }
        copyHereButton.onTap = { [weak self] in self?.onCopyToPhone?() }
        sendFromHereButton.onTap = { [weak self] in self?.onSendFromPhone?() }

        [titleLabel, subtitleLabel, refreshButton, doneButton, errorCallout, editorCard,
         sendButton, copyHereButton, sendFromHereButton, noteLabel].forEach(addSubview)
    }

    override func updateTypography() {
        textView.font = RCTypography.font(.body, compatibleWith: traitCollection)
    }

    func resignEditor() {
        textView.resignFirstResponder()
    }

    func apply(_ vm: RemoteClipboardViewModel) {
        let note = "Plain text up to \(vm.sendLimitBytes / 1_024) KB."
        if noteLabel.text != note { noteLabel.text = note }
        if let block = vm.availability.block {
            errorCallout.text = block.message
            errorCallout.isHidden = false
        } else if let err = vm.errorMessage, !err.isEmpty {
            errorCallout.text = err
            errorCallout.isHidden = false
        } else {
            errorCallout.isHidden = true
        }

        if textView.text != vm.draftText {
            updatingTextProgrammatically = true
            textView.text = vm.draftText
            updatingTextProgrammatically = false
        }
        placeholderLabel.isHidden = !vm.draftText.isEmpty || vm.isLoading
        textView.isEditable = vm.availability.isAvailable && !vm.isSending

        if vm.isLoading {
            loadingSpinner.startAnimating()
        } else {
            loadingSpinner.stopAnimating()
        }
        refreshButton.isEnabled = vm.availability.isAvailable && !vm.isLoading && !vm.isSending

        let bytes = vm.utf8ByteCount
        if bytes > 0 {
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            byteCountLabel.text = vm.isOverLimit ? "\(formatted) / \(vm.sendLimitBytes / 1_024) KB" : formatted
            byteCountLabel.color = vm.isOverLimit ? RCColor.dangerText : RCColor.textTertiary
            byteCountLabel.isHidden = false
        } else {
            byteCountLabel.isHidden = true
        }

        sendButton.isEnabled = vm.canSendDraft
        sendButton.isLoading = vm.isSending
        copyHereButton.isEnabled = vm.canCopyToPhone && !vm.isLoading
        sendFromHereButton.isEnabled = vm.availability.isAvailable && !vm.isSending

        setNeedsLayout()
    }

    func textViewDidChange(_ textView: UITextView) {
        guard !updatingTextProgrammatically else { return }
        placeholderLabel.isHidden = !textView.text.isEmpty
        onTextChange?(textView.text)
    }

    private func columnFrame(width: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let available = width - Self.gutter * 2
        let columnWidth = min(available, RCLayout.maxFormWidth)
        return (Self.gutter + (available - columnWidth) / 2, columnWidth)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(width: size.width, apply: false))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = layout(width: bounds.width, apply: true)
    }

    private func layout(width: CGFloat, apply: Bool) -> CGFloat {
        let column = columnFrame(width: width)
        let x = column.x
        let inner = column.width
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        func place(_ view: UIView, _ frame: CGRect) {
            if apply { view.frame = frame }
        }

        var y: CGFloat = 24
        let titleHeight = RCTypography.lineHeight(.title2, compatibleWith: traitCollection)
        let subtitleHeight = RCTypography.lineHeight(.subheadline, compatibleWith: traitCollection)
        place(doneButton, CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36))
        place(refreshButton, CGRect(x: x + inner - 36 - 8 - 36, y: y - 2, width: 36, height: 36))
        let headerTextW = max(0, inner - 88)
        place(titleLabel, CGRect(x: x, y: y, width: headerTextW, height: titleHeight))
        y += titleHeight + 2
        place(subtitleLabel, CGRect(x: x, y: y, width: headerTextW, height: subtitleHeight))
        y += subtitleHeight + 16

        if !errorCallout.isHidden {
            let h = ceil(errorCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(errorCallout, CGRect(x: x, y: y, width: inner, height: h))
            y += h + 12
        }

        // Editor card
        let pad: CGFloat = 14
        let cardInner = max(0, inner - pad * 2)
        let captionH = RCTypography.lineHeight(.caption, compatibleWith: traitCollection)
        let editorHeight: CGFloat = stacked ? 156 : 124
        let cardHeight = pad + captionH + 8 + editorHeight + pad
        place(editorCard, CGRect(x: x, y: y, width: inner, height: cardHeight))
        if apply {
            let byteW = byteCountLabel.isHidden ? 0 : min(cardInner * 0.45, ceil(byteCountLabel.sizeThatFits(.zero).width))
            editorHeaderLabel.frame = CGRect(x: pad, y: pad, width: max(0, cardInner - byteW - 24), height: captionH)
            byteCountLabel.frame = CGRect(x: pad + cardInner - byteW, y: pad, width: byteW, height: captionH)
            loadingSpinner.frame = CGRect(x: pad + cardInner - 18, y: pad + (captionH - 18) / 2, width: 18, height: 18)
            let tvFrame = CGRect(x: pad, y: pad + captionH + 8, width: cardInner, height: editorHeight)
            textView.frame = tvFrame
            let phH = RCTypography.lineHeight(.body, compatibleWith: traitCollection)
            placeholderLabel.frame = CGRect(x: tvFrame.minX, y: tvFrame.minY, width: cardInner, height: phH)
        }
        y += cardHeight + 14

        let sendH = ceil(sendButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        place(sendButton, CGRect(x: x, y: y, width: inner, height: sendH))
        y += sendH + 10

        if stacked {
            let ch = ceil(copyHereButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(copyHereButton, CGRect(x: x, y: y, width: inner, height: ch))
            y += ch + 10
            let sh = ceil(sendFromHereButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(sendFromHereButton, CGRect(x: x, y: y, width: inner, height: sh))
            y += sh + 12
        } else {
            let gap: CGFloat = 10
            let bw = (inner - gap) / 2
            let bh = max(
                ceil(copyHereButton.sizeThatFits(CGSize(width: bw, height: .greatestFiniteMagnitude)).height),
                ceil(sendFromHereButton.sizeThatFits(CGSize(width: bw, height: .greatestFiniteMagnitude)).height)
            )
            place(copyHereButton, CGRect(x: x, y: y, width: bw, height: bh))
            place(sendFromHereButton, CGRect(x: x + bw + gap, y: y, width: bw, height: bh))
            y += bh + 12
        }

        let noteH = ceil(noteLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        place(noteLabel, CGRect(x: x + 2, y: y, width: max(0, inner - 4), height: noteH))
        y += noteH + 20

        return ceil(y)
    }
}
