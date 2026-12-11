import Foundation
import Testing
@testable import SwitchboardCore
@testable import SwitchboardVault

private actor EmptyRegistry: EngineRegistryProtocol {
    func register(_ adapter: any EngineAdapter) async {}
    func adapter(for id: EngineID) async -> (any EngineAdapter)? { nil }
    func adapters(forNamespace namespace: String) async -> [any EngineAdapter] { [] }
    func allAdapters(includeTier3: Bool) async -> [any EngineAdapter] { [] }
    func detectAll(includeTier3: Bool) async -> [EngineDetectionResult] { [] }
    func statusAll(includeTier3: Bool) async -> [EngineStatus] { [] }
    func allModels(includeTier3: Bool) async -> [ModelRef] { [] }
    func allLoadedModels(includeTier3: Bool) async -> [RunningModelInfo] { [] }
}

@Suite("SwitchboardVault Scaffold Tests")
struct SwitchboardVaultTests {
    @Test("ModelVaultService adds and lists vault folders")
    func addAndListFolders() async throws {
        let db = try DatabaseManager(inMemory: true)
        let vault = ModelVaultService(database: db, registry: EmptyRegistry())
        let folder = try await vault.addVaultFolder(path: "/tmp/models", sourceKind: .userFolder)
        let folders = try await vault.listVaultFolders()
        #expect(folders.contains(where: { $0.id == folder.id && $0.path == "/tmp/models" }))
    }
}
