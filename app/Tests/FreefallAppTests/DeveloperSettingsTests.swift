import AppKit
import Foundation
import SwiftUI
import Testing
@testable import FreefallApp
@testable import FreefallCore

@MainActor
func settingsState(_ suite: String, _ stored: [String: Any] = [:]) -> AppState {
    let d = UserDefaults(suiteName: "ai.freefall.app.\(suite)")!
    d.removePersistentDomain(forName: "ai.freefall.app.\(suite)")
    stored.forEach { d.set($1, forKey: $0) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("freefall-\(suite)-\(UUID().uuidString)")
    let s = AppState(store: d, telemetryFolder: folder)
    s.keyIsSaved = { _ in false }
    s.chatgptSignIn = .missing
    s.applyBrainSettings = {}
    return s
}

@MainActor @Suite(.serialized) struct DeveloperModeTests {
    @Test func offUntilTurnedOnAndOnlyInDeveloperMode() {
        let s = settingsState("developer-tests")
        #expect(!s.developerMode && !s.telemetryOn && s.eventLog == nil && !s.brainArguments.contains("--runs-dir"))
        s.developerMode = true
        #expect(!s.telemetryOn)  // a separate choice
        s.telemetryOn = true
        #expect(s.eventLog != nil && s.brainArguments.contains(s.telemetryFolder.path))
        s.developerMode = false
        #expect(!s.telemetryOn && s.eventLog == nil && !s.brainArguments.contains("--runs-dir"))
    }

    /// The log someone turned on before Developer mode existed keeps running.
    @Test func anEarlierDetailedLogKeepsRunning() {
        let s = settingsState("developer-tests", ["detailedLog": true])
        #expect(s.developerMode && s.telemetryOn)
        #expect(!settingsState("developer-tests", ["detailedLog": true, "developerMode": false]).telemetryOn)
    }

    /// The menu's telemetry is there only in Developer mode.
    @Test func theMenuShowsTelemetryOnlyInDeveloperMode() async throws {
        _ = NSApplication.shared
        func height(_ s: AppState) async throws -> CGFloat {
            s.status = .connected
            let host = PopoverView(state: s, maximumHeight: 2000).makeController()
            let window = NSWindow(contentViewController: host)
            defer { window.orderOut(nil) }
            var last = CGFloat(0)
            for _ in 0..<30 {  // SwiftUI measures the activity on a later pass
                host.view.layoutSubtreeIfNeeded()
                last = host.sizeThatFits(in: CGSize(width: 360, height: 2000)).height
                try await Task.sleep(for: .milliseconds(10))
            }
            return last
        }
        let s = settingsState("developer-tests")
        let plain = try await height(s)
        s.developerMode = true
        let developer = try await height(s)
        #expect(developer > plain + 20, "\(plain) \(developer)")
    }

    @Test func theRestingPillIsSmall() {
        #expect(HandsFreePanel.resting == 32)
        let s = settingsState("pill-tests")
        let host = NSHostingView(rootView: HandsFreePill(controller: s.handsFree, state: s).bar)
        #expect(host.fittingSize.width < 80 && host.fittingSize.height <= 34, "\(host.fittingSize)")
    }
}

@MainActor @Suite(.serialized) struct EndpointSettingsTests {
    func state() -> (AppState, () -> [String: String]) {
        let s = settingsState("endpoint-tests")
        var keys: [String: String] = [:]
        s.saveEndpointKey = { key, account in keys[account] = key.isEmpty ? nil : key; return true }
        s.forgetEndpointKey = { keys[$0] = nil }
        return (s, { keys })
    }
    let local = ModelEndpoint(id: "a", name: "LM Studio", address: "http://127.0.0.1:1234/v1", model: "m1")
    let cloud = ModelEndpoint(id: "b", name: "Cloud", format: .anthropic, address: "https://models.example.test/v1", model: "m2")

    @Test func theEndpointInUseRunsTheBrainWithItsOwnKey() {
        let (s, _) = state()
        #expect(s.saveEndpoint(local, key: nil) && s.saveEndpoint(cloud, key: "synthetic"))
        #expect(s.endpointInUse == nil && !s.brainArguments.contains("--endpoint-url"))  // saving does not switch
        s.useEndpoint(cloud)
        #expect(s.providerSpec == "custom:m2" && s.brainArguments.contains("https://models.example.test/v1"))
        #expect(s.keyAccountsForBrain.contains("ENDPOINT_KEY_b") && !s.keyAccountsForBrain.contains("ENDPOINT_KEY_a"))
        #expect(AppState(store: s.defaults).endpointInUse == cloud)  // and at the next launch
        s.provider = "OpenAI"
        #expect(!s.brainArguments.contains("--endpoint-url") && !s.keyAccountsForBrain.contains("ENDPOINT_KEY_b"))
    }

    @Test func aServerElsewhereAsksForConsentAgain() {
        let (s, _) = state()
        _ = s.saveEndpoint(local, key: nil)
        _ = s.saveEndpoint(cloud, key: nil)
        s.useEndpoint(local)
        s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
        #expect(s.disclosureAccepted)
        s.useEndpoint(cloud)
        #expect(!s.disclosureAccepted && s.disclosureText.contains("models.example.test"))
    }

    @Test func aKeyNeverFollowsTheEndpointToAnotherServer() {
        let (s, keys) = state()
        _ = s.saveEndpoint(cloud, key: "synthetic")
        var renamed = cloud
        renamed.name = "Renamed"
        _ = s.saveEndpoint(renamed, key: nil)
        #expect(keys() == ["ENDPOINT_KEY_b": "synthetic"])
        var moved = cloud
        moved.address = "https://other.example.test/v1"
        _ = s.saveEndpoint(moved, key: nil)
        #expect(keys().isEmpty)
    }

    @Test func removingForgetsTheKeyButNotTheOneInUse() {
        let (s, keys) = state()
        _ = s.saveEndpoint(cloud, key: "synthetic")
        s.useEndpoint(cloud)
        s.removeEndpoint(cloud)
        #expect(s.endpoints.count == 1 && keys().count == 1)
        s.provider = "OpenAI"
        s.removeEndpoint(cloud)
        #expect(s.endpoints.isEmpty && keys().isEmpty)
    }

    @Test func aModelTypedInSettingsStaysWithTheEndpoint() {
        let (s, _) = state()
        _ = s.saveEndpoint(local, key: nil)
        s.useEndpoint(local)
        s.model = "m9"
        s.modelTyped()
        #expect(s.endpoints[0].model == "m9")
    }
}
