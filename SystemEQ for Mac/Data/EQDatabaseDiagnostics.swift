//
//  EQDatabaseDiagnostics.swift
//  SystemEQ for Mac
//
//  Debug-only diagnostic helper for EQDatabase.
//  It reports database state and never asserts; use the XCTest target for pass/fail checks.
//

import Foundation

#if DEBUG
    enum EQDatabaseDiagnostics {
        static func run() {
            dlog("EQDatabase diagnostics started", category: .database)

            // Check if database is available
            guard EQDatabase.shared.isAvailable else {
                dlog("EQDatabase not available - diagnostics skipped", level: .warning, category: .database)
                return
            }

            // Diagnostic 1: Database stats
            let stats = EQDatabase.shared.getDatabaseStats()
            dlog(
                "Database loaded: \(stats.headphones) headphones, \(stats.presets) presets, \(stats.sizeMB) MB",
                category: .database
            )

            // Diagnostic 2: Search
            let results = EQDatabase.shared.searchHeadphones("Sennheiser HD 600")
            dlog("Diagnostic search results: \(results.count) found", category: .database)

            guard let headphone = results.first else {
                dlog(
                    "Diagnostic search returned no results; remaining checks skipped",
                    level: .warning,
                    category: .database
                )
                return
            }
            dlog("First result: \(headphone.displayName)", category: .database)

            // Diagnostic 3: Get presets
            let presets = EQDatabase.shared.getPresets(for: headphone.id)
            dlog("Presets for \(headphone.displayName): \(presets.count)", category: .database)

            guard let preset = presets.first else {
                dlog(
                    "No presets for \(headphone.displayName); remaining checks skipped",
                    level: .warning,
                    category: .database
                )
                return
            }
            dlog("Preset: \(preset.displayName), Preamp: \(preset.preampGain) dB", category: .database)

            // Diagnostic 4: Get EQ bands
            let bands10 = EQDatabase.shared.getFixedBand10(presetId: preset.id)
            dlog("10-band EQ: \(bands10.count) bands", category: .database)

            let bands31 = EQDatabase.shared.getGraphicEQ31(presetId: preset.id)
            dlog("31-band EQ: \(bands31.count) bands", category: .database)

            dlog("EQDatabase diagnostics finished", level: .info, category: .database)
        }
    }
#endif
