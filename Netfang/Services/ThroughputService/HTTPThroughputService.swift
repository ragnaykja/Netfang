import Foundation

enum HTTPTestError: LocalizedError, Equatable {
    case invalidURL
    case status(Int)
    case compressed(String)
    case authenticationRequired
    case untrustedCertificate
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            String(localized: "Please enter a complete link, e.g. http://nas.local/test.bin")
        case .status(let code):
            String(localized: "The web server answered with status \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code))). Check the link.")
        case .compressed(let encoding):
            String(localized: "The web server compresses the file (\(encoding)). The result would be wrong – please use a file that is already compressed, e.g. a video or ZIP file.")
        case .authenticationRequired:
            String(localized: "The web server requires a login. Add user name and password to the link: http://user:password@nas.local/file")
        case .untrustedCertificate:
            String(localized: "The certificate of the web server is not trusted. Self-signed certificates are only accepted for devices in the local network.")
        case .transport(let message):
            String(localized: "Download failed: \(message)")
        }
    }
}

struct HTTPResourceInfo: Sendable, Equatable {
    var contentLength: Int64?
    var contentType: String?
    var server: String?
}

protocol HTTPThroughputTesting: Sendable {
    func check(url: URL) async throws -> HTTPResourceInfo
    func run(url: URL, duration: Int, interval: Double) -> AsyncThrowingStream<ThroughputTestEvent, Error>
}

/// Measures the download throughput from a web server (NAS, media server, router) without any
/// software on the device. The file is downloaded repeatedly until the test duration is over and
/// the data is discarded; nothing is stored. Caching and compression are disabled.
/// Self-signed certificates are accepted only for hosts in the local network.
final class HTTPThroughputService: HTTPThroughputTesting {
    /// Files smaller than this produce too much per-request overhead for a meaningful value.
    static let recommendedMinimumSize: Int64 = 50_000_000

    func check(url: URL) async throws -> HTTPResourceInfo {
        let request = try Self.request(for: url)
        let delegate = HTTPDownloadDelegate(counter: ByteCounter(), host: url.host() ?? "", credential: Self.credential(from: url), headersOnly: true)
        let session = Self.makeSession(delegate: delegate)
        defer { session.invalidateAndCancel() }
        try await delegate.download(request, in: session)
        return delegate.lastInfo ?? HTTPResourceInfo()
    }

    func run(url: URL, duration: Int, interval: Double) -> AsyncThrowingStream<ThroughputTestEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try await Self.measure(url: url, duration: duration, interval: interval, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Splits a link into the part that may be stored with the device and its password, which
    /// belongs into the keychain only.
    static func splitCredentials(of link: String) -> (link: String, password: String?) {
        guard var components = URLComponents(string: link), let password = components.password, !password.isEmpty else {
            return (link, nil)
        }
        components.password = nil
        return (components.string ?? link, password)
    }

    /// Puts a password back into a stored link (only if the link names a user).
    static func addingPassword(_ password: String?, to link: String) -> String {
        guard let password, !password.isEmpty, var components = URLComponents(string: link),
              let user = components.user, !user.isEmpty else { return link }
        components.password = password
        return components.string ?? link
    }

    static func keychainAccount(forStoredLink link: String) -> String { "http:\(link)" }

    static func commandLine(for url: URL) -> String {
        var safe = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if safe?.password != nil { safe?.password = "…" }
        return "curl -o /dev/null -H 'Accept-Encoding: identity' '\(safe?.string ?? url.absoluteString)'"
    }

    // MARK: - Measurement

    private static func measure(url: URL, duration: Int, interval: Double, continuation: AsyncThrowingStream<ThroughputTestEvent, Error>.Continuation) async throws {
        let request = try request(for: url)
        let counter = ByteCounter()
        let delegate = HTTPDownloadDelegate(counter: counter, host: url.host() ?? "", credential: credential(from: url), headersOnly: false)
        let session = makeSession(delegate: delegate)
        defer { session.invalidateAndCancel() }

        var sampler = RateSampler()
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let deadline = start + UInt64(duration) * 1_000_000_000

        // Download the file again and again until the time is up.
        let downloader = Task.detached(priority: .userInitiated) { () -> Int in
            var completed = 0
            while !Task.isCancelled {
                try await delegate.download(request, in: session)
                completed += 1
            }
            return completed
        }
        defer { downloader.cancel() }

        var reportedSize = false
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let remaining = deadline > now ? Double(deadline - now) / 1e9 : 0
            do {
                try await Task.sleep(for: .seconds(max(0.01, min(interval, remaining))))
            } catch {
                downloader.cancel()
                throw error
            }
            if !reportedSize, let info = delegate.lastInfo {
                reportedSize = true
                if let length = info.contentLength {
                    continuation.yield(.info(String(localized: "File size \(Formatters.bytes(length))")))
                    if length < recommendedMinimumSize {
                        continuation.yield(.info(String(localized: "The file is small – it is downloaded repeatedly, and the time between the downloads can make the result a little lower than the real speed. A file of at least 100 MB is recommended.")))
                    }
                }
            }
            continuation.yield(.sample(sampler.sample(upload: nil, download: counter.value)))
            if let error = delegate.failure {
                downloader.cancel()
                throw error
            }
        }

        let seconds = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e9
        let bytes = counter.value
        downloader.cancel()
        if let error = delegate.failure { throw error }
        continuation.yield(.finished(ThroughputResult(downloadBps: Double(bytes) * 8 / seconds, downloadBytes: bytes, seconds: seconds)))
    }

    // MARK: - Helpers

    static func request(for url: URL) throws -> URLRequest {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host() != nil else {
            throw HTTPTestError.invalidURL
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("Netfang", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func credential(from url: URL) -> URLCredential? {
        guard let user = url.user(percentEncoded: false), !user.isEmpty else { return nil }
        return URLCredential(user: user, password: url.password(percentEncoded: false) ?? "", persistence: .forSession)
    }

    static func makeSession(delegate: HTTPDownloadDelegate) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }
}

/// Counts received bytes and turns delegate callbacks into async calls.
final class HTTPDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let counter: ByteCounter
    private let host: String
    private let credential: URLCredential?
    private let headersOnly: Bool
    private let lock = NSLock()
    private var continuations: [Int: CheckedContinuation<Void, Error>] = [:]
    private var errors: [Int: Error] = [:]
    private var _lastInfo: HTTPResourceInfo?
    private var _failure: Error?

    init(counter: ByteCounter, host: String, credential: URLCredential?, headersOnly: Bool) {
        self.counter = counter
        self.host = host
        self.credential = credential
        self.headersOnly = headersOnly
    }

    var lastInfo: HTTPResourceInfo? { lock.withLock { _lastInfo } }
    /// A non-recoverable error (status, compression, certificate) seen during the test.
    var failure: Error? { lock.withLock { _failure } }

    /// Performs one request and returns when it finished.
    func download(_ request: URLRequest, in session: URLSession) async throws {
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock { continuations[task.taskIdentifier] = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.allow)
            return
        }
        let info = HTTPResourceInfo(
            contentLength: http.expectedContentLength > 0 ? http.expectedContentLength : nil,
            contentType: http.value(forHTTPHeaderField: "Content-Type"),
            server: http.value(forHTTPHeaderField: "Server")
        )
        var error: Error?
        if http.statusCode == 401 || http.statusCode == 407 {
            error = HTTPTestError.authenticationRequired
        } else if !(200..<300).contains(http.statusCode) {
            error = HTTPTestError.status(http.statusCode)
        } else if let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased(),
                  !encoding.isEmpty, encoding != "identity" {
            error = HTTPTestError.compressed(encoding)
        }
        lock.withLock {
            _lastInfo = info
            if let error {
                errors[dataTask.taskIdentifier] = error
                _failure = error
            }
        }
        completionHandler(error != nil || headersOnly ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        counter.add(data.count)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, recorded) = lock.withLock {
            (continuations.removeValue(forKey: task.taskIdentifier), errors.removeValue(forKey: task.taskIdentifier))
        }
        if let recorded {
            continuation?.resume(throwing: recorded)
        } else if let error = error as? URLError {
            if error.code == .cancelled {
                if headersOnly { continuation?.resume() } else { continuation?.resume(throwing: CancellationError()) }
            } else if [.cannotDecodeRawData, .cannotDecodeContentData].contains(error.code) {
                // The server sent a compressed body that could not be read as plain bytes.
                let encoding = (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Encoding") ?? "gzip/deflate"
                let mapped = HTTPTestError.compressed(encoding.lowercased())
                lock.withLock { _failure = mapped }
                continuation?.resume(throwing: mapped)
            } else if [.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed].contains(error.code) {
                lock.withLock { _failure = HTTPTestError.untrustedCertificate }
                continuation?.resume(throwing: HTTPTestError.untrustedCertificate)
            } else {
                let mapped = HTTPTestError.transport(error.localizedDescription)
                lock.withLock { _failure = mapped }
                continuation?.resume(throwing: mapped)
            }
        } else if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            // Devices in the LAN usually have self-signed certificates. Only bytes are downloaded
            // and discarded, so accepting them there is acceptable; never for other hosts.
            if LocalAddress.isLocal(host), let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest:
            if let credential, challenge.previousFailureCount == 0 {
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                lock.withLock {
                    errors[task.taskIdentifier] = HTTPTestError.authenticationRequired
                    _failure = HTTPTestError.authenticationRequired
                }
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
