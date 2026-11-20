import SwiftUI

/// The app's only window: a toolbar for choosing the window to enhance and
/// tuning the result. The enhanced image itself is shown in the overlay on
/// top of the captured window.
struct ContentView: View {
    @StateObject private var model = AppModel()

    var body: some View {
        HStack(spacing: 12) {
            Button(model.isCapturing ? "Change Window…" : "Choose Window…") { model.chooseWindow() }
                .keyboardShortcut("o")
                .disabled(model.renderer == nil)
            if model.isCapturing {
                Button("Stop") { model.stopCapture() }
            }

            status
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            Picker("View", selection: $model.mode) {
                ForEach(ViewMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Compare shows the original on the left and the sharpened image on the right of a divider. Drag its handle to move it.")
            .disabled(!model.isCapturing)

            Button {
                model.showsTuning.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .help("Tune the enhancement")
            .disabled(!model.isCapturing)
            .popover(isPresented: $model.showsTuning, arrowEdge: .bottom) {
                TuningView(params: $model.params, useModel: $model.useModel, modelStatus: model.modelStatus,
                           measuredEdgeWidth: model.measuredEdgeWidth, reset: model.resetParams)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 640)
    }

    @ViewBuilder
    private var status: some View {
        if model.renderer == nil {
            Label("Metal is not available on this Mac", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        } else if model.isCapturing {
            let size = model.sourceSize
            Text("\(Int(size.width))×\(Int(size.height)) px · \(Int(model.framesPerSecond)) fps")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        } else if case .failed(let reason) = model.captureState {
            Label("Capture stopped: \(reason)", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .help(reason)
        }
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
