//
//  AnimatedFace.swift
//
//  Gliese Team
//

import AppKit
import Defaults
import SwiftUI

struct MinimalFaceFeatures: View {
    var height: CGFloat = 20
    var width: CGFloat = 30
    var styleOverride: InactiveNotchStyle? = nil

    @Default(.inactiveNotchStyle) private var storedStyle
    @Environment(\.accessibilityReduceMotion) private var environmentReduceMotion
    @State private var workspaceReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    private var activeStyle: InactiveNotchStyle {
        styleOverride ?? storedStyle
    }

    private var shouldReduceMotion: Bool {
        environmentReduceMotion || workspaceReduceMotion
    }

    var body: some View {
        Group {
            switch activeStyle {
            case .minimalFace:
                MinimalFaceStyleView(
                    width: width,
                    height: height,
                    reduceMotion: shouldReduceMotion
                )
            case .glieseOrbital:
                GlieseOrbitalStyleView(
                    width: width,
                    height: height,
                    reduceMotion: shouldReduceMotion
                )
            }
        }
        .frame(width: width, height: height, alignment: .center)
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
            )
        ) { _ in
            workspaceReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }
}

private struct MinimalFaceStyleView: View {
    let width: CGFloat
    let height: CGFloat
    let reduceMotion: Bool

    @State private var isBlinking = false
    @State private var glanceUnits: CGFloat = 0
    @State private var isHovering = false

    private var unit: CGFloat {
        max(0.25, min(width / 30.0, height / 20.0))
    }

    var body: some View {
        let eyeWidth = 3.2 * unit
        let openEyeHeight = 4.6 * unit
        let closedEyeHeight = max(1.0, 0.9 * unit)
        let eyeSpacing = 6.4 * unit
        let smileWidth = 11.5 * unit
        let smileHeight = 5.2 * unit
        let smileStrokeWidth = max(1.4, 1.65 * unit)

        VStack(spacing: 2.4 * unit) {
            HStack(spacing: eyeSpacing) {
                Capsule(style: .continuous)
                    .fill(Color.white)
                    .frame(width: eyeWidth, height: isBlinking ? closedEyeHeight : openEyeHeight)

                Capsule(style: .continuous)
                    .fill(Color.white)
                    .frame(width: eyeWidth, height: isBlinking ? closedEyeHeight : openEyeHeight)
            }
            .frame(height: openEyeHeight, alignment: .center)
            .offset(x: glanceUnits * unit)

            MinimalSmileShape(lift: isHovering ? 1.0 : 0.0)
                .stroke(
                    Color.white,
                    style: StrokeStyle(
                        lineWidth: smileStrokeWidth,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
                .frame(width: smileWidth, height: smileHeight)
        }
        .frame(width: width, height: height, alignment: .center)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.spring(duration: 0.32, bounce: 0.16)) {
                isHovering = hovering
                if hovering {
                    glanceUnits = 0
                }
            }
        }
        .task(id: reduceMotion) {
            if reduceMotion {
                isBlinking = false
                glanceUnits = 0
                return
            }

            while !Task.isCancelled {
                do {
                    let waitSeconds = Double.random(in: 5.0...9.0)
                    try await Task.sleep(for: .milliseconds(Int(waitSeconds * 1000)))
                    guard !Task.isCancelled else { break }

                    try await performBlink()

                    if Double.random(in: 0..<1) < 0.20 {
                        try await Task.sleep(for: .milliseconds(120))
                        guard !Task.isCancelled else { break }
                        try await performBlink()
                    }

                    if !isHovering && Double.random(in: 0..<1) < 0.35 {
                        try await Task.sleep(for: .milliseconds(350))
                        guard !Task.isCancelled else { break }

                        if !isHovering {
                            let direction: CGFloat = Bool.random() ? 1.0 : -1.0
                            withAnimation(.easeInOut(duration: 0.26)) {
                                glanceUnits = direction * 1.5
                            }
                            try await Task.sleep(for: .milliseconds(1100))
                            guard !Task.isCancelled else { break }
                            withAnimation(.easeInOut(duration: 0.30)) {
                                glanceUnits = 0
                            }
                        }
                    }
                } catch {
                    break
                }
            }
        }
    }

    @MainActor
    private func performBlink() async throws {
        withAnimation(.easeInOut(duration: 0.11)) {
            isBlinking = true
        }
        try await Task.sleep(for: .milliseconds(110))
        guard !Task.isCancelled else { return }

        withAnimation(.spring(duration: 0.15, bounce: 0.12)) {
            isBlinking = false
        }
        try await Task.sleep(for: .milliseconds(150))
    }
}

private struct MinimalSmileShape: Shape {
    var lift: CGFloat

    var animatableData: CGFloat {
        get { lift }
        set { lift = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let endpointY = rect.height * (0.28 - 0.10 * lift)
        let controlY = rect.height * (0.86 + 0.14 * lift)
        path.move(to: CGPoint(x: 0, y: endpointY))
        path.addQuadCurve(
            to: CGPoint(x: rect.width, y: endpointY),
            control: CGPoint(x: rect.midX, y: controlY)
        )
        return path
    }
}

private struct GlieseOrbitalStyleView: View {
    let width: CGFloat
    let height: CGFloat
    let reduceMotion: Bool

    @State private var isHovering = false

    private let orbitPeriod: TimeInterval = 9.0
    private let tiltDegrees: Double = -22.0
    private let staticAngle: Double = 0.65

    private var unit: CGFloat {
        max(0.25, min(width / 30.0, height / 20.0))
    }

    var body: some View {
        Group {
            if reduceMotion {
                orbitalScene(angle: staticAngle)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let elapsed = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: orbitPeriod)
                    let normalized = elapsed < 0 ? (elapsed + orbitPeriod) / orbitPeriod : elapsed / orbitPeriod
                    orbitalScene(angle: normalized * 2.0 * .pi)
                }
            }
        }
        .frame(width: width, height: height, alignment: .center)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.22)) {
                isHovering = hovering
            }
        }
    }

    @ViewBuilder
    private func orbitalScene(angle: Double) -> some View {
        let rx = 11.2 * unit
        let ry = 4.2 * unit
        let orbitStrokeWidth = max(0.85, 1.0 * unit)
        let coreDiameter = 5.4 * unit
        let planetBaseDiameter = 2.8 * unit
        let planetCutoutStroke = max(0.55, 0.65 * unit)

        let tiltRadians = tiltDegrees * .pi / 180.0
        let localX = rx * CGFloat(cos(angle))
        let localY = ry * CGFloat(sin(angle))
        let planetX = localX * CGFloat(cos(tiltRadians)) - localY * CGFloat(sin(tiltRadians))
        let planetY = localX * CGFloat(sin(tiltRadians)) + localY * CGFloat(cos(tiltRadians))

        let depth = (sin(angle) + 1.0) * 0.5
        let isFrontArc = sin(angle) >= 0
        let planetScale = CGFloat(0.76 + 0.32 * depth)
        let planetOpacity = 0.52 + 0.48 * depth
        let orbitOpacity = isHovering ? 0.48 : 0.28

        ZStack {
            Ellipse()
                .stroke(Color.white.opacity(orbitOpacity), lineWidth: orbitStrokeWidth)
                .frame(width: rx * 2.0, height: ry * 2.0)
                .rotationEffect(.degrees(tiltDegrees))
                .zIndex(0)

            Circle()
                .fill(Color.white)
                .frame(width: coreDiameter, height: coreDiameter)
                .zIndex(1)

            ZStack {
                if isFrontArc {
                    Circle()
                        .fill(Color.black)
                        .frame(
                            width: planetBaseDiameter + planetCutoutStroke * 2,
                            height: planetBaseDiameter + planetCutoutStroke * 2
                        )
                }
                Circle()
                    .fill(Color.white)
                    .frame(width: planetBaseDiameter, height: planetBaseDiameter)
            }
            .scaleEffect(planetScale)
            .opacity(planetOpacity)
            .offset(x: planetX, y: planetY)
            .zIndex(isFrontArc ? 2 : -1)
        }
    }
}

struct MinimalFaceFeatures_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 12) {
            MinimalFaceFeatures(height: 20, width: 30, styleOverride: .minimalFace)
            MinimalFaceFeatures(height: 20, width: 30, styleOverride: .glieseOrbital)
            MinimalFaceFeatures(height: 24, width: 38, styleOverride: .minimalFace)
            MinimalFaceFeatures(height: 24, width: 38, styleOverride: .glieseOrbital)
        }
        .padding(16)
        .background(Color.black)
    }
}
