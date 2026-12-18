import AppKit
import Cocoa
import SwiftUI

class AudioSpectrum: NSView {
    private var barLayers: [CAShapeLayer] = []
    private var fromScales: [CGFloat] = []
    private var toScales: [CGFloat] = []
    private var isPlaying: Bool = false
    private var animationTimer: Timer?
    private var segmentElapsed: TimeInterval = 0

    private static let frameInterval: TimeInterval = 1.0 / 20.0
    private static let segmentDuration: TimeInterval = 0.3
    private static let idleScale: CGFloat = 0.35
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupBars()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        setupBars()
    }

    deinit {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopAnimating()
        } else if isPlaying {
            startAnimating()
        }
    }

    private func setupBars() {
        let barWidth: CGFloat = 2
        let barCount = 4
        let spacing: CGFloat = barWidth
        let totalWidth = CGFloat(barCount) * (barWidth + spacing)
        let totalHeight: CGFloat = 14
        frame.size = CGSize(width: totalWidth, height: totalHeight)

        for i in 0 ..< barCount {
            let xPosition = CGFloat(i) * (barWidth + spacing)
            let barLayer = CAShapeLayer()
            barLayer.frame = CGRect(x: xPosition, y: 0, width: barWidth, height: totalHeight)
            barLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            barLayer.position = CGPoint(x: xPosition + barWidth / 2, y: totalHeight / 2)
            barLayer.fillColor = NSColor.white.cgColor
            barLayer.backgroundColor = NSColor.white.cgColor
            barLayer.allowsGroupOpacity = false
            barLayer.masksToBounds = true
            let path = NSBezierPath(roundedRect: CGRect(x: 0, y: 0, width: barWidth, height: totalHeight),
                                    xRadius: barWidth / 2,
                                    yRadius: barWidth / 2)
            barLayer.path = path.cgPath
            barLayer.transform = CATransform3DMakeScale(1, Self.idleScale, 1)
            barLayers.append(barLayer)
            fromScales.append(Self.idleScale)
            toScales.append(Self.idleScale)
            layer?.addSublayer(barLayer)
        }
    }
    
    private func startAnimating() {
        guard animationTimer == nil, isPlaying, window != nil else { return }
        segmentElapsed = 0
        for i in 0 ..< toScales.count {
            toScales[i] = CGFloat.random(in: Self.idleScale ... 1.0)
        }
        let interval = Self.frameInterval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            guard let self, self.animationTimer === timer, self.isPlaying, self.window != nil else {
                timer.invalidate()
                return
            }
            self.stepBars(dt: interval)
        }
        timer.tolerance = interval * 0.2
        animationTimer = timer
    }
    
    private func stopAnimating() {
        animationTimer?.invalidate()
        animationTimer = nil
        resetBars()
    }
    
    private func stepBars(dt: TimeInterval) {
        segmentElapsed += dt
        if segmentElapsed >= Self.segmentDuration {
            segmentElapsed = segmentElapsed.truncatingRemainder(dividingBy: Self.segmentDuration)
            for i in 0 ..< barLayers.count {
                fromScales[i] = toScales[i]
                toScales[i] = CGFloat.random(in: Self.idleScale ... 1.0)
            }
        }
        let t = min(1.0, max(0.0, segmentElapsed / Self.segmentDuration))
        let eased = CGFloat(t * t * (3.0 - 2.0 * t))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< barLayers.count {
            let scale = fromScales[i] + (toScales[i] - fromScales[i]) * eased
            barLayers[i].transform = CATransform3DMakeScale(1, scale, 1)
        }
        CATransaction.commit()
    }
    
    private func resetBars() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, barLayer) in barLayers.enumerated() {
            barLayer.removeAllAnimations()
            barLayer.transform = CATransform3DMakeScale(1, Self.idleScale, 1)
            fromScales[i] = Self.idleScale
            toScales[i] = Self.idleScale
        }
        CATransaction.commit()
    }
    
    func setPlaying(_ playing: Bool) {
        guard playing != isPlaying else { return }
        isPlaying = playing
        if isPlaying {
            startAnimating()
        } else {
            stopAnimating()
        }
    }

    func teardown() {
        isPlaying = false
        stopAnimating()
    }
}

struct AudioSpectrumView: NSViewRepresentable {
    @Binding var isPlaying: Bool
    
    func makeNSView(context: Context) -> AudioSpectrum {
        let spectrum = AudioSpectrum()
        spectrum.setPlaying(isPlaying)
        return spectrum
    }
    
    func updateNSView(_ nsView: AudioSpectrum, context: Context) {
        nsView.setPlaying(isPlaying)
    }

    static func dismantleNSView(_ nsView: AudioSpectrum, coordinator: ()) {
        nsView.teardown()
    }
}

#Preview {
    AudioSpectrumView(isPlaying: .constant(true))
        .frame(width: 16, height: 20)
        .padding()
}
