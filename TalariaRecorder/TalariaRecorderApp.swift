import SwiftUI

/// Talaria's menu bar call recorder. It ships inside the Mac app, which starts it at launch.
@main
struct TalariaRecorderApp: App {
    @State private var recorder = CallRecorder()

    var body: some Scene {
        MenuBarExtra {
            RecorderPanel(recorder: recorder)
        } label: {
            if recorder.phase == .recording {
                Image(systemName: "record.circle.fill")
                Text(recorder.elapsedText)
            } else {
                Image(systemName: "waveform.circle")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
