import SwiftUI

/// The panel under the menu bar icon.
struct RecorderPanel: View {
    @Bindable var recorder: CallRecorder

    private var recording: Bool { recorder.phase == .recording }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Call recorder").font(.headline)
                Spacer()
                if recording {
                    Label(recorder.elapsedText, systemImage: "record.circle.fill")
                        .monospacedDigit()
                        .foregroundStyle(.red)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Input").foregroundStyle(.secondary)
                    Picker("Input", selection: $recorder.inputUID) {
                        Text("System default (\(recorder.defaultInputName))").tag("")
                        Divider()
                        ForEach(recorder.inputs) { Text($0.name).tag($0.uid) }
                        if let missing = recorder.missingName(recorder.inputUID) {
                            Text("\(missing) (not connected)").tag(recorder.inputUID)
                        }
                    }
                }
                GridRow {
                    Text("Output").foregroundStyle(.secondary)
                    Picker("Output", selection: $recorder.outputUID) {
                        Text("System default (\(recorder.defaultOutputName))").tag("")
                        Divider()
                        ForEach(recorder.outputs) { Text($0.name).tag($0.uid) }
                        if let missing = recorder.missingName(recorder.outputUID) {
                            Text("\(missing) (not connected)").tag(recorder.outputUID)
                        }
                    }
                }
            }
            .labelsHidden()
            .disabled(recorder.phase != .idle)

            VStack(alignment: .leading, spacing: 6) {
                LevelBars(title: "You", levels: recorder.micLevels, color: .blue, active: recording)
                LevelBars(title: "Call", levels: recorder.callLevels, color: .green, active: recording)
            }

            if recording, recorder.micSilent {
                hint("Nothing from the microphone yet. Check the input above, or that the headset is not muted.")
            }
            if recording, recorder.callSilent {
                hint("Nothing from the Mac yet. If you can hear the call, allow Talaria Recorder under System Settings › Privacy & Security › Screen & System Audio Recording › System Audio Recording Only.")
            }

            switch recorder.phase {
            case .idle:
                Button { Task { await recorder.start() } } label: {
                    Label("Record call", systemImage: "record.circle").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            case .recording:
                Button { Task { await recorder.stop() } } label: {
                    Label("Stop and save", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .tint(.red)
                .buttonStyle(.borderedProminent)
            case .saving:
                HStack { ProgressView().controlSize(.small); Text("Saving…").foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity)
            }

            if let message = recorder.message {
                hint(message)
            }

            Divider()
            HStack {
                Button("Open Talaria") { recorder.openTalaria() }
                Spacer()
                Button("Quit") {
                    Task {
                        await recorder.stop()
                        NSApplication.shared.terminate(nil)
                    }
                }
            }
            .buttonStyle(.link)
        }
        .padding(14)
        .frame(width: 330)
        .onAppear { if recorder.phase == .idle { recorder.refreshDevices() } }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// A scrolling strip of loudness bars, newest on the right.
struct LevelBars: View {
    let title: String
    let levels: [Float]
    let color: Color
    let active: Bool

    private let height: CGFloat = 26

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
            HStack(alignment: .center, spacing: 2) {
                ForEach(levels.indices, id: \.self) { i in
                    Capsule()
                        .fill(active ? color : Color.secondary.opacity(0.35))
                        .frame(height: max(2, CGFloat(levels[i]) * height))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: height)
        }
        .accessibilityElement()
        .accessibilityLabel("\(title) level")
        .accessibilityValue(active ? "\(Int((levels.last ?? 0) * 100)) percent" : "not recording")
    }
}
