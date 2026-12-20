import AppKit
import SwiftUI
import Testing
@testable import FreefallClient

/// What is drawn around the pointer with the companion off or the bar showing.
@MainActor @Suite struct QuietCompanionTests {
    func drawn(_ m: BuddyModel) throws -> Int {
        m.followPointer = false
        let tip = m.pose.tip
        let view = OverlayRootView(model: m, origin: CGPoint(x: tip.x - 300, y: tip.y - 150), size: CGSize(width: 600, height: 300))
        // With nothing at all to draw, ImageRenderer can hand back an earlier
        // picture's surface uncleared: a trace of a background (not counted
        // below) makes it draw every time.
        let image = try #require(ImageRenderer(content: view.background(Color.black.opacity(0.02))).cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        var n = 0
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { n += 1 } }
        return n
    }

    @Test func offDrawsNothingButAConfirmation() throws {
        let m = BuddyModel()
        m.visible = false
        m.set(state: .working, text: "Working")
        m.say("Opened Safari")
        #expect(try drawn(m) == 0)
        m.requestConfirm(id: "c", summary: "Press Send", countdown: 10)
        #expect(try drawn(m) > 1000)
    }

    @Test func smallIsSmallerAndTheBarTakesTheLabel() throws {
        let m = BuddyModel()
        let regular = try drawn(m)
        m.scale = Theme.Buddy.Presence.small.scale
        let small = try drawn(m)
        #expect(small > 0 && Double(small) < Double(regular) * 0.5, "\(small) of \(regular)")
        m.set(state: .working, text: "Working")
        let labelled = try drawn(m)
        m.showsLabel = false
        #expect(try drawn(m) < labelled / 2)
    }
}
