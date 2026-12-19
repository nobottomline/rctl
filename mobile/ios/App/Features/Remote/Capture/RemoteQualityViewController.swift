import RctlRealtime
import UIKit

/// Dark-stage Stream Quality sheet: displays current stream profile values
/// and applies Smooth / Balanced / Saver presets (LAN `/config`, or
/// `screen.quality.set` over the relay).
@MainActor
final class RemoteQualityViewController: UIViewController, RCSheetScrollable {
    private let viewModel: RemoteQualityViewModel
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private let scrollView = UIScrollView()
    private let content = RemoteQualityContentView()
    private var selectTask: Task<Void, Never>?

    var sheetScrollView: UIScrollView? { scrollView }

    init(viewModel: RemoteQualityViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        selectTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        view.addSubview(scrollView)

        content.subtitleText = viewModel.deviceName
        content.onDone = { [weak self] in self?.close() }
        content.onSelectPreset = { [weak self] preset in self?.handleSelect(preset) }

        renderer.observe(viewModel)
        renderer.renderNow()
        viewModel.loadCurrentQuality()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            finishDismissal()
        }
    }

    func finishDismissal() {
        selectTask?.cancel()
        selectTask = nil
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
        scrollView.contentSize = CGSize(width: width, height: height + view.safeAreaInsets.bottom)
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
        RCSheet.dismiss(self)
    }

    private func render() {
        content.apply(viewModel)
        view.setNeedsLayout()
    }

    private func handleSelect(_ preset: DeviceQualityPreset) {
        guard selectTask == nil else { return }
        selectTask = Task { [weak self] in
            guard let self else { return }
            defer { self.selectTask = nil }
            let ok = await self.viewModel.selectPreset(preset)
            guard !Task.isCancelled else { return }
            if ok {
                RCHaptics.play(.success)
                RCToast.show("Quality set to \(preset.title)", tone: .success, icon: .gauge, duration: 2)
            } else {
                RCHaptics.play(.error)
            }
        }
    }
}

// MARK: - Content view

@MainActor
private final class RemoteQualityContentView: RCView {
    var onDone: (() -> Void)?
    var onSelectPreset: ((DeviceQualityPreset) -> Void)?

    var subtitleText: String? {
        didSet { subtitleLabel.text = subtitleText }
    }

    private let titleLabel = RCLabel("Quality", style: .title2)
    private let subtitleLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary)
    private let doneButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Done")

    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)

    private let currentHeader = RCSectionHeader(title: "Current stream")
    private let currentCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let scaleRow = RCKeyValueRow(label: "Scale", value: "Device default", valueIsMonospaced: true)
    private let fpsRow = RCKeyValueRow(label: "Frame rate", value: "—", valueIsMonospaced: true)
    private let bitrateRow = RCKeyValueRow(label: "Bitrate", value: "—", valueIsMonospaced: true)
    private let currentSeparators = [RCSeparator(), RCSeparator()]

    private let presetsHeader = RCSectionHeader(title: "Presets")
    private let presetsCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let presetRows: [QualityPresetRow] = DeviceQualityPreset.all.map { QualityPresetRow(preset: $0) }
    private let presetSeparators: [RCSeparator] = (0..<max(0, DeviceQualityPreset.all.count - 1)).map { _ in RCSeparator() }

    private let sharedEncoderNote = RCLabel(
        "The device shares one video encoder across all viewers.",
        style: .footnote,
        color: RCColor.textTertiary,
        lines: 0
    )

    private static let gutter: CGFloat = 20

    override func setUp() {
        titleLabel.accessibilityTraits = .header
        doneButton.haptic = .selection
        doneButton.onTap = { [weak self] in self?.onDone?() }
        errorCallout.isHidden = true

        [scaleRow, fpsRow, bitrateRow].forEach(currentCard.contentView.addSubview)
        currentSeparators.forEach(currentCard.contentView.addSubview)

        for row in presetRows {
            row.onTap = { [weak self] preset in self?.onSelectPreset?(preset) }
            presetsCard.contentView.addSubview(row)
        }
        presetSeparators.forEach(presetsCard.contentView.addSubview)

        [titleLabel, subtitleLabel, doneButton, errorCallout,
         currentHeader, currentCard, presetsHeader, presetsCard, sharedEncoderNote].forEach(addSubview)
    }

    func apply(_ vm: RemoteQualityViewModel) {
        if let block = vm.availability.block {
            errorCallout.text = block.message
            errorCallout.isHidden = false
        } else if vm.lockedByLocalViewer {
            errorCallout.text = "A viewer on the local network is setting the stream quality. Presets apply after it closes."
            errorCallout.isHidden = false
        } else if let err = vm.errorMessage, !err.isEmpty {
            errorCallout.text = err
            errorCallout.isHidden = false
        } else {
            errorCallout.isHidden = true
        }

        scaleRow.value = vm.currentScaleText
        fpsRow.value = vm.currentFPSText
        bitrateRow.value = vm.currentBitrateText

        for row in presetRows {
            let selected = vm.selectedPreset?.id == row.preset.id
            let loading = vm.applyingPresetID == row.preset.id
            row.configure(selected: selected, loading: loading, enabled: vm.canSelectPresets)
        }
        setNeedsLayout()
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
        func place(_ view: UIView, _ frame: CGRect) {
            if apply { view.frame = frame }
        }

        var y: CGFloat = 24
        let titleHeight = RCTypography.lineHeight(.title2, compatibleWith: traitCollection)
        let subtitleHeight = RCTypography.lineHeight(.subheadline, compatibleWith: traitCollection)
        place(doneButton, CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36))
        place(titleLabel, CGRect(x: x, y: y, width: max(0, inner - 48), height: titleHeight))
        y += titleHeight + 2
        place(subtitleLabel, CGRect(x: x, y: y, width: max(0, inner - 48), height: subtitleHeight))
        y += subtitleHeight + 16

        if !errorCallout.isHidden {
            let h = ceil(errorCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(errorCallout, CGRect(x: x, y: y, width: inner, height: h))
            y += h + 12
        }

        // Current stream card
        place(currentHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 36
        var ry: CGFloat = 4
        let infoRows = [scaleRow, fpsRow, bitrateRow]
        for (idx, row) in infoRows.enumerated() {
            let h = row.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
            place(row, CGRect(x: 0, y: ry, width: inner, height: h))
            ry += h
            if idx < currentSeparators.count {
                place(currentSeparators[idx], CGRect(x: 16, y: ry - RCLayout.hairline / 2, width: max(0, inner - 32), height: RCLayout.hairline))
            }
        }
        ry += 4
        place(currentCard, CGRect(x: x, y: y, width: inner, height: ry))
        y += ry + 18

        // Presets card
        place(presetsHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 36
        ry = 4
        for (idx, row) in presetRows.enumerated() {
            let h = row.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
            place(row, CGRect(x: 0, y: ry, width: inner, height: h))
            ry += h
            if idx < presetSeparators.count {
                place(presetSeparators[idx], CGRect(x: 16, y: ry - RCLayout.hairline / 2, width: max(0, inner - 32), height: RCLayout.hairline))
            }
        }
        ry += 4
        place(presetsCard, CGRect(x: x, y: y, width: inner, height: ry))
        y += ry + 12

        let noteH = ceil(sharedEncoderNote.sizeThatFits(CGSize(width: max(0, inner - 4), height: .greatestFiniteMagnitude)).height)
        place(sharedEncoderNote, CGRect(x: x + 2, y: y, width: max(0, inner - 4), height: noteH))
        y += noteH + 20

        return ceil(y)
    }
}

@MainActor
private final class QualityPresetRow: RCControl {
    let preset: DeviceQualityPreset
    var onTap: ((DeviceQualityPreset) -> Void)?

    private let titleLabel: RCLabel
    private let detailLabel: RCLabel
    private let checkIcon = RCIconView(.check, pointSize: 16, strokeWidth: 2.5)
    private let spinner = RCSpinner(diameter: 16, lineWidth: 2)
    private var selectedState = false
    private var loadingState = false

    private static let insets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)

    init(preset: DeviceQualityPreset) {
        self.preset = preset
        titleLabel = RCLabel(preset.title, style: .bodyStrong, lines: 2)
        detailLabel = RCLabel(preset.subtitle, style: .footnote, color: RCColor.textSecondary, lines: 0)
        super.init(frame: .zero)
        [titleLabel, detailLabel, checkIcon, spinner].forEach {
            $0.isUserInteractionEnabled = false
            $0.isAccessibilityElement = false
            addSubview($0)
        }
        checkIcon.isHidden = true
        updateAppearance()
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        addTapAction { [weak self] in
            guard let self, self.isEnabled else { return }
            RCHaptics.play(.selection)
            self.onTap?(self.preset)
        }
    }

    func configure(selected: Bool, loading: Bool, enabled: Bool) {
        selectedState = selected
        loadingState = loading
        isEnabled = enabled
        checkIcon.isHidden = !selected || loading
        if loading {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
        alpha = enabled || loading ? 1 : 0.45
        accessibilityLabel = preset.title
        accessibilityValue = selected ? "\(preset.subtitle), selected" : preset.subtitle
        var traits: UIAccessibilityTraits = .button
        if selected { traits.insert(.selected) }
        if !enabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
        updateAppearance()
    }

    override func updateAppearance() {
        checkIcon.tintColor = RCColor.accentText
        spinner.tintColor = RCColor.accentText
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let highlighted = isHighlighted
            RCMotion.animate(duration: highlighted ? RCMotion.pressDuration : RCMotion.releaseDuration) {
                self.backgroundColor = highlighted ? RCColor.lineStrong : .clear
            }
        }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let trailing: CGFloat = 28
        let textW = max(0, size.width - Self.insets.left - Self.insets.right - trailing)
        let titleH = ceil(titleLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        let detailH = ceil(detailLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        let h = Self.insets.top + titleH + 3 + detailH + Self.insets.bottom
        return CGSize(width: size.width, height: max(56, ceil(h)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let trailing: CGFloat = 28
        let textW = max(0, bounds.width - Self.insets.left - Self.insets.right - trailing)
        let titleH = ceil(titleLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        let detailH = ceil(detailLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        let totalTextH = titleH + 3 + detailH
        let top = max(Self.insets.top, ((bounds.height - totalTextH) / 2).rounded())
        titleLabel.frame = CGRect(x: Self.insets.left, y: top, width: textW, height: titleH)
        detailLabel.frame = CGRect(x: Self.insets.left, y: titleLabel.frame.maxY + 3, width: textW, height: detailH)
        let iconX = bounds.width - Self.insets.right - 16
        let iconY = ((bounds.height - 16) / 2).rounded()
        checkIcon.frame = CGRect(x: iconX, y: iconY, width: 16, height: 16)
        spinner.frame = CGRect(x: iconX, y: iconY, width: 16, height: 16)
    }
}
