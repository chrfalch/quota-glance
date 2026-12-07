import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum BrowserSession {
    static func normalized(_ input: String, for provider: Provider) throws -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw UsageError.missingSession }
        guard value.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw UsageError.invalidSession
        }
        if value.lowercased().hasPrefix("cookie:") {
            value = String(value.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces)
        }
        if provider == .claude {
            let prefix = "sessionKey="
            if let pair = value.split(separator: ";").map({
                $0.trimmingCharacters(in: .whitespaces)
            }).first(where: { $0.hasPrefix(prefix) }) {
                value = String(pair.dropFirst(prefix.count))
            }
            guard !value.isEmpty,
                  value.utf8.allSatisfy({ $0 > 32 && ![34, 44, 59, 92].contains($0) })
            else { throw UsageError.invalidSession }
            return "sessionKey=\(value)"
        }
        let pairs = value.split(separator: ";")
        guard !pairs.isEmpty, pairs.allSatisfy({ pair in
            let parts = pair.trimmingCharacters(in: .whitespaces)
                .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[0].isEmpty && !parts[0].contains(" ")
        }) else { throw UsageError.invalidSession }
        return value
    }
}

struct WebUsage {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        session = URLSession(configuration: configuration, delegate: StopRedirects(), delegateQueue: nil)
    }

    func read(_ subscription: Subscription, cookie: String) async throws -> UsageSnapshot {
        switch subscription.provider {
        case .claude:
            let organizations = try await get(URL(string: "https://claude.ai/api/organizations")!, cookie: cookie)
            let organization = try WebUsageParser.claudeOrganization(organizations, selected: subscription.organizationID)
            let url = URL(string: "https://claude.ai/api/organizations/\(organization.uuid.uuidString.lowercased())/usage")!
            return try WebUsageParser.claude(try await get(url, cookie: cookie), name: organization.name)
        case .gemini:
            var endpoint = URLComponents()
            endpoint.scheme = "https"
            endpoint.host = "gemini.google.com"
            endpoint.path = "\(subscription.geminiAccountPath)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
            endpoint.queryItems = [
                URLQueryItem(name: "query_signature", value: "2/dWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g="),
                URLQueryItem(name: "variables", value: #"{"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]}}"#)
            ]
            // The endpoint decodes the query as form data, where a literal plus is a space.
            endpoint.percentEncodedQuery = endpoint.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            return try WebUsageParser.gemini(
                try await get(endpoint.url!, cookie: cookie, referer: subscription.dashboard)
            )
        case .chatGPT:
            throw UsageError.unexpectedResponse
        }
    }

    private func get(_ url: URL, cookie: String, referer: URL? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let referer { request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }

        let payload: (Data, URLResponse)
        do {
            payload = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw UsageError.network
        }
        let (data, response) = payload
        guard let response = response as? HTTPURLResponse else { throw UsageError.unexpectedResponse }
        let location = response.value(forHTTPHeaderField: "Location")
            .flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        if response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge"
            || (location?.host == "www.google.com" || location?.host == "google.com")
                && location?.path.hasPrefix("/sorry") == true {
            throw UsageError.verification
        }
        switch response.statusCode {
        case 200:
            if String(decoding: data.prefix(128), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
                throw UsageError.signInAgain
            }
            return data
        case 401, 403: throw UsageError.signInAgain
        case 300..<400 where location?.host == "accounts.google.com": throw UsageError.signInAgain
        case 429: throw UsageError.rateLimited
        default: throw UsageError.http(response.statusCode)
        }
    }
}

private final class StopRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum WebUsageParser {
    struct ClaudeOrganization: Decodable {
        let uuid: UUID
        let name: String?
        let capabilities: [String]?
    }

    static func claudeOrganization(_ data: Data, selected: UUID?) throws -> ClaudeOrganization {
        guard let organizations = try? JSONDecoder().decode([ClaudeOrganization].self, from: data) else {
            throw UsageError.unexpectedResponse
        }
        if let selected {
            guard let organization = organizations.first(where: { $0.uuid == selected }) else {
                throw UsageError.organizationNotFound
            }
            return organization
        }
        let chat = organizations.filter { $0.capabilities?.contains(where: { $0.lowercased() == "chat" }) == true }
        let eligible = chat.isEmpty ? organizations.filter { organization in
            // Older responses may omit capabilities for chat workspaces.
            Set(organization.capabilities?.map { $0.lowercased() } ?? []) != ["api"]
        } : chat
        if eligible.count > 1 { throw UsageError.chooseOrganization }
        guard let organization = eligible.first else { throw UsageError.noOrganization }
        return organization
    }

    static func claude(_ data: Data, name: String?) throws -> UsageSnapshot {
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.unexpectedResponse
        }
        let knownWindows = [
            ("five_hour", "5-hour limit"),
            ("seven_day", "Weekly limit"),
            ("seven_day_sonnet", "Weekly Sonnet"),
            ("seven_day_opus", "Weekly Opus"),
            ("seven_day_cowork", "Weekly Cowork"),
            ("seven_day_oauth_apps", "Weekly OAuth apps")
        ]
        let windows = knownWindows.compactMap { key, title -> UsageWindow? in
            guard let limit = response[key] as? [String: Any] else { return nil }
            return UsageWindow(
                name: title,
                usedPercent: jsonNumber(limit["utilization"]),
                resetsAt: isoDate(limit["resets_at"] as? String)
            )
        }
        return try UsageSnapshot(windows: windows, account: name)
    }

    static func gemini(_ data: Data) throws -> UsageSnapshot {
        // Google may prefix the JSON with an XSSI guard.
        var source = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if source.hasPrefix(")]}'") { source.removeFirst(4) }
        guard let entries = try? JSONSerialization.jsonObject(with: Data(source.utf8)) as? [[String: Any]],
              let entry = entries.first(where: { ($0["data"] as? [String: Any])?["viewer"] != nil }),
              let payload = entry["data"] as? [String: Any] else {
            throw UsageError.unexpectedResponse
        }
        if payload["viewer"] is NSNull { throw UsageError.signInAgain }
        let viewer = payload["viewer"] as? [String: Any]
        let rpcs = viewer?["rpcs"] as? [String: Any]
        let usage = rpcs?["getUsageInfo"]
        if usage is NSNull, let errors = entry["errors"] as? [[String: Any]] {
            let usageErrors = errors.filter {
                $0["path"] as? [String] == ["viewer", "rpcs", "getUsageInfo"]
            }
            if !usageErrors.isEmpty, usageErrors.allSatisfy({ error in
                let extensions = error["extensions"] as? [String: Any]
                let status = extensions?["status"] as? [String: Any]
                return [7, 16].contains(status?["code"] as? Int ?? 0)
            }) { throw UsageError.signInAgain }
        }
        guard let pools = (usage as? [String: Any])?["pools"] as? [[String: Any]] else {
            throw UsageError.unexpectedResponse
        }
        let windows = [("GXU_FIVE_HOURLY", "5-hour limit"), ("GXU_WEEKLY", "Weekly limit")]
            .compactMap { key, title -> UsageWindow? in
                guard let pool = pools.first(where: { $0["poolType"] as? String == key }) else { return nil }
                let reset = (pool["gxu"] as? [String: Any])?["windowRefreshesAt"] as? String
                return UsageWindow(
                    name: title,
                    usedPercent: jsonNumber(pool["percentageUsed"]).map { $0 * 100 },
                    resetsAt: isoDate(reset)
                )
            }
        return try UsageSnapshot(windows: windows)
    }

    private static func jsonNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private static func isoDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.remove(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}
