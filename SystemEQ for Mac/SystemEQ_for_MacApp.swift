//
//  SystemEQ_for_MacApp.swift
//  SystemEQ for Mac
//
//  Created by Denys Zamorniak on 07/10/25.
//

import AVFoundation
import Foundation
import SwiftUI

nonisolated enum TestHostRuntime {
    static let isActive = detect(environment: ProcessInfo.processInfo.environment)

    static func detect(environment: [String: String]) -> Bool {
        ["SYSTEMEQ_TEST_HOST", "XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
            .contains { environment[$0] != nil }
    }
}

// MARK: - App Startup

/// Стартовий сценарій: скан пристроїв → перевірка доступу → відновлення стану EQ.
/// Викликається з двох місць (applicationDidFinishLaunching і .task головного
/// вікна), виконується лише раз — головне вікно при старті може й не з'явитись.
@MainActor
enum AppStartup {
    private static var hasRun = false

    private static func recordStartupRestore(
        _ startupMode: EQStartupMode,
        saved: PresetPersistence.PlaybackState?,
        result: String
    ) {
        var details: [String: String] = [
            "startupMode": startupMode.rawValue,
            "result": result,
            "eqWasEnabled": UserDefaults.standard.bool(forKey: "eqWasEnabled") ? "true" : "false",
            "outputUID": AudioRouter.shared.selectedOutputDevice?.uid ?? "none"
        ]
        if let saved {
            details["mode"] = saved.mode.rawValue
            details["preampDB"] = String(format: "%.1f", saved.preamp)
            details["maxGainDB"] = String(format: "%.1f", saved.gains.max() ?? 0)
            details["minGainDB"] = String(format: "%.1f", saved.gains.min() ?? 0)
            details["activeBands"] = "\(saved.gains.filter { abs($0) >= 0.01 }.count)"
            details["direct"] = saved.directFilters != nil ? "true" : "false"
        }
        DiagnosticEventStore.shared.record("preset.restore.startup", details: details)
    }

    static func run() async {
        guard !hasRun, !TestHostRuntime.isActive else { return }
        hasRun = true

        // First, perform the async device scan to ensure the list is ready.
        dlog("Scanning for audio devices...", category: .routing)
        await AudioRouter.shared.refreshDevices()
        dlog("Device scan complete", category: .routing)

        // Check status but DO NOT request access immediately (let WelcomeView do it)
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            dlog("Audio access not authorized - waiting for user setup", level: .warning, category: .audio)
        } else {
            dlog("Audio access authorized", category: .audio)
        }

        // Listen for calibration activation hints
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name("ShowCalibrationActivationHint"),
            object: nil,
            queue: .main
        ) { _ in
            // Show alert about enabling EQ
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                NSAlert.show(
                    title: LocalizationManager.shared.localized(.calibrationActivatedTitle),
                    message: LocalizationManager.shared.localized(.calibrationActivatedMessage),
                    style: .informational
                )
            }
        }

        await restoreStartupState(
            engine: .shared,
            calibration: .shared,
            defaults: .standard,
            playbackState: PresetPersistence.loadPlaybackState()
        )

        // Issue #31: після відновлення — стежити за зміною пристрою виводу
        DevicePresetManager.shared.bind()

        // Now that devices are loaded, we can reliably check for BlackHole
        if AudioRouter.shared.blackHoleDetected {
            dlog("\(AppConstants.DeviceNames.blackHole) detected", category: .routing)
            dlog("Routing will enable when you toggle 'Enable EQ'", category: .routing)
        } else if #available(macOS 14.4, *), AudioRouter.shared.backendPreference != .blackHole {
            dlog(
                "\(AppConstants.DeviceNames.blackHole) not detected - Native capture is available",
                category: .routing
            )
        } else {
            dlog(
                "\(AppConstants.DeviceNames.blackHole) not detected - please install for the selected BlackHole backend",
                level: .warning,
                category: .routing
            )
        }
    }

    static func restoreStartupState(
        engine: AudioEngine,
        calibration: CalibrationEngine,
        defaults: UserDefaults,
        playbackState saved: PresetPersistence.PlaybackState?
    ) async {
        // Apply startup behavior based on user settings
        let startupModeRaw = defaults.string(forKey: "eqStartupMode") ?? EQStartupMode
            .restoreLastState.rawValue
        let startupMode = EQStartupMode(rawValue: startupModeRaw) ?? .restoreLastState

        if startupMode == .restoreLastState {
            // 🔧 FIX: Restore preset values to UI WITHOUT applying filters
            // Filters will be created only when user enables EQ
            if let saved {
                engine.restorePlayback(saved, sync: false)
            }

            let enabledIntent = engine.enabledIntentRevision
            let restoredCalibration = await calibration.restoreActiveProfile(for: startupMode)
            guard engine.enabledIntentRevision == enabledIntent else { return }
            if saved != nil || restoredCalibration {
                // Restore EQ enabled state
                let wasEnabled = defaults.bool(forKey: "eqWasEnabled")
                var result = "disabled"
                if wasEnabled {
                    if engine.setEnabled(true, persistState: false) {
                        result = "enabled"
                        dlog("Restored last state: preset + EQ enabled", category: .preset)
                    } else {
                        result = "enableFailed"
                        dlog("Preset restored, but EQ routing could not start", level: .warning, category: .preset)
                    }
                } else if calibration.activeProfile == nil || restoredCalibration {
                    // EQ disabled - values loaded to UI but NO filters created
                    engine.setEnabled(false, persistState: false)
                    dlog(
                        "Restored last state: preset loaded to UI, EQ disabled (no filters)",
                        category: .preset
                    )
                }
                recordStartupRestore(startupMode, saved: saved, result: result)
            } else {
                recordStartupRestore(startupMode, saved: nil, result: "noSavedState")
            }
        } else if startupMode == .restorePresetOnly {
            // Load preset but keep EQ disabled
            if let saved {
                engine.restorePlayback(saved, sync: false)
            }
            let enabledIntent = engine.enabledIntentRevision
            let restoredCalibration = await calibration.restoreActiveProfile(for: startupMode)
            guard engine.enabledIntentRevision == enabledIntent else { return }
            if saved != nil || restoredCalibration, calibration.activeProfile == nil || restoredCalibration {
                // Keep EQ disabled - NO filters created
                engine.setEnabled(false, persistState: false)
                dlog(
                    "Restored preset to UI but EQ is disabled (no filters, user must enable manually)",
                    category: .preset
                )
                recordStartupRestore(startupMode, saved: saved, result: "disabled")
            } else {
                recordStartupRestore(startupMode, saved: nil, result: "noSavedState")
            }
        } else if startupMode == .startClean {
            // Start with flat EQ and disabled
            engine.setEnabled(false, persistState: false)
            dlog("Started clean - no preset loaded, EQ disabled", category: .preset)
            recordStartupRestore(startupMode, saved: nil, result: "startClean")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let isTestHost: Bool
    private let launchAction: (() -> Void)?
    private let terminationAction: (() -> Void)?
    var openMainWindow: (() -> Void)?

    override init() {
        isTestHost = TestHostRuntime.isActive
        launchAction = nil
        terminationAction = nil
        super.init()
    }

    init(isTestHost: Bool, launch: @escaping () -> Void, terminate: @escaping () -> Void) {
        self.isTestHost = isTestHost
        launchAction = launch
        terminationAction = terminate
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !isTestHost else { return }
        if let launchAction {
            launchAction()
            return
        }
        DiagnosticEventStore.shared.startSession()
        _ = AppUpdateChecker.shared
        MainThreadHealthMonitor.shared.start()

        // Issue #30: опція «сховати з Dock» — лише menu-bar-режим
        if UserDefaults.standard.bool(forKey: "hideDockIcon") {
            NSApp.setActivationPolicy(.accessory)
        }

        StatusItemController.shared.install()

        // Застосувати іконку для поточної мови (Dock, App Switcher)
        AppIconManager.shared.applyIcon(for: LocalizationManager.shared.currentLanguage)

        // Логін-айтем може стартувати без жодного вікна — тоді .task головного
        // вікна не виконається, і відновлення EQ не мало б звідки запуститись.
        Task { await AppStartup.run() }

        guard !UserDefaults.standard.bool(forKey: "hasCompletedSetup") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            WelcomeWindowController.shared.showWelcome()
        }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        guard !isTestHost else { return false }
        guard let openMainWindow else { return true }
        openMainWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTestHost else { return .terminateNow }
        if let terminationAction {
            terminationAction()
            return .terminateNow
        }
        MainThreadHealthMonitor.shared.stop()
        // While EQ routing is active the system default output is BlackHole.
        // Restore the real output device before quitting, otherwise the user is
        // left with no sound until they fix it manually in System Settings.
        // AudioObjectSetPropertyData is synchronous, so .terminateNow is safe.
        AudioEngine.shared.persistCurrentPlaybackState()
        CalibrationEngine.shared.flushProfileWrites()
        if AudioRouter.shared.isRoutingOwned {
            AudioRouter.shared.disableEQRouting(persistEnabledState: false)
        }
        ProjectMHelperClient.shared.stop()
        DiagnosticEventStore.shared.finishSession()
        return .terminateNow
    }
}

@main
enum SystemEQEntryPoint {
    static func main() {
        if TestHostRuntime.isActive {
            IsolatedTestHostApp.main()
        } else {
            SystemEQ_for_MacApp.main()
        }
    }
}

private struct IsolatedTestHostApp: App {
    var body: some Scene {
        Settings { EmptyView() }
    }
}

struct SystemEQ_for_MacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var featureRegistry = FeatureRegistry.shared
    @StateObject private var audioRouter = AudioRouter.shared
    @StateObject private var audioEngine = AudioEngine.shared
    @StateObject private var localizationManager = LocalizationManager.shared

    init() {
        #if DEBUG
            if !TestHostRuntime.isActive {
                EQDatabaseDiagnostics.run()
            }
        #endif
        if !TestHostRuntime.isActive {
            WindowTitleManager.shared.setupObserver()
        }
    }

    var body: some Scene {
        let _ = appDelegate.openMainWindow = { [openWindow] in openWindow(id: "main") }
        Window("SystemEQ", id: "main") {
            MainWindowView()
                .environmentObject(featureRegistry)
                .environmentObject(localizationManager)
                .environmentObject(audioRouter)
                .environmentObject(audioEngine)
                .background(WindowAccessor(id: "main", localizationKey: .mainWindowTitle))
                .dynamicWindowTitle(id: "main", key: .mainWindowTitle)
                .task {
                    // Дублює виклик з applicationDidFinishLaunching — AppStartup.run()
                    // виконується лише раз, хто перший встиг.
                    await AppStartup.run()
                }
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("Calibration", id: FeatureID.calibration.rawValue) {
            CalibrationView()
                .environmentObject(localizationManager)
                .background(WindowAccessor(id: FeatureID.calibration.rawValue, localizationKey: .calibration))
                .frame(width: 900, height: 650)
                .dynamicWindowTitle(id: FeatureID.calibration.rawValue, key: .calibration)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("Subjective Room Tuning", id: FeatureID.subjectiveRoomTuning.rawValue) {
            Group {
                if featureRegistry.isEnabled(.subjectiveRoomTuning) {
                    SubjectiveRoomTuningView()
                        .environmentObject(localizationManager)
                        .background(WindowAccessor(
                            id: FeatureID.subjectiveRoomTuning.rawValue,
                            localizationKey: .subjectiveRoomTuning
                        ))
                        .frame(width: 900, height: 650)
                        .dynamicWindowTitle(id: FeatureID.subjectiveRoomTuning.rawValue, key: .subjectiveRoomTuning)
                } else {
                    Text(localizationManager.localized(.featureDisabled))
                        .font(AppTypography.body)
                        .foregroundColor(.secondary)
                        .frame(width: 900, height: 650)
                }
            }
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("Resonance Finder", id: FeatureID.resonanceFinder.rawValue) {
            Group {
                if featureRegistry.isEnabled(.resonanceFinder) {
                    ResonanceFinderView()
                        .environmentObject(localizationManager)
                        .background(WindowAccessor(
                            id: FeatureID.resonanceFinder.rawValue,
                            localizationKey: .resonanceFinder
                        ))
                        .frame(width: 900, height: 650)
                        .dynamicWindowTitle(id: FeatureID.resonanceFinder.rawValue, key: .resonanceFinder)
                } else {
                    Text(localizationManager.localized(.featureDisabled))
                        .font(AppTypography.body)
                        .foregroundColor(.secondary)
                        .frame(width: 900, height: 650)
                }
            }
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("AutoEQ Presets", id: FeatureID.autoeq.rawValue) {
            AutoEQView()
                .environmentObject(localizationManager)
                .environmentObject(audioEngine)
                .background(WindowAccessor(id: FeatureID.autoeq.rawValue, localizationKey: .autoEQTitle))
                .frame(width: 900, height: 650)
                .dynamicWindowTitle(id: FeatureID.autoeq.rawValue, key: .autoEQTitle)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("Personalized", id: FeatureID.personalized.rawValue) {
            Group {
                if featureRegistry.isEnabled(.personalized) {
                    PersonalizedCalibrationView()
                        .environmentObject(localizationManager)
                        .background(WindowAccessor(
                            id: FeatureID.personalized.rawValue,
                            localizationKey: .personalized
                        ))
                        .frame(width: 900, height: 650)
                        .dynamicWindowTitle(id: FeatureID.personalized.rawValue, key: .personalized)
                } else {
                    Text(localizationManager.localized(.featureDisabled))
                        .font(AppTypography.body)
                        .foregroundColor(.secondary)
                        .frame(width: 900, height: 650)
                }
            }
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("Routing", id: FeatureID.routing.rawValue) {
            RoutingView()
                .environmentObject(localizationManager)
                .environmentObject(audioRouter)
                .environmentObject(CoreAudioEngine.shared)
                .background(WindowAccessor(id: FeatureID.routing.rawValue, localizationKey: .routing))
                .frame(width: 720, height: 650)
                .dynamicWindowTitle(id: FeatureID.routing.rawValue, key: .routing)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("Settings", id: FeatureID.settings.rawValue) {
            SettingsView()
                .environmentObject(localizationManager)
                .background(WindowAccessor(id: FeatureID.settings.rawValue, localizationKey: .settingsTitle))
                .frame(width: 820, height: 650)
                .dynamicWindowTitle(id: FeatureID.settings.rawValue, key: .settingsTitle)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)

        Window("Visualizer", id: FeatureID.visualizer.rawValue) {
            VisualizerView()
                .environmentObject(localizationManager)
                .background(WindowAccessor(id: FeatureID.visualizer.rawValue, localizationKey: .visualizer))
                .frame(width: 900, height: 650)
                .dynamicWindowTitle(id: FeatureID.visualizer.rawValue, key: .visualizer)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)
    }
}
