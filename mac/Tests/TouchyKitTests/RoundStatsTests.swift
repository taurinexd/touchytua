import Foundation
import Testing
@testable import TouchyKit
@testable import TouchyProtocol

@Suite struct RoundStatsTests {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/round.jsonl").path

    @Test func sumsOutputTokensSinceRoundStart() {
        let since = ISO8601DateFormatter().date(from: "2026-11-06T10:05:00Z")!
        #expect(RoundStats.outputTokens(transcriptPath: fixture, since: since) == 1700)
    }

    @Test func missingFileReturnsNil() {
        #expect(RoundStats.outputTokens(transcriptPath: "/nonexistent/x.jsonl", since: .distantPast) == nil)
    }

    private func line(_ type: String, _ stamp: String, tokens: Int = 0, pad: Int = 0) -> String {
        #"{"type":"\#(type)","timestamp":"\#(stamp)","message":{"role":"x","content":"\#(String(repeating: "p", count: pad))","usage":{"output_tokens":\#(tokens)}}}"#
    }

    private func write(_ lines: [String]) -> String {
        let path = NSTemporaryDirectory() + "tt-round-" + UUID().uuidString + ".jsonl"
        try! Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    /// Claude Code writes one line per content block, and each repeats the
    /// usage of the whole message.
    @Test func aMessageWrittenAsSeveralLinesCountsOnce() {
        func block(_ kind: String) -> String {
            #"{"type":"assistant","timestamp":"2026-11-11T16:19:40.000Z","message":{"id":"msg_1","content":[{"type":"\#(kind)"}],"usage":{"output_tokens":872}}}"#
        }
        let next = #"{"type":"assistant","timestamp":"2026-11-11T16:19:50.000Z","message":{"id":"msg_2","content":[],"usage":{"output_tokens":30}}}"#
        let path = write([block("thinking"), block("text"), next])
        #expect(RoundStats.outputTokens(transcriptPath: path, since: .distantPast) == 902)
    }

    /// Transcripts reach hundreds of MB: only the end of the file is read,
    /// growing the window until it reaches a line older than the round.
    @Test func windowGrowsUntilItCoversTheRound() {
        let since = ISO8601DateFormatter().date(from: "2026-11-06T10:05:00Z")!
        let path = write([
            line("assistant", "2026-11-06T09:00:00.000Z", tokens: 9000, pad: 4000),
            line("assistant", "2026-11-06T10:05:01.000Z", tokens: 100, pad: 3000),
            line("assistant", "2026-11-06T10:05:02.000Z", tokens: 20, pad: 3000),
            line("assistant", "2026-11-06T10:05:03.000Z", tokens: 3, pad: 10),
        ])
        var reads = 0
        #expect(RoundStats.outputTokens(transcriptPath: path, since: since, window: 256) { reads = $0 } == 123)
        #expect(reads > 1)
    }

    @Test func stopsAtTheFirstLineOlderThanTheRound() {
        let since = ISO8601DateFormatter().date(from: "2026-11-06T10:05:00Z")!
        var lines = (0..<200).map { _ in line("assistant", "2026-11-06T09:00:00.000Z", tokens: 9000, pad: 2000) }
        lines.append(line("assistant", "2026-11-06T10:05:03.000Z", tokens: 7))
        var reads = 0
        #expect(RoundStats.outputTokens(transcriptPath: write(lines), since: since, window: 8192) { reads = $0 } == 7)
        #expect(reads == 1)
    }
}

@Suite struct RoundTokenCounterTests {
    private let since = ISO8601DateFormatter().date(from: "2026-11-06T10:05:00Z")!

    private func line(_ stamp: String, tokens: Int, id: String? = nil, pad: Int = 0) -> String {
        let idPart = id.map { #""id":"\#($0)","# } ?? ""
        return #"{"type":"assistant","timestamp":"\#(stamp)","message":{\#(idPart)"content":"\#(String(repeating: "p", count: pad))","usage":{"output_tokens":\#(tokens)}}}"# + "\n"
    }

    private func file(_ text: String) -> String {
        let path = NSTemporaryDirectory() + "tt-counter-" + UUID().uuidString + ".jsonl"
        try! Data(text.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func append(_ text: String, to path: String) {
        let handle = FileHandle(forWritingAtPath: path)!
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    }

    @Test func aLaterCountReadsOnlyWhatWasAppended() {
        let path = file(line("2026-11-06T09:00:00.000Z", tokens: 9000, pad: 5000)
            + line("2026-11-06T10:05:01.000Z", tokens: 100, id: "a"))
        var counter = RoundTokenCounter()
        #expect(counter.count(transcriptPath: path, since: since) == 100)
        let added = line("2026-11-06T10:06:00.000Z", tokens: 20, id: "b")
        append(added, to: path)
        var read = 0
        #expect(counter.count(transcriptPath: path, since: since) { read = $0 } == 120)
        #expect(read == added.utf8.count)
    }

    @Test func aMessageGrowingAcrossReadsCountsOnce() {
        let path = file(line("2026-11-06T10:05:01.000Z", tokens: 10, id: "a"))
        var counter = RoundTokenCounter()
        _ = counter.count(transcriptPath: path, since: since)
        append(line("2026-11-06T10:05:02.000Z", tokens: 40, id: "a"), to: path)
        #expect(counter.count(transcriptPath: path, since: since) == 40)
    }

    @Test func aLineWrittenInTwoPartsIsCountedWhenWhole() {
        let path = file(line("2026-11-06T10:05:01.000Z", tokens: 5, id: "a"))
        var counter = RoundTokenCounter()
        _ = counter.count(transcriptPath: path, since: since)
        let next = line("2026-11-06T10:05:02.000Z", tokens: 7, id: "b")
        let cut = next.index(next.startIndex, offsetBy: 30)
        append(String(next[..<cut]), to: path)
        #expect(counter.count(transcriptPath: path, since: since) == 5)
        append(String(next[cut...]), to: path)
        #expect(counter.count(transcriptPath: path, since: since) == 12)
    }

    @Test func aNewRoundStartsOver() {
        let path = file(line("2026-11-06T10:05:01.000Z", tokens: 5, id: "a")
            + line("2026-11-06T11:00:01.000Z", tokens: 9, id: "b"))
        var counter = RoundTokenCounter()
        #expect(counter.count(transcriptPath: path, since: since) == 14)
        let later = ISO8601DateFormatter().date(from: "2026-11-06T11:00:00Z")!
        #expect(counter.count(transcriptPath: path, since: later) == 9)
    }

    /// A round that lasts days spans hundreds of MB: going back stops at
    /// `cap`, and the count covers what that reaches.
    @Test func goingBackIsCapped() {
        var text = ""
        for i in 0..<50 { text += line("2026-11-06T10:05:\(String(format: "%02d", i)).000Z", tokens: 1, id: "m\(i)", pad: 1000) }
        let path = file(text)
        var counter = RoundTokenCounter(cap: 4096)
        var read = 0
        let total = counter.count(transcriptPath: path, since: since) { read = $0 }
        #expect(read <= 4096)
        #expect(total ?? 0 > 0 && total ?? 0 < 50)
    }

    @Test func aMissingFileIsNil() {
        var counter = RoundTokenCounter()
        #expect(counter.count(transcriptPath: "/nonexistent/x.jsonl", since: since) == nil)
    }
}
