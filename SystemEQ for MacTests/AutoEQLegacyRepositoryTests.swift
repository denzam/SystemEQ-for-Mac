import Darwin
@testable import SystemEQ_for_Mac
import XCTest

final class AutoEQLegacyRepositoryTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
        temporaryDirectory = nil
    }

    func testOfflineIndexRoundTripReportsAge() throws {
        let repository = AutoEQLegacyRepository(applicationSupportDirectory: temporaryDirectory)
        let entries = [
            OfflineIndexEntry(
                brand: "Sennheiser",
                model: "HD 600",
                source: "oratory1990",
                type: "over-ear",
                pathReadme: "results/oratory1990/over-ear/Sennheiser HD 600/README.md"
            )
        ]

        try repository.saveOfflineIndex(entries, now: 100)

        let fresh = try XCTUnwrap(repository.loadOfflineIndex(now: 200))
        XCTAssertEqual(fresh.entries, entries)
        XCTAssertEqual(fresh.lastUpdate, 100)
        XCTAssertFalse(fresh.needsUpdate)

        let stale = try XCTUnwrap(repository.loadOfflineIndex(now: 31 * 24 * 3600 + 100))
        XCTAssertTrue(stale.needsUpdate)
    }

    func testDiskCacheDoesNotCreateNetworkSessionAndFirstAccessReusesIt() throws {
        var sessionCreationCount = 0
        let expectedSession = URLSession(configuration: .ephemeral)
        defer { expectedSession.invalidateAndCancel() }
        let repository = AutoEQLegacyRepository(
            applicationSupportDirectory: temporaryDirectory,
            sessionFactory: {
                sessionCreationCount += 1
                return expectedSession
            }
        )

        try repository.saveOfflineIndex([], now: 100)
        XCTAssertNotNil(repository.loadOfflineIndex(now: 200))
        XCTAssertNil(repository.loadCandidates(for: "missing"))
        XCTAssertEqual(sessionCreationCount, 0)

        XCTAssertTrue(repository.session === expectedSession)
        XCTAssertTrue(repository.session === expectedSession)
        XCTAssertEqual(sessionCreationCount, 1)
    }

    func testOfflineIndexSaveRequiresApplicationSupportDirectoryWithoutCreatingSession() {
        var sessionCreationCount = 0
        let repository = AutoEQLegacyRepository(
            applicationSupportDirectory: nil,
            sessionFactory: {
                sessionCreationCount += 1
                return URLSession(configuration: .ephemeral)
            }
        )

        XCTAssertThrowsError(try repository.saveOfflineIndex([], now: 100)) { error in
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
            XCTAssertEqual((error as NSError).code, CocoaError.fileNoSuchFile.rawValue)
        }
        XCTAssertEqual(sessionCreationCount, 0)
    }

    func testOfflineIndexSaveRejectsBlockedDirectoryAndPreservesExistingFile() throws {
        let blocked = temporaryDirectory.appendingPathComponent("blocked")
        let original = Data("preserved data".utf8)
        try original.write(to: blocked)
        let repository = AutoEQLegacyRepository(applicationSupportDirectory: blocked)

        XCTAssertThrowsError(try repository.saveOfflineIndex([], now: 100))
        XCTAssertEqual(try Data(contentsOf: blocked), original)
    }

    func testOfflineIndexSaveRejectsDirectoryAtDestinationAndPreservesItsContents() throws {
        let directory = temporaryDirectory.appendingPathComponent("SystemEQ/AutoEQIndex.json", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sentinel = directory.appendingPathComponent("preserved")
        let original = Data("preserved data".utf8)
        try original.write(to: sentinel)
        let repository = AutoEQLegacyRepository(applicationSupportDirectory: temporaryDirectory)

        XCTAssertThrowsError(try repository.saveOfflineIndex([], now: 100))
        XCTAssertEqual(try Data(contentsOf: sentinel), original)
    }

    func testOfflineIndexEncodingFailurePreservesPreviousCacheAndTimestamp() throws {
        let repository = AutoEQLegacyRepository(applicationSupportDirectory: temporaryDirectory)
        try repository.saveOfflineIndex([], now: 100)
        let cacheURL = temporaryDirectory.appendingPathComponent("SystemEQ/AutoEQIndex.json")
        let original = try Data(contentsOf: cacheURL)
        let modified = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: cacheURL.path)[.modificationDate] as? Date
        )

        for timestamp in [TimeInterval.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try repository.saveOfflineIndex([], now: timestamp)) { error in
                XCTAssertTrue(error is EncodingError)
            }
            XCTAssertEqual(try Data(contentsOf: cacheURL), original)
            XCTAssertEqual(
                try FileManager.default.attributesOfItem(atPath: cacheURL.path)[.modificationDate] as? Date,
                modified
            )
            XCTAssertEqual(repository.loadOfflineIndex(now: 200)?.lastUpdate, 100)
        }
    }

    func testOfflineIndexWriteFailurePreservesPreviousCacheAndTimestamp() throws {
        try XCTSkipIf(geteuid() == 0, "Root can bypass directory write permissions")
        let repository = AutoEQLegacyRepository(applicationSupportDirectory: temporaryDirectory)
        try repository.saveOfflineIndex([], now: 100)
        let directory = temporaryDirectory.appendingPathComponent("SystemEQ", isDirectory: true)
        let cacheURL = directory.appendingPathComponent("AutoEQIndex.json")
        let original = try Data(contentsOf: cacheURL)
        let modified = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: cacheURL.path)[.modificationDate] as? Date
        )
        let permissions = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            do {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: directory.path)
            } catch {
                XCTFail("Failed to restore fixture permissions: \(error)")
            }
        }

        XCTAssertThrowsError(try repository.saveOfflineIndex([], now: 200))
        XCTAssertEqual(try Data(contentsOf: cacheURL), original)
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: cacheURL.path)[.modificationDate] as? Date,
            modified
        )
        XCTAssertEqual(repository.loadOfflineIndex(now: 300)?.lastUpdate, 100)
    }

    func testInjectedNetworkSessionDoesNotCallFactory() {
        let expectedSession = URLSession(configuration: .ephemeral)
        defer { expectedSession.invalidateAndCancel() }
        let repository = AutoEQLegacyRepository(
            applicationSupportDirectory: temporaryDirectory,
            session: expectedSession,
            sessionFactory: {
                XCTFail("An injected session must take priority over the factory")
                return expectedSession
            }
        )

        XCTAssertTrue(repository.session === expectedSession)
    }

    func testRefreshOfflineIndexRejectsOversizedResponseAndPreservesExistingCache() async throws {
        let repository = AutoEQLegacyRepository(
            applicationSupportDirectory: temporaryDirectory,
            dataLoader: { _ in
                try (
                    Data(repeating: 0x41, count: AutoEQLegacyRepository.Limits.indexBytes + 1),
                    XCTUnwrap(
                        HTTPURLResponse(
                            url: URL(string: "https://example.com/INDEX.md")!,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: nil
                        )
                    )
                )
            }
        )
        try repository.saveOfflineIndex([], now: 100)

        do {
            _ = try await repository.refreshOfflineIndex(now: 200)
            XCTFail("Oversized index must be rejected")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
        XCTAssertEqual(repository.loadOfflineIndex(now: 200)?.lastUpdate, 100)
    }

    func testRefreshOfflineIndexAcceptsResponseWithoutDeclaredLength() async throws {
        let index = "[One](./oratory1990/over-ear/One)\n"
        let response = try XCTUnwrap(
            try HTTPURLResponse(
                url: XCTUnwrap(URL(string: "https://example.com/INDEX.md")),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )
        )
        XCTAssertEqual(response.expectedContentLength, -1)

        let repository = AutoEQLegacyRepository(
            applicationSupportDirectory: temporaryDirectory,
            dataLoader: { _ in (Data(index.utf8), response) }
        )

        let entries = try await repository.refreshOfflineIndex(now: 200)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(repository.loadOfflineIndex(now: 200)?.entries, entries)
    }

    func testCandidateTextRejectsOversizedResponse() async throws {
        let repository = AutoEQLegacyRepository(
            applicationSupportDirectory: temporaryDirectory,
            dataLoader: { _ in
                try (
                    Data(repeating: 0x41, count: AutoEQLegacyRepository.Limits.textBytes + 1),
                    XCTUnwrap(
                        HTTPURLResponse(
                            url: URL(string: "https://example.com/README.md")!,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: nil
                        )
                    )
                )
            }
        )
        let candidate = SearchCandidate(
            path: "results/oratory1990/over-ear/Test/README.md",
            name: "README.md",
            display: "oratory1990 / Test / README.md",
            isParametric: false
        )

        do {
            _ = try await repository.resolveCandidateText(candidate, offlineIndex: [], checkValidity: {})
            XCTFail("Oversized preset text must be rejected")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
    }

    func testBoundedDownloaderAcceptsChunkedResponseWithoutContentLength() async throws {
        StubURLProtocol.headerFields = nil
        StubURLProtocol.chunks = [Data(repeating: 0x41, count: 4), Data(repeating: 0x42, count: 4)]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let downloader = BoundedDownloader(configuration: configuration, maxBytes: 10)

        let (data, response) = try await downloader.download(XCTUnwrap(URL(string: "https://example.com/INDEX.md")))

        XCTAssertEqual(data.count, 8)
        XCTAssertEqual(response.expectedContentLength, -1)
    }

    func testBoundedDownloaderRejectsDeclaredOversizedResponse() async throws {
        StubURLProtocol.chunks = [Data(repeating: 0x41, count: 4)]
        StubURLProtocol.headerFields = ["Content-Length": "1000"]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let downloader = BoundedDownloader(configuration: configuration, maxBytes: 10)

        do {
            _ = try await downloader.download(XCTUnwrap(URL(string: "https://example.com/INDEX.md")))
            XCTFail("Declared oversized response must be rejected")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
        StubURLProtocol.headerFields = nil
    }

    func testBoundedDownloaderPropagatesSwiftTaskCancellation() async {
        StubURLProtocol.headerFields = nil
        StubURLProtocol.chunks = []
        StubURLProtocol.hold = true
        let started = expectation(description: "request started")
        StubURLProtocol.onStart = { started.fulfill() }
        defer {
            StubURLProtocol.hold = false
            StubURLProtocol.onStart = nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let downloader = BoundedDownloader(configuration: configuration, maxBytes: 10)

        let finished = expectation(description: "cancelled download finished")
        let task = Task {
            do {
                _ = try await downloader.download(URL(string: "https://example.com/INDEX.md")!)
                XCTFail("Cancelled download must not succeed")
            } catch {
                // Expected: the URLSession task is cancelled with the Swift task.
            }
            finished.fulfill()
        }

        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await fulfillment(of: [finished], timeout: 2)
    }

    func testBoundedDownloaderRejectsChunkedResponseOverLimit() async throws {
        StubURLProtocol.headerFields = nil
        StubURLProtocol.chunks = [Data(repeating: 0x41, count: 6), Data(repeating: 0x41, count: 6)]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let downloader = BoundedDownloader(configuration: configuration, maxBytes: 10)

        do {
            _ = try await downloader.download(XCTUnwrap(URL(string: "https://example.com/INDEX.md")))
            XCTFail("Chunked response over the cap must be rejected")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
    }

    func testFallbackIndexEntriesRejectsTooManyEntries() {
        let index = """
        [One](./oratory1990/over-ear/One)
        [Two](./oratory1990/over-ear/Two)
        [Three](./oratory1990/over-ear/Three)
        """

        XCTAssertThrowsError(
            try AutoEQLegacyRepository.fallbackIndexEntries(from: Data(index.utf8), maxEntries: 2)
        ) { error in
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
    }

    func testCandidateCacheRoundTripAndExpiration() throws {
        let repository = AutoEQLegacyRepository(applicationSupportDirectory: temporaryDirectory)
        let candidate = SearchCandidate(
            path: "results/oratory1990/over-ear/Sennheiser HD 600/README.md",
            name: "README.md",
            display: "oratory1990 / Sennheiser / HD 600 / README.md",
            isParametric: false
        )

        repository.saveCandidates([candidate], for: "HD 600 / Reference", now: 100)

        let cached = try XCTUnwrap(repository.loadCandidates(for: "HD 600 / Reference", now: 200))
        XCTAssertEqual(cached.count, 1)
        XCTAssertEqual(cached[0].path, candidate.path)
        XCTAssertEqual(cached[0].name, candidate.name)
        XCTAssertEqual(cached[0].display, candidate.display)
        XCTAssertEqual(cached[0].isParametric, candidate.isParametric)

        XCTAssertNil(repository.loadCandidates(for: "HD 600 / Reference", now: 8 * 24 * 3600 + 100))
    }
}

/// Emits chunks without a Content-Length header and stops as soon as the client cancels.
private final class StubURLProtocol: URLProtocol {
    static var chunks: [Data] = []
    static var headerFields: [String: String]?
    static var hold = false
    static var onStart: (() -> Void)?
    private var stopped = false

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: nil,
                  headerFields: Self.headerFields
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        Self.onStart?()
        guard !Self.hold else { return }
        for chunk in Self.chunks {
            guard !stopped else { return }
            client?.urlProtocol(self, didLoad: chunk)
        }
        if !stopped { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {
        stopped = true
    }
}
