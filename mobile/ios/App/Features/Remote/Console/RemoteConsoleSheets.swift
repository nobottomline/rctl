import RctlRealtime
import UIKit

/// Compact input sheet for Console actions (Open URL, Type text, Alert, Toast,
/// Banner, Speak, Spook, Launch by bundle ID). Always dark (stage chrome).
@MainActor
final class RemoteConsolePromptSheet: UIViewController, RCSheetScrollable {
    struct FieldSpec {
        var label: String
        var placeholder: String
        var initialText: String = ""
        var isMonospaced: Bool = false
        var keyboardType: UIKeyboardType = .default
        var autocapitalization: UITextAutocapitalizationType = .sentences
        var autocorrection: UITextAutocorrectionType = .default
        var accessibilityIdentifier: String
    }

    struct SegmentedSpec {
        var label: String
        var titles: [String]
        var initialIndex: Int = 0
    }

    struct Config {
        var title: String
        var subtitle: String?
        var fields: [FieldSpec]
        var segmented: SegmentedSpec?
        var submitTitle: String
        var submitIcon: RCIconGlyph?
        /// Optional local validation before submission. Return an error message to block submit.
        var validate: (([String]) -> String?)?
        var onSubmit: @MainActor ([String], Int) async throws -> Void
    }

    private let config: Config
    private let scrollView = UIScrollView()
    private let content = UIView()
    private let titleLabel = RCLabel(style: .title2)
    private let subtitleLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0)
    private let closeButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Close")
    private var fields: [RCTextField] = []
    private var segmentedTitle: RCLabel?
    private var segmentedControl: RCSegmentedControl?
    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let submitButton: RCButton
    private var submitTask: Task<Void, Never>?

    var sheetScrollView: UIScrollView? { scrollView }

    init(config: Config) {
        self.config = config
        submitButton = RCButton(title: config.submitTitle, icon: config.submitIcon, variant: .accent, size: .large)
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        submitTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        view.addSubview(scrollView)

        titleLabel.text = config.title
        titleLabel.accessibilityTraits = .header
        subtitleLabel.text = config.subtitle
        subtitleLabel.isHidden = config.subtitle?.isEmpty != false
        closeButton.onTap = { [weak self] in self?.close() }
        [titleLabel, subtitleLabel, closeButton].forEach(content.addSubview)

        for (index, spec) in config.fields.enumerated() {
            let field = RCTextField(label: spec.label, placeholder: spec.placeholder)
            field.text = spec.initialText
            field.isMonospaced = spec.isMonospaced
            field.textField.keyboardType = spec.keyboardType
            field.textField.autocapitalizationType = spec.autocapitalization
            field.textField.autocorrectionType = spec.autocorrection
            field.textField.returnKeyType = index == config.fields.count - 1 ? .go : .next
            field.textField.accessibilityIdentifier = spec.accessibilityIdentifier
            field.onChange = { [weak self] _ in
                self?.clearError()
            }
            field.onReturn = { [weak self] in
                guard let self else { return true }
                if index + 1 < self.fields.count {
                    _ = self.fields[index + 1].becomeFirstResponder()
                    return false
                }
                self.submit()
                return true
            }
            fields.append(field)
            content.addSubview(field)
        }

        if let seg = config.segmented {
            let label = RCLabel(seg.label, style: .footnote, color: RCColor.textSecondary)
            let control = RCSegmentedControl(
                items: seg.titles.map { RCSegmentedControl.Item(title: $0) },
                selectedIndex: seg.initialIndex
            )
            segmentedTitle = label
            segmentedControl = control
            content.addSubview(label)
            content.addSubview(control)
        }

        errorCallout.isHidden = true
        content.addSubview(errorCallout)

        submitButton.accessibilityIdentifier = "console-sheet-submit"
        submitButton.onTap = { [weak self] in self?.submit() }
        content.addSubview(submitButton)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        submitTask?.cancel()
        submitTask = nil
    }

    private func close() {
        submitTask?.cancel()
        view.endEditing(true)
        RCSheet.dismiss(self)
    }

    private func clearError() {
        guard !errorCallout.isHidden else { return }
        errorCallout.isHidden = true
        view.setNeedsLayout()
    }

    private func showError(_ message: String) {
        errorCallout.text = message
        errorCallout.isHidden = false
        view.setNeedsLayout()
        view.layoutIfNeeded()
        errorCallout.shake()
    }

    private func submit() {
        guard !submitButton.isLoading else { return }
        let values = fields.map(\.text)
        if let problem = config.validate?(values) {
            showError(problem)
            return
        }
        clearError()
        view.endEditing(true)
        submitButton.isLoading = true
        let segIndex = segmentedControl?.selectedIndex ?? 0
        submitTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.config.onSubmit(values, segIndex)
                guard !Task.isCancelled else { return }
                self.submitButton.isLoading = false
                RCHaptics.play(.success)
                RCSheet.dismiss(self)
            } catch is CancellationError {
                self.submitButton.isLoading = false
            } catch {
                self.submitButton.isLoading = false
                self.showError(error.localizedDescription)
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let width = view.bounds.width
        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxFormWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        var y: CGFloat = 24

        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: max(0, inner - 44), height: .greatestFiniteMagnitude)).height)
        closeButton.frame = CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36)
        titleLabel.frame = CGRect(x: x, y: y, width: max(0, inner - 44), height: titleHeight)
        y += titleHeight + 4
        if !subtitleLabel.isHidden {
            let subH = ceil(subtitleLabel.sizeThatFits(CGSize(width: max(0, inner - 44), height: .greatestFiniteMagnitude)).height)
            subtitleLabel.frame = CGRect(x: x, y: y, width: max(0, inner - 44), height: subH)
            y += subH + 16
        } else {
            y += 14
        }

        for field in fields {
            let h = ceil(field.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            field.frame = CGRect(x: x, y: y, width: inner, height: h)
            y += h + 12
        }

        if let segLabel = segmentedTitle, let segControl = segmentedControl {
            let labelH = ceil(segLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            segLabel.frame = CGRect(x: x + 2, y: y, width: inner - 4, height: labelH)
            y += labelH + 6
            let controlH = ceil(segControl.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            segControl.frame = CGRect(x: x, y: y, width: inner, height: controlH)
            y += controlH + 14
        }

        if !errorCallout.isHidden {
            let errH = ceil(errorCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            errorCallout.frame = CGRect(x: x, y: y, width: inner, height: errH)
            y += errH + 14
        }

        let buttonH = ceil(submitButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        submitButton.frame = CGRect(x: x, y: y + 4, width: inner, height: buttonH)
        y = submitButton.frame.maxY + 20

        content.frame = CGRect(x: 0, y: 0, width: width, height: y)
        scrollView.contentSize = CGSize(width: width, height: y + view.safeAreaInsets.bottom)
        let preferred = CGSize(width: width, height: y)
        if abs(preferredContentSize.height - preferred.height) > 0.5 {
            preferredContentSize = preferred
            RCSheet.contentSizeDidChange(for: self)
        }
    }
}

/// JSON macro script runner sheet for `POST /v1/script`.
@MainActor
final class RemoteConsoleScriptSheet: UIViewController, RCSheetScrollable, UITextViewDelegate {
    private let onRun: @MainActor (String) async throws -> Void
    private let scrollView = UIScrollView()
    private let content = UIView()
    private let titleLabel = RCLabel("Run script", style: .title2)
    private let subtitleLabel = RCLabel("JSON actions run sequentially on the device.", style: .subheadline, color: RCColor.textSecondary, lines: 0)
    private let closeButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Close")
    private let editorSurface = RCSurfaceView(style: .card, cornerRadius: RCRadius.md)
    private let textView = UITextView()
    private let placeholderLabel = RCLabel("{\"actions\":[{\"type\":\"tap\",\"x\":0.5,\"y\":0.5}]}", style: .monoSmall, color: RCColor.textQuaternary, lines: 0)
    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let runButton = RCButton(title: "Run Script", icon: .play, variant: .accent, size: .large)
    private var runTask: Task<Void, Never>?

    var sheetScrollView: UIScrollView? { scrollView }

    init(onRun: @escaping @MainActor (String) async throws -> Void) {
        self.onRun = onRun
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        runTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        view.addSubview(scrollView)

        titleLabel.accessibilityTraits = .header
        closeButton.onTap = { [weak self] in
            self?.runTask?.cancel()
            self?.view.endEditing(true)
            if let self { RCSheet.dismiss(self) }
        }

        textView.delegate = self
        textView.backgroundColor = .clear
        textView.font = RCTypography.font(.monoSmall, compatibleWith: traitCollection)
        textView.textColor = RCColor.text
        textView.tintColor = RCColor.accent
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        textView.accessibilityLabel = "Script JSON"
        textView.accessibilityIdentifier = "console-script-input"
        editorSurface.contentView.addSubview(textView)
        placeholderLabel.isUserInteractionEnabled = false
        editorSurface.contentView.addSubview(placeholderLabel)

        errorCallout.isHidden = true
        runButton.accessibilityIdentifier = "console-script-run"
        runButton.onTap = { [weak self] in self?.submit() }

        [titleLabel, subtitleLabel, closeButton, editorSurface, errorCallout, runButton].forEach(content.addSubview)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        runTask?.cancel()
        runTask = nil
    }

    func textViewDidChange(_ textView: UITextView) {
        placeholderLabel.isHidden = !textView.text.isEmpty
        if !errorCallout.isHidden {
            errorCallout.isHidden = true
            view.setNeedsLayout()
        }
    }

    private func submit() {
        guard !runButton.isLoading else { return }
        let raw = textView.text ?? ""
        do {
            _ = try DeviceConsoleValidation.validateScriptJSON(raw)
        } catch {
            showError(error.localizedDescription)
            return
        }
        errorCallout.isHidden = true
        view.endEditing(true)
        runButton.isLoading = true
        runTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.onRun(raw)
                guard !Task.isCancelled else { return }
                self.runButton.isLoading = false
                RCHaptics.play(.success)
                RCSheet.dismiss(self)
            } catch is CancellationError {
                self.runButton.isLoading = false
            } catch {
                self.runButton.isLoading = false
                self.showError(error.localizedDescription)
            }
        }
    }

    private func showError(_ message: String) {
        errorCallout.text = message
        errorCallout.isHidden = false
        view.setNeedsLayout()
        view.layoutIfNeeded()
        errorCallout.shake()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let width = view.bounds.width
        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxFormWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        var y: CGFloat = 24

        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: max(0, inner - 44), height: .greatestFiniteMagnitude)).height)
        closeButton.frame = CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36)
        titleLabel.frame = CGRect(x: x, y: y, width: max(0, inner - 44), height: titleHeight)
        y += titleHeight + 4

        let subH = ceil(subtitleLabel.sizeThatFits(CGSize(width: max(0, inner - 44), height: .greatestFiniteMagnitude)).height)
        subtitleLabel.frame = CGRect(x: x, y: y, width: max(0, inner - 44), height: subH)
        y += subH + 16

        let editorHeight: CGFloat = 148
        editorSurface.frame = CGRect(x: x, y: y, width: inner, height: editorHeight)
        textView.frame = CGRect(origin: .zero, size: CGSize(width: inner, height: editorHeight))
        let placeholderH = ceil(placeholderLabel.sizeThatFits(CGSize(width: max(0, inner - 28), height: .greatestFiniteMagnitude)).height)
        placeholderLabel.frame = CGRect(x: 15, y: 12, width: max(0, inner - 28), height: placeholderH)
        y += editorHeight + 14

        if !errorCallout.isHidden {
            let errH = ceil(errorCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            errorCallout.frame = CGRect(x: x, y: y, width: inner, height: errH)
            y += errH + 14
        }

        let buttonH = ceil(runButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        runButton.frame = CGRect(x: x, y: y, width: inner, height: buttonH)
        y = runButton.frame.maxY + 20

        content.frame = CGRect(x: 0, y: 0, width: width, height: y)
        scrollView.contentSize = CGSize(width: width, height: y + view.safeAreaInsets.bottom)
        let preferred = CGSize(width: width, height: y)
        if abs(preferredContentSize.height - preferred.height) > 0.5 {
            preferredContentSize = preferred
            RCSheet.contentSizeDidChange(for: self)
        }
    }
}
