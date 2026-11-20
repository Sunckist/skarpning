import Combine
import CoreImage
import Foundation

/// Connects window capture with rendering and exposes state to the UI.
final class AppModel: ObservableObject {
    @Published private(set) var captureState: WindowCapture.State = .idle
    @Published private(set) var sourceSize: CGSize = .zero
    @Published private(set) var framesPerSecond: Double = 0
    /// Smoothed edge width measured in the captured frames, in pixels.
    @Published private(set) var measuredEdgeWidth: Double?

    @Published var params: EnhanceParams {
        didSet {
            renderer?.params = params
            saveParams()
        }
    }
    @Published var mode: ViewMode = .enhanced {
        didSet {
            renderer?.mode = mode
            updateCompareHandle()
        }
    }
    /// Position of the compare divider as a fraction of the width, moved by
    /// dragging its handle on the overlay.
    private var splitFraction: CGFloat = 0.5 {
        didSet {
            renderer?.splitFraction = splitFraction
            updateCompareHandle()
        }
    }
    /// Whether the tuning popover is shown. Kept here rather than in `@State`,
    /// whose macro plugin only ships with full Xcode.
    @Published var showsTuning = false

    enum ModelStatus: Equatable {
        case loading
        case ready
        case unavailable(String)
    }

    /// State of the restoration model (Resources/Restoration.mlpackage).
    @Published private(set) var modelStatus = ModelStatus.loading
    /// Restore frames with the model instead of the filter, when it is ready.
    @Published var useModel: Bool {
        didSet {
            UserDefaults.standard.set(useModel, forKey: Self.useModelKey)
            updateRendererModel()
        }
    }

    let renderer: FrameRenderer?
    private let overlay: OverlayController?
    private let capture = WindowCapture()

    // Edge width measurement, done on the capture queue about once a second.
    private let edgeWidthEstimator = EdgeWidthEstimator()
    private let estimationContext = CIContext(options: Enhancer.contextOptions)
    private var lastEstimation = Date.distantPast

    private var frameCount = 0
    private var fpsTimer: Timer?

    // Model restoration, on its own queue. Only the latest frame is restored:
    // frames that arrive while the model is busy replace the pending one.
    private var restorer: ModelRestorer?
    private let modelQueue = DispatchQueue(label: "sharpen.model", qos: .userInteractive)
    private let restoreContext = CIContext(options: Enhancer.contextOptions)
    private let pendingLock = NSLock()
    private var pendingFrame: CIImage?
    private var isRestoring = false

    private static let paramsKey = "EnhanceParams"
    private static let useModelKey = "UseModel"

    init() {
        renderer = FrameRenderer()
        overlay = renderer.map(OverlayController.init)
        params = Self.loadParams()
        useModel = UserDefaults.standard.object(forKey: Self.useModelKey) as? Bool ?? true
        renderer?.params = params
        overlay?.onDividerDrag = { [weak self] fraction in self?.splitFraction = fraction }
        loadModel()

        capture.onFrame = { [weak self] image in
            guard let self else { return }
            self.renderer?.submit(image)
            self.restoreIfEnabled(image)
            self.measureEdgeWidthIfDue(image)
            let size = image.extent.size
            DispatchQueue.main.async {
                self.frameCount += 1
                if self.sourceSize != size {
                    self.sourceSize = size
                }
            }
        }
        capture.onScreenRect = { [weak self] rect in
            DispatchQueue.main.async { self?.overlay?.update(screenRect: rect) }
        }
        capture.onStateChange = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
                self.captureState = state
                if state == .capturing {
                    // The sharpened image is shown on top of the captured window.
                    self.mode = .enhanced
                    self.overlay?.show()
                } else {
                    self.overlay?.hide()
                    self.renderer?.clear()
                    self.sourceSize = .zero
                    self.measuredEdgeWidth = nil
                    self.renderer?.estimatedEdgeWidth = nil
                }
            }
        }

        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.framesPerSecond = Double(self.frameCount)
            self.frameCount = 0
        }
    }

    var isCapturing: Bool { captureState == .capturing }

    func chooseWindow() {
        capture.presentPicker()
    }

    func stopCapture() {
        capture.stop()
    }

    func resetParams() {
        params = .default
    }

    private func updateCompareHandle() {
        overlay?.compareFraction = mode == .split ? splitFraction : nil
    }

    // MARK: - Model

    private func loadModel() {
        guard let url = Bundle.main.url(forResource: "Restoration", withExtension: "mlpackage") else {
            modelStatus = .unavailable("No model in the app bundle")
            return
        }
        modelQueue.async {
            do {
                let restorer = try ModelRestorer(contentsOf: url)
                DispatchQueue.main.async {
                    self.restorer = restorer
                    self.modelStatus = .ready
                    self.updateRendererModel()
                }
            } catch {
                DispatchQueue.main.async { self.modelStatus = .unavailable(error.localizedDescription) }
            }
        }
    }

    private var isModelActive: Bool { useModel && modelStatus == .ready }

    private func updateRendererModel() {
        renderer?.useModel = isModelActive
        // A static share delivers no new frames, so restore the current one.
        if isModelActive, let frame = renderer?.currentFrame {
            restoreIfEnabled(frame)
        }
    }

    /// Queues `frame` for restoration. May be called from any thread.
    private func restoreIfEnabled(_ frame: CIImage) {
        guard let restorer, useModel else { return }
        pendingLock.lock()
        pendingFrame = frame
        let start = !isRestoring
        isRestoring = true
        pendingLock.unlock()
        guard start else { return }

        modelQueue.async { [weak self] in
            guard let self else { return }
            while true {
                self.pendingLock.lock()
                guard let frame = self.pendingFrame else {
                    self.isRestoring = false
                    self.pendingLock.unlock()
                    return
                }
                self.pendingFrame = nil
                self.pendingLock.unlock()

                let started = Date()
                do {
                    let restored = try restorer.restore(frame, context: self.restoreContext)
                    self.renderer?.submitRestored(restored)
                    let timings = restorer.lastTimings
                    DebugLog.log(every: 1, key: "model",
                                 String(format: "model: restored %@ in %.0f ms (%d/%d tiles changed, prediction %.0f ms)",
                                        "\(frame.extent.size)", Date().timeIntervalSince(started) * 1000,
                                        timings.changedTiles, timings.tiles, timings.prediction))
                } catch {
                    DebugLog.log("model: restoration failed: \(error)")
                }
            }
        }
    }

    /// Called on the capture queue for every new frame.
    private func measureEdgeWidthIfDue(_ image: CIImage) {
        guard Date().timeIntervalSince(lastEstimation) >= 1 else { return }
        lastEstimation = Date()
        guard let estimate = edgeWidthEstimator.estimate(image, context: estimationContext) else { return }
        DispatchQueue.main.async {
            // Smooth so that the rendering does not jump between frames.
            let smoothed = self.measuredEdgeWidth.map { 0.7 * $0 + 0.3 * estimate } ?? estimate
            self.measuredEdgeWidth = smoothed
            self.renderer?.estimatedEdgeWidth = smoothed
        }
    }

    // MARK: - Persistence

    private static func loadParams() -> EnhanceParams {
        guard let data = UserDefaults.standard.data(forKey: paramsKey),
              let params = try? JSONDecoder().decode(EnhanceParams.self, from: data)
        else { return .default }
        return params
    }

    private func saveParams() {
        if let data = try? JSONEncoder().encode(params) {
            UserDefaults.standard.set(data, forKey: Self.paramsKey)
        }
    }
}
