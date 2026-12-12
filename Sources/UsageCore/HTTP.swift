import Foundation

extension URLSession {
    /// Ephemeral: no cookie jar, no URL cache on disk.
    public static let usageChecker: URLSession = {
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
        let data: Data
        let response: URLResponse
        do {
            let authenticated = request.value(forHTTPHeaderField: "Cookie") != nil
                || request.value(forHTTPHeaderField: "Authorization") != nil
            let redirectGuard = authenticated ? request.url.map(CredentialRedirectGuard.init) : nil
            (data, response) = try await session.data(for: request, delegate: redirectGuard)
        } catch {
            throw ProviderError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw ProviderError.unexpected("No HTTP response") }
        if passing.contains(http.statusCode) { throw Status(code: http.statusCode, body: data) }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw ProviderError.loginExpired
        case 429:
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap { retryAfter($0) }
            throw ProviderError.rateLimited(retryAfter: retry)
        default: throw failure(providerName: providerName, status: http.statusCode)
        }
    }

    static func failure(providerName: String, status: Int) -> ProviderError {
        .unexpected("\(providerName) API returned HTTP \(status)")
    }
}

func parseISODate(_ raw: String) -> Date? {
    if let d = parseUTCTimestamp(raw) { return d }
    // Foundation normalizes invalid dates and ignores suffix garbage; validate before falling back.
    let syntax = #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9])\z"#
    guard raw.range(of: syntax, options: .regularExpression) != nil,
          parseUTCTimestamp(String(raw.prefix(19)) + "Z") != nil else { return nil }
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = withFraction.date(from: raw) { return d }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: raw)
}

/// `2026-10-15T07:52:26.877Z`, the shape Claude logs on every line, without a formatter: the
/// log parser reads hundreds of thousands of them. nil for anything else (offsets, no `Z`).
func parseUTCTimestamp(_ raw: String) -> Date? {
    var utf8 = raw.utf8.makeIterator()
    var bytes: [UInt8] = []
    bytes.reserveCapacity(24)
    while let b = utf8.next() {
        guard bytes.count < 32 else { return nil }
        bytes.append(b)
    }
    guard bytes.count >= 20, bytes.last == UInt8(ascii: "Z"), bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
          bytes[10] == UInt8(ascii: "T"), bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":")
    else { return nil }
    func num(_ from: Int, _ count: Int) -> Int? {
        var n = 0
        for i in from..<(from + count) {
            let d = Int(bytes[i]) - 48
            guard (0...9).contains(d) else { return nil }
            n = n * 10 + d
        }
        return n
    }
    guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2), let h = num(11, 2), let mi = num(14, 2),
          let s = num(17, 2), (1...12).contains(mo), (1...31).contains(d), h < 24, mi < 60, s < 61
    else { return nil }
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
    let monthDays = mo == 2 ? (leap ? 29 : 28) : ([4, 6, 9, 11].contains(mo) ? 30 : 31)
    guard d <= monthDays else { return nil }
    var fraction = 0.0
    if bytes.count > 20 {
        guard bytes[19] == UInt8(ascii: "."), bytes.count > 21 else { return nil }
        var scale = 0.1
        for i in 20..<(bytes.count - 1) {
            let digit = Int(bytes[i]) - 48
            guard (0...9).contains(digit) else { return nil }
            fraction += Double(digit) * scale
            scale /= 10
        }
    } else if bytes[19] != UInt8(ascii: "Z") {
        return nil
    }
    // Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's days_from_civil).
    let yy = mo <= 2 ? y - 1 : y
    let era = (yy >= 0 ? yy : yy - 399) / 400
    let yoe = yy - era * 400
    let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let days = era * 146_097 + doe - 719_468
    return Date(timeIntervalSince1970: Double(days * 86400 + h * 3600 + mi * 60 + s) + fraction)
}
