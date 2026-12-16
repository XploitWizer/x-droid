import AppKit
import SwiftUI

@main
struct XDroidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("XDroid", id: "main") {
            ContentView()
                .environment(AppModel.shared)
        }
        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let services = FinderServiceProvider()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        MainActor.assumeIsolated { AppModel.shared.start() }
    }

    /// Files dropped on the Dock icon or opened with XDroid are sent to the phone.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { AppModel.shared.quickSend(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// Backs the "Send to Android" item in Finder's right-click menu (declared under NSServices in Info.plist).
final class FinderServiceProvider: NSObject {
    @objc func sendToAndroid(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "No files were selected." as NSString
            return
        }
        MainActor.assumeIsolated {
            NSApp.activate()
            AppModel.shared.quickSend(urls)
        }
    }
}

struct SettingsView: View {
    @AppStorage("quickSendFolder") private var quickSendFolder = "Download"
    @AppStorage("downloadFolder") private var downloadFolder = ""

    var body: some View {
        Form {
            Section {
                TextField("Phone folder", text: $quickSendFolder, prompt: Text("Download"))
            } header: {
                Text("Send to Android")
            } footer: {
                Text("Folder in the phone's internal storage where files go when you use Finder's “Send to Android” or drop files on the XDroid Dock icon.")
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Text(downloadFolder.isEmpty ? "Downloads" : (downloadFolder as NSString).abbreviatingWithTildeInPath)
                    Spacer()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url { downloadFolder = url.path }
                    }
                    if !downloadFolder.isEmpty {
                        Button("Reset") { downloadFolder = "" }
                    }
                }
            } header: {
                Text("Download Folder")
            } footer: {
                Text("Used by the Download button.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
    }
}
