import Foundation
import Security

/// Reads the 5-hour/weekly Claude subscription usage via the
/// `anthropic-ratelimit-unified-*` response headers that api.anthropic.com
/// returns on any Messages API call made with a claude.ai OAuth token. There
/// is no dedicated usage endpoint for this, so this sends the smallest
/// possible message (max_tokens: 1) purely to read its response headers --
/// each check spends a sliver of real usage, which is why this is polled on
/// a slower cadence than the ChatGPT fetcher.
///
/// The OAuth token is the same one Claude Code (the CLI) already stores in
/// the macOS Keychain under the service name "Claude Code-credentials";
/// re-read on every fetch instead of cached, since Claude Code refreshes it
/// in the background.
struct ClaudeUsageFetcher {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    enum FetchError: Error {
        case credentialsUnavailable
        case unexpectedResponse
    }

    func fetchUsage() async throws -> ClaudeUsage {
        let accessToken = try readAccessToken()

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "claude-haiku-4-5-20251001",
            "max_tokens": 1,
            "messages": [["role": "user", "content": "hi"]]
        ])

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw FetchError.unexpectedResponse
        }

        guard let fiveHourUtilization = http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-5h-utilization"),
              let fiveHourReset = http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-5h-reset"),
              let weeklyUtilization = http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-7d-utilization"),
              let weeklyReset = http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-7d-reset") else {
            throw FetchError.unexpectedResponse
        }

        return ClaudeUsage(
            fiveHour: UsageWindow(
                percentUsed: percent(fromUtilization: fiveHourUtilization),
                resetsAt: date(fromEpochSeconds: fiveHourReset)
            ),
            weekly: UsageWindow(
                percentUsed: percent(fromUtilization: weeklyUtilization),
                resetsAt: date(fromEpochSeconds: weeklyReset)
            ),
            fetchedAt: Date()
        )
    }

    private func percent(fromUtilization value: String) -> Int {
        let fraction = Double(value) ?? 0
        return Int((fraction * 100).rounded())
    }

    private func date(fromEpochSeconds value: String) -> Date {
        Date(timeIntervalSince1970: Double(value) ?? Date().timeIntervalSince1970)
    }

    private func readAccessToken() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Code-credentials",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let auth = try? JSONDecoder().decode(ClaudeCodeCredentials.self, from: data) else {
            throw FetchError.credentialsUnavailable
        }
        return auth.claudeAiOauth.accessToken
    }
}

private struct ClaudeCodeCredentials: Decodable {
    struct OAuth: Decodable {
        let accessToken: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "accessToken"
        }
    }
    let claudeAiOauth: OAuth
}
