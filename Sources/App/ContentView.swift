import SwiftUI

struct ContentView: View {
    @StateObject private var model = AppModel()

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let renderer = model.renderer {
                    PreviewView(renderer: renderer)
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

    private var toolbar: some View {
        HStack(spacing: 16) {
            Button(model.isCapturing ? "Change Window…" : "Choose Window…") { model.chooseWindow() }
            if model.isCapturing {
                Button("Stop") { model.stopCapture() }
            }
            Spacer()
            if model.isCapturing {
                Text(statusText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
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
