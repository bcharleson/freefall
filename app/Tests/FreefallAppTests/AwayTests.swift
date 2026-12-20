import AppKit
import Testing
@testable import FreefallApp

/// Locking, sleeping and display changes, with made-up notifications: no
/// real lock, microphone or display is touched.
@MainActor @Suite(.serialized) struct AwayTests {
    @Test func leavingAndReturningAreEachSaidOnce() {
        let workspace = NotificationCenter(), system = NotificationCenter()
        var said: [String] = []
        let w = AwayWatch(workspace: workspace, system: system, left: { said.append("left") }, back: { said.append("back") })
        // Closing the lid: lock and sleep, then wake before the unlock.
        system.post(name: .init("com.apple.screenIsLocked"), object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(said == ["left"] && w.away)  // awake, still locked
        system.post(name: .init("com.apple.screenIsUnlocked"), object: nil)
        #expect(said == ["left", "back"] && !w.away)
        system.post(name: .init("com.apple.screenIsUnlocked"), object: nil)
        #expect(said.count == 2)
    }

    @Test func handsFreeStopsAndComesBackButLiveDoesNot() {
        let s = settingsState("away-tests")
        var resumed = 0
        s.handsFree.resume = { resumed += 1 }
        s.handsFree.phase = .listening
        s.live = true
        s.handsFree.phase = .listening  // turning Live on turns hands-free off
        s.pendingText = ["open Notes"]
        s.userLeft()
        #expect(!s.handsFree.on && !s.live && s.pendingText.isEmpty)
        s.userReturned()
        #expect(resumed == 1 && !s.live)
        s.userReturned()
        #expect(resumed == 1)
    }

    @Test func handsFreeThatWasOffStaysOff() {
        let s = settingsState("away-tests")
        var resumed = 0
        s.handsFree.resume = { resumed += 1 }
        s.userLeft()
        s.userReturned()
        #expect(resumed == 0)
    }

    @Test func theBarFollowsTheDisplaysThatAreThere() {
        let main = NSRect(x: 0, y: 0, width: 1440, height: 875), second = NSRect(x: 1440, y: 0, width: 1920, height: 1055)
        let there = NSStringFromPoint(HandsFreePanel.saved(window: HandsFreePanel.window(centre: NSPoint(x: 2400, y: 500))))
        func centre(_ visible: [NSRect]) -> NSPoint {
            HandsFreePanel.centre(window: HandsFreePanel.origin(saved: there, visible: visible, main: main))
        }
        #expect(centre([main, second]) == NSPoint(x: 2400, y: 500))
        #expect(centre([main]) == NSPoint(x: 720, y: 875 - 12 - 16))  // unplugged: top centre of the one left
        #expect(centre([main, second]) == NSPoint(x: 2400, y: 500))  // and back again
    }
}
