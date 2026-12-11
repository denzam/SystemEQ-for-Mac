import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @StateObject private var localization = LocalizationManager.shared
    @StateObject private var launchManager = LaunchAtLoginManager()
    @StateObject private var audioRouter = AudioRouter.shared
    @ObservedObject private var nativeVolume = NativeVolumeControl.shared
    @ObservedObject private var appUpdateChecker = AppUpdateChecker.shared
    @ObservedObject private var themeManager = AppThemeManager.shared
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true
    @AppStorage("hideDockIcon") private var hideDockIcon = false
    @AppStorage(DevicePresetManager.autoSwitchKey) private var autoSwitchPresetPerDevice = false
    @AppStorage("eqStartupMode") private var startupModeRaw: String = EQStartupMode.restoreLastState.rawValue
    @State private var isExportingDiagnostics = false
    @State private var diagnosticsExportMessage: String?
    @State private var diagnosticReportURL: URL?
    @State private var isFeedbackPresented = false
    @State private var feedbackDescription = ""
    @State private var feedbackDiagnostics = ""
    @State private var feedbackCopyFailed = false

    private var startupMode: EQStartupMode {
        EQStartupMode(rawValue: startupModeRaw) ?? .restoreLastState
    }

    var body: some View {
        FeatureWindowContainer(
            title: .settingsTitle,
            subtitle: .settingsHeaderSubtitle,
            windowSize: .compact,
            contentMaxWidth: 760
        ) {
            VStack(alignment: .leading, spacing: 20) {
                // Language Section
                languageSection

                // Theme & Skin Section
                themeSection

                // Glass Design Section
                glassDesignSection

                // EQ Startup Behavior Section
                eqStartupSection

                // General Section
                generalSection

                appUpdateSection

                // EQ Database Section
                databaseSection

                diagnosticsSection

                // Links Section
                linksSection
            }
        }
        .onAppear {
            dbStats = EQDatabase.shared.getDatabaseStats()
            dbVersion = EQDatabase.shared.getVersion()
        }
        .sheet(isPresented: $isFeedbackPresented) { [feedbackDiagnostics] in
            feedbackSheet(diagnostics: feedbackDiagnostics)
        }
    }

    // MARK: - Language Section

    private var languageSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.language))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            Text(localization.localized(.languageDesc))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)

            // Language Cards
            HStack(spacing: 12) {
                ForEach(AppLanguage.allCases) { language in
                    languageCard(language)
                }
            }
        }
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private func languageCard(_ language: AppLanguage) -> some View {
        Button(action: {
            localization.setLanguage(language)
        }) {
            VStack(spacing: 10) {
                if let icon = AppIconManager.shared.icon(for: language) {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 44, height: 44)
                        .overlay(alignment: .bottomTrailing) {
                            Text(language.flag)
                                .font(.system(size: 13))
                                .offset(x: 4, y: 4)
                        }
                } else {
                    Text(language.flag)
                        .font(.system(size: 32))
                }

                VStack(spacing: 2) {
                    Text(language.displayName)
                        .font(AppTypography.heading3)
                        .foregroundColor(.primary)
                    Text(language.rawValue.uppercased())
                        .font(AppTypography.labelSmall)
                        .fontWeight(.bold)
                        .foregroundColor(.secondary)
                }

                if localization.currentLanguage == language {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.blue)
                        .font(AppTypography.heading2)
                } else {
                    Image(systemName: "circle")
                        .foregroundColor(.clear)
                        .font(AppTypography.heading2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(
                localization.currentLanguage == language ?
                    Color.blue.opacity(0.1) : Color(NSColor.controlBackgroundColor).opacity(0.5)
            )
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(
                        localization.currentLanguage == language ? Color.blue.opacity(0.5) : Color.gray.opacity(0.1),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Theme Section

    private var themeSection: some View {
        VStack(alignment: .center, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "paintbrush.fill")
                    .font(.system(size: 20))
                    .foregroundColor(themeManager.currentTheme.accentColor)
                    .frame(width: 32)
                VStack(spacing: 4) {
                    Text(localization.localized(.themeSectionTitle))
                        .font(AppTypography.body)
                        .foregroundColor(.primary)
                    Text(localization.localized(.themeSectionDesc))
                        .font(AppTypography.bodySmall)
                        .foregroundColor(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            HStack(spacing: 8) {
                ForEach(AppTheme.allCases) { theme in
                    let isSelected = themeManager.currentTheme == theme
                    Button {
                        themeManager.currentTheme = theme
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(themePreviewColor(theme))
                                .frame(width: 10, height: 10)
                            Text(themeTitle(theme))
                                .font(AppTypography.labelSmall)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isSelected ? theme.accentColor.opacity(0.22) : Color.secondary.opacity(0.1))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? theme.accentColor : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private func themeTitle(_ theme: AppTheme) -> String {
        switch theme {
        case .system: localization.localized(.themeSystem)
        case .light: localization.localized(.themeLight)
        case .dark: localization.localized(.themeDark)
        case .viceNeon: localization.localized(.themeViceNeon)
        }
    }

    private func themePreviewColor(_ theme: AppTheme) -> Color {
        switch theme {
        case .system: .gray
        case .light: .white
        case .dark: .black
        case .viceNeon: theme.accentColor
        }
    }

    // MARK: - Glass Design Section

    @AppStorage("useGlassEffect") private var useGlassEffect = true

    private var glassDesignSection: some View {
        Toggle(isOn: $useGlassEffect) {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 20))
                    .foregroundColor(.blue)
                    .frame(width: 32)
                VStack(spacing: 4) {
                    Text(localization.localized(.glassDesignTitle))
                        .font(AppTypography.body)
                        .foregroundColor(.primary)
                    Text(localization.localized(.glassDesignDesc))
                        .font(AppTypography.bodySmall)
                        .foregroundColor(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420, alignment: .center)
            }
        }
        .toggleStyle(SwitchToggleStyle(tint: .blue))
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - EQ Startup Section

    private var eqStartupSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.eqStartupBehaviorTitle))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            Text(localization.localized(.eqStartupBehaviorDesc))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)

            // Startup Mode Cards
            VStack(spacing: 12) {
                ForEach(EQStartupMode.allCases, id: \.self) { mode in
                    startupModeCard(mode)
                }
            }
        }
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private func startupModeCard(_ mode: EQStartupMode) -> some View {
        Button(action: {
            withAnimation {
                startupModeRaw = mode.rawValue
            }
        }) {
            HStack(spacing: 12) {
                Image(systemName: mode.icon)
                    .font(.system(size: 24))
                    .foregroundColor(mode.color == "blue" ? .blue : (mode.color == "orange" ? .orange : .green))
                    .frame(width: 32)

                VStack(spacing: 4) {
                    Text(mode.displayName)
                        .font(AppTypography.body)
                        .foregroundColor(.primary)
                    Text(mode.description)
                        .font(AppTypography.bodySmall)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)

                if startupMode == mode {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.blue)
                        .font(AppTypography.heading2)
                } else {
                    Image(systemName: "circle")
                        .foregroundColor(.gray.opacity(0.3))
                        .font(AppTypography.heading2)
                }
            }
            .padding(12)
            .background(
                startupMode == mode ?
                    Color.blue.opacity(0.1) : Color(NSColor.textBackgroundColor).opacity(0.05)
            )
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(startupMode == mode ? Color.blue.opacity(0.5) : Color.gray.opacity(0.1), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - General Section

    private var generalSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.general))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            VStack(spacing: 0) {
                Toggle(isOn: $launchManager.isEnabled) {
                    HStack {
                        Image(systemName: "power.circle.fill")
                            .foregroundColor(.purple)
                            .frame(width: 24)
                        Text(localization.localized(.launchAtLogin))
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .toggleStyle(SwitchToggleStyle(tint: .blue))
                .help(localization.localized(.launchAtLoginHelp))
                .padding()
                .onAppear { launchManager.refreshStatus() }
                // Login item can be flipped in System Settings while this window stays open —
                // re-read whenever the user comes back to the app.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    launchManager.refreshStatus()
                }

                Divider()

                Toggle(isOn: $showMenuBarIcon) {
                    HStack {
                        Image(systemName: "menubar.rectangle")
                            .foregroundColor(.blue)
                            .frame(width: 24)
                        Text(localization.localized(.showMenuBarIcon))
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .toggleStyle(SwitchToggleStyle(tint: .blue))
                .onChange(of: showMenuBarIcon) { visible in
                    // Без іконки в меню схований Dock зробив би застосунок недосяжним
                    if !visible, hideDockIcon {
                        hideDockIcon = false
                    }
                    StatusItemController.shared.refreshVisibility()
                }
                .padding()

                Divider()

                Toggle(isOn: $hideDockIcon) {
                    HStack {
                        Image(systemName: "dock.rectangle")
                            .foregroundColor(.orange)
                            .frame(width: 24)
                        Text(localization.localized(.hideDockIcon))
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .toggleStyle(SwitchToggleStyle(tint: .blue))
                .help(localization.localized(.hideDockIconHelp))
                .onChange(of: hideDockIcon) { hidden in
                    if hidden {
                        showMenuBarIcon = true
                    }
                    NSApp.setActivationPolicy(hidden ? .accessory : .regular)
                    if !hidden {
                        AppIconManager.shared.applyIcon(for: localization.currentLanguage)
                    }
                    // Повернути фокус вікну Налаштувань після зміни політики
                    NSApp.activate(ignoringOtherApps: true)
                }
                .padding()

                Divider()

                Toggle(isOn: $autoSwitchPresetPerDevice) {
                    HStack {
                        Image(systemName: "hifispeaker.2")
                            .foregroundColor(.green)
                            .frame(width: 24)
                        Text(localization.localized(.autoSwitchPresetPerDevice))
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .toggleStyle(SwitchToggleStyle(tint: .blue))
                .help(localization.localized(.autoSwitchPresetPerDeviceHelp))

                Divider()

                SetupAssistantButton()
                    .environmentObject(localization)
                    .padding()
            }
            .background(Color(NSColor.textBackgroundColor).opacity(0.05))
            .cornerRadius(8)
        }
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private var appUpdateSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.appUpdates))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            Text(localization.localized(.appUpdatesDesc))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 24))
                        .foregroundColor(.blue)
                        .frame(width: 32)

                    Text(String(
                        format: localization.localized(.appCurrentVersion),
                        AppUpdateChecker.currentVersion
                    ))
                    .font(AppTypography.body)
                }
                .frame(maxWidth: .infinity, alignment: .center)

                appUpdateStatus

                Toggle(isOn: Binding(
                    get: { appUpdateChecker.automaticChecksEnabled },
                    set: { appUpdateChecker.setAutomaticChecksEnabled($0) }
                )) {
                    Text(localization.localized(.automaticAppUpdates))
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .disabled(appUpdateChecker.startupFailed)

                Text(localization.localized(.automaticAppUpdatesDesc))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)

                Button {
                    appUpdateChecker.checkForUpdates()
                } label: {
                    Label(
                        localization.localized(.checkAppUpdates),
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appUpdateChecker.canCheckForUpdates)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding()
            .background(Color(NSColor.textBackgroundColor).opacity(0.05))
            .cornerRadius(8)
        }
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    @ViewBuilder private var appUpdateStatus: some View {
        if appUpdateChecker.startupFailed {
            Text(localization.localized(.appUpdateCheckFailed))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    // MARK: - Database Section

    @State private var updateCheckResult: EQDatabase.UpdateCheckResult?
    @State private var isCheckingUpdates = false
    @State private var dbStats: (headphones: Int, presets: Int, sizeMB: String) = (0, 0, "0.0")
    @State private var dbVersion = ""

    private var databaseSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.eqDatabase))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            let stats = dbStats
            let version = dbVersion

            VStack(spacing: 12) {
                // Database Info
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "cylinder.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.blue)
                        .frame(width: 32)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(localization.localized(.databaseVersion))
                                .font(AppTypography.body)
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(version)
                                .font(AppTypography.mono)
                                .foregroundColor(.primary)
                        }

                        HStack {
                            Text(localization.localized(.databaseHeadphones))
                                .font(AppTypography.body)
                                .foregroundColor(.secondary)
                            Spacer()
                            Text("\(stats.headphones)")
                                .font(AppTypography.mono)
                                .foregroundColor(.primary)
                        }

                        HStack {
                            Text(localization.localized(.databasePresets))
                                .font(AppTypography.body)
                                .foregroundColor(.secondary)
                            Spacer()
                            Text("\(stats.presets)")
                                .font(AppTypography.mono)
                                .foregroundColor(.primary)
                        }

                        HStack {
                            Text(localization.localized(.databaseSize))
                                .font(AppTypography.body)
                                .foregroundColor(.secondary)
                            Spacer()
                            Text("\(stats.sizeMB) MB")
                                .font(AppTypography.mono)
                                .foregroundColor(.primary)
                        }
                    }
                }
                .padding()
                .background(Color(NSColor.textBackgroundColor).opacity(0.05))
                .cornerRadius(8)

                // Update Check Result
                if let result = updateCheckResult {
                    HStack(spacing: 8) {
                        switch result {
                        case .upToDate:
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            Text(result.message)
                                .font(AppTypography.bodySmall)
                                .foregroundColor(.green)
                        case .updateAvailable:
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundColor(.orange)
                            Text(result.message)
                                .font(AppTypography.bodySmall)
                                .foregroundColor(.orange)
                        case .checkFailed:
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.secondary)
                            Text(result.message)
                                .font(AppTypography.bodySmall)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }

                // Buttons
                HStack(spacing: 12) {
                    Button(action: {
                        checkForDatabaseUpdates()
                    }) {
                        HStack {
                            if isCheckingUpdates {
                                ProgressView()
                                    .scaleEffect(0.7)
                                    .frame(width: 16, height: 16)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(localization.localized(.checkForUpdates))
                        }
                    }
                    .disabled(isCheckingUpdates)

                    if case .updateAvailable = updateCheckResult {
                        Button(action: {
                            if let url = URL(string: "\(AppConstants.URLs.projectRepo)/releases") {
                                NSWorkspace.shared.open(url)
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.down.to.line")
                                Text(localization.localized(.downloadUpdate))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private func checkForDatabaseUpdates() {
        isCheckingUpdates = true
        updateCheckResult = nil

        Task {
            let result = await EQDatabase.shared.checkForUpdates()
            await MainActor.run {
                updateCheckResult = result
                isCheckingUpdates = false
            }
        }
    }

    private var diagnosticsSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.diagnostics))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            Text(localization.localized(.diagnosticsDesc))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)

            Text(localization.localized(.diagnosticsPrivacy))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)

            Button(action: prepareFeedback) {
                Label(localization.localized(.reportProblem), systemImage: "envelope")
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .center)

            HStack(spacing: 12) {
                Button(action: exportDiagnosticReport) {
                    HStack {
                        if isExportingDiagnostics {
                            ProgressView()
                                .scaleEffect(0.7)
                                .frame(width: 16, height: 16)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                        Text(localization.localized(.exportDiagnostics))
                    }
                }
                .disabled(isExportingDiagnostics)

                if let diagnosticsExportMessage {
                    Text(diagnosticsExportMessage)
                        .font(AppTypography.bodySmall)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .center)

            if let diagnosticReportURL {
                HStack(spacing: 12) {
                    Button(action: {
                        NSWorkspace.shared.activateFileViewerSelecting([diagnosticReportURL])
                    }) {
                        Label(localization.localized(.revealDiagnostics), systemImage: "folder")
                    }
                    ShareLink(item: diagnosticReportURL) {
                        Label(localization.localized(.shareDiagnostics), systemImage: "square.and.arrow.up")
                    }
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(AppSpacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private func feedbackSheet(diagnostics: String) -> some View {
        let feedbackBody = FeedbackReport.message(description: feedbackDescription, diagnostics: diagnostics)
        return VStack(alignment: .leading, spacing: 12) {
            Text(localization.localized(.reportProblem))
                .font(AppTypography.heading2)
            Text(localization.localized(.feedbackPrivacy))
                .font(AppTypography.bodySmall)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(String(format: localization.localized(.feedbackRecipient), FeedbackReport.recipient))
                .textSelection(.enabled)
            Text(localization.localized(.feedbackDescription))
            TextEditor(text: $feedbackDescription)
                .frame(height: 80)
                .border(Color.secondary.opacity(0.3))
                .onChange(of: feedbackDescription) { value in
                    if value.count > FeedbackReport.descriptionLimit {
                        feedbackDescription = String(value.prefix(FeedbackReport.descriptionLimit))
                    }
                }
            Text(localization.localized(.feedbackPreview))
            ScrollView {
                Text(feedbackBody)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 210)
            .padding(8)
            .background(Color.secondary.opacity(0.06))
            if feedbackCopyFailed {
                Text(localization.localized(.feedbackCopyFailed))
                    .font(AppTypography.bodySmall)
                    .foregroundColor(.red)
            }
            HStack {
                Button(localization.localized(.cancel)) {
                    isFeedbackPresented = false
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(localization.localized(.feedbackCopy)) {
                    NSPasteboard.general.clearContents()
                    feedbackCopyFailed = !NSPasteboard.general.setString(feedbackBody, forType: .string)
                }
            }
        }
        .padding(24)
        .frame(width: 600)
    }

    private func prepareFeedback() {
        feedbackCopyFailed = false
        let engine = AudioEngine.shared
        let core = CoreAudioEngine.shared
        feedbackDiagnostics = FeedbackReport(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersion,
            eqEnabled: engine.isEnabled,
            engineRunning: core.isRunning,
            bandCount: engine.bands.count,
            backend: audioRouter.activeBackend.rawValue,
            sampleRate: core.processingSampleRate,
            preamp: Double(engine.preampGain),
            outputBoost: Double(engine.outputBoostGain),
            events: DiagnosticEventStore.shared.snapshot()
        ).text
        isFeedbackPresented = true
    }

    private func exportDiagnosticReport() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "SystemEQ-diagnostics-\(formatter.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }

        launchManager.refreshStatus()
        diagnosticsExportMessage = nil
        diagnosticReportURL = nil
        isExportingDiagnostics = true
        let snapshot = diagnosticSnapshot()

        DispatchQueue.global(qos: .utility).async {
            do {
                try snapshot.write(to: url, atomically: true, encoding: .utf8)
                DispatchQueue.main.async {
                    diagnosticsExportMessage = localization.localized(.diagnosticsExported)
                    diagnosticReportURL = url
                    isExportingDiagnostics = false
                }
            } catch {
                dlog(
                    "Could not export diagnostic report: \(error.localizedDescription)",
                    level: .warning,
                    category: .general
                )
                DispatchQueue.main.async {
                    diagnosticsExportMessage = localization.localized(.diagnosticsExportFailed)
                    isExportingDiagnostics = false
                }
            }
        }
    }

    private func diagnosticSnapshot() -> String {
        let router = AudioRouter.shared
        let engine = AudioEngine.shared
        let core = CoreAudioEngine.shared
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let gains = engine.bands.map(\.gain)
        let activeBandCount = gains.filter { abs($0) >= 0.01 }.count
        let maximumGain = gains.max() ?? 0
        let minimumGain = gains.min() ?? 0

        return """
        SystemEQ diagnostic report
        Report format: 5
        Privacy: This report contains SystemEQ state, generic audio-device capabilities, and process resource metrics. It contains no audio, media metadata, device names, UIDs, file paths, or automatic upload.
        Created: \(ISO8601DateFormatter().string(from: Date()))
        App version: \(version)
        App build: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown")
        Build configuration: \(DiagnosticBuild.configuration)
        Executable UUID: \(DiagnosticBuild.executableUUID)
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Launch at login: \(launchManager.isEnabled)
        Startup mode: \(startupMode.rawValue)

        --- EQ state ---
        EQ enabled: \(engine.isEnabled)
        Audio engine running: \(engine.isRunning)
        Band mode: \(engine.bandMode.rawValue)
        Active EQ bands: \(activeBandCount)/\(gains.count)
        Minimum band gain: \(String(format: "%.1f", minimumGain)) dB
        Maximum band gain: \(String(format: "%.1f", maximumGain)) dB
        Preamp: \(engine.preampGain) dB
        Output boost: \(engine.outputBoostGain) dB
        Input peak: \(core.inputPeakLevel)
        Output peak: \(core.outputPeakLevel)

        --- Routing state ---
        \(router.diagnosticSummary())

        --- Core Audio state ---
        \(core.diagnosticSummary(backend: router.activeBackend))

        --- Native volume keys ---
        \(nativeVolume.diagnosticSummary())

        --- Process health ---
        \(processHealthSummary())

        --- Recent SystemEQ diagnostic events ---
        \(DiagnosticEventStore.shared.reportText())
        """
    }

    private func processHealthSummary() -> String {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return "Resource usage: unavailable" }
        let userSeconds = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let systemSeconds = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return """
        Peak resident memory: \(String(format: "%.1f", Double(usage.ru_maxrss) / 1_048_576)) MiB
        CPU user time since launch: \(String(format: "%.1f", userSeconds)) seconds
        CPU system time since launch: \(String(format: "%.1f", systemSeconds)) seconds
        """
    }

    // MARK: - Links Section

    private var linksSection: some View {
        VStack(alignment: .center, spacing: 16) {
            Text(localization.localized(.links))
                .font(AppTypography.heading2)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .center)

            VStack(spacing: 12) {
                linkButton(
                    title: localization.localized(.linkGitHub),
                    icon: "chevron.right",
                    url: AppConstants.URLs.projectRepo
                )

                linkButton(
                    title: localization.localized(.linkAutoEQ),
                    icon: "chevron.right",
                    url: AppConstants.URLs.autoEQRepo
                )

                linkButton(
                    title: localization.localized(.linkBlackHole),
                    icon: "chevron.right",
                    url: AppConstants.URLs.blackHoleReleases
                )

                linkButton(
                    title: localization.localized(.linkBuyMeACoffee),
                    icon: "cup.and.saucer.fill",
                    url: AppConstants.URLs.buyMeACoffee
                )
            }
        }
        .padding(AppSpacing.xl)
        .viceNeonCard(cornerRadius: 12, fallback: Color(NSColor.controlBackgroundColor).opacity(0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
    }

    private func linkButton(title: String, icon: String, url: String) -> some View {
        HStack(spacing: 0) {
            Button(action: {
                if let url = URL(string: url) {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack(alignment: .center, spacing: 6) {
                    Text(title)
                        .font(AppTypography.body)
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 16, height: 16)
                }
                .padding(AppSpacing.md)
                .background(Color(NSColor.textBackgroundColor).opacity(0.05))
                .cornerRadius(AppRadius.md)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func revealAppInFinder() {
        let appURL = Bundle.main.bundleURL
        NSWorkspace.shared.activateFileViewerSelecting([appURL])
    }
}
