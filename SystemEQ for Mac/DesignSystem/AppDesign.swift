//
//  AppDesign.swift
//  SystemEQ for Mac
//
//  Design System - єдиний стиль для всього додатку
//

import SwiftUI

// MARK: - Colors

enum AppColors {
    // Primary Colors
    static let accent = Color.accentColor
    static let primary = Color.primary
    static let secondary = Color.secondary

    // Semantic Colors
    static let success = Color.green
    static let warning = Color.orange
    static let error = Color.red
    static let info = Color.blue

    // Background Colors
    static let background = Color(nsColor: .controlBackgroundColor)
    static let secondaryBackground = Color(nsColor: .windowBackgroundColor)
    static let tertiaryBackground = Color(nsColor: .underPageBackgroundColor)

    // Surface Colors (для карток, панелей)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let surfaceElevated = Color(nsColor: .windowBackgroundColor)

    // Border Colors
    static let border = Color.secondary.opacity(0.2)
    static let borderFocused = Color.accentColor.opacity(0.5)

    // EQ Specific
    static let eqActive = Color.green
    static let eqInactive = Color.gray
    static let eqPositiveGain = Color.blue
    static let eqNegativeGain = Color.orange

    // Favorites
    static let favoriteActive = Color.yellow
    static let favoriteInactive = Color.secondary
}

// MARK: - Typography

enum AppTypography {
    // Display (великі заголовки)
    static let displayLarge = Font.system(size: 34, weight: .bold)
    static let displayMedium = Font.system(size: 28, weight: .bold)
    static let displaySmall = Font.system(size: 24, weight: .bold)

    // Headings
    static let heading1 = Font.system(size: 22, weight: .semibold)
    static let heading2 = Font.system(size: 18, weight: .semibold)
    static let heading3 = Font.system(size: 16, weight: .semibold)

    // Body
    static let bodyLarge = Font.system(size: 15, weight: .regular)
    static let body = Font.system(size: 13, weight: .regular)
    static let bodySmall = Font.system(size: 15, weight: .regular)

    // Labels
    static let label = Font.system(size: 14, weight: .medium)
    static let labelSmall = Font.system(size: 13, weight: .medium)

    // Monospace (для значень dB, Hz)
    static let monoLarge = Font.system(size: 15, weight: .regular, design: .monospaced)
    static let mono = Font.system(size: 13, weight: .regular, design: .monospaced)
    static let monoSmall = Font.system(size: 14, weight: .regular, design: .monospaced)
}

// MARK: - Spacing

enum AppSpacing {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
    static let xxxl: CGFloat = 48
}

// MARK: - Corner Radius

enum AppRadius {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 6
    static let md: CGFloat = 8
    static let lg: CGFloat = 12
    static let xl: CGFloat = 16
    static let full: CGFloat = 9999
}

// MARK: - Shadows

enum AppShadow {
    static let small = Shadow(color: .black.opacity(0.1), radius: 2, x: 0, y: 1)
    static let medium = Shadow(color: .black.opacity(0.15), radius: 4, x: 0, y: 2)
    static let large = Shadow(color: .black.opacity(0.2), radius: 8, x: 0, y: 4)
}

struct Shadow {
    let color: Color
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat
}

// MARK: - Custom Button Styles

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppTypography.body)
            .foregroundColor(.white)
            .padding(.horizontal, AppSpacing.lg)
            .padding(.vertical, AppSpacing.sm)
            .background(AppColors.accent)
            .cornerRadius(AppRadius.md)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppTypography.body)
            .foregroundColor(AppColors.primary)
            .padding(.horizontal, AppSpacing.lg)
            .padding(.vertical, AppSpacing.sm)
            .background(AppColors.surface)
            .cornerRadius(AppRadius.md)
            .overlay(
                RoundedRectangle(cornerRadius: AppRadius.md)
                    .stroke(AppColors.border, lineWidth: 1)
            )
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct DestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppTypography.body)
            .foregroundColor(.white)
            .padding(.horizontal, AppSpacing.lg)
            .padding(.vertical, AppSpacing.sm)
            .background(AppColors.error)
            .cornerRadius(AppRadius.md)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Special Effects Colors (for glassmorphism, vibrancy)

enum AppSpecialEffects {
    static let glassBackground = Color("GlassBackgroundColor")
    static let vibrant = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    static let vibrantSecondary = Color(nsColor: .unemphasizedSelectedTextBackgroundColor)
}

// MARK: - Card Component

struct GlassCard<Content: View>: View {
    let content: Content
    let padding: CGFloat
    let topCornersOnly: Bool
    private let radius: CGFloat = 12

    init(padding: CGFloat = AppSpacing.lg, topCornersOnly: Bool = false, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.topCornersOnly = topCornersOnly
        self.content = content()
    }

    private var cornerShape: UnevenRoundedRectangle {
        if topCornersOnly {
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: radius,
                bottomTrailingRadius: radius,
                topTrailingRadius: 0
            )
        } else {
            UnevenRoundedRectangle(
                topLeadingRadius: radius,
                bottomLeadingRadius: radius,
                bottomTrailingRadius: radius,
                topTrailingRadius: radius
            )
        }
    }

    @AppStorage("useGlassEffect") private var useGlassEffect = true
    @ObservedObject private var themeManager = AppThemeManager.shared

    var body: some View {
        ZStack {
            if themeManager.currentTheme.isViceNeon {
                cornerShape
                    .fill(Color(red: 0.07, green: 0.03, blue: 0.14).opacity(0.48))
            } else if useGlassEffect {
                VisualEffectBackground(material: .sidebar, blendingMode: .behindWindow)
                    .clipShape(cornerShape)
                cornerShape
                    .fill(Color.white.opacity(0.04))
            } else {
                cornerShape
                    .fill(Color(nsColor: .windowBackgroundColor))
            }

            content
                .padding(padding)
        }
        .overlay(
            cornerShape
                .strokeBorder(
                    themeManager.currentTheme.isViceNeon
                        ? AnyShapeStyle(
                            LinearGradient(
                                colors: [
                                    themeManager.currentTheme.accentColor.opacity(0.28),
                                    themeManager.currentTheme.secondaryAccent.opacity(0.20),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        : AnyShapeStyle(useGlassEffect ? Color.white.opacity(0.12) : Color.white.opacity(0.06)),
                    lineWidth: 0.75
                )
        )
        .shadow(
            color: themeManager.currentTheme.isViceNeon
                ? themeManager.currentTheme.accentColor.opacity(0.10)
                : .black.opacity(0.25),
            radius: 16,
            x: 0,
            y: 6
        )
    }
}

// MARK: - Section Header

struct SectionHeader: View {
    let title: String
    let subtitle: String?
    let action: (() -> Void)?
    let actionLabel: String?

    init(
        _ title: String,
        subtitle: String? = nil,
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.actionLabel = actionLabel
        self.action = action
    }

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                Text(title)
                    .font(AppTypography.heading2)
                    .foregroundColor(AppColors.primary)

                if let subtitle {
                    Text(subtitle)
                        .font(AppTypography.bodySmall)
                        .foregroundColor(AppColors.secondary)
                }
            }

            Spacer()

            if let action, let label = actionLabel {
                Button(action: action) {
                    Text(label)
                        .font(AppTypography.label)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.bottom, AppSpacing.sm)
    }
}

// MARK: - Status Badge

struct StatusBadge: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color = AppColors.success) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(AppTypography.labelSmall)
            .foregroundColor(.white)
            .padding(.horizontal, AppSpacing.sm)
            .padding(.vertical, AppSpacing.xxs)
            .background(color)
            .cornerRadius(AppRadius.xs)
    }
}

// MARK: - Divider

struct AppDivider: View {
    var body: some View {
        Rectangle()
            .fill(AppColors.border)
            .frame(height: 1)
    }
}

// MARK: - Visual Effect Background (real macOS frosted glass)

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
    }
}

// MARK: - Window Container

struct WindowContainer<Content: View>: View {
    @ViewBuilder let content: Content
    @AppStorage("useGlassEffect") private var useGlassEffect = true

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(useGlassEffect ? AnyView(VisualEffectBackground()) :
            AnyView(Color(nsColor: .windowBackgroundColor)))
    }
}

// MARK: - Empty State

struct EmptyState: View {
    let icon: String
    let title: String
    let message: String
    let actionLabel: String?
    let action: (() -> Void)?

    init(
        icon: String,
        title: String,
        message: String,
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.actionLabel = actionLabel
        self.action = action
    }

    var body: some View {
        VStack(spacing: AppSpacing.lg) {
            Image(systemName: icon)
                .font(.system(size: 48))
                .foregroundColor(AppColors.secondary)

            VStack(spacing: AppSpacing.xs) {
                Text(title)
                    .font(AppTypography.heading2)
                    .foregroundColor(AppColors.primary)

                Text(message)
                    .font(AppTypography.body)
                    .foregroundColor(AppColors.secondary)
                    .multilineTextAlignment(.center)
            }

            if let action, let label = actionLabel {
                Button(action: action) {
                    Text(label)
                }
                .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(AppSpacing.xxl)
        .frame(maxWidth: 400)
    }
}

// MARK: - Loading Indicator

struct LoadingIndicator: View {
    let message: String?

    init(message: String? = nil) {
        self.message = message
    }

    var body: some View {
        VStack(spacing: AppSpacing.md) {
            ProgressView()
                .controlSize(.large)

            if let message {
                Text(message)
                    .font(AppTypography.body)
                    .foregroundColor(AppColors.secondary)
            }
        }
        .padding(AppSpacing.xl)
    }
}

// MARK: - Toggle Row

struct ToggleRow: View {
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool

    init(_ title: String, subtitle: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                Text(title)
                    .font(AppTypography.body)
                    .foregroundColor(AppColors.primary)

                if let subtitle {
                    Text(subtitle)
                        .font(AppTypography.bodySmall)
                        .foregroundColor(AppColors.secondary)
                }
            }

            Spacer()

            Toggle("", isOn: $isOn)
                .labelsHidden()
        }
        .padding(.vertical, AppSpacing.xs)
    }
}

// MARK: - Value Row (для відображення значень)

struct ValueRow: View {
    let label: String
    let value: String
    let valueColor: Color?

    init(_ label: String, value: String, valueColor: Color? = nil) {
        self.label = label
        self.value = value
        self.valueColor = valueColor
    }

    var body: some View {
        HStack {
            Text(label)
                .font(AppTypography.body)
                .foregroundColor(AppColors.secondary)

            Spacer()

            Text(value)
                .font(AppTypography.mono)
                .foregroundColor(valueColor ?? AppColors.primary)
        }
        .padding(.vertical, AppSpacing.xs)
    }
}

// MARK: - Icon Button

struct IconButton: View {
    let icon: String
    let action: () -> Void
    let color: Color?

    init(icon: String, color: Color? = nil, action: @escaping () -> Void) {
        self.icon = icon
        self.color = color
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundColor(color ?? AppColors.primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Feature Button (для головного меню)

struct FeatureButton: View {
    let title: String
    let icon: String
    let subtitle: String
    let action: () -> Void

    @State private var isHovered = false
    @ObservedObject private var themeManager = AppThemeManager.shared

    private var neonHover: Bool {
        isHovered && themeManager.currentTheme.isViceNeon
    }

    private var titleColor: Color {
        neonHover ? .white : AppColors.primary
    }

    private var subtitleColor: Color {
        neonHover ? Color.white.opacity(0.90) : AppColors.secondary
    }

    private var iconColor: Color {
        neonHover ? .white : AppColors.accent
    }

    private var neonGlow: Color {
        themeManager.currentTheme.accentColor.opacity(neonHover ? 0.55 : 0)
    }

    private var idleFill: Color {
        themeManager.currentTheme.isViceNeon ? Color.white.opacity(0.035) : Color.primary.opacity(0.04)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.md) {
                // Icon
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .foregroundColor(iconColor)
                    .shadow(color: neonGlow, radius: neonHover ? 4 : 0)
                    .frame(width: 36, height: 36)
                    .background((neonHover ? Color.white : AppColors.accent).opacity(0.15))
                    .cornerRadius(AppRadius.sm)

                // Text
                VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                    Text(title)
                        .font(AppTypography.bodyLarge)
                        .foregroundStyle(titleColor)
                        .shadow(color: neonGlow, radius: neonHover ? 4 : 0)

                    Text(subtitle)
                        .font(AppTypography.label)
                        .foregroundStyle(subtitleColor)
                        .shadow(
                            color: themeManager.currentTheme.secondaryAccent.opacity(neonHover ? 0.30 : 0),
                            radius: neonHover ? 3 : 0
                        )
                }

                Spacer()

                // Arrow
                Image(systemName: "chevron.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(neonHover ? Color.white.opacity(0.9) : AppColors.secondary)
                    .opacity(isHovered ? 1 : 0.55)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.md)
                    .fill(isHovered ? AppSpecialEffects.vibrant.opacity(0.72) : idleFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppRadius.md)
                    .strokeBorder(Color.white.opacity(isHovered ? 0.24 : 0.06), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: AppRadius.md))
            .animation(.easeOut(duration: 0.16), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
