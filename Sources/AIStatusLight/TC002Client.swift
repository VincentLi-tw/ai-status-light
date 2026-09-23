import Foundation

struct TC002DeviceInfo: Decodable, Equatable {
    let devSn: String
    let ssid: String
    let ip: String
    let mac: String
    let mcuVer: String
    let appVer: String
}

private struct TC002APIResponse: Decodable {
    let code: Int
    let message: String
}

enum TC002ClientError: LocalizedError {
    case invalidAddress
    case invalidAppName
    case nonHTTPResponse
    case httpStatus(Int, String)
    case deviceRejected(Int, String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "TC002 位址格式不正確"
        case .invalidAppName:
            return "Custom App 名稱只能使用英文字母、數字、底線或連字號"
        case .nonHTTPResponse:
            return "TC002 沒有回傳有效的 HTTP 回應"
        case let .httpStatus(status, message):
            return "TC002 HTTP \(status)：\(message)"
        case let .deviceRejected(code, message):
            return "TC002 拒絕請求（\(code)）：\(message)"
        }
    }
}

struct TC002Client {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func deviceInfo(baseAddress: String) async throws -> TC002DeviceInfo {
        let request = try request(baseAddress: baseAddress, path: "getBase")
        let data = try await send(request)
        return try JSONDecoder().decode(TC002DeviceInfo.self, from: data)
    }

    func updateCustomApp(
        baseAddress: String,
        appName: String,
        payload: Data
    ) async throws {
        let safeName = try validatedAppName(appName)
        var request = try request(
            baseAddress: baseAddress,
            path: "api/custom",
            queryItems: [URLQueryItem(name: "name", value: safeName)]
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        let data = try await send(request)
        try validateAPIResponse(data)
    }

    func switchToCustomApp(baseAddress: String, appName: String) async throws {
        let safeName = try validatedAppName(appName)
        var request = try request(
            baseAddress: baseAddress,
            path: "api/switchDiyApp",
            queryItems: [URLQueryItem(name: "name", value: safeName)]
        )
        request.httpMethod = "POST"
        let data = try await send(request)
        try validateAPIResponse(data)
    }

    private func request(
        baseAddress: String,
        path: String,
        queryItems: [URLQueryItem] = []
    ) throws -> URLRequest {
        var rawAddress = baseAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawAddress.isEmpty else { throw TC002ClientError.invalidAddress }
        if !rawAddress.contains("://") {
            rawAddress = "http://" + rawAddress
        }

        guard var components = URLComponents(string: rawAddress),
              components.host != nil else {
            throw TC002ClientError.invalidAddress
        }
        components.path = "/" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else { throw TC002ClientError.invalidAddress }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TC002ClientError.nonHTTPResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "未知錯誤"
            throw TC002ClientError.httpStatus(httpResponse.statusCode, body)
        }
        return data
    }

    private func validateAPIResponse(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let response = try JSONDecoder().decode(TC002APIResponse.self, from: data)
        guard response.code == 200 else {
            throw TC002ClientError.deviceRejected(response.code, response.message)
        }
    }

    private func validatedAppName(_ appName: String) throws -> String {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy(allowed.contains) else {
            throw TC002ClientError.invalidAppName
        }
        return trimmed
    }
}
