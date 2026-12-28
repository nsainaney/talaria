import CoreAudio
import Foundation

/// Everything the Mac is playing, exposed as an input device that can be recorded.
/// A Core Audio process tap sits on the output; a private aggregate device carries the tap.
final class SystemTap {
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    private(set) var deviceID = AudioObjectID(kAudioObjectUnknown)

    /// `outputUID` nil taps all sound whatever device it plays on; otherwise only what goes to that device.
    init(outputUID: String?) throws {
        let tap: CATapDescription
        if let outputUID {
            tap = CATapDescription(excludingProcesses: [], deviceUID: outputUID, stream: 0)
        } else {
            tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        tap.uuid = UUID()
        tap.name = "Talaria call tap"
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        try AudioError.check(AudioHardwareCreateProcessTap(tap, &tapID), "Tapping the Mac's sound")

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Talaria call capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [Any](),
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tap.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        let status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &deviceID)
        if status != noErr {
            AudioHardwareDestroyProcessTap(tapID)
            throw AudioError(what: "Creating the capture device", status: status)
        }
    }

    /// The tap's own sample rate, for when the aggregate device does not report one.
    var tapSampleRate: Double {
        var addr = AudioDevices.address(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &format) == noErr else { return 0 }
        return format.mSampleRate
    }

    func dispose() {
        if deviceID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(deviceID); deviceID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }

    deinit { dispose() }
}
