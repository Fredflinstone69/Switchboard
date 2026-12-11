import Foundation
import Observation
import SwitchboardCore
import SwiftUI

/// Main observable state container for Switchboard's MenuBarExtra and Main Window.
/// Communicates exclusively through `SwitchboardIPCTransport` (XPC to `SwitchboardHelper`,
/// or `InProcessIPCTransport` in tests / standalone SwiftPM runs).
/// Owned by the `ui` worker.
@Observable
@MainActor
public final class SwitchboardAppState {
    public var snapshot: DashboardSnapshot?
    public var isRefreshing = false
    public var lastErrorMessage: String?

    private let transport: any SwitchboardIPCTransport

    public init(transport: any SwitchboardIPCTransport) {
        self.transport = transport
    }

    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            snapshot = try await transport.fetchSnapshot()
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func freeRAMNow() async {
        do {
            _ = try await transport.sendMemory(.freeRAMNow(includeObserved: false))
            await refresh()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }
}

/// Placeholder main window view expanded by the `ui` worker.
public struct SwitchboardMainView: View {
    @Bindable private var state: SwitchboardAppState

    public init(state: SwitchboardAppState) {
        self.state = state
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("Switchboard")
                    .font(.largeTitle.bold())
                if let snapshot = state.snapshot {
                    Text("\(snapshot.engines.count) engines • Router \(snapshot.routerStatus.isRunning ? "ON" : "OFF")")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Connecting to SwitchboardHelper...")
                        .foregroundStyle(.secondary)
                }
                if let err = state.lastErrorMessage {
                    Text(err).foregroundStyle(.red).font(.caption)
                }
            }
            .padding(24)
            .frame(minWidth: 720, minHeight: 480)
            .task {
                await state.refresh()
            }
        }
    }
}

/// Placeholder menu bar popover view expanded by the `ui` worker.
public struct SwitchboardMenuBarView: View {
    @Bindable private var state: SwitchboardAppState

    public init(state: SwitchboardAppState) {
        self.state = state
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Switchboard").font(.headline)
            if let snapshot = state.snapshot {
                Text("Engines: \(snapshot.engines.count)")
                Text("Router: \(snapshot.routerStatus.baseURLString)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            Button("Refresh") {
                Task { await state.refresh() }
            }
            Button("Free RAM Now") {
                Task { await state.freeRAMNow() }
            }
        }
        .padding(12)
        .frame(width: 280)
    }
}
