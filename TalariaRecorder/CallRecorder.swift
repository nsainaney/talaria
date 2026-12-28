import AppKit
import AVFoundation
import Foundation
import Observation
import os

/// Records a call on this Mac: the chosen microphone plus what the Mac plays, mixed into one
/// file that the Talaria app picks up and sends to Speakr.
@Observable @MainActor
final class CallRecorder {
    enum Phase { case idle, recording, saving }

    static let barCount = 40
    private static let inputKey = "recorder.inputUID"
    private static let outputKey = "recorder.outputUID"
    private static let namesKey = "recorder.deviceNames"

    private(set) var phase: Phase = .idle
    private(set) var message: String?
    private(set) var devices: [AudioDevice] = []
    private(set) var defaultInputName = ""
    private(set) var defaultOutputName = ""
    /// Recent loudness of each side, oldest first, 0…1.
    private(set) var micLevels = [Float](repeating: 0, count: barCount)
    private(set) var callLevels = [Float](repeating: 0, count: barCount)
    /// Elapsed time as text; changes once a second so the menu bar is not redrawn more often.
    private(set) var elapsedText = "00:00"
    /// Neither side has made a sound a few seconds in.
    private(set) var micSilent = false
    private(set) var callSilent = false

    /// Device UIDs; empty follows System Settings › Sound.
    var inputUID: String { didSet { remember(inputUID, key: Self.inputKey) } }
    var outputUID: String { didSet { remember(outputUID, key: Self.outputKey) } }

    @ObservationIgnored private var names: [String: String]
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "com.sainaney.talaria.recorder", category: "recorder")

    private struct Session {
        let directory: URL
        let tap: SystemTap
        let mic: DeviceCapture
        let call: DeviceCapture
        let startedAt: Date
    }

    init() {
        inputUID = UserDefaults.standard.string(forKey: Self.inputKey) ?? ""
        outputUID = UserDefaults.standard.string(forKey: Self.outputKey) ?? ""
        names = UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        refreshDevices()
    }

    var inputs: [AudioDevice] { devices.filter(\.hasInput) }
    var outputs: [AudioDevice] { devices.filter(\.hasOutput) }

    /// A chosen device that is not connected right now, so the picker can still show it.
    func missingName(_ uid: String) -> String? {
        guard !uid.isEmpty, !devices.contains(where: { $0.uid == uid }) else { return nil }
        return names[uid] ?? "Saved device"
    }

    func refreshDevices() {
        devices = AudioDevices.all()
        defaultInputName = name(of: AudioDevices.systemDefault(input: true))
        defaultOutputName = name(of: AudioDevices.systemDefault(input: false))
    }

    private func name(of id: AudioObjectID?) -> String {
        devices.first { $0.id == id }?.name ?? "none"
    }

    private func remember(_ uid: String, key: String) {
        UserDefaults.standard.set(uid, forKey: key)
        if let d = devices.first(where: { $0.uid == uid }) {
            names[uid] = d.name
            UserDefaults.standard.set(names, forKey: Self.namesKey)
        }
    }

    // MARK: Recording

    func start() async {
        guard phase == .idle else { return }
        message = nil
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            message = "Talaria Recorder needs the microphone. Allow it in System Settings › Privacy & Security › Microphone."
            return
        }
        guard phase == .idle else { return }
        refreshDevices()
        let chosenMic = inputs.first { $0.uid == inputUID }?.id
        guard let mic = chosenMic ?? AudioDevices.systemDefault(input: true) else {
            message = "No microphone found."
            return
        }
        // A chosen output that is not connected falls back to everything the Mac plays.
        let output = outputs.contains { $0.uid == outputUID } ? outputUID : nil

        let directory = Self.workDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let tap = try SystemTap(outputUID: output)
            let callCapture = try DeviceCapture(deviceID: tap.deviceID, url: directory.appendingPathComponent("call.caf"),
                                                label: "call", fallbackRate: { tap.tapSampleRate })
            let micCapture = try DeviceCapture(deviceID: mic, url: directory.appendingPathComponent("mic.caf"), label: "mic")
            try callCapture.start()
            do { try micCapture.start() } catch { callCapture.stop(); throw error }
            session = Session(directory: directory, tap: tap, mic: micCapture, call: callCapture, startedAt: Date())
            phase = .recording
            log.info("recording: mic \(mic), output \(output ?? "all", privacy: .public)")
            startTicker()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            message = error.localizedDescription
            log.error("start failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() async {
        guard phase == .recording, let s = session else { return }
        session = nil
        ticker?.cancel()
        phase = .saving
        s.mic.stop()
        s.call.stop()
        s.tap.dispose()

        let start = [s.mic.firstSampleTime, s.call.firstSampleTime].compactMap { $0 }.min() ?? 0
        let sides = [s.mic, s.call].map { CallMixer.Side(url: $0.url, delay: ($0.firstSampleTime ?? start) - start) }
        let name = Self.fileName(s.startedAt)
        let directory = s.directory
        do {
            try await Task.detached(priority: .userInitiated) {
                let mixed = directory.appendingPathComponent(name)
                try CallMixer.mix(sides, to: mixed)
                let incoming = CallRecorder.incomingDirectory()
                try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: mixed, to: incoming.appendingPathComponent(name))
            }.value
            try? FileManager.default.removeItem(at: directory)
            handOff()
        } catch {
            message = "Could not save the call: \(error.localizedDescription) The raw audio is kept in \(directory.path)."
            log.error("save failed: \(error.localizedDescription, privacy: .public)")
        }
        micLevels = [Float](repeating: 0, count: Self.barCount)
        callLevels = micLevels
        micSilent = false
        callSilent = false
        phase = .idle
    }

    /// Ask the Talaria app to take the finished call in, without bringing it to the front.
    private func handOff() {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.open(Self.importURL, configuration: config) { [weak self] _, error in
            Task { @MainActor in
                self?.message = error == nil ? "Saved. It is in Talaria's Inbox."
                                             : "Saved. Open Talaria to send it to Speakr."
            }
        }
    }

    func openTalaria() {
        NSWorkspace.shared.open(Self.importURL)
    }

    private func startTicker() {
        elapsedText = "00:00"
        ticker = Task { [weak self] in
            var heardMic = false, heardCall = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(70))
                guard let self, let s = self.session else { return }
                let mic = s.mic.meter.take(), call = s.call.meter.take()
                self.micLevels = Array(self.micLevels.dropFirst()) + [mic]
                self.callLevels = Array(self.callLevels.dropFirst()) + [call]
                heardMic = heardMic || mic > 0.05
                heardCall = heardCall || call > 0.05
                let elapsed = Date().timeIntervalSince(s.startedAt)
                let late = elapsed > 5
                if self.micSilent != (late && !heardMic) { self.micSilent = late && !heardMic }
                if self.callSilent != (late && !heardCall) { self.callSilent = late && !heardCall }
                let text = Self.stamp(elapsed)
                if text != self.elapsedText { self.elapsedText = text }
            }
        }
    }

    // MARK: Files

    static let importURL = URL(string: "talaria://import-calls")!

    private static func supportDirectory() -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("com.sainaney.talaria", isDirectory: true)
    }

    /// Finished calls wait here for the Talaria app; it must match `CallImport.incomingDirectory` there.
    nonisolated static func incomingDirectory() -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("com.sainaney.talaria/IncomingCalls", isDirectory: true)
    }

    private static func workDirectory() -> URL {
        supportDirectory().appendingPathComponent("CallCapture", isDirectory: true)
    }

    private static func fileName(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Call \(f.string(from: date)).m4a"
    }

    static func stamp(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }
}
