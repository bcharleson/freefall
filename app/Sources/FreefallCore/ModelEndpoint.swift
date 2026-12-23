import Foundation

/// A model server the user set up in Settings > Models: on this Mac, on the
/// network or in the cloud. The brain runs it as `custom:<model>`
/// (src/freefall/providers/custom.py). Its key is not in here: it is in the
/// Keychain under `keyAccount`.
public struct ModelEndpoint: Codable, Equatable, Identifiable, Sendable {
    /// What the server speaks; the raw values are the brain's `endpoint_format`.
    public enum Format: String, Codable, CaseIterable, Sendable {
        case chat = "openai-chat"
        case responses = "openai-responses"
        case anthropic
        case gemini

        public var title: String {
            switch self {
            case .chat: return "OpenAI Chat Completions"
            case .responses: return "OpenAI Responses"
            case .anthropic: return "Anthropic Messages"
            case .gemini: return "Gemini"
            }
        }

        /// What the brain adds to the address for a request.
        public var path: String {
            switch self {
            case .chat: return "/chat/completions"
            case .responses: return "/responses"
            case .anthropic: return "/messages"
            case .gemini: return "/models/<model>:streamGenerateContent"
            }
        }
    }

    public var id: String
    public var name: String
    public var format: Format
    public var address: String
    public var model: String
    /// Sent as `reasoning_effort` by Chat Completions only; "" sends nothing.
    public var effort: String
    /// Longest reply in tokens; nil is the brain's default.
    public var maxTokens: Int?
    /// Most images one request may carry (Groq's vision models take 3); nil is no limit.
    public var maxImages: Int?

    public init(id: String = UUID().uuidString, name: String = "", format: Format = .chat, address: String = "",
                model: String = "", effort: String = "", maxTokens: Int? = nil, maxImages: Int? = nil) {
        self.id = id
        self.name = name
        self.format = format
        self.address = address
        self.model = model
        self.effort = effort
        self.maxTokens = maxTokens
        self.maxImages = maxImages
    }

    /// The provider in BrainLaunch.providers that runs the endpoint in use.
    public static let providerName = "Custom endpoint"
    /// Where the brain reads the key of the endpoint in use.
    public static let keyEnv = "FREEFALL_ENDPOINT_KEY"
    public static let addressEnv = "FREEFALL_CUSTOM_BASE_URL"
    static let keyPrefix = "ENDPOINT_KEY_"
    public static let efforts = ["none", "minimal", "low", "medium", "high"]

    public var keyAccount: String { Self.keyPrefix + id }

    /// Saved keys as the brain's environment: an endpoint's under `keyEnv`.
    public static func brainKeys(_ saved: [String: String]) -> [String: String] {
        Dictionary(saved.map { ($0.key.hasPrefix(keyPrefix) ? keyEnv : $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    /// Starting points. The addresses are the servers' own defaults.
    public static let presets: [ModelEndpoint] = [
        ModelEndpoint(id: "lmstudio", name: "LM Studio", address: "http://127.0.0.1:1234/v1"),
        ModelEndpoint(id: "llamacpp", name: "llama.cpp", address: "http://127.0.0.1:8080/v1"),
        ModelEndpoint(id: "vllm", name: "vLLM", address: "http://127.0.0.1:8000/v1"),
        ModelEndpoint(id: "ollama", name: "Ollama", address: "http://127.0.0.1:11434/v1"),
        // Groq: about 450 tokens a second. Its vision model is a preview and takes 3 images a request.
        ModelEndpoint(id: "groq", name: "Groq", address: "https://api.groq.com/openai/v1",
                      model: "qwen/qwen3.8-27b", maxImages: 3),
        ModelEndpoint(id: "cloud", name: "Cloud or company server", address: "https://"),
    ]

    /// A new endpoint from a preset, with an id of its own.
    public static func new(from preset: ModelEndpoint) -> ModelEndpoint {
        var e = preset
        e.id = UUID().uuidString
        if preset.id == "cloud" { e.name = "" }
        return e
    }

    /// The address the brain gets: trimmed, with no slash at the end.
    public var cleanAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    public var host: String { URLComponents(string: cleanAddress)?.host ?? "" }
    /// The server a key belongs to: scheme, host and port.
    public var origin: String {
        guard let u = URLComponents(string: cleanAddress) else { return "" }
        return "\(u.scheme ?? "")://\(u.host ?? ""):\(u.port ?? (u.scheme == "http" ? 80 : 443))".lowercased()
    }
    public var onThisMac: Bool { Disclosure.isLoopback(host: host) }

    /// Why it cannot be saved, in plain words; nil when it can.
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        let url = URLComponents(string: cleanAddress)
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), !host.isEmpty else {
            return "The address starts with https://, or http:// for this Mac."
        }
        if url.user != nil || url.password != nil || (url.percentEncodedHost ?? "").contains("@") {
            return "Leave the key out of the address. Paste it below."
        }
        if !KeyCheck.brainAllows(baseURL: cleanAddress) {
            return "http:// only works for this Mac: your screen would cross the network unencrypted. Use https://."
        }
        if url.query != nil || url.fragment != nil { return "The address cannot have ? or # in it." }
        if cleanAddress.hasSuffix(format.path) { return "Leave \(format.path) off the address. Freefall adds it." }
        if model.trimmingCharacters(in: .whitespaces).isEmpty { return "Say which model to use." }
        return nil
    }

    /// `serve` flags for the brain the app starts.
    public var serveArguments: [String] {
        var out = ["--endpoint-url", cleanAddress, "--endpoint-format", format.rawValue]
        if format == .chat, !effort.isEmpty { out += ["--reasoning-effort", effort] }
        if let maxTokens { out += ["--max-tokens", String(maxTokens)] }
        if let maxImages, maxImages > 0 { out += ["--max-images", String(maxImages)] }
        return out
    }

    // MARK: - Check (only when the user presses it)

    public enum Check: Equatable, Sendable {
        case checking
        /// It answered with these models; empty when it lists none.
        case answered([String])
        case refused
        case failed(String)

        public var message: String {
            switch self {
            case .checking: return "Checking…"
            case .answered(let models):
                return models.isEmpty ? "It answers, but lists no models. Type the model's name."
                    : "It answers, with \(models.count) model\(models.count == 1 ? "" : "s")."
            case .refused: return "It refused the key."
            case .failed(let why): return why
            }
        }
    }

    /// Asks the server for its list of models: no screen, no prompt, nothing
    /// billed. nil for an address the brain would refuse.
    public func modelsRequest(key: String?) -> URLRequest? {
        guard KeyCheck.brainAllows(baseURL: cleanAddress), let url = URL(string: cleanAddress + "/models") else { return nil }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        if format == .anthropic { r.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version") }
        if let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            switch format {
            case .chat, .responses: r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            case .anthropic: r.setValue(key, forHTTPHeaderField: "x-api-key")
            case .gemini: r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            }
        }
        return r
    }

    /// `{"data": [{"id": ...}]}` (OpenAI, Anthropic and most servers) or
    /// `{"models": [{"name": "models/..."}]}` (Gemini).
    public static func result(status: Int?, data: Data?) -> Check {
        guard let status else { return .failed("Nothing answers at that address.") }
        switch status {
        case 200..<300:
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let rows = (object?["data"] ?? object?["models"]) as? [[String: Any]] ?? []
            return .answered(rows.compactMap { ($0["id"] ?? $0["name"]) as? String }
                .map { $0.hasPrefix("models/") ? String($0.dropFirst(7)) : $0 })
        case 300..<400: return .failed("It sends requests to another address. Use that one.")
        case 401, 403: return .refused
        case 404: return .answered([])  // a server without a list of models
        default: return .failed("It answered with an error (HTTP \(status)).")
        }
    }
}
