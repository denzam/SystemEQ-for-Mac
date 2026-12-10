import CryptoKit
import Foundation

struct AutoEQDatabaseImport {
    let preset: DatabasePreset
    let gains10: [Float]
    let gains31: [Float]
}

struct AutoEQDatabaseService {
    static let candidatePrefix = "database:"

    enum FavoriteResolution {
        case resolved(SearchCandidate)
        case choose([SearchCandidate])
        case unavailable
    }

    enum ActiveFavoriteResolution {
        case resolved(path: String, target: String?, fingerprint: String?)
        case choose([SearchCandidate])
        case unavailable
    }

    private struct LegacyFavorites: Decodable {
        let signatures: [String: [String: String]]
    }

    private static let legacySignatures: [String: [String: String]] = {
        guard let url = Bundle.main.url(forResource: "AutoEQLegacyFavorites", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(LegacyFavorites.self, from: data)
        else { return [:] }
        return index.signatures
    }()

    let database: EQDatabase

    func search(_ query: String) -> [DatabaseHeadphone] {
        database.searchHeadphones(query)
    }

    func headphoneID(brand: String, model: String, source: String) -> Int? {
        database.headphone(brand: brand, model: model, source: source)?.id
    }

    func load(headphoneID: Int, path: String? = nil) -> AutoEQDatabaseImport? {
        guard let preset = preset(for: path, headphoneID: headphoneID) else { return nil }
        let gains10 = database.getFixedBand10(presetId: preset.id)
        let gains31 = database.getGraphicEQ31(presetId: preset.id)
        guard gains10.count == 10, gains31.count == 31,
              gains10.allSatisfy(\.isFinite), gains31.allSatisfy(\.isFinite),
              preset.preampGain.isFinite else { return nil }
        return AutoEQDatabaseImport(preset: preset, gains10: gains10, gains31: gains31)
    }

    func loadCanonical(
        headphoneID: Int,
        path: String? = nil
    ) throws -> (preset: DatabasePreset, input: AutoEQImportedPreset) {
        guard let preset = preset(for: path, headphoneID: headphoneID)
        else { throw AutoEQImportError.invalidSource }
        let input = try database.canonicalPreset(presetId: preset.id, legacy: preset.source != "community")
        return (preset, input)
    }

    func preset(for path: String?, headphoneID: Int) -> DatabasePreset? {
        let presets = database.getPresets(for: headphoneID)
        guard let path else {
            return presets.first { $0.isRecommended } ?? presets.first
        }
        guard let qualified = Self.candidateIdentity(from: path) else { return nil }
        if qualified.exact || qualified.measurementRig != nil || qualified.targetCurve != nil {
            let matches = matchingPresets(presets, identity: qualified)
            return matches.count == 1 || qualified.signature != nil ? matches.first : nil
        }
        return presets.first { $0.isRecommended } ?? presets.first
    }

    private static func matches(_ preset: DatabasePreset, identity: CandidateIdentity) -> Bool {
        (preset.measurementRig == identity.measurementRig || (!identity.exact && identity.measurementRig == nil)) &&
            (preset.targetCurve == identity.targetCurve || (!identity.exact && identity.targetCurve == nil))
    }

    private func matchingPresets(_ presets: [DatabasePreset], identity: CandidateIdentity) -> [DatabasePreset] {
        let matches = presets.filter { Self.matches($0, identity: identity) }
        guard let fingerprint = identity.signature else { return matches }
        return matches.filter { signature(for: $0) == fingerprint }
    }

    static func candidate(_ headphone: DatabaseHeadphone) -> SearchCandidate {
        let identity = [headphone.source, headphone.brand, headphone.model]
            .map { Data($0.utf8).base64EncodedString() }
            .joined(separator: ":")
        return SearchCandidate(
            path: candidatePrefix + identity,
            name: String(headphone.id),
            display: "\(headphone.displayName) · \(headphone.source)",
            isParametric: false
        )
    }

    static func candidate(
        _ headphone: DatabaseHeadphone,
        preset: DatabasePreset,
        includeRig: Bool,
        includeTarget: Bool,
        exact: Bool = false
    ) -> SearchCandidate {
        var displayParts = [headphone.displayName, headphone.source]
        let rig = includeRig ? preset.measurementRig : nil
        let target = includeTarget ? preset.targetCurve : nil
        if let rig, !rig.isEmpty {
            displayParts.append(rig)
        }
        if let target, !target.isEmpty {
            displayParts.append(target)
        }
        let encoded = [
            headphone.source,
            headphone.brand,
            headphone.model,
            rig ?? "",
            target ?? ""
        ]
        .map { Data($0.utf8).base64EncodedString() }
        .joined(separator: ":")
        return SearchCandidate(
            path: candidatePrefix + encoded + (exact ? ":exact" : ""),
            name: String(headphone.id),
            display: displayParts.joined(separator: " · "),
            isParametric: false
        )
    }

    func searchCandidates(for query: String) -> [SearchCandidate] {
        search(query).flatMap { headphone in
            let variants = variantCandidates(for: headphone, presets: database.getPresets(for: headphone.id))
            return variants.isEmpty ? [Self.candidate(headphone)] : variants.map(\.candidate)
        }
    }

    private func variantCandidates(
        for headphone: DatabaseHeadphone,
        presets: [DatabasePreset]
    ) -> [(preset: DatabasePreset, candidate: SearchCandidate)] {
        guard presets.count > 1 else { return [] }
        let rigsDiffer = Set(presets.map(\.measurementRig)).count > 1
        let targetsDiffer = Set(presets.map(\.targetCurve)).count > 1
        return presets.enumerated().compactMap { index, preset in
            let standard = Self.candidate(
                headphone, preset: preset, includeRig: rigsDiffer, includeTarget: targetsDiffer
            )
            let exact = Self.candidate(headphone, preset: preset, includeRig: true, includeTarget: true, exact: true)
            if let unique = [standard, exact].first(where: { candidate in
                guard let identity = Self.candidateIdentity(from: candidate.path),
                      identity.exact || identity.measurementRig != nil || identity.targetCurve != nil
                else { return false }
                let matches = matchingPresets(presets, identity: identity)
                return matches.count == 1 && matches.first?.id == preset.id
            }) {
                return (preset, unique)
            }
            guard let fingerprint = signature(for: preset) else { return nil }
            let candidate = SearchCandidate(
                path: exact.path + ":" + fingerprint, name: exact.name,
                display: exact.display + " · \(preset.author) · " + String(
                    format: "%+.1f dB · %d",
                    preset.preampGain,
                    index + 1
                ),
                isParametric: false
            )
            guard let identity = Self.candidateIdentity(from: candidate.path),
                  matchingPresets(presets, identity: identity).first?.id == preset.id else { return nil }
            return (preset, candidate)
        }
    }

    func resolveFavorite(
        _ favorite: FavoritePreset,
        legacySignatures: [String: [String: String]] = AutoEQDatabaseService.legacySignatures
    ) -> FavoriteResolution {
        guard let identity = Self.candidateIdentity(from: favorite.path),
              let headphone = database.headphone(brand: identity.brand, model: identity.model, source: identity.source)
        else { return .unavailable }

        let presets = database.getPresets(for: headphone.id)
        let isQualified = identity.exact || identity.measurementRig != nil || identity.targetCurve != nil
        let legacyCandidate = Self.candidate(headphone)
        let savedTarget = favorite.target.flatMap { $0.isEmpty ? nil : $0 }
        let historical = legacySignatures[legacyCandidate.path]?[favorite.target ?? ""]
        let savedFingerprint = favorite.fingerprint ?? identity.signature
        if isQualified {
            let matches = matchingPresets(presets, identity: identity).filter { preset in
                Self.target(savedTarget, matches: preset) &&
                    (savedFingerprint.map { signature(for: preset) == $0 } ?? true)
            }
            if let matched = matches.first,
               matches.count == 1 || (identity.signature != nil && !matches.isEmpty) {
                let resolvedPath: String = if identity.signature == nil {
                    if let fingerprint = savedFingerprint {
                        Self.candidate(
                            headphone,
                            preset: matched,
                            includeRig: true,
                            includeTarget: true,
                            exact: true
                        ).path + ":" + fingerprint
                    } else if preset(for: favorite.path, headphoneID: headphone.id)?.id != matched.id {
                        Self.candidate(
                            headphone,
                            preset: matched,
                            includeRig: true,
                            includeTarget: true,
                            exact: true
                        ).path + (signature(for: matched).map { ":" + $0 } ?? "")
                    } else {
                        favorite.path
                    }
                } else {
                    favorite.path
                }
                return .resolved(.init(
                    path: resolvedPath, name: String(headphone.id), display: favorite.name, isParametric: false
                ))
            }
        }

        if let sole = presets.first, presets.count == 1 {
            let fingerprintMatches = favorite.fingerprint.map { signature(for: sole) == $0 }
                ?? historical.map { signature(for: sole) == $0 }
                ?? true
            if !isQualified,
               fingerprintMatches,
               Self.target(savedTarget, matches: sole) {
                return .resolved(legacyCandidate)
            }
            let replacement = Self.candidate(
                headphone,
                preset: sole,
                includeRig: true,
                includeTarget: true,
                exact: true
            )
            return .choose([replacement])
        }

        let variants = variantCandidates(for: headphone, presets: presets)
        guard !variants.isEmpty else { return .unavailable }
        if !isQualified {
            if let savedFingerprint = favorite.fingerprint {
                let matches = variants.filter {
                    Self.target(savedTarget, matches: $0.preset) && signature(for: $0.preset) == savedFingerprint
                }
                if matches.count == 1, let match = matches.first {
                    return .resolved(match.candidate)
                }
                return .choose(variants.map(\.candidate))
            }
            let matches: [(preset: DatabasePreset, candidate: SearchCandidate)] = if let historical {
                variants.filter {
                    Self.target(savedTarget, matches: $0.preset) && signature(for: $0.preset) == historical
                }
            } else if let savedTarget, savedTarget != AppConstants.EQ.defaultTarget,
                      presets.filter({ $0.targetCurve == savedTarget }).count == 1 {
                variants.filter { $0.preset.targetCurve == savedTarget }
            } else {
                []
            }
            if matches.count == 1, let match = matches.first {
                return .resolved(match.candidate)
            }
        }
        return .choose(variants.map(\.candidate))
    }

    private func signature(for preset: DatabasePreset) -> String? {
        guard let input = try? database.canonicalPreset(presetId: preset.id, legacy: preset.source != "community")
        else { return nil }
        return Self.signature(for: input)
    }

    static func signature(for input: AutoEQImportedPreset) -> String? {
        guard let preamp = input.preamp,
              case let .parametric(filters) = input.response
        else { return nil }

        var data = Data()
        func append(_ value: Double) {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        append(preamp)
        for filter in filters {
            data.append(contentsOf: filter.type.rawValue.utf8)
            append(filter.frequency)
            append(filter.gain)
            append(filter.q)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func source(from candidate: SearchCandidate) -> String? {
        identity(from: candidate.path)?.source
    }

    static func identity(from path: String) -> (source: String, brand: String, model: String)? {
        candidateIdentity(from: path).map { ($0.source, $0.brand, $0.model) }
    }

    struct CandidateIdentity {
        let source: String
        let brand: String
        let model: String
        let measurementRig: String?
        let targetCurve: String?
        let exact: Bool
        let signature: String?
    }

    static func candidateIdentity(from path: String) -> CandidateIdentity? {
        guard path.hasPrefix(candidatePrefix) else { return nil }
        var encoded = path.dropFirst(candidatePrefix.count).split(separator: ":", omittingEmptySubsequences: false)
        let fingerprint: String? = if encoded.count == 7, let digest = encoded.last, digest.utf8.count == 64,
                                      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            String(encoded.removeLast())
        } else {
            nil
        }
        let exact = encoded.count == 6 && encoded.last == "exact"
        guard fingerprint == nil || exact else { return nil }
        if exact { encoded.removeLast() }
        guard encoded.count == 3 || encoded.count == 5 else { return nil }
        let values = encoded.compactMap { component -> String? in
            guard let data = Data(base64Encoded: String(component)) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        guard values.count == encoded.count, values.prefix(3).allSatisfy({ !$0.isEmpty && !$0.contains("\0") })
        else { return nil }
        return CandidateIdentity(
            source: values[0],
            brand: values[1],
            model: values[2],
            measurementRig: values.count == 5 && !values[3].isEmpty ? values[3] : nil,
            targetCurve: values.count == 5 && !values[4].isEmpty ? values[4] : nil,
            exact: exact, signature: fingerprint
        )
    }

    func headphoneID(from candidate: SearchCandidate) -> Int? {
        headphoneID(from: candidate.path)
    }

    private func headphoneID(from path: String) -> Int? {
        guard let identity = Self.identity(from: path) else { return nil }
        return headphoneID(
            brand: identity.brand,
            model: identity.model,
            source: identity.source
        )
    }

    func targetCurve(for path: String) -> String? {
        guard let id = headphoneID(from: path) else { return nil }
        return preset(for: path, headphoneID: id)?.targetCurve
    }

    func measurementRig(for path: String) -> String? {
        guard let id = headphoneID(from: path) else { return nil }
        return preset(for: path, headphoneID: id)?.measurementRig
    }

    func fingerprint(for path: String) -> String? {
        guard let id = headphoneID(from: path),
              let resolved = preset(for: path, headphoneID: id) else { return nil }
        return signature(for: resolved)
    }

    private static func target(_ savedTarget: String?, matches preset: DatabasePreset) -> Bool {
        savedTarget.map {
            preset.targetCurve == $0 || ($0 == AppConstants.EQ.defaultTarget && preset.targetCurve == nil)
        } ?? true
    }

    func resolveActiveFavorite(
        path: String,
        activeFingerprint: String?,
        activeTarget: String?
    ) -> ActiveFavoriteResolution {
        guard path.hasPrefix(Self.candidatePrefix) else {
            return .resolved(path: path, target: activeTarget, fingerprint: nil)
        }
        guard let identity = Self.candidateIdentity(from: path),
              let headphone = database.headphone(brand: identity.brand, model: identity.model, source: identity.source)
        else { return .unavailable }

        let presets = database.getPresets(for: headphone.id)
        let isQualified = identity.exact || identity.measurementRig != nil || identity.targetCurve != nil
        let normalizedTarget = activeTarget.flatMap {
            $0.isEmpty || $0 == AppConstants.EQ.defaultTarget ? nil : $0
        }
        if isQualified,
           let matched = preset(for: path, headphoneID: headphone.id),
           let matchedSig = signature(for: matched),
           Self.target(normalizedTarget, matches: matched),
           activeFingerprint.map({ matchedSig == $0 }) ?? true {
            let exactPath = Self.candidateIdentity(from: path)?.signature != nil
                ? path
                : Self.candidate(
                    headphone, preset: matched, includeRig: true, includeTarget: true, exact: true
                ).path + ":" + matchedSig
            return .resolved(
                path: exactPath,
                target: matched.targetCurve ?? activeTarget,
                fingerprint: matchedSig
            )
        }
        if presets.count <= 1 {
            guard let sole = presets.first else { return .unavailable }
            let soleSig = signature(for: sole)
            let matchesActive = (activeFingerprint.map { soleSig == $0 } ?? !isQualified) &&
                Self.target(normalizedTarget, matches: sole)
            if matchesActive {
                let resolvedPath: String = if isQualified, let soleSig {
                    Self.candidate(
                        headphone, preset: sole, includeRig: true, includeTarget: true, exact: true
                    ).path + ":" + soleSig
                } else {
                    path
                }
                return .resolved(
                    path: resolvedPath,
                    target: sole.targetCurve ?? activeTarget,
                    fingerprint: soleSig
                )
            }
            return .choose([
                Self.candidate(headphone, preset: sole, includeRig: true, includeTarget: true, exact: true)
            ])
        }
        if let activeFingerprint {
            let matches = presets.filter {
                Self.target(normalizedTarget, matches: $0) && signature(for: $0) == activeFingerprint
            }
            if matches.count == 1, let matched = matches.first {
                let exactPath = Self.candidate(
                    headphone, preset: matched, includeRig: true, includeTarget: true, exact: true
                ).path + ":" + activeFingerprint
                return .resolved(
                    path: exactPath,
                    target: matched.targetCurve ?? activeTarget,
                    fingerprint: activeFingerprint
                )
            }
        }
        let variants = variantCandidates(for: headphone, presets: presets).map(\.candidate)
        return variants.isEmpty ? .unavailable : .choose(variants)
    }

    func favorite(
        _ favorite: FavoritePreset,
        matchesPath path: String,
        activeFingerprint: String? = nil,
        activeTarget: String? = nil
    ) -> Bool {
        guard favorite.path.hasPrefix(Self.candidatePrefix) || path.hasPrefix(Self.candidatePrefix) else {
            return favorite.path == path
        }
        guard let favIdentity = Self.candidateIdentity(from: favorite.path),
              let candIdentity = Self.candidateIdentity(from: path),
              let favHeadphoneID = headphoneID(from: favorite.path),
              let candHeadphoneID = headphoneID(from: path),
              favHeadphoneID == candHeadphoneID else {
            return false
        }
        let presets = database.getPresets(for: favHeadphoneID)
        let savedTarget = favorite.target.flatMap { $0.isEmpty ? nil : $0 }
        let favFingerprint = favorite.fingerprint ?? favIdentity.signature
        let candIsQualified = candIdentity.exact || candIdentity.measurementRig != nil || candIdentity
            .targetCurve != nil
        let favIsQualified = favIdentity.exact || favIdentity.measurementRig != nil || favIdentity.targetCurve != nil

        let resolvedPreset: DatabasePreset?
        if presets.count <= 1 {
            if favIsQualified {
                let matches = matchingPresets(presets, identity: favIdentity).filter { preset in
                    Self.target(savedTarget, matches: preset) &&
                        (favFingerprint.map { signature(for: preset) == $0 } ?? true)
                }
                resolvedPreset = matches.count == 1 || (favIdentity.signature != nil && !matches.isEmpty)
                    ? matches.first
                    : nil
            } else if case .resolved = resolveFavorite(favorite) {
                resolvedPreset = preset(for: favorite.path, headphoneID: favHeadphoneID)
            } else {
                resolvedPreset = nil
            }
        } else if favIsQualified {
            let matches = matchingPresets(presets, identity: favIdentity).filter { preset in
                Self.target(savedTarget, matches: preset) &&
                    (favFingerprint.map { signature(for: preset) == $0 } ?? true)
            }
            resolvedPreset = matches.count == 1 || (favIdentity.signature != nil && !matches.isEmpty)
                ? matches.first
                : nil
        } else if let storedFingerprint = favorite.fingerprint {
            let matches = presets.filter {
                Self.target(savedTarget, matches: $0) && signature(for: $0) == storedFingerprint
            }
            resolvedPreset = matches.count == 1 ? matches.first : nil
        } else if case let .resolved(resolved) = resolveFavorite(favorite) {
            resolvedPreset = preset(for: resolved.path, headphoneID: favHeadphoneID)
        } else {
            resolvedPreset = nil
        }

        let candPreset: DatabasePreset?
        let normalizedActiveTarget = activeTarget.flatMap {
            $0.isEmpty || $0 == AppConstants.EQ.defaultTarget ? nil : $0
        }
        if !candIsQualified, presets.count <= 1 {
            if let sole = presets.first,
               Self.target(normalizedActiveTarget, matches: sole),
               activeFingerprint.map({ signature(for: sole) == $0 }) ?? true {
                candPreset = sole
            } else {
                candPreset = nil
            }
        } else if !candIsQualified, presets.count > 1 {
            if let activeFingerprint {
                let activeMatches = presets.filter {
                    Self.target(normalizedActiveTarget, matches: $0) && signature(for: $0) == activeFingerprint
                }
                candPreset = activeMatches.count == 1 ? activeMatches.first : nil
            } else if favorite.path == path, let resolvedPreset {
                candPreset = resolvedPreset
            } else {
                candPreset = nil
            }
        } else {
            let matches = matchingPresets(presets, identity: candIdentity)
            if let directMatch = (matches.count == 1 || candIdentity.signature != nil) ? matches.first : nil,
               activeFingerprint.map({ signature(for: directMatch) == $0 }) ?? true {
                candPreset = directMatch
            } else if let activeFingerprint {
                let activeMatches = presets.filter {
                    Self.target(normalizedActiveTarget, matches: $0) && signature(for: $0) == activeFingerprint
                }
                candPreset = activeMatches.count == 1 ? activeMatches.first : nil
            } else {
                candPreset = nil
            }
        }
        guard let candPreset, Self.target(savedTarget, matches: candPreset) else { return false }
        guard let resolvedPreset, resolvedPreset.id == candPreset.id else {
            return false
        }
        if let storedFingerprint = favorite.fingerprint {
            return signature(for: candPreset) == storedFingerprint
        }
        return true
    }

    func displayIdentity(_ identity: AutoEQState.Identity?) -> AutoEQState.Identity? {
        guard var identity else { return nil }
        if identity.target == AppConstants.EQ.defaultTarget,
           let path = identity.path, path.hasPrefix(Self.candidatePrefix) {
            identity.target = targetCurve(for: path)
        }
        return identity
    }
}
