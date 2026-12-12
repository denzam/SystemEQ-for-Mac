//
//  BlackHoleSetupAssistant.swift
//  SystemEQ for Mac
//
//  Setup wizard for BlackHole installation and configuration
//  Guides users through the complete setup process
//

import AppKit
import AVFoundation
import Combine
import CoreAudio
import SwiftUI

// Import LocalizationManager
import Foundation

// MARK: - Setup Assistant Coordinator

@MainActor
class SetupAssistantCoordinator: ObservableObject {
    @Published var isPresented = false
    @Published var currentStep: SetupStep = .welcome
    @Published var blackHoleInstalled = false
    @Published var systemOutputConfigured = false
    @Published var testPassed = false
    @Published var testPassedSessionID: UUID?

    /// Use @MainActor to ensure thread-safe access to shared instance
    @MainActor static let shared = SetupAssistantCoordinator()

    enum SetupStep: Int, CaseIterable {
        case welcome
        case checkBlackHole
        case installBlackHole
        case configureOutput
        case testAudio
        case complete

        var title: LocalizedString {
            switch self {
            case .welcome: .welcomeTitle
            case .checkBlackHole: .systemDiagnostics
            case .installBlackHole: .installBlackHole
            case .configureOutput: .configureSystemAudio
            case .testAudio: .testAudioRouting
            case .complete: .setupComplete
            }
        }

        var localizedTitle: String {
            LocalizationManager.shared.localized(title)
        }
    }

    private init() {}

    func startSetup() {
        currentStep = .welcome
        testPassed = false
        testPassedSessionID = nil
        isPresented = true
    }

    var canAdvance: Bool {
        if currentStep == .testAudio {
            return testPassed && testPassedSessionID == AudioRouter.shared.routingSessionID
        }
        if currentStep == .checkBlackHole, !requiresBlackHole {
            return AudioRouter.shared.hasEligibleSelectedOutput
        }
        return true
    }

    func nextStep() {
        guard canAdvance else { return }
        if currentStep == .checkBlackHole, !requiresBlackHole {
            currentStep = .testAudio
            testPassed = false
            testPassedSessionID = nil
            return
        }
        if currentStep == .checkBlackHole, requiresBlackHole, blackHoleInstalled {
            currentStep = .configureOutput
            return
        }
        if let nextStep = SetupStep(rawValue: currentStep.rawValue + 1) {
            currentStep = nextStep
            if currentStep == .testAudio {
                testPassed = false
                testPassedSessionID = nil
            }
        }
    }

    func previousStep() {
        if currentStep == .testAudio, !requiresBlackHole {
            currentStep = .checkBlackHole
            testPassed = false
            testPassedSessionID = nil
            return
        }
        if currentStep == .configureOutput, requiresBlackHole, blackHoleInstalled {
            currentStep = .checkBlackHole
            return
        }
        if let prevStep = SetupStep(rawValue: currentStep.rawValue - 1) {
            currentStep = prevStep
            if currentStep == .testAudio {
                testPassed = false
                testPassedSessionID = nil
            }
        }
    }

    var requiresBlackHole: Bool {
        if #unavailable(macOS 14.4) { return true }
        return AudioRouter.shared.backendPreference == .blackHole
    }

    func checkBlackHoleStatus() async {
        blackHoleInstalled = AudioRouter.shared.blackHoleDetected
    }

    func checkSystemOutputStatus() async {
        let currentOutput = await AudioRouter.shared.getCurrentSystemOutput()
        systemOutputConfigured = currentOutput?.name.lowercased().contains("blackhole") ?? false
    }
}

// MARK: - Setup Assistant View

struct BlackHoleSetupAssistantView: View {
    @StateObject private var coordinator = SetupAssistantCoordinator.shared
    @ObservedObject private var audioRouter = AudioRouter.shared
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var localization: LocalizationManager

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(coordinator.currentStep.localizedTitle)
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
                Button(localization.localized(.cancel)) {
                    dismiss()
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Content
            ScrollView {
                Group {
                    switch coordinator.currentStep {
                    case .welcome:
                        WelcomeStepView()
                    case .checkBlackHole:
                        CheckBlackHoleStepView()
                    case .installBlackHole:
                        InstallBlackHoleStepView()
                    case .configureOutput:
                        ConfigureOutputStepView()
                    case .testAudio:
                        TestAudioStepView()
                    case .complete:
                        CompleteStepView()
                    }
                }
                .padding()
            }

            Divider()

            // Footer
            HStack {
                if coordinator.currentStep != .welcome {
                    Button(localization.localized(.back)) {
                        coordinator.previousStep()
                    }
                }

                Spacer()

                Button(coordinator.currentStep == .complete ? localization.localized(.close) : localization
                    .localized(.next)) {
                        if coordinator.currentStep == .complete {
                            dismiss()
                        } else {
                            coordinator.nextStep()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!coordinator.canAdvance)
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .frame(width: 600, height: 500)
    }
}

// MARK: - Step 1: Welcome

struct WelcomeStepView: View {
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.blue.gradient)
                .frame(maxWidth: .infinity)

            Text(localization.localized(.welcomeTitle))
                .font(.title)
                .fontWeight(.bold)
                .frame(maxWidth: .infinity)

            Text(localization.localized(.welcomeSubtitle))
                .font(.headline)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)

            Divider()
                .padding(.vertical)

            VStack(alignment: .leading, spacing: 16) {
                FeatureRow(
                    icon: "waveform.path.ecg",
                    title: localization.localized(.autoeqPresets),
                    description: localization.localized(.featureAutoEQSubtitle)
                )

                FeatureRow(
                    icon: "speaker.wave.3.fill",
                    title: localization.localized(.mainSubtitle),
                    description: localization.localized(.calibrationSubtitle)
                )

                FeatureRow(
                    icon: "lock.shield.fill",
                    title: localization.localized(.privacyTitle),
                    description: localization.localized(.privacyDesc)
                )
            }

            Spacer()

            InfoBox(
                icon: "info.circle.fill",
                text: localization.localized(.welcomeDesc),
                color: .blue
            )
        }
    }
}

// MARK: - Step 2: Check BlackHole

struct CheckBlackHoleStepView: View {
    @StateObject private var coordinator = SetupAssistantCoordinator.shared
    @ObservedObject private var audioRouter = AudioRouter.shared
    @State private var isChecking = false
    @State private var microphoneAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(localization.localized(.checkingYourSystem))
                .font(.title2)
                .fontWeight(.semibold)

            Text(localization.localized(blackHoleRequirementKey))
                .foregroundColor(.secondary)

            Divider()

            VStack(spacing: 16) {
                CheckRow(
                    title: localization.localized(.installBlackHole),
                    status: coordinator.blackHoleInstalled ? .success : .pending,
                    description: coordinator.blackHoleInstalled
                        ? localization.localized(.installed)
                        : localization.localized(.notInstalled)
                )

                CheckRow(
                    title: localization.localized(.privacyTitle),
                    status: coordinator.requiresBlackHole
                        ? (microphoneAuthorized ? .success : .pending)
                        : .pending,
                    description: coordinator.requiresBlackHole
                        ? (microphoneAuthorized
                            ? localization.localized(.permissionGranted)
                            : localization.localized(.grantPermission))
                        : localization.localized(.nativePermissionDesc)
                )

                CheckRow(
                    title: localization.localized(.macOSVersion),
                    status: .success,
                    description: macOSVersionDescription
                )
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(8)

            Spacer()

            if !coordinator.requiresBlackHole, !audioRouter.hasEligibleSelectedOutput {
                InfoBox(
                    icon: "exclamationmark.triangle.fill",
                    text: localization.localized(.selectOutputBeforeSetup),
                    color: .orange
                )
            } else if !coordinator.requiresBlackHole {
                InfoBox(
                    icon: "info.circle.fill",
                    text: localization.localized(.blackHoleOptionalDesc),
                    color: .blue
                )
            } else if !coordinator.blackHoleInstalled {
                InfoBox(
                    icon: "exclamationmark.triangle.fill",
                    text: localization.localized(.blackHoleNotInstalledShort) + ". " + localization
                        .localized(.setupInstallNext),
                    color: .orange
                )
            } else {
                InfoBox(
                    icon: "checkmark.circle.fill",
                    text: localization.localized(.installed) + "! " + localization
                        .localized(.setupConfigureNext),
                    color: .green
                )
            }
        }
        .onAppear {
            microphoneAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            Task { @MainActor in
                await coordinator.checkBlackHoleStatus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            microphoneAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            Task { @MainActor in
                await coordinator.checkBlackHoleStatus()
            }
        }
        .onChange(of: audioRouter.blackHoleDetected) { _ in
            Task { @MainActor in
                await coordinator.checkBlackHoleStatus()
            }
        }
    }

    private var macOSVersionDescription: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion)"
    }

    private var blackHoleRequirementKey: LocalizedString {
        coordinator.requiresBlackHole ? .systemeqRequiresBlackHole : .blackHoleOptionalDesc
    }
}

// MARK: - Step 3: Install BlackHole

struct InstallBlackHoleStepView: View {
    @StateObject private var coordinator = SetupAssistantCoordinator.shared
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var homebrewCommandCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(localization.localized(.installBlackHole))
                .font(.title2)
                .fontWeight(.semibold)

            Text(localization.localized(.blackHoleFreeOpenSource))
                .foregroundColor(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 16) {
                Text(localization.localized(.whatIsBlackHole))
                    .font(.headline)

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(localization.localized(.freeOpenSource))
                            .fontWeight(.medium)
                        Text(localization.localized(.blackHoleLicense))
                            .font(AppTypography.label)
                            .foregroundColor(.secondary)
                    }
                }

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(localization.localized(.safeTrusted))
                            .fontWeight(.medium)
                        Text(localization.localized(.usedByThousands))
                            .font(AppTypography.label)
                            .foregroundColor(.secondary)
                    }
                }

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(localization.localized(.easyToUninstall))
                            .fontWeight(.medium)
                        Text(localization.localized(.canBeRemovedAnytime))
                            .font(AppTypography.label)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(8)

            VStack(alignment: .leading, spacing: 12) {
                Text(localization.localized(.installationSteps))
                    .font(.headline)

                StepRow(number: 1, text: localization.localized(.download) + " BlackHole below")
                StepRow(number: 2, text: localization.localized(.blackHolePkgOfficialSite))
                StepRow(number: 3, text: localization.localized(.blackHoleRunInstaller))
                StepRow(number: 4, text: "Return here and click '" + localization.localized(.next) + "'")
            }

            Spacer()

            if BlackHoleInstaller.isHomebrewAvailable() {
                VStack(spacing: 10) {
                    Text(localization.localized(.homebrewDetected))
                        .font(AppTypography.label)
                        .foregroundColor(.secondary)
                    HStack(spacing: 12) {
                        Button(action: copyHomebrewCommand) {
                            Label(localization.localized(.copyHomebrewCommand), systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)

                        Button(action: downloadBlackHole) {
                            Label("Download .pkg instead", systemImage: "arrow.down.circle")
                        }
                        .controlSize(.large)
                    }
                    if homebrewCommandCopied {
                        Text(localization.localized(.homebrewCommandCopied))
                            .font(AppTypography.label)
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
            } else {
                HStack(spacing: 12) {
                    Button(action: downloadBlackHole) {
                        Label(
                            localization.localized(.download) + " BlackHole v" + AppConstants.BlackHole.bundledVersion,
                            systemImage: "arrow.down.circle.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button("View on GitHub") {
                        openBlackHoleGitHub()
                    }
                    .controlSize(.large)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func downloadBlackHole() {
        BlackHoleInstaller.openDirectDownload()
    }

    private func copyHomebrewCommand() {
        homebrewCommandCopied = BlackHoleInstaller.copyHomebrewCommand()
    }

    private func openBlackHoleGitHub() {
        guard let url = URL(string: AppConstants.URLs.blackHoleRepo) else { return }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Step 4: Configure Output

struct ConfigureOutputStepView: View {
    @StateObject private var coordinator = SetupAssistantCoordinator.shared
    @State private var currentOutput: String = "Unknown"
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(localization.localized(.configureSystemAudio))
                .font(.title2)
                .fontWeight(.semibold)

            Text(localization.localized(.setBlackHoleAsSystemOutput))
                .foregroundColor(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 16) {
                Text(localization.localized(.currentSystemOutput))
                    .font(.headline)

                HStack {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundColor(.blue)
                    Text(currentOutput)
                        .fontWeight(.medium)
                    Spacer()
                    if coordinator.systemOutputConfigured {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    }
                }
                .padding()
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(8)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text(localization.localized(.configurationSteps))
                    .font(.headline)

                StepRow(number: 1, text: "Click 'Open System Settings' below")
                StepRow(number: 2, text: "Go to Sound → " + localization.localized(.output))
                StepRow(number: 3, text: "Select 'BlackHole 2ch' from the list")
                StepRow(number: 4, text: "Return here and click '" + localization.localized(.refresh) + "'")
            }

            Spacer()

            InfoBox(
                icon: "exclamationmark.triangle.fill",
                text: "Important: You won't hear audio until SystemEQ is running with EQ " + localization
                    .localized(.active) + ".",
                color: .orange
            )

            HStack(spacing: 12) {
                Button(action: openSystemSettings) {
                    Label("Open System Settings", systemImage: "gear")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(localization.localized(.refresh) + " Status") {
                    refreshStatus()
                }
                .controlSize(.large)
            }
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            refreshStatus()
        }
    }

    private func openSystemSettings() {
        // Open Sound settings
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.sound") else { return }
        NSWorkspace.shared.open(url)
    }

    private func refreshStatus() {
        Task { @MainActor in
            await coordinator.checkSystemOutputStatus()
            if let output = await AudioRouter.shared.getCurrentSystemOutput() {
                currentOutput = output.name
            }
        }
    }
}

// MARK: - Step 5: Test Audio

struct TestAudioStepView: View {
    @StateObject private var coordinator = SetupAssistantCoordinator.shared
    @ObservedObject private var audioRouter = AudioRouter.shared
    @State private var isTestingAudio = false
    @State private var testResult: TestResult?
    @State private var testTask: Task<Void, Never>?
    @State private var activeTestOwner: UUID?
    @State private var testSessionID: UUID?
    @ObservedObject private var localization = LocalizationManager.shared

    enum TestResult {
        case success
        case noAudio
        case error(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(localization.localized(.testAudioRouting))
                .font(.title2)
                .fontWeight(.semibold)

            Text(localization.localized(.setupTestIntro))
                .foregroundColor(.secondary)

            Divider()

            VStack(spacing: 16) {
                if let result = testResult {
                    switch result {
                    case .success:
                        InfoBox(
                            icon: "checkmark.circle.fill",
                            text: localization.localized(.setupTestToneOutputOnly),
                            color: .green
                        )
                    case .noAudio:
                        InfoBox(
                            icon: "exclamationmark.triangle.fill",
                            text: localization.localized(.setupNoAudio),
                            color: .orange
                        )
                    case let .error(message):
                        InfoBox(
                            icon: "xmark.circle.fill",
                            text: String(format: localization.localized(.setupError), message),
                            color: .red
                        )
                    }
                }

                Button(action: runAudioTest) {
                    Label(
                        isTestingAudio ? localization.localized(.setupTesting) : localization.localized(.testTone),
                        systemImage: "play.circle.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isTestingAudio)
                .frame(maxWidth: .infinity)
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(8)

            VStack(alignment: .leading, spacing: 12) {
                Text(localization.localized(.troubleshooting))
                    .font(.headline)

                TroubleshootRow(
                    icon: "speaker.slash.fill",
                    text: localization.localized(.noSoundQuestion),
                    solution: localization.localized(.setupNoSoundSolution)
                )

                TroubleshootRow(
                    icon: "exclamationmark.triangle.fill",
                    text: localization.localized(.distortedAudioQuestion),
                    solution: localization.localized(.setupDistortedSolution)
                )

                TroubleshootRow(
                    icon: "arrow.clockwise",
                    text: localization.localized(.stillNotWorkingQuestion),
                    solution: localization.localized(.setupStillNotWorkingSolution)
                )
            }

            Spacer()
        }
        .onDisappear { invalidateTest() }
        .onChange(of: audioRouter.activeBackend) { _ in invalidateTest() }
        .onChange(of: audioRouter.isRoutingActive) { _ in invalidateTest() }
        .onChange(of: audioRouter.routingSessionID) { _ in invalidateTest() }
    }

    private func runAudioTest() {
        testTask?.cancel()
        testTask = nil
        activeTestOwner = nil
        isTestingAudio = false
        testResult = nil
        coordinator.testPassed = false
        coordinator.testPassedSessionID = nil

        guard AudioRouter.shared.isRoutingActive else {
            testResult = .error(localization.localized(.testToneRequiresEQ))
            return
        }

        let owner = UUID()
        activeTestOwner = owner
        testSessionID = audioRouter.routingSessionID
        isTestingAudio = true
        guard CoreAudioEngine.shared.startTestToneIfIdle(440, owner: owner) else {
            activeTestOwner = nil
            isTestingAudio = false
            testResult = .error(localization.localized(.setupTestToneBusy))
            return
        }

        testTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, activeTestOwner == owner else { return }
            guard let sessionID = testSessionID, sessionID == audioRouter.routingSessionID else {
                _ = CoreAudioEngine.shared.finishTestTone(owner: owner)
                isTestingAudio = false
                activeTestOwner = nil
                testSessionID = nil
                testResult = .error(localization.localized(.setupTestToneInterrupted))
                return
            }
            guard let observed = CoreAudioEngine.shared.finishTestTone(owner: owner) else {
                isTestingAudio = false
                activeTestOwner = nil
                testSessionID = nil
                testResult = .error(localization.localized(.setupTestToneInterrupted))
                return
            }
            isTestingAudio = false
            activeTestOwner = nil
            testSessionID = nil
            if observed {
                testResult = .success
                coordinator.testPassed = true
                coordinator.testPassedSessionID = sessionID
            } else {
                testResult = .noAudio
            }
        }
    }

    private func invalidateTest() {
        testTask?.cancel()
        testTask = nil
        if let owner = activeTestOwner {
            CoreAudioEngine.shared.stopTestTone(owner: owner)
        }
        activeTestOwner = nil
        testSessionID = nil
        isTestingAudio = false
        testResult = nil
        coordinator.testPassed = false
        coordinator.testPassedSessionID = nil
    }
}

// MARK: - Step 6: Complete

struct CompleteStepView: View {
    @StateObject private var coordinator = SetupAssistantCoordinator.shared
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green.gradient)
                .frame(maxWidth: .infinity)

            Text(localization.localized(.setupComplete))
                .font(.title)
                .fontWeight(.bold)
                .frame(maxWidth: .infinity)

            Text(localization.localized(.setupStepsCompleted))
                .font(.headline)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)

            Divider()
                .padding(.vertical)

            VStack(alignment: .leading, spacing: 16) {
                NextStepRow(
                    icon: "waveform.path.ecg",
                    title: localization.localized(.autoEQImport),
                    description: "Load headphone correction profiles"
                )

                NextStepRow(
                    icon: "gearshape.fill",
                    title: localization.localized(.configureSystemAudio),
                    description: "Set launch at login and other preferences"
                )
            }

            Spacer()

            InfoBox(
                icon: "lightbulb.fill",
                text: "Tip: Keep SystemEQ running in the background for continuous audio processing.",
                color: .blue
            )
        }
    }
}

// MARK: - Helper Views

struct FeatureRow: View {
    let icon: String
    let title: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.blue.gradient)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .fontWeight(.medium)
                Text(description)
                    .font(AppTypography.label)
                    .foregroundColor(.secondary)
            }
        }
    }
}

struct CheckRow: View {
    let title: String
    let status: Status
    let description: String

    enum Status {
        case pending
        case success
        case error

        var icon: String {
            switch self {
            case .pending: "circle"
            case .success: "checkmark.circle.fill"
            case .error: "xmark.circle.fill"
            }
        }

        var color: Color {
            switch self {
            case .pending: .secondary
            case .success: .green
            case .error: .red
            }
        }
    }

    var body: some View {
        HStack {
            Image(systemName: status.icon)
                .foregroundColor(status.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .fontWeight(.medium)
                Text(description)
                    .font(AppTypography.label)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }
}

struct StepRow: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(AppTypography.label)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(.blue))

            Text(text)
                .foregroundColor(.primary)
        }
    }
}

struct TroubleshootRow: View {
    let icon: String
    let text: String
    let solution: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(.orange)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .fontWeight(.medium)
                Text(solution)
                    .font(AppTypography.label)
                    .foregroundColor(.secondary)
            }
        }
    }
}

struct NextStepRow: View {
    let icon: String
    let title: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.blue.gradient)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .fontWeight(.medium)
                Text(description)
                    .font(AppTypography.label)
                    .foregroundColor(.secondary)
            }
        }
    }
}

struct InfoBox: View {
    let icon: String
    let text: String
    let color: Color

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(color)
            Text(text)
                .font(.callout)
                .foregroundColor(.primary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.1))
        .cornerRadius(8)
    }
}

// MARK: - Extension for AudioRouter

extension AudioRouter {
    func getCurrentSystemOutput() async -> AudioDevice? {
        // Get device data on background thread
        let deviceData = await withCheckedContinuation { (continuation: CheckedContinuation<
            (deviceID: AudioDeviceID, deviceName: String)?,
            Never
        >) in
            Task.detached {
                var propertyAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )

                var deviceID: AudioDeviceID = 0
                var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)

                let status = AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &propertyAddress,
                    0,
                    nil,
                    &dataSize,
                    &deviceID
                )

                if status != noErr || deviceID == 0 {
                    continuation.resume(returning: nil)
                    return
                }

                // Get device name
                var nameAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceNameCFString,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )

                var name: Unmanaged<CFString>?
                var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>>.size)

                let nameStatus = withUnsafeMutablePointer(to: &name) { pointer in
                    AudioObjectGetPropertyData(
                        deviceID,
                        &nameAddr,
                        0,
                        nil,
                        &nameSize,
                        pointer
                    )
                }

                guard nameStatus == noErr, let deviceName = name?.takeRetainedValue() else {
                    continuation.resume(returning: nil)
                    return
                }

                continuation.resume(returning: (deviceID: deviceID, deviceName: deviceName as String))
            }
        }

        // Create AudioDevice on the calling actor (usually MainActor)
        guard let data = deviceData else { return nil }
        return AudioDevice(
            id: data.deviceID,
            name: data.deviceName,
            uid: "\(data.deviceID)",
            isInput: false,
            isOutput: true
        )
    }
}
