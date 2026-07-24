@preconcurrency import AVFoundation
import CoreML
import Foundation

let environment = ProcessInfo.processInfo.environment
guard let modelPath = environment["CORPUS_MODEL"],
      let tokensPath = environment["CORPUS_TOKENS"],
      let filtersPath = environment["CORPUS_FILTERS"] else {
    fatalError("CORPUS_MODEL, CORPUS_TOKENS and CORPUS_FILTERS are required")
}

let configuration = MLModelConfiguration()
configuration.computeUnits = .cpuAndNeuralEngine
let model = try MLModel(contentsOf: URL(fileURLWithPath: modelPath),
                        configuration: configuration)
let frontend = try MelFrontend(filterbankURL: URL(fileURLWithPath: filtersPath))
let decoder = try CTCDecoder(tokensURL: URL(fileURLWithPath: tokensPath))
let tracePreviews = environment["CORPUS_TRACE_PREVIEWS"] == "1"

func zeros(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: type)
    for index in 0..<array.count { array[index] = 0 }
    return array
}

func decodeAudio(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                 frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: input)
    let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                     sampleRate: 16_000, channels: 1,
                                     interleaved: false)!
    let converter = AVAudioConverter(from: file.processingFormat,
                                     to: outputFormat)!
    var result: [Float] = []
    var supplied = false
    var done = false
    while !done {
        let output = AVAudioPCMBuffer(pcmFormat: outputFormat,
                                     frameCapacity: 65_536)!
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) {
            _, state in
            if supplied {
                state.pointee = .endOfStream
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return input
        }
        if let conversionError { throw conversionError }
        if let channel = output.floatChannelData?[0] {
            result.append(contentsOf: UnsafeBufferPointer(
                start: channel, count: Int(output.frameLength)))
        }
        done = status != .haveData
    }
    return result
}

let urls: [URL]
if let file = environment["CORPUS_AUDIO_FILE"] {
    urls = [URL(fileURLWithPath: file)]
} else if let directoryPath = environment["CORPUS_AUDIO_DIR"] {
    let directory = URL(fileURLWithPath: directoryPath)
    urls = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
    ).filter {
        ["mp3", "wav", "m4a"].contains($0.pathExtension.lowercased())
            && $0.deletingPathExtension().lastPathComponent.count == 6
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }
} else {
    fatalError("CORPUS_AUDIO_DIR or CORPUS_AUDIO_FILE is required")
}

var samples: [Float] = []
for url in urls {
    samples.append(contentsOf: try decodeAudio(url))
}

var cacheChannel = try zeros([1, 17, 70, 512], .float16)
var cacheTime = try zeros([1, 17, 512, 8], .float16)
var cacheLength = try zeros([1], .int32)
var chunkTexts: [String] = []
var chunkIndex = 0
while !samples.isEmpty {
    var audio = Array(samples.prefix(MelFrontend.chunkSamples))
    samples.removeFirst(min(samples.count, MelFrontend.chunkSamples))
    let realSampleCount = audio.count
    if audio.count < MelFrontend.chunkSamples {
        audio.append(contentsOf: repeatElement(
            0, count: MelFrontend.chunkSamples - audio.count))
    }

    if tracePreviews {
        for previewSamples in stride(from: 5_120,
                                     to: min(realSampleCount, MelFrontend.chunkSamples),
                                     by: 2_560) {
            var previewAudio = Array(audio.prefix(previewSamples))
            previewAudio.append(contentsOf: repeatElement(
                0, count: MelFrontend.chunkSamples - previewSamples))
            let previewFeatures = try frontend.logMel(
                previewAudio,
                validSampleCount: previewSamples
            )
            let previewInput = try MLDictionaryFeatureProvider(dictionary: [
                "audio_signal": MLFeatureValue(multiArray: previewFeatures),
                "cache_last_channel": MLFeatureValue(multiArray: cacheChannel),
                "cache_last_time": MLFeatureValue(multiArray: cacheTime),
                "cache_last_channel_len": MLFeatureValue(multiArray: cacheLength),
            ])
            let started = Date()
            let previewOutput = try model.prediction(from: previewInput)
            let validFrames = min(
                CTCDecoder.outputFrameCount,
                max(1, Int(floor(
                    (Double(previewSamples) / 16_000) / CTCDecoder.frameDuration
                )))
            )
            let previewDecoded = try decoder.preview(
                logprobs: previewOutput.featureValue(
                    for: "logprobs")!.multiArrayValue!,
                chunkStartTime: Double(chunkIndex) * 1.12,
                frameCount: validFrames
            )
            let elapsedMilliseconds = Date().timeIntervalSince(started) * 1_000
            let line = String(
                format: "PREVIEW chunk=%d audio=%dms inference=%.0fms text=%@\n",
                chunkIndex,
                previewSamples * 1_000 / 16_000,
                elapsedMilliseconds,
                previewDecoded.map(\.text).joined()
            )
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    let features = try frontend.logMel(audio)
    let input = try MLDictionaryFeatureProvider(dictionary: [
        "audio_signal": MLFeatureValue(multiArray: features),
        "cache_last_channel": MLFeatureValue(multiArray: cacheChannel),
        "cache_last_time": MLFeatureValue(multiArray: cacheTime),
        "cache_last_channel_len": MLFeatureValue(multiArray: cacheLength),
    ])
    let output = try model.prediction(from: input)
    let decoded = try decoder.decode(
        logprobs: output.featureValue(for: "logprobs")!.multiArrayValue!,
        chunkStartTime: Double(chunkIndex) * 1.12)
    chunkTexts.append(decoded.map(\.text).joined())
    cacheChannel = output.featureValue(
        for: "cache_last_channel_next")!.multiArrayValue!
    cacheTime = output.featureValue(
        for: "cache_last_time_next")!.multiArrayValue!
    let nextLength = output.featureValue(
        for: "cache_last_channel_len_next")!.multiArrayValue!
    cacheLength[0] = NSNumber(
        value: Int32(nextLength[0].doubleValue.rounded()))
    chunkIndex += 1
}
print(chunkTexts.joined(separator: "\u{001E}"))
