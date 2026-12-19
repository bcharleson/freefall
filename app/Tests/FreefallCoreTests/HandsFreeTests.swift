import Foundation
import Testing
@testable import FreefallCore

/// Hands-free voice: what one finished utterance becomes.
@Suite struct HandsFreeTests {
    @Test func aSentenceIsARequestAsSaid() {
        #expect(HandsFree.classify("Open Safari and go to youtube.com") == .request("Open Safari and go to youtube.com"))
    }

    @Test func theWakeWordIsDroppedFromTheRequest() {
        #expect(HandsFree.classify("Freefall, open Safari.") == .request("open Safari."))
        #expect(HandsFree.classify("Hey Freefall open the Downloads folder") == .request("open the Downloads folder"))
        // Only the whole word.
        #expect(HandsFree.classify("Freefalling is a song") == .request("Freefalling is a song"))
    }

    @Test func stopWordsStopWhateverTheirPunctuation() {
        for said in ["Stop.", "stop!", "Cancel", "Freefall, stop", "never mind", "Stop it."] {
            #expect(HandsFree.classify(said) == .stop, "\(said)")
        }
        // "stop" inside a request is a request.
        #expect(HandsFree.classify("stop the music in Spotify") == .request("stop the music in Spotify"))
    }

    @Test func fillerAndNoiseAreIgnored() {
        for said in ["", "  ", "Um.", "uh", "Hmm?", "okay", "Thank you.", "a", "Freefall"] {
            #expect(HandsFree.classify(said) == .ignore, "\(said)")
        }
    }

    @Test func nothingIsSentWhileFreefallIsSpeaking() {
        var echo = EchoGuard()
        echo.said("I opened Safari and loaded YouTube for you", now: 100)  // 8 words: about 4.2 s
        #expect(echo.speaking(now: 102))
        #expect(HandsFree.classify("open mail", echo: echo, now: 102) == .ignore)
        #expect(!echo.speaking(now: 105))
        #expect(HandsFree.classify("open mail", echo: echo, now: 105) == .request("open mail"))
    }

    @Test func itsOwnReplyHeardLaterIsIgnoredButNewWordsAreNot() {
        var echo = EchoGuard()
        echo.said("Done. I opened Safari.", now: 0)
        #expect(HandsFree.classify("I opened Safari", echo: echo, now: 6) == .ignore)
        #expect(HandsFree.classify("now search for flights to Lisbon", echo: echo, now: 6) == .request("now search for flights to Lisbon"))
        // Forgotten after a while.
        #expect(HandsFree.classify("I opened Safari", echo: echo, now: 30) == .request("I opened Safari"))
    }

    @Test func stopStillWorksWhileFreefallIsSpeaking() {
        var echo = EchoGuard()
        echo.said("Working on it, this will take a moment", now: 0)
        #expect(HandsFree.classify("stop", echo: echo, now: 1) == .stop)
    }

    @Test func longPartialsKeepTheirEnd() {
        let long = String(repeating: "word ", count: 30) + "the end"
        let shown = HandsFree.shown(long, limit: 20)
        #expect(shown.count == 20)
        #expect(shown.hasPrefix("…") && shown.hasSuffix("the end"))
        #expect(HandsFree.shown("short") == "short")
    }
}
