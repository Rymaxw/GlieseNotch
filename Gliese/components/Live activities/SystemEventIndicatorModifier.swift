    //
    //  SystemEventIndicatorModifier.swift
    //  Gliese
    //
    //  Gliese Team
    //

import SwiftUI
import AppKit
import Defaults

enum HUDColorPreset: String, CaseIterable, Identifiable {
    case glacier = "Glacier"
    case sage = "Sage"
    case amber = "Amber"
    case coral = "Coral"
    case violet = "Violet"

    var id: String { rawValue }

    var nsColor: NSColor {
        switch self {
        case .glacier:
            return NSColor(srgbRed: 0x60 / 255.0, green: 0xA5 / 255.0, blue: 0xFA / 255.0, alpha: 1.0)
        case .sage:
            return NSColor(srgbRed: 0x4A / 255.0, green: 0xDE / 255.0, blue: 0x80 / 255.0, alpha: 1.0)
        case .amber:
            return NSColor(srgbRed: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0, alpha: 1.0)
        case .coral:
            return NSColor(srgbRed: 0xFB / 255.0, green: 0x71 / 255.0, blue: 0x85 / 255.0, alpha: 1.0)
        case .violet:
            return NSColor(srgbRed: 0xA7 / 255.0, green: 0x8B / 255.0, blue: 0xFA / 255.0, alpha: 1.0)
        }
    }

    var color: Color {
        Color(nsColor: nsColor)
    }
}

struct HUDProgressAppearance {
    static let defaultCustomColor: NSColor = HUDColorPreset.glacier.nsColor
    static let trackColor: Color = Color.white.opacity(0.18)
    static let glowRadius: CGFloat = 6

    let baseColor: Color
    let fillStyle: AnyShapeStyle
    let glowColor: Color

    static func effectiveColorMode(
        storedMode: HUDColorMode = Defaults[.hudColorMode],
        legacyUseAccent: Bool = Defaults[.systemEventIndicatorUseAccent]
    ) -> HUDColorMode {
        let hasExplicitMode = UserDefaults.standard.object(forKey: Defaults.Keys.hudColorMode.name) != nil
        if !hasExplicitMode && legacyUseAccent {
            return .accent
        }
        return storedMode
    }

    static func decodedCustomColor(from data: Data? = Defaults[.hudCustomColorData]) -> NSColor {
        guard let data,
              let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) else {
            return defaultCustomColor
        }
        return color
    }

    static func encodeCustomColor(_ color: Color) -> Data? {
        let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        return try? NSKeyedArchiver.archivedData(withRootObject: nsColor, requiringSecureCoding: false)
    }

    static func colorsMatch(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
        let c1 = lhs.usingColorSpace(.sRGB) ?? lhs
        let c2 = rhs.usingColorSpace(.sRGB) ?? rhs
        return abs(c1.redComponent - c2.redComponent) < 0.015
            && abs(c1.greenComponent - c2.greenComponent) < 0.015
            && abs(c1.blueComponent - c2.blueComponent) < 0.015
    }

    static func resolve(
        colorMode: HUDColorMode,
        legacyUseAccent: Bool,
        enableGradient: Bool,
        enableGlow: Bool,
        customColorData: Data?,
        isPlaying: Bool,
        songTitle: String,
        albumArtAvgColor: NSColor
    ) -> HUDProgressAppearance {
        let mode = effectiveColorMode(storedMode: colorMode, legacyUseAccent: legacyUseAccent)
        let resolved = resolveBaseNSColor(
            mode: mode,
            customColorData: customColorData,
            isPlaying: isPlaying,
            songTitle: songTitle,
            albumArtAvgColor: albumArtAvgColor
        )

        let baseColor = Color(nsColor: resolved.color)
        let fillStyle: AnyShapeStyle

        if !enableGradient {
            fillStyle = AnyShapeStyle(baseColor)
        } else if resolved.isMonochromeWhite {
            fillStyle = AnyShapeStyle(
                LinearGradient(
                    colors: [Color.white.opacity(0.60), Color.white],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        } else {
            let startColor = Color(nsColor: tonalStartColor(from: resolved.color))
            let endColor = Color(nsColor: tonalTipColor(from: resolved.color))
            fillStyle = AnyShapeStyle(
                LinearGradient(
                    colors: [startColor, endColor],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }

        let glowColor = enableGlow ? baseColor.opacity(0.55) : Color.clear
        return HUDProgressAppearance(
            baseColor: baseColor,
            fillStyle: fillStyle,
            glowColor: glowColor
        )
    }

    private static func resolveBaseNSColor(
        mode: HUDColorMode,
        customColorData: Data?,
        isPlaying: Bool,
        songTitle: String,
        albumArtAvgColor: NSColor
    ) -> (color: NSColor, isMonochromeWhite: Bool) {
        switch mode {
        case .white:
            return (.white, true)

        case .accent:
            let accent = resolvedSRGB(NSColor.effectiveAccent)
            let lifted = liftedForDarkBackground(accent, minLuminance: 0.38)
            return (lifted, isAchromaticWhite(lifted))

        case .albumArt:
            let hasActiveTrack = isPlaying || (!songTitle.isEmpty && songTitle != "I'm Handsome" && !isNearDefaultWhite(albumArtAvgColor))
            guard hasActiveTrack else {
                return (.white, true)
            }
            let lifted = liftedForDarkBackground(albumArtAvgColor, minLuminance: 0.55)
            return (lifted, isAchromaticWhite(lifted))

        case .custom:
            let rawCustom = decodedCustomColor(from: customColorData)
            let lifted = liftedForDarkBackground(rawCustom, minLuminance: 0.50)
            return (lifted, isAchromaticWhite(lifted))
        }
    }

    private static func resolvedSRGB(_ color: NSColor) -> NSColor {
        if let direct = color.usingColorSpace(.sRGB) {
            return direct
        }
        var resolved: NSColor?
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        return resolved ?? .white
    }

    private static func perceivedLuminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    static func liftedForDarkBackground(_ color: NSColor, minLuminance: CGFloat = 0.55) -> NSColor {
        let srgb = resolvedSRGB(color)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)

        let lum = perceivedLuminance(r: r, g: g, b: b)
        if lum >= minLuminance {
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        }
        if lum < 0.001 {
            return NSColor(srgbRed: minLuminance, green: minLuminance, blue: minLuminance, alpha: 1.0)
        }

        let maxChannel = max(r, max(g, b))
        let maxScale = maxChannel > 0 ? (1.0 / maxChannel) : 1.0
        let neededScale = minLuminance / lum

        if neededScale <= maxScale {
            return NSColor(
                srgbRed: min(r * neededScale, 1.0),
                green: min(g * neededScale, 1.0),
                blue: min(b * neededScale, 1.0),
                alpha: 1.0
            )
        }

        let r1 = min(r * maxScale, 1.0)
        let g1 = min(g * maxScale, 1.0)
        let b1 = min(b * maxScale, 1.0)
        let lum1 = perceivedLuminance(r: r1, g: g1, b: b1)
        let t = max(0.0, min((minLuminance - lum1) / max(1.0 - lum1, 0.001), 1.0))

        return NSColor(
            srgbRed: r1 + (1.0 - r1) * t,
            green: g1 + (1.0 - g1) * t,
            blue: b1 + (1.0 - b1) * t,
            alpha: 1.0
        )
    }

    private static func tonalStartColor(from color: NSColor) -> NSColor {
        let srgb = resolvedSRGB(color)
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        srgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        let deeperSaturation = min(s * 1.15, 1.0)
        let deeperBrightness = max(b * 0.64, 0.34)
        return NSColor(hue: h, saturation: deeperSaturation, brightness: deeperBrightness, alpha: 1.0)
            .usingColorSpace(.sRGB) ?? srgb
    }

    private static func tonalTipColor(from color: NSColor) -> NSColor {
        let srgb = resolvedSRGB(color)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)

        let blend: CGFloat = 0.20
        return NSColor(
            srgbRed: r + (1.0 - r) * blend,
            green: g + (1.0 - g) * blend,
            blue: b + (1.0 - b) * blend,
            alpha: 1.0
        )
    }

    private static func isNearDefaultWhite(_ color: NSColor) -> Bool {
        let srgb = resolvedSRGB(color)
        return srgb.redComponent > 0.98 && srgb.greenComponent > 0.98 && srgb.blueComponent > 0.98
    }

    private static func isAchromaticWhite(_ color: NSColor) -> Bool {
        let srgb = resolvedSRGB(color)
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        srgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return s < 0.05 && b > 0.90
    }
}

struct SystemEventIndicatorModifier: View {
    @EnvironmentObject var vm: BoringViewModel
    @Binding var eventType: SneakContentType
    @Binding var value: CGFloat {
        didSet {
            DispatchQueue.main.async {
                self.sendEventBack(value)
                self.vm.objectWillChange.send()
            }
        }
    }
    @Binding var icon: String
    let showSlider: Bool = false
    var sendEventBack: (CGFloat) -> Void
    
    var body: some View {
        HStack(spacing: 14) {
            switch (eventType) {
                case .volume:
                    if icon.isEmpty {
                        Image(systemName: SpeakerSymbol(value))
                            .contentTransition(.interpolate)
                            .symbolVariant(value > 0 ? .none : .slash)
                            .frame(width: 20, height: 15, alignment: .leading)
                    } else {
                        Image(systemName: icon)
                            .contentTransition(.interpolate)
                            .opacity(value.isZero ? 0.6 : 1)
                            .scaleEffect(value.isZero ? 0.85 : 1)
                            .frame(width: 20, height: 15, alignment: .leading)
                    }
                case .brightness:
                    Image(systemName: "sun.max.fill")
                        .contentTransition(.symbolEffect)
                        .frame(width: 20, height: 15)
                        .foregroundStyle(.white)
                case .backlight:
                    Image(systemName: value > 0.5 ? "light.max" : "light.min")
                        .contentTransition(.interpolate)
                        .frame(width: 20, height: 15)
                        .foregroundStyle(.white)
                case .mic:
                    Image(systemName: "mic")
                        .symbolVariant(value > 0 ? .none : .slash)
                        .contentTransition(.interpolate)
                        .frame(width: 20, height: 15)
                        .foregroundStyle(.white)
                default:
                    EmptyView()
            }
            if (eventType != .mic) {
                DraggableProgressBar(value: $value)
                if Defaults[.showClosedNotchHUDPercentage] {
                    Text("\(Int(value * 100))%")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                        .frame(width: 35, alignment: .trailing)
                }
            } else {
                Text("Mic \(value > 0 ? "unmuted" : "muted")")
                    .foregroundStyle(.gray)
                    .lineLimit(1)
                    .allowsTightening(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .symbolVariant(.fill)
        .imageScale(.large)
    }
    
    func SpeakerSymbol(_ value: CGFloat) -> String {
        switch(value) {
            case 0:
                return "speaker.slash"
            case 0...0.3:
                return "speaker.wave.1"
            case 0.3...0.8:
                return "speaker.wave.2"
            case 0.8...1:
                return "speaker.wave.3"
            default:
                return "speaker.wave.2"
        }
    }
}

struct DraggableProgressBar: View {
    @Binding var value: CGFloat
    var onChange: ((CGFloat) -> Void)? = nil

    @Default(.enableGradient) private var enableGradient
    @Default(.hudColorMode) private var hudColorMode
    @Default(.hudCustomColorData) private var hudCustomColorData
    @Default(.systemEventIndicatorShadow) private var systemEventIndicatorShadow
    @Default(.systemEventIndicatorUseAccent) private var systemEventIndicatorUseAccent
    @Default(.inlineHUD) private var inlineHUD
    @Default(.useCustomAccentColor) private var useCustomAccentColor
    @Default(.customAccentColorData) private var customAccentColorData
    @ObservedObject private var musicManager = MusicManager.shared

    @State private var isDragging = false

    private var appearance: HUDProgressAppearance {
        let _ = useCustomAccentColor
        let _ = customAccentColorData
        return HUDProgressAppearance.resolve(
            colorMode: hudColorMode,
            legacyUseAccent: systemEventIndicatorUseAccent,
            enableGradient: enableGradient,
            enableGlow: systemEventIndicatorShadow,
            customColorData: hudCustomColorData,
            isPlaying: musicManager.isPlaying,
            songTitle: musicManager.songTitle,
            albumArtAvgColor: musicManager.avgColor
        )
    }

    var body: some View {
        let resolved = appearance
        VStack {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(HUDProgressAppearance.trackColor)
                    Capsule()
                        .fill(resolved.fillStyle)
                        .frame(width: max(0, min(geo.size.width * value, geo.size.width)))
                        .shadow(
                            color: resolved.glowColor,
                            radius: HUDProgressAppearance.glowRadius,
                            x: 0,
                            y: 0
                        )
                        .opacity(value.isZero ? 0 : 1)
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            withAnimation(.smooth(duration: 0.3)) {
                                isDragging = true
                                updateValue(gesture: gesture, in: geo)
                            }
                        }
                        .onEnded { _ in
                            withAnimation(.smooth(duration: 0.3)) {
                                isDragging = false
                            }
                        }
                )
            }
            .frame(height: inlineHUD ? (isDragging ? 8 : 5) : (isDragging ? 9 : 6))
        }
    }

    private func updateValue(gesture: DragGesture.Value, in geometry: GeometryProxy) {
        let dragPosition = gesture.location.x
        let newValue = dragPosition / geometry.size.width

        value = max(0, min(newValue, 1))
        onChange?(value)
    }
}
