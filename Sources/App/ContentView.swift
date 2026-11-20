import SwiftUI

struct ContentView: View {
    @StateObject private var model = AppModel()

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let renderer = model.renderer {
                    if model.overlayEnabled {
                        message(icon: "square.on.square",
                                title: "Shown on top of the captured window",
                                detail: "Clicks go through to the window underneath.\nTurn off Overlay to see the image here again.")
                    } else {
                        PreviewView(renderer: renderer)
                        if model.isCapturing && model.mode == .split {
                            splitDragArea
                        }
                    }
                } else {
                    message(icon: "exclamationmark.triangle", title: "Metal is not available on this Mac.")
                }
                if model.renderer != nil && !model.isCapturing {
                    placeholder
                }
            }
            .frame(minWidth: 480, minHeight: 320)

            Divider()
            toolbar
        }
    }

    // MARK: - Preview overlays

    /// Lets the user drag the compare divider anywhere in the preview.
    private var splitDragArea: some View {
        GeometryReader { geometry in
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let fraction = value.location.x / max(1, geometry.size.width)
                            model.splitFraction = min(1, max(0, fraction))
                        }
                )
                .onHover { inside in
                    if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                }
        }
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            if case .failed(let reason) = model.captureState {
                message(icon: "exclamationmark.triangle", title: "Capture stopped", detail: reason)
            } else {
                message(icon: "rectangle.on.rectangle",
                        title: "Choose the window that shows the screen share",
                        detail: "For example the Zoom meeting window or a Slack huddle.")
            }
            Button("Choose Window…") { model.chooseWindow() }
                .controlSize(.large)
                .keyboardShortcut("o")
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            Button(model.isCapturing ? "Change Window…" : "Choose Window…") { model.chooseWindow() }
            if model.isCapturing {
                Button("Stop") { model.stopCapture() }
                Toggle("Overlay", isOn: $model.overlayEnabled)
                    .toggleStyle(.button)
                    .help("Show the enhanced image on top of the captured window, like a filter")
            }

            Spacer()

            if model.isCapturing {
                Text(statusText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Picker("View", selection: $model.mode) {
                ForEach(ViewMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Compare shows the original on the left and the enhanced image on the right. Drag to move the divider.")

            Button {
                model.showsTuning.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .help("Tune the enhancement")
            .popover(isPresented: $model.showsTuning, arrowEdge: .top) {
                TuningView(params: $model.params, useModel: $model.useModel, modelStatus: model.modelStatus,
                           measuredEdgeWidth: model.measuredEdgeWidth, reset: model.resetParams)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var statusText: String {
        let size = model.sourceSize
        return "\(Int(size.width))×\(Int(size.height)) px · \(Int(model.framesPerSecond)) fps"
    }

    private func message(icon: String, title: String, detail: String? = nil) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title).font(.title3)
            if let detail {
                Text(detail).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding()
    }
}

private struct TuningView: View {
    @Binding var params: EnhanceParams
    @Binding var useModel: Bool
    let modelStatus: AppModel.ModelStatus
    let measuredEdgeWidth: Double?
    let reset: () -> Void

    var body: some View {
        Form {
            Section {
                LabeledContent("AI restoration") {
                    VStack(alignment: .trailing, spacing: 4) {
                        Toggle("", isOn: $useModel)
                            .labelsHidden()
                            .disabled(modelStatus != .ready)
                        Text(modelDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .help("Restores text with a neural network trained on screen shares, instead of the filter below.")
            }
            Section("Filter") {
                filterControls
            }
            .disabled(useModel && modelStatus == .ready)

            HStack {
                Spacer()
                Button("Reset to Defaults", action: reset)
            }
        }
        .formStyle(.grouped)
        .frame(width: 360)
    }

    private var modelDescription: String {
        switch modelStatus {
        case .loading: "Loading model…"
        case .ready: useModel ? "On the Neural Engine" : "Off, using the filter"
        case .unavailable(let reason): reason
        }
    }

    @ViewBuilder
    private var filterControls: some View {
        slider("Clean up", value: $params.denoise,
               help: "Smooths compression noise while keeping edges.")
        slider("Crisp edges", value: $params.crispness,
               help: "Makes the blurred transitions of text edges steeper.")
        slider("Sharpen", value: $params.sharpen,
               help: "Unsharp masking without halos. Usually not needed with crisp edges.")
        slider("Color edges", value: $params.colorFix,
               help: "Aligns color edges with brightness edges (colored text).")
        LabeledContent("Detail size") {
            HStack {
                Slider(value: $params.radius, in: 1...6, step: 1)
                Text("\(Int(params.radius)) px")
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .help("Window size for clean up and color edges, in captured pixels. Larger for more heavily downscaled shares.")

        LabeledContent("Edge width") {
            VStack(alignment: .trailing, spacing: 4) {
                HStack {
                    Slider(value: $params.edgeWidth, in: EnhanceParams.edgeWidthRange)
                        .disabled(params.autoEdgeWidth)
                    Text(String(format: "%.1f px", effectiveEdgeWidth))
                        .monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                }
                Toggle("Automatic", isOn: $params.autoEdgeWidth)
                    .toggleStyle(.checkbox)
                if params.autoEdgeWidth {
                    Text(measuredEdgeWidth.map { String(format: "Measured %.1f px", $0) } ?? "Not measured yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .help("How far the crisp edges stage looks for both sides of an edge. Too small leaves edges soft, too large closes the gaps in small text. Automatic measures the blur in the shared image.")
    }

    private var effectiveEdgeWidth: Double {
        params.resolved(estimatedEdgeWidth: measuredEdgeWidth).edgeWidth
    }

    private func slider(_ title: String, value: Binding<Double>, help: String) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: 0...1)
                Text(String(format: "%.2f", value.wrappedValue))
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .help(help)
    }
}
