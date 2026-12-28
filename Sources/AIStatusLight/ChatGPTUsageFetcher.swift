import Foundation

/// The 5-hour/weekly Codex rate limits. `codex app-server` is asked first; the
/// unofficial endpoint the desktop app uses is only a fallback. For the
/// fallback the token is re-read from disk on every fetch instead of cached,
/// since the desktop app refreshes it in the background while it runs.
struct ChatGPTUsageFetcher {
    private let authFileURL: URL
    private let session: URLSession
    private let appServer: CodexAppServerClient?

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        session: URLSession = .shared,
        appServer: CodexAppServerClient? = nil
    ) {
        authFileURL = homeDirectory.appendingPathComponent(".codex/auth.json")
        self.session = session
        self.appServer = appServer
    }

    func fetchUsage() async throws -> ChatGPTUsage {
        var appServerError: Error?
        if let appServer {
            do {
                return try await appServer.fetchUsage()
            } catch {
                appServerError = error
            }
        }
        // Without credentials there is no fallback, so report why the primary
        // source failed instead of "not signed in".
        if let appServerError, (try? readCredentials()) == nil {
            throw appServerError
        }
        return try await fetchFromWham()
    }

    private func fetchFromWham() async throws -> ChatGPTUsage {
        let (accessToken, accountID) = try readCredentials()

        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "chatgpt-account-id")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw UsageError.timedOut
        } catch {
            throw UsageError.network
        }
        guard let http = response as? HTTPURLResponse else { throw UsageError.network }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw UsageError.notSignedIn
        default: throw UsageError.httpStatus(http.statusCode)
        }

        guard let decoded = try? JSONDecoder().decode(WhamUsageResponse.self, from: data) else {
            throw UsageError.unrecognizedOutput
        }
        // An idle account (nothing sent yet this window) can omit primary_window/
        // secondary_window entirely, or omit individual fields on them. Treat any
        // missing piece as 0% used rather than failing the whole refresh, so the
        // bars keep showing around the clock instead of disappearing while idle.
        let now = Date()
        func window(_ window: WhamUsageResponse.RateLimit.Window?) -> UsageWindow {
            UsageWindow(
                percentUsed: window?.usedPercent ?? 0,
                resetsAt: now.addingTimeInterval(TimeInterval(window?.resetAfterSeconds ?? 0))
            )
        }
        return ChatGPTUsage(
            fiveHour: window(decoded.rateLimit?.primaryWindow),
            weekly: window(decoded.rateLimit?.secondaryWindow),
            fetchedAt: now,
            source: .whamAPI
        )
    }

    private func readCredentials() throws -> (accessToken: String, accountID: String) {
        guard let data = try? Data(contentsOf: authFileURL),
              let auth = try? JSONDecoder().decode(CodexAuthFile.self, from: data) else {
            throw UsageError.notSignedIn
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
            let usedPercent: Int?
            let resetAfterSeconds: Int?

            enum CodingKeys: String, CodingKey {
                case usedPercent = "used_percent"
                case resetAfterSeconds = "reset_after_seconds"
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
