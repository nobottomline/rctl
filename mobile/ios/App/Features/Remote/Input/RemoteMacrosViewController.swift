import UIKit

/// Tools → Macros. Record closes the sheet so the stage is free to perform
/// on; the recording pill on the stage pauses and stops it. A row plays its
/// macro with the original timing; its menu saves or deletes it. Playback is
/// input, so recording and playing need Control.
@MainActor
final class RemoteMacrosViewController: RemoteInputSheetController {
    private let input: RemoteInputController

    private let controlNote = RCCallout(text: "Select Control on the stage to record or play a macro.", icon: .hand, tone: .neutral)
    private let recordButton = RCButton(title: "Record", icon: .circleDot, variant: .accent, size: .large)
    private let loopRow = RCToggleRow(title: "Loop playback", detail: "Repeat until you stop it", glyph: .repeat, tileTone: .neutral)
    private let loopGroup = RCListGroupView()
    private let recentHeader = RCSectionHeader(title: "This session")
    private let recentGroup = RCListGroupView()
    private let savedHeader = RCSectionHeader(title: "Saved")
    private let savedGroup = RCListGroupView()
    private let emptyLabel = RCLabel(
        "No macros yet. Everything you do in Control while recording is kept with its timing.",
        style: .footnote, color: RCColor.textTertiary, lines: 0
    )
    private var rowMenus: [UUID: RCIconButton] = [:]

    init(input: RemoteInputController) {
        self.input = input
        super.init(title: "Macros", subtitle: "Replay touches and keys on the device.")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loopGroup.setItems([.init(id: "loop", view: loopRow)], animated: false)
        [controlNote, recordButton, loopGroup, recentHeader, recentGroup, savedHeader, savedGroup, emptyLabel].forEach(contentView.addSubview)
        recordButton.onTap = { [weak self] in self?.record() }
        loopRow.setOn(input.loopPlayback, animated: false)
        loopRow.onChange = { [weak self] on in self?.input.loopPlayback = on }
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    private func reload() {
        rowMenus.removeAll(keepingCapacity: true)
        let control = input.controlAllowed
        controlNote.isHidden = control
        recordButton.isEnabled = control
        let recent = input.recentRecording.map { [$0] } ?? []
        recentGroup.setItems(recent.map { .init(id: $0.id.uuidString, view: row(for: $0, saved: false)) }, animated: false)
        savedGroup.setItems(input.savedMacros.map { .init(id: $0.id.uuidString, view: row(for: $0, saved: true)) }, animated: false)
        recentHeader.isHidden = recent.isEmpty
        recentGroup.isHidden = recent.isEmpty
        savedHeader.isHidden = input.savedMacros.isEmpty
        savedGroup.isHidden = input.savedMacros.isEmpty
        emptyLabel.isHidden = !recent.isEmpty || !input.savedMacros.isEmpty
        relayout()
    }

    private func row(for macro: RemoteMacro, saved: Bool) -> RCListRow {
        let detail = "\(Self.duration(macro.duration)) · \(macro.events.count) inputs"
        let row = RCListRow(content: .init(title: macro.name, detail: detail, glyph: .play, tileTone: saved ? .neutral : .accent,
                                           trailing: .none, appearsEnabled: input.controlAllowed))
        row.accessibilityHintText = "Plays the macro on the device"
        row.onTap = { [weak self] in self?.play(macro) }
        let more = RCIconButton(icon: .ellipsis, variant: .ghost, diameter: 36, iconSize: 18, accessibilityLabel: "More for \(macro.name)")
        more.onTap = { [weak self, weak more] in
            guard let self, let more else { return }
            self.presentMenu(for: macro, saved: saved, from: more)
        }
        row.trailingView = more
        rowMenus[macro.id] = more
        return row
    }

    private func presentMenu(for macro: RemoteMacro, saved: Bool, from anchor: UIView) {
        var items = [RCMenuItem("Play", icon: .play) { [weak self] in self?.play(macro) }]
        if !saved {
            items.append(RCMenuItem("Save", icon: .save) { [weak self] in self?.save(macro) })
        }
        items.append(RCMenuItem(saved ? "Delete" : "Discard", icon: .trash2, role: .destructive) { [weak self] in
            self?.confirmDelete(macro, saved: saved)
        })
        RCMenu.present([RCMenuSection(items: items)], from: anchor, direction: .automatic, alignment: .trailing)
    }

    private func record() {
        guard input.controlAllowed else { return }
        close { [weak input] in input?.startRecording() }
    }

    private func play(_ macro: RemoteMacro) {
        guard input.controlAllowed else {
            RCHaptics.play(.warning)
            RCToast.show("Select Control to play a macro.", tone: .warning, icon: .repeat, duration: 3)
            return
        }
        close { [weak input] in input?.play(macro) }
    }

    private func save(_ macro: RemoteMacro) {
        let name = "Macro \(input.savedMacros.count + 1)"
        if let error = input.save(macro, name: name) {
            RCHaptics.play(.warning)
            RCToast.show(error, tone: .warning, icon: .save, duration: 3.5)
        } else {
            RCHaptics.play(.success)
            RCToast.show("Saved as \(name)", tone: .success, icon: .save, duration: 2)
        }
        reload()
    }

    private func confirmDelete(_ macro: RemoteMacro, saved: Bool) {
        RCDialog.present(
            title: saved ? "Delete \(macro.name)?" : "Discard this recording?",
            message: saved ? "It is removed from this iPhone or iPad." : "It was not saved and cannot be played again.",
            icon: .trash2,
            tone: .danger,
            actions: [
                RCDialogAction("Cancel", style: .cancel),
                RCDialogAction(saved ? "Delete" : "Discard", style: .destructive) { [weak self] in
                    self?.input.delete(macro)
                    self?.reload()
                },
            ],
            from: self
        )
    }

    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 10 { return String(format: "%.1f s", seconds) }
        let total = Int(seconds.rounded())
        return total < 60 ? "\(total) s" : String(format: "%d:%02d", total / 60, total % 60)
    }

    override func layoutBody(x: CGFloat, width: CGFloat, top: CGFloat, apply: Bool) -> CGFloat {
        var y = top
        func place(_ view: UIView, height: CGFloat, gap: CGFloat) {
            if apply { view.frame = CGRect(x: x, y: y, width: width, height: height) }
            y += height + gap
        }
        func fit(_ view: UIView) -> CGFloat {
            ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        if !controlNote.isHidden { place(controlNote, height: fit(controlNote), gap: 12) }
        place(recordButton, height: fit(recordButton), gap: 12)
        place(loopGroup, height: fit(loopGroup), gap: 20)
        if !recentGroup.isHidden {
            place(recentHeader, height: 32, gap: 4)
            place(recentGroup, height: fit(recentGroup), gap: 20)
        }
        if !savedGroup.isHidden {
            place(savedHeader, height: 32, gap: 4)
            place(savedGroup, height: fit(savedGroup), gap: 20)
        }
        if !emptyLabel.isHidden {
            if apply { emptyLabel.frame = CGRect(x: x + 2, y: y, width: width - 4, height: fit(emptyLabel)) }
            y += fit(emptyLabel) + 8
        }
        return y
    }
}
