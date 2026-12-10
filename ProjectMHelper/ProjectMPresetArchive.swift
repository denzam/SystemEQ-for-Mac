import CryptoKit
import Foundation

struct ProjectMPresetArchive {
    enum Failure: LocalizedError {
        case invalidMetadata
        case invalidResponse
        case unreadableArchive
        case checksumMismatch

        var errorDescription: String? {
            switch self {
            case .invalidMetadata: "Invalid pinned preset archive metadata"
            case .invalidResponse: "Preset archive response is not HTTP 200"
            case .unreadableArchive: "Preset archive cannot be read"
            case .checksumMismatch: "Preset archive SHA256 does not match the pinned version"
            }
        }
    }

    /// Pinned preset archive is ~31.3 MB; 64 MB leaves room for upstream growth
    /// while bounding memory and disk use on a corrupt or hostile response.
    static let maxArchiveBytes = 64 * 1024 * 1024

    let url: URL
    let sha256: String

    init(infoDictionary: [String: Any]?) throws {
        guard let commit = infoDictionary?["ProjectMPresetCommit"] as? String,
              commit.count == 40,
              commit.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
              let digest = infoDictionary?["ProjectMPresetSHA256"] as? String,
              digest.count == 64,
              digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              let url =
              URL(string: "https://codeload.github.com/projectM-visualizer/presets-cream-of-the-crop/zip/\(commit)")
        else { throw Failure.invalidMetadata }
        self.url = url
        sha256 = digest
    }

    func validate(data: Data, statusCode: Int) throws {
        guard statusCode == 200 else { throw Failure.invalidResponse }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw Failure.checksumMismatch }
    }

    func validate(file: URL, statusCode: Int) throws {
        guard statusCode == 200 else { throw Failure.invalidResponse }
        guard let stream = InputStream(url: file) else { throw Failure.unreadableArchive }
        stream.open()
        defer { stream.close() }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = stream.read(&buffer, maxLength: 65536)
            guard count >= 0 else { throw Failure.unreadableArchive }
            if count == 0 { break }
            hash.update(data: Data(buffer.prefix(count)))
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw Failure.checksumMismatch }
    }
}

/// Bounded download that accumulates the response in memory and cancels as soon
/// as the received byte count crosses `maxBytes`. It does not trust
/// `Content-Length`, so chunked responses are bounded by actual bytes too.
final class CappedDownload: NSObject, URLSessionDataDelegate {
    enum Failure: LocalizedError {
        case tooLarge
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .tooLarge: "Preset archive exceeds the allowed download size"
            case .invalidResponse: "Preset archive response is not HTTP"
            }
        }
    }

    private let configuration: URLSessionConfiguration
    private let maxBytes: Int
    private var data = Data()
    private var response: HTTPURLResponse?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var completion: ((Result<(Data, HTTPURLResponse), Error>) -> Void)?
    private var exceededLimit = false

    init(maxBytes: Int, configuration: URLSessionConfiguration = .ephemeral) {
        self.configuration = configuration.copy() as? URLSessionConfiguration ?? configuration
        self.maxBytes = maxBytes
        self.configuration.timeoutIntervalForRequest = 60
        self.configuration.timeoutIntervalForResource = 600
    }

    func start(url: URL, completion: @escaping (Result<(Data, HTTPURLResponse), Error>) -> Void) {
        self.completion = completion
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.dataTask(with: url)
        self.task = task
        task.resume()
    }

    func urlSession(
        _: URLSession,
        dataTask _: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        self.response = http
        if http.expectedContentLength > Int64(maxBytes) {
            exceededLimit = true
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !exceededLimit else { return }
        if data.count > maxBytes - self.data.count {
            exceededLimit = true
            dataTask.cancel()
            return
        }
        self.data.append(data)
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
        defer {
            completion = nil
            session?.invalidateAndCancel()
            session = nil
            task = nil
        }
        guard let completion else { return }
        if exceededLimit {
            completion(.failure(Failure.tooLarge))
        } else if let error {
            completion(.failure(error))
        } else if let response {
            completion(.success((data, response)))
        } else {
            completion(.failure(Failure.invalidResponse))
        }
    }
}
