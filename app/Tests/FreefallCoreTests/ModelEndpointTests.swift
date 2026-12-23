import Foundation
import Testing
@testable import FreefallCore

@Suite struct ModelEndpointTests {
    func endpoint(_ address: String, _ format: ModelEndpoint.Format = .chat, model: String = "m") -> ModelEndpoint {
        ModelEndpoint(id: "1", name: "Server", format: format, address: address, model: model)
    }

    @Test func onlyAnAddressTheBrainTakesCanBeSaved() {
        for good in ["http://127.0.0.1:1234/v1", "http://localhost:8000/v1/", "https://models.example.test/v1"] {
            #expect(endpoint(good).problem == nil, "\(good)")
        }
        for bad in ["", "https://", "models.example.test", "http://gpu-box.lan:8000/v1", "ftp://127.0.0.1", "https://me:pw@models.example.test",
                    "https://models.example.test/v1?key=x", "https://models.example.test/v1/chat/completions"] {
            #expect(endpoint(bad).problem != nil, "\(bad)")
        }
        #expect(endpoint("http://127.0.0.1:1/v1", model: " ").problem != nil)
        // A cloud preset is https, and a full one passes the same check.
        for p in ModelEndpoint.presets where !p.onThisMac {
            #expect(p.address.hasPrefix("https://"))
            if p.address != "https://" { #expect(p.problem == nil, "\(p.name)") }
        }
    }

    @Test func theBrainGetsTheAddressAndOptionsAndNeverAKey() {
        var e = endpoint(" https://models.example.test/v1/ ")
        e.effort = "low"
        e.maxTokens = 1000
        #expect(e.serveArguments == ["--endpoint-url", "https://models.example.test/v1", "--endpoint-format", "openai-chat",
                                     "--reasoning-effort", "low", "--max-tokens", "1000"])
        e.maxImages = 3
        #expect(Array(e.serveArguments.suffix(2)) == ["--max-images", "3"])
        #expect(ModelEndpoint.presets.first { $0.id == "groq" }?.serveArguments.suffix(2) == ["--max-images", "3"])
        e.format = .anthropic  // has no such field
        #expect(!e.serveArguments.contains("--reasoning-effort"))
        #expect(ModelEndpoint.brainKeys([e.keyAccount: "synthetic", "OPENAI_API_KEY": "other"])
            == ["FREEFALL_ENDPOINT_KEY": "synthetic", "OPENAI_API_KEY": "other"])
        let env = BrainLaunch.childEnvironment(base: ["FREEFALL_ENDPOINT_KEY": "shell", "FREEFALL_CUSTOM_BASE_URL": "https://x.test"], keys: [:])
        #expect(env["FREEFALL_ENDPOINT_KEY"] == nil && env["FREEFALL_CUSTOM_BASE_URL"] == nil)
    }

    @Test func aCheckSendsTheKeyTheWayTheFormatDoes() throws {
        let headers: [ModelEndpoint.Format: String] = [.chat: "Authorization", .responses: "Authorization", .anthropic: "x-api-key", .gemini: "x-goog-api-key"]
        for (format, header) in headers {
            let r = try #require(endpoint("https://models.example.test/v1", format).modelsRequest(key: "synthetic"))
            #expect(r.url?.absoluteString == "https://models.example.test/v1/models")
            #expect(r.value(forHTTPHeaderField: header)?.hasSuffix("synthetic") == true)
            #expect(endpoint("https://models.example.test/v1", format).modelsRequest(key: " ")?.value(forHTTPHeaderField: header) == nil)
        }
        #expect(endpoint("http://gpu-box.lan/v1").modelsRequest(key: "synthetic") == nil)
    }

    @Test func readsBothKindsOfModelList() {
        #expect(ModelEndpoint.result(status: 200, data: Data(#"{"data":[{"id":"a"},{"id":"b"}]}"#.utf8)) == .answered(["a", "b"]))
        #expect(ModelEndpoint.result(status: 200, data: Data(#"{"models":[{"name":"models/g"}]}"#.utf8)) == .answered(["g"]))
        #expect(ModelEndpoint.result(status: 200, data: Data("hello".utf8)) == .answered([]))
        #expect(ModelEndpoint.result(status: 401, data: nil) == .refused)
        #expect(ModelEndpoint.result(status: nil, data: nil) == .failed("Nothing answers at that address."))
        if case .failed = ModelEndpoint.result(status: 302, data: nil) {} else { Issue.record("a redirect is not an answer") }
    }

    @Test func aServerOffThisMacIsNamed() {
        func named(_ address: String?) -> [String] {
            Disclosure.recipients(provider: ModelEndpoint.providerName, model: "m", liveProvider: nil, openAIKey: false, localBaseURL: address,
                                  brainSpecs: ["custom:m"], baseURL: { _ in address })
        }
        #expect(named("https://models.example.test/v1") == ["the model server at models.example.test"])
        #expect(named("http://127.0.0.1:1234/v1") == [])
        #expect(named(nil) == ["a custom model server"])  // unknown is never "on this Mac"
        #expect(Disclosure.notesRecipient(provider: ModelEndpoint.providerName, model: "m", localBaseURL: "https://models.example.test/v1")
            == "the model server at models.example.test")
    }
}

@Test func geminiOffersItsFasterModels() {
    let gemini = ModelChoice.suggestions(provider: "Gemini").map(\.model)
    #expect(gemini.first == BrainLaunch.provider(named: "Gemini").defaultModel)
    #expect(gemini.contains("gemini-3.8-flash") && gemini.contains("gemini-3.5-flash-lite") && gemini.contains("gemini-helium"))
    #expect(ModelChoice.suggestions(provider: "OpenRouter").first?.model == BrainLaunch.provider(named: "OpenRouter").defaultModel)
    #expect(ModelChoice.suggestions(provider: "Demo").isEmpty)
}
