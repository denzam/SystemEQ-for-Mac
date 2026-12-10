import Combine
import Foundation

struct FavoritePreset: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let source: String?
    let target: String?
    let path: String
    let timestamp: Date
    var rawText: String?
    var preamp: Double?
    var fingerprint: String?
}

@MainActor
final class AutoEQFavoritesRepository: ObservableObject {
    static let storageKey = "autoEQFavorites"
    @Published private(set) var favorites: [FavoritePreset] = []
    private let readData: () throws -> Data?
    private let writeData: (Data) throws -> Void
    private var hasLoaded = false
    private var loadError: Error?

    convenience init(defaults: UserDefaults = .standard) {
        self.init(
            readData: {
                guard let stored = defaults.object(forKey: Self.storageKey) else { return nil }
                guard let data = stored as? Data else { throw CocoaError(.coderReadCorrupt) }
                return data
            },
            writeData: { defaults.set($0, forKey: Self.storageKey) }
        )
    }

    init(readData: @escaping () throws -> Data?, writeData: @escaping (Data) throws -> Void) {
        self.readData = readData
        self.writeData = writeData
    }

    func load() throws {
        hasLoaded = true
        do {
            favorites = try readFavorites()
            loadError = nil
        } catch {
            favorites = []
            loadError = error
            throw error
        }
    }

    func contains(path: String) -> Bool {
        favorites.contains { $0.path == path }
    }

    func containsCustom(named name: String) -> Bool {
        favorites.contains { $0.rawText != nil && $0.name == name }
    }

    func togglePath(
        path: String,
        name: String,
        source: String?,
        target: String?,
        fingerprint: String? = nil,
        matching: ((FavoritePreset) -> Bool)? = nil
    ) throws {
        try prepareForMutation()
        var next = favorites
        let isMatch: (FavoritePreset) -> Bool = matching ?? { $0.path == path }
        if let index = next.firstIndex(where: isMatch) {
            next.remove(at: index)
        } else {
            next.append(FavoritePreset(
                id: UUID().uuidString, name: name, source: source, target: target,
                path: path, timestamp: Date(), fingerprint: fingerprint
            ))
        }
        try save(next)
    }

    func toggleCustom(name: String, source: String?, target: String?, rawText: String, preamp: Double?) throws {
        try prepareForMutation()
        var next = favorites
        if let index = next.firstIndex(where: { $0.rawText != nil && $0.name == name }) {
            next.remove(at: index)
        } else {
            next.append(FavoritePreset(
                id: UUID().uuidString, name: name, source: source, target: target,
                path: "custom:\(name)", timestamp: Date(), rawText: rawText, preamp: preamp
            ))
        }
        try save(next)
    }

    func remove(id: String) throws {
        try prepareForMutation()
        try save(favorites.filter { $0.id != id })
    }

    func pin(_ favorite: FavoritePreset, to path: String, target: String?, fingerprint: String? = nil) throws -> Bool {
        let current: [FavoritePreset]
        do {
            current = try readFavorites()
            loadError = nil
        } catch {
            hasLoaded = true
            loadError = error
            throw error
        }
        favorites = current
        hasLoaded = true
        guard let index = current.firstIndex(of: favorite) else { return false }
        guard favorite.path != path || favorite.target != target || favorite.fingerprint != fingerprint else {
            return true
        }

        var next = favorites
        if favorites.contains(where: { $0.id != favorite.id && $0.path == path && $0.fingerprint == fingerprint }) {
            next.remove(at: index)
        } else {
            next[index] = FavoritePreset(
                id: favorite.id, name: favorite.name, source: favorite.source, target: target,
                path: path, timestamp: favorite.timestamp, rawText: favorite.rawText, preamp: favorite.preamp,
                fingerprint: fingerprint
            )
        }
        try save(next)
        return true
    }

    private func readFavorites() throws -> [FavoritePreset] {
        guard let data = try readData(), !data.isEmpty else { return [] }
        return try JSONDecoder().decode([FavoritePreset].self, from: data)
    }

    private func prepareForMutation() throws {
        if !hasLoaded { try load() }
        if let loadError { throw loadError }
    }

    private func save(_ next: [FavoritePreset]) throws {
        let data = try JSONEncoder().encode(next)
        try writeData(data)
        favorites = next
    }
}
