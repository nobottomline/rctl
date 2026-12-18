import RctlRealtime
import UIKit

/// Device orientation lock over `/v1/orientation` (LAN). Automatic follows
/// the device's sensor; the others lock its interface. The current state is
/// read when the sheet opens; rows stay in place while it loads, so nothing
/// moves when the answer arrives.
@MainActor
final class RemoteOrientationViewController: RemoteInputSheetController {
    private let api: any RemoteInputDeviceAPI
    private let group = RCListGroupView()
    private var rows: [RemoteOrientationChoice: RCListRow] = [:]
    private let messageLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private var current: RemoteOrientationChoice?
    private var pending: RemoteOrientationChoice?
    private var supported = true
    // Only mutated on @MainActor; cancelled on deinit when no other references exist.
    nonisolated(unsafe) private var task: Task<Void, Never>?

    init(api: any RemoteInputDeviceAPI) {
        self.api = api
        super.init(title: "Orientation", subtitle: "Lock the screen to one orientation, or let it follow how the device is held.")
    }

    deinit {
        task?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        var items: [RCListGroupView.Item] = []
        for choice in RemoteOrientationChoice.allCases {
            let row = RCListRow(content: content(for: choice))
            row.onTap = { [weak self] in self?.select(choice) }
            rows[choice] = row
            items.append(.init(id: "orientation-\(choice.rawValue)", view: row))
        }
        group.setItems(items, animated: false)
        contentView.addSubview(group)
        messageLabel.text = "Reading the current orientation…"
        contentView.addSubview(messageLabel)
        load()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            task?.cancel()
            task = nil
        }
    }

    private func content(for choice: RemoteOrientationChoice) -> RCListRow.Content {
        let glyph: RCIconGlyph = switch choice {
        case .automatic: .rotateCw
        case .portrait, .portraitUpsideDown: .smartphone
        case .landscapeLeft, .landscapeRight: .rectangleHorizontal
        }
        let selected = (pending ?? current) == choice
        let trailing: RCListRow.Trailing = pending == choice ? .badge(text: "Applying", tone: .neutral, busy: true) : (selected ? .check : .none)
        return .init(title: choice.title, glyph: glyph, tileTone: selected ? .accent : .neutral, trailing: trailing,
                     appearsEnabled: supported && pending == nil)
    }

    private func refreshRows() {
        for (choice, row) in rows { row.configure(content(for: choice), animated: true) }
    }

    private func load() {
        task?.cancel()
        task = Task { [weak self, api] in
            do {
                let status = try await api.orientation()
                guard let self, !Task.isCancelled else { return }
                self.supported = status.supported
                self.current = status.choice
                self.messageLabel.text = status.supported ? nil : "This device does not offer orientation control."
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.supported = !Self.isUnsupported(error)
                self.messageLabel.text = self.supported
                    ? "The current orientation could not be read. Choosing one still applies it."
                    : "This device does not offer orientation control."
            }
            self?.refreshRows()
            self?.relayout()
        }
    }

    private func select(_ choice: RemoteOrientationChoice) {
        guard supported, pending == nil, choice != current else { return }
        pending = choice
        refreshRows()
        task?.cancel()
        task = Task { [weak self, api] in
            do {
                try await api.setOrientation(choice)
                guard let self, !Task.isCancelled else { return }
                self.current = choice
                self.messageLabel.text = nil
                RCHaptics.play(.success)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                RCHaptics.play(.warning)
                self.messageLabel.text = Self.isUnsupported(error)
                    ? "This device does not offer orientation control."
                    : "The device did not change its orientation. Try again."
            }
            self?.pending = nil
            self?.refreshRows()
            self?.relayout()
        }
    }

    private static func isUnsupported(_ error: Error) -> Bool {
        if case let .http(status, _) = error as? LocalDeviceAPIError { return status == 503 || status == 404 }
        return false
    }

    override func layoutBody(x: CGFloat, width: CGFloat, top: CGFloat, apply: Bool) -> CGFloat {
        var y = top
        let groupHeight = ceil(group.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        if apply { group.frame = CGRect(x: x, y: y, width: width, height: groupHeight) }
        y += groupHeight + 10
        // The message line keeps its space while empty, so nothing shifts when it appears.
        let lineHeight = RCTypography.lineHeight(.footnote, compatibleWith: traitCollection)
        let messageHeight = max(lineHeight * 2, messageLabel.sizeThatFits(CGSize(width: width - 4, height: .greatestFiniteMagnitude)).height)
        if apply { messageLabel.frame = CGRect(x: x + 2, y: y, width: width - 4, height: messageHeight) }
        return y + messageHeight
    }
}
