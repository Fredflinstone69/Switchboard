import AppKit
import Foundation
import SwitchboardCore
import SwitchboardUI
import SwiftUI

/// Custom macOS application delegate ensuring closing the main window keeps both the
/// Menu Bar Extra and the background `SwitchboardHelper` LaunchAgent alive.
public final class SwitchboardAppDelegate: NSObject, NSApplicationDelegate {
    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApplication.shared.activate(ignoringOtherApps: true)
            for window in sender.windows where window.canBecomeMain {
                window.makeKeyAndOrderFront(nil)
            }
        }
        return true
    }
}

/// Entry point for the native macOS Switchboard application (Main Window + MenuBarExtra).
/// Bootstraps an XPC connection to `com.switchboard.helper` with clean in-process fallback
/// for standalone/dev launches before the LaunchAgent helper is installed.
@main
struct SwitchboardApplication: App {
    @NSApplicationDelegateAdaptor(SwitchboardAppDelegate.self) private var appDelegate

    private let store: SwitchboardStore

    init() {
        let xpcTransport = XPCIPCTransport(machServiceName: SwitchboardConstants.helperMachServiceName)
        let fallbackTransport = InProcessIPCTransport(handler: StandaloneFallbackServiceHandler())
        let client = SwitchboardIPCClient(primary: xpcTransport, fallback: fallbackTransport)
        let store = SwitchboardStore(client: client, pollingIntervalSeconds: 2.0)
        self.store = store
    }

    var body: some Scene {
        WindowGroup("Switchboard", id: "main") {
            MainWindowView(store: store)
                .task {
                    store.startPolling()
                }
        }
        .defaultSize(width: 1120, height: 740)

        MenuBarExtra("Switchboard", systemImage: "cpu") {
            MenuBarView(store: store, mainWindowID: "main")
        }
        .menuBarExtraStyle(.window)
    }
}
