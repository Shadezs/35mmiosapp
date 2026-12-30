import AVFoundation
import Foundation

@MainActor
final class CameraSoundPlayer {
    private struct Impact {
        let onset: Double
        let frequency: Double
        let gain: Double
        let decay: Double
    }

    private let audioEngine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)
    private var shutterBuffers: [String: AVAudioPCMBuffer] = [:]
    private var windingBuffer: AVAudioPCMBuffer?
    private var idleShutdownTask: Task<Void, Never>?

    init() {
        guard let audioFormat else {
            NSLog("Halide Roll could not create the camera audio format.")
            return
        }

        audioEngine.attach(player)
        audioEngine.connect(player, to: audioEngine.mainMixerNode, format: audioFormat)

        for signature in ["cloth", "focalplane", "leaf"] {
            guard let buffer = makeShutterBuffer(signature: signature) else {
                NSLog("Halide Roll could not generate the %@ shutter sample.", signature)
                continue
            }
            shutterBuffers[signature] = buffer
        }

        guard let windingBuffer = makeWindingBuffer() else {
            NSLog("Halide Roll could not generate the film-advance sample.")
            return
        }
        self.windingBuffer = windingBuffer
    }

    func playShutter(signature: String) {
        guard let buffer = shutterBuffers[signature.lowercased()] ?? shutterBuffers["cloth"] else {
            NSLog("Halide Roll has no generated shutter samples to play.")
            return
        }
        enqueue(buffer)
    }

    func playFilmAdvance() {
        guard let windingBuffer else {
            NSLog("Halide Roll has no generated film-advance sample to play.")
            return
        }
        enqueue(windingBuffer)
    }

    private func enqueue(_ buffer: AVAudioPCMBuffer) {
        guard startAudioIfNeeded() else { return }
        player.scheduleBuffer(buffer, at: nil, options: [])

        idleShutdownTask?.cancel()
        idleShutdownTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 800_000_000)
            } catch {
                return
            }
            guard let self else { return }
            self.player.stop()
            self.audioEngine.stop()
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                NSLog("Halide Roll could not deactivate the camera audio session: %@", String(describing: error))
            }
        }
    }

    private func startAudioIfNeeded() -> Bool {
        if audioEngine.isRunning {
            if !player.isPlaying { player.play() }
            return true
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            try audioEngine.start()
            player.play()
            return true
        } catch {
            NSLog("Halide Roll could not start camera audio playback: %@", String(describing: error))
            return false
        }
    }

    private func makeShutterBuffer(signature: String) -> AVAudioPCMBuffer? {
        let impacts: [Impact]
        switch signature {
        case "focalplane":
            impacts = [
                Impact(onset: 0, frequency: 1_320, gain: 0.72, decay: 72),
                Impact(onset: 0.018, frequency: 760, gain: 0.62, decay: 54)
            ]
        case "leaf":
            impacts = [
                Impact(onset: 0, frequency: 1_680, gain: 0.64, decay: 86),
                Impact(onset: 0.009, frequency: 590, gain: 0.34, decay: 62)
            ]
        default:
            impacts = [
                Impact(onset: 0, frequency: 720, gain: 0.62, decay: 48),
                Impact(onset: 0.027, frequency: 470, gain: 0.43, decay: 56)
            ]
        }

        return makeBuffer(duration: 0.19) { time in
            impacts.reduce(0.0) { sample, impact in
                let elapsed = time - impact.onset
                guard elapsed >= 0 else { return sample }
                let ring = sin(2 * Double.pi * impact.frequency * elapsed) * exp(-elapsed * impact.decay)
                let rattle = (sin(elapsed * 12_541) + sin(elapsed * 19_037)) * 0.035 * exp(-elapsed * 150)
                return sample + (ring + rattle) * impact.gain
            }
        }
    }

    private func makeWindingBuffer() -> AVAudioPCMBuffer? {
        let tickOnsets = [0.015, 0.068, 0.121, 0.174]
        return makeBuffer(duration: 0.28) { time in
            let ticks = tickOnsets.reduce(0.0) { sample, onset in
                let elapsed = time - onset
                guard elapsed >= 0 else { return sample }
                return sample + sin(2 * Double.pi * 1_850 * elapsed) * exp(-elapsed * 112) * 0.22
            }
            let motorSweep = sin(2 * Double.pi * (220 * time - 190 * time * time)) * exp(-time * 8) * 0.13
            return ticks + motorSweep
        }
    }

    private func makeBuffer(duration: Double, sampleAt: (Double) -> Double) -> AVAudioPCMBuffer? {
        guard let audioFormat else { return nil }
        let frameCount = Int(audioFormat.sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: audioFormat,
            frameCapacity: AVAudioFrameCount(frameCount)
        ), let channels = buffer.floatChannelData else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        for frame in 0..<frameCount {
            let time = Double(frame) / audioFormat.sampleRate
            channels[0][frame] = Float(min(0.95, max(-0.95, sampleAt(time))))
        }
        return buffer
    }
}
