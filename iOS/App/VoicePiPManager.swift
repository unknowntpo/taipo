import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit

// Item #145: Typeless-style Picture-in-Picture (PiP) skip-app-switching voice mode.
// 100% Apple public APIs (`AVKit`, `AVFoundation`, `CoreMedia`, `CoreVideo`, `CoreGraphics`, `UIKit`, `SwiftUI`).
// Renders only brand mark, status dot, waveform bars, and elapsed timer digits — NEVER spoken or preview text.

/// Visual state rendered into the `320 × 100` PiP sample buffer pill.
enum VoicePiPVisualState: Equatable {
    case inactive
    case standby
    case recording(level: Double, elapsedSeconds: Int)
    case recognizing
}

/// UIView backed directly by `AVSampleBufferDisplayLayer` so iOS can host Picture-in-Picture inline
/// and transition automatically into a floating PiP pill when the user switches apps.
final class SampleBufferHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    var onWindowAttach: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayer()
    }

    private func configureLayer() {
        backgroundColor = UIColor(red: 20.0 / 255.0, green: 21.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0)
        displayLayer.videoGravity = .resizeAspectFill
        displayLayer.backgroundColor = backgroundColor?.cgColor
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onWindowAttach?()
        }
    }
}

/// SwiftUI bridge hosting the single long-lived `SampleBufferHostView` owned by `VoicePiPManager`.
/// Keeping one stable view instance prevents SwiftUI re-renders from detaching the display layer mid-PiP.
struct VoicePiPPreviewView: UIViewRepresentable {
    let hostView: SampleBufferHostView

    func makeUIView(context: Context) -> SampleBufferHostView {
        hostView
    }

    func updateUIView(_ uiView: SampleBufferHostView, context: Context) {}
}

/// Manages `AVPictureInPictureController` backed by `AVSampleBufferDisplayLayer` for zero-jump iOS voice mode.
@MainActor
final class VoicePiPManager: NSObject, ObservableObject {
    static let renderWidth = 320
    static let renderHeight = 100

    @Published private(set) var isPiPActive = false
    @Published private(set) var isPiPPossible = false
    @Published private(set) var isArmed = false

    let isSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    let hostView = SampleBufferHostView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))

    /// Called when the user closes the PiP window (`×`) without restoring TaipoApp.
    var onPiPStopped: (() -> Void)?
    /// Called if the user taps play/pause on the floating PiP pill.
    var onToggleRecording: (() -> Void)?
    /// Called whenever `isPiPActive`, `isPiPPossible`, or `isArmed` changes.
    var onStatusChanged: (() -> Void)?
    /// Numeric / status-code-only log hook (never spoken text).
    var onLog: ((String) -> Void)?

    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var pixelBufferPool: CVPixelBufferPool?
    private var renderTimer: Timer?
    private var currentCadence: TimeInterval = 0
    private var visualState: VoicePiPVisualState = .inactive
    private var animationStep: Int = 0
    private var isRestoringUserInterface = false
    private var pendingStartWhenPossible = false
    private var isStoppingPiP = false

    override init() {
        super.init()
        hostView.onWindowAttach = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleHostViewAttached()
            }
        }
        setupPixelBufferPool()
        setupPiPControllerIfSupported()
    }

    deinit {
        renderTimer?.invalidate()
        possibleObservation?.invalidate()
    }

    // MARK: - Public Controls

    /// Arms or disarms inline automatic PiP (`canStartPictureInPictureAutomaticallyFromInline`).
    func setArmed(_ armed: Bool) {
        isArmed = armed
        pipController?.canStartPictureInPictureAutomaticallyFromInline = armed
        if !armed {
            pendingStartWhenPossible = false
        }
        pipController?.invalidatePlaybackState()
        renderAndEnqueueCurrentFrame()
        updateRenderTimer()
        onStatusChanged?()
    }

    /// Updates the rendered PiP visual state and adjusts frame cadence (~1 fps standby, ~8 fps recording).
    func updateVisualState(_ newState: VoicePiPVisualState) {
        let stateChanged = newState != visualState
        visualState = newState
        if stateChanged {
            renderAndEnqueueCurrentFrame()
            updateRenderTimer()
        }
    }

    /// Starts Picture-in-Picture now, or queues an automatic start the moment `isPictureInPicturePossible` flips true.
    func startPictureInPicture() {
        guard isSupported else {
            onLog?("voice pip_unsupported")
            return
        }
        if pipController == nil {
            setupPiPControllerIfSupported()
        }
        guard let pipController else { return }
        pipController.canStartPictureInPictureAutomaticallyFromInline = isArmed
        renderAndEnqueueCurrentFrame()
        pipController.invalidatePlaybackState()

        if pipController.isPictureInPictureActive {
            isPiPActive = true
            pendingStartWhenPossible = false
            onStatusChanged?()
            return
        }

        if pipController.isPictureInPicturePossible {
            pendingStartWhenPossible = false
            pipController.startPictureInPicture()
            onLog?("voice pip_start_requested")
        } else {
            pendingStartWhenPossible = true
            onLog?("voice pip_start_queued")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.pendingStartWhenPossible, self.isArmed, !self.isPiPActive else { return }
                self.renderAndEnqueueCurrentFrame()
                self.pipController?.invalidatePlaybackState()
                if self.pipController?.isPictureInPicturePossible == true {
                    self.pendingStartWhenPossible = false
                    self.pipController?.startPictureInPicture()
                    self.onLog?("voice pip_start_retry_ok")
                }
            }
        }
    }

    /// Stops Picture-in-Picture if active and cancels any queued start.
    func stopPictureInPicture() {
        pendingStartWhenPossible = false
        guard let pipController, pipController.isPictureInPictureActive, !isStoppingPiP else { return }
        isStoppingPiP = true
        pipController.stopPictureInPicture()
        onLog?("voice pip_stop_requested")
    }

    // MARK: - Setup

    private func handleHostViewAttached() {
        if pipController == nil {
            setupPiPControllerIfSupported()
        }
        renderAndEnqueueCurrentFrame()
        pipController?.invalidatePlaybackState()
    }

    private func setupPiPControllerIfSupported() {
        guard isSupported, pipController == nil else { return }
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: hostView.displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = isArmed
        pipController = controller
        isPiPPossible = controller.isPictureInPicturePossible

        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            let possible = ctrl.isPictureInPicturePossible
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPiPPossible = possible
                self.onStatusChanged?()
                if possible && self.pendingStartWhenPossible && self.isArmed && !self.isPiPActive {
                    self.pendingStartWhenPossible = false
                    self.renderAndEnqueueCurrentFrame()
                    self.pipController?.invalidatePlaybackState()
                    self.pipController?.startPictureInPicture()
                    self.onLog?("voice pip_start_kvo_ok")
                }
            }
        }
        renderAndEnqueueCurrentFrame()
    }

    private func setupPixelBufferPool() {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Self.renderWidth,
            kCVPixelBufferHeightKey: Self.renderHeight,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        if status == kCVReturnSuccess {
            pixelBufferPool = pool
        }
    }

    // MARK: - Frame Cadence & Rendering

    private func desiredCadence(for state: VoicePiPVisualState) -> TimeInterval {
        switch state {
        case .inactive:
            return 0
        case .standby:
            return 1.0      // ~1 fps while idling for negligible CPU/battery
        case .recording:
            return 0.125    // ~8 fps for live animated 7-bar waveform
        case .recognizing:
            return 0.5      // ~2 fps subtle cobalt pulse while refining
        }
    }

    private func updateRenderTimer() {
        let target = desiredCadence(for: visualState)
        if target == 0 {
            renderTimer?.invalidate()
            renderTimer = nil
            currentCadence = 0
            return
        }
        guard abs(target - currentCadence) > 0.001 || renderTimer == nil else { return }
        renderTimer?.invalidate()
        currentCadence = target
        renderTimer = Timer.scheduledTimer(withTimeInterval: target, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.animationStep &+= 1
                self.renderAndEnqueueCurrentFrame()
            }
        }
    }

    private func renderAndEnqueueCurrentFrame() {
        guard let sampleBuffer = makeSampleBuffer(for: visualState, step: animationStep) else { return }
        let renderer = hostView.displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        renderer.enqueue(sampleBuffer)
    }

    private func makeSampleBuffer(for state: VoicePiPVisualState, step: Int) -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        if let pool = pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        }
        if pixelBuffer == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                Self.renderWidth,
                Self.renderHeight,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBuffer
            )
        }
        guard let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: baseAddress,
            width: Self.renderWidth,
            height: Self.renderHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        drawPill(in: ctx, state: state, step: step)

        var formatDescription: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescriptionOut: &formatDescription
        )
        guard fmtStatus == noErr, let formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }
        return sampleBuffer
    }

    private func drawPill(in ctx: CGContext, state: VoicePiPVisualState, step: Int) {
        let width = CGFloat(Self.renderWidth)
        let height = CGFloat(Self.renderHeight)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        // Flip to UIKit top-left origin so typography and paths render right-side up.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        defer {
            UIGraphicsPopContext()
            ctx.restoreGState()
        }

        // Palette: Obsidian #141518, Warm Paper #FAF9F6, Precision Cobalt #6A96FF, Recording Red #EF4444.
        let obsidian = UIColor(red: 20.0 / 255.0, green: 21.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0)
        let warmPaper = UIColor(red: 250.0 / 255.0, green: 249.0 / 255.0, blue: 246.0 / 255.0, alpha: 1.0)
        let mutedPaper = warmPaper.withAlphaComponent(0.56)
        let cobalt = UIColor(red: 106.0 / 255.0, green: 150.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
        let recordingRed = UIColor(red: 239.0 / 255.0, green: 68.0 / 255.0, blue: 68.0 / 255.0, alpha: 1.0)
        let standbyGreen = UIColor(red: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0)

        obsidian.setFill()
        ctx.fill(bounds)

        // Subtle inner pill hairline frame.
        let insetRect = bounds.insetBy(dx: 3, dy: 3)
        let borderPath = UIBezierPath(roundedRect: insetRect, cornerRadius: 20)
        let borderColor: UIColor = switch state {
        case .recording: recordingRed.withAlphaComponent(0.38)
        case .recognizing: cobalt.withAlphaComponent(0.42)
        case .standby: standbyGreen.withAlphaComponent(0.28)
        case .inactive: warmPaper.withAlphaComponent(0.12)
        }
        borderColor.setStroke()
        borderPath.lineWidth = 1.5
        borderPath.stroke()

        // Left brand mark: `tPO|` (tPO in Warm Paper, `|` cursor bar in Precision Cobalt).
        let brandText = NSMutableAttributedString(
            string: "tPO",
            attributes: [
                .font: UIFont.systemFont(ofSize: 22, weight: .bold),
                .foregroundColor: warmPaper,
            ]
        )
        brandText.append(NSAttributedString(
            string: "|",
            attributes: [
                .font: UIFont.systemFont(ofSize: 23, weight: .heavy),
                .foregroundColor: cobalt,
            ]
        ))
        let brandSize = brandText.size()
        let brandOrigin = CGPoint(x: 18, y: (height - brandSize.height) * 0.5)
        brandText.draw(at: brandOrigin)

        // Subtle vertical divider between brand mark and live status region.
        let dividerX: CGFloat = 86
        warmPaper.withAlphaComponent(0.14).setFill()
        ctx.fill(CGRect(x: dividerX, y: 26, width: 1.0, height: height - 52))

        let contentX = dividerX + 16
        let centerY = height * 0.5

        switch state {
        case .inactive:
            drawDot(center: CGPoint(x: contentX + 6, y: centerY), radius: 5, color: mutedPaper, haloAlpha: 0.0)
            drawLabel(
                "畫中畫待命未啟動",
                at: CGPoint(x: contentX + 20, y: centerY),
                font: UIFont.systemFont(ofSize: 19, weight: .medium),
                color: mutedPaper
            )

        case .standby:
            let haloAlpha: CGFloat = (step % 2 == 0) ? 0.28 : 0.16
            drawDot(center: CGPoint(x: contentX + 6, y: centerY), radius: 6, color: standbyGreen, haloAlpha: haloAlpha)
            drawLabel(
                "語音待命中",
                at: CGPoint(x: contentX + 22, y: centerY),
                font: UIFont.systemFont(ofSize: 22, weight: .semibold),
                color: warmPaper
            )

        case let .recording(level, elapsedSeconds):
            let clampedLevel = min(max(level, 0.0), 1.0)
            let pulseAlpha: CGFloat = 0.24 + 0.18 * CGFloat((step % 4) == 0 ? 1 : 0)
            drawDot(center: CGPoint(x: contentX + 6, y: centerY), radius: 6, color: recordingRed, haloAlpha: pulseAlpha)

            // 7 live animated waveform bars driven by `audioLevel`.
            let barCount = 7
            let barWidth: CGFloat = 4.0
            let barSpacing: CGFloat = 4.0
            let barsStartX = contentX + 20
            let minBarH: CGFloat = 7.0
            let maxBarH: CGFloat = 34.0
            let weights: [Double] = [0.48, 0.78, 0.96, 1.0, 0.90, 0.72, 0.45]

            for i in 0..<barCount {
                let phase = sin(Double(step) * 0.72 + Double(i) * 0.95) * 0.5 + 0.5
                let energy = max(0.14, clampedLevel * 0.85 + phase * (0.18 + clampedLevel * 0.22))
                let normalized = min(max(energy * weights[i], 0.08), 1.0)
                let barHeight = minBarH + CGFloat(normalized) * (maxBarH - minBarH)
                let barX = barsStartX + CGFloat(i) * (barWidth + barSpacing)
                let barRect = CGRect(x: barX, y: centerY - barHeight * 0.5, width: barWidth, height: barHeight)
                let barColor = (i == 3 || i == 2 || i == 4) ? recordingRed : cobalt
                barColor.setFill()
                UIBezierPath(roundedRect: barRect, cornerRadius: barWidth * 0.5).fill()
            }

            let minutes = max(0, elapsedSeconds) / 60
            let seconds = max(0, elapsedSeconds) % 60
            let text = String(format: "聆聽中 · %d:%02d", minutes, seconds)
            let labelX = barsStartX + CGFloat(barCount) * (barWidth + barSpacing) + 8
            drawLabel(
                text,
                at: CGPoint(x: labelX, y: centerY),
                font: UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .semibold),
                color: warmPaper
            )

        case .recognizing:
            let haloAlpha: CGFloat = (step % 2 == 0) ? 0.34 : 0.14
            drawDot(center: CGPoint(x: contentX + 6, y: centerY), radius: 6, color: cobalt, haloAlpha: haloAlpha)
            drawLabel(
                "精修中…",
                at: CGPoint(x: contentX + 22, y: centerY),
                font: UIFont.systemFont(ofSize: 22, weight: .semibold),
                color: warmPaper
            )
        }
    }

    private func drawDot(center: CGPoint, radius: CGFloat, color: UIColor, haloAlpha: CGFloat) {
        if haloAlpha > 0 {
            let haloRadius = radius + 4.5
            let haloRect = CGRect(
                x: center.x - haloRadius,
                y: center.y - haloRadius,
                width: haloRadius * 2,
                height: haloRadius * 2
            )
            color.withAlphaComponent(haloAlpha).setFill()
            UIBezierPath(ovalIn: haloRect).fill()
        }
        let dotRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        color.setFill()
        UIBezierPath(ovalIn: dotRect).fill()
    }

    private func drawLabel(_ text: String, at originCenterY: CGPoint, font: UIFont, color: UIColor) {
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: color,
            ]
        )
        let size = attributed.size()
        attributed.draw(at: CGPoint(x: originCenterY.x, y: originCenterY.y - size.height * 0.5))
    }

    // MARK: - Main-Thread Delegate Helpers

    private nonisolated func runOnMainSyncOrAsync(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(body)
            }
        }
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension VoicePiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        runOnMainSyncOrAsync {
            self.onToggleRecording?()
            self.pipController?.invalidatePlaybackState()
            self.renderAndEnqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // Continuous live stream range prevents PiP spinner/scrubber stalls.
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        runOnMainSyncOrAsync {
            self.renderAndEnqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension VoicePiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        runOnMainSyncOrAsync {
            self.isRestoringUserInterface = false
            self.renderAndEnqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        runOnMainSyncOrAsync {
            self.isPiPActive = true
            self.pendingStartWhenPossible = false
            self.isStoppingPiP = false
            self.renderAndEnqueueCurrentFrame()
            self.onLog?("voice pip_started")
            self.onStatusChanged?()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let code = (error as NSError).code
        runOnMainSyncOrAsync {
            self.isPiPActive = false
            self.pendingStartWhenPossible = false
            self.onLog?("voice pip_failed code=\(code)")
            self.onStatusChanged?()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        runOnMainSyncOrAsync {
            self.isRestoringUserInterface = true
            completionHandler(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        runOnMainSyncOrAsync {
            let restored = self.isRestoringUserInterface
            self.isRestoringUserInterface = false
            self.isPiPActive = false
            self.pendingStartWhenPossible = false
            self.isStoppingPiP = false
            self.onLog?("voice pip_stopped restore=\(restored)")
            if !restored {
                // User closed the floating PiP pill (`×`): disarm and tear down S2 standby immediately.
                self.isArmed = false
                self.pipController?.canStartPictureInPictureAutomaticallyFromInline = false
                self.onPiPStopped?()
            } else {
                // Restored back into TaipoApp: keep standby armed so switching away re-enters PiP cleanly.
                self.renderAndEnqueueCurrentFrame()
            }
            self.onStatusChanged?()
        }
    }
}
