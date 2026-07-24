import CoreML
import Foundation

/// Stateful greedy CTC + SentencePiece decoder for the model's 1,024-piece
/// vocabulary (blank id 1,024).
///
/// SentencePiece decoding does not need the tokenizer runtime for a fixed
/// vocabulary: concatenate pieces and turn the U+2581 word marker into a
/// normal space. Keeping the previous frame id across model chunks performs
/// correct CTC collapse at chunk boundaries.
final class CTCDecoder {
    struct Piece {
        let text: String
        let time: Double
    }

    enum DecoderError: LocalizedError {
        case invalidVocabulary
        case invalidLogits

        var errorDescription: String? {
            switch self {
            case .invalidVocabulary:
                "The bundled FastConformer token vocabulary is invalid."
            case .invalidLogits:
                "The FastConformer model returned an unexpected logits tensor."
            }
        }
    }

    private static let blankID = 1_024
    static let outputFrameCount = 13
    static let frameDuration = 0.08615384615384615 // 1.12 s / 13 frames
    private static let unknownMarker = "\u{FFFD}"

    private let vocabulary: [String]
    private var previousFrameID = CTCDecoder.blankID

    init(tokensURL: URL) throws {
        let contents = try String(contentsOf: tokensURL, encoding: .utf8)
        var pieces = [String?](repeating: nil, count: Self.blankID)
        for line in contents.split(whereSeparator: \.isNewline) {
            guard let separator = line.lastIndex(of: " "),
                  let id = Int(line[line.index(after: separator)...]),
                  pieces.indices.contains(id) else {
                throw DecoderError.invalidVocabulary
            }
            pieces[id] = String(line[..<separator])
        }
        guard pieces.allSatisfy({ $0 != nil }) else {
            throw DecoderError.invalidVocabulary
        }
        vocabulary = pieces.map { raw in
            guard let raw else { return "" }
            if raw == "<unk>" { return Self.unknownMarker }
            return raw.replacingOccurrences(of: "\u{2581}", with: " ")
        }
    }

    func reset() {
        previousFrameID = Self.blankID
    }

    func decode(logprobs: MLMultiArray, chunkStartTime: Double) throws -> [Piece] {
        try decode(logprobs: logprobs,
                   chunkStartTime: chunkStartTime,
                   frameCount: Self.outputFrameCount)
    }

    /// Decodes an incomplete, zero-padded model window without advancing the
    /// cross-chunk CTC state. Only frames covered by real audio are inspected;
    /// logits produced entirely from the padded tail are deliberately ignored.
    func preview(logprobs: MLMultiArray, chunkStartTime: Double,
                 frameCount: Int) throws -> [Piece] {
        let savedPreviousFrameID = previousFrameID
        defer { previousFrameID = savedPreviousFrameID }
        return try decode(logprobs: logprobs,
                          chunkStartTime: chunkStartTime,
                          frameCount: frameCount)
    }

    private func decode(logprobs: MLMultiArray, chunkStartTime: Double,
                        frameCount: Int) throws -> [Piece] {
        let shape = logprobs.shape.map(\.intValue)
        guard shape == [1, Self.outputFrameCount, 1_025] else {
            throw DecoderError.invalidLogits
        }
        let strides = logprobs.strides.map(\.intValue)
        var decoded: [Piece] = []
        let boundedFrameCount = min(max(0, frameCount), Self.outputFrameCount)
        decoded.reserveCapacity(boundedFrameCount)

        for frame in 0..<boundedFrameCount {
            var bestID = 0
            var bestValue = -Double.infinity
            for tokenID in 0..<1_025 {
                let offset = frame * strides[1] + tokenID * strides[2]
                let value = value(at: offset, in: logprobs)
                if value > bestValue {
                    bestValue = value
                    bestID = tokenID
                }
            }

            if bestID != Self.blankID, bestID != previousFrameID {
                decoded.append(Piece(
                    text: vocabulary[bestID],
                    time: chunkStartTime + Double(frame) * Self.frameDuration
                ))
            }
            // A blank breaks a run, so the same token after it is emitted.
            previousFrameID = bestID
        }
        return decoded
    }

    private func value(at offset: Int, in array: MLMultiArray) -> Double {
        switch array.dataType {
        case .float16:
            Double(array.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
        case .float32:
            Double(array.dataPointer.assumingMemoryBound(to: Float.self)[offset])
        case .double:
            array.dataPointer.assumingMemoryBound(to: Double.self)[offset]
        default:
            array[offset].doubleValue
        }
    }
}
