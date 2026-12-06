import Combine
import Foundation
@testable import SystemEQ_for_Mac
import XCTest

@MainActor
final class ProfilePersistenceTests: XCTestCase {
    func testPersonalizedCorruptionSurvivesSaveAndDelete() async throws {
        try await withStorage { url, defaults, _ in
            for data in [Data(), Data("{".utf8), Data("null".utf8), Data("[{}]".utf8)] {
                try data.write(to: url)
                let manager = PersonalizedProfileManager(defaults: defaults, profilesURL: url)
                let profile = PersonalizedHearingProfile(name: "New")
                manager.saveProfile(profile)
                manager.deleteProfile(profile)
                XCTAssertEqual(try Data(contentsOf: url), data)
                XCTAssertTrue(manager.profiles.isEmpty)
            }
        }
    }

    func testPersonalizedReadFailureRequiresReloadBeforeWriting() async throws {
        try await withStorage { url, defaults, _ in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let manager = PersonalizedProfileManager(defaults: defaults, profilesURL: url)
            try FileManager.default.removeItem(at: url)
            let original = PersonalizedHearingProfile(name: "Original")
            let data = try JSONEncoder().encode([original])
            try data.write(to: url)
            manager.saveProfile(PersonalizedHearingProfile(name: "Blocked"))
            XCTAssertEqual(try Data(contentsOf: url), data)
            XCTAssertTrue(manager.profiles.isEmpty)

            let restored = PersonalizedProfileManager(defaults: defaults, profilesURL: url)
            restored.saveProfile(PersonalizedHearingProfile(name: "New"))
            let saved = try JSONDecoder().decode([PersonalizedHearingProfile].self, from: Data(contentsOf: url))
            XCTAssertEqual(saved.map(\.name), ["Original", "New"])
        }
    }

    func testPersonalizedMissingStorageAllowsRoundTripAndFailedWriteKeepsMemory() async throws {
        try await withStorage { url, defaults, _ in
            let manager = PersonalizedProfileManager(defaults: defaults, profilesURL: url)
            let profile = PersonalizedHearingProfile(name: "New")
            manager.saveProfile(profile)
            let restored = PersonalizedProfileManager(defaults: defaults, profilesURL: url)
            XCTAssertEqual(restored.profiles.map(\.id), [profile.id])
            restored.activeProfile = restored.profiles.first
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            restored.deleteProfile(profile)
            restored.saveProfile(PersonalizedHearingProfile(name: "Blocked"))
            XCTAssertEqual(restored.profiles.map(\.id), [profile.id])
            XCTAssertEqual(restored.activeProfile?.id, profile.id)
            try FileManager.default.removeItem(at: url)
            restored.deleteProfile(profile)
            XCTAssertTrue(restored.profiles.isEmpty)
            XCTAssertNil(restored.activeProfile)
            let saved = try JSONDecoder().decode([PersonalizedHearingProfile].self, from: Data(contentsOf: url))
            XCTAssertTrue(saved.isEmpty)
        }
    }

    func testCalibrationCorruptionSurvivesImmediateMutationFlushAndEdit() async throws {
        try await withStorage { url, _, engine in
            for data in [Data(), Data("{".utf8), Data("null".utf8), Data("[{}]".utf8)] {
                try data.write(to: url)
                let calibration = CalibrationEngine(eqEngine: engine, profilesURL: url)
                let original = calibration.createProfile(name: "New", type: .roomCorrection)
                calibration.flushProfileWrites()
                XCTAssertEqual(try Data(contentsOf: url), data)
                var edited = original
                edited.name = "Edited"
                let saved = await calibration.saveEditedProfile(edited)
                XCTAssertFalse(saved)
                calibration.deleteProfile(original)
                calibration.flushProfileWrites()
                XCTAssertEqual(try Data(contentsOf: url), data)
            }
        }
    }

    func testPersonalizedFailedEncodingPreservesBytesAndExistingPermissions() async throws {
        try await withStorage { url, defaults, _ in
            let manager = PersonalizedProfileManager(defaults: defaults, profilesURL: url)
            let original = PersonalizedHearingProfile(name: "Original")
            manager.saveProfile(original)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let data = try Data(contentsOf: url)
            var invalid = PersonalizedHearingProfile(name: "Invalid")
            invalid.confidenceScore = .nan
            manager.saveProfile(invalid)
            XCTAssertEqual(try Data(contentsOf: url), data)
            XCTAssertEqual(manager.profiles.map(\.id), [original.id])
            manager.saveProfile(PersonalizedHearingProfile(name: "New"))
            XCTAssertEqual(manager.profiles.count, 2)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
    }

    func testCalibrationReadFailureBlocksLaterWritableTarget() async throws {
        try await withStorage { url, _, engine in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let calibration = CalibrationEngine(eqEngine: engine, profilesURL: url)
            calibration.flushProfileWrites()
            try FileManager.default.removeItem(at: url)
            let data = try JSONEncoder().encode([CalibrationProfile(name: "Original", type: .roomCorrection)])
            try data.write(to: url)
            _ = calibration.createProfile(name: "Blocked", type: .roomCorrection)
            calibration.flushProfileWrites()
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testCalibrationMissingAndLoadedStoragePreserveQueuedMutations() async throws {
        try await withStorage { url, _, engine in
            let first = CalibrationEngine(eqEngine: engine, profilesURL: url)
            let original = first.createProfile(name: "Original", type: .roomCorrection)
            first.flushProfileWrites()
            XCTAssertEqual(try JSONDecoder().decode([CalibrationProfile].self, from: Data(contentsOf: url)), [original])

            let restored = CalibrationEngine(eqEngine: engine, profilesURL: url)
            let added = restored.createProfile(name: "New", type: .roomCorrection)
            restored.flushProfileWrites()
            let saved = try JSONDecoder().decode([CalibrationProfile].self, from: Data(contentsOf: url))
            XCTAssertEqual(saved, [original, added])
        }
    }

    func testActiveCalibrationProfileAndNotchesRestoreBeforeRoutingStartsWithoutTouchingStandardDefaults() async throws {
        try await withStorage { url, defaults, engine in
            let standardBefore = UserDefaults.standard.string(forKey: "activeCalibrationProfileID")
            var bands = [Float](repeating: 0, count: 31)
            bands[17] = 4.0
            let profile = CalibrationProfile(
                name: "Desk + Room",
                type: .equalLoudness,
                bands: bands,
                notchFilters: [.init(frequency: 125, gain: -8, q: 4)],
                overallGainDB: -2.0
            )
            let writer = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await writer.waitForProfileLoad()
            writer.profiles.append(profile)
            XCTAssertTrue(writer.updateProfile(profile))
            writer.activateProfile(profile)
            writer.flushProfileWrites()
            XCTAssertEqual(UserDefaults.standard.string(forKey: "activeCalibrationProfileID"), standardBefore)

            defaults.set(true, forKey: "eqWasEnabled")
            defaults.set(true, forKey: "autoNormalizeCalibrationProfiles")
            PresetPersistence.savePlaybackState(
                mode: .tenBand, gains: [Float](repeating: 2, count: 10), preamp: 0, in: defaults
            )

            let restartedCore = CoreAudioEngine()
            var routingEnabledCount = 0
            var calibrationReadyOnFirstEnable = false
            var bandGainOnFirstEnable: Float = 0
            var roomFilterPresentOnFirstEnable = false
            var preampOnFirstEnable: Float = 0
            var restoredRef: CalibrationEngine?
            var restartedEngineRef: AudioEngine?
            let restartedEngine = AudioEngine(
                defaults: defaults,
                coreAudioEngine: restartedCore,
                enableRouting: { _ in
                    routingEnabledCount += 1
                    calibrationReadyOnFirstEnable = restoredRef?.activeProfile == profile
                    bandGainOnFirstEnable = restartedCore.getBandGain(index: 5)
                    roomFilterPresentOnFirstEnable = restartedCore.roomFilter != nil
                    preampOnFirstEnable = restartedEngineRef?.preampGain ?? 0
                    return true
                },
                disableRouting: { _ in }
            )
            restartedEngineRef = restartedEngine

            let restored = CalibrationEngine(eqEngine: restartedEngine, defaults: defaults, profilesURL: url)
            restoredRef = restored

            await AppStartup.restoreStartupState(
                engine: restartedEngine,
                calibration: restored,
                defaults: defaults,
                playbackState: PresetPersistence.loadPlaybackState(in: defaults)
            )

            XCTAssertEqual(restored.activeProfile, profile)
            XCTAssertEqual(routingEnabledCount, 1)
            XCTAssertTrue(calibrationReadyOnFirstEnable)
            XCTAssertEqual(bandGainOnFirstEnable, 6.0)
            XCTAssertTrue(roomFilterPresentOnFirstEnable)
            XCTAssertEqual(preampOnFirstEnable, restartedEngine.recommendedPreampGain(), accuracy: 0.001)
            XCTAssertLessThan(preampOnFirstEnable, 0)
            XCTAssertEqual(restartedCore.activeLinearResponse.preampDB, preampOnFirstEnable - 2.0, accuracy: 0.01)
            XCTAssertEqual(UserDefaults.standard.string(forKey: "activeCalibrationProfileID"), standardBefore)
        }
    }

    func testStartupWithoutSavedActiveProfileDoesNotAwaitProfileLoad() async throws {
        try await withStorage { url, defaults, _ in
            let existing = CalibrationProfile(name: "Unused", type: .equalLoudness)
            try JSONEncoder().encode([existing]).write(to: url)
            defaults.set(true, forKey: "eqWasEnabled")
            PresetPersistence.savePlaybackState(
                mode: .tenBand, gains: [Float](repeating: 1, count: 10), preamp: 0, in: defaults
            )

            let core = CoreAudioEngine()
            var enableCalls = 0
            let restartedEngine = AudioEngine(
                defaults: defaults,
                coreAudioEngine: core,
                enableRouting: { _ in enableCalls += 1; return true },
                disableRouting: { _ in }
            )
            let calibration = CalibrationEngine(eqEngine: restartedEngine, defaults: defaults, profilesURL: url)

            await AppStartup.restoreStartupState(
                engine: restartedEngine,
                calibration: calibration,
                defaults: defaults,
                playbackState: PresetPersistence.loadPlaybackState(in: defaults)
            )

            XCTAssertEqual(enableCalls, 1)
            XCTAssertFalse(calibration.isProfileLoadFinished)
            XCTAssertNil(calibration.activeProfile)
            await calibration.waitForProfileLoad()
            XCTAssertEqual(calibration.profiles, [existing])
            XCTAssertNil(calibration.activeProfile)
        }
    }

    func testStartupWithoutSavedPlaybackRestrictsEnableToRestoredCalibration() async throws {
        try await withStorage { url, defaults, _ in
            defaults.set(true, forKey: "eqWasEnabled")

            // 1) No saved calibration ID -> does not call setEnabled or enableRouting
            do {
                let core = CoreAudioEngine()
                var enableCalls = 0
                let engine = AudioEngine(
                    defaults: defaults,
                    coreAudioEngine: core,
                    enableRouting: { _ in enableCalls += 1; return true },
                    disableRouting: { _ in }
                )
                let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
                await AppStartup.restoreStartupState(
                    engine: engine, calibration: calibration, defaults: defaults, playbackState: nil
                )
                XCTAssertEqual(enableCalls, 0)
                XCTAssertNil(calibration.activeProfile)
            }

            // 2) Saved calibration ID, but corrupt/missing storage -> fail-closed, does not enable EQ
            let profile = CalibrationProfile(
                name: "Room Only",
                type: .roomCorrection,
                notchFilters: [.init(frequency: 125, gain: -8, q: 4)]
            )
            defaults.set(profile.id.uuidString, forKey: "activeCalibrationProfileID")
            try Data("{".utf8).write(to: url)
            do {
                let core = CoreAudioEngine()
                var enableCalls = 0
                let engine = AudioEngine(
                    defaults: defaults,
                    coreAudioEngine: core,
                    enableRouting: { _ in enableCalls += 1; return true },
                    disableRouting: { _ in }
                )
                let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
                await AppStartup.restoreStartupState(
                    engine: engine, calibration: calibration, defaults: defaults, playbackState: nil
                )
                XCTAssertEqual(enableCalls, 0)
                XCTAssertNil(calibration.activeProfile)
                XCTAssertNil(core.roomFilter)
            }

            // 3) Saved calibration ID with valid profile and no saved base playback -> restores and enables EQ
            try JSONEncoder().encode([profile]).write(to: url)
            do {
                let core = CoreAudioEngine()
                var enableCalls = 0
                var roomReadyBeforeEnable = false
                let engine = AudioEngine(
                    defaults: defaults,
                    coreAudioEngine: core,
                    enableRouting: { _ in
                        enableCalls += 1
                        roomReadyBeforeEnable = core.roomFilter != nil
                        return true
                    },
                    disableRouting: { _ in }
                )
                let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
                await AppStartup.restoreStartupState(
                    engine: engine, calibration: calibration, defaults: defaults, playbackState: nil
                )
                XCTAssertEqual(enableCalls, 1)
                XCTAssertTrue(roomReadyBeforeEnable)
                XCTAssertEqual(calibration.activeProfile, profile)
                XCTAssertTrue(core.isEnabled)
            }
        }
    }

    func testCalibrationRestoreRespectsPresetOnlyBypassAndStartClean() async throws {
        try await withStorage { url, defaults, engine in
            var bands = [Float](repeating: 0, count: 31)
            bands[17] = 3.5
            let profile = CalibrationProfile(
                name: "Saved",
                type: .roomCorrection,
                bands: bands,
                notchFilters: [.init(frequency: 125, gain: -6, q: 4)],
                overallGainDB: -1.5
            )
            let writer = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await writer.waitForProfileLoad()
            writer.profiles.append(profile)
            XCTAssertTrue(writer.updateProfile(profile))
            writer.activateProfile(profile)
            writer.flushProfileWrites()

            PresetPersistence.savePlaybackState(
                mode: .tenBand, gains: [Float](repeating: 1, count: 10), preamp: 0, in: defaults
            )
            defaults.set(false, forKey: "eqWasEnabled")

            for mode in [EQStartupMode.restoreLastState, .restorePresetOnly] {
                defaults.set(mode.rawValue, forKey: "eqStartupMode")
                let core = CoreAudioEngine()
                var enableCalls = 0
                let restartedEngine = AudioEngine(
                    defaults: defaults,
                    coreAudioEngine: core,
                    enableRouting: { _ in enableCalls += 1; return true },
                    disableRouting: { _ in }
                )

                let restored = CalibrationEngine(eqEngine: restartedEngine, defaults: defaults, profilesURL: url)
                await AppStartup.restoreStartupState(
                    engine: restartedEngine,
                    calibration: restored,
                    defaults: defaults,
                    playbackState: PresetPersistence.loadPlaybackState(in: defaults)
                )

                XCTAssertEqual(restored.activeProfile, profile)
                XCTAssertFalse(core.isEnabled)
                XCTAssertEqual(enableCalls, 0)
                XCTAssertEqual(core.activeLinearResponse.coefficients, [])
                XCTAssertNotNil(core.roomFilter)
                XCTAssertTrue(restartedEngine.setEnabled(true, persistState: false))
                XCTAssertEqual(enableCalls, 1)
                XCTAssertEqual(core.getBandGain(index: 5), 4.5)
                XCTAssertFalse(core.activeLinearResponse.coefficients.isEmpty)
            }

            // Preset-only with no saved base playback still restores calibration and keeps EQ disabled
            defaults.set(EQStartupMode.restorePresetOnly.rawValue, forKey: "eqStartupMode")
            let presetOnlyCore = CoreAudioEngine()
            var presetOnlyEnableCalls = 0
            let presetOnlyEngine = AudioEngine(
                defaults: defaults,
                coreAudioEngine: presetOnlyCore,
                enableRouting: { _ in presetOnlyEnableCalls += 1; return true },
                disableRouting: { _ in }
            )
            let presetOnlyCalibration = CalibrationEngine(
                eqEngine: presetOnlyEngine, defaults: defaults, profilesURL: url
            )
            await AppStartup.restoreStartupState(
                engine: presetOnlyEngine,
                calibration: presetOnlyCalibration,
                defaults: defaults,
                playbackState: nil
            )
            XCTAssertEqual(presetOnlyCalibration.activeProfile, profile)
            XCTAssertFalse(presetOnlyCore.isEnabled)
            XCTAssertEqual(presetOnlyEnableCalls, 0)
            XCTAssertNotNil(presetOnlyCore.roomFilter)

            defaults.set(EQStartupMode.startClean.rawValue, forKey: "eqStartupMode")
            let cleanCore = CoreAudioEngine()
            var cleanEnableCalls = 0
            let cleanEngine = AudioEngine(
                defaults: defaults,
                coreAudioEngine: cleanCore,
                enableRouting: { _ in cleanEnableCalls += 1; return true },
                disableRouting: { _ in }
            )

            let cleanCalibration = CalibrationEngine(eqEngine: cleanEngine, defaults: defaults, profilesURL: url)
            await AppStartup.restoreStartupState(
                engine: cleanEngine,
                calibration: cleanCalibration,
                defaults: defaults,
                playbackState: PresetPersistence.loadPlaybackState(in: defaults)
            )

            XCTAssertNil(cleanCalibration.activeProfile)
            XCTAssertFalse(cleanCore.isEnabled)
            XCTAssertEqual(cleanEnableCalls, 0)
            XCTAssertNil(cleanCore.roomFilter)
            XCTAssertEqual(defaults.string(forKey: "activeCalibrationProfileID"), profile.id.uuidString)
            await cleanCalibration.waitForProfileLoad()
            XCTAssertEqual(cleanCalibration.profiles, [profile])
            XCTAssertNil(cleanCalibration.activeProfile)
        }
    }

    func testExplicitDeactivationAndDeletionClearPersistedActiveProfileID() async throws {
        try await withStorage { url, defaults, engine in
            let first = CalibrationProfile(
                name: "First", type: .roomCorrection, notchFilters: [.init(frequency: 125, gain: -6, q: 4)]
            )
            let second = CalibrationProfile(name: "Second", type: .equalLoudness)
            let writer = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await writer.waitForProfileLoad()
            writer.profiles = [first, second]
            XCTAssertTrue(writer.updateProfile(first))
            XCTAssertTrue(writer.updateProfile(second))
            writer.activateProfile(first)
            XCTAssertEqual(defaults.string(forKey: "activeCalibrationProfileID"), first.id.uuidString)

            writer.deleteProfile(second)
            XCTAssertEqual(defaults.string(forKey: "activeCalibrationProfileID"), first.id.uuidString)

            writer.deactivateProfile()
            XCTAssertNil(defaults.string(forKey: "activeCalibrationProfileID"))
            writer.flushProfileWrites()

            let afterDeactivate = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await AppStartup.restoreStartupState(
                engine: engine, calibration: afterDeactivate, defaults: defaults, playbackState: nil
            )
            XCTAssertNil(afterDeactivate.activeProfile)

            afterDeactivate.activateProfile(first)
            afterDeactivate.deleteProfile(first)
            afterDeactivate.flushProfileWrites()
            XCTAssertNil(defaults.string(forKey: "activeCalibrationProfileID"))

            let afterDelete = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await AppStartup.restoreStartupState(
                engine: engine, calibration: afterDelete, defaults: defaults, playbackState: nil
            )
            await afterDelete.waitForProfileLoad()
            XCTAssertNil(afterDelete.activeProfile)
            XCTAssertTrue(afterDelete.profiles.isEmpty)
        }
    }

    func testOlderInstallsMissingInvalidAndCorruptStorageFailClosed() async throws {
        try await withStorage { url, defaults, engine in
            let core = engine.coreAudioEngine
            let existing = CalibrationProfile(
                name: "Existing", type: .roomCorrection, notchFilters: [.init(frequency: 125, gain: -6, q: 4)]
            )
            try JSONEncoder().encode([existing]).write(to: url)

            // Older install with no persisted activeCalibrationProfileID
            let legacyInstall = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let legacyRestored = await legacyInstall.restoreActiveProfile()
            XCTAssertFalse(legacyRestored)
            XCTAssertFalse(legacyInstall.isProfileLoadFinished)
            await legacyInstall.waitForProfileLoad()
            XCTAssertEqual(legacyInstall.profiles, [existing])
            XCTAssertNil(legacyInstall.activeProfile)
            XCTAssertNil(core.roomFilter)

            // Corrupt ID in defaults
            defaults.set("not-a-uuid", forKey: "activeCalibrationProfileID")
            let corruptIDEngine = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let corruptIDRestored = await corruptIDEngine.restoreActiveProfile()
            XCTAssertFalse(corruptIDRestored)
            XCTAssertFalse(corruptIDEngine.isProfileLoadFinished)
            XCTAssertNil(corruptIDEngine.activeProfile)
            XCTAssertNil(core.roomFilter)

            // Missing profile ID (not present in CalibrationProfiles.json)
            let missingID = UUID()
            defaults.set(missingID.uuidString, forKey: "activeCalibrationProfileID")
            let missingProfileEngine = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let missingProfileRestored = await missingProfileEngine.restoreActiveProfile()
            XCTAssertFalse(missingProfileRestored)
            XCTAssertNil(missingProfileEngine.activeProfile)
            XCTAssertNil(core.roomFilter)

            // Invalid profile payload matching persisted ID (empty bands fails profile.isValid)
            let invalidProfile = CalibrationProfile(name: "Broken", type: .equalLoudness, bands: [])
            try JSONEncoder().encode([invalidProfile]).write(to: url)
            defaults.set(invalidProfile.id.uuidString, forKey: "activeCalibrationProfileID")
            let invalidProfileEngine = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let invalidProfileRestored = await invalidProfileEngine.restoreActiveProfile()
            XCTAssertFalse(invalidProfileRestored)
            XCTAssertNil(invalidProfileEngine.activeProfile)
            XCTAssertNil(core.roomFilter)

            // Missing file
            try FileManager.default.removeItem(at: url)
            defaults.set(existing.id.uuidString, forKey: "activeCalibrationProfileID")
            let missingFileEngine = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let missingFileRestored = await missingFileEngine.restoreActiveProfile()
            XCTAssertFalse(missingFileRestored)
            XCTAssertNil(missingFileEngine.activeProfile)
            XCTAssertNil(core.roomFilter)

            // Corrupt JSON fails closed and preserves persisted ID so recovery works later
            try Data("{".utf8).write(to: url)
            let corruptFileEngine = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let corruptFileRestored = await corruptFileEngine.restoreActiveProfile()
            XCTAssertFalse(corruptFileRestored)
            XCTAssertNil(corruptFileEngine.activeProfile)
            XCTAssertNil(core.roomFilter)
            XCTAssertEqual(defaults.string(forKey: "activeCalibrationProfileID"), existing.id.uuidString)

            try JSONEncoder().encode([existing]).write(to: url)
            let recovered = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let recoveredRestored = await recovered.restoreActiveProfile()
            XCTAssertTrue(recoveredRestored)
            XCTAssertEqual(recovered.activeProfile, existing)
            XCTAssertNotNil(core.roomFilter)
        }
    }

    func testUserActionsDuringAsyncStartupRestoreTakePrecedence() async throws {
        try await withStorage { url, defaults, engine in
            let saved = CalibrationProfile(
                name: "Saved", type: .roomCorrection, notchFilters: [.init(frequency: 125, gain: -8, q: 4)]
            )
            let replacement = CalibrationProfile(
                name: "Replacement", type: .roomCorrection, notchFilters: [.init(frequency: 250, gain: -5, q: 6)]
            )
            try JSONEncoder().encode([saved]).write(to: url)
            PresetPersistence.savePlaybackState(
                mode: .tenBand, gains: [Float](repeating: 1, count: 10), preamp: 0, in: defaults
            )

            // 1) User activates a replacement profile in preset-only startup while AppStartup awaits load
            defaults.set(EQStartupMode.restorePresetOnly.rawValue, forKey: "eqStartupMode")
            defaults.set(saved.id.uuidString, forKey: "activeCalibrationProfileID")
            let activateRace = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let startupTask1 = Task {
                await AppStartup.restoreStartupState(
                    engine: engine,
                    calibration: activateRace,
                    defaults: defaults,
                    playbackState: PresetPersistence.loadPlaybackState(in: defaults)
                )
            }
            activateRace.profiles.append(replacement)
            XCTAssertTrue(activateRace.updateProfile(replacement))
            activateRace.activateProfile(replacement)
            await startupTask1.value
            XCTAssertEqual(activateRace.activeProfile, replacement)
            XCTAssertTrue(engine.coreAudioEngine.isEnabled)
            XCTAssertEqual(defaults.string(forKey: "activeCalibrationProfileID"), replacement.id.uuidString)
            activateRace.flushProfileWrites()

            // 2) User deactivates while AppStartup awaits load
            try JSONEncoder().encode([saved]).write(to: url)
            defaults.set(EQStartupMode.restoreLastState.rawValue, forKey: "eqStartupMode")
            defaults.set(true, forKey: "eqWasEnabled")
            defaults.set(saved.id.uuidString, forKey: "activeCalibrationProfileID")
            let deactivateRace = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let startupTask2 = Task {
                await AppStartup.restoreStartupState(
                    engine: engine,
                    calibration: deactivateRace,
                    defaults: defaults,
                    playbackState: PresetPersistence.loadPlaybackState(in: defaults)
                )
            }
            deactivateRace.deactivateProfile()
            await startupTask2.value
            XCTAssertNil(deactivateRace.activeProfile)
            XCTAssertNil(defaults.string(forKey: "activeCalibrationProfileID"))
            XCTAssertNil(engine.coreAudioEngine.roomFilter)

            // 3) User deletes the persisted active profile while AppStartup awaits load
            defaults.set(saved.id.uuidString, forKey: "activeCalibrationProfileID")
            let deleteRace = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let startupTask3 = Task {
                await AppStartup.restoreStartupState(
                    engine: engine,
                    calibration: deleteRace,
                    defaults: defaults,
                    playbackState: PresetPersistence.loadPlaybackState(in: defaults)
                )
            }
            deleteRace.deleteProfile(saved)
            await startupTask3.value
            XCTAssertNil(deleteRace.activeProfile)
            XCTAssertTrue(deleteRace.profiles.isEmpty)
            XCTAssertNil(defaults.string(forKey: "activeCalibrationProfileID"))
            deleteRace.flushProfileWrites()

            // 4) Unrelated createProfile during load still allows active restore
            try JSONEncoder().encode([saved]).write(to: url)
            defaults.set(saved.id.uuidString, forKey: "activeCalibrationProfileID")
            let createRace = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            let startupTask4 = Task {
                await AppStartup.restoreStartupState(
                    engine: engine,
                    calibration: createRace,
                    defaults: defaults,
                    playbackState: PresetPersistence.loadPlaybackState(in: defaults)
                )
            }
            let created = createRace.createProfile(name: "Extra", type: .custom)
            await startupTask4.value
            XCTAssertEqual(createRace.profiles, [saved, created])
            XCTAssertEqual(createRace.activeProfile, saved)
            createRace.flushProfileWrites()
        }
    }

    func testManualEQEnableDuringProfileLoadWinsInBothRestoreModes() async throws {
        for mode in [EQStartupMode.restoreLastState, .restorePresetOnly] {
            try await withStorage { url, defaults, _ in
                let profile = CalibrationProfile(name: "Saved", type: .equalLoudness)
                try JSONEncoder().encode([profile]).write(to: url)
                defaults.set(profile.id.uuidString, forKey: "activeCalibrationProfileID")
                defaults.set(mode.rawValue, forKey: "eqStartupMode")
                let core = CoreAudioEngine()
                core.setEnabled(false)
                var enableCalls = 0
                var disableCalls = 0
                let engine = AudioEngine(
                    defaults: defaults, coreAudioEngine: core,
                    enableRouting: { _ in enableCalls += 1; return true },
                    disableRouting: { _ in disableCalls += 1 }
                )
                let queue = DispatchQueue(label: "ProfilePersistenceTests.delayedLoad")
                queue.suspend()
                let calibration = CalibrationEngine(
                    eqEngine: engine, defaults: defaults, profilesURL: url, profilesQueue: queue
                )
                let restoredPreset = expectation(description: "Startup reached the profile load for \(mode)")
                let subscription = engine.$preampGain.dropFirst().prefix(1).sink { _ in restoredPreset.fulfill() }
                let startup = Task {
                    await AppStartup.restoreStartupState(
                        engine: engine, calibration: calibration, defaults: defaults,
                        playbackState: .init(mode: .tenBand, gains: Array(repeating: 0, count: 10), preamp: -2)
                    )
                }
                await fulfillment(of: [restoredPreset], timeout: 2)
                subscription.cancel()
                XCTAssertFalse(calibration.isProfileLoadFinished)
                XCTAssertTrue(engine.setEnabled(true))
                XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
                queue.resume()
                await startup.value

                XCTAssertEqual(calibration.activeProfile, profile)
                XCTAssertTrue(core.isEnabled)
                XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
                XCTAssertEqual(enableCalls, 1)
                XCTAssertEqual(disableCalls, 0)
            }
        }
    }

    func testUpgradeFromLegacyAndV150FormatsPreservesProfilesAndAllowsEditing() async throws {
        try await withStorage { url, defaults, engine in
            let legacyID = UUID()
            let v150RoomID = UUID()
            let v150LoudnessID = UUID()
            var legacyBands = [Float](repeating: 0, count: 31)
            legacyBands[0] = 2.5
            legacyBands[17] = -1.5
            var v150Bands = [Float](repeating: 0, count: 31)
            v150Bands[5] = 3.25
            v150Bands[20] = -2.75

            let legacyDict: [String: Any] = [
                "id": legacyID.uuidString,
                "name": "Legacy Pre-1.5",
                "createdAt": 750_000_000.0,
                "type": CalibrationType.equalLoudness.rawValue,
                "bands": legacyBands.map(Double.init),
                "notes": "From 1.4.x"
            ]
            let v150RoomDict: [String: Any] = [
                "id": v150RoomID.uuidString,
                "name": "Living Room v1.5.0",
                "createdAt": 760_000_000.0,
                "type": CalibrationType.roomCorrection.rawValue,
                "bands": [Double](repeating: 0, count: 31),
                "notes": "48kHz notch",
                "notchFilters": [
                    ["frequency": 118.5, "gain": -6.5, "q": 5.2],
                    ["frequency": 236.0, "gain": -4.0, "q": 4.5]
                ],
                "overallGainDB": -1.5
            ]
            let v150LoudnessDict: [String: Any] = [
                "id": v150LoudnessID.uuidString,
                "name": "Headphones v1.5.0",
                "createdAt": 765_000_000.0,
                "type": CalibrationType.equalLoudness.rawValue,
                "bands": v150Bands.map(Double.init),
                "notes": "10-band curve",
                "notchFilters": [],
                "sourceBandMode": EQBandMode.tenBand.rawValue,
                "overallGainDB": -2.0
            ]

            let upgradeData = try JSONSerialization.data(
                withJSONObject: [legacyDict, v150RoomDict, v150LoudnessDict],
                options: [.sortedKeys]
            )
            try upgradeData.write(to: url)

            // Upgrade from v1.5.0 without activeCalibrationProfileID preserves all stored profiles and values
            let upgraded = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await upgraded.waitForProfileLoad()

            XCTAssertEqual(upgraded.profiles.count, 3)
            let loadedLegacy = try XCTUnwrap(upgraded.profiles.first { $0.id == legacyID })
            XCTAssertEqual(loadedLegacy.name, "Legacy Pre-1.5")
            XCTAssertEqual(loadedLegacy.bands, legacyBands)
            XCTAssertEqual(loadedLegacy.notes, "From 1.4.x")
            XCTAssertTrue(loadedLegacy.notchFilters.isEmpty)
            XCTAssertNil(loadedLegacy.sourceBandMode)
            XCTAssertEqual(loadedLegacy.overallGainDB, 0)

            let loadedRoom = try XCTUnwrap(upgraded.profiles.first { $0.id == v150RoomID })
            XCTAssertEqual(loadedRoom.notchFilters.count, 2)
            XCTAssertEqual(loadedRoom.notchFilters[0].frequency, 118.5, accuracy: 0.001)
            XCTAssertEqual(loadedRoom.notchFilters[0].gain, -6.5, accuracy: 0.001)
            XCTAssertEqual(loadedRoom.notchFilters[0].q, 5.2, accuracy: 0.001)
            XCTAssertEqual(loadedRoom.overallGainDB, -1.5, accuracy: 0.001)

            let loadedLoudness = try XCTUnwrap(upgraded.profiles.first { $0.id == v150LoudnessID })
            XCTAssertEqual(loadedLoudness.sourceBandMode, .tenBand)
            XCTAssertEqual(loadedLoudness.bands, v150Bands)
            XCTAssertEqual(loadedLoudness.overallGainDB, -2.0, accuracy: 0.001)

            // Normal editing and saving of a valid upgraded profile preserves all profiles
            var draft = CalibrationProfileDraft(loadedRoom, locale: Locale(identifier: "en_US_POSIX"))
            draft.name = "Living Room Edited"
            draft.notes = "Updated notes"
            draft.overallGainDB = -3.0
            let edited = try XCTUnwrap(draft.updatedProfile)
            let didSave = await upgraded.saveEditedProfile(edited)
            XCTAssertTrue(didSave)

            let reloaded = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await reloaded.waitForProfileLoad()
            XCTAssertEqual(reloaded.profiles.map(\.id), [legacyID, v150RoomID, v150LoudnessID])
            let reloadedRoom = try XCTUnwrap(reloaded.profiles.first { $0.id == v150RoomID })
            XCTAssertEqual(reloadedRoom.name, "Living Room Edited")
            XCTAssertEqual(reloadedRoom.notes, "Updated notes")
            XCTAssertEqual(reloadedRoom.overallGainDB, -3.0, accuracy: 0.001)
            XCTAssertEqual(reloadedRoom.notchFilters.count, 2)
        }
    }

    func testMeasuredRoomProfileRejectsCorruptStorageWithoutSwitchingCorrection() async throws {
        try await withStorage { url, defaults, engine in
            let bytes = Data("{".utf8)
            try bytes.write(to: url)
            let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await calibration.waitForProfileLoad()
            let active = CalibrationProfile(name: "Current", type: .roomCorrection)
            calibration.activateProfile(active)

            let measured = CalibrationProfile(name: "Measured", type: .roomCorrection)
            XCTAssertFalse(calibration.saveAndActivateMeasuredRoomProfile(measured) {
                XCTFail("Playback must not change when the profile was not saved")
            })
            XCTAssertEqual(calibration.activeProfile, active)
            XCTAssertEqual(defaults.string(forKey: "activeCalibrationProfileID"), active.id.uuidString)
            XCTAssertTrue(calibration.profiles.isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testMeasuredRoomProfileWriteFailurePreservesActiveAndCanRetry() async throws {
        try await withStorage { url, defaults, engine in
            let previous = CalibrationProfile(name: "Measured", type: .roomCorrection)
            try JSONEncoder().encode([previous]).write(to: url)
            let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await calibration.waitForProfileLoad()
            calibration.activateProfile(previous)
            let backup = url.deletingLastPathComponent().appendingPathComponent("previous.json")
            try FileManager.default.moveItem(at: url, to: backup)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            var measured = previous
            measured.notchFilters = [.init(frequency: 125, gain: -4, q: 2)]

            XCTAssertFalse(calibration.saveAndActivateMeasuredRoomProfile(measured) {
                XCTFail("Playback must not change when the profile was not saved")
            })
            XCTAssertEqual(calibration.activeProfile, previous)
            XCTAssertEqual(calibration.profiles, [previous])
            calibration.flushProfileWrites()

            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: backup, to: url)
            var didPreparePlayback = false
            XCTAssertTrue(calibration.saveAndActivateMeasuredRoomProfile(measured) {
                didPreparePlayback = true
                XCTAssertEqual(calibration.activeProfile, previous)
                XCTAssertEqual(
                    try? JSONDecoder().decode([CalibrationProfile].self, from: Data(contentsOf: url)),
                    [measured]
                )
            })
            XCTAssertTrue(didPreparePlayback)
            XCTAssertEqual(calibration.activeProfile, measured)
            XCTAssertEqual(calibration.profiles, [measured])
            let saved = try JSONDecoder().decode([CalibrationProfile].self, from: Data(contentsOf: url))
            XCTAssertEqual(saved, [measured])
        }
    }

    func testMeasuredRoomProfileRejectsInvalidCorrectionWithoutWriting() async throws {
        try await withStorage { url, defaults, engine in
            let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await calibration.waitForProfileLoad()
            let invalid = CalibrationProfile(name: "Measured", type: .roomCorrection, overallGainDB: .nan)

            XCTAssertFalse(calibration.saveAndActivateMeasuredRoomProfile(invalid) {
                XCTFail("Playback must not change when the profile was not saved")
            })
            XCTAssertNil(calibration.activeProfile)
            XCTAssertTrue(calibration.profiles.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    private func withStorage(_ test: (URL, UserDefaults, AudioEngine) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProfilePersistenceTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) } catch {
                XCTFail("Fixture cleanup failed: \(error)")
            }
        }
        let suite = "ProfilePersistenceTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = CoreAudioEngine()
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: core,
            enableRouting: { _ in true }, disableRouting: { _ in }
        )
        try await test(directory.appendingPathComponent("profiles.json"), defaults, engine)
    }
}
