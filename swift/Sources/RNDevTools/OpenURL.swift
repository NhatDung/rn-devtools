import AppKit
import Foundation

extension DevtoolsModel {
    /// Handles `rndevtools://open?metro=<url>&device=<id>`, sent by the Metro launcher plugin when
    /// the app's dev menu (or `j` in Metro) asks to open DevTools.
    func handleOpenURL(_ url: URL) async {
        guard url.scheme == "rndevtools" else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        if let metro = value("metro"), let u = URL(string: metro), u.scheme == "http" || u.scheme == "https",
           u.host == "localhost" || u.host == "127.0.0.1" || u.host == "::1" {
            if metro != metroURL && connected { return }
            metroURL = metro
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        if connected { return }

        await refreshTargets()
        if let device = value("device"), !device.isEmpty {
            let matches = targets.filter { $0.id.hasPrefix(device + "-") }
            if matches.count == 1 {
                await connect(matches[0])
                return
            }
        }
        await autoConnectOnLaunch()
    }
}
