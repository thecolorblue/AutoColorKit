import AutoColorCore
import Foundation

/// HTTPS JSON advisor transport (B.2 "Advisor transport", E.3).
///
/// Posts the E.3 request schema, canonically encoded (G.2), directly to a caller-supplied HTTPS endpoint.
/// Contract: `10.0s` total timeout per request, `0` retries, non-2xx rejected, response body capped at
/// 64 KiB while streaming, strict decode (unknown keys, ranges, version, 2048-scalar rationale).
/// Cancellation propagates as `AutoColorError.cancelled`, never as an unavailable advisor.
/// Header values (credentials) are never logged, serialized, or embedded in thrown errors.
public struct RESTColorAdvisor: ColorAdvisorProvider {
    /// E.3 default per-request timeout.
    public static let defaultTimeout: Duration = .seconds(10)
    /// B.2 response size cap.
    public static let maxResponseBytes = 64 * 1024

    public let capabilities: AdvisorCapabilities
    private let endpoint: URL
    private let headers: [String: String]
    private let session: URLSession
    private let timeout: Duration

    /// Creates an advisor for an HTTPS endpoint; any other scheme throws `.invalidConfiguration`.
    public init(endpoint: URL, headers: [String: String] = [:], supportsImages: Bool = true,
                session: URLSession = .shared) throws {
        try self.init(endpoint: endpoint, headers: headers, supportsImages: supportsImages, session: session,
                      timeout: Self.defaultTimeout)
    }

    /// Test seam allowing a shorter total timeout.
    package init(endpoint: URL, headers: [String: String], supportsImages: Bool, session: URLSession,
                 timeout: Duration) throws {
        guard endpoint.scheme?.lowercased() == "https", let host = endpoint.host, !host.isEmpty else {
            throw AutoColorError.invalidConfiguration("advisor endpoint must be an https URL with a host")
        }
        try Self.validateHeaders(headers)
        self.endpoint = endpoint
        self.headers = headers
        self.session = session
        self.timeout = timeout
        capabilities = AdvisorCapabilities(supportsImages: supportsImages)
    }

    /// Rejects header names/values that could split the request. Never echoes the offending value.
    private static func validateHeaders(_ headers: [String: String]) throws {
        let forbidden = CharacterSet(charactersIn: "\r\n\0")
        for (name, value) in headers {
            guard !name.isEmpty, name.rangeOfCharacter(from: forbidden.union(.whitespaces)) == nil,
                  value.rangeOfCharacter(from: forbidden) == nil else {
                throw AutoColorError.invalidConfiguration("advisor header contains forbidden characters")
            }
        }
    }

    public func advise(_ request: AdvisorRequest) async throws -> AdvisorResponse {
        if Task.isCancelled { throw AutoColorError.cancelled }
        try request.validate()
        let urlRequest = try makeURLRequest(request)
        do {
            let body = try await fetchWithDeadline(urlRequest)
            return try Self.decode(body)
        } catch {
            throw Self.mapError(error)
        }
    }

    // MARK: Request

    private func makeURLRequest(_ request: AdvisorRequest) throws -> URLRequest {
        var r = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                           timeoutInterval: Self.seconds(timeout))
        r.httpMethod = "POST"
        r.httpShouldHandleCookies = false
        for (name, value) in headers { r.setValue(value, forHTTPHeaderField: name) }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try CanonicalJSONEncoder().encode(request)
        return r
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        let c = d.components
        return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) / 1e18
    }

    // MARK: Transport

    /// Races the fetch against a total deadline; the loser is cancelled. No retries.
    private func fetchWithDeadline(_ request: URLRequest) async throws -> Data {
        let session = session, timeout = timeout
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await Self.fetch(request, session: session) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw AutoColorError.validationFailed("advisor request timed out")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw AutoColorError.cancelled }
            return first
        }
    }

    private static func fetch(_ request: URLRequest, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AutoColorError.validationFailed("advisor response is not HTTP")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AutoColorError.validationFailed("advisor HTTP status \(http.statusCode)")
        }
        if http.expectedContentLength > Int64(maxResponseBytes) { throw oversize }
        var body = Data()
        body.reserveCapacity(min(max(Int(http.expectedContentLength), 0), maxResponseBytes))
        for try await byte in bytes {
            guard body.count < maxResponseBytes else { throw oversize }
            body.append(byte)
        }
        return body
    }

    private static var oversize: AutoColorError {
        AutoColorError.validationFailed("advisor response exceeds \(maxResponseBytes) bytes")
    }

    // MARK: Decoding and errors

    private static func decode(_ body: Data) throws -> AdvisorResponse {
        do {
            return try AdvisorResponse.decodeStrict(body)
        } catch let e as AutoColorError {
            throw e
        } catch {
            throw AutoColorError.validationFailed("advisor response JSON invalid")
        }
    }

    /// Maps any failure to `.cancelled` (cancellation) or a header-free `.validationFailed`.
    private static func mapError(_ error: Error) -> AutoColorError {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return Task.isCancelled ? .cancelled : .validationFailed("advisor transport cancelled by session")
            }
            if urlError.code == .timedOut { return .validationFailed("advisor request timed out") }
            return .validationFailed("advisor transport failed (URLError \(urlError.code.rawValue))")
        }
        if let e = error as? AutoColorError {
            if Task.isCancelled { return .cancelled }
            return e
        }
        if Task.isCancelled { return .cancelled }
        return .validationFailed("advisor transport failed")
    }
}
