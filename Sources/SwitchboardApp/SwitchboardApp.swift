import Foundation
import SwitchboardCore
import SwitchboardUI
import SwiftUI

/// Entry point for the native macOS Switchboard application (MenuBarExtra + Main Window).
/// Connects to `SwitchboardHelper` via XPC (`com.switchboard.helper`).
/// Owned by the `ui` worker (alongside `Sources/SwitchboardUI/`).
@main
struct SwitchboardApplication: App {
    private let appState = SwitchboardAppState(transport: XPCIPCTransport())

    var body: some Scene {
        WindowGroup("Switchboard") {
            SwitchboardMainView(state: appState)
        }

        MenuBarExtra("Switchboard", systemImage: "switch.2") {
            SwitchboardMenuBarView(state: appState)
        }
        .menuBarExtraStyle(.window)
    }
}
