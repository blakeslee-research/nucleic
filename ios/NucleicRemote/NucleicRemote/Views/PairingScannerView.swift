import SwiftUI
import AVFoundation
import NucleicProtocol

/// Why the live camera feed isn't showing, so the scanner never sits on a silent black screen.
enum ScannerCameraState: Equatable {
    case scanning          // feed is live
    case denied            // permission off — needs Settings
    case unavailable       // no camera on this device (e.g. the Simulator)
}

/// Camera QR scanner (UX_IOS §7). Decodes the Mac's `nucleic://pair?d=…` QR into a
/// `PairingPayload` and hands it back exactly once.
struct PairingScannerView: View {
    let onScanned: (PairingPayload) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var cameraState: ScannerCameraState = .scanning

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                QRScannerRepresentable(onFound: handle, onState: { cameraState = $0 })
                    .ignoresSafeArea()
                VStack {
                    Spacer()
                    if cameraState == .scanning {
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(.white.opacity(0.8), lineWidth: 3)
                            .frame(width: 240, height: 240)
                    }
                    Spacer()
                    statusBanner
                    Spacer().frame(height: 40)
                }
                .padding(.horizontal, 24)
            }
            .navigationTitle("Scan to pair")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    @ViewBuilder
    private var statusBanner: some View {
        if let error {
            banner(error, tint: .red.opacity(0.85))
        } else {
            switch cameraState {
            case .scanning:
                banner("Point at the QR code on your Mac", tint: .black.opacity(0.5))
            case .unavailable:
                VStack(spacing: 12) {
                    banner("The camera isn't available here — pairing needs a real iPhone, not the Simulator.",
                           tint: .black.opacity(0.6))
                }
            case .denied:
                VStack(spacing: 12) {
                    banner("Camera access is off. Enable it to scan the pairing code.", tint: .black.opacity(0.6))
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func banner(_ text: String, tint: Color) -> some View {
        Text(text)
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(tint, in: RoundedRectangle(cornerRadius: 16))
    }

    private func handle(_ value: String) {
        guard let payload = try? PairingPayload(qrString: value) else {
            error = "That isn't a Nucleic pairing code"; return
        }
        onScanned(payload)
    }
}

/// UIKit bridge for the AVCaptureSession metadata scan.
struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onFound: (String) -> Void
    let onState: (ScannerCameraState) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let controller = QRScannerController()
        controller.onFound = onFound
        controller.onState = onState
        return controller
    }
    func updateUIViewController(_ controller: QRScannerController, context: Context) {}
}

/// A view whose *backing layer* is the camera preview, so it always fills the view through the
/// layer hierarchy — no manual frame bookkeeping. The prior version added the preview as a
/// sublayer and set its frame in viewDidLoad/viewDidLayoutSubviews, which raced with the async
/// permission callback and layout and could leave a zero-sized (black) preview on device.
final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onFound: ((String) -> Void)?
    var onState: ((ScannerCameraState) -> Void)?
    private let session = AVCaptureSession()
    /// AVCaptureSession isn't thread-safe — all configuration + start/stop happen here; only the
    /// preview layer and delegate callbacks touch the main thread.
    private let sessionQueue = DispatchQueue(label: "nucleic.qrscanner.session")
    private var didFind = false

    private var previewView: CameraPreviewView { view as! CameraPreviewView }

    override func loadView() { view = CameraPreviewView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        previewView.previewLayer.session = session
        previewView.previewLayer.videoGravity = .resizeAspectFill

        // Gate on camera authorization first — without this the prompt may never appear and the
        // feed silently fails (and on a denied device it would just stay black).
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                granted ? self?.configureSession() : self?.report(.denied)
            }
        case .denied, .restricted:
            report(.denied)
        @unknown default:
            report(.denied)
        }
    }

    /// Configure + start the capture graph on the session queue. Reports `.unavailable` when
    /// there's no usable camera (e.g. the Simulator) and `.scanning` once frames are flowing.
    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                self.session.commitConfiguration(); self.report(.unavailable); return
            }
            self.session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard self.session.canAddOutput(output) else {
                self.session.commitConfiguration(); self.report(.unavailable); return
            }
            self.session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            self.session.commitConfiguration()

            self.session.startRunning()
            self.report(.scanning)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        sessionQueue.async { [session] in if session.isRunning { session.stopRunning() } }
    }

    private func report(_ state: ScannerCameraState) {
        DispatchQueue.main.async { [weak self] in self?.onState?(state) }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didFind,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue else { return }
        didFind = true
        onFound?(value)
    }
}
