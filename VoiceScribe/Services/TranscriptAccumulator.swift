import Foundation

// MARK: - Transcript Accumulator

/// The transcript of one live stream (Deepgram, or Ekko through `EkkoTranscript`). Final results are
/// consecutive segments, each covering only newly finalized audio, so they are appended. An interim
/// result covers the audio since the last final one and is replaced by the next result.
struct TranscriptAccumulator {
    private(set) var committed = ""
    private(set) var interim = ""

    /// The finished segments followed by the one still being recognized.
    var text: String { Self.join(committed, interim) }

    /// UTF-16 length of the interim tail of `text`, joining space included: the part the editor dims.
    var interimLength: Int { text.utf16.count - committed.utf16.count }

    mutating func apply(_ segment: String, isFinal: Bool) {
        let segment = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            committed = Self.join(committed, segment)
            interim = ""
        } else {
            interim = segment
        }
    }

    /// Makes the interim final. When finalize ends on a timer, the final result for the last
    /// words never came, and those words must not be lost.
    mutating func promoteInterim() {
        apply(interim, isFinal: true)
    }

    /// Joins with a space, except between two CJK characters: Chinese runs words together.
    nonisolated static func join(_ head: String, _ tail: String) -> String {
        guard let last = head.unicodeScalars.last, let first = tail.unicodeScalars.first else {
            return head + tail
        }
        return isCJK(last) && isCJK(first) ? head + tail : head + " " + tail
    }

    nonisolated static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F,                      // CJK punctuation (。、「」)
             0x3040...0x30FF,                      // Hiragana, Katakana
             0x3400...0x4DBF, 0x4E00...0x9FFF,     // Han
             0xF900...0xFAFF, 0x20000...0x2FA1F,   // Han compatibility, extensions
             0xFF00...0xFFEF:                      // Full-width forms (，！？)
            return true
        default:
            return false
        }
    }
}
