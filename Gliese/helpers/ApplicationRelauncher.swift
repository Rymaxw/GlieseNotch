import AppKit

enum ApplicationRelauncher {
    static func restart() {
        let workspace = NSWorkspace.shared
        let appURL: URL
        if Bundle.main.bundleURL.pathExtension == "app" {
            appURL = Bundle.main.bundleURL
        } else if let bundleIdentifier = Bundle.main.bundleIdentifier,
                  let resolved = workspace.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            appURL = resolved
        } else {
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true

        workspace.openApplication(at: appURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}
