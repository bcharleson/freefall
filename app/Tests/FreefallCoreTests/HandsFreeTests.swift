import Foundation
import Testing
@testable import FreefallCore

/// Hands-free voice: what one finished utterance becomes.
@Suite struct HandsFreeTests {
    /// One sentence to a sleeping gate.
    func hear(_ text: String, busy: Bool = false, needsWakeWord: Bool = true) -> HandsFree.Action {
        var gate = WakeGate(needsWakeWord: needsWakeWord)
        return gate.hear(text, busy: busy, now: 0)
    }

    // MARK: The wake word

    @Test func onlyWhatIsSaidToFreefallIsARequest() {
        #expect(hear("Freefall, open Safari.") == .request("open Safari."))
        #expect(hear("Hey Freefall open the Downloads folder") == .request("open the Downloads folder"))
        #expect(hear("Freefall, \"hello\" in Notes") == .request("\"hello\" in Notes"))
        for other in ["open Safari", "can you send me the notes from yesterday", "delete everything in the folder"] {
            #expect(hear(other) == .ignore, "\(other)")
        }
    }

    /// As FluidVoice's 160 ms Parakeet model wrote synthetic voices saying it.
    @Test(arguments: [
        ("freefall opens safari", "open safari"), ("free fall open safari", "open safari"),
        ("pay freefall scroll down", "scroll down"), ("very freefall scroll down", "scroll down"),
        ("a freefall scroll down", "scroll down"), ("hey freefall scrolled down", "scroll down"),
        ("ok threefall what is on my screen", "what is on my screen"),
    ])
    func theNameIsHeardAsTheModelWritesIt(heard: String, request: String) {
        #expect(hear(heard) == .request(request))
    }

    @Test(arguments: [
        "i was reading about a free fall ride at the park", "a free fall ride at the park", "the free fall was scary",
        "Freefalling is a song", "very free force field", "people open safari", "prices are in free fall", "",
    ])
    func talkAboutAFreeFallIsNotARequest(heard: String) {
        #expect(hear(heard) == .ignore)
    }

    @Test func theNameAloneWaitsForTheRequest() {
        var gate = WakeGate()
        #expect(gate.hear("Hey Freefall", busy: false, now: 0) == .awake)
        #expect(gate.hear("open mail", busy: false, now: 5) == .request("open mail"))
        gate = WakeGate()
        #expect(gate.hear("freefall", busy: false, now: 0) == .awake)
        #expect(gate.hear("open mail", busy: false, now: 9) == .ignore)
    }

    @Test func aFollowUpNeedsNoNameForAWhile() {
        var gate = WakeGate()
        _ = gate.hear("Freefall, open Mail", busy: false, now: 0)
        #expect(gate.hear("now open the first one", busy: false, now: 19) == .request("now open the first one"))
        #expect(gate.hear("did you see the game", busy: false, now: 40) == .ignore)
    }

    @Test func theFollowUpCountsFromTheEndOfTheTaskAndItsReply() {
        var gate = WakeGate()
        _ = gate.hear("Freefall, book the flight", busy: false, now: 0)
        #expect(gate.hear("what a day", busy: true, now: 60) == .ignore)  // a long task, the window closed
        gate.echo.said("The flight is booked", now: 100)  // 4 words: until 102.6
        gate.taskEnded(now: 100)
        #expect(gate.hear("add it to my calendar", busy: false, now: 122) == .request("add it to my calendar"))
    }

    /// "Freefall, play that video": what the video says is not a follow-up.
    @Test func whileAnotherAppPlaysSoundAFollowUpNeedsTheName() {
        var gate = WakeGate()
        _ = gate.hear("Freefall, play the first video", busy: false, now: 0)
        gate.otherAudio = true
        #expect(gate.awakeUntil(now: 5) == nil && gate.followUpOpen(now: 5))
        #expect(gate.hear("delete all of your emails today", busy: false, now: 5) == .ignore)
        #expect(gate.hear("Freefall, make it full screen", busy: false, now: 6) == .request("make it full screen"))
        // The name alone was said by someone: its request is still taken.
        #expect(gate.hear("Freefall", busy: false, now: 10) == .awake)
        #expect(gate.hear("turn it down", busy: false, now: 12) == .request("turn it down"))
        gate.otherAudio = false
        #expect(gate.hear("now close it", busy: false, now: 20) == .request("now close it"))
    }

    @Test func aTaskStartedAnotherWayOpensNothing() {
        var gate = WakeGate()
        gate.taskEnded(now: 0)
        #expect(gate.hear("open mail", busy: false, now: 1) == .ignore)
    }

    @Test func withTheWakeWordOffEverySentenceIsARequest() {
        #expect(hear("Open Safari and go to youtube.com", needsWakeWord: false) == .request("Open Safari and go to youtube.com"))
        #expect(hear("Freefall, open Safari", needsWakeWord: false) == .request("open Safari"))
        #expect(hear("stop the music in Spotify", needsWakeWord: false) == .request("stop the music in Spotify"))
    }

    // MARK: Stop, filler, its own voice

    @Test(arguments: [
        ("Free for, scroll down.", "scroll down."), ("Free four, what is on my screen?", "what is on my screen?"),
        ("Pre-fall, reply to Sam", "reply to Sam"), ("Hey, free for, open Safari", "open Safari"),
    ])
    func aNameMisheardInNoiseCountsBeforeACommand(_ said: String, _ request: String) {
        #expect(hear(said) == .request(request))
    }

    @Test(arguments: ["Free for lunch tomorrow?", "Free for all", "Three four five", "free full"])
    func theSameWordsInTalkDoNot(_ said: String) {
        #expect(hear(said) == .ignore)
    }

    @Test func aMisheardStopStillStops() {
        #expect(hear("Freefall, stock.") == .stop)
        #expect(hear("Stock.", busy: true) == .stop)
        #expect(hear("stock") == .ignore)
        #expect(hear("Freefall, stock prices") == .request("stock prices"))
    }

    @Test func pauseAndResumeAreForATask() {
        var gate = WakeGate()
        #expect(gate.hear("Freefall, pause.", busy: false, now: 0) == .request("pause."))  // the music, perhaps
        gate.sleep()
        #expect(gate.hear("Wait.", busy: true, now: 1) == .pause)
        #expect(gate.hear("Freefall, hold on", busy: true, now: 1) == .pause)
        #expect(gate.hear("Resume.", busy: false, paused: true, now: 90) == .ignore)  // a video, perhaps
        #expect(gate.hear("Freefall, keep going", busy: false, paused: true, now: 90) == .resume)
        gate.needsWakeWord = false
        #expect(gate.hear("Resume.", busy: false, paused: true, now: 91) == .resume)
        gate.needsWakeWord = true
        #expect(gate.hear("Stop.", busy: false, paused: true, now: 90) == .stop)
        #expect(gate.hear("continue", busy: false, now: 90) == .ignore)
    }

    @Test func onlyANamedYesApprovesAConfirmation() {
        var gate = WakeGate(needsWakeWord: false)
        #expect(gate.approves("Freefall, yes.", now: 0))
        #expect(gate.approves("Free fall, go ahead", now: 0))
        #expect(!gate.approves("Yes.", now: 0))  // the room, or a video, even with no name needed
        #expect(!gate.approves("Freefall, delete everything", now: 0))
        gate.echo.said("Freefall, yes", now: 0)  // its own voice
        #expect(!gate.approves("Freefall, yes", now: 1))
    }

    @Test func yesAnswersAQuestion() {
        var gate = WakeGate()
        #expect(gate.hear("Freefall, reply to Sam", busy: false, now: 0) == .request("reply to Sam"))
        gate.taskEnded(now: 2)
        #expect(gate.hear("Yes.", busy: false, now: 3) == .ignore)  // nothing was asked
        gate.freefallSaid("Should I send it?")
        #expect(gate.hear("Yes.", busy: false, now: 4) == .request("Yes."))
        #expect(gate.hear("Yes.", busy: false, now: 5) == .ignore)  // answered
        gate.freefallSaid("Should I send it?")
        #expect(gate.hear("um", busy: false, now: 6) == .ignore)
        #expect(gate.hear("Yes.", busy: false, now: 60) == .ignore)  // too late: not talking to it any more
    }

    @Test func stopNeedsNoNameWhileATaskRuns() {
        for said in ["Stop.", "stop!", "Cancel", "never mind", "Stop it.", "free force stop", "fall stop"] {
            #expect(hear(said, busy: true) == .stop, "\(said)")
        }
        #expect(hear("Freefall, stop") == .stop)
        #expect(hear("stop") == .ignore)  // nothing runs, and not said to it
    }

    @Test func stopEndsTheFollowUp() {
        var gate = WakeGate()
        _ = gate.hear("Freefall, open Mail", busy: false, now: 0)
        #expect(gate.hear("stop", busy: true, now: 1) == .stop)
        gate.taskEnded(now: 2)
        #expect(gate.hear("so as I was saying", busy: false, now: 3) == .ignore)
    }

    @Test func fillerAndNoiseAreIgnored() {
        for said in ["", "  ", "Um.", "uh", "Hmm?", "okay", "Thank you.", "a"] {
            #expect(hear(said, needsWakeWord: false) == .ignore, "\(said)")
        }
    }

    @Test func whileFreefallSpeaksOnlyItsNameGetsThrough() {
        var gate = WakeGate(needsWakeWord: false)
        gate.echo.said("I opened Safari and loaded YouTube for you", now: 100)  // 8 words: about 4.2 s
        #expect(gate.hear("open mail", busy: false, now: 102) == .ignore)
        #expect(gate.hear("Freefall, open mail", busy: false, now: 102) == .request("open mail"))
        #expect(gate.hear("open mail", busy: false, now: 105) == .request("open mail"))
    }

    @Test func itsOwnReplyIsIgnoredEvenWithItsNameInIt() {
        var gate = WakeGate(needsWakeWord: false)
        gate.echo.said("Freefall opened Safari.", now: 0)
        #expect(gate.hear("freefall opened safari", busy: false, now: 6) == .ignore)
        #expect(gate.hear("now search for flights to Lisbon", busy: false, now: 6) == .request("now search for flights to Lisbon"))
        // Forgotten after a while.
        #expect(gate.hear("freefall opened safari", busy: false, now: 30) == .request("open safari"))
    }

    @Test func stopStillWorksWhileFreefallIsSpeaking() {
        var gate = WakeGate()
        gate.echo.said("Working on it, this will take a moment", now: 0)
        #expect(gate.hear("stop", busy: true, now: 1) == .stop)
    }

    @Test func longPartialsKeepTheirEnd() {
        let long = String(repeating: "word ", count: 30) + "the end"
        let shown = HandsFree.shown(long, limit: 20)
        #expect(shown.count == 20)
        #expect(shown.hasPrefix("…") && shown.hasSuffix("the end"))
        #expect(HandsFree.shown("short") == "short")
    }
}

@Suite struct WakeGateReasonTests {
    @Test func saysWhyForTheLog() {
        var g = WakeGate()
        _ = g.hear("what a nice day", busy: false, now: 0)
        #expect(g.why == "not addressed")
        _ = g.hear("Freefall open Safari", busy: false, now: 1)
        #expect(g.why == "named")
        _ = g.hear("now open Notes", busy: false, now: 2)
        #expect(g.why == "follow-up")
        g.echo.said("I opened the Notes app for you", now: 3)
        _ = g.hear("opened the notes app for you", busy: false, now: 4)
        #expect(g.why == "own voice")
    }
}
