@preconcurrency import AVFoundation

/// Decodes any audio file AVFoundation can read (MP3, M4A, WAV…) into the
/// 16 kHz mono Float32 samples the recognizer expects. Used by test
/// harnesses to drive the full engine with recorded recitations — the same
/// path a host app can use for automated accuracy tests.
public enum AudioFileDecoder {
    public enum DecodeError: LocalizedError {
        case unreadable(String)
        case converterUnavailable

        public var errorDescription: String? {
            switch self {
            case .unreadable(let path): "Could not decode audio file at \(path)."
            case .converterUnavailable: "No converter available for this audio format."
            }
        }
    }

    public static func samples16kMono(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return [] }
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                 frameCapacity: AVAudioFrameCount(file.length)) else {
            throw DecodeError.unreadable(url.path)
        }
        try file.read(into: inputBuffer)

        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 16_000, channels: 1,
                                               interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: outputFormat) else {
            throw DecodeError.converterUnavailable
        }

        var samples: [Float] = []
        let chunkCapacity = AVAudioFrameCount(65_536)
        var suppliedInput = false
        var conversionDone = false
        while !conversionDone {
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat,
                                                      frameCapacity: chunkCapacity) else {
                throw DecodeError.converterUnavailable
            }
            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                if suppliedInput {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                suppliedInput = true
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if let error { throw error }
            if let channel = outputBuffer.floatChannelData?[0], outputBuffer.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel,
                                                               count: Int(outputBuffer.frameLength)))
            }
            switch status {
            case .haveData:
                continue
            default:
                conversionDone = true
            }
        }
        return samples
    }
}
