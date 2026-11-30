//
//  FeatureWindowContainer.swift
//  SystemEQ for Mac
//
//  Уніфікований контейнер для всіх feature-вікон
//  Забезпечує консистентний дизайн, структуру та поведінку
//

import AppKit
import SwiftUI

// MARK: - Window Size Configuration

struct WindowSize {
    let minWidth: CGFloat
    let minHeight: CGFloat
    let maxWidth: CGFloat
    let maxHeight: CGFloat

    // Стандартні розміри для різних типів вікон
    static let standard = WindowSize(minWidth: 800, minHeight: 600, maxWidth: 1200, maxHeight: 1000)
    static let large = WindowSize(minWidth: 900, minHeight: 700, maxWidth: 1400, maxHeight: 1000)
    static let compact = WindowSize(minWidth: 700, minHeight: 600, maxWidth: 900, maxHeight: 900)
    static let wide = WindowSize(minWidth: 900, minHeight: 600, maxWidth: 1600, maxHeight: 1200)
    static let equalizer = WindowSize(minWidth: 900, minHeight: 450, maxWidth: 1400, maxHeight: 800)
}

// MARK: - Tab Item Protocol

protocol FeatureTab: Hashable, CaseIterable, Identifiable {
    func localizedTitle(_ localization: LocalizationManager) -> String
}

// MARK: - Feature Window Container

struct FeatureWindowContainer<Content: View, Tab: FeatureTab>: View {
    // Configuration
    let title: LocalizedString
    let subtitle: LocalizedString?
    let windowSize: WindowSize
    let hasScrollView: Bool
    let showDividerAfterHeader: Bool
    let contentMaxWidth: CGFloat?
    let contentOuterPadding: CGFloat

    // Tab navigation (optional)
    @Binding var selectedTab: Tab?
    let showTabSelector: Bool

    /// Content
    let content: (Tab?) -> Content

    /// Localization
    @ObservedObject private var localization = LocalizationManager.shared

    @AppStorage("useGlassEffect") private var useGlassEffect = true

    /// State for forcing initial layout
    @State private var isReady = false

    // MARK: - Initializers

    /// Ініціалізатор для вікон БЕЗ табів
    init(
        title: LocalizedString,
        subtitle: LocalizedString? = nil,
        windowSize: WindowSize = .standard,
        hasScrollView: Bool = true,
        showDividerAfterHeader: Bool = true,
        contentMaxWidth: CGFloat? = 780,
        contentOuterPadding: CGFloat = 0,
        @ViewBuilder content: @escaping () -> Content
    ) where Tab == NeverTab {
        self.title = title
        self.subtitle = subtitle
        self.windowSize = windowSize
        self.hasScrollView = hasScrollView
        self.showDividerAfterHeader = showDividerAfterHeader
        self.contentMaxWidth = contentMaxWidth
        self.contentOuterPadding = contentOuterPadding
        self._selectedTab = .constant(nil)
        self.showTabSelector = false
        self.content = { _ in content() }
    }

    /// Ініціалізатор для вікон З табами
    init(
        title: LocalizedString,
        subtitle: LocalizedString? = nil,
        windowSize: WindowSize = .standard,
        hasScrollView: Bool = true,
        showDividerAfterHeader: Bool = true,
        contentMaxWidth: CGFloat? = 780,
        contentOuterPadding: CGFloat = 0,
        selectedTab: Binding<Tab>,
        @ViewBuilder content: @escaping (Tab) -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.windowSize = windowSize
        self.hasScrollView = hasScrollView
        self.showDividerAfterHeader = showDividerAfterHeader
        self.contentMaxWidth = contentMaxWidth
        self.contentOuterPadding = contentOuterPadding
        self._selectedTab = Binding(
            get: { Optional(selectedTab.wrappedValue) },
            set: { if let newValue = $0 { selectedTab.wrappedValue = newValue } }
        )
        self.showTabSelector = true
        self.content = { tab in
            if let tab {
                content(tab)
            } else {
                content(Tab.allCases.first ?? Tab.allCases[Tab.allCases.startIndex])
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // MARK: - Header Section

            headerSection

            if showDividerAfterHeader {
                Divider()
            }

            // MARK: - Tab Selector (якщо є)

            if showTabSelector, let tab = selectedTab {
                tabSelectorSection(currentTab: tab)
                Divider()
            }

            // MARK: - Content Section

            if hasScrollView {
                ScrollView {
                    contentSection
                        .padding(.leading, contentMaxWidth == nil ? 0 : scrollbarCompensation)
                }
                .scrollIndicators(.hidden)
            } else {
                contentSection
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ThemedWindowBackground(scene: ViceNeonScene.scene(for: title))
        }
        .applyAppTheme()
        .opacity(isReady ? 1 : 0)
        .frame(
            minWidth: windowSize.minWidth,
            minHeight: windowSize.minHeight
        )
        .frame(
            maxWidth: windowSize.maxWidth,
            maxHeight: windowSize.maxHeight
        )
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                withAnimation(.easeIn(duration: 0.1)) {
                    isReady = true
                }
            }
        }
    }

    // MARK: - Header Section

    private var resolvedContentWidth: CGFloat? {
        guard let contentMaxWidth else { return nil }
        return contentMaxWidth + contentOuterPadding * 2
    }

    private var scrollbarCompensation: CGFloat {
        NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(localization.localized(title))
                    .font(AppTypography.heading1)
                    .viceNeonHeading()

                if let subtitle {
                    Text(localization.localized(subtitle))
                        .font(AppTypography.bodySmall)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()
        }
        .padding(.top, 52)
        .padding(.horizontal, contentMaxWidth == nil ? AppSpacing.lg : 0)
        .padding(.bottom, AppSpacing.md)
        .frame(maxWidth: contentMaxWidth ?? .infinity, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - Tab Selector Section

    private func tabSelectorSection(currentTab: Tab) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(Tab.allCases), id: \.self) { tab in
                Button(action: {
                    selectedTab = tab
                }) {
                    Text(tab.localizedTitle(localization))
                        .font(.system(size: 15, weight: currentTab == tab ? .semibold : .regular))
                        .foregroundColor(currentTab == tab ? .primary : .secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(
                            currentTab == tab ?
                                Color.blue.opacity(0.25) : Color.clear
                        )
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: contentMaxWidth ?? .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, contentMaxWidth == nil ? AppSpacing.lg : 0)
        .padding(.vertical, 8)
    }

    // MARK: - Content Section

    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            content(selectedTab)
        }
        .frame(maxWidth: resolvedContentWidth ?? .infinity, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, contentMaxWidth == nil ? AppSpacing.lg : 0)
        .padding(.top, AppSpacing.lg)
        .padding(.bottom, AppSpacing.xxxl + AppSpacing.lg) // Extra padding for bottom content visibility
    }
}

// MARK: - Never Tab (для вікон без табів)

enum NeverTab: FeatureTab {
    func localizedTitle(_ localization: LocalizationManager) -> String {
        ""
    }

    var id: String {
        ""
    }

    static var allCases: [NeverTab] {
        []
    }
}

// MARK: - Preview Helper

#if DEBUG
    struct FeatureWindowContainer_Previews: PreviewProvider {
        static var previews: some View {
            // Вікно без табів
            FeatureWindowContainer(
                title: .settingsTitle,
                subtitle: .settingsHeaderSubtitle,
                windowSize: .standard
            ) {
                VStack {
                    Text("Content without tabs")
                        .font(AppTypography.body)
                }
            }
            .previewDisplayName("Without Tabs")

            // Вікно з табами
            FeatureWindowContainer(
                title: .calibrationTitle,
                subtitle: .calibrationSubtitle,
                windowSize: .large,
                selectedTab: .constant(PreviewTab.first)
            ) { tab in
                VStack {
                    Text("Content for \(tab.rawValue)")
                        .font(AppTypography.body)
                }
            }
            .previewDisplayName("With Tabs")
        }

        enum PreviewTab: String, FeatureTab {
            case first = "First"
            case second = "Second"

            var id: String {
                rawValue
            }

            func localizedTitle(_ localization: LocalizationManager) -> String {
                rawValue
            }
        }
    }
#endif
