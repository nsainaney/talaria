import AVFoundation
import CoreAudio
import Foundation
import os

/// The loudest moment since the meter was last read, shared between the audio queue and the UI.
final class LevelMeter: Sendable {
    private let peak = OSAllocatedUnfairLock<Float>(initialState: 0)

    func push(_ rms: Float) { peak.withLock { $0 = max($0, rms) } }

    /// 0…1 on a decibel scale (-55 dB and below is 0), then reset.
    func take() -> Float {
        let rms = peak.withLock { v -> Float in let r = v; v = 0; return r }
        guard rms > 0 else { return 0 }
        return min(1, max(0, (20 * log10(rms) + 55) / 55))
    }
}

/// Records one input device (a microphone, or the system tap's device) to a mono 24 kHz file.
/// The device's rate can change mid-call, e.g. when a Bluetooth headset switches to its call
/// profile, so every block is resampled from whatever rate the device reports at that moment.
final class DeviceCapture: @unchecked Sendable {
    static let rate: Double = 24_000
    static let format = AVAudioFormat(commonFormatFloat32Mono: rate)

    let meter = LevelMeter()
    let url: URL
    /// When the first audio arrived, in seconds of host time; used to line the two sides up.
    private(set) var firstSampleTime: Double?

    private let deviceID: AudioObjectID
    private let fallbackRate: () -> Double
    private let queue: DispatchQueue
    private var file: AVAudioFile?
    private var procID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var converterRate: Double = 0
    private let log = Logger(subsystem: "com.sainaney.talaria.recorder", category: "capture")

    init(deviceID: AudioObjectID, url: URL, label: String, fallbackRate: @escaping () -> Double = { 0 }) throws {
        self.deviceID = deviceID
        self.url = url
        self.fallbackRate = fallbackRate
        queue = DispatchQueue(label: "com.sainaney.talaria.recorder.\(label)", qos: .userInitiated)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func start() throws {
        try AudioError.check(AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, queue) { [weak self] _, input, inputTime, _, _ in
            self?.handle(input, hostTime: inputTime.pointee.mHostTime)
        }, "Opening the device")
        let status = AudioDeviceStart(deviceID, procID)
        if status != noErr {
            if let procID { AudioDeviceDestroyIOProcID(deviceID, procID) }
            procID = nil
            throw AudioError(what: "Starting the device", status: status)
        }
    }

    /// Stops the device and closes the file.
    func stop() {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        procID = nil
        queue.sync { file = nil; converter = nil }
    }

    // Runs on `queue`.
    private func handle(_ list: UnsafePointer<AudioBufferList>, hostTime: UInt64) {
        guard let file else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))

        // Devices hand over 32-bit float samples. Mix the first two channels down to mono.
        var channels: [(UnsafePointer<Float>, stride: Int, frames: Int)] = []
        for b in buffers {
            let n = Int(b.mNumberChannels)
            guard n > 0, let data = b.mData else { continue }
            let frames = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * n)
            let samples = UnsafePointer(data.assumingMemoryBound(to: Float.self))
            for c in 0..<n where channels.count < 2 { channels.append((samples + c, n, frames)) }
        }
        guard let frames = channels.map(\.frames).min(), frames > 0 else { return }

        var rate = AudioDevices.sampleRate(deviceID)
        if rate <= 0 { rate = fallbackRate() }
        guard rate > 0, let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let inBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames)),
              let mono = inBuffer.floatChannelData?[0] else { return }
        inBuffer.frameLength = AVAudioFrameCount(frames)
        let gain = 1 / Float(channels.count)
        var sumSquares: Float = 0
        for i in 0..<frames {
            var v: Float = 0
            for ch in channels { v += ch.0[i * ch.stride] }
            v *= gain
            mono[i] = v
            sumSquares += v * v
        }
        meter.push((sumSquares / Float(frames)).squareRoot())

        if firstSampleTime == nil { firstSampleTime = Self.seconds(hostTime: hostTime) }

        if converter == nil || converterRate != rate {
            if converterRate != 0 { log.info("device rate changed \(self.converterRate) -> \(rate)") }
            converter = AVAudioConverter(from: source, to: Self.format)
            converterRate = rate
        }
        guard let converter,
              let out = AVAudioPCMBuffer(pcmFormat: Self.format,
                                         frameCapacity: AVAudioFrameCount(Double(frames) * Self.rate / rate) + 64) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return inBuffer
        }
        if let error { log.error("resample: \(error.localizedDescription, privacy: .public)"); return }
        guard out.frameLength > 0 else { return }
        do { try file.write(from: out) } catch { log.error("write: \(error.localizedDescription, privacy: .public)") }
    }

    private static let timebase: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return t
    }()

    private static func seconds(hostTime: UInt64) -> Double {
        let t = hostTime == 0 ? mach_absolute_time() : hostTime
        return Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
}

extension AVAudioFormat {
    convenience init(commonFormatFloat32Mono rate: Double) {
        self.init(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    }
}
