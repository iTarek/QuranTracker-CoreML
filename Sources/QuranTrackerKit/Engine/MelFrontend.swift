import Accelerate
import CoreML
import Foundation

/// Exact frontend used by the streaming FastConformer model.
///
/// The model was validated with this pipeline:
/// - 16 kHz mono audio, pre-emphasis 0.97
/// - periodic Hann window, 400 samples, 160-sample hop, 512-point FFT
/// - 80-bin Slaney mel filterbank, power spectrum, `log(mel + 1e-5)`
/// - one global mean/variance normalization over the valid 80×110 features
/// - two zero feature frames appended to reach the model's fixed 80×112 input
///
/// Global per-chunk normalization is intentional. Per-mel normalization makes
/// this exported model emit only `<unk>`; the distinction is covered by the
/// end-to-end recorded-audio harness.
final class MelFrontend {
    enum FrontendError: LocalizedError {
        case invalidFilterbank
        case invalidChunk(expected: Int, actual: Int)
        case allocationFailed

        var errorDescription: String? {
            switch self {
            case .invalidFilterbank:
                "The bundled FastConformer mel filterbank is invalid."
            case let .invalidChunk(expected, actual):
                "The recognizer expected \(expected) audio samples, but received \(actual)."
            case .allocationFailed:
                "The recognizer could not allocate its Core ML feature buffer."
            }
        }
    }

    static let sampleRate = 16_000
    static let windowSize = 400
    static let hopSize = 160
    static let fftSize = 512
    static let spectrumBins = fftSize / 2 + 1
    static let melBins = 80
    static let validFrames = 110
    static let modelFrames = 112
    static let chunkSamples = modelFrames * hopSize

    private let filterbank: [Double]
    private let window: [Double]
    private let dft: vDSP.DiscreteFourierTransform<Double>
    private let imaginaryInput = [Double](repeating: 0, count: fftSize)

    init(filterbankURL: URL) throws {
        let data = try Data(contentsOf: filterbankURL, options: .mappedIfSafe)
        let expectedCount = Self.melBins * Self.spectrumBins
        guard data.count == expectedCount * MemoryLayout<Float>.size else {
            throw FrontendError.invalidFilterbank
        }
        filterbank = data.withUnsafeBytes { rawBuffer in
            let floats = rawBuffer.bindMemory(to: Float.self)
            return floats.map(Double.init)
        }
        window = (0..<Self.windowSize).map { index in
            0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(Self.windowSize))
        }
        dft = try vDSP.DiscreteFourierTransform(
            count: Self.fftSize,
            direction: .forward,
            transformType: .complexComplex,
            ofType: Double.self
        )
    }

    /// `validSampleCount` is used only for a provisional incomplete window.
    /// Its real feature frames are normalized together and the unfilled tail
    /// is written as normalized zero. The authoritative full-chunk path omits
    /// it and remains byte-for-byte equivalent to the validated frontend.
    func logMel(_ samples: [Float], validSampleCount: Int? = nil) throws -> MLMultiArray {
        guard samples.count == Self.chunkSamples else {
            throw FrontendError.invalidChunk(expected: Self.chunkSamples, actual: samples.count)
        }
        let realSamples = min(max(validSampleCount ?? samples.count, Self.windowSize),
                              samples.count)
        let analysisFrames = min(
            Self.validFrames,
            max(1, (realSamples - Self.windowSize) / Self.hopSize + 1)
        )

        var emphasized = [Double](repeating: 0, count: samples.count)
        emphasized[0] = Double(samples[0])
        for index in 1..<samples.count {
            emphasized[index] = Double(samples[index]) - 0.97 * Double(samples[index - 1])
        }

        // Mel-major layout: feature[mel * analysisFrames + frame].
        var features = [Double](repeating: 0, count: Self.melBins * analysisFrames)
        var fftInput = [Double](repeating: 0, count: Self.fftSize)
        var fftReal = [Double](repeating: 0, count: Self.fftSize)
        var fftImaginary = [Double](repeating: 0, count: Self.fftSize)
        var power = [Double](repeating: 0, count: Self.spectrumBins)

        for frame in 0..<analysisFrames {
            let sampleStart = frame * Self.hopSize
            for index in 0..<Self.windowSize {
                fftInput[index] = emphasized[sampleStart + index] * window[index]
            }
            for index in Self.windowSize..<Self.fftSize {
                fftInput[index] = 0
            }

            dft.transform(
                inputReal: fftInput,
                inputImaginary: imaginaryInput,
                outputReal: &fftReal,
                outputImaginary: &fftImaginary
            )
            for bin in 0..<Self.spectrumBins {
                power[bin] = fftReal[bin] * fftReal[bin]
                    + fftImaginary[bin] * fftImaginary[bin]
            }

            for mel in 0..<Self.melBins {
                let filterStart = mel * Self.spectrumBins
                var energy = 0.0
                for bin in 0..<Self.spectrumBins {
                    energy += power[bin] * filterbank[filterStart + bin]
                }
                features[mel * analysisFrames + frame] = log(energy + 1e-5)
            }
        }

        let count = Double(features.count)
        let mean = features.reduce(0, +) / count
        var squaredDeviation = 0.0
        for value in features {
            let difference = value - mean
            squaredDeviation += difference * difference
        }
        let standardDeviation = sqrt(squaredDeviation / count)
        let denominator = standardDeviation + 1e-5

        let output: MLMultiArray
        do {
            output = try MLMultiArray(
                shape: [1, Self.melBins, Self.modelFrames].map(NSNumber.init),
                dataType: .float16
            )
        } catch {
            throw FrontendError.allocationFailed
        }
        let outputPointer = output.dataPointer.assumingMemoryBound(to: Float16.self)
        for index in 0..<output.count {
            outputPointer[index] = 0
        }
        for mel in 0..<Self.melBins {
            let sourceStart = mel * analysisFrames
            let destinationStart = mel * Self.modelFrames
            for frame in 0..<analysisFrames {
                let normalized = (features[sourceStart + frame] - mean) / denominator
                outputPointer[destinationStart + frame] = Float16(normalized)
            }
        }
        return output
    }
}
