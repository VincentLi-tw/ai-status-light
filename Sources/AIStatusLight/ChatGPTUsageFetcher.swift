import Foundation

/// Reads the 5-hour/weekly Codex rate-limit usage that the ChatGPT desktop
/// app already tracks for itself, via the same unofficial endpoint it calls.
/// Re-reads the token from disk on every fetch instead of caching it, since
/// the desktop app refreshes it in the background while it runs.
struct ChatGPTUsageFetcher {
    private let authFileURL: URL
    private let session: URLSession

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        session: URLSession = .shared
    ) {
        authFileURL = homeDirectory.appendingPathComponent(".codex/auth.json")
        self.session = session
    }

    enum FetchError: Error {
        case authFileUnavailable
        case unexpectedResponse
    }

    func fetchUsage() async throws -> ChatGPTUsage {
        let (accessToken, accountID) = try readCredentials()

        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "chatgpt-account-id")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw FetchError.unexpectedResponse
        }

        let decoded = try JSONDecoder().decode(WhamUsageResponse.self, from: data)
        // An idle account (nothing sent yet this window) can omit primary_window/
        // secondary_window entirely, or omit individual fields on them. Treat any
        // missing piece as 0% used rather than failing the whole refresh, so the
        // bars keep showing around the clock instead of disappearing while idle.
        let primary = decoded.rateLimit?.primaryWindow
        let secondary = decoded.rateLimit?.secondaryWindow

        let now = Date()
        return ChatGPTUsage(
            fiveHour: UsageWindow(
                percentUsed: primary?.usedPercent ?? 0,
                resetsAt: now.addingTimeInterval(TimeInterval(primary?.resetAfterSeconds ?? 0))
            ),
            weekly: UsageWindow(
                percentUsed: secondary?.usedPercent ?? 0,
                resetsAt: now.addingTimeInterval(TimeInterval(secondary?.resetAfterSeconds ?? 0))
            ),
            fetchedAt: now
        )
    }

    private func readCredentials() throws -> (accessToken: String, accountID: String) {
        guard let data = try? Data(contentsOf: authFileURL),
              let auth = try? JSONDecoder().decode(CodexAuthFile.self, from: data) else {
            throw FetchError.authFileUnavailable
        }
        return (auth.tokens.accessToken, auth.tokens.accountID)
    }
}

private struct CodexAuthFile: Decodable {
    struct Tokens: Decodable {
        let accessToken: String
        let accountID: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case accountID = "account_id"
        }
    }
    let tokens: Tokens
}

private struct WhamUsageResponse: Decodable {
    struct RateLimit: Decodable {
        struct Window: Decodable {
            let usedPercent: Int
            let resetAfterSeconds: Int

            enum CodingKeys: String, CodingKey {
                case usedPercent = "used_percent"
                case resetAfterSeconds = "reset_after_seconds"
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                usedPercent = try container.decodeIfPresent(Int.self, forKey: .usedPercent) ?? 0
                resetAfterSeconds = try container.decodeIfPresent(Int.self, forKey: .resetAfterSeconds) ?? 0
            }
        }
        let primaryWindow: Window?
        let secondaryWindow: Window?

        enum CodingKeys: String, CodingKey {
            case primaryWindow = "primary_window"
            case secondaryWindow = "secondary_window"
        }
    }
    let rateLimit: RateLimit?

    enum CodingKeys: String, CodingKey {
        case rateLimit = "rate_limit"
    }
}
