import Foundation
import Synchronization

/// Minimal HTTP transport boundary so hosted `Decider` adapters (`JevClient`, `GPT6LunaClient`)
/// run against `URLSession` in production and deterministic recorded HTTP responses in tests,
/// with zero live network calls or global `URLProtocol` registration races.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public enum HTTPTransportError: Error, CustomStringConvertible, Sendable, Equatable {
    case nonHTTPResponse
    case timedOut(afterMs: Int)
    case network(String)
    case cancelled

    public var description: String {
        switch self {
        case .nonHTTPResponse: "no HTTP response"
        case .timedOut(let ms): "timed out after \(ms) ms"
        case .network(let m): "network error: \(m)"
        case .cancelled: "cancelled"
        }
    }
}

/// Production `URLSession`-backed `HTTPTransport` using an ephemeral session.
public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
    private let session: URLSession
    private let timeoutMs: Int

    public init(timeout: TimeInterval = 5, userAgent: String = "spacewalk/0.1") {
        self.timeoutMs = Int((timeout * 1000).rounded())
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        cfg.httpAdditionalHeaders = ["User-Agent": userAgent]
        self.session = URLSession(configuration: cfg)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            // Only inside a request that is being timed. The answer itself is read the same way either way.
            let timeline = RequestTimeline.current
            let meter = timeline.map { _ in FirstByte() }
            let (data, resp) = try await session.data(for: request, delegate: meter)
            if let began = meter?.at.withLock({ $0 }) { timeline?.mark(.firstByte, at: Mono.now() - Date().timeIntervalSince(began)) }
            guard let http = resp as? HTTPURLResponse else {
                throw HTTPTransportError.nonHTTPResponse
            }
            return (data, http)
        } catch let e as HTTPTransportError {
            throw e
        } catch let e as URLError where e.code == .cancelled {
            throw HTTPTransportError.cancelled
        } catch let e as URLError where e.code == .timedOut {
            throw HTTPTransportError.timedOut(afterMs: timeoutMs)
        } catch is CancellationError {
            throw HTTPTransportError.cancelled
        } catch {
            throw HTTPTransportError.network(String(describing: error))
        }
    }
}

/// When the first byte of the answer came in, from the system's own measurement of the call.
private final class FirstByte: NSObject, URLSessionTaskDelegate, Sendable {
    let at = Mutex<Date?>(nil)
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let began = metrics.transactionMetrics.last?.responseStartDate
        at.withLock { $0 = began }
    }
}

/// Deterministic recorded HTTP transport for offline tests. Captures every outgoing `URLRequest`
/// so tests can assert URLs, headers, untrusted-screen framing, and zero live API calls.
public actor RecordedHTTPTransport: HTTPTransport {
    public typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private var queue: [Result<(Data, HTTPURLResponse), Error>]
    private let handler: Handler?
    public private(set) var requests: [URLRequest] = []

    public init(responses: [Result<(Data, HTTPURLResponse), Error>]) {
        self.queue = responses
        self.handler = nil
    }

    public init(handler: @escaping Handler) {
        self.queue = []
        self.handler = handler
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if let handler {
            return try await handler(request)
        }
        guard !queue.isEmpty else {
            throw HTTPTransportError.network("RecordedHTTPTransport queue exhausted")
        }
        return try queue.removeFirst().get()
    }

    public static func response(
        url: URL = URL(string: "https://recorded.local/v1")!,
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json"],
        body: Data
    ) -> (Data, HTTPURLResponse) {
        let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (body, http)
    }

    public static func jsonResponse(
        url: URL = URL(string: "https://recorded.local/v1")!,
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json"],
        json: String
    ) -> (Data, HTTPURLResponse) {
        response(url: url, status: status, headers: headers, body: Data(json.utf8))
    }
}
