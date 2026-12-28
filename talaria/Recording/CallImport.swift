#if targetEnvironment(macCatalyst)
import Foundation
import os

/// The Mac side of call recording. The menu bar recorder (the TalariaRecorder target, embedded in
/// this app) captures calls and leaves each finished file in a folder; this takes them into the
/// recordings library and sends them to Speakr.
@MainActor
enum CallImport {
    private static let log = Logger(subsystem: "com.sainaney.talaria", category: "call-import")

    /// Must match `CallRecorder.incomingDirectory` in the recorder. Neither app is sandboxed, so
    /// both see the same Application Support folder.
    static func incomingDirectory() -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("com.sainaney.talaria/IncomingCalls", isDirectory: true)
    }

    /// Put the recorder in the menu bar. Opening it again while it runs does nothing.
    static func launchRecorder() {
        let app = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TalariaRecorder.app")
        guard FileManager.default.fileExists(atPath: app.path) else {
            log.error("recorder missing from the app bundle")
            return
        }
        // UIKit cannot launch another app by path. AppKit is loaded in every Catalyst process,
        // so NSWorkspace is reached by name.
        guard let workspaceClass = NSClassFromString("NSWorkspace") as? NSObject.Type,
              let workspace = workspaceClass.perform(NSSelectorFromString("sharedWorkspace"))?.takeUnretainedValue() as? NSObject,
              let configClass = NSClassFromString("NSWorkspaceOpenConfiguration") as? NSObject.Type else { return }
        let config = configClass.init()
        config.setValue(false, forKey: "activates")
        let open = NSSelectorFromString("openApplicationAtURL:configuration:completionHandler:")
        guard workspace.responds(to: open) else { return }
        typealias Open = @convention(c) (NSObject, Selector, NSURL, NSObject, AnyObject?) -> Void
        let call = unsafeBitCast(workspace.method(for: open), to: Open.self)
        call(workspace, open, app as NSURL, config, nil)
    }

    /// Move finished calls into the library and send them to Speakr when it is set up.
    static func importPending() {
        let incoming = incomingDirectory()
        let files = ((try? FileManager.default.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "m4a" }
        guard !files.isEmpty else { return }
        let library = RecordingLibrary.shared
        var names: [String] = []
        for file in files {
            let target = RecordingLibrary.directory().appendingPathComponent(file.lastPathComponent)
            do {
                try FileManager.default.moveItem(at: file, to: target)
                names.append(target.lastPathComponent)
            } catch {
                log.error("import \(file.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        for name in names { library.rename(name, to: "Call") }
        library.refresh()
        guard let client = ServerSettings().speakr else { return }
        for item in library.items where names.contains(item.name) {
            library.send(item, client: client)
        }
        log.info("imported \(names.count) call(s)")
    }
}
#endif
