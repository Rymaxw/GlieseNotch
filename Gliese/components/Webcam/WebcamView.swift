import AVFoundation
import Defaults
import GlieseCore
import SwiftUI

struct CameraPreviewView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var webcamManager: WebcamManager
    @Default(.mirrorPreview) private var mirrorPreview

    private var cornerRadius: CGFloat {
        Defaults[.cornerRadiusScaling]
            ? MusicPlayerImageSizes.cornerRadiusInset.opened
            : MusicPlayerImageSizes.cornerRadiusInset.closed
    }

    private var isOwnerVisible: Bool {
        webcamManager.isVisible(for: vm.mirrorOwnerID)
    }

    private var isOwnerActive: Bool {
        webcamManager.isActive(for: vm.mirrorOwnerID)
    }

    private var cameraToggleBinding: Binding<Bool> {
        Binding(
            get: { isOwnerActive },
            set: { enabled in
                vm.setCameraPreviewEnabled(enabled)
            }
        )
    }

    private var cameraStatusText: String {
        if isOwnerActive {
            switch webcamManager.phase {
            case .requesting:
                return "Requesting access"
            case .starting:
                return "Starting preview"
            case .live:
                return "Preview live"
            case .idle, .failed:
                return "Camera off"
            }
        }
        if isOwnerVisible, case .failed = webcamManager.phase {
            return "Camera off"
        }
        if webcamManager.phase != .idle {
            return "Active elsewhere"
        }
        return "Camera off"
    }

    var body: some View {
        HStack(spacing: 12) {
            previewArea
            controlPanel
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 4)
        .onDisappear {
            vm.stopCameraPreview()
        }
    }

    private var previewArea: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(red: 20 / 255, green: 20 / 255, blue: 20 / 255))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                )

            if isOwnerVisible {
                switch webcamManager.phase {
                case .live:
                    if let previewLayer = webcamManager.previewLayer {
                        CameraPreviewLayerView(
                            previewLayer: previewLayer,
                            isMirrored: mirrorPreview
                        )
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    } else {
                        statusPlaceholder(
                            icon: "camera",
                            title: "Starting camera...",
                            showsProgress: true
                        )
                    }

                case .requesting:
                    statusPlaceholder(
                        icon: "camera",
                        title: "Requesting camera access...",
                        showsProgress: true
                    )

                case .starting:
                    statusPlaceholder(
                        icon: "camera",
                        title: "Starting camera...",
                        showsProgress: true
                    )

                case .failed(let reason):
                    failureView(for: reason)

                case .idle:
                    idlePlaceholder
                }
            } else {
                idlePlaceholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Camera")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Spacer(minLength: 4)
                    Toggle("Camera", isOn: cameraToggleBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!isOwnerActive && webcamManager.isBlockedBySystemState)
                        .accessibilityLabel("Camera Preview")
                        .accessibilityValue(isOwnerActive ? "On" : "Off")
                        .help("Turn the local Gliese camera preview on or off")
                }

                Text(cameraStatusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Divider()
                .overlay(.white.opacity(0.1))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Mirror")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Spacer(minLength: 4)
                    Toggle("Mirror", isOn: $mirrorPreview)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .accessibilityLabel("Mirror Preview")
                        .accessibilityValue(mirrorPreview ? "On" : "Off")
                        .help("Flip only the local Gliese camera preview")
                }

                Text(mirrorPreview ? "Flipped locally" : "Normal orientation")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .frame(width: 148)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private var idlePlaceholder: some View {
        let message = webcamManager.phase == .idle
            ? "Camera preview is off"
            : "Camera is active on another display"
        return statusPlaceholder(icon: "camera", title: message, showsProgress: false)
    }

    @ViewBuilder
    private func statusPlaceholder(icon: String, title: String, showsProgress: Bool) -> some View {
        VStack(spacing: 8) {
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func failureView(for reason: MirrorFailureReason) -> some View {
        VStack(spacing: 8) {
            Image(systemName: failureIcon(for: reason))
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.orange)

            Text(failureMessage(for: reason))
                .font(.caption)
                .foregroundStyle(.white.opacity(0.88))
                .multilineTextAlignment(.center)
                .lineLimit(2)

            HStack(spacing: 8) {
                if case .denied = reason {
                    Button("System Settings") {
                        if let settingsURL = URL(
                            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
                        ) {
                            NSWorkspace.shared.open(settingsURL)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button("Retry") {
                    vm.retryCameraPreview()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(webcamManager.isBlockedBySystemState)
            }
        }
        .padding(.horizontal, 20)
    }

    private func failureIcon(for reason: MirrorFailureReason) -> String {
        switch reason {
        case .denied, .restricted:
            return "lock.shield"
        case .noCamera, .disconnected:
            return "video.slash"
        case .deviceBusy:
            return "exclamationmark.triangle"
        case .configurationFailed:
            return "exclamationmark.circle"
        }
    }

    private func failureMessage(for reason: MirrorFailureReason) -> String {
        switch reason {
        case .denied:
            return "Camera access is denied. Enable access in System Settings."
        case .restricted:
            return "Camera access is restricted by system policy."
        case .noCamera:
            return "No camera detected."
        case .deviceBusy:
            return "Camera is currently busy in another app."
        case .disconnected:
            return "Camera was disconnected."
        case .configurationFailed(let message):
            return message
        }
    }
}

final class PreviewLayerHostView: NSView {
    var hostedPreviewLayer: AVCaptureVideoPreviewLayer? {
        didSet {
            guard oldValue !== hostedPreviewLayer else { return }
            if let oldValue {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                oldValue.transform = CATransform3DIdentity
                CATransaction.commit()
                oldValue.removeFromSuperlayer()
            }
            wantsLayer = true
            if let hostedPreviewLayer {
                hostedPreviewLayer.videoGravity = .resizeAspectFill
                layer?.addSublayer(hostedPreviewLayer)
                updateHostedLayerGeometry()
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateHostedLayerGeometry()
    }

    func updateHostedLayerGeometry() {
        guard let hostedPreviewLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostedPreviewLayer.bounds = bounds
        hostedPreviewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }
}

struct CameraPreviewLayerView: NSViewRepresentable {
    let previewLayer: AVCaptureVideoPreviewLayer
    let isMirrored: Bool

    final class Coordinator {
        var connectionObservation: NSKeyValueObservation?
        weak var observedLayer: AVCaptureVideoPreviewLayer?
        var isMirrored: Bool = false

        func observe(layer: AVCaptureVideoPreviewLayer, isMirrored: Bool) {
            self.isMirrored = isMirrored

            if observedLayer !== layer {
                connectionObservation?.invalidate()
                observedLayer = layer
                connectionObservation = layer.observe(\.connection, options: [.initial, .new]) { [weak self, weak layer] _, _ in
                    guard let self, let layer else { return }
                    _ = CameraPreviewLayerView.applyMirroring(
                        to: layer,
                        isMirrored: self.isMirrored
                    )
                }
            } else {
                _ = CameraPreviewLayerView.applyMirroring(
                    to: layer,
                    isMirrored: isMirrored
                )
            }
        }

        deinit {
            connectionObservation?.invalidate()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PreviewLayerHostView {
        let view = PreviewLayerHostView(frame: .zero)
        view.hostedPreviewLayer = previewLayer
        context.coordinator.observe(layer: previewLayer, isMirrored: isMirrored)
        return view
    }

    func updateNSView(_ nsView: PreviewLayerHostView, context: Context) {
        nsView.hostedPreviewLayer = previewLayer
        nsView.needsLayout = true
        context.coordinator.observe(layer: previewLayer, isMirrored: isMirrored)
    }

    static func dismantleNSView(_ nsView: PreviewLayerHostView, coordinator: Coordinator) {
        coordinator.connectionObservation?.invalidate()
        coordinator.connectionObservation = nil
        coordinator.observedLayer = nil
        nsView.hostedPreviewLayer = nil
    }

    @discardableResult
    static func applyMirroring(
        to previewLayer: AVCaptureVideoPreviewLayer,
        isMirrored: Bool
    ) -> Bool {
        let usedConnection = applyConnectionMirroring(to: previewLayer, isMirrored: isMirrored)
        let targetTransform = (!usedConnection && isMirrored)
            ? CATransform3DMakeScale(-1, 1, 1)
            : CATransform3DIdentity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !CATransform3DEqualToTransform(previewLayer.transform, targetTransform) {
            previewLayer.transform = targetTransform
        }
        CATransaction.commit()
        return usedConnection
    }

    static func applyConnectionMirroring(
        to previewLayer: AVCaptureVideoPreviewLayer,
        isMirrored: Bool
    ) -> Bool {
        guard let connection = previewLayer.connection, connection.isVideoMirroringSupported else {
            return false
        }
        if connection.automaticallyAdjustsVideoMirroring {
            connection.automaticallyAdjustsVideoMirroring = false
        }
        if connection.isVideoMirrored != isMirrored {
            connection.isVideoMirrored = isMirrored
        }
        return true
    }
}

#Preview {
    CameraPreviewView(webcamManager: .shared)
        .environmentObject(BoringViewModel())
}
