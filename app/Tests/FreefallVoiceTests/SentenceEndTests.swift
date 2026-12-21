import Testing
@testable import FreefallVoice

@Suite struct SentenceEndTests {
    private let frame = 0.256

    private func after(_ text: String, quiet frames: Int, level: Float = 0) -> SentenceEnd {
        var end = SentenceEnd()
        end.heard(speech: 0.9, seconds: frame)
        end.read(text)
        for _ in 0..<frames { end.heard(speech: level, seconds: frame); end.read(text) }
        return end
    }

    @Test func aFinishedSentenceEndsAfterHalfASecond() {
        #expect(!after("Open Safari.", quiet: 1).ended)
        #expect(after("Open Safari.", quiet: 2).ended)
    }

    @Test(arguments: ["Open the", "Open the.", "Search for", "Write to Sam and.", "Wait..."])
    func anUnfinishedOneGetsLonger(_ text: String) {
        #expect(!after(text, quiet: 4).ended)
        #expect(after(text, quiet: 5).ended)
    }

    @Test func talkingAgainStartsThePauseOver() {
        var end = after("Open the", quiet: 4)
        end.heard(speech: 0.9, seconds: frame)
        #expect(end.quiet == 0 && !end.ended)
    }

    @Test func aRoomThatIsNeverQuietEndsWhenTheWordsStop() {
        #expect(!after("Open Safari.", quiet: 5, level: 0.8).ended)
        #expect(after("Open Safari.", quiet: 6, level: 0.8).ended)
        #expect(!after("", quiet: 20, level: 0.8).ended)  // music, no words
    }

    @Test func silenceIsNotASentence() {
        var end = SentenceEnd()
        for _ in 0..<20 { end.heard(speech: 0, seconds: frame) }
        #expect(!end.spoke && !end.ended)
    }
}
