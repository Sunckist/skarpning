import AppKit
import SwiftUI

/// A small panel docked at the top edge of the captured window, with the
/// app's few controls. It is a separate window on top of the click-through
/// overlay, so that it can take the mouse.
final class ControlPanel {
    private let panel: NSPanel
    private let content: NSHostingView<ControlPanelView>

    init(model: AppModel) {
        content = NSHostingView(rootView: ControlPanelView(model: model))
        content.sizingOptions = [.intrinsicContentSize]
        // Non-activating, so that using it does not bring Skärpning! in
        // front of the meeting app.
        panel = NSPanel(contentRect: CGRect(origin: .zero, size: content.fittingSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.ignoresCycle, .fullScreenAuxiliary]
        // Shows and hides along with the overlay, without animation.
        panel.animationBehavior = .none
        panel.contentView = content
    }

    /// Distance from the window's top edge, to stay below its title bar
    /// (about 28 points in standard windows and Slack's).
    static let topInset: CGFloat = 34

    /// Shows the panel centered near the top edge of `frame` (screen
    /// coordinates), below the title bar, just above `overlay`.
    func show(on frame: CGRect, above overlay: NSWindow) {
        let size = content.fittingSize
        let origin = CGPoint(x: (frame.midX - size.width / 2).rounded(),
                             y: (frame.maxY - Self.topInset - size.height).rounded())
        let target = CGRect(origin: origin, size: size)
        if panel.frame != target {
            panel.setFrame(target, display: true)
        }
        // A new level puts the panel in front of all windows of that level,
        // so it is ordered just above the overlay again.
        let levelChanged = panel.level != overlay.level
        panel.level = overlay.level
        if levelChanged || !panel.isVisible || !isDirectlyAbove(overlay) {
            panel.order(.above, relativeTo: overlay.windowNumber)
        }
    }

    func hide() {
        panel.orderOut(nil)
    }

    /// The panel's window, which fades along with the overlay.
    var window: NSWindow { panel }

    private func isDirectlyAbove(_ window: NSWindow) -> Bool {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow],
                                                     CGWindowID(window.windowNumber)) as? [[String: Any]]
        else { return false }
        return above.contains { ($0[kCGWindowNumber as String] as? Int) == panel.windowNumber }
    }
}

struct ControlPanelView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Text("Skärpning!")
                    .font(.callout.weight(.semibold))
                Image(nsImage: AppIcon.symbol(pointSize: 12, color: .labelColor))
            }

            if AppModel.isDeveloperMode {
                Picker("View", selection: $model.mode) {
                    ForEach(ViewMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("Compare shows the original on the left and the sharpened image on the right of a divider you can drag.")

                if model.availableModels.count > 1 {
                    Text("Model:")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("Model", selection: $model.selectedModel) {
                        ForEach(model.availableModels, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    .help("Which model in build/models to use")
                }
            } else {
                Toggle("", isOn: $model.isSharpening)
                    .toggleStyle(AccentSwitchStyle())
                    .labelsHidden()
                    .help("Turn off to see the original")
            }

            if let warning = model.warning {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.yellow)
                    .help(warning)
            }

            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Quit Skärpning!")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
        .padding(4)
    }
}

/// A small switch that shows the accent color when on, also while the app
/// is not active (the system switch turns gray then, and the meeting app
/// usually has focus).
struct AccentSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Capsule()
            .fill(configuration.isOn ? Color(nsColor: .controlAccentColor) : Color.secondary.opacity(0.35))
            .frame(width: 30, height: 18)
            .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .padding(2)
            }
            .animation(.easeInOut(duration: 0.15), value: configuration.isOn)
            .contentShape(Capsule())
            .onTapGesture { configuration.isOn.toggle() }
    }
}
