import Foundation

/// One entry of Ollama's `GET /api/ps`: a model currently resident in unified memory.
struct OllamaLoadedModel: Decodable, Equatable, Sendable {
    let name: String
    let sizeVRAM: Int64
    let contextLength: Int?
    let expiresAt: Date?

    private enum CodingKeys: String, CodingKey {
        case name
        case sizeVRAM = "size_vram"
        case contextLength = "context_length"
        case expiresAt = "expires_at"
    }

    init(name: String, sizeVRAM: Int64, contextLength: Int?, expiresAt: Date?) {
        self.name = name
        self.sizeVRAM = sizeVRAM
        self.contextLength = contextLength
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        sizeVRAM = try container.decodeIfPresent(Int64.self, forKey: .sizeVRAM) ?? 0
        contextLength = try container.decodeIfPresent(Int.self, forKey: .contextLength)
        // Ollama writes fractional seconds and a numeric offset ("2026-12-07T11:06:14.637378+08:00"),
        // which plain `.iso8601` rejects. An unparsable date is shown as unknown, not as an error:
        // the name and size are what the status line is for.
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt).flatMap(Self.parseDate)
    }

    static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// Ollama's model lifecycle, separate from generation: what is loaded, and evicting it on demand.
enum OllamaRuntime {
    static let defaultBase = URL(string: "http://localhost:11434")!

    private struct PS: Decodable {
        let models: [OllamaLoadedModel]
    }

    private struct Unload: Encodable {
        let model: String
        // 0 evicts immediately; verified 2026-12-07 on Ollama 0.40.3 — the reply carries
        // `done_reason: "unload"` and `/api/ps` is empty straight after.
        let keep_alive = 0
    }

    static func decodeLoaded(_ data: Data) throws -> [OllamaLoadedModel] {
        try JSONDecoder().decode(PS.self, from: data).models
    }

    static func loaded(base: URL = defaultBase) async throws -> [OllamaLoadedModel] {
        try decodeLoaded(await CleanupHTTP.get(base.appending(path: "api/ps")))
    }

    static func unload(model: String, base: URL = defaultBase) async throws {
        let body = try JSONEncoder().encode(Unload(model: model))
        _ = try await CleanupHTTP.post(json: body, to: base.appending(path: "api/generate"), headers: [:])
    }
}
