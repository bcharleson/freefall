import AppKit
import Testing
@testable import FreefallApp

@Suite struct HandsFreePanelTests {
    /// The bar stays where an earlier version left it, and moving it round-trips.
    @Test func savedPlaceKeepsTheCapsuleWhereItWas() {
        let old = NSPoint(x: 724, y: 460)
        let window = HandsFreePanel.window(saved: old)
        #expect(window.x + HandsFreePanel.margin.left == old.x + 4 && window.y + HandsFreePanel.margin.bottom == old.y + 6)
        #expect(HandsFreePanel.saved(window: window) == old)
    }

    @Test func aLongReplyStaysLongerButNotForever() {
        #expect(HandsFreeController.replyTime("Yes.") < HandsFreeController.replyTime("Yes, I can hear you just fine."))
        #expect(HandsFreeController.replyTime(String(repeating: "word ", count: 200)) == 16)
    }
}

@MainActor @Suite struct BuddyPresenceTests {
    func app(_ stored: [String: Any]) -> AppState {
        let name = "ai.freefall.app.buddy-tests"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        stored.forEach { d.set($1, forKey: $0) }
        return AppState(store: d)
    }

    @Test func smallUnlessTheUserHadItOffOrPickedASize() {
        #expect(app([:]).buddy == .small)
        #expect(app(["showBuddy": false]).buddy == .off)
        #expect(app(["showBuddy": false, "buddy": "regular"]).buddy == .regular)
    }

    @Test func turningItOffHidesTheCompanionAndTheLogStaysOff() {
        let s = app([:])
        s.buddy = .off
        #expect(!s.overlay.model.visible)
        s.buddy = .regular
        #expect(s.overlay.model.visible && s.overlay.model.scale == 1)
        #expect(!s.detailedLog && !s.brainArguments.contains("--runs-dir"))
    }
}
