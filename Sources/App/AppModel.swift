import AppKit
import Combine
import CoreImage
import Foundation

/// Connects window capture, the restoration model and the overlay, and
/// exposes state to the UI.
final class AppModel: ObservableObject {
    @Published private(set) var captureState: WindowCapture.State = .idle
    @Published private(set) var sourceSize: CGSize = .zero
    @Published private(set) var framesPerSecond: Double = 0

    /// Started with --developer (or SHARPEN_DEVELOPER=1): the control panel
    /// offers Original, Compare and Sharpened instead of an on/off switch.
    static let isDeveloperMode = CommandLine.arguments.contains("--developer")
        || ProcessInfo.processInfo.environment["SHARPEN_DEVELOPER"] != nil

    /// The on/off switch: sharpened or original.
    var isSharpening: Bool {
        get { mode != .original }
        set { mode = newValue ? .sharpened : .original }
    }

    /// A problem to show in the control panel, if any.
    var warning: String? {
        if case .unavailable(let reason) = modelStatus { return reason }
        if renderer == nil { return "Metal is not available on this Mac" }
        return nil
    }

    @Published var mode: ViewMode = .sharpened {
        didSet {
            renderer?.mode = mode
            updateCompareHandle()
            updateRestorationNeeded()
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

    enum ModelStatus: Equatable {
        case loading
        case ready
        case unavailable(String)
    }

    /// State of the restoration model (Resources/Restoration.mlpackage).
    @Published private(set) var modelStatus = ModelStatus.loading

    let renderer: FrameRenderer?
    private let overlay: OverlayController?
    private let capture = WindowCapture()

    private var frameCount = 0
    private var fpsTimer: Timer?

    // Restoration, on its own queue. Only the latest frame is restored:
    // frames that arrive while the model is busy replace the pending one.
    private let modelQueue = DispatchQueue(label: "sharpen.model", qos: .userInteractive)
    private let restoreContext = CIContext(options: ImagePipeline.contextOptions)
    /// Guards `restorer`, `pendingFrame` and `isRestoring`.
    private let pendingLock = NSLock()
    private var restorer: ModelRestorer?
    private var pendingFrame: CapturedFrame?
    private var isRestoring = false

    init() {
        renderer = FrameRenderer()
        overlay = renderer.map(OverlayController.init)
        overlay?.controlPanel = ControlPanel(model: self)
        overlay?.onDividerDrag = { [weak self] fraction in self?.splitFraction = fraction }
        overlay?.onTargetSteadinessChange = { [weak self] in self?.updateRestorationNeeded() }
        loadModel()

        capture.onFrame = { [weak self] frame in
            guard let self else { return }
            self.renderer?.submit(frame)
            DebugLog.saveImage(self.restoreContext.createCGImage(frame.image, from: frame.image.extent), name: "capture")
            self.restore(frame)
            let size = frame.image.extent.size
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
                switch state {
                case .capturing:
                    // The sharpened image is shown on top of the captured window.
                    self.mode = .sharpened
                    if let windowID = self.windowID {
                        self.overlay?.show(over: windowID)
                    }
                case .idle:
                    // The window was closed, or the capture was stopped from
                    // the menu bar: nothing left to sharpen.
                    NSApp.terminate(nil)
                case .failed(let reason):
                    self.overlay?.hide()
                    // The app is not active otherwise, and the alert would
                    // show behind other windows.
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "Skärpning! could not capture the window"
                    alert.informativeText = reason
                    alert.runModal()
                    NSApp.terminate(nil)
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

    private var picker: WindowPicker?
    /// The window being sharpened.
    private var windowID: CGWindowID?

    /// Lets the user click the window to sharpen; quits if cancelled.
    func chooseWindow() {
        let picker = WindowPicker()
        picker.onFinish = { [weak self] windowID in
            self?.picker = nil
            guard let windowID else {
                NSApp.terminate(nil)
                return
            }
            self?.windowID = windowID
            self?.capture.capture(windowID: windowID)
        }
        self.picker = picker
        picker.show()
    }

    func stopCapture() {
        capture.stop()
    }

    private func updateCompareHandle() {
        overlay?.compareFraction = mode == .split ? splitFraction : nil
    }

    // MARK: - Model

    /// The model to use: in development builds the one in build/models
    /// (Info.plist key SharpenModelPath), else the one in the app bundle.
    /// The folder with the development models (build/models), from the
    /// Info.plist key SharpenModelPath; nil in a build without it.
    private static var modelsDirectory: URL? {
        guard let path = Bundle.main.object(forInfoDictionaryKey: "SharpenModelPath") as? String else { return nil }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: directory.path) ? directory : nil
    }

    /// Names of the models in the development folder, for the developer
    /// mode's model switch. "Restoration" is the default.
    @Published private(set) var availableModels: [String] = []

    /// The model to use, by name in the development folder.
    @Published var selectedModel = "Restoration" {
        didSet {
            if selectedModel != oldValue { loadModel() }
        }
    }

    private func refreshAvailableModels() {
        guard let directory = Self.modelsDirectory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let names = files.filter { $0.pathExtension == "mlpackage" && !$0.lastPathComponent.contains(".new.")
                                   && !$0.lastPathComponent.contains(".old.") }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted { ($0 == "Restoration" ? "" : $0) < ($1 == "Restoration" ? "" : $1) }
        if names != availableModels { availableModels = names }
    }

    /// The selected model in the development folder if there is one, else
    /// the one in the app bundle.
    private var modelURL: URL? {
        if let directory = Self.modelsDirectory {
            let url = directory.appendingPathComponent("\(selectedModel).mlpackage")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return Bundle.main.url(forResource: "Restoration", withExtension: "mlpackage")
    }

    /// When the model file was last loaded, to notice a newly exported one.
    private var loadedModelDate: Date?
    private var modelWatchTimer: Timer?

    private static func modificationDate(of url: URL) -> Date? {
        // The manifest is rewritten with every export.
        let manifest = url.appendingPathComponent("Manifest.json")
        return (try? manifest.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func loadModel() {
        refreshAvailableModels()
        guard let url = modelURL else {
            modelStatus = .unavailable("No AI model in the app, see the README")
            return
        }
        loadedModelDate = Self.modificationDate(of: url)
        modelQueue.async {
            do {
                let restorer = try ModelRestorer(contentsOf: url)
                self.pendingLock.lock()
                self.restorer = restorer
                self.pendingLock.unlock()
                DebugLog.log("model: loaded \(url.path)")
                DispatchQueue.main.async {
                    self.modelStatus = .ready
                    // A static share delivers no new frames, so restore the
                    // current one.
                    if let frame = self.renderer?.currentFrame {
                        self.restore(frame)
                    }
                }
            } catch {
                DispatchQueue.main.async { self.modelStatus = .unavailable(error.localizedDescription) }
            }
        }
        // Pick up newly trained models while running.
        if modelWatchTimer == nil {
            modelWatchTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.refreshAvailableModels()
                guard let url = self.modelURL,
                      let date = Self.modificationDate(of: url), date != self.loadedModelDate
                else { return }
                self.loadModel()
            }
        }
    }

    /// Average brightness (0...255) of `image`, for diagnostics.
    private func meanBrightness(_ image: CIImage) -> Double {
        guard DebugLog.isEnabled else { return 0 }
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        var pixel = [UInt8](repeating: 0, count: 4)
        restoreContext.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                              format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return Double(Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / 3
    }

    /// Queues `frame` for restoration. May be called from any thread.
    /// Whether the restoration shows: not in Original mode, and not while
    /// the overlay is hidden (window minimized, on another space, or being
    /// moved or resized). Guarded by `pendingLock`.
    private var isRestorationNeeded = true

    /// Updates `isRestorationNeeded`; when it becomes true, the current frame
    /// is restored, since a static share sends no new frames. Main thread.
    private func updateRestorationNeeded() {
        let needed = mode != .original && (overlay?.isTargetSteady ?? true)
        pendingLock.lock()
        let became = needed && !isRestorationNeeded
        isRestorationNeeded = needed
        pendingLock.unlock()
        if became, let frame = renderer?.currentFrame {
            restore(frame)
        }
    }

    private func restore(_ frame: CapturedFrame) {
        pendingLock.lock()
        guard let restorer, isRestorationNeeded else {
            pendingLock.unlock()
            return
        }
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
                    let restored = try restorer.restore(frame.image, context: self.restoreContext)
                    var restoredFrame = frame
                    restoredFrame.image = restored
                    self.renderer?.submitRestored(restoredFrame)
                    let timings = restorer.lastTimings
                    DebugLog.log(every: 1, key: "model",
                                 String(format: "model: restored %@ in %.0f ms (%d/%d tiles changed, prediction %.0f ms), "
                                        + "mean brightness in %.0f, out %.0f, extent out %@",
                                        "\(frame.image.extent)", Date().timeIntervalSince(started) * 1000,
                                        timings.changedTiles, timings.tiles, timings.prediction,
                                        self.meanBrightness(frame.image), self.meanBrightness(restored), "\(restored.extent)"))
                } catch {
                    DebugLog.log("model: restoration failed: \(error)")
                }
            }
        }
    }
}
