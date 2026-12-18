#if canImport(UIKit)
import CoreImage
import Metal
import QuartzCore
import UIKit
@preconcurrency import LiveKitWebRTC

/// UIKit host for the Metal video surface.
///
/// The view lays out the layer and answers touch geometry on the main thread.
/// Drawable acquisition, Core Image rendering and presentation run on
/// `RctlVideoPresenter`'s render queue, so a late GPU never delays touches.
@MainActor
final class RctlMetalVideoView: UIView {
    nonisolated let presenter: RctlVideoPresenter

    override class var layerClass: AnyClass {
        CAMetalLayer.self
    }

    private var metalLayer: CAMetalLayer {
        layer as! CAMetalLayer
    }
    private var lastDrawableSize = CGSize.zero

    override init(frame: CGRect) {
        guard
            let device = MTLCreateSystemDefaultDevice(),
            let commandQueue = device.makeCommandQueue()
        else {
            preconditionFailure("Metal is required by the iOS controller video renderer")
        }

        presenter = RctlVideoPresenter(device: device, commandQueue: commandQueue)
        super.init(frame: frame)

        backgroundColor = .black
        clipsToBounds = true
        isOpaque = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.backgroundColor = UIColor.black.cgColor
        metalLayer.contentsScale = UIScreen.main.scale
        // One drawable being encoded plus one awaiting display. When the GPU
        // or display runs late the render queue waits for a drawable and then
        // draws the newest frame rather than queueing stale ones; a wait past
        // the layer's timeout drops the frame.
        metalLayer.maximumDrawableCount = 2
        metalLayer.allowsNextDrawableTimeout = true
        presenter.attach(metalLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        presenter.invalidate()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        if metalLayer.drawableSize != drawableSize {
            metalLayer.drawableSize = drawableSize
        }
        if lastDrawableSize != drawableSize {
            lastDrawableSize = drawableSize
            presenter.setDrawableSize(drawableSize)
        }
    }

    func setDeviceOrientation(_ orientation: Int?) {
        let rotation: Int? = switch orientation {
        case 1: 0
        case 2: 180
        case 3: 270
        case 4: 90
        default: nil
        }
        presenter.setDeviceRotation(rotation)
    }

    /// Maps through the geometry of the frame on screen, not a pending one.
    func normalizedRemotePoint(for point: CGPoint, clamped: Bool) -> CGPoint? {
        let source = presenter.presentedSource
        return RctlRemoteVideoGeometry(
            sourceSize: source.size,
            rotation: source.rotation,
            viewportSize: bounds.size
        ).normalizedRemotePoint(for: point, clamped: clamped)
    }
}

/// Presents decoded frames into a `CAMetalLayer` from a private serial queue.
///
/// Frames arrive on WebRTC's decode thread and geometry changes on the main
/// thread; neither waits for rendering. Pending work is a single slot in which
/// the newest frame or clear replaces older work, and the render queue retains
/// the presenter only while it drains that slot. The layer is held weakly and
/// the owning view invalidates the presenter as it deallocates, so queued work
/// never renders for a view that is gone.
final class RctlVideoPresenter: @unchecked Sendable {
    struct PresentedSource: Equatable {
        var size: CGSize
        var rotation: Int
    }

    private enum Work {
        case frame(LKRTCVideoFrame)
        case clear
    }

    /// Core Image resamples slightly past a scaled image's reported extent.
    /// Compositing over black within this margin keeps edge pixels identical
    /// to compositing over a full-frame black image.
    static let resamplingMargin: CGFloat = 4

    let renderQueue = DispatchQueue(label: "com.greatlove.rctl.controller.video-render", qos: .userInteractive)
    private let commandQueue: MTLCommandQueue
    private let imageContext: CIContext
    private let outputColorSpace = CGColorSpaceCreateDeviceRGB()
    // Confined to `renderQueue`: reused across frames to avoid per-frame ObjC allocations.
    private let blackImage = CIImage(color: .black)
    private let clearPassDescriptor: MTLRenderPassDescriptor = {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        return pass
    }()

    private let lock = NSLock()
    // Guarded by `lock`.
    private weak var layer: CAMetalLayer?
    private var pending: Work?
    private var drainScheduled = false
    private var invalidated = false
    private var drawableSize = CGSize.zero
    private var deviceRotation: Int?
    private var presented = PresentedSource(size: .zero, rotation: 0)
    private var lastFrame: (pixelBuffer: CVPixelBuffer, rotation: Int, isDetached: Bool)?
    private var frameGeneration: UInt64 = 0
    private var idleDetachDelay: TimeInterval = 0.5
    private var idleDetachWork: DispatchWorkItem?
    private var notificationObservers: [NSObjectProtocol] = []
#if DEBUG
    private var observer: (@Sendable (RenderEvent) -> Void)?
    private var drawableProvider: (@Sendable (CAMetalLayer) -> CAMetalDrawable?)?
#endif

    // Confined to `renderQueue`.
    private var loggedFirstFrame = false
    private var loggedMissingDrawable = false

    init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.commandQueue = commandQueue
        imageContext = CIContext(
            mtlCommandQueue: commandQueue,
            options: [
                .cacheIntermediates: false,
                .name: "rctl video renderer",
            ]
        )
        let center = NotificationCenter.default
        let bg = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.releaseRetainedFrame()
        }
        let mem = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.releaseRetainedFrame()
        }
        notificationObservers = [bg, mem]
    }

    deinit {
        idleDetachWork?.cancel()
        idleDetachWork = nil
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func attach(_ layer: CAMetalLayer) {
        withLock { self.layer = layer }
    }

    /// Discards pending work and refuses new work. A render that has already
    /// committed its command buffer still reaches the screen.
    func invalidate() {
        // The discarded work and retained frame are released after the lock is dropped.
        let (_, _, observers): (Work?, (CVPixelBuffer, Int, Bool)?, [NSObjectProtocol]) = withLock {
            invalidated = true
            presented = PresentedSource(size: .zero, rotation: 0)
            let oldFrame = lastFrame
            lastFrame = nil
            frameGeneration &+= 1
            idleDetachWork?.cancel()
            idleDetachWork = nil
            let obs = notificationObservers
            notificationObservers = []
            return (takePending(), oldFrame, obs)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        // Release Core Image working textures once any in-flight encode finishes,
        // without retaining `self`.
        let context = imageContext
        renderQueue.async {
            context.clearCaches()
        }
    }

    /// Drops the retained screenshot frame outside `lock` (used on backgrounding
    /// and memory warnings so decoder/IOSurface memory is released immediately).
    func releaseRetainedFrame() {
        let _: (CVPixelBuffer, Int, Bool)? = withLock {
            let oldFrame = lastFrame
            lastFrame = nil
            frameGeneration &+= 1
            idleDetachWork?.cancel()
            idleDetachWork = nil
            return oldFrame
        }
        let context = imageContext
        renderQueue.async {
            context.clearCaches()
        }
    }

    func setDrawableSize(_ size: CGSize) {
        withLock { drawableSize = size }
    }

    func setDeviceRotation(_ rotation: Int?) {
        withLock { deviceRotation = rotation }
    }

    var presentedSource: PresentedSource {
        withLock { presented }
    }

    /// Renders a copy of the latest presented decoded frame, oriented upright.
    /// Returns nil before the first frame or after `clear()` / `invalidate()`.
    func snapshotLastFrame() async -> CGImage? {
        // CoreVideo buffers are read-only once delivered by VideoToolbox; boxed for Sendable transfer to `renderQueue`.
        struct BufferBox: @unchecked Sendable { let buffer: CVPixelBuffer }
        let captured: (box: BufferBox, rotation: Int)? = withLock {
            guard !invalidated, let lastFrame else { return nil }
            return (BufferBox(buffer: lastFrame.pixelBuffer), lastFrame.rotation)
        }
        guard let captured else { return nil }
        return await withCheckedContinuation { continuation in
            renderQueue.async { [self] in
                guard !self.withLock({ self.invalidated }) else {
                    continuation.resume(returning: nil)
                    return
                }
                let cgImage: CGImage? = autoreleasepool {
                    var image = CIImage(cvPixelBuffer: captured.box.buffer)
                        .oriented(forExifOrientation: Self.exifOrientation(for: captured.rotation))
                    image = image.transformed(
                        by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)
                    )
                    guard !image.extent.isEmpty else { return nil }
                    return self.imageContext.createCGImage(
                        image,
                        from: image.extent,
                        format: .BGRA8,
                        colorSpace: self.outputColorSpace
                    )
                }
                continuation.resume(returning: cgImage)
            }
        }
    }

    func enqueue(_ frame: LKRTCVideoFrame) {
        schedule(.frame(frame))
    }

    /// Replaces any pending frame with a black clear and immediately releases
    /// any retained frame outside `lock` so decoder pool buffers are never held
    /// waiting on a drawable.
    func clear() {
        let _: (CVPixelBuffer, Int, Bool)? = withLock {
            let oldFrame = lastFrame
            lastFrame = nil
            frameGeneration &+= 1
            idleDetachWork?.cancel()
            idleDetachWork = nil
            return oldFrame
        }
        schedule(.clear)
    }

    private func schedule(_ work: Work) {
        // A superseded frame is released after the lock is dropped.
        let (shouldSchedule, _) = withLock { () -> (Bool, Work?) in
            guard !invalidated else { return (false, nil) }
            let superseded = takePending()
            pending = work
            defer { drainScheduled = true }
            return (!drainScheduled, superseded)
        }
        if shouldSchedule {
            renderQueue.async { self.drain() }
        }
    }

    private func drain() {
        while autoreleasepool(invoking: { renderPendingWork() }) {}
    }

    /// Renders the newest pending work. Returns `false` once nothing is
    /// pending and the drain is no longer scheduled.
    private func renderPendingWork() -> Bool {
        let surface: (layer: CAMetalLayer, drawableSize: CGSize)? = withLock {
            guard !invalidated, pending != nil, let layer else {
                pending = nil
                drainScheduled = false
                return nil
            }
            return (layer, drawableSize)
        }
        guard let surface else { return false }

        // Waits at most the layer's drawable timeout. Frames that arrive
        // meanwhile replace the pending one, so work is taken only once a
        // drawable is in hand.
        let drawable = surface.drawableSize.width > 0 && surface.drawableSize.height > 0
            ? nextDrawable(from: surface.layer)
            : nil
        let (work, rotationOverride) = withLock {
            (invalidated ? nil : takePending(), deviceRotation)
        }

        guard let work else { return true }

        switch work {
        case let .frame(frame):
            guard let buffer = frame.buffer as? LKRTCCVPixelBuffer else {
                RctlMetalVideoRenderer.logger.error(
                    "Unsupported decoded frame buffer: \(String(describing: type(of: frame.buffer)), privacy: .public)"
                )
                return true
            }
            guard let drawable, let commandBuffer = makeClearedCommandBuffer(for: drawable) else {
                if !loggedMissingDrawable {
                    loggedMissingDrawable = true
                    RctlMetalVideoRenderer.logger.error("Metal drawable is unavailable")
                }
#if DEBUG
                notify(.dropped)
#endif
                return true
            }
            present(
                frame,
                pixelBuffer: buffer.pixelBuffer,
                rotation: rotationOverride ?? frame.rotation.rawValue,
                drawable: drawable,
                commandBuffer: commandBuffer
            )
        case .clear:
            let _: (CVPixelBuffer, Int, Bool)? = withLock {
                presented = PresentedSource(size: .zero, rotation: 0)
                let oldFrame = lastFrame
                lastFrame = nil
                frameGeneration &+= 1
                idleDetachWork?.cancel()
                idleDetachWork = nil
                return oldFrame
            }
            guard let drawable, let commandBuffer = makeClearedCommandBuffer(for: drawable) else {
#if DEBUG
                notify(.dropped)
#endif
                imageContext.clearCaches()
                return true
            }
#if DEBUG
            notify(.clear(drawable.texture, commandBuffer))
#endif
            guard !withLock({ invalidated }) else {
                imageContext.clearCaches()
                return true
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
            imageContext.clearCaches()
        }
        return true
    }

    private func present(
        _ frame: LKRTCVideoFrame,
        pixelBuffer: CVPixelBuffer,
        rotation: Int,
        drawable: CAMetalDrawable,
        commandBuffer: MTLCommandBuffer
    ) {
        let texture = drawable.texture
        Self.encodeFrame(
            pixelBuffer,
            rotation: rotation,
            into: texture,
            commandBuffer: commandBuffer,
            context: imageContext,
            colorSpace: outputColorSpace,
            blackImage: blackImage
        )
#if DEBUG
        notify(.frame(frame, texture, commandBuffer))
#endif
        let (isCurrent, _, generation, detachDelay): (Bool, (CVPixelBuffer, Int, Bool)?, UInt64, TimeInterval) = withLock {
            guard !invalidated else { return (false, nil, 0, 0) }
            presented = PresentedSource(
                size: CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height)),
                rotation: rotation
            )
            let oldFrame = lastFrame
            lastFrame = (pixelBuffer, rotation, false)
            frameGeneration &+= 1
            idleDetachWork?.cancel()
            idleDetachWork = nil
            return (true, oldFrame, frameGeneration, idleDetachDelay)
        }
        guard isCurrent else { return }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        scheduleIdleDetach(forGeneration: generation, delay: detachDelay)

        if !loggedFirstFrame {
            loggedFirstFrame = true
            RctlMetalVideoRenderer.logger.info(
                "Presented first Metal frame: \(frame.width)x\(frame.height) frameRotation=\(frame.rotation.rawValue) displayRotation=\(rotation) drawable=\(texture.width)x\(texture.height)"
            )
        }
    }

    /// Schedules a single one-shot detach so if video pauses/stalls, the live
    /// VideoToolbox decoder pool pixel buffer is copied into an app-owned buffer
    /// and returned to the decoder pool without keeping any repeating timer.
    private func scheduleIdleDetach(forGeneration generation: UInt64, delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.detachLastFrameIfIdle(expectedGeneration: generation)
        }
        let installed: Bool = withLock {
            guard !invalidated, frameGeneration == generation else { return false }
            idleDetachWork?.cancel()
            idleDetachWork = work
            return true
        }
        guard installed else { return }
        renderQueue.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    private func detachLastFrameIfIdle(expectedGeneration: UInt64) {
        let source: (pixelBuffer: CVPixelBuffer, rotation: Int)? = withLock {
            idleDetachWork = nil
            guard !invalidated, frameGeneration == expectedGeneration,
                  let current = lastFrame, !current.isDetached else { return nil }
            return (current.pixelBuffer, current.rotation)
        }
        guard let source else { return }
        guard let detached = Self.copyDetachedPixelBuffer(source.pixelBuffer) else {
            // If copying failed, drop the pool buffer rather than pinning it indefinitely.
            let _: (CVPixelBuffer, Int, Bool)? = withLock {
                guard frameGeneration == expectedGeneration else { return nil }
                let old = lastFrame
                lastFrame = nil
                return old
            }
            return
        }
        let _: (CVPixelBuffer, Int, Bool)? = withLock {
            guard !invalidated, frameGeneration == expectedGeneration else { return nil }
            let old = lastFrame
            lastFrame = (detached, source.rotation, true)
            return old
        }
    }

    /// Copies `source` into an unpooled, Metal-compatible `CVPixelBuffer` so
    /// VideoToolbox decoder pool slots are returned once a stream goes idle.
    private static func copyDetachedPixelBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        guard width > 0, height > 0 else { return nil }
        var target: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(nil, width, height, format, attributes as CFDictionary, &target) == kCVReturnSuccess,
              let target else {
            return nil
        }
        if #available(iOS 15.0, macOS 12.0, *) {
            CVBufferPropagateAttachments(source, target)
        }
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }

        if CVPixelBufferIsPlanar(source) {
            let planes = CVPixelBufferGetPlaneCount(source)
            guard planes == CVPixelBufferGetPlaneCount(target) else { return nil }
            for plane in 0..<planes {
                guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                      let dstBase = CVPixelBufferGetBaseAddressOfPlane(target, plane) else { return nil }
                let srcRow = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let dstRow = CVPixelBufferGetBytesPerRowOfPlane(target, plane)
                let planeHeight = CVPixelBufferGetHeightOfPlane(source, plane)
                if srcRow == dstRow {
                    memcpy(dstBase, srcBase, srcRow * planeHeight)
                } else {
                    let copyBytes = min(srcRow, dstRow)
                    for row in 0..<planeHeight {
                        memcpy(dstBase.advanced(by: row * dstRow), srcBase.advanced(by: row * srcRow), copyBytes)
                    }
                }
            }
        } else {
            guard let srcBase = CVPixelBufferGetBaseAddress(source),
                  let dstBase = CVPixelBufferGetBaseAddress(target) else { return nil }
            let srcRow = CVPixelBufferGetBytesPerRow(source)
            let dstRow = CVPixelBufferGetBytesPerRow(target)
            if srcRow == dstRow {
                memcpy(dstBase, srcBase, srcRow * height)
            } else {
                let copyBytes = min(srcRow, dstRow)
                for row in 0..<height {
                    memcpy(dstBase.advanced(by: row * dstRow), srcBase.advanced(by: row * srcRow), copyBytes)
                }
            }
        }
        return target
    }

    private func nextDrawable(from layer: CAMetalLayer) -> CAMetalDrawable? {
#if DEBUG
        if let provider = withLock({ drawableProvider }) {
            return provider(layer)
        }
#endif
        return layer.nextDrawable()
    }

    private func makeClearedCommandBuffer(for drawable: CAMetalDrawable) -> MTLCommandBuffer? {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              Self.encodeBlackClear(drawable.texture, commandBuffer: commandBuffer, descriptor: clearPassDescriptor) else {
            return nil
        }
        return commandBuffer
    }

    /// Must be called with `lock` held.
    private func takePending() -> Work? {
        defer { pending = nil }
        return pending
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Paints the whole texture opaque black with a load-action clear.
    static func encodeBlackClear(
        _ texture: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        descriptor: MTLRenderPassDescriptor? = nil
    ) -> Bool {
        let pass: MTLRenderPassDescriptor
        if let descriptor {
            pass = descriptor
            pass.colorAttachments[0].texture = texture
        } else {
            let fresh = MTLRenderPassDescriptor()
            fresh.colorAttachments[0].texture = texture
            fresh.colorAttachments[0].loadAction = .clear
            fresh.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            fresh.colorAttachments[0].storeAction = .store
            pass = fresh
        }
        defer { pass.colorAttachments[0].texture = nil }
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.endEncoding()
        return true
    }

    /// Aspect-fits `pixelBuffer` into a texture already cleared to black.
    /// Core Image processes only the content rectangle and its resampling
    /// margin; the letterbox keeps the clear.
    static func encodeFrame(
        _ pixelBuffer: CVPixelBuffer,
        rotation: Int,
        into texture: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        context: CIContext,
        colorSpace: CGColorSpace,
        blackImage: CIImage = CIImage(color: .black)
    ) {
        let target = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        var image = CIImage(cvPixelBuffer: pixelBuffer)
            .oriented(forExifOrientation: exifOrientation(for: rotation))
        image = image.transformed(
            by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)
        )

        let scale = min(target.width / image.extent.width, target.height / image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        image = image.transformed(
            by: CGAffineTransform(
                translationX: (target.width - image.extent.width) / 2 - image.extent.minX,
                y: (target.height - image.extent.height) / 2 - image.extent.minY
            )
        )
        let content = image.extent
            .insetBy(dx: -resamplingMargin, dy: -resamplingMargin)
            .intersection(target)
        guard !content.isEmpty else { return }

        context.render(
            image.composited(over: blackImage.cropped(to: content)),
            to: texture,
            commandBuffer: commandBuffer,
            bounds: target,
            colorSpace: colorSpace
        )
    }

    private static func exifOrientation(for rotation: Int) -> Int32 {
        switch rotation {
        case 90: 6
        case 180: 3
        case 270: 8
        default: 1
        }
    }

#if DEBUG
    /// Render-queue work reported to tests before it is committed.
    enum RenderEvent {
        case frame(LKRTCVideoFrame, MTLTexture, MTLCommandBuffer)
        case clear(MTLTexture, MTLCommandBuffer)
        case dropped
    }

    func setRenderObserver(_ observer: (@Sendable (RenderEvent) -> Void)?) {
        withLock { self.observer = observer }
    }

    /// Test seam standing in for `CAMetalLayer.nextDrawable()`, which cannot
    /// starve for a layer that is not attached to a display.
    func setDrawableProvider(_ provider: (@Sendable (CAMetalLayer) -> CAMetalDrawable?)?) {
        withLock { drawableProvider = provider }
    }

    func setIdleDetachDelayForTesting(_ delay: TimeInterval) {
        withLock { idleDetachDelay = delay }
    }

    var retainedFrameIsDetachedForTesting: Bool? {
        withLock { lastFrame?.isDetached }
    }

    private func notify(_ event: RenderEvent) {
        withLock { observer }?(event)
    }
#endif
}

final class RctlMetalVideoRenderer: NSObject, LKRTCVideoRenderer, @unchecked Sendable {
    static let logger = RealtimeLog(category: "video-renderer")

    private let presenter: RctlVideoPresenter

    init(view: RctlMetalVideoView) {
        presenter = view.presenter
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: LKRTCVideoFrame?) {
        guard let frame else { return }
        presenter.enqueue(frame)
    }

    func clear() {
        presenter.clear()
    }
}
#endif
