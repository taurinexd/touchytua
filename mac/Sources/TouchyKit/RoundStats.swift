import Foundation

/// Per-round numbers for the "This Round" detail, read from the transcript.
public enum RoundStats {
    /// Output tokens of the assistant messages written at or after `since`.
    /// Nil when the transcript cannot be read.
    ///
    /// Transcripts reach hundreds of MB, so only the end of the file is
    /// read: `window` bytes first, four times more each time the window
    /// still starts inside the round. `onRead` reports how many reads it took.
    public static func outputTokens(
        transcriptPath: String, since: Date, window: Int = 1 << 20, onRead: (Int) -> Void = { _ in }
    ) -> Int? {
        guard let handle = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()).map(Int.init) ?? 0
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var window = max(window, 1), reads = 0
        while true {
            let start = max(size - window, 0)
            try? handle.seek(toOffset: UInt64(start))
            var data = ((try? handle.read(upToCount: size - start)) ?? nil) ?? Data()
            reads += 1
            if start > 0 {
                // The window opens mid-line: drop that truncated line.
                data = data.firstIndex(of: 0x0A).map { data.suffix(from: $0 + 1) } ?? Data()
            }
            // One line per content block, each repeating its message's usage:
            // a message counts once, whatever number of lines it takes.
            var total = 0, byMessage: [String: Int] = [:], reachedBeforeRound = false
            for line in data.split(separator: 0x0A) {
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let stamp = object["timestamp"] as? String, let date = iso.date(from: stamp) else { continue }
                guard date >= since else { reachedBeforeRound = true; continue }
                guard object["type"] as? String == "assistant",
                      let message = object["message"] as? [String: Any],
                      let usage = message["usage"] as? [String: Any],
                      let tokens = usage["output_tokens"] as? Int else { continue }
                if let id = message["id"] as? String {
                    byMessage[id] = tokens
                } else {
                    total += tokens
                }
            }
            if reachedBeforeRound || start == 0 {
                onRead(reads)
                return total + byMessage.values.reduce(0, +)
            }
            window = window > size / 4 ? size : window * 4
        }
    }
}

/// Output tokens of one session's current round, kept up to date by reading
/// only what the transcript gained since the last count. The first count of
/// a round goes back at most `cap` bytes: a round that lasts days spans
/// hundreds of MB, and the count then covers its latest part.
public struct RoundTokenCounter: Sendable {
    let cap: Int
    private var path: String?
    private var since: Date?
    /// Where the next read starts: just past the last whole line counted.
    private var offset = 0
    private var byMessage: [String: Int] = [:]
    private var loose = 0

    public init(cap: Int = 8 << 20) { self.cap = cap }

    /// `onRead` reports how many bytes this count read.
    public mutating func count(
        transcriptPath: String, since: Date, onRead: (Int) -> Void = { _ in }
    ) -> Int? {
        guard let handle = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()).map(Int.init) ?? 0
        if transcriptPath != path || since != self.since || size < offset {
            path = transcriptPath
            self.since = since
            byMessage = [:]
            loose = 0
            offset = max(size - cap, 0)
            if offset > 0 {
                // Starting mid-line: begin at the next whole one.
                try? handle.seek(toOffset: UInt64(offset))
                let probe = ((try? handle.read(upToCount: min(64 << 10, size - offset))) ?? nil) ?? Data()
                offset += probe.firstIndex(of: 0x0A).map { $0 - probe.startIndex + 1 } ?? probe.count
            }
        }
        try? handle.seek(toOffset: UInt64(offset))
        let data = ((try? handle.read(upToCount: size - offset)) ?? nil) ?? Data()
        onRead(data.count)
        // Only whole lines: a line still being written is read next time.
        guard let last = data.lastIndex(of: 0x0A) else { return total }
        let whole = data[data.startIndex...last]
        offset += whole.count
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in whole.split(separator: 0x0A) {
            // Cheap test first: most lines are not the assistant's.
            guard line.count > 20, line.range(of: Data(#""type":"assistant""#.utf8)) != nil,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["type"] as? String == "assistant",
                  let stamp = object["timestamp"] as? String, let date = iso.date(from: stamp), date >= since,
                  let message = object["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let tokens = usage["output_tokens"] as? Int else { continue }
            if let id = message["id"] as? String { byMessage[id] = tokens } else { loose += tokens }
        }
        return total
    }

    private var total: Int { loose + byMessage.values.reduce(0, +) }
}
