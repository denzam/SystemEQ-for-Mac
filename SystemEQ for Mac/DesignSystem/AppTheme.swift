//
//  AppTheme.swift
//  SystemEQ for Mac
//
//  Application appearance themes: System, Light, Dark, and Vice Neon.
//

import AppKit
import Combine
import SwiftUI

public enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark
    case viceNeon

    public var id: String {
        rawValue
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark,
             .viceNeon: .dark
        }
    }

    public var accentColor: Color {
        switch self {
        case .dark,
             .light,
             .system: .accentColor
        case .viceNeon: Color(red: 1.0, green: 0.36, blue: 0.56) // Leonida Sunset Coral-Pink
        }
    }

    public var secondaryAccent: Color {
        switch self {
        case .dark,
             .light,
             .system: .blue
        case .viceNeon: Color(red: 0.25, green: 0.88, blue: 0.85) // Tropical Turquoise
        }
    }

    public var isViceNeon: Bool {
        self == .viceNeon
    }

    @MainActor
    func applySystemAppearance() {
        switch self {
        case .system:
            NSApp?.appearance = nil
        case .light:
            NSApp?.appearance = NSAppearance(named: .aqua)
        case .dark,
             .viceNeon:
            NSApp?.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor
public final class AppThemeManager: ObservableObject {
    public static let shared = AppThemeManager()

    @AppStorage("appTheme") public var storedThemeRaw: String = AppTheme.system.rawValue {
        didSet {
            objectWillChange.send()
            currentTheme.applySystemAppearance()
        }
    }

    public var currentTheme: AppTheme {
        get { AppTheme(rawValue: storedThemeRaw) ?? .system }
        set { storedThemeRaw = newValue.rawValue }
    }

    private init() {
        currentTheme.applySystemAppearance()
    }
}

public enum ViceNeonScene: String, CaseIterable, Sendable {
    case main = "ViceSceneMain"
    case calibration = "ViceSceneCalibration"
    case sunset = "ViceSceneSunset"

    static func scene(for title: LocalizedString) -> ViceNeonScene {
        switch title {
        case .calibrationTitle,
             .resonanceFinder,
             .subjectiveRoomTuning:
            .calibration
        default:
            .sunset
        }
    }
}

struct ThemedWindowBackground: View {
    let scene: ViceNeonScene
    @ObservedObject private var themeManager = AppThemeManager.shared
    @AppStorage("useGlassEffect") private var useGlassEffect = true

    init(scene: ViceNeonScene = .sunset) {
        self.scene = scene
    }

    private static func loadImage(named name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg")
            ?? Bundle.main.url(forResource: name, withExtension: "jpg", subdirectory: "Resources")
            ?? Bundle.main.url(forResource: "ViceNeonBackground", withExtension: "jpg")
        else { return nil }
        return NSImage(contentsOf: url)
    }

    var body: some View {
        Group {
            if themeManager.currentTheme.isViceNeon {
                GeometryReader { geo in
                    ZStack {
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.03, blue: 0.16),
                                Color(red: 0.24, green: 0.08, blue: 0.24),
                                Color(red: 0.06, green: 0.10, blue: 0.16),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        if let bgImage = Self.loadImage(named: scene.rawValue) {
                            Image(nsImage: bgImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .saturation(1.12)
                                .brightness(-0.08)
                                .contrast(1.06)
                                .clipped()
                        }

                        LinearGradient(
                            colors: [
                                Color(red: 0.10, green: 0.03, blue: 0.18).opacity(0.42),
                                Color(red: 0.18, green: 0.04, blue: 0.20).opacity(0.32),
                                Color(red: 0.08, green: 0.03, blue: 0.16).opacity(0.46),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
            } else if useGlassEffect {
                VisualEffectBackground()
            } else {
                Color(NSColor.windowBackgroundColor)
            }
        }
        .ignoresSafeArea(.all)
    }
}

struct ViceNeonCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let fallbackColor: Color
    @ObservedObject private var themeManager = AppThemeManager.shared

    func body(content: Content) -> some View {
        if themeManager.currentTheme.isViceNeon {
            content
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color(red: 0.10, green: 0.04, blue: 0.18).opacity(0.56))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    themeManager.currentTheme.accentColor.opacity(0.50),
                                    themeManager.currentTheme.secondaryAccent.opacity(0.40),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
        } else {
            content
                .background(fallbackColor)
                .cornerRadius(cornerRadius)
        }
    }
}

struct ViceNeonHeadingModifier: ViewModifier {
    @ObservedObject private var themeManager = AppThemeManager.shared

    func body(content: Content) -> some View {
        if themeManager.currentTheme.isViceNeon {
            content
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            Color(red: 1.0, green: 0.78, blue: 0.54), // Warm Sunset Peach
                            Color(red: 1.0, green: 0.36, blue: 0.64), // Rose-Magenta
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        } else {
            content
        }
    }
}

struct AppThemeModifier: ViewModifier {
    @ObservedObject private var themeManager = AppThemeManager.shared

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(themeManager.currentTheme.colorScheme)
            .tint(themeManager.currentTheme.accentColor)
    }
}

extension View {
    func applyAppTheme() -> some View {
        modifier(AppThemeModifier())
    }

    func viceNeonCard(
        cornerRadius: CGFloat = 10,
        fallback: Color = Color(NSColor.controlBackgroundColor)
    ) -> some View {
        modifier(ViceNeonCardModifier(cornerRadius: cornerRadius, fallbackColor: fallback))
    }

    func viceNeonHeading() -> some View {
        modifier(ViceNeonHeadingModifier())
    }
}
