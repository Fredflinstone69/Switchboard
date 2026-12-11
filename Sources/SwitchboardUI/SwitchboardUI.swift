import Foundation
import SwitchboardCore
import SwiftUI

/// Compatibility aliases preserving scaffold symbol names alongside `SwitchboardStore`,
/// `MainWindowView`, and `MenuBarView`.
public typealias SwitchboardAppState = SwitchboardStore

public struct SwitchboardMainView: View {
    private let store: SwitchboardStore

    public init(state: SwitchboardStore) {
        self.store = state
    }

    public var body: some View {
        MainWindowView(store: store)
    }
}

public struct SwitchboardMenuBarView: View {
    private let store: SwitchboardStore

    public init(state: SwitchboardStore) {
        self.store = state
    }

    public var body: some View {
        MenuBarView(store: store)
    }
}
