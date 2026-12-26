import Foundation

/// One entry of the update feed: the newest build that is available to download.
public struct UpdateNotice: Equatable, Sendable {
    public let build: Int
    public let version: String
    public let url: URL
    public let notes: String

    public init(build: Int, version: String, url: URL, notes: String) {
        self.build = build
        self.version = version
        self.url = url
        self.notes = notes
    }

    /// True when this build is newer than the one that is running.
    public func isNewer(than runningBuild: Int) -> Bool { build > runningBuild }
}

public enum UpdateFeedError: Error, Equatable, Sendable {
    /// The answer is not the JSON we expect.
    case unreadable
    /// The download link is missing or is not https.
    case insecureLink
    /// The feed address itself is not an https address.
    case badFeedAddress
    case network(String)
}

extension UpdateFeedError {
    /// Plain words for the person using the app. Never includes the address.
    public var plainMessage: String {
        switch self {
        case .unreadable: return "The update server sent an answer DataArm could not read."
        case .insecureLink: return "The update server gave a download link that is not secure, so DataArm ignored it."
        case .badFeedAddress: return "The update address is not a secure (https) address."
        case .network: return "DataArm could not reach the update server."
        }
    }
}

public enum UpdateFeed {
    /// Reads the feed. Rejects a download link that is not https, and anything that is not the expected shape.
    public static func parse(_ data: Data) throws -> UpdateNotice {
        guard data.count < 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let build = (object["build"] as? NSNumber).flatMap({ number -> Int? in
                  // A JSON true/false is also an NSNumber; a build must be a whole number.
                  guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
                  let d = number.doubleValue
                  return d == d.rounded() && d >= 0 && d < 1e9 ? Int(d) : nil
              }),
              let version = object["version"] as? String, !version.isEmpty, version.count <= 40
        else { throw UpdateFeedError.unreadable }
        guard let text = object["url"] as? String, let url = URL(string: text),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty
        else { throw UpdateFeedError.insecureLink }
        let notes = (object["notes"] as? String) ?? ""
        return UpdateNotice(build: build, version: version, url: url, notes: String(notes.prefix(300)))
    }

    /// The feed address must be https.
    public static func validAddress(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Fetches the feed with a plain GET: no query string, no cookies, no cache, and no headers except a fixed
    /// generic one. Runs off the main thread (URLSession does its own work).
    public static func fetch(from address: URL) async throws -> UpdateNotice {
        guard address.scheme?.lowercased() == "https", address.query == nil else { throw UpdateFeedError.badFeedAddress }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "DataArm"]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: address)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw UpdateFeedError.unreadable
            }
            return try parse(data)
        } catch let e as UpdateFeedError {
            throw e
        } catch {
            throw UpdateFeedError.network((error as? URLError).map { "\($0.code.rawValue)" } ?? "other")
        }
    }
}

/// Decides when the quiet launch check may run: at most once a day.
public enum UpdateSchedule {
    public static let interval: TimeInterval = 24 * 60 * 60

    public static func isDue(lastCheck: Date?, now: Date = Date()) -> Bool {
        guard let lastCheck else { return true }
        // A clock set backwards must not stop checks for ever.
        return now < lastCheck || now.timeIntervalSince(lastCheck) >= interval
    }
}
