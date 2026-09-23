import Foundation

final class StatusOutput {
    static let statusFileURL = URL(fileURLWithPath: "/tmp/ai-status-light.json")
    static let diagnosticsFileURL = URL(fileURLWithPath: "/tmp/ai-status-light-diagnostics.json")

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    func publish(_ payload: StatusPayload, webhookURL: String) {
        guard let data = try? encoder.encode(payload) else { return }
        try? data.write(to: Self.statusFileURL, options: .atomic)

        let trimmedURL = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, let url = URL(string: trimmedURL) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 3
        request.httpBody = data
        URLSession.shared.dataTask(with: request).resume()
    }

    func publishDiagnostics(_ payload: DiagnosticPayload) {
        guard let data = try? encoder.encode(payload) else { return }
        try? data.write(to: Self.diagnosticsFileURL, options: .atomic)
    }
}
