import SwiftUI

/// The app's only window: a toolbar for choosing the window to sharpen. The
/// sharpened image itself is shown in the overlay on top of that window.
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 560)
    }

    @ViewBuilder
    private var status: some View {
        if model.renderer == nil {
            warning("Metal is not available on this Mac")
        } else if case .unavailable(let reason) = model.modelStatus {
            warning(reason)
        } else if case .failed(let reason) = model.captureState {
            warning("Capture stopped: \(reason)")
        } else if model.isCapturing {
            let size = model.sourceSize
            Text("\(Int(size.width))×\(Int(size.height)) px · \(Int(model.framesPerSecond)) fps")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary)
            .help(text)
    }
}
