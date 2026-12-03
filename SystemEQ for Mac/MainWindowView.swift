//
//  MainWindowView.swift
//  SystemEQ for Mac
//
//  Main application window with feature navigation
//  Displays glass card UI with feature buttons for accessing different app sections
//  Handles welcome screen and setup flow integration
//

import AppKit
import Combine
import SwiftUI

struct MainWindowView: View {
    @EnvironmentObject var featureRegistry: FeatureRegistry
    @EnvironmentObject var localizationManager: LocalizationManager
    @Environment(\.openWindow) private var openWindow

    @AppStorage("hasCompletedSetup") private var hasCompletedSetup: Bool = false

    var body: some View {
        GlassCard(topCornersOnly: true) {
            VStack(alignment: .center, spacing: 0) {
                // Header
                VStack(alignment: .center, spacing: AppSpacing.xs) {
                    CrossfadeText(.mainWindowTitle, localization: localizationManager)
                        .font(.system(size: 27, weight: .bold))
                        .foregroundColor(AppColors.primary)
                        .viceNeonHeading()

                    CrossfadeText(.mainSubtitle, localization: localizationManager)
                        .font(.system(size: 16, weight: .regular))
                        .foregroundColor(AppColors.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, AppSpacing.xl)
                .padding(.top, 20)
                .padding(.bottom, AppSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .center)

                // AppDivider() // Not needed on glass

                // Features List
                VStack(spacing: AppSpacing.sm) {
                    ForEach(featureRegistry.ordered()
                        .filter { $0.id != .phoneMicCalibration && $0.id != .qrCalibrationSession
                        }) { (feature: Feature) in
                            FeatureButton(
                                title: localizedTitle(for: feature.id),
                                icon: iconForFeature(feature.id),
                                subtitle: subtitleForFeature(feature.id)
                            ) {
                                if !WindowCoordinator.shared.focus(id: feature.id.rawValue) {
                                    openWindow(id: feature.id.rawValue)
                                }
                            }
                        }
                }
                .frame(maxWidth: 290)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, AppSpacing.xl)
                .padding(.top, AppSpacing.xs)
                .padding(.bottom, 20)
            }
            // Welcome Wizard is handled by sheet presentation now
        }
        .frame(width: 460, height: 640, alignment: .top)
        .background {
            ThemedWindowBackground(scene: .main)
        }
        .applyAppTheme()
        .shadow(color: .black.opacity(0.2), radius: 24, x: 0, y: 8)
        .blurOnLanguageChange()
        .onAppear {
            if !hasCompletedSetup {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    WelcomeWindowController.shared.showWelcome()
                }
            }
        }
    }

    private func iconForFeature(_ featureId: FeatureID) -> String {
        switch featureId {
        case .calibration: "waveform.path"
        case .subjectiveRoomTuning: "ear.and.waveform"
        case .resonanceFinder: "waveform.path.ecg"
        case .autoeq: "headphones"
        case .personalized: "brain.head.profile"
        case .phoneMicCalibration: "qrcode.viewfinder"
        case .qrCalibrationSession: "qrcode"
        case .routing: "arrow.triangle.branch"
        case .settings: "gearshape"
        case .visualizer: "waveform"
        }
    }

    private func subtitleForFeature(_ featureId: FeatureID) -> String {
        switch featureId {
        case .calibration: localizationManager.localized(.featureCalibrationSubtitle)
        case .subjectiveRoomTuning: localizationManager.localized(.subjectiveRoomTuningDesc)
        case .resonanceFinder: localizationManager.localized(.resonanceFinderSubtitle)
        case .autoeq: localizationManager.localized(.featureAutoEQSubtitle)
        case .personalized: localizationManager.localized(.personalizedHearingProfile)
        case .phoneMicCalibration: localizationManager.localized(.phoneMicCalibrationSubtitle)
        case .qrCalibrationSession: localizationManager.localized(.qrCalibrationDesc)
        case .routing: localizationManager.localized(.featureRoutingSubtitle)
        case .settings: localizationManager.localized(.featureSettingsSubtitle)
        case .visualizer: localizationManager.localized(.featureVisualizerSubtitle)
        }
    }

    private func localizedTitle(for featureId: FeatureID) -> String {
        switch featureId {
        case .calibration:
            localizationManager.localized(.calibration)
        case .subjectiveRoomTuning:
            localizationManager.localized(.subjectiveRoomTuning)
        case .resonanceFinder:
            localizationManager.localized(.resonanceFinder)
        case .autoeq:
            localizationManager.localized(.autoeqPresets)
        case .personalized:
            localizationManager.localized(.personalized)
        case .phoneMicCalibration:
            localizationManager.localized(.phoneMicCalibrationTitle)
        case .qrCalibrationSession:
            localizationManager.localized(.qrCalibrationTitle)
        case .routing:
            localizationManager.localized(.routing)
        case .settings:
            localizationManager.localized(.settingsTitle)
        case .visualizer:
            localizationManager.localized(.visualizer)
        }
    }
}

// MARK: - Window Drag Area

struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragAreaView {
        WindowDragAreaView()
    }

    func updateNSView(_ nsView: WindowDragAreaView, context: Context) {}
}

class WindowDragAreaView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Приймати кліки навіть коли вікно не активне
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    // Ключове: повертаємо self щоб view приймав hit testing
    override func hitTest(_ point: NSPoint) -> NSView? {
        self
    }

    override var mouseDownCanMoveWindow: Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
