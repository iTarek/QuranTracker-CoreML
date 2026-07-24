@preconcurrency import AVFoundation
import os

/// Microphone capture: AVAudioEngine → 16 kHz mono Float32 → 160 ms batches.
///
/// Deliberately a **pure pipe**: every chunk reaches the recognizer — no VAD,
/// no gating, no pre-roll. Gating is what clipped soft word onsets (اهدنا
/// arriving without its ء); the recognizer handles silence natively, and
/// endpointing is the session's job now (hypothesis stability). All
/// per-buffer work runs directly on the audio tap thread.
final class AudioCapture {
    enum AudioError: LocalizedError {
        case permissionDenied
        case converterUnavailable
        case alreadyRunning
        case noAudioInput

        var errorDescription: String? {
            switch self {
            case .permissionDenied: "Microphone permission was denied."
            case .converterUnavailable: "The microphone audio format could not be converted."
            case .alreadyRunning: "Recording is already running."
            case .noAudioInput: "The microphone is not delivering audio."
            }
        }
    }

    private final class TapState {
        let converter: AVAudioConverter
        let outputFormat: AVAudioFormat
        let continuation: AsyncStream<[Float]>.Continuation

        private var fifo: [Float] = []

        /// 160 ms divides the model's 1120 ms window exactly. This prevents
        /// authoritative recognition from waiting for a 1280 ms batch
        /// boundary and refreshes an active preview every 160 ms once enough
        /// context has accumulated.
        private static let chunkSize = 2_560

        /// Written on the tap thread, read from the session's context —
        /// proves the engine is actually delivering audio.
        private let receivedBuffers = OSAllocatedUnfairLock(initialState: 0)
        var hasReceivedAudio: Bool { receivedBuffers.withLock { $0 } > 0 }

        init(converter: AVAudioConverter, outputFormat: AVAudioFormat,
             continuation: AsyncStream<[Float]>.Continuation) {
            self.converter = converter
            self.outputFormat = outputFormat
            self.continuation = continuation
        }

        func ingest(_ buffer: AVAudioPCMBuffer, inputSampleRate: Double) {
            let count = receivedBuffers.withLock { $0 += 1; return $0 }
            if count == 1 {
                tqLog("AudioCapture: first audio buffer arrived (\(buffer.frameLength) frames @\(Int(inputSampleRate)) Hz)")
            }
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16_000 / inputSampleRate)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var supplied = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let channel = output.floatChannelData?[0] else { return }
            fifo.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            while fifo.count >= Self.chunkSize {
                let chunk = Array(fifo.prefix(Self.chunkSize))
                fifo.removeFirst(Self.chunkSize)
                continuation.yield(chunk)
            }
        }
    }

    private let engine = AVAudioEngine()
    private var tapState: TapState?
    private var continuation: AsyncStream<[Float]>.Continuation?
    private(set) var isRunning = false

    func start() async throws -> AsyncStream<[Float]> {
        guard !isRunning else { throw AudioError.alreadyRunning }
        tqLog("AudioCapture: requesting microphone permission")
        guard await AVAudioApplication.requestRecordPermission() else {
            tqLog("AudioCapture: microphone permission DENIED")
            throw AudioError.permissionDenied
        }
        try await configureSession()
        tqLog("AudioCapture: audio session active")

        let channel = AsyncStream<[Float]>.makeStream()
        var attempt = 0
        while true {
            attempt += 1
            let state: TapState
            do {
                state = try await attachTapAndStartEngine(continuation: channel.continuation)
            } catch {
                channel.continuation.finish()
                throw error
            }
            if await waitForFirstAudioBuffer(state) {
                tapState = state
                break
            }
            // The engine can come up "deaf" — running, but on a phantom
            // input route that never delivers a buffer (seen on the first
            // session after launch, e.g. a 24 kHz mono ghost route on the
            // simulator). Tear down and restart on the settled route.
            tqLog("AudioCapture: engine is deaf (no buffers in 1.5 s) — restarting, attempt \(attempt)")
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            guard attempt < 3 else {
                channel.continuation.finish()
                throw AudioError.noAudioInput
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        continuation = channel.continuation
        isRunning = true
        tqLog("AudioCapture: engine running (listening, un-gated)")
        return channel.stream
    }

    func stop() {
        guard isRunning else { return }
        tqLog("AudioCapture: stopping")
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        continuation?.finish()
        continuation = nil
        tapState = nil
    }

    private func attachTapAndStartEngine(continuation: AsyncStream<[Float]>.Continuation) async throws -> TapState {
        let input = engine.inputNode
        // Right after first activation, CoreAudio may briefly report a
        // 0 Hz / 0-channel input format; poll until the route settles.
        var inputFormat = input.outputFormat(forBus: 0)
        var attempts = 0
        while inputFormat.sampleRate == 0 || inputFormat.channelCount == 0, attempts < 20 {
            try await Task.sleep(for: .milliseconds(100))
            inputFormat = input.outputFormat(forBus: 0)
            attempts += 1
        }
        tqLog("AudioCapture: input format \(inputFormat.sampleRate) Hz, \(inputFormat.channelCount) ch")
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 16_000, channels: 1,
                                               interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            tqLog("AudioCapture: FAILED to create converter for input format")
            throw AudioError.converterUnavailable
        }
        let state = TapState(converter: converter, outputFormat: outputFormat,
                             continuation: continuation)
        let inputRate = inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { buffer, _ in
            state.ingest(buffer, inputSampleRate: inputRate)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // One settle-and-retry: the first start after session activation
            // can race CoreAudio's route setup.
            tqLog("AudioCapture: engine.start failed (\(error.localizedDescription)); retrying once")
            try? await Task.sleep(for: .milliseconds(150))
            do {
                try engine.start()
            } catch {
                tqLog("AudioCapture: engine.start failed again — giving up")
                input.removeTap(onBus: 0)
                throw error
            }
        }
        return state
    }

    /// True once the tap delivers audio; false after ~1.5 s of deafness.
    private func waitForFirstAudioBuffer(_ state: TapState) async -> Bool {
        for _ in 0..<15 {
            if state.hasReceivedAudio { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return state.hasReceivedAudio
    }

    private func configureSession() async throws {
        try await Task.detached(priority: .userInitiated) {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setPreferredSampleRate(16_000)
            try session.setActive(true)
        }.value
    }
}
