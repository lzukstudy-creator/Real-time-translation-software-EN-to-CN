import Foundation

/// 判断英文句子在哪里结束：给没有标点的词序列补标点（本机离线小模型）。
/// 只在识别队列上使用；相同的词不重复计算。
final class SentenceBoundary {
    private let handle: OpaquePointer
    private var lastInput: [String] = []
    private var lastMarks: [Character?]?

    init?(model: URL) {
        let onnx = model.appendingPathComponent("model.int8.onnx").path
        let vocabulary = model.appendingPathComponent("bpe.vocab").path
        guard FileManager.default.fileExists(atPath: onnx), FileManager.default.fileExists(atPath: vocabulary),
              let onnxPointer = strdup(onnx), let vocabularyPointer = strdup(vocabulary),
              let provider = strdup("cpu") else { return nil }
        defer { free(onnxPointer); free(vocabularyPointer); free(provider) }
        var config = SherpaOnnxOnlinePunctuationConfig()
        config.model.cnn_bilstm = UnsafePointer(onnxPointer)
        config.model.bpe_vocab = UnsafePointer(vocabularyPointer)
        config.model.num_threads = 1
        config.model.provider = UnsafePointer(provider)
        guard let handle = SherpaOnnxCreateOnlinePunctuation(&config) else { return nil }
        self.handle = handle
    }

    deinit { SherpaOnnxDestroyOnlinePunctuation(handle) }

    /// 每个词后面应有的标点（没有为 nil）。模型输出和输入对不上时返回 nil。
    func marks(_ words: [String]) -> [Character?]? {
        if words == lastInput { return lastMarks }
        lastInput = words
        lastMarks = compute(words)
        return lastMarks
    }

    private func compute(_ words: [String]) -> [Character?]? {
        var plain: [String] = [], indices: [Int] = []
        for (index, word) in words.enumerated() {
            let text = word.lowercased().replacingOccurrences(of: "’", with: "'")
                .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "'" || $0 == "-") }
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            plain.append(text)
            indices.append(index)
        }
        guard !plain.isEmpty,
              let raw = SherpaOnnxOnlinePunctuationAddPunct(handle, plain.joined(separator: " ")) else { return nil }
        defer { SherpaOnnxOnlinePunctuationFreeText(raw) }
        let output = String(cString: raw).split(separator: " ")
        guard output.count == plain.count else { return nil }
        var result = [Character?](repeating: nil, count: words.count)
        for (index, word) in zip(indices, output) {
            if let mark = word.last, ".?!,".contains(mark) { result[index] = mark }
        }
        return result
    }
}
