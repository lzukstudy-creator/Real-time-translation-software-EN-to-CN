import Foundation

/// 把实时识别的词与第二遍精确识别的句子合成一份字幕：
/// 已经精确识别的时间段用精确结果，其余（还在说的、尚未处理完的）用实时结果。
struct TwoPassTranscript {
    private(set) var refined: [RefinedSegment] = []
    /// 实时词时间戳与音频的允许误差（秒）。
    static let tolerance = 0.15

    var isEmpty: Bool { refined.isEmpty }

    mutating func add(_ segment: RefinedSegment) {
        // 句子几乎总是按时间顺序完成，从末尾向前找插入位置。
        var index = refined.endIndex
        while index > 0, refined[index - 1].start > segment.start { index -= 1 }
        refined.insert(segment, at: index)
    }

    /// 线性合并（词和句子都按时间排序），两小时的课也只需一次遍历。
    func compose(streaming words: [WordStamp], fallback: String) -> String {
        guard !refined.isEmpty else { return fallback }
        var covered = Array(repeating: [String](), count: refined.count)
        var loose: [(time: Double, text: String)] = []
        var segment = 0
        for word in words {
            let center = (word.start + word.end) / 2
            while segment < refined.count, center > refined[segment].end + Self.tolerance { segment += 1 }
            if segment < refined.count, center >= refined[segment].start - Self.tolerance {
                covered[segment].append(word.text)
            } else {
                loose.append((word.start, word.text))
            }
        }
        var pieces: [String] = []
        pieces.reserveCapacity(loose.count + refined.count)
        var next = 0
        for (index, sentence) in refined.enumerated() {
            while next < loose.count, loose[next].time < sentence.start {
                pieces.append(loose[next].text); next += 1
            }
            if !sentence.text.isEmpty {
                pieces.append(sentence.text)
            } else if covered[index].count >= 3 {
                // 精确识别认为是噪声，但实时识别听到了较多词：保留实时结果。
                pieces.append(contentsOf: covered[index])
            }
        }
        while next < loose.count { pieces.append(loose[next].text); next += 1 }
        return pieces.joined(separator: " ")
    }
}

/// 一句已经定稿的字幕：显示之后不再修改、不再重新分段。
struct FinalCaption: Equatable, Sendable {
    let index: Int
    let text: String
    /// 音频时间轴上的起点（秒）。
    let start: Double
    /// 定稿时，这句话的起点距离当时的音频末尾有多久（秒），用来换算成真实时刻。
    let age: Double
}

/// 按时间顺序收集切好的音频段；前面的段都有结果后才依次定稿，所以字幕只会在末尾增加。
struct FinalCaptionQueue {
    private struct Slot { let start: Double; let end: Double; var text: String? }
    private var slots: [Int: Slot] = [:]
    private var nextSlot = 0
    private var nextToEmit = 0
    private(set) var captions: [FinalCaption] = []
    var text: String { captions.map(\.text).joined(separator: " ") }
    var hasPending: Bool { nextToEmit < nextSlot }

    mutating func open(start: Double, end: Double) -> Int {
        slots[nextSlot] = Slot(start: start, end: end, text: nil)
        nextSlot += 1
        return nextSlot - 1
    }

    /// 某一段有了最终文字；返回因此可以显示的新句子。
    mutating func resolve(_ id: Int, text: String, audioEnd: Double) -> [FinalCaption] {
        guard slots[id] != nil else { return [] }
        slots[id]?.text = text
        var added: [FinalCaption] = []
        while let slot = slots[nextToEmit], let text = slot.text {
            slots[nextToEmit] = nil
            nextToEmit += 1
            let sentences = Self.sentences(text)
            let total = max(1, sentences.reduce(0) { $0 + $1.count })
            var consumed = 0
            for sentence in sentences {
                let start = slot.start + (slot.end - slot.start) * Double(consumed) / Double(total)
                let caption = FinalCaption(index: captions.count, text: sentence, start: start,
                                           age: max(0, audioEnd - start))
                captions.append(caption)
                added.append(caption)
                consumed += sentence.count
            }
        }
        return added
    }

    /// 一段定稿文字按句末标点分句；太短的碎句并到相邻的句子里。
    static func sentences(_ text: String) -> [String] {
        var result: [[Substring]] = []
        var current: [Substring] = []
        for word in text.split(whereSeparator: \.isWhitespace) {
            current.append(word)
            if let last = word.last, ".?!".contains(last), current.count >= 4 {
                result.append(current)
                current = []
            }
        }
        if !current.isEmpty {
            if current.count < 4, !result.isEmpty { result[result.count - 1] += current } else { result.append(current) }
        }
        return result.map { $0.joined(separator: " ") }
    }

    /// 落在这一段里的实时识别文字（二次识别被跳过或没有结果时使用）。
    static func streaming(_ words: [WordStamp], from start: Double, to end: Double) -> (text: String, count: Int) {
        var picked: [String] = []
        for word in words.reversed() {
            let center = (word.start + word.end) / 2
            if center < start { break }
            if center < end { picked.append(word.text) }
        }
        return (picked.reversed().joined(separator: " "), picked.count)
    }
}
