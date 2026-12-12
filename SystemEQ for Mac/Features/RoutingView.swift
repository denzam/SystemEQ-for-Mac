import AppKit
import AVFoundation
import Combine
import CoreAudio
import SwiftUI

struct RoutingView: View {
    @StateObject private var audioRouter = AudioRouter.shared
    @ObservedObject private var audioEngine = AudioEngine.shared
    @ObservedObject private var core = CoreAudioEngine.shared
    @ObservedObject private var nativeVolume = NativeVolumeControl.shared
    @StateObject private var localization = LocalizationManager.shared

    @State private var selectedTab: RoutingTab = .devices

    // Smoothed peak values for better visualization
    @State private var smoothedInputPeak: Float = 0.0
    @State private var smoothedOutputPeak: Float = 0.0
    @State private var meterCancellable: AnyCancellable?

    enum RoutingTab: String, CaseIterable, FeatureTab {
        case devices
        case checks

        var id: String {
            rawValue
        }

        var localizedKey: LocalizedString {
            switch self {
            case .devices: .devices
            case .checks: .status
            }
        }

        func localizedTitle(_ localization: LocalizationManager) -> String {
            localization.localized(localizedKey)
        }
    }

    var body: some View {
        FeatureWindowContainer(
            title: .routingTitle,
            subtitle: .routingDesc,
            windowSize: .compact,
            contentMaxWidth: 680,
            selectedTab: $selectedTab
        ) { tab in
            switch tab {
            case .devices:
                devicesSection
            case .checks:
                checksSection
            }
        }
        .onAppear {
            Task {
                await audioRouter.refreshDevices()
            }
            // ⚡ OPTIMIZED: Use Combine throttle at 20 FPS to reduce Main Thread load
            meterCancellable = Timer.publish(every: 1.0 / 20.0, on: .main, in: .common)
                .autoconnect()
                .sink { _ in
                    let smoothingFactor: Float = 0.3
                    smoothedInputPeak = Self.nextSmoothedPeak(
                        current: smoothedInputPeak,
                        incoming: core.inputPeakLevel,
                        smoothingFactor: smoothingFactor
                    )
                    smoothedOutputPeak = Self.nextSmoothedPeak(
                        current: smoothedOutputPeak,
                        incoming: core.outputPeakLevel,
                        smoothingFactor: smoothingFactor
                    )
                }
        }
        .onDisappear {
            meterCancellable?.cancel()
            meterCancellable = nil
        }
    }

    // MARK: - Devices Section

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            // System Output Management
            systemOutputCard

            audioBackendSection

            if audioRouter.routingStartFailed { routingFailureCard }

            if nativeVolume.isAvailable { nativeVolumeSection }

            // Output Device Selection
            deviceSelectionCard(
                title: localization.localized(.outputDevice),
                subtitle: localization.localized(.routingDesc),
                devices: audioRouter.outputDevices.filter(\.canBeProcessedOutput),
                selectedDevice: audioRouter.selectedOutputDevice,
                onSelect: { device in
                    audioRouter.selectOutputDevice(device)
                }
            )

            audioCaptureSection
        }
    }

    private var nativeVolumeSection: some View {
        VStack(alignment: .center, spacing: 12) {
            Text(localization.localized(.nativeVolumeTitle))
                .font(AppTypography.heading2)
            if nativeVolume.keyboardEnabled {
                Text(localization.localized(.nativeVolumeKeysActive))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Button(localization.localized(.nativeVolumeAllowKeys)) {
                    nativeVolume.requestKeyboardAccess()
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(AppSpacing.xl)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var audioBackendSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.audioBackend))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)

            Text(localization.localized(.audioBackendDesc))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)

            Picker("", selection: Binding(
                get: { audioRouter.backendPreference.rawValue },
                set: { rawValue in
                    guard let preference = AudioRoutingBackendPreference(rawValue: rawValue) else { return }
                    audioRouter.setBackendPreference(preference)
                }
            )) {
                Text(localization.localized(.audioBackendAutomatic))
                    .tag(AudioRoutingBackendPreference.automatic.rawValue)
                if #available(macOS 14.4, *) {
                    Text(localization.localized(.audioBackendNative))
                        .tag(AudioRoutingBackendPreference.native.rawValue)
                }
                Text(localization.localized(.audioBackendBlackHole))
                    .tag(AudioRoutingBackendPreference.blackHole.rawValue)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            HStack(spacing: 12) {
                Text(localization.localized(activeBackendKey))
                    .font(AppTypography.bodySmall)
                if core.isRunning {
                    Text(
                        Measurement(value: core.processingSampleRate, unit: UnitFrequency.hertz),
                        format: .measurement(width: .abbreviated, usage: .asProvided)
                    )
                    .font(AppTypography.bodySmall)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .foregroundColor(.primary)
            if #available(macOS 14.4, *), audioRouter.backendPreference != .blackHole {
                nativeBufferControls
            }
        }
        .multilineTextAlignment(.center)
        .padding(AppSpacing.xl)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private var nativeBufferControls: some View {
        let active = audioRouter.isRoutingActive && core.isRunning && audioRouter.activeBackend == .native
            ? audioRouter.nativeBufferApplication
            : nil
        return VStack(alignment: .leading, spacing: 6) {
            Picker(localization.localized(.nativeBufferSize), selection: Binding(
                get: { audioRouter.nativeBufferPreference },
                set: { audioRouter.setNativeBufferPreference($0) }
            )) {
                ForEach(NativeBufferPreference.allCases, id: \.self) { preference in
                    Text(preference.requestedFrames.map(String.init) ?? localization.localized(.audioBackendAutomatic))
                        .tag(preference)
                }
            }
            .pickerStyle(.menu)

            if let active {
                Text(active.frames > 0
                    ? localization.localizedString(for: .nativeBufferActual, Int(active.frames))
                    : localization.localized(.nativeBufferUnknown))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
            }

            if (active?.preference ?? .automatic) != audioRouter.nativeBufferPreference {
                Text(localization.localized(.nativeBufferNextStart))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
            } else if let active, let requested = active.preference.requestedFrames,
                      active.frames > 0, active.frames != requested {
                Text(localization.localized(.nativeBufferDifferentSize))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var activeBackendKey: LocalizedString {
        guard core.isRunning else { return .eqInactive }
        switch audioRouter.activeBackend {
        case .native: return .audioBackendNative
        case .blackHole: return .audioBackendBlackHole
        case .none: return .eqInactive
        }
    }

    // MARK: - Routing Failure Card

    private var routingFailureCard: some View {
        VStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(AppTypography.heading1)

            Text(localization.localized(.routingStartFailed))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                Button(localization.localized(.grantPermission)) {
                    if let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy"
                    ) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)

                Button(localization.localized(.openSystemSettings)) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.sound") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(AppSpacing.lg)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)
    }

    // MARK: - BlackHole Status Card

    private var blackHoleStatusCard: some View {
        VStack(alignment: .center, spacing: 12) {
            VStack(spacing: 8) {
                Image(systemName: audioRouter
                    .blackHoleDetected ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundColor(audioRouter.blackHoleDetected ? .green : .orange)
                    .font(AppTypography.heading1)

                VStack(spacing: 4) {
                    Text(localization.localized(.blackHole))
                        .font(AppTypography.heading2)
                    Text(audioRouter.blackHoleDetected ? localization.localized(.installed) : localization
                        .localized(.notInstalled))
                        .font(AppTypography.bodySmall)
                        .foregroundColor(.secondary)
                }
                .multilineTextAlignment(.center)

                if !audioRouter.blackHoleDetected {
                    Button(localization.localized(.download)) {
                        audioRouter.openBlackHoleDownload()
                    }
                    .font(AppTypography.body)
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            if !audioRouter.blackHoleDetected {
                Text(localization.localized(blackHoleGuidanceKey))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
        }
        .padding(AppSpacing.lg)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)
    }

    // MARK: - System Output Card

    private var systemOutputCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 8) {
                Image(systemName: "speaker.wave.3")
                    .foregroundColor(.blue)
                    .font(AppTypography.heading1)

                VStack(spacing: 4) {
                    Text(localization.localized(.systemOutput))
                        .font(AppTypography.heading2)
                    Text(localization.localized(.systemOutputDesc))
                        .font(AppTypography.bodySmall)
                        .foregroundColor(.secondary)
                }
                .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, alignment: .center)

            VStack(alignment: .leading, spacing: 12) {
                // Status indicator with refresh button
                ZStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Self.isEQActive(engine: core) ? Color.green : Color.gray)
                            .frame(width: 8, height: 8)
                        Text(localization.localized(Self.isEQActive(engine: core) ? .eqActive : .eqInactive))
                            .font(AppTypography.bodySmall)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)

                    HStack {
                        Spacer()
                        Button(action: {
                            Task {
                                await audioRouter.refreshDevices()
                            }
                        }) {
                            Label(localization.localized(.refresh), systemImage: "arrow.clockwise")
                                .font(AppTypography.bodySmall)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 12) {
                    // Main controls
                    Button(action: {
                        Self.setEQEnabled(true, engine: audioEngine)
                    }) {
                        Label(localization.localized(.enableEQ), systemImage: "waveform.circle.fill")
                            .font(AppTypography.body)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!audioRouter.canEnableRouting)

                    Button(action: {
                        Self.setEQEnabled(false, engine: audioEngine)
                    }) {
                        Label(localization.localized(.disableEQ), systemImage: "stop.circle")
                            .font(AppTypography.body)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
                .frame(maxWidth: .infinity, alignment: .center)

                Divider()

                // Test tone controls
                HStack {
                    Button(action: {
                        CoreAudioEngine.shared.startTestTone(440)
                    }) {
                        Label(localization.localized(.testTone), systemImage: "speaker.wave.2.fill")
                            .font(AppTypography.body)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!Self.isEQActive(engine: core))

                    Button(action: {
                        CoreAudioEngine.shared.stopTestTone()
                    }) {
                        Label(localization.localized(.stopTone), systemImage: "speaker.slash")
                            .font(AppTypography.body)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!Self.isEQActive(engine: core))
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }

            VStack(alignment: .leading, spacing: 4) {
                if !Self.isEQActive(engine: core) {
                    Text(localization.localized(.testToneRequiresEQ))
                        .font(AppTypography.labelSmall)
                        .foregroundColor(.secondary)
                }
            }

            // Peak meters
            VStack(alignment: .leading, spacing: 12) {
                Text(localization.localized(.audioLevels))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)

                // Input Peak Meter
                meterRow(title: localization.localized(.input), peak: smoothedInputPeak)

                // Output Peak Meter
                meterRow(title: localization.localized(.output), peak: smoothedOutputPeak)
            }
            .padding(AppSpacing.md)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
            .cornerRadius(AppRadius.md)
            // ⚡ REMOVED: .id(meterUpdateTrigger) was forcing full view recreation 30 times per second
        }
        .padding(AppSpacing.lg)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)
    }

    private func meterRow(title: String, peak: Float) -> some View {
        let displayPeak = Self.normalizedPeak(peak)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(AppTypography.bodySmall)
                    .fontWeight(.medium)
                    .frame(width: 60, alignment: .leading)
                Spacer()
                Text(peakToDB(displayPeak))
                    .font(.system(.body, design: .monospaced))
                    .fontWeight(.semibold)
                    .foregroundColor(peakColor(displayPeak))
                    .frame(width: 80, alignment: .trailing)
                    .monospacedDigit()
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    // Background
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.gray.opacity(0.2))

                    // Peak bar with gradient
                    RoundedRectangle(cornerRadius: 4)
                        .fill(peakGradient(displayPeak))
                        .frame(width: geometry.size.width * CGFloat(min(displayPeak, 1.0)))
                        .animation(.easeOut(duration: 0.1), value: displayPeak)
                }
            }
            .frame(height: 8)
        }
    }

    // MARK: - Audio Capture Section

    private var audioCaptureSection: some View {
        VStack(alignment: .center, spacing: 12) {
            VStack(spacing: 4) {
                Text(localization.localized(.inputDevice))
                    .font(AppTypography.heading2)
                Text(localization
                    .localized(audioRouter.activeBackend == .native ? .nativeCaptureDesc : .inputCaptureDesc))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)

            HStack {
                Image(
                    systemName: isInputCaptureAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .foregroundColor(isInputCaptureAvailable ? .green : .orange)

                VStack(spacing: 2) {
                    Text(inputCaptureTitle)
                        .font(AppTypography.body)
                    Text(inputCaptureSubtitle)
                        .font(AppTypography.labelSmall)
                        .foregroundColor(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(isInputCaptureAvailable ? Color.blue.opacity(0.1) : Color.orange.opacity(0.1))
            .cornerRadius(6)
        }
        .padding(AppSpacing.lg)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)
    }

    private var isInputCaptureAvailable: Bool {
        if audioRouter.activeBackend == .native {
            return true
        }
        return audioRouter.blackHoleDetected
    }

    private var inputCaptureTitle: String {
        if audioRouter.activeBackend == .native {
            return localization.localized(.audioBackendNative)
        }
        return audioRouter.blackHoleDetected ? "BlackHole 2ch" : localization.localized(.notInstalled)
    }

    private var inputCaptureSubtitle: String {
        if audioRouter.activeBackend == .native {
            return localization.localized(.nativeCaptureActive)
        }
        return audioRouter.blackHoleDetected
            ? localization.localized(.installed)
            : localization.localized(blackHoleGuidanceKey)
    }

    private var blackHoleGuidanceKey: LocalizedString {
        if !audioRouter.hasEligibleSelectedOutput { return .selectOutputForRouting }
        if #available(macOS 14.4, *), audioRouter.backendPreference != .blackHole {
            return .blackHoleOptionalDesc
        }
        return .blackHoleRequiredForRouting
    }

    // MARK: - Device Selection Card

    private func deviceSelectionCard(
        title: String,
        subtitle: String,
        devices: [AudioDevice],
        selectedDevice: AudioDevice?,
        onSelect: @escaping (AudioDevice) -> Void
    ) -> some View {
        VStack(alignment: .center, spacing: 12) {
            VStack(spacing: 4) {
                Text(title)
                    .font(AppTypography.heading2)
                Text(subtitle)
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)

            if devices.isEmpty {
                Text("No devices found")
                    .font(AppTypography.body)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ForEach(devices) { device in
                    Button(action: {
                        onSelect(device)
                    }) {
                        HStack {
                            Image(systemName: selectedDevice?.id == device.id ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(selectedDevice?.id == device.id ? .blue : .secondary)

                            VStack(spacing: 2) {
                                Text(device.name)
                                    .font(AppTypography.body)
                                Text(device.uid)
                                    .font(AppTypography.labelSmall)
                                    .foregroundColor(.secondary)
                            }
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                    .background(selectedDevice?.id == device.id ? Color.blue.opacity(0.1) : Color.clear)
                    .cornerRadius(6)
                }
            }
        }
        .padding(AppSpacing.lg)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)
    }

    // MARK: - Checks Section

    private var checksSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.status))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            // Status checks
            blackHoleStatusCard

            if audioRouter.activeBackend == .native {
                statusCheckCard(
                    title: localization.localized(.audioBackend),
                    status: .success,
                    message: localization.localized(.audioBackendNative)
                )
            } else {
                statusCheckCard(
                    title: localization.localized(.inputDevice),
                    status: audioRouter.blackHoleDetected ? .success : .warning,
                    message: audioRouter.blackHoleDetected
                        ? (audioRouter.selectedInputDevice?.name ?? "BlackHole 2ch")
                        : localization.localized(.notConfigured)
                )
            }

            statusCheckCard(
                title: localization.localized(.outputDevice),
                status: audioRouter.selectedOutputDevice != nil ? .success : .warning,
                message: audioRouter.selectedOutputDevice?.name ?? localization.localized(.notConfigured)
            )

            Divider()
                .padding(.vertical, 8)

            TimelineView(.periodic(from: .now, by: 1)) { _ in
                routingSignalCard
            }
        }
    }

    @ViewBuilder private var routingSignalCard: some View {
        if !audioRouter.isRoutingActive || !core.isRunning {
            statusCheckCard(
                title: localization.localized(.eqShort),
                status: .info,
                message: localization.localized(.eqInactive)
            )
        } else if audioRouter.activeBackend != .blackHole {
            statusCheckCard(
                title: localization.localized(.eqShort),
                status: .info,
                message: localization.localized(.nativeCaptureActive)
            )
        } else if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            microphoneAccessCard
        } else if core.isTestToneActive {
            statusCheckCard(
                title: localization.localized(.audioLevels),
                status: .info,
                message: localization.localized(.testTone)
            )
        } else {
            let signal = core.recentMeteredSignal()
            let input = localization.localized(.input)
            let output = localization.localized(.output)
            let inputLevel = signal.input ? "> −80 dBFS" : "—"
            let outputLevel = signal.postEQ ? "> −80 dBFS" : "—"
            statusCheckCard(
                title: localization.localized(.audioLevels),
                status: Self.signalCheckStatus(input: signal.input, postEQ: signal.postEQ),
                message: "\(input) \(inputLevel) · \(output) (EQ) \(outputLevel)"
            )
        }
    }

    private var microphoneAccessCard: some View {
        VStack(alignment: .center, spacing: AppSpacing.sm) {
            statusCheckCard(
                title: localization.localized(.inputDevice),
                status: .warning,
                message: localization.localized(.privacyDesc)
            )
            Button {
                let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    Task { _ = await AVCaptureDevice.requestAccess(for: .audio) }
                } else if let settings {
                    NSWorkspace.shared.open(settings)
                }
            } label: {
                Label(localization.localized(.grantPermission), systemImage: "mic")
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    static func signalCheckStatus(input: Bool, postEQ: Bool) -> CheckStatus {
        guard input else { return .info }
        return postEQ ? .success : .warning
    }

    private func statusCheckCard(title: String, status: CheckStatus, message: String) -> some View {
        HStack {
            Image(systemName: status.icon)
                .foregroundColor(status.color)
                .font(AppTypography.heading2)

            VStack(spacing: 2) {
                Text(title)
                    .font(AppTypography.heading3)
                    .fontWeight(.medium)
                Text(message)
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(AppSpacing.md)
        .viceNeonCard(cornerRadius: AppRadius.md, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)
    }

    enum CheckStatus {
        case success
        case warning
        case info

        var icon: String {
            switch self {
            case .success: "checkmark.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .info: "info.circle"
            }
        }

        var color: Color {
            switch self {
            case .success: .green
            case .warning: .orange
            case .info: .blue
            }
        }
    }

    // MARK: - Peak Meter Helpers

    static func isEQActive(engine: CoreAudioEngine) -> Bool {
        engine.isRunning && engine.isEnabled
    }

    static func setEQEnabled(_ enabled: Bool, engine: AudioEngine) {
        engine.setEnabled(enabled)
    }

    static func normalizedPeak(_ peak: Float) -> Float {
        guard peak.isFinite, peak >= 0.0001 else { return 0 }
        return max(peak, 0)
    }

    static func nextSmoothedPeak(current: Float, incoming: Float, smoothingFactor: Float) -> Float {
        let stableCurrent = normalizedPeak(current)
        let stableIncoming = normalizedPeak(incoming)
        let factor = min(max(smoothingFactor, 0), 1)
        if stableIncoming > stableCurrent {
            return stableIncoming
        }
        return factor * stableIncoming + (1 - factor) * stableCurrent
    }

    /// Convert linear peak value to dB string
    private func peakToDB(_ peak: Float) -> String {
        let stablePeak = Self.normalizedPeak(peak)
        if stablePeak <= 0.0 {
            return "-∞ dB"
        }
        let db = 20 * log10(stablePeak)
        return String(format: "%.1f dB", db)
    }

    /// Get color based on peak level
    private func peakColor(_ peak: Float) -> Color {
        if peak >= 0.9 {
            .red
        } else if peak >= 0.7 {
            .orange
        } else if peak >= 0.3 {
            .green
        } else {
            .gray
        }
    }

    /// Get gradient for peak meter
    private func peakGradient(_ peak: Float) -> LinearGradient {
        if peak >= 0.9 {
            LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing)
        } else if peak >= 0.7 {
            LinearGradient(colors: [.green, .yellow], startPoint: .leading, endPoint: .trailing)
        } else {
            LinearGradient(colors: [.green, .green.opacity(0.8)], startPoint: .leading, endPoint: .trailing)
        }
    }
}
