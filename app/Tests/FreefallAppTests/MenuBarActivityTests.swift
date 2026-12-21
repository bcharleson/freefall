import Foundation
import FreefallClient
import Testing
@testable import FreefallApp

@Test func connectedRestingLabelWithClosedMicShowsIdleTemplate() {
    let activity = MenuBarActivity(label: BuddyState(label: "Listening"), microphoneOpen: false)
    #expect(activity.displayLabel == .idle)
    #expect(!activity.isActive)
    #expect(StatusIcon.image(running: activity.isActive).isTemplate)
}

@Test(arguments: [BuddyState.idle, .listening])
func openMicShowsListeningEvenBeforeBrainUpdatesLabel(label: BuddyState) {
    let activity = MenuBarActivity(label: label, microphoneOpen: true)
    #expect(activity.displayLabel == .listening)
    #expect(activity.isActive)
}

@Test(arguments: [BuddyState.thinking, .working, .waiting])
func tasksKeepTheirStatusWithTheMicClosed(label: BuddyState) {
    let activity = MenuBarActivity(label: label, microphoneOpen: false)
    #expect(activity.displayLabel == label)
    #expect(activity.isActive)
}

@Test func pausedTaskKeepsItsLabelAndReflectsWhetherTheMicIsOpen() {
    let closed = MenuBarActivity(label: .paused, microphoneOpen: false)
    let open = MenuBarActivity(label: .paused, microphoneOpen: true)
    #expect(closed.displayLabel == .paused)
    #expect(!closed.isActive)
    #expect(open.isActive)
}

@Test func handsFreeListeningShowsAsListening() {
    #expect(MenuBarActivity(label: .idle, microphoneOpen: false, handsFree: true).displayLabel == .listening)
    #expect(MenuBarActivity(label: .working, microphoneOpen: false, handsFree: true).displayLabel == .working)
}

@MainActor @Test func aStopIsReadyNotPaused() {
    let s = AppState(store: UserDefaults(suiteName: "menu-\(UUID())")!)
    s.status = .connected
    s.label = .paused  // what the brain says after Stop
    #expect(s.menuBarActivity.displayLabel == .idle)
    s.resumable = true  // the user paused a task
    #expect(s.menuBarActivity.displayLabel == .paused)
}
