import AVFoundation
import SwiftUI
import UIKit

/// The camera, looking for the code GlassRip shows under Away from Home on the computer. Any other code is refused.
struct QRScannerView: View {
    let onFound: (ServerRoute.Pairing) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var found = false
    @State private var wrongCode = false

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Scan QR Code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
        }
        .task {
            guard access == .notDetermined else { return }
            access = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
        }
        .sensoryFeedback(.success, trigger: found)
    }

    @ViewBuilder
    private var content: some View {
        if access == .notDetermined {
            ProgressView()
        } else if access != .authorized {
            ContentUnavailableView {
                Label("Camera Access Is Off", systemImage: "camera")
            } description: {
                Text("To scan the code, allow the camera for GlassRip in Settings. You can also type the address and key instead.")
            } actions: {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(.glassProminent)
            }
        } else if AVCaptureDevice.default(for: .video) == nil {
            ContentUnavailableView("No Camera", systemImage: "camera", description: Text("Type the address and key instead."))
        } else {
            CameraView(onCode: read)
                .ignoresSafeArea(edges: .bottom)
                .accessibilityLabel("Camera")
                .overlay {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(.white.opacity(0.9), lineWidth: 3)
                        .frame(width: 240, height: 240)
                        .accessibilityHidden(true)
                }
                .overlay(alignment: .bottom) {
                    Text(wrongCode ? "That code isn't from GlassRip. In GlassRip on your computer, open Away from Home."
                         : "Point the camera at the code in GlassRip on your computer, under Away from Home.")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .padding(16)
                        .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
                        .padding(24)
                }
        }
    }

    private func read(_ text: String) {
        guard !found else { return }
        guard let url = URL(string: text), let offer = ServerRoute.Pairing(url) else {
            wrongCode = true
            return
        }
        found = true
        onFound(offer)
        dismiss()
    }
}

/// The back camera's picture. Tells `onCode` what each QR code it sees says.
private struct CameraView: UIViewRepresentable {
    let onCode: @MainActor (String) -> Void

    func makeCoordinator() -> Reader { Reader(onCode: onCode) }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.previewLayer.session = context.coordinator.session
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {}

    static func dismantleUIView(_ view: Preview, coordinator: Reader) {
        coordinator.stop()
    }

    final class Preview: UIView {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let onCode: @MainActor (String) -> Void
        private let queue = DispatchQueue(label: "glassrip.camera", qos: .userInitiated)

        init(onCode: @escaping @MainActor (String) -> Void) {
            self.onCode = onCode
        }

        func start() {
            queue.async { [self] in
                configure()
                session.startRunning()
            }
        }

        func stop() {
            queue.async { [self] in session.stopRunning() }
        }

        private func configure() {
            session.automaticallyConfiguresApplicationAudioSession = false  // the music keeps playing
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard let code = objects.first as? AVMetadataMachineReadableCodeObject, let text = code.stringValue else { return }
            MainActor.assumeIsolated { onCode(text) }  // called on the main queue, as asked for above
        }
    }
}

/// Asks before a scanned computer is used: from the Camera app's link, or from the scanner above.
struct PairingQuestion: ViewModifier {
    @Binding var offer: ServerRoute.Pairing?
    let use: (ServerRoute.Pairing) -> Void

    func body(content: Content) -> some View {
        content.alert("Use This Computer Away from Home?",
                      isPresented: Binding(get: { offer != nil }, set: { if !$0 { offer = nil } }), presenting: offer) { offer in
            Button("Use") { use(offer) }
            Button("Cancel", role: .cancel) {}
        } message: { offer in
            Text("When your computer's address at home doesn't answer, GlassRip will use \(offer.host). Continue only if you scanned this code from GlassRip on your own computer.")
        }
    }
}
