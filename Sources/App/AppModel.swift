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
        didSet { renderer?.mode = mode }
    }
    @Published var splitFraction: CGFloat = 0.5 {
        didSet { renderer?.splitFraction = splitFraction }
    }
    /// Whether the tuning popover is shown. Kept here rather than in `@State`,
    /// whose macro plugin only ships with full Xcode.
    @Published var showsTuning = false

    /// Show the enhanced image on top of the captured window instead of in
    /// the preview.
    @Published var overlayEnabled = false {
        didSet {
            guard overlayEnabled != oldValue else { return }
            if overlayEnabled { overlay?.show() } else { overlay?.hide() }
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

    private static let paramsKey = "EnhanceParams"

    init() {
        renderer = FrameRenderer()
        overlay = renderer.map(OverlayController.init)
        params = Self.loadParams()
        renderer?.params = params

        capture.onFrame = { [weak self] image in
            guard let self else { return }
            self.renderer?.submit(image)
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
                if state != .capturing {
                    self.renderer?.clear()
                    self.sourceSize = .zero
                    self.measuredEdgeWidth = nil
                    self.overlayEnabled = false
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
