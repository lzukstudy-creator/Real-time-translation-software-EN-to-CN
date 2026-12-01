import Foundation

/// 一行字幕的当前内容。
struct LiveLine: Equatable, Sendable {
    let text: String
    /// 音频时间轴上的起点（秒）。
    let start: Double
    /// 已经说完：不会再变长，分行位置也不会再变。
    let closed: Bool
}

/// 实时字幕：词一识别出来就显示；分行只发生在“还没显示过”的位置，所以已经显示的文字不会被重新分段。
/// 第二遍识别只在原来的行里替换认错的词，不改变行数。
struct LiveCaptions {
    private struct Word { var text: String; let center: Double; let start: Double }
    private struct Line { var words: [Word] }
    private struct Correction { let start: Double; let end: Double; let text: String }

    private var closed: [Line] = []
    private var open: [WordStamp] = []
    /// 当前行里已经显示过的词数：只能在它之后分行。
    private var shown = 0
    /// 已经锁定的最后一个词的时间；更早的词即使被模型改动也不再处理。
    private var boundary = -1.0
    private var corrections: [Correction] = []
    private(set) var lines: [LiveLine] = []
    private(set) var correctedLines: Set<Int> = []

    /// 给一串词补标点（句子边界模型）；没有模型时为 nil，只用停顿和词数分行。
    var punctuate: (([String]) -> [Character?]?)?
    /// 模型连同已锁定的前文一起看。
    private static let contextWords = 20
    /// 后面至少有这么多词，模型判断的句子边界才可靠。
    private static let lookahead = 2
    /// 模型给当前行每个词的标点。
    private var marks: [Character?] = []
    /// 下一行是新句子的开头：首字母大写。
    private var startsSentence = false

    /// 一句话够这么多词才单独成行，更短的句子和下一句放在同一行。
    static let sentenceWords = 8
    /// 没有句末标点时，停顿处至少攒够这么多词才换行。
    static let pauseWords = 14
    /// 逗号后面另起一个分句（I'm、it's、so…）时，够这么多词就换行。
    static let clauseWords = 14
    static let commaWords = 24
    /// 太长了：从这里起在连接词（and、so、but…）前换行，再长就在任何不断开短语的位置换行。
    static let connectiveWords = 30
    static let longWords = 38
    static let maximumWords = 46
    /// 最新一个词先不显示、等下一个词来判断句子边界；静了这么久就直接显示。
    static let holdSilence = 1.2
    /// 词与词之间隔这么久算停顿（秒）。
    static let gap = 1.0
    /// 停顿这么久就结束当前行；词数不够时等更久，老师多半只是在想词。
    static let pause = 1.8
    static let shortPause = 6.0
    static let tinyPause = 12.0

    private static let connectives: Set<String> = ["and", "so", "but", "because", "which"]
    private static let clauseStarts: Set<String> = [
        "i", "i'm", "i've", "i'll", "we", "we're", "we've", "we'll", "you", "you're", "you've", "he", "he's", "she", "she's",
        "they", "they're", "it", "it's", "that's", "there", "there's", "this", "these", "let's", "here",
        "so", "but", "and", "because", "now", "then", "okay", "what", "how", "why", "in"
    ]
    /// 插入语：逗号后面是它们时不算另起分句。
    private static let fillers: Set<String> = ["you know", "i think", "i guess", "i mean", "i believe", "so on", "and so", "so that", "so to"]
    /// 以这些词结尾说明话没说完，不在后面换行。
    private static let dangling: Set<String> = [
        "a", "an", "the", "this", "these", "those", "my", "your", "our", "their", "its", "his", "her",
        "of", "to", "in", "on", "at", "for", "from", "with", "by", "as", "into", "about", "than", "between",
        "and", "or", "but", "so", "because", "that", "which", "who", "if", "when", "where", "while", "then",
        "is", "are", "was", "were", "be", "been", "am", "have", "has", "had", "do", "does", "did",
        "will", "would", "can", "could", "should", "might", "may", "must", "not", "i'm", "you're", "we're", "it's", "that's",
        "i", "you", "we", "they", "he", "she", "it", "there", "very", "more", "um", "uh", "like", "also", "just", "what", "how"
    ]

    /// 即使模型认为这里是句末，也不会用这些词结尾。
    private static let neverLast: Set<String> = [
        "a", "an", "the", "my", "your", "our", "their", "of", "from", "with", "than", "plus", "and", "or", "but", "because", "if", "um", "uh"
    ]

    /// 返回内容是否有变化。
    @discardableResult
    mutating func update(words: [WordStamp], audioEnd: Double, final: Bool = false) -> Bool {
        let before = lines
        // 只看还没锁定的尾部（从后往前找，长课不会变慢）。
        var first = words.endIndex
        while first > 0, Self.center(words[first - 1]) > boundary { first -= 1 }
        open = Array(words[first...])
        marks = predictedMarks()
        var index = 0
        while index < open.count {
            let count = index + 1
            let isLast = index == open.count - 1
            if count >= max(shown, 1), !isLast, breaks(after: index) {
                let kept = Array(marks.dropFirst(count))
                close(count)
                marks = kept
                index = 0
                continue
            }
            index += 1
        }
        if let last = open.last, final || endsLine(silence: audioEnd - last.end) {
            close(open.count)
        }
        shown = open.count
        // 最新的词可能是下一句的开头，等再来一个词确定了再显示。
        if punctuate != nil, !final, let last = open.last, open.count > Self.sentenceWords,
           audioEnd - last.end < Self.holdSilence {
            // 只隐藏还没显示过的词，已显示的不收回。
            shown = min(open.count, max(open.count - 1, previouslyShown(before)))
        }
        applyCorrections(final: final)
        render()
        return lines != before
    }

    /// 已经有下一个词时，能不能在这个词后面换行。
    private func breaks(after index: Int) -> Bool {
        let count = index + 1
        let word = open[index], next = open[index + 1]
        if count >= Self.maximumWords { return true }
        if Self.endsSentence(word.text) { return count >= Self.sentenceWords }
        let settled = open.count - count >= Self.lookahead
        let mark = settled && index < marks.count ? marks[index] : nil
        if let mark, ".?!".contains(mark), !Self.neverLast.contains(Self.key(word.text)) { return count >= Self.sentenceWords }
        if Self.dangling.contains(Self.key(word.text)) { return false }
        if mark == "," || word.text.last == "," {
            if count >= Self.commaWords { return true }
            let second = index + 2 < open.count ? Self.key(open[index + 2].text) : ""
            return count >= Self.clauseWords && Self.clauseStarts.contains(Self.key(next.text))
                && !Self.fillers.contains(Self.key(next.text) + " " + second)
        }
        if count >= Self.longWords { return true }
        if count >= Self.connectiveWords, Self.connectives.contains(Self.key(next.text)) {
            let second = index + 2 < open.count ? Self.key(open[index + 2].text) : ""
            return !Self.fillers.contains(Self.key(next.text) + " " + second)
        }
        return count >= Self.pauseWords && next.start - word.end >= Self.gap
    }

    /// 还没有下一个词，安静了 silence 秒：要不要结束这一行。
    private func endsLine(silence: Double) -> Bool {
        guard let last = open.last else { return false }
        if silence >= Self.tinyPause { return true }
        if silence >= Self.shortPause { return open.count >= 6 }
        guard silence >= Self.pause else { return false }
        if Self.endsSentence(last.text) { return open.count >= Self.sentenceWords }
        return open.count >= Self.pauseWords && !Self.dangling.contains(Self.key(last.text))
    }

    private static func endsSentence(_ text: String) -> Bool {
        text.last.map { ".?!".contains($0) } ?? false
    }

    private mutating func close(_ count: Int) {
        var words = open.prefix(count).map { Word(text: $0.text, center: Self.center($0), start: $0.start) }
        boundary = words.last!.center
        if startsSentence { words[0].text = Self.capitalized(words[0].text) }
        // 模型判断这里是句末：补上句号或问号。
        let mark = count <= marks.count && count < open.count ? marks[count - 1] : nil
        let text = words[count - 1].text
        let sentence = (mark.map { ".?!".contains($0) } ?? false) && !Self.neverLast.contains(Self.key(text))
        if let mark, sentence, !Self.endsSentence(text) {
            words[count - 1].text = (text.last == "," ? String(text.dropLast()) : text) + String(mark)
        }
        startsSentence = Self.endsSentence(words[count - 1].text)
        closed.append(Line(words: words))
        open.removeFirst(count)
        shown = 0
    }

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    private func predictedMarks() -> [Character?] {
        guard let punctuate, open.count > Self.sentenceWords else { return [] }
        var context: [String] = []
        for line in closed.suffix(3).reversed() where context.count < Self.contextWords {
            context = line.words.map(\.text).filter { !$0.isEmpty } + context
        }
        context = context.suffix(Self.contextWords).flatMap { $0.split(separator: " ").map(String.init) }
        guard let all = punctuate(context + open.map(\.text)) else { return [] }
        return Array(all.dropFirst(context.count))
    }

    /// 当前行上一次已经显示的词数。
    private func previouslyShown(_ before: [LiveLine]) -> Int {
        guard before.count > closed.count, !before[closed.count].closed else { return 0 }
        return before[closed.count].text.split(separator: " ").count
    }

    private static func center(_ word: WordStamp) -> Double { (word.start + word.end) / 2 }

    private mutating func render() {
        // 只重建末尾和被更正的行。
        for index in closed.indices where index >= lines.count || !lines[index].closed || correctedLines.contains(index) {
            let line = LiveLine(text: closed[index].words.map(\.text).filter { !$0.isEmpty }.joined(separator: " "),
                                start: closed[index].words.first?.start ?? 0, closed: true)
            if index < lines.count { lines[index] = line } else { lines.append(line) }
        }
        correctedLines = []
        if lines.count > closed.count { lines.removeSubrange(closed.count...) }
        if let first = open.first, shown > 0 {
            var texts = open.prefix(shown).map(\.text)
            if startsSentence { texts[0] = Self.capitalized(texts[0]) }
            lines.append(LiveLine(text: texts.joined(separator: " "), start: first.start, closed: false))
        }
    }

    // MARK: 第二遍识别的更正

    /// 收到一段更准确的文字。等这段时间里的词都锁定后再更正。
    mutating func correct(start: Double, end: Double, text: String) {
        guard !text.isEmpty else { return }
        corrections.append(Correction(start: start, end: end, text: text))
    }

    private mutating func applyCorrections(final: Bool) {
        while let item = corrections.first, final || boundary >= item.end || (open.first.map { $0.start > item.end } ?? true) {
            corrections.removeFirst()
            apply(item)
        }
    }

    private static func key(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "’", with: "'").filter { $0.isLetter || $0.isNumber || $0 == "'" }
    }

    private mutating func apply(_ item: Correction) {
        // 这段时间里已锁定的词。
        var refs: [(line: Int, word: Int)] = []
        var l = closed.count - 1
        while l >= 0, let last = closed[l].words.last, last.center >= item.start {
            for w in closed[l].words.indices.reversed() {
                let center = closed[l].words[w].center
                if center >= item.start, center <= item.end { refs.append((l, w)) }
            }
            l -= 1
        }
        refs.reverse()
        let old = refs.map { closed[$0.line].words[$0.word].text }
        let new = item.text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard old.count >= 3, new.count >= 3 else { return }
        for block in Self.replacements(old: old, new: new) {
            let target = block.old.map { refs[$0] }
            let replacement = Array(new[block.new])
            if target.isEmpty {
                // 漏掉的词：接在前一个词后面，不改变分行。
                let ref = refs[block.old.lowerBound - 1]
                append(replacement.map(Self.bare), to: ref)
                continue
            }
            for (offset, ref) in target.enumerated() {
                let from = replacement.count * offset / target.count
                let to = replacement.count * (offset + 1) / target.count
                let original = closed[ref.line].words[ref.word].text
                let tail = String(original.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
                let body = replacement[from..<to].map(Self.bare).joined(separator: " ")
                // 句末标点留在原处。
                closed[ref.line].words[ref.word].text = body.isEmpty ? "" : body + tail
                correctedLines.insert(ref.line)
            }
        }
        // 整行被删空时保留原文，行数不变。
        for line in Set(refs.map(\.line)) where closed[line].words.allSatisfy({ $0.text.isEmpty }) {
            for (position, ref) in refs.enumerated() where ref.line == line {
                closed[line].words[ref.word].text = old[position]
            }
        }
    }

    private mutating func append(_ texts: [String], to ref: (line: Int, word: Int)) {
        let original = closed[ref.line].words[ref.word].text
        let tail = String(original.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
        let body = String(original.dropLast(tail.count))
        guard !body.isEmpty else { return }
        closed[ref.line].words[ref.word].text = ([body] + texts).joined(separator: " ") + tail
        correctedLines.insert(ref.line)
    }

    private static func bare(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"“”"))
    }

    /// 词级对齐，返回需要替换的片段。只采用两边都有相同词“夹住”的片段：
    /// 段首段尾的音频可能切在词中间，那里的不同不采用。
    static func replacements(old: [String], new: [String]) -> [(old: Range<Int>, new: Range<Int>)] {
        let a = old.map(key), b = new.map(key)
        let n = a.count, m = b.count
        var cost = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { for j in 0...m {
            if i == 0 { cost[i][j] = j; continue }
            if j == 0 { cost[i][j] = i; continue }
            cost[i][j] = min(cost[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1), cost[i - 1][j] + 1, cost[i][j - 1] + 1)
        } }
        var anchors: [(Int, Int)] = []
        var i = n, j = m
        while i > 0, j > 0 {
            if a[i - 1] == b[j - 1], cost[i][j] == cost[i - 1][j - 1] { anchors.append((i - 1, j - 1)); i -= 1; j -= 1 }
            else if cost[i][j] == cost[i - 1][j - 1] + 1 { i -= 1; j -= 1 }
            else if cost[i][j] == cost[i - 1][j] + 1 { i -= 1 } else { j -= 1 }
        }
        anchors.reverse()
        var result: [(old: Range<Int>, new: Range<Int>)] = []
        for (left, right) in zip(anchors, anchors.dropFirst()) where right.0 - left.0 > 1 || right.1 - left.1 > 1 {
            result.append((left.0 + 1..<right.0, left.1 + 1..<right.1))
        }
        return result
    }
}
