import AVFoundation
import Foundation

/// Mixes the two sides of a call into one AAC file.
enum CallMixer {
    struct Side {
        let url: URL
        /// Seconds this side started after the earlier one.
        let delay: Double
    }

    static func mix(_ sides: [Side], to output: URL) throws {
        let format = DeviceCapture.format
        let chunk: AVAudioFrameCount = 24_000
        var inputs: [(file: AVAudioFile, delay: Int64)] = []
        for side in sides {
            guard let file = try? AVAudioFile(forReading: side.url, commonFormat: .pcmFormatFloat32, interleaved: false),
                  file.length > 0 else { continue }
            inputs.append((file, Int64(max(0, side.delay) * DeviceCapture.rate)))
        }
        guard !inputs.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: DeviceCapture.rate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ]
        let out = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let total = inputs.map { $0.delay + $0.file.length }.max() ?? 0
        guard let mixed = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let sum = mixed.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }

        var position: Int64 = 0
        while position < total {
            let count = Int(min(Int64(chunk), total - position))
            for i in 0..<count { sum[i] = 0 }
            for input in inputs {
                // Where this side's audio falls inside the chunk.
                let skip = Int(max(0, min(Int64(count), input.delay - position)))
                let want = count - skip
                guard want > 0, input.file.framePosition < input.file.length else { continue }
                try input.file.read(into: scratch, frameCount: AVAudioFrameCount(want))
                guard let samples = scratch.floatChannelData?[0] else { continue }
                for i in 0..<Int(scratch.frameLength) { sum[skip + i] += samples[i] }
            }
            for i in 0..<count { sum[i] = min(1, max(-1, sum[i])) }
            mixed.frameLength = AVAudioFrameCount(count)
            try out.write(from: mixed)
            position += Int64(count)
        }
    }
}
