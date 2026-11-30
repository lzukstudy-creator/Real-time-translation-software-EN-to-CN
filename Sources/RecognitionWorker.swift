import AVFoundation
import Foundation

private struct AudioBufferCopy: @unchecked Sendable {
    let value: AVAudioPCMBuffer
}

final class RecognitionWorker: @unchecked Sendable {
    /// 实时识别的文字，会不断修改；只用于术语提示和判断是否有人在讲话，不直接显示。
    var onText: ((String) -> Void)?
    /// 已经定稿的句子，只会在末尾增加。
    var onFinal: (([FinalCaption]) -> Void)?
    var onError: ((String) -> Void)?
    var onWarning: ((String) -> Void)?

    private let decoder: StreamingDecoder
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let queue = DispatchQueue(label: "app.tingyi.recognition", qos: .userInitiated)
    private let lock = NSLock()
    private var accepting = true
    private var pendingDuration = 0.0
    private var backlogWarningActive = false
    private var conversionWarningActive = false
    private var lastText = ""
    /// 第二遍精确识别（可选）。状态只在 queue 上读写；解码在 refineQueue 上进行。
    private let refiner: SentenceRefiner?
    private let refineQueue = DispatchQueue(label: "app.tingyi.refine", qos: .utility)
    private var captions = FinalCaptionQueue()
    private var samplesFed = 0
    private var streamingWords: [WordStamp] = []
    private var streamingText = ""
    private var refinesInFlight = 0
    private var segmenter = SentenceSegmenter()
    /// 积压太多时跳过较早的句子（保留实时结果），保证字幕不会越来越落后。
    private static let maximumRefinesInFlight = 3

    let enhanced: Bool
    var refining: Bool { refiner != nil }

    init(model: URL, inputFormat: AVAudioFormat, hotwords: [String] = [],
         refineModel: URL? = nil) throws {
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 16000, channels: 1,
                                               interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw RecognitionError.unsupportedAudio
        }
        let required = ["encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt"]
        guard required.allSatisfy({ FileManager.default.fileExists(atPath: model.appendingPathComponent($0).path) }) else {
            throw RecognitionError.missingModel
        }
        self.outputFormat = outputFormat
        self.converter = converter
        if hotwords.isEmpty {
            decoder = try StreamingDecoder(model: model.path)
        } else if let boosted = try? StreamingDecoder(model: model.path,
                                                       contextualTerms: hotwords,
                                                       paths: 2, score: 0.5) {
            decoder = boosted
        } else {
            decoder = try StreamingDecoder(model: model.path)
        }
        enhanced = decoder.enhanced
        if let refineModel {
            do {
                // 二次识别同样用专业词加权：评测中词错误率比只用实时识别低约四分之一，专业词也更准。
                refiner = try SentenceRefiner(model: refineModel, hotwords: hotwords)
            } catch {
                NSLog("课译二次精确识别未启用：%@", error.localizedDescription)
                refiner = nil
            }
        } else {
            refiner = nil
        }
    }

    func submit(_ buffer: AVAudioPCMBuffer) {
        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        lock.lock()
        guard accepting else { lock.unlock(); return }
        guard pendingDuration + duration <= 6 else {
            let report = !backlogWarningActive
            backlogWarningActive = true
            lock.unlock()
            if report { onWarning?("识别暂时落后，已跳过少量音频；收声继续。") }
            return
        }
        pendingDuration += duration
        lock.unlock()

        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            release(duration)
            return
        }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<source.count {
            guard let src = source[index].mData, let dst = target[index].mData else { continue }
            memcpy(dst, src, Int(source[index].mDataByteSize))
        }
        let owned = AudioBufferCopy(value: copy)
        queue.async { [self] in
            defer { release(duration) }
            let capacity = AVAudioFrameCount(ceil(Double(owned.value.frameLength) *
                                                   outputFormat.sampleRate /
                                                   owned.value.format.sampleRate) + 64)
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var provided = false
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                guard !provided else { inputStatus.pointee = .noDataNow; return nil }
                provided = true
                inputStatus.pointee = .haveData
                return owned.value
            }
            guard status != .error else {
                if !conversionWarningActive {
                    conversionWarningActive = true
                    onWarning?("麦克风音频转换失败，正在继续尝试。")
                    NSLog("课译音频转换失败：%@", conversionError?.localizedDescription ?? "未知错误")
                }
                return
            }
            if conversionWarningActive {
                conversionWarningActive = false
                onWarning?("音频转换已恢复，收声继续。")
            }
            guard output.frameLength > 0, let channel = output.floatChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            guard feed(samples) else { return }
            updateStreaming()
            cut(final: false)
        }
    }

    /// 以下都在 queue 上调用。
    private var audioEnd: Double { Double(samplesFed) / 16000 }

    private func feed(_ samples: [Float]) -> Bool {
        samplesFed += samples.count
        refiner?.feed(samples)
        return decoder.feed(samples)
    }

    private func updateStreaming() {
        let (text, words, _) = decoder.result()
        streamingText = text
        streamingWords = words
        guard text != lastText else { return }
        lastText = text
        onText?(text)
    }

    /// 切出已经说完的段落，逐段定稿。
    private func cut(final: Bool) {
        let cuts: [(start: Double, end: Double)]
        if let refiner {
            cuts = segmenter.cuts(words: streamingWords, audioEnd: audioEnd, final: final,
                                  speech: refiner.speechLevel, quiet: refiner.quietest)
        } else {
            // 没有二次识别：没有音频可查，只按句末标点和长度切。
            cuts = segmenter.cuts(words: streamingWords, audioEnd: audioEnd, final: final,
                                  speech: 1, quiet: { from, _ in (from + 0.02, 0.2) })
        }
        for cut in cuts {
            let id = captions.open(start: cut.start, end: cut.end)
            if let refiner, let sentence = refiner.sentence(from: cut.start, to: cut.end),
               final || refinesInFlight < Self.maximumRefinesInFlight {
                refine(sentence, slot: id)
            } else {
                if refiner != nil { NSLog("课译二次识别积压，%.1f–%.1f 秒使用实时结果", cut.start, cut.end) }
                resolve(id, from: cut.start, to: cut.end, refined: nil)
            }
        }
    }

    private func resolve(_ id: Int, from start: Double, to end: Double, refined: String?) {
        var text = refined ?? ""
        if text.isEmpty {
            let live = FinalCaptionQueue.streaming(streamingWords, from: start, to: end)
            // 精确识别认为是噪声、实时识别也只听到一两个词时，不显示。
            if refined == nil || live.count >= 3 { text = live.text }
        }
        let added = captions.resolve(id, text: text, audioEnd: audioEnd)
        if !added.isEmpty { onFinal?(added) }
    }

    /// 暂停收声时调用：补一小段静音让识别收尾，把还没显示的话定稿。
    func flush() {
        queue.async { [self] in
            _ = feed(Array(repeating: 0, count: 24000))
            updateStreaming()
            cut(final: true)
        }
    }

    /// 在 queue 上调用。
    private func refine(_ sentence: PendingSentence, slot: Int) {
        guard let refiner else { return }
        refinesInFlight += 1
        refineQueue.async { [self] in
            let segment = refiner.decode(sentence)
            queue.async { [self] in
                refinesInFlight -= 1
                resolve(slot, from: sentence.start, to: sentence.end, refined: segment?.text)
            }
        }
    }

    /// 停止收声：等最后几句定稿后，给出全部句子。
    func finish(completion: @escaping ([FinalCaption]) -> Void) {
        lock.lock()
        accepting = false
        lock.unlock()
        queue.async { [self] in
            decoder.finish()
            updateStreaming()
            cut(final: true)
            // refineQueue 是串行的：排在最后的任务执行时，前面的句子都已经识别完。
            refineQueue.async { [self] in
                queue.async { [self] in completion(captions.captions) }
            }
        }
    }

    private func release(_ duration: Double) {
        lock.lock()
        pendingDuration = max(0, pendingDuration - duration)
        let recovered = backlogWarningActive && pendingDuration <= 2
        if recovered { backlogWarningActive = false }
        lock.unlock()
        if recovered { onWarning?("识别处理已恢复，收声继续。") }
    }
}

enum RecognitionError: LocalizedError {
    case missingModel
    case unsupportedAudio

    var errorDescription: String? {
        switch self {
        case .missingModel: return "找不到英文识别模型，请重新安装完整的课译 App。"
        case .unsupportedAudio: return "麦克风音频格式无法转换为识别所需格式。"
        }
    }
}
