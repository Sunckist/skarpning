import MetalKit
import SwiftUI

/// Hosts the Metal view that shows the (processed) captured window.
struct PreviewView: NSViewRepresentable {
    let renderer: FrameRenderer

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero)
        renderer.attach(to: view)
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        view.needsDisplay = true
    }
}
