import AppKit
@preconcurrency import AVFoundation
import CoreImage
import SwiftUI

enum CameraError: LocalizedError {
    case unavailable
    case permissionDenied
    case cancelled
    case captureFailed

    var errorDescription:String? {
        switch self {
        case .unavailable: return "No Mac camera found."
        case .permissionDenied: return "Allow Camera access for Blueski in System Settings → Privacy & Security → Camera."
        case .cancelled: return "Camera cancelled."
        case .captureFailed: return "Couldn’t capture a clear camera frame. Try again."
        }
    }
}

private final class CameraFrameGrabber: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let ciContext = CIContext(options:[.useSoftwareRenderer:false])
    private var latestBuffer:CVImageBuffer?
    private var lastFrame:TimeInterval = 0
    func latest(since:TimeInterval) -> (CVPixelBuffer,TimeInterval)? {
        lock.withLock {
            guard let latestBuffer, lastFrame > since else {return nil}
            return (latestBuffer,lastFrame)
        }
    }
    private var framesSeen = 0

    func reset() {
        lock.withLock {
            latestBuffer = nil
            framesSeen = 0
        }
    }

    func frameCount() -> Int {
        lock.withLock {framesSeen}
    }

    func captureOutput(_ output:AVCaptureOutput, didOutput sampleBuffer:CMSampleBuffer, from connection:AVCaptureConnection) {
        guard let buf = CMSampleBufferGetImageBuffer(sampleBuffer) else {return}
        lock.withLock {
            latestBuffer = buf
            lastFrame = ProcessInfo.processInfo.systemUptime
            framesSeen += 1
        }
    }

    /// Returns a crisp, UN-MIRRORED CGImage so handwritten diary/notebook text reads left-to-right.
    func snapshot(maxEdge:CGFloat = 1280) -> CGImage? {
        let buf = lock.withLock {latestBuffer}
        guard let buf else {return nil}
        var ci = CIImage(cvImageBuffer:buf)
        let extent = ci.extent
        guard extent.width > 40, extent.height > 40 else {return nil}
        let scale = min(1.0, maxEdge / max(extent.width, extent.height))
        if scale < 0.99 {
            ci = ci.transformed(by:CGAffineTransform(scaleX:scale, y:scale))
        }
        return ciContext.createCGImage(ci, from:ci.extent)
    }
}

/// Live Skydive-style Mac camera controller with mirrored preview HUD & crisp un-mirrored frame capture.
@MainActor final class CameraController: ObservableObject {
    @Published var liveTask:LiveDisplay?
    private var captureID = UUID()
    func latestFrame(since time:TimeInterval) -> (CVPixelBuffer,TimeInterval)? { grabber.latest(since:time) }
    @Published var isOpen = false
    @Published var countdown:Int = 0
    @Published var statusText = "Show your diary, notes, or item to Blueski"
    @Published var capturePending = false
    @Published var permissionDenied = false

    let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label:"local.blueski.camera.session")
    private let frameQueue = DispatchQueue(label:"local.blueski.camera.frames", qos:.userInitiated)
    private let grabber = CameraFrameGrabber()
    private var configured = false
    private var pendingContinuation:CheckedContinuation<CGImage, Error>?
    private var countdownTask:Task<Void,Never>?

    private func ensurePermission() async throws {
        let status = AVCaptureDevice.authorizationStatus(for:.video)
        switch status {
        case .authorized:
            permissionDenied = false
            return
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for:.video)
            permissionDenied = !granted
            if !granted {throw CameraError.permissionDenied}
        default:
            permissionDenied = true
            throw CameraError.permissionDenied
        }
    }

    private func startSession() async throws {
        guard let device = AVCaptureDevice.default(for:.video) else {
            throw CameraError.unavailable
        }
        grabber.reset()
        let session = captureSession
        let grabberRef = grabber
        let fQueue = frameQueue

        try await withCheckedThrowingContinuation { (cont:CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                let currentInputConnected = (session.inputs.first as? AVCaptureDeviceInput)?.device.isConnected == true
                if session.inputs.isEmpty || !currentInputConnected || session.outputs.isEmpty {
                    session.beginConfiguration()
                    for inp in session.inputs {session.removeInput(inp)}
                    for out in session.outputs {session.removeOutput(out)}
                    session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
                    do {
                        let input = try AVCaptureDeviceInput(device:device)
                        guard session.canAddInput(input) else {throw CameraError.unavailable}
                        session.addInput(input)
                        let output = AVCaptureVideoDataOutput()
                        output.alwaysDiscardsLateVideoFrames = true
                        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                        output.setSampleBufferDelegate(grabberRef, queue:fQueue)
                        guard session.canAddOutput(output) else {session.removeInput(input); throw CameraError.unavailable}
                        session.addOutput(output)
                        // Keep captured frames UN-MIRRORED so handwritten text reads left-to-right!
                        if let conn = output.connection(with:.video), conn.isVideoMirroringSupported {
                            conn.automaticallyAdjustsVideoMirroring = false
                            conn.isVideoMirrored = false
                        }
                        session.commitConfiguration()
                    } catch {
                        session.commitConfiguration()
                        cont.resume(throwing:error)
                        return
                    }
                }
                if !session.isRunning {
                    session.startRunning()
                }
                cont.resume(returning:())
            }
        }
        configured = true
    }

    private func openSession() async throws {
        let id = UUID()
        captureID = id
        try await ensurePermission()
        guard id == captureID, !Task.isCancelled else {throw CameraError.cancelled}
        try await startSession()
        guard id == captureID else {throw CameraError.cancelled}
        guard !Task.isCancelled, captureSession.isRunning else {close(); throw CameraError.captureFailed}
    }

    func openPreviewOnly() async throws {
        try await openSession()
        capturePending = false
        countdown = 0
        statusText = "Camera live · Hold up notes or click Capture"
        isOpen = true
    }

    /// Opens the live viewfinder HUD, lets auto-exposure settle (with instant Capture Now override),
    /// snaps a crisp un-mirrored frame, and turns off the camera LED immediately.
    func captureWithPreview(countdownSeconds:Int = 2, hint:String = "Hold steady in view…") async throws -> CGImage {
        try await openSession()
        let activeID = captureID
        if let prev = pendingContinuation {
            pendingContinuation = nil
            prev.resume(throwing:CameraError.cancelled)
        }
        isOpen = true
        capturePending = true
        statusText = hint

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                pendingContinuation = cont
                countdownTask?.cancel()
                countdownTask = Task { @MainActor [weak self] in
                    guard let self else {return}
                    // Wait briefly for camera auto-exposure + user framing
                    let secs = max(1, countdownSeconds)
                    for remaining in stride(from:secs, through:1, by:-1) {
                        guard !Task.isCancelled, self.captureID == activeID, self.pendingContinuation != nil else {return}
                        self.countdown = remaining
                        self.statusText = "\(hint) (\(remaining)s)"
                        try? await Task.sleep(nanoseconds:900_000_000)
                    }
                    guard !Task.isCancelled, self.captureID == activeID, self.pendingContinuation != nil else {return}
                    // Ensure at least 6 frames arrived for proper exposure
                    for _ in 0..<25 where self.grabber.frameCount() < 6 {
                        guard !Task.isCancelled, self.captureID == activeID, self.pendingContinuation != nil else {return}
                        try? await Task.sleep(nanoseconds:50_000_000)
                    }
                    guard !Task.isCancelled, self.captureID == activeID, self.pendingContinuation != nil else {return}
                    self.finishCapture()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.captureID == activeID else {return}
                self.close()
            }
        }
    }

    func snapNow() {
        countdownTask?.cancel()
        countdownTask = nil
        if pendingContinuation != nil {
            finishCapture()
        }
    }

    private func finishCapture() {
        countdown = 0
        statusText = "Captured!"
        let image = grabber.snapshot(maxEdge:1280)
        let cont = pendingContinuation
        pendingContinuation = nil
        close()
        if let image {
            cont?.resume(returning:image)
        } else {
            cont?.resume(throwing:CameraError.captureFailed)
        }
    }

    func snapshotCurrentFrame() -> CGImage? {
        grabber.snapshot(maxEdge:1280)
    }

    func saveCurrentPhoto() throws -> MacToolResult {
        guard let img = grabber.snapshot(maxEdge:1280) else {throw CameraError.captureFailed}
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let desktop = try MacTools.resolveSafePath("Desktop")
        let url = MacTools.uniqueURL(for:desktop.appendingPathComponent("Blueski-Photo-\(formatter.string(from:Date())).png"))
        try MacTools.savePNG(img, to:url)
        let nsImage = NSImage(cgImage:img, size:NSSize(width:img.width, height:img.height))
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([nsImage, url as NSURL])
        close()
        let shortPath = url.path.replacingOccurrences(of:NSHomeDirectory(), with:"~")
        return MacToolResult(summary:"Saved camera photo to \(shortPath) and copied to clipboard.", path:url.path, image:img)
    }

    func close() {
        captureID = UUID()
        liveTask = nil
        countdownTask?.cancel()
        countdownTask = nil
        if let cont = pendingContinuation {
            pendingContinuation = nil
            cont.resume(throwing:CameraError.cancelled)
        }
        isOpen = false
        capturePending = false
        countdown = 0
        let session = captureSession
        let frameSource = grabber
        sessionQueue.async {
            if session.isRunning {session.stopRunning()}
            frameSource.reset()
        }
    }
}

/// Mirrored live camera viewfinder NSView for the floating Blueski HUD.
final class MirroredPreviewHostView: NSView {
    let previewLayer:AVCaptureVideoPreviewLayer

    init(session:AVCaptureSession) {
        self.previewLayer = AVCaptureVideoPreviewLayer(session:session)
        super.init(frame:.zero)
        wantsLayer = true
        layer = CALayer()
        previewLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(previewLayer)
        applyMirroring()
    }

    @available(*, unavailable)
    required init?(coder:NSCoder) {fatalError()}

    func applyMirroring() {
        if let conn = previewLayer.connection, conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = true
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
        applyMirroring()
    }
}

struct CameraPreviewView: NSViewRepresentable {
    let session:AVCaptureSession

    func makeNSView(context:Context) -> MirroredPreviewHostView {
        MirroredPreviewHostView(session:session)
    }

    func updateNSView(_ nsView:MirroredPreviewHostView, context:Context) {
        nsView.applyMirroring()
    }

    static func dismantleNSView(_ nsView:MirroredPreviewHostView, coordinator:()) {
        nsView.previewLayer.session = nil
    }
}
