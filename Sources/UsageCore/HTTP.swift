import Foundation

extension URLSession {
    /// Ephemeral: no cookie jar, no URL cache on disk.
    public static let headroom: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()
}

enum HTTP {
    /// Explicit Cookie headers survive URLSession redirects, even with its cookie jar disabled.
    private final class CredentialRedirectGuard: NSObject, URLSessionTaskDelegate {
        let origin: URL
        init(origin: URL) { self.origin = origin }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void)
        {
            func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
            guard let url = request.url,
                  url.scheme?.lowercased() == origin.scheme?.lowercased(),
                  url.host?.lowercased() == origin.host?.lowercased(), port(url) == port(origin)
            else { completionHandler(nil); return }
            completionHandler(request)
        }
    }

    /// A status the caller asked to handle itself (see `send(_:session:providerName:passing:)`).
    struct Status: Error {
        var code: Int
        var body = Data()
    }

    /// Whether a credential read from a file can go in a header as it is.
    static func isHeaderSafe(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value != 0x7F }
    }

    /// A server on this Mac: where a login may go for tests and verification scripts.
    static func isLoopback(scheme: String, host: String) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(host.lowercased())
            && (scheme.lowercased() == "http" || scheme.lowercased() == "https")
    }

    static func retryAfter(_ value: String, now: Date = Date()) -> TimeInterval? {
        if let seconds = TimeInterval(value), seconds.isFinite { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    /// Sends a request and maps status codes to ProviderError. Codes in `passing` are thrown as
    /// `Status` instead, for callers that retry them differently.
    static func send(
        _ request: URLRequest, session: URLSession, providerName: String, passing: Set<Int> = []) async throws -> Data
    {
        try await exchange(request, session: session, providerName: providerName, passing: passing).0
    }

    /// The same, with the response's headers.
    static func exchange(
        _ request: URLRequest, session: URLSession, providerName: String, passing: Set<Int> = []) async throws -> (Data, HTTPURLResponse)
    {
        let data: Data
        let response: URLResponse
        do {
            let authenticated = request.value(forHTTPHeaderField: "Cookie") != nil
                || request.value(forHTTPHeaderField: "Authorization") != nil
            let redirectGuard = authenticated ? request.url.map(CredentialRedirectGuard.init) : nil
            (data, response) = try await session.data(for: request, delegate: redirectGuard)
        } catch {
            throw ProviderError.network(safeNetworkTag(error))
        }
        guard let http = response as? HTTPURLResponse else { throw ProviderError.unexpectedFormat("no HTTP response") }
        if passing.contains(http.statusCode) { throw Status(code: http.statusCode, body: data) }
        switch http.statusCode {
        case 200..<300: return (data, http)
        case 401, 403: throw ProviderError.unauthorized(status: http.statusCode)
        case 429:
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap { retryAfter($0) }
            throw ProviderError.rateLimited(retryAfter: retry)
        default: throw failure(providerName: providerName, status: http.statusCode)
        }
    }

    static func failure(providerName: String, status: Int) -> ProviderError {
        .httpStatus(status)
    }

    static func jsonRequest(_ url: URL, timeout: TimeInterval = 15, headers: [(String, String)] = []) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Headroom", forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        return request
    }

    /// Short, locale-independent tag safe to include in a bug report (never URLs, paths or hosts).
    static func safeNetworkTag(_ error: any Error) -> String {
        guard let url = error as? URLError else { return "network error" }
        switch url.code {
        case .notConnectedToInternet: return "notConnectedToInternet"
        case .timedOut: return "timedOut"
        case .cannotFindHost: return "cannotFindHost"
        case .cannotConnectToHost: return "cannotConnectToHost"
        case .networkConnectionLost: return "networkConnectionLost"
        case .dnsLookupFailed: return "dnsLookupFailed"
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return "tlsError"
        case .cancelled: return "cancelled"
        default: return "URLError(\(url.code.rawValue))"
        }
    }
}

/// Lightweight JSON dictionary extraction without synthesized `Decodable` metadata.
enum JSON {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func dict(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    static func string(_ value: Any?) -> String? { value as? String }

    static func bool(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    static func double(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    static func int(_ value: Any?) -> Int? {
        double(value).flatMap(Int.init(exactly:))
    }

    static func int64(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        switch CFNumberGetType(n) {
        case .float32Type, .float64Type, .floatType, .doubleType, .cgFloatType:
            return Int64(exactly: n.doubleValue)
        default:
            return n.int64Value
        }
    }

    /// A value that may be left out or null. One of the wrong type fails the report: read as absent, it could
    /// show the wrong limit.
    static func optional<T>(_ value: Any?, _ read: (Any?) -> T?) throws -> T? {
        guard let value, !(value is NSNull) else { return nil }
        guard let result = read(value) else { throw ProviderError.unexpectedFormat("invalid JSON") }
        return result
    }

    static func lossyDouble(_ value: Any?) -> Double? {
        double(value) ?? (value as? String).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
    }
}

func parseISODate(_ raw: String) -> Date? {
    if let result = raw.utf8.withContiguousStorageIfAvailable({ parseISODateBytes($0, allowOffset: true) }) {
        return result
    }
    return Array(raw.utf8).withUnsafeBufferPointer { parseISODateBytes($0, allowOffset: true) }
}

/// `2026-10-15T07:52:26.877Z`, the shape Claude logs on every line, without a formatter: the
/// log parser reads hundreds of thousands of them. nil for anything else (offsets, no `Z`).
func parseUTCTimestamp(_ raw: String) -> Date? {
    if let result = raw.utf8.withContiguousStorageIfAvailable({ parseISODateBytes($0, allowOffset: false) }) {
        return result
    }
    return Array(raw.utf8).withUnsafeBufferPointer { parseISODateBytes($0, allowOffset: false) }
}

/// Zero-allocation ISO-8601 / RFC-3339 timestamp parser over raw UTF-8 bytes.
/// Supports `YYYY-MM-DDTHH:MM:SS(.frac)?(Z|[+-]HH:?MM)` with strict calendar and suffix validation.
func parseISODateBytes(_ bytes: UnsafeBufferPointer<UInt8>, allowOffset: Bool = true) -> Date? {
    let count = bytes.count
    guard count >= 20, let base = bytes.baseAddress else { return nil }
    guard base[4] == 0x2D,  // '-'
          base[7] == 0x2D,  // '-'
          base[10] == 0x54, // 'T'
          base[13] == 0x3A, // ':'
          base[16] == 0x3A  // ':'
    else { return nil }

    @inline(__always)
    func num(_ from: Int, _ len: Int) -> Int? {
        var n = 0
        for i in from..<(from + len) {
            let d = Int(base[i]) - 48
            guard d >= 0 && d <= 9 else { return nil }
            n = n * 10 + d
        }
        return n
    }

    guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2),
          let h = num(11, 2), let mi = num(14, 2), let s = num(17, 2),
          mo >= 1, mo <= 12, d >= 1, d <= 31, h < 24, mi < 60, s < 61
    else { return nil }
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
    let monthDays = mo == 2 ? (leap ? 29 : 28) : ((mo == 4 || mo == 6 || mo == 9 || mo == 11) ? 30 : 31)
    guard d <= monthDays else { return nil }

    var i = 19
    var fraction = 0.0
    if base[i] == 0x2E { // '.'
        i += 1
        let fracStart = i
        var scale = 0.1
        while i < count {
            let digit = Int(base[i]) - 48
            guard digit >= 0 && digit <= 9 else { break }
            if scale > 0 {
                fraction += Double(digit) * scale
                scale /= 10
            }
            i += 1
        }
        guard i > fracStart else { return nil }
    }

    guard i < count else { return nil }
    let offsetSeconds: Int
    let tz = base[i]
    if tz == 0x5A { // 'Z'
        guard i + 1 == count else { return nil }
        offsetSeconds = 0
    } else if allowOffset && (tz == 0x2B || tz == 0x2D) { // '+' or '-'
        let sign = tz == 0x2B ? 1 : -1
        i += 1
        guard i + 4 <= count, let oh = num(i, 2), oh < 24 else { return nil }
        i += 2
        if i < count, base[i] == 0x3A { // ':'
            i += 1
        }
        guard i + 2 == count, let om = num(i, 2), om < 60 else { return nil }
        offsetSeconds = sign * (oh * 3600 + om * 60)
    } else {
        return nil
    }

    // Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's days_from_civil).
    let yy = mo <= 2 ? y - 1 : y
    let era = (yy >= 0 ? yy : yy - 399) / 400
    let yoe = yy - era * 400
    let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let days = era * 146_097 + doe - 719_468
    return Date(timeIntervalSince1970: Double(days * 86400 + h * 3600 + mi * 60 + s - offsetSeconds) + fraction)
}
