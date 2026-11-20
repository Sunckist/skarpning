import Combine
import CoreImage
import Foundation

/// Connects window capture with rendering and exposes state to the UI.
final class AppModel: ObservableObject {
    @Published private(set) var captureState: WindowCapture.State = .idle
    @Published private(set) var sourceSize: CGSize = .zero
    @Published private(set) var framesPerSecond: Double = 0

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

    let renderer: FrameRenderer?
    private let capture = WindowCapture()

    private var frameCount = 0
    private var fpsTimer: Timer?

    private static let paramsKey = "EnhanceParams"

    init() {
        renderer = FrameRenderer()
        params = Self.loadParams()
        renderer?.params = params

        capture.onFrame = { [weak self] image in
            guard let self else { return }
            self.renderer?.submit(image)
            let size = image.extent.size
            DispatchQueue.main.async {
                self.frameCount += 1
                if self.sourceSize != size {
                    self.sourceSize = size
                }
            }
        }
        capture.onStateChange = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
                self.captureState = state
                if state != .capturing {
                    self.renderer?.clear()
                    self.sourceSize = .zero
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
