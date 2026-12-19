import RctlTerminal
import UIKit

/// The device's root shell, drawn by libghostty-vt.
///
/// Rendering: PTY output waits in the connection's bounded queue. While any
/// is waiting a display link runs; each tick feeds at most `bytesPerFrame`
/// into the engine and draws the rows that changed, so output is coalesced to
/// one draw per display frame. With nothing to do the link is paused.
///
/// Lifecycle: the shell connects when the screen first appears and only
/// while the `.terminal` capability is available: `/ws/term` on a direct LAN
/// session, or the `controller-terminal` channel on the relay, where every
/// open first asks for Face ID, Touch ID or the passcode. Leaving the
/// screen, the app moving to the background and the session ending close
/// the connection, which hangs up the shell; reconnecting takes an explicit
/// tap (and, on the relay, a new confirmation). Leaving the screen or the
/// session ending also frees the engine.
@MainActor
final class TerminalViewController: RCViewController, UIScrollViewDelegate, TerminalViewDelegate {
    static let fontSizeKey = "rctl.terminal.fontSize"
    static let bytesPerFrame = 256 * 1024

    private let services: RemoteDeviceServices
    private let makeConnection: @MainActor () -> TerminalConnection?
    private(set) var connection: TerminalConnection?
    private(set) var engine: TerminalEngine?

    private let topBar = RCTopBar()
    private let scrollView = UIScrollView()
    let terminalView: TerminalView
    let keyBar = TerminalKeyBar()
    let statusView = TerminalStatusView()
    private let powerButton = RCIconButton(icon: .power, variant: .stage, accessibilityLabel: "Disconnect")
    private let menuButton = RCIconButton(icon: .ellipsis, variant: .stage, accessibilityLabel: "Terminal options")
    private let menuAnchor = UIView()
    private lazy var alternatePan = UIPanGestureRecognizer(target: self, action: #selector(alternateScroll(_:)))

    private var input = TerminalInput()
    private let displayLink = TerminalDisplayLinkHolder()
    private(set) var status: TerminalStatus = .connecting
    private var keyboardOverlap: CGFloat = 0
    private let resizeWork = TerminalResizeWorkHolder()
    private var syncingScroll = false
    private var alternatePanRemainder: CGFloat = 0
    private var pinchStartSize: CGFloat = 0
    private var lastBell: CFTimeInterval = 0
    private var didStart = false
    private var hasOutput = false
    private(set) var isTornDown = false

    init(services: RemoteDeviceServices, makeConnection: @escaping @MainActor () -> TerminalConnection?) {
        self.services = services
        self.makeConnection = makeConnection
        let stored = UserDefaults.standard.double(forKey: Self.fontSizeKey)
        let size = stored > 0 ? CGFloat(stored) : (UIDevice.current.userInterfaceIdiom == .pad ? 14 : 13)
        terminalView = TerminalView(metrics: TerminalFontMetrics(pointSize: size, scale: UIScreen.main.scale))
        super.init(chrome: .stage)
        title = "Terminal"
    }

    deinit {
        resizeWork.cancel()
        displayLink.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    /// The device shell for the session's access path, picked when the
    /// screen connects: `/ws/term` on LAN, the terminal channel on the relay
    /// (`relayChannel`: the screen peer, or the relay demo's device), or the
    /// LAN demo shell.
    static func make(services: RemoteDeviceServices, authentication: DeviceOwnerAuthenticating,
                     relayChannel: RemoteTerminalChannel?) -> TerminalViewController {
        TerminalViewController(services: services) { [weak services, weak relayChannel] in
            guard let services else { return nil }
            if services.isDemo, services.featureContext.isLocal { return DemoTerminalConnection() }
            if let http = services.http(for: .terminal) { return LiveTerminalConnection(http: http) }
            guard let operations = services.operations(for: .terminal), let relayChannel else { return nil }
            return RelayTerminalConnection(
                operations: operations, channel: relayChannel, authentication: authentication,
                deviceName: services.deviceName,
                isAvailable: { [weak services] in services?.availability(of: RemoteCapability.terminal).isAvailable == true }
            )
        }
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = terminalView.backgroundColor

        scrollView.delegate = self
        scrollView.bounces = false
        scrollView.alwaysBounceVertical = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.indicatorStyle = .white
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.scrollsToTop = false
        scrollView.keyboardDismissMode = .none
        view.addSubview(scrollView)

        terminalView.delegate = self
        terminalView.accessoryView = keyBar
        scrollView.addSubview(terminalView)
        keyBar.onAction = { [weak self] action in self?.keyBarAction(action) }

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        press.minimumPressDuration = 0.35
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        alternatePan.isEnabled = false
        alternatePan.maximumNumberOfTouches = 1
        [tap, press, pinch, alternatePan].forEach(terminalView.addGestureRecognizer)
        tap.require(toFail: press)

        statusView.alpha = 0
        statusView.onAction = { [weak self] in self?.connect() }
        view.addSubview(statusView)

        topBar.isOverlayStyle = false
        topBar.title = title
        topBar.showsTitleAtRest = true
        topBar.showsBackButton = true
        topBar.backButton.accessibilityLabel = "Back"
        topBar.onBack = { [weak self] in self?.close() }
        topBar.trailingViews = [powerButton, menuButton]
        view.addSubview(topBar)
        menuAnchor.isUserInteractionEnabled = false
        view.addSubview(menuAnchor)

        powerButton.addTarget(self, action: #selector(togglePower), for: .touchUpInside)
        RCMenu.attach(to: menuButton, alignment: .trailing) { [weak self] in self?.menuSections() ?? [] }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                           name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        services.onInvalidate { [weak self] in self?.tearDown() }
        updateChrome()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart, !isTornDown else { return }
        didStart = true
        view.layoutIfNeeded()
        connect()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController == nil { tearDown() }
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    private func close() {
        navigationController?.popViewController(animated: !RCMotion.reduceMotion)
    }

    /// Ends everything this screen started. Safe to call more than once.
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        resizeWork.cancel()
        connection?.onStateChange = nil
        connection?.onOutput = nil
        connection?.close()
        connection = nil
        displayLink.invalidate()
        engine?.close()
        engine = nil
        NotificationCenter.default.removeObserver(self)
        if terminalView.isFirstResponder { terminalView.resignFirstResponder() }
        RCMenu.dismissAll(animated: false)
    }

    // MARK: Connection

    /// Opens a new shell. A failed or ended session's output stays on screen.
    func connect() {
        guard !isTornDown else { return }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.terminal) {
            apply(.unavailable(block.message))
            return
        }
        if engine == nil {
            do {
                engine = try TerminalEngine(size: currentGridSize())
                applyEngineSize(currentGridSize(), notifyDevice: false)
            } catch {
                apply(.failed("The terminal could not start. Close other tools and try again."))
                return
            }
        }
        guard let connection = connection ?? makeConnection() else {
            apply(.unavailable(RemoteFeatureBlock.localNetworkOnly.message))
            return
        }
        self.connection = connection
        resetLatches()
        connection.onStateChange = { [weak self] state in self?.connectionChanged(state) }
        connection.onOutput = { [weak self] in self?.scheduleFrame() }
        if hasOutput, let engine {
            // A new shell starts on a fresh line below the old session.
            engine.feed("\u{1b}[0m\r\n")
            scheduleFrame()
        }
        connection.connect(size: engine?.size ?? currentGridSize())
        if connection.state == .connecting { apply(.connecting) }
    }

    func disconnect(reason: String) {
        guard let connection, connection.state.isActive else { return }
        pendingCloseReason = reason
        connection.close()
    }

    private var pendingCloseReason: String?

    private func connectionChanged(_ state: TerminalSocket.State) {
        switch state {
        case .idle:
            break
        case .connecting:
            apply(.connecting)
        case .open:
            apply(.live)
            UIAccessibility.post(notification: .announcement, argument: "Terminal connected")
            if view.window != nil, !terminalView.isFirstResponder { terminalView.becomeFirstResponder() }
        case .closed:
            let reason = pendingCloseReason ?? "The shell ended."
            pendingCloseReason = nil
            apply(.closed(reason))
            resetLatches()
            terminalView.resignFirstResponder()
            scheduleFrame()
        case let .failed(failure):
            pendingCloseReason = nil
            apply(.failed(connection?.failureDetail ?? failure.message))
            resetLatches()
            terminalView.resignFirstResponder()
            scheduleFrame()
        }
    }

    @objc private func togglePower() {
        if connection?.state.isActive == true {
            disconnect(reason: "You closed this session.")
        } else {
            connect()
        }
    }

    @objc private func didEnterBackground() {
        displayLink.setPaused(true)
        disconnect(reason: "Closed while rctl was in the background.")
    }

    private func apply(_ next: TerminalStatus) {
        let previous = status
        status = next
        statusView.apply(next)
        updateChrome()
        view.setNeedsLayout()
        let visible = next != .live
        if visible, previous != next { UIAccessibility.post(notification: .layoutChanged, argument: statusView) }
        let animations = { self.statusView.alpha = visible ? 1 : 0 }
        if view.window == nil || RCMotion.reduceMotion {
            animations()
        } else {
            UIView.animate(withDuration: RCMotion.quickDuration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                           animations: animations)
        }
    }

    private func updateChrome() {
        let active = connection?.state.isActive == true
        powerButton.accessibilityLabel = active ? "Disconnect" : "Connect"
        powerButton.isSelected = active
        if case .unavailable = status { powerButton.isEnabled = false } else { powerButton.isEnabled = true }
    }

    // MARK: Frames

    private func scheduleFrame() {
        guard !isTornDown else { return }
        if !displayLink.isCreated {
            let link = CADisplayLink(target: DisplayLinkTarget(self), selector: #selector(DisplayLinkTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink.set(link)
        }
        displayLink.setPaused(false)
    }

    /// One display frame: feed waiting output, draw what changed, and pause
    /// when nothing is left.
    func renderFrame() {
        guard let engine else {
            displayLink.setPaused(true)
            return
        }
        var fed = false
        if let connection {
            for chunk in connection.drainOutput(maxBytes: Self.bytesPerFrame) {
                let replies = engine.feed(chunk)
                if !replies.isEmpty { connection.send(replies) }
                fed = true
                hasOutput = true
            }
        }
        if let frame = engine.frame() {
            terminalView.apply(frame)
            syncScroll(frame.scroll)
            if alternatePan.isEnabled != frame.isAlternateScreen {
                alternatePan.isEnabled = frame.isAlternateScreen
                scrollView.isScrollEnabled = !frame.isAlternateScreen
            }
        }
        if engine.takeBell() {
            let now = CACurrentMediaTime()
            if now - lastBell > 0.5 { RCHaptics.play(.light) }
            lastBell = now
        }
        let morePending = connection?.hasPendingOutput ?? false
        if !fed || !morePending { displayLink.setPaused(true) }
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutScreen()
    }

    private func layoutScreen() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let barHeight = topBar.preferredHeight(safeAreaTop: safe.top)
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        let bottom = max(safe.bottom, keyboardOverlap)
        let area = CGRect(x: safe.left, y: barHeight, width: max(0, bounds.width - safe.left - safe.right),
                          height: max(0, bounds.height - barHeight - bottom))
        if scrollView.frame != area {
            scrollView.frame = area
            syncingScroll = true
            terminalView.frame = CGRect(x: 0, y: scrollView.contentOffset.y, width: area.width, height: area.height)
            syncingScroll = false
            gridMayHaveChanged()
        }
        let columnWidth = min(area.width - 2 * RCSpace.lg, RCLayout.maxFormWidth)
        let statusSize = statusView.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude))
        statusView.frame = CGRect(x: area.midX - columnWidth / 2, y: area.maxY - statusSize.height - RCSpace.lg,
                                  width: columnWidth, height: statusSize.height)
        menuAnchor.frame = menuAnchor.frame.isEmpty ? CGRect(x: area.midX, y: area.midY, width: 1, height: 1) : menuAnchor.frame
    }

    private func currentGridSize() -> TerminalGridSize {
        terminalView.gridSize(fitting: scrollView.bounds.size)
    }

    /// Resizes the engine at once and tells the device after the layout
    /// settles (rotation and keyboard animations resize many times).
    private func gridMayHaveChanged() {
        guard let engine else { return }
        let next = currentGridSize()
        guard next != engine.size else { return }
        applyEngineSize(next, notifyDevice: true)
    }

    private func applyEngineSize(_ size: TerminalGridSize, notifyDevice: Bool) {
        guard let engine else { return }
        let metrics = terminalView.metrics
        engine.resize(size, cellWidthPixels: UInt32((metrics.cell.width * metrics.scale).rounded()),
                      cellHeightPixels: UInt32((metrics.cell.height * metrics.scale).rounded()))
        scheduleFrame()
        guard notifyDevice else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine else { return }
                self.connection?.resize(engine.size)
            }
        }
        resizeWork.replace(with: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard isViewLoaded, let window = view.window, let info = notification.userInfo,
              let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let frame = view.convert(endFrame, from: window.screen.coordinateSpace)
        let docked = frame.intersects(view.bounds) && frame.maxY >= view.bounds.maxY - 1
        let overlap = docked ? max(0, view.bounds.maxY - frame.minY) : 0
        guard abs(overlap - keyboardOverlap) > 0.5 else { return }
        keyboardOverlap = overlap
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        let curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
        let options = UIView.AnimationOptions(rawValue: curve << 16).union([.beginFromCurrentState, .allowUserInteraction])
        UIView.animate(withDuration: duration, delay: 0, options: options) { self.layoutScreen() }
    }

    // MARK: Scrolling

    private func syncScroll(_ scroll: TerminalScrollPosition) {
        let cellHeight = terminalView.metrics.cell.height
        let hidden = CGFloat(max(0, scroll.total - scroll.visible))
        let contentHeight = scrollView.bounds.height + hidden * cellHeight
        syncingScroll = true
        defer { syncingScroll = false }
        if abs(scrollView.contentSize.height - contentHeight) > 0.5 || scrollView.contentSize.width != scrollView.bounds.width {
            scrollView.contentSize = CGSize(width: scrollView.bounds.width, height: contentHeight)
        }
        if !scrollView.isDragging, !scrollView.isDecelerating {
            let y = min(CGFloat(scroll.offset), hidden) * cellHeight
            if abs(scrollView.contentOffset.y - y) > 0.5 { scrollView.contentOffset = CGPoint(x: 0, y: y) }
        }
        terminalView.frame.origin.y = scrollView.contentOffset.y
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        terminalView.frame.origin.y = scrollView.contentOffset.y
        guard !syncingScroll, let engine else { return }
        let target = Int((scrollView.contentOffset.y / terminalView.metrics.cell.height).rounded())
        let current = engine.scrollPosition.offset
        guard target != current else { return }
        engine.scrollViewport(byRows: target - current)
        scheduleFrame()
    }

    /// Full-screen programs (less, vim, top) have no scrollback: a vertical
    /// drag sends arrow keys instead, as desktop terminals do.
    @objc private func alternateScroll(_ pan: UIPanGestureRecognizer) {
        guard let engine else { return }
        switch pan.state {
        case .began:
            alternatePanRemainder = 0
        case .changed:
            let step = terminalView.metrics.cell.height
            alternatePanRemainder += pan.translation(in: terminalView).y
            pan.setTranslation(.zero, in: terminalView)
            while abs(alternatePanRemainder) >= step {
                let up = alternatePanRemainder > 0
                alternatePanRemainder += up ? -step : step
                send(input.bytes(for: up ? .up : .down, engine: engine), scrollToBottom: false)
            }
        default:
            alternatePanRemainder = 0
        }
    }

    // MARK: Gestures

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        if let engine, engine.hasSelection {
            engine.clearSelection()
            scheduleFrame()
            return
        }
        if !terminalView.isFirstResponder { terminalView.becomeFirstResponder() }
    }

    @objc private func longPressed(_ press: UILongPressGestureRecognizer) {
        guard let engine else { return }
        let point = press.location(in: terminalView)
        let cell = terminalView.cell(at: point)
        let scale = Double(terminalView.metrics.scale)
        let pixelX = Double(point.x - terminalView.padding.left) * scale
        let pixelY = Double(point.y - terminalView.padding.top) * scale
        switch press.state {
        case .began:
            if engine.beginSelection(column: cell.column, row: cell.row, pixelX: pixelX, pixelY: pixelY) {
                RCHaptics.play(.selection)
            }
        case .changed:
            engine.extendSelection(column: cell.column, row: cell.row, pixelX: pixelX, pixelY: pixelY)
        case .ended:
            engine.endSelectionGesture()
            let anchor = press.location(in: view)
            menuAnchor.frame = CGRect(x: anchor.x, y: anchor.y, width: 1, height: 1)
            if engine.hasSelection { RCMenu.present(selectionMenu(), from: menuAnchor) }
        default:
            engine.endSelectionGesture()
        }
        scheduleFrame()
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            pinchStartSize = terminalView.metrics.pointSize
        case .changed:
            setFontSize(pinchStartSize * pinch.scale, persist: false)
        case .ended:
            setFontSize(pinchStartSize * pinch.scale, persist: true)
        default:
            break
        }
    }

    func setFontSize(_ size: CGFloat, persist: Bool) {
        let rounded = (min(max(size, TerminalFontMetrics.sizeRange.lowerBound), TerminalFontMetrics.sizeRange.upperBound) * 2).rounded() / 2
        if rounded != terminalView.metrics.pointSize {
            terminalView.setMetrics(TerminalFontMetrics(pointSize: rounded, scale: terminalView.metrics.scale))
            gridMayHaveChanged()
        }
        if persist { UserDefaults.standard.set(Double(rounded), forKey: Self.fontSizeKey) }
    }

    // MARK: Menus

    private func menuSections() -> [RCMenuSection] {
        let live = connection?.state == .open
        let size = terminalView.metrics.pointSize
        return [
            RCMenuSection(items: [
                RCMenuItem("Paste", icon: .clipboardPaste, isEnabled: live && UIPasteboard.general.hasStrings) { [weak self] in self?.pasteFromClipboard() },
                RCMenuItem("Copy", icon: .copy, isEnabled: engine?.hasSelection == true) { [weak self] in self?.copySelection() },
                RCMenuItem("Select All", icon: .squareDashed, isEnabled: engine != nil) { [weak self] in
                    self?.engine?.selectAll()
                    self?.scheduleFrame()
                },
            ]),
            RCMenuSection(title: "Text size \(Self.format(size)) pt", items: [
                RCMenuItem("Larger Text", icon: .plus, isEnabled: size < TerminalFontMetrics.sizeRange.upperBound) { [weak self] in
                    self?.setFontSize(size + 1, persist: true)
                },
                RCMenuItem("Smaller Text", icon: .minus, isEnabled: size > TerminalFontMetrics.sizeRange.lowerBound) { [weak self] in
                    self?.setFontSize(size - 1, persist: true)
                },
            ]),
            RCMenuSection(items: [
                RCMenuItem("Clear Scrollback", icon: .trash2, isEnabled: engine != nil) { [weak self] in
                    self?.engine?.clearScrollback()
                    self?.scheduleFrame()
                },
            ]),
        ]
    }

    private func selectionMenu() -> [RCMenuSection] {
        [RCMenuSection(items: [
            RCMenuItem("Copy", icon: .copy) { [weak self] in self?.copySelection() },
            RCMenuItem("Select All", icon: .squareDashed) { [weak self] in
                self?.engine?.selectAll()
                self?.scheduleFrame()
            },
        ])]
    }

    private static func format(_ size: CGFloat) -> String {
        size.rounded() == size ? String(Int(size)) : String(format: "%.1f", Double(size))
    }

    // MARK: Copy and paste

    func copySelection() {
        guard let engine, let text = engine.selectedText else { return }
        UIPasteboard.general.string = text
        engine.clearSelection()
        scheduleFrame()
        RCToast.show("Copied", tone: .success, icon: .clipboardCheck, duration: 1.5)
    }

    func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string else { return }
        paste(text, allowUnsafe: false)
    }

    func paste(_ text: String, allowUnsafe: Bool) {
        guard let engine, connection?.state == .open else { return }
        switch engine.paste(text, allowUnsafe: allowUnsafe) {
        case let .bytes(bytes):
            send(bytes, scrollToBottom: true)
        case let .needsConfirmation(lines):
            RCDialog.present(
                title: lines > 1 ? "Paste \(lines) lines?" : "Paste this text?",
                message: "Each line runs as a command when it reaches the shell.",
                icon: .clipboardPaste,
                actions: [
                    RCDialogAction("Cancel", style: .cancel),
                    RCDialogAction("Paste", style: .primary) { [weak self] in self?.paste(text, allowUnsafe: true) },
                ],
                from: self
            )
        case .tooLarge:
            RCToast.show("Paste is too long", message: "The terminal sends at most 256 KB at a time.", tone: .warning, icon: .clipboardPaste)
        case .empty:
            break
        }
    }

    // MARK: Input

    private func send(_ bytes: [UInt8], scrollToBottom: Bool) {
        guard !bytes.isEmpty, let connection, connection.state == .open else { return }
        if !connection.send(bytes) {
            RCToast.show("Input not sent", message: "The device is not keeping up. Wait a moment and try again.", tone: .warning, icon: .terminal, duration: 2.5)
            return
        }
        if scrollToBottom, let engine, !engine.scrollPosition.isAtBottom {
            engine.scrollToBottom()
            scheduleFrame()
        }
    }

    private func keyBarAction(_ action: TerminalKeyBar.Action) {
        guard let engine else { return }
        switch action {
        case let .key(key):
            send(input.bytes(for: key, engine: engine), scrollToBottom: true)
        case let .controlCode(character):
            send(input.bytes(controlCode: character, engine: engine), scrollToBottom: true)
        case .control:
            input.control.toggle()
        case .alt:
            input.alt.toggle()
        case .hideKeyboard:
            terminalView.resignFirstResponder()
        }
        syncLatches()
    }

    /// A latched Ctrl or Alt belongs to the shell it was pressed for; a new
    /// or ended shell starts without one.
    private func resetLatches() {
        input = TerminalInput()
        syncLatches()
    }

    private func syncLatches() {
        keyBar.isControlLatched = input.control
        keyBar.isAltLatched = input.alt
    }

    func terminalView(_ view: TerminalView, insert text: String) {
        guard let engine else { return }
        send(input.bytes(inserting: text, engine: engine), scrollToBottom: true)
        syncLatches()
    }

    func terminalViewDeleteBackward(_ view: TerminalView) {
        guard let engine else { return }
        send(input.bytesForBackspace(engine: engine), scrollToBottom: true)
        syncLatches()
    }

    func terminalView(_ view: TerminalView, press key: TerminalKey, modifiers: TerminalModifiers) {
        guard let engine else { return }
        send(input.bytes(for: key, modifiers: modifiers, engine: engine), scrollToBottom: true)
        syncLatches()
    }

    func terminalViewCopy(_ view: TerminalView) { copySelection() }
    func terminalViewPaste(_ view: TerminalView) { pasteFromClipboard() }
    func terminalViewHasSelection(_ view: TerminalView) -> Bool { engine?.hasSelection == true }
    func terminalViewFocusChanged(_ view: TerminalView) {}
}

/// Owns the terminal display link so `deinit` always invalidates it.
private final class TerminalDisplayLinkHolder: @unchecked Sendable {
    // Accessed only on the main thread (UIKit lifecycle + deinit).
    private var link: CADisplayLink?

    var isCreated: Bool { link != nil }

    func set(_ next: CADisplayLink) {
        link?.invalidate()
        link = next
    }

    func setPaused(_ paused: Bool) {
        link?.isPaused = paused
    }

    func invalidate() {
        link?.invalidate()
        link = nil
    }

    deinit {
        link?.invalidate()
    }
}

/// Owns the debounced resize work item so `deinit` always cancels it.
private final class TerminalResizeWorkHolder: @unchecked Sendable {
    // Accessed only on the main thread.
    private var work: DispatchWorkItem?

    func replace(with next: DispatchWorkItem) {
        work?.cancel()
        work = next
    }

    func cancel() {
        work?.cancel()
        work = nil
    }

    deinit {
        work?.cancel()
    }
}

/// Breaks the display link's strong reference to its target. The link is
/// added to the main run loop, so `tick` always runs on the main thread.
@MainActor
private final class DisplayLinkTarget: NSObject {
    private weak var controller: TerminalViewController?

    init(_ controller: TerminalViewController) {
        self.controller = controller
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let controller else {
            link.invalidate()
            return
        }
        controller.renderFrame()
    }
}
