import Foundation
import CoreML
import Accelerate

/// Streaming Quran recogniser around the FastConformer CoreML model
/// (`fastconformer-quran-streaming.mlpackage`). Emits the model's cumulative
/// Arabic-with-tashkīl hypothesis with per-token timestamps.
///
/// The model is cache-aware and consumes FIXED 1120 ms chunks (112 mel frames
/// = 17,920 samples @ 16 kHz). This class buffers incoming audio to that chunk
/// size, threads the three streaming cache tensors from one call to the next,
/// CTC-decodes the log-probs, and maps token IDs to Arabic via `tokens.txt`.
///
/// Not thread-safe by design — owned and called only by the `QuranTracker` actor.
final class Recognizer {
    struct Output {
        let text: String
        let tokens: [String]
        let timestamps: [Double]
        /// True only when this call ran at least one fixed-size model chunk.
        /// The session uses this to avoid mistaking buffered-but-not-yet-run
        /// audio for a stable/silent hypothesis.
        let didProcessChunk: Bool
        /// A provisional snapshot from the incomplete audio buffer. Its text
        /// may be revised by the next snapshot and must never finalize a word.
        let isProvisional: Bool
    }

    enum EngineError: LocalizedError {
        case missingResource(String)
        case initializationFailed
        case unsupportedSimulator

        var errorDescription: String? {
            switch self {
            case .missingResource(let name): "Model resource \(name) is missing from the bundle."
            case .initializationFailed: "The speech recogniser could not be created."
            case .unsupportedSimulator:
                "The FastConformer recogniser requires a physical iPhone or iPad "
                + "with an Apple Neural Engine; iOS Simulator is not supported."
            }
        }
    }

    // Model I/O constants (fixed shapes — see the model card).
    private static let sampleRate = MelFrontend.sampleRate
    static let chunkSamples = MelFrontend.chunkSamples
    /// Accumulate two 160 ms AudioCapture batches before the first preview;
    /// shorter windows do not provide enough stable Arabic context.
    private static let previewMinimumSamples = sampleRate * 320 / 1_000

    private var model: MLModel?
    private var frontend: MelFrontend?
    private var decoder: CTCDecoder?

    // Streaming state.
    private var cacheLC: MLMultiArray?   // cache_last_channel  (1,17,70,512) f16
    private var cacheLT: MLMultiArray?   // cache_last_time     (1,17,512,8)  f16
    private var cacheLen: MLMultiArray?  // cache_last_channel_len (1,) int32
    private var sampleBuffer: [Float] = []
    private var pieces: [String] = []
    private var pieceTimes: [Double] = []
    private var processedChunkCount = 0

    var isInitialized: Bool { model != nil }

    func initialize() throws {
        guard model == nil else { return }
#if targetEnvironment(simulator)
        throw EngineError.unsupportedSimulator
#else
        guard let compiledURL = Bundle.module.url(forResource: "fastconformer-quran-streaming",
                                                  withExtension: "mlmodelc") else {
            throw EngineError.missingResource("fastconformer-quran-streaming.mlmodelc")
        }
        guard let tokensURL = Bundle.module.url(forResource: "tokens", withExtension: "txt") else {
            throw EngineError.missingResource("tokens.txt")
        }
        guard let filtersURL = Bundle.module.url(forResource: "mel_filters", withExtension: "bin") else {
            throw EngineError.missingResource("mel_filters.bin")
        }
        let config = MLModelConfiguration()
        // The model is exported and verified specifically for ANE execution.
        config.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: compiledURL, configuration: config)
        frontend = try MelFrontend(filterbankURL: filtersURL)
        decoder = try CTCDecoder(tokensURL: tokensURL)
        resetCaches()
#endif
    }

    /// Feeds 16 kHz mono samples and returns the cumulative hypothesis. Full
    /// 1120 ms chunks advance the streaming model state. While a chunk is
    /// incomplete, a zero-padded snapshot is decoded provisionally so the UI
    /// can follow the current word without finalizing a verdict.
    func transcribe(_ samples: [Float], allowPreview: Bool = true) throws -> Output {
        if model == nil { try initialize() }
        sampleBuffer.append(contentsOf: samples)
        var didProcessChunk = false
        while sampleBuffer.count >= Self.chunkSamples {
            let chunk = Array(sampleBuffer.prefix(Self.chunkSamples))
            sampleBuffer.removeFirst(Self.chunkSamples)
            try runChunk(chunk)
            didProcessChunk = true
        }
        if didProcessChunk {
            return currentOutput(didProcessChunk: true)
        }
        if allowPreview, sampleBuffer.count >= Self.previewMinimumSamples {
            return try previewOutput()
        }
        return currentOutput(didProcessChunk: false)
    }

    /// Terminal flush — pad any remaining buffered audio to one chunk so the
    /// tail is decoded, then return the final hypothesis.
    func finalizeStream() throws -> Output {
        if model == nil { try initialize() }
        var didProcessChunk = false
        if !sampleBuffer.isEmpty {
            var chunk = sampleBuffer
            sampleBuffer.removeAll(keepingCapacity: true)
            if chunk.count < Self.chunkSamples {
                chunk.append(contentsOf: [Float](repeating: 0, count: Self.chunkSamples - chunk.count))
            }
            try runChunk(Array(chunk.prefix(Self.chunkSamples)))
            didProcessChunk = true
        }
        return currentOutput(didProcessChunk: didProcessChunk)
    }

    /// Full reset for a NEW SESSION: zero the streaming caches, clear the audio
    /// buffer and transcript. The model object is reused (compiling once is
    /// slow), but its streaming state must not leak across sessions.
    func resetForNewSession() {
        resetCaches()
        sampleBuffer.removeAll(keepingCapacity: true)
        pieces.removeAll(keepingCapacity: true)
        pieceTimes.removeAll(keepingCapacity: true)
        processedChunkCount = 0
        decoder?.reset()
        tqLog("Recognizer: session reset — caches zeroed, buffer cleared")
    }

    // MARK: - Internals

    private func runChunk(_ chunk: [Float]) throws {
        guard let model, let frontend, let decoder,
              let cacheLC, let cacheLT, let cacheLen else { throw EngineError.initializationFailed }
        let out = try prediction(for: chunk, model: model, frontend: frontend,
                                 cacheLC: cacheLC, cacheLT: cacheLT, cacheLen: cacheLen)
        guard let logprobs = out.featureValue(for: "logprobs")?.multiArrayValue,
              let nextLC = out.featureValue(for: "cache_last_channel_next")?.multiArrayValue,
              let nextLT = out.featureValue(for: "cache_last_time_next")?.multiArrayValue,
              let nextLen = out.featureValue(for: "cache_last_channel_len_next")?.multiArrayValue
        else { throw EngineError.initializationFailed }
        self.cacheLC = nextLC
        self.cacheLT = nextLT
        // cache_last_channel_len_next comes back as float16 — round to int32.
        self.cacheLen = Recognizer.intCacheLen(from: nextLen)

        let chunkStart = Double(processedChunkCount) * Double(Self.chunkSamples)
            / Double(Self.sampleRate)
        let decoded = try decoder.decode(logprobs: logprobs, chunkStartTime: chunkStart)
        pieces.append(contentsOf: decoded.map(\.text))
        pieceTimes.append(contentsOf: decoded.map(\.time))
        processedChunkCount += 1
    }

    private func previewOutput() throws -> Output {
        guard let model, let frontend, let decoder,
              let cacheLC, let cacheLT, let cacheLen else { throw EngineError.initializationFailed }

        let realSampleCount = min(sampleBuffer.count, Self.chunkSamples)
        var padded = Array(sampleBuffer.prefix(realSampleCount))
        padded.append(contentsOf: repeatElement(
            Float.zero,
            count: Self.chunkSamples - realSampleCount
        ))
        let out = try prediction(for: padded, validSampleCount: realSampleCount,
                                 model: model, frontend: frontend,
                                 cacheLC: cacheLC, cacheLT: cacheLT, cacheLen: cacheLen)
        guard let logprobs = out.featureValue(for: "logprobs")?.multiArrayValue else {
            throw EngineError.initializationFailed
        }

        // Each output frame represents ~86 ms. Ignore frames beyond the real
        // samples so silence padding cannot hallucinate UI movement.
        let realDuration = Double(realSampleCount) / Double(Self.sampleRate)
        let validFrames = min(
            CTCDecoder.outputFrameCount,
            max(1, Int(floor(realDuration / CTCDecoder.frameDuration)))
        )
        let chunkStart = Double(processedChunkCount) * Double(Self.chunkSamples)
            / Double(Self.sampleRate)
        let preview = try decoder.preview(logprobs: logprobs,
                                          chunkStartTime: chunkStart,
                                          frameCount: validFrames)
        return Output(
            text: pieces.joined() + preview.map(\.text).joined(),
            tokens: pieces + preview.map(\.text),
            timestamps: pieceTimes + preview.map(\.time),
            didProcessChunk: false,
            isProvisional: true
        )
    }

    private func prediction(for chunk: [Float], validSampleCount: Int? = nil,
                            model: MLModel, frontend: MelFrontend,
                            cacheLC: MLMultiArray, cacheLT: MLMultiArray,
                            cacheLen: MLMultiArray) throws -> MLFeatureProvider {
        let audioSignal = try frontend.logMel(
            chunk,
            validSampleCount: validSampleCount
        )   // (1,80,112) f16
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "audio_signal": MLFeatureValue(multiArray: audioSignal),
            "cache_last_channel": MLFeatureValue(multiArray: cacheLC),
            "cache_last_time": MLFeatureValue(multiArray: cacheLT),
            "cache_last_channel_len": MLFeatureValue(multiArray: cacheLen),
        ])
        return try model.prediction(from: input)
    }

    private func currentOutput(didProcessChunk: Bool) -> Output {
        Output(text: pieces.joined(), tokens: pieces, timestamps: pieceTimes,
               didProcessChunk: didProcessChunk, isProvisional: false)
    }

    private func resetCaches() {
        cacheLC = Recognizer.zeros(shape: [1, 17, 70, 512], dataType: .float16)
        cacheLT = Recognizer.zeros(shape: [1, 17, 512, 8], dataType: .float16)
        cacheLen = Recognizer.zeros(shape: [1], dataType: .int32)
    }

    private static func zeros(shape: [Int], dataType: MLMultiArrayDataType) -> MLMultiArray {
        let array = try! MLMultiArray(shape: shape.map(NSNumber.init), dataType: dataType)
        let count = shape.reduce(1, *)
        switch dataType {
        case .float16:
            let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<count { ptr[i] = 0 }
        case .int32:
            let ptr = array.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<count { ptr[i] = 0 }
        default:
            for i in 0..<count { array[i] = 0 }
        }
        return array
    }

    private static func intCacheLen(from f16: MLMultiArray) -> MLMultiArray {
        let out = try! MLMultiArray(shape: [1], dataType: .int32)
        let value = f16.count > 0 ? f16[0].doubleValue : 0
        out[0] = NSNumber(value: Int32(value.rounded()))
        return out
    }
}
