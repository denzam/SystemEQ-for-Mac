//
//  AutoEQModelsTests.swift
//  SystemEQ for MacTests
//
//  Unit tests for AutoEQ data models
//

import SQLite3
@testable import SystemEQ_for_Mac
import XCTest

@MainActor
final class EQDatabaseFixtureTests: XCTestCase {
    private func withFixture(
        fts: Bool = false, bands10: Int = 10, bands31: Int = 31,
        gain: String = "0", preamp: String = "-3", presetSource: String = "NULL",
        target: String = "NULL", additionalPresets: String = "", body: (EQDatabase) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.sqlite")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        defer { if let writer { sqlite3_close(writer) } }
        var sql = """
        CREATE TABLE headphones(id INTEGER PRIMARY KEY, brand TEXT, model TEXT, type TEXT, source TEXT);
        CREATE TABLE presets(id INTEGER PRIMARY KEY, headphone_id INTEGER, source TEXT, author TEXT, target_curve TEXT, preamp_gain REAL, is_hand_crafted INTEGER, is_recommended INTEGER);
        CREATE TABLE fixed_band_10(preset_id INTEGER, band_index INTEGER, gain REAL);
        CREATE TABLE graphic_eq_31(preset_id INTEGER, band_index INTEGER, gain REAL);
        CREATE TABLE metadata(key TEXT, value TEXT);
        INSERT INTO metadata VALUES('version', '2026-10-03');
        INSERT INTO headphones VALUES(1, 'Apple', 'AirPods Pro (2nd gen)', NULL, 'fixture');
        INSERT INTO presets VALUES(1, 1, \(presetSource), NULL, \(target), \(preamp), 0, 1);
        \(additionalPresets)
        """
        for index in 0..<bands10 {
            sql += "INSERT INTO fixed_band_10 VALUES(1, \(index), \(gain));\n"
        }
        for index in 0..<bands31 {
            sql += "INSERT INTO graphic_eq_31 VALUES(1, \(index), \(gain));\n"
        }
        if fts {
            sql += """
            CREATE VIRTUAL TABLE headphones_fts USING fts5(brand, model, type, content='headphones', content_rowid='id');
            INSERT INTO headphones_fts(headphones_fts) VALUES('rebuild');
            """
        }
        var error: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(writer, sql, nil, nil, &error)
        let message = error.map { String(cString: $0) } ?? "SQLite fixture failed"
        sqlite3_free(error)
        XCTAssertEqual(status, SQLITE_OK, message)
        guard status == SQLITE_OK else { return }
        sqlite3_close(writer)
        writer = nil
        let database = EQDatabase(databaseURL: url)
        XCTAssertTrue(database.isAvailable)
        try body(database)
    }

    func testPunctuationSearchAndNullableMetadata() throws {
        try withFixture(fts: true) { database in
            XCTAssertEqual(database.searchHeadphones("AirPods Pro (2nd gen)").first?.id, 1)
            XCTAssertEqual(database.searchHeadphones("\"AirPods\" - Pro^").first?.id, 1)
            let loaded = AutoEQDatabaseService(database: database).load(headphoneID: 1)
            XCTAssertEqual(loaded?.preset.author, "fixture")
            XCTAssertEqual(loaded?.preset.source, "fixture")
            XCTAssertNil(loaded?.preset.targetCurve)
            XCTAssertEqual(loaded?.preset.displayName, "fixture")
            XCTAssertEqual(loaded?.gains10.count, 10)
            XCTAssertEqual(loaded?.gains31.count, 31)
        }
    }

    func testMissingFTSTableFallsBackToLike() throws {
        try withFixture { database in
            XCTAssertEqual(database.searchHeadphones("AirPods Pro").first?.id, 1)
            XCTAssertEqual(database.searchHeadphones("fixture").first?.id, 1)
            XCTAssertEqual(database.readVersion(), "2026-10-03")
        }
    }

    func testDatabaseSuppressesUnknownAndLegacyPlaceholderTargets() throws {
        let placeholder = AppConstants.EQ.defaultTarget
        for target in ["NULL", "''", "char(9, 32, 10)", "'prefix' || char(0) || 'suffix'", "'\(placeholder)'"] {
            try withFixture(target: target) { database in
                let service = AutoEQDatabaseService(database: database)
                let candidate = AutoEQDatabaseService.candidate(
                    DatabaseHeadphone(
                        id: 1,
                        brand: "Apple",
                        model: "AirPods Pro (2nd gen)",
                        type: "",
                        source: "fixture"
                    )
                )
                XCTAssertNil(service.targetCurve(for: candidate.path))
                let saved = AutoEQState.Identity(
                    name: "AirPods",
                    source: "fixture",
                    path: candidate.path,
                    rawText: "EQDatabase.db",
                    target: placeholder
                )
                var imported = saved
                imported.target = nil
                XCTAssertEqual(service.displayIdentity(saved), imported)
                XCTAssertEqual(service.displayIdentity(imported), imported)
            }
        }
    }

    func testDatabasePreservesExplicitAndCommunityTargets() throws {
        let placeholder = AppConstants.EQ.defaultTarget
        for (source, target) in [("'fixture'", "Documented target"), ("'community'", placeholder)] {
            try withFixture(presetSource: source, target: "'\(target)'") { database in
                let service = AutoEQDatabaseService(database: database)
                let candidate = AutoEQDatabaseService.candidate(
                    DatabaseHeadphone(
                        id: 1,
                        brand: "Apple",
                        model: "AirPods Pro (2nd gen)",
                        type: "",
                        source: "fixture"
                    )
                )
                XCTAssertEqual(service.targetCurve(for: candidate.path), target)
                let identity = AutoEQState.Identity(
                    name: "AirPods",
                    source: "fixture",
                    path: candidate.path,
                    rawText: "EQDatabase.db",
                    target: target
                )
                XCTAssertEqual(service.displayIdentity(identity), identity)
            }
        }
    }

    func testDocumentedTargetsRankAheadOfEmptyAndLegacyTargets() throws {
        try withFixture(target: "''", additionalPresets: """
        INSERT INTO presets VALUES(2, 1, NULL, NULL, '\(AppConstants.EQ.defaultTarget)', -3, 0, 1);
        INSERT INTO presets VALUES(3, 1, NULL, NULL, 'Harman 2018', -3, 0, 1);
        INSERT INTO presets VALUES(4, 1, NULL, NULL, 'JM-1', -3, 0, 1);
        """) { database in
            let presets = database.getPresets(for: 1)
            XCTAssertEqual(presets.prefix(2).map(\.id), [4, 3])
            XCTAssertEqual(database.getRecommendedPreset(for: 1)?.id, 4)
        }
    }

    func testIncompleteAndNonFinitePresetsAreRejected() throws {
        for counts in [(9, 31), (10, 30)] {
            try withFixture(bands10: counts.0, bands31: counts.1) { database in
                XCTAssertNil(AutoEQDatabaseService(database: database).load(headphoneID: 1))
            }
        }
        try withFixture(gain: "1e999") { database in
            XCTAssertNil(AutoEQDatabaseService(database: database).load(headphoneID: 1))
        }
        try withFixture(preamp: "1e999") { database in
            XCTAssertNil(AutoEQDatabaseService(database: database).load(headphoneID: 1))
        }
    }

    func testMissingDatabaseIsUnavailable() {
        XCTAssertFalse(EQDatabase(databaseURL: nil).isAvailable)
    }

    func testReverseInsertionOrderPreservesDistinguishedPriorityButExposesUntiedCrinacleRigTie() throws {
        struct PresetSignature: Equatable {
            let source: String
            let author: String
            let targetCurve: String?
            let preampGain: Float
            let isRecommended: Bool
        }

        func signatures(for rows: [(
            source: String,
            author: String,
            target: String,
            preamp: Float,
            handCrafted: Int,
            recommended: Int
        )]) throws -> ([PresetSignature], PresetSignature?) {
            var sql = ""
            for (offset, row) in rows.enumerated() {
                let id = offset + 2
                sql += "INSERT INTO presets VALUES(\(id), 1, '\(row.source)', '\(row.author)', '\(row.target)', \(row.preamp), \(row.handCrafted), \(row.recommended));\n"
            }
            var list: [PresetSignature] = []
            var picked: PresetSignature?
            try withFixture(target: "''", additionalPresets: sql) { database in
                let withoutBaseline = database.getPresets(for: 1).filter { $0.id != 1 }
                list = withoutBaseline.map {
                    PresetSignature(
                        source: $0.source,
                        author: $0.author,
                        targetCurve: $0.targetCurve,
                        preampGain: $0.preampGain,
                        isRecommended: $0.isRecommended
                    )
                }
                if let best = withoutBaseline.first(where: \.isRecommended) ?? withoutBaseline.first {
                    picked = PresetSignature(
                        source: best.source,
                        author: best.author,
                        targetCurve: best.targetCurve,
                        preampGain: best.preampGain,
                        isRecommended: best.isRecommended
                    )
                }
            }
            return (list, picked)
        }

        let distinguished: [(
            source: String,
            author: String,
            target: String,
            preamp: Float,
            handCrafted: Int,
            recommended: Int
        )] = [
            ("oratory1990", "oratory1990", "", -5.2, 1, 1),
            ("community", "UserA", "JM-1", -4.1, 1, 0),
            ("rtings", "rtings", "Harman 2018", -3.3, 0, 0),
            ("crinacle", "crinacle", "", -6.0, 0, 0)
        ]

        let forwardDistinguished = try signatures(for: distinguished)
        let reverseDistinguished = try signatures(for: distinguished.reversed())
        XCTAssertEqual(forwardDistinguished.0, reverseDistinguished.0)
        XCTAssertEqual(forwardDistinguished.1, reverseDistinguished.1)

        // When two Crinacle measurements share source/author/target/flags (no rig stored in DB),
        // insertion order decides getRecommendedPreset() (-7.4 dB vs -4.0 dB, matching PR #41 on 7Hz x Crinacle Zero
        // 2).
        var forwardPreamp: Float?
        var reversePreamp: Float?
        try withFixture(target: "''", additionalPresets: """
        INSERT INTO headphones VALUES(2, '7Hz', 'x Crinacle Zero 2', 'in-ear', 'crinacle');
        INSERT INTO presets VALUES(2, 2, 'crinacle', 'crinacle', '', -7.4, 0, 0);
        INSERT INTO presets VALUES(3, 2, 'crinacle', 'crinacle', '', -4.0, 0, 0);
        """) { database in
            forwardPreamp = database.getRecommendedPreset(for: 2)?.preampGain
        }
        try withFixture(target: "''", additionalPresets: """
        INSERT INTO headphones VALUES(2, '7Hz', 'x Crinacle Zero 2', 'in-ear', 'crinacle');
        INSERT INTO presets VALUES(2, 2, 'crinacle', 'crinacle', '', -4.0, 0, 0);
        INSERT INTO presets VALUES(3, 2, 'crinacle', 'crinacle', '', -7.4, 0, 0);
        """) { database in
            reversePreamp = database.getRecommendedPreset(for: 2)?.preampGain
        }
        XCTAssertEqual(try XCTUnwrap(forwardPreamp), -7.4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(reversePreamp), -4.0, accuracy: 0.001)
    }

    func testMeasurementRigResolvesCrinacleTieAndExposesPerRigCandidates() throws {
        func fixtureSQL(firstRig: String, firstPreamp: Float, secondRig: String, secondPreamp: Float) -> String {
            var sql = """
            ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
            CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
            INSERT INTO headphones VALUES(2, '7Hz', 'x Crinacle Zero 2', 'in-ear', 'crinacle');
            INSERT INTO presets VALUES(2, 2, 'crinacle', 'crinacle', '', \(firstPreamp), 0, 0, '\(firstRig)');
            INSERT INTO presets VALUES(3, 2, 'crinacle', 'crinacle', '', \(secondPreamp), 0, 0, '\(secondRig)');
            """
            for presetID in [2, 3] {
                for index in 0..<10 {
                    sql += "\nINSERT INTO fixed_band_10 VALUES(\(presetID), \(index), \(presetID == 2 ? firstPreamp : secondPreamp));"
                }
                for index in 0..<31 {
                    sql += "\nINSERT INTO graphic_eq_31 VALUES(\(presetID), \(index), 0);"
                }
                sql += "\nINSERT INTO parametric_bands VALUES(\(presetID), 0, 'PK', \(presetID == 2 ? 1000 : 2000), -2.5, 1.4);"
            }
            return sql
        }

        try withFixture(
            fts: true,
            target: "''",
            additionalPresets: fixtureSQL(
                firstRig: "Bruel & Kjaer 4620 in-ear",
                firstPreamp: -7.4,
                secondRig: "711 in-ear",
                secondPreamp: -4.0
            )
        ) { forwardDB in
            try withFixture(
                fts: true,
                target: "''",
                additionalPresets: fixtureSQL(
                    firstRig: "711 in-ear",
                    firstPreamp: -4.0,
                    secondRig: "Bruel & Kjaer 4620 in-ear",
                    secondPreamp: -7.4
                )
            ) { reverseDB in
                // Recommended selection is invariant to insertion order once measurement_rig is present
                let fRec = forwardDB.getRecommendedPreset(for: 2)
                let rRec = reverseDB.getRecommendedPreset(for: 2)
                XCTAssertEqual(fRec?.measurementRig, "711 in-ear")
                XCTAssertEqual(rRec?.measurementRig, "711 in-ear")
                XCTAssertEqual(try XCTUnwrap(fRec?.preampGain), -4.0, accuracy: 0.001)
                XCTAssertEqual(try XCTUnwrap(rRec?.preampGain), -4.0, accuracy: 0.001)

                let service = AutoEQDatabaseService(database: forwardDB)
                let candidates = service.searchCandidates(for: "7Hz Zero 2")
                    .filter { AutoEQDatabaseService.source(from: $0) == "crinacle" }
                XCTAssertEqual(candidates.count, 2)
                XCTAssertEqual(
                    candidates.map(\.display),
                    [
                        "7Hz x Crinacle Zero 2 · crinacle · 711 in-ear",
                        "7Hz x Crinacle Zero 2 · crinacle · Bruel & Kjaer 4620 in-ear"
                    ]
                )

                let loaded711 = try XCTUnwrap(service.load(headphoneID: 2, path: candidates[0].path))
                let loadedBK = try XCTUnwrap(service.load(headphoneID: 2, path: candidates[1].path))
                XCTAssertEqual(loaded711.preset.measurementRig, "711 in-ear")
                XCTAssertEqual(loaded711.preset.preampGain, -4.0, accuracy: 0.001)
                XCTAssertEqual(loadedBK.preset.measurementRig, "Bruel & Kjaer 4620 in-ear")
                XCTAssertEqual(loadedBK.preset.preampGain, -7.4, accuracy: 0.001)
                XCTAssertEqual(service.measurementRig(for: candidates[0].path), "711 in-ear")
                XCTAssertEqual(service.measurementRig(for: candidates[1].path), "Bruel & Kjaer 4620 in-ear")

                let canonicalBK = try service.loadCanonical(headphoneID: 2, path: candidates[1].path)
                XCTAssertEqual(canonicalBK.preset.measurementRig, "Bruel & Kjaer 4620 in-ear")
                XCTAssertEqual(canonicalBK.preset.preampGain, -7.4, accuracy: 0.001)

                // Legacy 3-component path still resolves deterministically
                let legacyHeadphone = try XCTUnwrap(forwardDB.headphone(
                    brand: "7Hz", model: "x Crinacle Zero 2", source: "crinacle"
                ))
                let legacyCandidate = AutoEQDatabaseService.candidate(legacyHeadphone)
                let loadedLegacy = try XCTUnwrap(service.load(headphoneID: 2, path: legacyCandidate.path))
                XCTAssertEqual(loadedLegacy.preset.measurementRig, "711 in-ear")

                // Negative cases: malformed path segment counts, bad base64, and nonexistent rig fail closed
                for malformed in ["", "random", "database:only:two", "database:a:b:c:d", "database:!!!:b:c:d:e"] {
                    XCTAssertNil(AutoEQDatabaseService.candidateIdentity(from: malformed))
                    XCTAssertNil(service.load(headphoneID: 2, path: malformed))
                    XCTAssertThrowsError(try service.loadCanonical(headphoneID: 2, path: malformed))
                }
                let unknownRigPath = "database:" + ["crinacle", "7Hz", "x Crinacle Zero 2", "Unknown Rig", ""]
                    .map { Data($0.utf8).base64EncodedString() }
                    .joined(separator: ":")
                XCTAssertNil(service.load(headphoneID: 2, path: unknownRigPath))
                XCTAssertThrowsError(try service.loadCanonical(headphoneID: 2, path: unknownRigPath))
            }
        }
    }

    func testLegacyFavoriteUsesTheVerifiedResponseInsteadOfTheCurrentDefault() throws {
        let fixtures = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, 'Example', 'Model', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', '', -7.4, 0, 0, 'B&K');
        INSERT INTO presets VALUES(3, 2, 'fixture', 'fixture', '', -4.0, 0, 1, '711');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2000, -2.5, 1.4);
        """
        try withFixture(additionalPresets: fixtures) { database in
            let service = AutoEQDatabaseService(database: database)
            let headphone = try XCTUnwrap(database.headphone(brand: "Example", model: "Model", source: "fixture"))
            let path = AutoEQDatabaseService.candidate(headphone).path
            let legacy = savedFavorite(path: path)
            let archive = [path: ["": "ec2979a7b3107c87a09569941fa06f257790a165ab24289529ad1563b71e6087"]]
            guard case let .resolved(restored) = service.resolveFavorite(legacy, legacySignatures: archive) else {
                return XCTFail("The verified favorite must resolve without asking")
            }
            let loaded = try service.loadCanonical(headphoneID: headphone.id, path: restored.path)
            XCTAssertEqual(database.getRecommendedPreset(for: headphone.id)?.measurementRig, "711")
            XCTAssertEqual(loaded.preset.measurementRig, "B&K")
            XCTAssertEqual(loaded.preset.preampGain, -7.4, accuracy: 0.001)
            XCTAssertNotEqual(restored.path, path)

            guard case let .choose(options) = service.resolveFavorite(legacy, legacySignatures: [:]) else {
                return XCTFail("Unknown history must require a choice")
            }
            let selected = try XCTUnwrap(options.first { service.measurementRig(for: $0.path) == "711" })
            guard case let .resolved(explicit) = service.resolveFavorite(savedFavorite(path: selected.path)) else {
                return XCTFail("An explicitly selected rig must resolve directly")
            }
            XCTAssertEqual(explicit.path, selected.path)
        }
    }

    func testHistoricalFavoriteIndexIsIncludedInTheAppBundle() throws {
        let resource = try XCTUnwrap(Bundle.main.url(forResource: "AutoEQLegacyFavorites", withExtension: "json"))
        struct Index: Decodable {
            let releases: [String]
            let signatures: [String: [String: String]]
        }
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: resource))
        XCTAssertTrue(index.releases.contains("v1.5.0"))
        XCTAssertGreaterThan(index.signatures.count, 100)
    }

    func testChangedHistoricalSignatureRequiresChoiceAndSupportsUnspecifiedRig() throws {
        let fixtures = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, '7Hz', 'x Crinacle Zero 2', 'in-ear', 'crinacle');
        INSERT INTO presets VALUES(2, 2, 'crinacle', 'crinacle', '', -7.4, 0, 0, '');
        INSERT INTO presets VALUES(3, 2, 'crinacle', 'crinacle', '', -4.0, 0, 0, '711 in-ear');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2000, -2.5, 1.4);
        """
        try withFixture(additionalPresets: fixtures) { database in
            let service = AutoEQDatabaseService(database: database)
            let headphone = try XCTUnwrap(database.headphone(
                brand: "7Hz",
                model: "x Crinacle Zero 2",
                source: "crinacle"
            ))
            let legacy = savedFavorite(path: AutoEQDatabaseService.candidate(headphone).path)
            guard case let .choose(options) = service.resolveFavorite(legacy) else {
                return XCTFail("The historical frequency response could not be verified")
            }
            XCTAssertEqual(options.count, 2)
            let presets = try options.map { try service.loadCanonical(headphoneID: headphone.id, path: $0.path).preset }
            XCTAssertEqual(Set(presets.map(\.id)), [2, 3])
            let exact = try XCTUnwrap(options.first { $0.path.hasSuffix(":exact") })
            XCTAssertNil(service.measurementRig(for: exact.path))
            let persisted = savedFavorite(path: exact.path)
            guard case let .resolved(selected) = service.resolveFavorite(persisted) else {
                return XCTFail("An explicitly chosen unspecified rig must still resolve")
            }
            XCTAssertEqual(selected.path, exact.path)
        }
    }

    func testVariantsWithTheSameRigAndTargetKeepDistinctResponses() throws {
        let fixtures = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, 'Example', 'Model', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', 'Harman', -3, 0, 0, '711');
        INSERT INTO presets VALUES(3, 2, 'fixture', 'fixture', 'Harman', -3, 0, 0, '711');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2000, -2.5, 1.4);
        """
        try withFixture(additionalPresets: fixtures) { database in
            let service = AutoEQDatabaseService(database: database)
            let headphone = try XCTUnwrap(database.headphone(brand: "Example", model: "Model", source: "fixture"))
            let legacy = savedFavorite(path: AutoEQDatabaseService.candidate(headphone).path)
            guard case let .choose(options) = service.resolveFavorite(legacy) else {
                return XCTFail("Distinct responses must be selectable even with matching labels")
            }
            XCTAssertEqual(Set(options.map(\.display)).count, 2)
            let targets = try options
                .map { try service.loadCanonical(headphoneID: headphone.id, path: $0.path).preset.id }
            XCTAssertEqual(Set(targets), [2, 3])
            let selected = try XCTUnwrap(options.last)
            guard case let .resolved(restored) = service.resolveFavorite(savedFavorite(path: selected.path)) else {
                return XCTFail("An identical label must not make a confirmed response ambiguous")
            }
            XCTAssertEqual(restored.path, selected.path)
        }
    }

    func testLegacyPlaceholderDoesNotSilentlyChooseADifferentSoleTarget() throws {
        try withFixture(target: "'Harman over-ear 2018'") { database in
            let service = AutoEQDatabaseService(database: database)
            let candidate = try XCTUnwrap(service.searchCandidates(for: "AirPods Pro").first)
            let legacy = savedFavorite(path: candidate.path, target: AppConstants.EQ.defaultTarget)
            guard case let .choose(options) = service.resolveFavorite(legacy) else {
                return XCTFail("The different available target requires confirmation")
            }
            XCTAssertEqual(options.count, 1)
        }
    }

    func testStoredFingerprintRejectsChangedResponseAndMatchesExactSoleSearchCandidate() throws {
        let fixtures = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, 'Unique', 'Model', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', 'Harman', -4.0, 0, 1, '711');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, 4.0, 1.4);
        """
        var saved: FavoritePreset?
        var searchPath = ""
        var exactSolePath = ""
        try withFixture(fts: true, additionalPresets: fixtures) { database in
            let service = AutoEQDatabaseService(database: database)
            let searchCandidate = try XCTUnwrap(
                service.searchCandidates(for: "Unique").first { AutoEQDatabaseService.source(from: $0) == "fixture" }
            )
            searchPath = searchCandidate.path
            let fingerprint = try XCTUnwrap(service.fingerprint(for: searchPath))
            let directFavorite = FavoritePreset(
                id: "fav-unique",
                name: searchCandidate.display,
                source: "fixture",
                target: "Harman",
                path: searchPath,
                timestamp: .distantPast,
                fingerprint: fingerprint
            )
            saved = directFavorite

            guard case .resolved = service.resolveFavorite(directFavorite) else {
                return XCTFail("Matching stored fingerprint must resolve directly")
            }

            // Confirming a sole preset replacement yields an :exact path that must still match search candidate.
            let legacy = savedFavorite(path: searchPath, target: AppConstants.EQ.defaultTarget)
            guard case let .choose(options) = service.resolveFavorite(legacy), let exact = options.first else {
                return XCTFail("Expected single replacement candidate")
            }
            exactSolePath = exact.path
            let pinnedExact = FavoritePreset(
                id: "pinned-sole",
                name: searchCandidate.display,
                source: "fixture",
                target: "Harman",
                path: exactSolePath,
                timestamp: .distantPast,
                fingerprint: fingerprint
            )
            XCTAssertNotEqual(exactSolePath, searchPath)
            XCTAssertTrue(service.favorite(pinnedExact, matchesPath: searchPath))
        }

        // Future catalog update keeps the same rig/target label but changes filter gain (+4 -> +8 dB).
        let updatedFixtures = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, 'Unique', 'Model', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', 'Harman', -4.0, 0, 1, '711');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, 8.0, 1.4);
        """
        try withFixture(fts: true, additionalPresets: updatedFixtures) { updatedDB in
            let service = AutoEQDatabaseService(database: updatedDB)
            let existing = try XCTUnwrap(saved)
            guard case let .choose(options) = service.resolveFavorite(existing) else {
                return XCTFail("Changed response with same rig/target must ask confirmation")
            }
            XCTAssertEqual(options.count, 1)
            XCTAssertFalse(service.favorite(existing, matchesPath: searchPath))
        }
    }

    func testUnqualifiedFavoriteFingerprintBeatsHistoricalSubstitutionAndUnresolvedLegacyNeverMatchesVariant() throws {
        let singleSQL = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, '7Hz', 'ZeroTwo', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', '', -4.0, 0, 1, '711');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        """
        var saved3Part: FavoritePreset?
        var base3PartPath = ""
        try withFixture(fts: true, target: "''", additionalPresets: singleSQL) { db in
            let service = AutoEQDatabaseService(database: db)
            let headphone = try XCTUnwrap(db.headphone(brand: "7Hz", model: "ZeroTwo", source: "fixture"))
            base3PartPath = AutoEQDatabaseService.candidate(headphone).path
            let fp711 = try XCTUnwrap(service.fingerprint(for: base3PartPath))
            saved3Part = FavoritePreset(
                id: "saved-3part",
                name: "7Hz ZeroTwo · fixture",
                source: "fixture",
                target: "",
                path: base3PartPath,
                timestamp: .distantPast,
                fingerprint: fp711
            )
        }

        // Catalog update adds a second variant ('B&K') whose historical digest exists in archive.
        let multiSQL = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, '7Hz', 'ZeroTwo', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', '', -4.0, 0, 1, '711');
        INSERT INTO presets VALUES(3, 2, 'fixture', 'fixture', '', -7.4, 0, 0, 'B&K');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2000, -2.5, 1.4);
        """
        try withFixture(fts: true, target: "''", additionalPresets: multiSQL) { db in
            let service = AutoEQDatabaseService(database: db)
            let saved = try XCTUnwrap(saved3Part)
            let candidates = service.searchCandidates(for: "ZeroTwo")
                .filter { AutoEQDatabaseService.source(from: $0) == "fixture" }
            let cand711 = try XCTUnwrap(candidates.first { service.measurementRig(for: $0.path) == "711" })
            let candBK = try XCTUnwrap(candidates.first { service.measurementRig(for: $0.path) == "B&K" })
            let fpBK = try XCTUnwrap(service.fingerprint(for: candBK.path))
            let archivePointingToBK = [base3PartPath: ["": fpBK]]

            guard case let .resolved(resolved) = service.resolveFavorite(saved, legacySignatures: archivePointingToBK)
            else {
                return XCTFail("Stored fingerprint must resolve to the original 711 response")
            }
            XCTAssertEqual(service.measurementRig(for: resolved.path), "711")
            XCTAssertTrue(service.favorite(saved, matchesPath: cand711.path))
            XCTAssertFalse(service.favorite(saved, matchesPath: candBK.path))

            // Unresolved legacy 3-part favorite without fingerprint must never match recommended 711 star.
            let unresolvedLegacy = savedFavorite(path: base3PartPath)
            guard case .choose = service.resolveFavorite(unresolvedLegacy, legacySignatures: [:]) else {
                return XCTFail("Expected choice for ambiguous legacy favorite")
            }
            XCTAssertFalse(service.favorite(unresolvedLegacy, matchesPath: cand711.path))
            XCTAssertFalse(service.favorite(unresolvedLegacy, matchesPath: candBK.path))
        }
    }

    func testSolePresetChangedTargetLegacyFavoriteDoesNotMatchSearchCandidate() throws {
        let parametricSQL = """
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO parametric_bands VALUES(1, 0, 'PK', 1000, -2.5, 1.4);
        """
        try withFixture(fts: true, target: "'Harman over-ear 2018'", additionalPresets: parametricSQL) { database in
            let service = AutoEQDatabaseService(database: database)
            let searchCandidate = try XCTUnwrap(service.searchCandidates(for: "AirPods Pro").first)
            let legacy = savedFavorite(path: searchCandidate.path, target: AppConstants.EQ.defaultTarget)
            guard case .choose = service.resolveFavorite(legacy) else {
                return XCTFail("Changed sole preset target must require confirmation")
            }
            XCTAssertFalse(service.favorite(legacy, matchesPath: searchCandidate.path))

            let fp = try XCTUnwrap(service.fingerprint(for: searchCandidate.path))
            let withMatchingFp = FavoritePreset(
                id: "sole-fp-changed-target",
                name: searchCandidate.display,
                source: "oratory1990",
                target: AppConstants.EQ.defaultTarget,
                path: searchCandidate.path,
                timestamp: .distantPast,
                fingerprint: fp
            )
            guard case .choose = service.resolveFavorite(withMatchingFp) else {
                return XCTFail("Changed sole preset target with matching fingerprint must require confirmation")
            }
            XCTAssertFalse(service.favorite(withMatchingFp, matchesPath: searchCandidate.path))
        }
    }

    func testActiveLegacyThreePartPresetMatchesSavedFingerprintWithoutDuplicate() throws {
        let multiSQL = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, '7Hz', 'ZeroTwo', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', '', -4.0, 0, 1, '711');
        INSERT INTO presets VALUES(3, 2, 'fixture', 'fixture', '', -7.4, 0, 0, 'B&K');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2000, -2.5, 1.4);
        """
        try withFixture(fts: true, target: "''", additionalPresets: multiSQL) { db in
            let service = AutoEQDatabaseService(database: db)
            let headphone = try XCTUnwrap(db.headphone(brand: "7Hz", model: "ZeroTwo", source: "fixture"))
            let base3PartPath = AutoEQDatabaseService.candidate(headphone).path
            let recommendedFingerprint = try XCTUnwrap(service.fingerprint(for: base3PartPath))
            let saved = FavoritePreset(
                id: "active-3part",
                name: headphone.displayName,
                source: "fixture",
                target: nil,
                path: base3PartPath,
                timestamp: .distantPast,
                fingerprint: recommendedFingerprint
            )
            XCTAssertTrue(service.favorite(saved, matchesPath: base3PartPath))

            let unresolvedLegacy = savedFavorite(path: base3PartPath)
            XCTAssertFalse(service.favorite(unresolvedLegacy, matchesPath: base3PartPath))
        }
    }

    func testQualifiedFavoriteWithFingerprintResolvesAndLoadsAfterVariantCollision() throws {
        let collidingSQL = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, 'Example', 'Collide', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', 'Harman', -3.0, 0, 1, '711');
        INSERT INTO presets VALUES(3, 2, 'fixture', 'fixture', 'Harman', -6.0, 0, 0, '711');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2500, 3.0, 1.4);
        """
        try withFixture(fts: true, additionalPresets: collidingSQL) { db in
            let service = AutoEQDatabaseService(database: db)
            let headphone = try XCTUnwrap(db.headphone(brand: "Example", model: "Collide", source: "fixture"))
            let variants = service.searchCandidates(for: "Collide")
                .filter { AutoEQDatabaseService.source(from: $0) == "fixture" }
            XCTAssertEqual(variants.count, 2)
            let targetVariant = try XCTUnwrap(variants.first {
                (try? service.loadCanonical(headphoneID: headphone.id, path: $0.path).preset.id) == 3
            })
            let targetPreset = try service.loadCanonical(headphoneID: headphone.id, path: targetVariant.path).preset
            let storedFingerprint = try XCTUnwrap(service.fingerprint(for: targetVariant.path))
            let oldFivePartPath = AutoEQDatabaseService.candidate(
                headphone, preset: targetPreset, includeRig: true, includeTarget: true, exact: false
            ).path
            let favorite = FavoritePreset(
                id: "colliding-qualified",
                name: "Collide",
                source: "fixture",
                target: "Harman",
                path: oldFivePartPath,
                timestamp: .distantPast,
                fingerprint: storedFingerprint
            )
            guard case let .resolved(resolved) = service.resolveFavorite(favorite) else {
                return XCTFail("Qualified favorite with stored fingerprint must disambiguate colliding presets")
            }
            let loaded = try service.loadCanonical(headphoneID: headphone.id, path: resolved.path)
            XCTAssertEqual(loaded.preset.id, 3)
            XCTAssertTrue(service.favorite(favorite, matchesPath: targetVariant.path))
            XCTAssertTrue(service.favorite(favorite, matchesPath: resolved.path))
        }
    }

    func testTargetMismatchBlocksResolutionAndStarForFingerprintFavorites() throws {
        let multiSQL = """
        ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO headphones VALUES(2, '7Hz', 'ZeroTarget', 'in-ear', 'fixture');
        INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', 'New Target', -4.0, 0, 1, '711');
        INSERT INTO presets VALUES(3, 2, 'fixture', 'fixture', 'Other Target', -7.4, 0, 0, 'B&K');
        INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
        INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2000, -2.5, 1.4);
        """
        try withFixture(fts: true, additionalPresets: multiSQL) { db in
            let service = AutoEQDatabaseService(database: db)
            let headphone = try XCTUnwrap(db.headphone(brand: "7Hz", model: "ZeroTarget", source: "fixture"))
            let base3PartPath = AutoEQDatabaseService.candidate(headphone).path
            let candNew = try XCTUnwrap(
                service.searchCandidates(for: "ZeroTarget")
                    .first {
                        AutoEQDatabaseService.source(from: $0) == "fixture" && service
                            .measurementRig(for: $0.path) == "711"
                    }
            )
            let fpNew = try XCTUnwrap(service.fingerprint(for: candNew.path))

            let threePartStaleTarget = FavoritePreset(
                id: "3part-stale-target",
                name: headphone.displayName,
                source: "fixture",
                target: "Old Target",
                path: base3PartPath,
                timestamp: .distantPast,
                fingerprint: fpNew
            )
            guard case .choose = service.resolveFavorite(threePartStaleTarget) else {
                return XCTFail("Mismatched target on 3-part favorite must prompt instead of silent resolve")
            }
            XCTAssertFalse(service.favorite(threePartStaleTarget, matchesPath: candNew.path))
            XCTAssertFalse(service.favorite(threePartStaleTarget, matchesPath: base3PartPath))

            let qualifiedStaleTarget = FavoritePreset(
                id: "qualified-stale-target",
                name: candNew.display,
                source: "fixture",
                target: "Old Target",
                path: candNew.path,
                timestamp: .distantPast,
                fingerprint: fpNew
            )
            guard case .choose = service.resolveFavorite(qualifiedStaleTarget) else {
                return XCTFail("Mismatched target on qualified favorite must prompt instead of silent resolve")
            }
            XCTAssertFalse(service.favorite(qualifiedStaleTarget, matchesPath: candNew.path))

            let archiveStaleTarget = FavoritePreset(
                id: "archive-stale-target",
                name: headphone.displayName,
                source: "fixture",
                target: "Old Target",
                path: base3PartPath,
                timestamp: .distantPast,
                fingerprint: nil
            )
            let legacyArchive = [base3PartPath: ["Old Target": fpNew]]
            guard case .choose = service.resolveFavorite(archiveStaleTarget, legacySignatures: legacyArchive) else {
                return XCTFail("Mismatched target on historical archive favorite must prompt instead of silent resolve")
            }
            XCTAssertFalse(service.favorite(archiveStaleTarget, matchesPath: candNew.path))

            // Finding 4: active 3-part path matches previously starred A even after recommended switches to B.
            let candOther = try XCTUnwrap(
                service.searchCandidates(for: "ZeroTarget")
                    .first {
                        AutoEQDatabaseService.source(from: $0) == "fixture" && service
                            .measurementRig(for: $0.path) == "B&K"
                    }
            )
            let fpOther = try XCTUnwrap(service.fingerprint(for: candOther.path))
            let savedOldActive = FavoritePreset(
                id: "active-3part-old-recommended",
                name: headphone.displayName,
                source: "fixture",
                target: "Other Target",
                path: base3PartPath,
                timestamp: .distantPast,
                fingerprint: fpOther
            )
            guard case let .resolved(resolvedOther) = service.resolveFavorite(savedOldActive) else {
                return XCTFail("Old 3-part active favorite with matching target & fingerprint must resolve to B&K")
            }
            XCTAssertEqual(service.measurementRig(for: resolvedOther.path), "B&K")
            XCTAssertTrue(service.favorite(savedOldActive, matchesPath: base3PartPath))

            // Finding 5: old qualified path missing target in path disambiguates via favorite.target and loads cleanly.
            let twoTargetsOnSameRigSQL = """
            ALTER TABLE presets ADD COLUMN measurement_rig TEXT DEFAULT '';
            CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
            INSERT INTO headphones VALUES(2, 'TargetPair', 'ModelX', 'in-ear', 'fixture');
            INSERT INTO presets VALUES(2, 2, 'fixture', 'fixture', 'Target A', -4.0, 0, 1, '711');
            INSERT INTO presets VALUES(3, 2, 'fixture', 'fixture', 'Target B', -6.0, 0, 0, '711');
            INSERT INTO parametric_bands VALUES(2, 0, 'PK', 1000, -2.5, 1.4);
            INSERT INTO parametric_bands VALUES(3, 0, 'PK', 2000, -2.5, 1.4);
            """
            try withFixture(fts: true, additionalPresets: twoTargetsOnSameRigSQL) { pairDB in
                let pairService = AutoEQDatabaseService(database: pairDB)
                let pairHeadphone = try XCTUnwrap(pairDB.headphone(
                    brand: "TargetPair",
                    model: "ModelX",
                    source: "fixture"
                ))
                let partialQualifiedPath = AutoEQDatabaseService.candidate(
                    pairHeadphone,
                    preset: DatabasePreset(
                        id: 2, headphoneId: 2, source: "fixture", author: "fixture",
                        targetCurve: nil, measurementRig: "711", preampGain: -4,
                        isHandCrafted: false, isRecommended: true
                    ),
                    includeRig: true,
                    includeTarget: false,
                    exact: false
                ).path
                let favMissingTargetInPath = FavoritePreset(
                    id: "old-qualified-missing-target",
                    name: "ModelX",
                    source: "fixture",
                    target: "Target A",
                    path: partialQualifiedPath,
                    timestamp: .distantPast,
                    fingerprint: nil
                )
                guard case let .resolved(upgraded) = pairService.resolveFavorite(favMissingTargetInPath) else {
                    return XCTFail("Old qualified path with matching favorite.target must resolve")
                }
                let loaded = try pairService.loadCanonical(headphoneID: pairHeadphone.id, path: upgraded.path)
                XCTAssertEqual(loaded.preset.id, 2)
            }

            // Re-starring old 3-part active preset disambiguates by actual applied DSP signature (not current
            // recommended).
            guard case let .resolved(resolvedPath, resolvedTarget, resolvedFp) = service.resolveActiveFavorite(
                path: base3PartPath,
                activeFingerprint: fpOther,
                activeTarget: nil
            ) else {
                return XCTFail("Active signature must resolve exact variant when re-starring legacy 3-part path")
            }
            XCTAssertEqual(resolvedTarget, "Other Target")
            XCTAssertEqual(resolvedFp, fpOther)
            XCTAssertEqual(service.measurementRig(for: resolvedPath), "B&K")
            let restarred = FavoritePreset(
                id: "restarred-bk",
                name: headphone.displayName,
                source: "fixture",
                target: resolvedTarget,
                path: resolvedPath,
                timestamp: .distantPast,
                fingerprint: resolvedFp
            )
            XCTAssertTrue(service.favorite(
                restarred,
                matchesPath: base3PartPath,
                activeFingerprint: fpOther,
                activeTarget: nil
            ))
            let wrongRec = FavoritePreset(
                id: "wrong-rec-711",
                name: candNew.display,
                source: "fixture",
                target: "New Target",
                path: candNew.path,
                timestamp: .distantPast,
                fingerprint: fpNew
            )
            XCTAssertFalse(service.favorite(
                wrongRec,
                matchesPath: base3PartPath,
                activeFingerprint: fpOther,
                activeTarget: nil
            ))
            guard case .choose = service.resolveActiveFavorite(
                path: base3PartPath,
                activeFingerprint: nil,
                activeTarget: nil
            ) else {
                return XCTFail("Ambiguous 3-part active path without active fingerprint must require explicit choice")
            }
        }
    }

    func testSolePresetStoredFingerprintOverridesStaleHistoricalArchive() throws {
        let parametricSQL = """
        CREATE TABLE parametric_bands(preset_id INTEGER, band_index INTEGER, filter_type TEXT, frequency REAL, gain REAL, q_factor REAL);
        INSERT INTO parametric_bands VALUES(1, 0, 'PK', 1000, -2.5, 1.4);
        """
        try withFixture(fts: true, target: "'Harman'", additionalPresets: parametricSQL) { db in
            let service = AutoEQDatabaseService(database: db)
            let headphone = try XCTUnwrap(
                db.headphone(brand: "Apple", model: "AirPods Pro (2nd gen)", source: "fixture")
            )
            let basePath = AutoEQDatabaseService.candidate(headphone).path
            let fp = try XCTUnwrap(service.fingerprint(for: basePath))
            let favorite = FavoritePreset(
                id: "sole-stored-fp",
                name: headphone.displayName,
                source: "fixture",
                target: "Harman",
                path: basePath,
                timestamp: .distantPast,
                fingerprint: fp
            )
            let staleArchive = [basePath: ["Harman": String(repeating: "0", count: 64)]]
            guard case let .resolved(resolved) = service.resolveFavorite(favorite, legacySignatures: staleArchive)
            else {
                return XCTFail("Stored fingerprint on sole preset must override stale historical archive")
            }
            XCTAssertEqual(resolved.path, basePath)

            let differentActiveFingerprint = String(repeating: "f", count: 64)
            guard case .choose = service.resolveActiveFavorite(
                path: basePath,
                activeFingerprint: differentActiveFingerprint,
                activeTarget: "Harman"
            ) else {
                return XCTFail(
                    "Changed sole preset response must prompt rather than silently matching stale active state"
                )
            }
            XCTAssertFalse(service.favorite(
                favorite,
                matchesPath: basePath,
                activeFingerprint: differentActiveFingerprint,
                activeTarget: "Harman"
            ))

            // Stale embedded-SHA & partial qualified active paths must resolve cleanly with activeFingerprint or
            // prompt.
            let staleEmbeddedPath = AutoEQDatabaseService.candidate(
                headphone,
                preset: DatabasePreset(
                    id: 1, headphoneId: 1, source: "fixture", author: "fixture",
                    targetCurve: "Harman", measurementRig: nil, preampGain: -3,
                    isHandCrafted: false, isRecommended: true
                ),
                includeRig: true,
                includeTarget: true,
                exact: true
            ).path + ":" + String(repeating: "a", count: 64)
            guard case let .resolved(repairedPath, repairedTarget, repairedFp) = service.resolveActiveFavorite(
                path: staleEmbeddedPath,
                activeFingerprint: fp,
                activeTarget: "Harman"
            ) else {
                return XCTFail("Stale embedded-SHA qualified active path must resolve via activeFingerprint")
            }
            XCTAssertEqual(repairedTarget, "Harman")
            XCTAssertEqual(repairedFp, fp)
            let repairedFav = FavoritePreset(
                id: "repaired-stale-embedded",
                name: headphone.displayName,
                source: "fixture",
                target: repairedTarget,
                path: repairedPath,
                timestamp: .distantPast,
                fingerprint: repairedFp
            )
            XCTAssertTrue(service.favorite(
                repairedFav,
                matchesPath: staleEmbeddedPath,
                activeFingerprint: fp,
                activeTarget: "Harman"
            ))
            guard case .choose = service.resolveActiveFavorite(
                path: staleEmbeddedPath,
                activeFingerprint: nil,
                activeTarget: "Harman"
            ) else {
                return XCTFail("Stale embedded-SHA active path without activeFingerprint must require confirmation")
            }
        }
    }

    private func savedFavorite(path: String, target: String? = nil) -> FavoritePreset {
        FavoritePreset(id: "legacy", name: "Favorite", source: nil, target: target, path: path, timestamp: .distantPast)
    }
}

@MainActor
final class AutoEQModelsTests: XCTestCase {
    // MARK: - ParametricBand Tests

    func testParametricBand_codableRoundtrip() throws {
        let original = ParametricBand(
            frequency: 1000.0,
            gain: 6.0,
            q: 1.4,
            filterType: .peak
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ParametricBand.self, from: data)

        XCTAssertEqual(decoded.frequency, original.frequency, accuracy: 0.001)
        XCTAssertEqual(decoded.gain, original.gain, accuracy: 0.001)
        XCTAssertEqual(decoded.q, original.q, accuracy: 0.001)
        XCTAssertEqual(decoded.filterType, original.filterType)
    }

    func testParametricBand_defaultFilterType_isPeak() throws {
        // JSON without filterType should default to .peak
        let json = """
        {"frequency": 500.0, "gain": 3.0, "q": 1.0}
        """
        guard let data = json.data(using: .utf8) else {
            XCTFail("Failed to create data from JSON string")
            return
        }
        let decoded = try JSONDecoder().decode(ParametricBand.self, from: data)

        XCTAssertEqual(
            decoded.filterType,
            .peak,
            "Missing filterType should default to .peak"
        )
    }

    func testParametricBand_allFilterTypes_codable() throws {
        let filterTypes: [FilterType] = [.peak, .lowShelf, .highShelf, .lowPass, .highPass, .notch]

        for type in filterTypes {
            let band = ParametricBand(frequency: 1000, gain: 0, q: 1.0, filterType: type)
            let data = try JSONEncoder().encode(band)
            let decoded = try JSONDecoder().decode(ParametricBand.self, from: data)
            XCTAssertEqual(
                decoded.filterType,
                type,
                "FilterType \(type.rawValue) should survive Codable roundtrip"
            )
        }
    }

    func testParametricBand_uniqueIDs() {
        let band1 = ParametricBand(frequency: 1000, gain: 0, q: 1.0)
        let band2 = ParametricBand(frequency: 1000, gain: 0, q: 1.0)

        XCTAssertNotEqual(
            band1.id,
            band2.id,
            "Each ParametricBand should have a unique ID"
        )
    }

    // MARK: - EQPreset Tests

    func testEQPreset_codableRoundtrip() throws {
        let bands = [
            ParametricBand(frequency: 100, gain: 3.0, q: 0.7, filterType: .lowShelf),
            ParametricBand(frequency: 1000, gain: -2.0, q: 1.4, filterType: .peak),
            ParametricBand(frequency: 8000, gain: 1.5, q: 0.7, filterType: .highShelf)
        ]

        let original = EQPreset(
            id: "test-preset",
            name: "Test Preset",
            source: .autoeq,
            targetCurve: .harman2018,
            measurementRig: .GRAS,
            bands: bands,
            preamp: -2.5
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(EQPreset.self, from: data)

        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.name, original.name)
        XCTAssertEqual(decoded.source, original.source)
        XCTAssertEqual(decoded.preamp, original.preamp, accuracy: 0.001)
        XCTAssertEqual(decoded.bands.count, original.bands.count)
    }

    func testEQPreset_computedProperties() {
        let preset = EQPreset(
            id: "test",
            name: "My Preset",
            source: .custom,
            bands: [ParametricBand(frequency: 1000, gain: 3.0, q: 1.0)],
            preamp: -1.5
        )

        XCTAssertEqual(preset.displayName, "My Preset")
        XCTAssertEqual(preset.preampGain, -1.5, accuracy: 0.001)
        XCTAssertEqual(preset.sourceDisplayName, "Custom")
        XCTAssertEqual(preset.parametricBands.count, 1)
    }

    // MARK: - FilterType Tests

    func testFilterType_rawValues() {
        XCTAssertEqual(FilterType.peak.rawValue, "PK")
        XCTAssertEqual(FilterType.lowShelf.rawValue, "LS")
        XCTAssertEqual(FilterType.highShelf.rawValue, "HS")
        XCTAssertEqual(FilterType.lowPass.rawValue, "LP")
        XCTAssertEqual(FilterType.highPass.rawValue, "HP")
        XCTAssertEqual(FilterType.allPass.rawValue, "AP")
        XCTAssertEqual(FilterType.bandPass.rawValue, "BP")
        XCTAssertEqual(FilterType.notch.rawValue, "NO")
    }

    func testFilterType_caseIterable() {
        // Should have all 9 cases
        XCTAssertEqual(FilterType.allCases.count, 9)
    }

    // MARK: - PresetSource Tests

    func testPresetSource_rawValues() {
        XCTAssertEqual(PresetSource.opra.rawValue, "OPRA")
        XCTAssertEqual(PresetSource.autoeq.rawValue, "AutoEQ")
        XCTAssertEqual(PresetSource.custom.rawValue, "Custom")
        XCTAssertEqual(PresetSource.database.rawValue, "Database")
    }

    // MARK: - AutoEQConstants Tests

    func testAutoEQConstants_tenBandFrequencies() {
        let freqs = AutoEQConstants.tenBandFrequencies
        XCTAssertEqual(freqs.count, 10, "Should have exactly 10 frequencies")
        XCTAssertEqual(freqs.first ?? 0, 31.5, accuracy: 0.001)
        XCTAssertEqual(freqs.last ?? 0, 16000, accuracy: 0.001)

        // Frequencies should be in ascending order
        for i in 1..<freqs.count {
            XCTAssertGreaterThan(
                freqs[i],
                freqs[i - 1],
                "Frequencies should be sorted ascending"
            )
        }
    }

    func testAutoEQConstants_thirtyOneBandFrequencies() {
        let freqs = AutoEQConstants.thirtyOneBandFrequencies
        XCTAssertEqual(freqs.count, 31, "Should have exactly 31 frequencies")
        XCTAssertEqual(freqs.first ?? 0, 20, accuracy: 0.001)
        XCTAssertEqual(freqs.last ?? 0, 20000, accuracy: 0.001)

        for i in 1..<freqs.count {
            XCTAssertGreaterThan(
                freqs[i],
                freqs[i - 1],
                "Frequencies should be sorted ascending"
            )
        }
    }

    func testAutoEQConstants_thirtyOneCenters_matchesFrequencies() {
        XCTAssertEqual(
            AutoEQConstants.thirtyOneCenters,
            AutoEQConstants.thirtyOneBandFrequencies,
            "thirtyOneCenters should be an alias for thirtyOneBandFrequencies"
        )
    }

    // MARK: - HeadphoneModel Tests

    func testHeadphoneModel_init() {
        let model = HeadphoneModel(
            id: "hd600",
            name: "Sennheiser HD 600",
            brand: "Sennheiser",
            model: "HD 600"
        )

        XCTAssertEqual(model.id, "hd600")
        XCTAssertEqual(model.brand, "Sennheiser")
        XCTAssertTrue(model.presets.isEmpty)
        XCTAssertNil(model.metadata)
    }

    // MARK: - BandMode Tests

    func testBandMode_rawValues() {
        XCTAssertEqual(BandMode.ten.rawValue, "10")
        XCTAssertEqual(BandMode.thirtyOne.rawValue, "31")
    }

    func testDatabaseCandidate_usesStableDatabasePath() {
        let headphone = DatabaseHeadphone(
            id: 42,
            brand: "Sennheiser",
            model: "HD 600",
            type: "over-ear",
            source: "oratory1990"
        )

        let candidate = AutoEQView.databaseCandidate(headphone)

        XCTAssertTrue(candidate.path.hasPrefix("database:"))
        XCTAssertEqual(candidate.name, "42")
        XCTAssertEqual(candidate.display, "Sennheiser HD 600 · oratory1990")
        XCTAssertEqual(AutoEQView.databaseSource(from: candidate), "oratory1990")
        let identity = AutoEQView.databaseIdentity(from: candidate.path)
        XCTAssertEqual(identity?.brand, "Sennheiser")
        XCTAssertEqual(identity?.model, "HD 600")
        XCTAssertEqual(identity?.source, "oratory1990")

        let rebuiltDatabaseRow = DatabaseHeadphone(
            id: 9001,
            brand: headphone.brand,
            model: headphone.model,
            type: headphone.type,
            source: headphone.source
        )
        XCTAssertEqual(AutoEQView.databaseCandidate(rebuiltDatabaseRow).path, candidate.path)
    }

    func testQuickImportPrefersTheRequestedModelAndAuthor() {
        let model = "DT 770 PRO X"
        let standard = AutoEQView.databaseCandidate(
            DatabaseHeadphone(id: 1, brand: "Beyerdynamic", model: model, type: "over-ear", source: "Alpagan Barut")
        )
        let limited = AutoEQView.databaseCandidate(
            DatabaseHeadphone(
                id: 2,
                brand: "Beyerdynamic",
                model: model + " Limited Edition",
                type: "over-ear",
                source: "oratory1990"
            )
        )
        let classic = AutoEQView.databaseCandidate(
            DatabaseHeadphone(
                id: 3,
                brand: "Beyerdynamic",
                model: "DT 770 Pro",
                type: "over-ear",
                source: "oratory1990"
            )
        )
        let candidates = [classic, limited, standard]

        for query in [
            "Beyerdynamic DT 770 PRO X Alpagan Barut",
            "DT 770 PRO X Alpagan Barut",
            "Alpagan Barut Beyerdynamic DT 770 PRO X",
            "Beyerdynamic DT 770 PRO X Alpagan",
            "Beyerdynamic DT 770 PRO X",
            "DT 770 PRO X"
        ] {
            let ranked = AutoEQView.rankCandidates(candidates, query: query)
            XCTAssertEqual(ranked.first?.path, standard.path, query)
            XCTAssertEqual(AutoEQView.quickImportCandidate(ranked, query: query)?.path, standard.path, query)
        }

        XCTAssertEqual(
            AutoEQView.quickImportCandidate(candidates, query: "Beyerdynamic DT 770 PRO X Limited Edition")?.path,
            limited.path
        )
        XCTAssertEqual(
            AutoEQView.quickImportCandidate(candidates, query: "Beyerdynamic DT 770 Pro")?.path,
            classic.path
        )
    }

    func testFallbackIndexRejectsEmptyOrUnrelatedResponses() {
        for text in ["", " \n\t", "# Unavailable", "[Help](https://example.com)", "[Docs](./docs/README.md)"] {
            XCTAssertThrowsError(try AutoEQLegacyRepository.fallbackIndexEntries(from: Data(text.utf8))) { error in
                XCTAssertEqual((error as? URLError)?.code, .cannotParseResponse)
            }
        }
    }

    func testFallbackIndexRejectsInvalidUTF8() {
        for data in [Data([0xFF]), Data([0xC3, 0x28])] {
            XCTAssertThrowsError(try AutoEQLegacyRepository.fallbackIndexEntries(from: data)) { error in
                XCTAssertEqual((error as? URLError)?.code, .cannotDecodeContentData)
            }
        }
    }

    func testFallbackIndexRejectsMalformedLinksAndPaths() {
        let responses = [
            "[Docs](./docs/user/README.md)",
            "(./oratory1990/over-ear/Sennheiser%20HD%20600)",
            "[Traversal](./../over-ear/Model)",
            "[Encoded traversal](./%2E%2E/over-ear/Model)",
            "[Empty source](.//over-ear/Model)",
            "[Nested](./oratory1990/over-ear/extra/Model)",
            "[File](./oratory1990/over-ear/README.md)",
            "[Invalid escape](./oratory1990/over-ear/Model%ZZ)",
            "[Encoded slash](./oratory1990/over-ear/Model%2FOther)"
        ]
        for text in responses {
            XCTAssertThrowsError(try AutoEQLegacyRepository.fallbackIndexEntries(from: Data(text.utf8))) { error in
                XCTAssertEqual((error as? URLError)?.code, .cannotParseResponse)
            }
        }
    }

    func testFallbackIndexAcceptsMeasurementRigCategoriesAndModelPeriods() throws {
        let text = """
        [Altiat](./new-source/GRAS%20RA0045%20over-ear/Altiat%20Cal.1H)
        [Custom Art](./new-source/711%20in-ear/Custom%20Art%20Ei.3)
        [Earbud](./new-source/earbud/Example%20Earbud)
        """
        let entries = try AutoEQLegacyRepository.fallbackIndexEntries(from: Data(text.utf8))
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.first(where: { $0.brand == "Altiat" })?.model, "Cal.1H")
        XCTAssertEqual(Set(entries.compactMap(\.type)), Set(["GRAS RA0045 over-ear", "711 in-ear", "earbud"]))
        XCTAssertTrue(entries.allSatisfy { $0.source == "new-source" })
    }

    func testFallbackIndexPreservesSourceModelAndPresetPaths() throws {
        let text = "[Sennheiser HD 600](./oratory1990/over-ear/Sennheiser%20HD%20600)\n"
        let entries = try AutoEQLegacyRepository.fallbackIndexEntries(from: Data(text.utf8))
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entry.brand, "Sennheiser")
        XCTAssertEqual(entry.model, "HD 600")
        XCTAssertEqual(entry.source, "oratory1990")
        XCTAssertEqual(entry.type, "over-ear")
        XCTAssertEqual(entry.pathReadme, "results/oratory1990/over-ear/Sennheiser HD 600/README.md")
        XCTAssertEqual(
            entry.pathParametric,
            "results/oratory1990/over-ear/Sennheiser HD 600/Sennheiser HD 600 ParametricEQ.txt"
        )
        XCTAssertEqual(
            entry.pathFixedBandEQ,
            "results/oratory1990/over-ear/Sennheiser HD 600/Sennheiser HD 600 FixedBandEQ.txt"
        )
        XCTAssertEqual(
            entry.pathGraphicEQ,
            "results/oratory1990/over-ear/Sennheiser HD 600/Sennheiser HD 600 GraphicEQ.txt"
        )
    }

    func testFallbackIndexDecodesParenthesesAndTwoWordBrands() throws {
        let text = """
        [HIFIMAN](./oratory1990/over-ear/HIFIMAN%20HE400se%20(non-stealth%20magnet))
        [Audio Technica](./oratory1990/over-ear/Audio%20Technica%20ATH-M50x)
        """
        let entries = try AutoEQLegacyRepository.fallbackIndexEntries(from: Data(text.utf8))
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first(where: { $0.brand == "HIFIMAN" })?.model, "HE400se (non-stealth magnet)")
        XCTAssertEqual(entries.first(where: { $0.brand == "Audio Technica" })?.model, "ATH-M50x")
    }

    func testFallbackIndexDeduplicatesLinksWithoutMergingDifferentSources() throws {
        let text = """
        [One](./oratory1990/over-ear/Sennheiser%20HD%20600)
        [Duplicate](./oratory1990/over-ear/Sennheiser%20HD%20600)
        [Other source](./rtings/over-ear/Sennheiser%20HD%20600)
        """
        let entries = try AutoEQLegacyRepository.fallbackIndexEntries(from: Data(text.utf8))
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(Set(entries.compactMap(\.source)), Set(["oratory1990", "rtings"]))
    }

    func testDirectBands_preservesDatabaseGains() throws {
        let centers = [31.5, 63.0, 125.0]
        let gains: [Float] = [-1.5, 2.25, 0.0]

        let bands = try XCTUnwrap(AutoEQView.directBands(centers: centers, gains: gains))

        XCTAssertEqual(bands.map(\.freq), centers)
        XCTAssertEqual(bands.map(\.gain), gains.map(Double.init))
    }

    func testDirectBands_rejectsInvalidDatabaseRows() {
        XCTAssertNil(AutoEQView.directBands(centers: [31.5], gains: []))
        XCTAssertNil(AutoEQView.directBands(centers: [31.5], gains: [.nan]))
    }

    func testBundledDatabase_providesSearchableTenAndThirtyOneBandPreset() throws {
        let database = EQDatabase.shared
        XCTAssertTrue(database.isAvailable)

        let headphone = try XCTUnwrap(database.searchHeadphones("Sennheiser HD 600").first(where: {
            $0.brand == "Sennheiser" && $0.model == "HD 600" && $0.source == "oratory1990"
        }))
        let preset = try XCTUnwrap(database.getRecommendedPreset(for: headphone.id))
        let gains10 = database.getFixedBand10(presetId: preset.id)
        let gains31 = database.getGraphicEQ31(presetId: preset.id)

        XCTAssertEqual(gains10.count, 10)
        XCTAssertEqual(gains31.count, 31)
        XCTAssertNotNil(AutoEQView.directBands(
            centers: AutoEQConstants.tenBandFrequencies.map(Double.init),
            gains: gains10
        ))
        XCTAssertNotNil(AutoEQView.directBands(
            centers: AutoEQConstants.thirtyOneBandFrequencies.map(Double.init),
            gains: gains31
        ))
    }

    func testDatabaseServiceLoadsBothModesWithoutView() throws {
        let service = AutoEQDatabaseService(database: .shared)
        let id = try XCTUnwrap(service.headphoneID(
            brand: "Sennheiser", model: "HD 800", source: "Innerfidelity"
        ))
        let imported = try XCTUnwrap(service.load(headphoneID: id))
        XCTAssertEqual(imported.gains10.count, 10)
        XCTAssertEqual(imported.gains31.count, 31)
        XCTAssertEqual(imported.preset.headphoneId, id)
        XCTAssertNil(service.load(headphoneID: -1))
    }

    func testExactHeadphoneLookupPreservesSourceAndRejectsPartialIdentity() throws {
        let database = EQDatabase.shared
        let headphone = try XCTUnwrap(database.headphone(
            brand: "Sennheiser", model: "HD 800", source: "Innerfidelity"
        ))
        XCTAssertEqual(headphone.model, "HD 800")
        XCTAssertEqual(headphone.source, "Innerfidelity")
        let results = database.searchHeadphones("Sennheiser HD 800")
        XCTAssertEqual(results.first?.model, "HD 800")
        XCTAssertTrue(results.contains { $0.id == headphone.id })
        XCTAssertNotNil(database.getRecommendedPreset(for: headphone.id))
        XCTAssertNil(database.headphone(brand: "Sennheiser", model: "HD 80", source: "Innerfidelity"))
        XCTAssertNil(database.headphone(brand: "Sennheiser", model: "HD 800", source: "missing"))
    }

    func testBundledDatabase_presetMetadataFallsBackWhenStoredFieldsAreEmpty() throws {
        let database = EQDatabase.shared
        XCTAssertTrue(database.isAvailable)

        let headphone = try XCTUnwrap(database.searchHeadphones("Sennheiser HD 600").first(where: {
            $0.brand == "Sennheiser" && $0.model == "HD 600" && $0.source == "oratory1990"
        }))
        let preset = try XCTUnwrap(database.getRecommendedPreset(for: headphone.id))

        XCTAssertEqual(preset.source, headphone.source)
        XCTAssertEqual(preset.author, headphone.source)
        XCTAssertNil(preset.targetCurve)
        XCTAssertFalse(preset.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func testBundledDatabase_exposesSeparateMeasurementRigsForMultiRigModels() throws {
        let database = EQDatabase.shared
        XCTAssertTrue(database.isAvailable)
        let service = AutoEQDatabaseService(database: database)
        let zero2 = service.searchCandidates(for: "7Hz x Crinacle Zero 2")
            .filter {
                let id = AutoEQDatabaseService.identity(from: $0.path)
                return id?.brand == "7Hz" && id?.model == "x Crinacle Zero 2" && id?.source == "crinacle"
            }
        XCTAssertEqual(zero2.count, 2)
        XCTAssertEqual(
            Set(zero2.compactMap { service.measurementRig(for: $0.path) }),
            ["711 in-ear", "Bruel & Kjaer 4620 in-ear"]
        )
        let preamps = try zero2.map { candidate in
            let headphoneID = try XCTUnwrap(service.headphoneID(from: candidate))
            return try service.loadCanonical(headphoneID: headphoneID, path: candidate.path).preset.preampGain
        }
        XCTAssertEqual(preamps.sorted(), [-7.4, -4.0])
    }
}
