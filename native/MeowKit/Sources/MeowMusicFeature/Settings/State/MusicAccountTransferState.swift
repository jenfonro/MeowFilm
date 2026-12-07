#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowStorage
import MeowUI
import Foundation
import Combine

private final class MusicAccountExportStagingFile {
    let directory: URL
    init(directory: URL) { self.directory = directory }
    func remove() throws {
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }
    deinit { try? remove() }
}

/// Page lifetime only. Secrets remain in the dedicated payload and the native owner plan.
@MainActor
final class MusicAccountTransferState: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var summary: MusicAccountImportSummary?
    let service: MusicAccountTransferService?
    private let tempRoot: URL
    private let owner: MusicViewModel
    private var active = false
    private var task: Task<Void, Never>?
    private(set) var plan: MusicAccountImportPlan?
    private var committing = false
    private var stagingFile: MusicAccountExportStagingFile?
    var confirm: ((MusicAccountImportPlan) -> Void)?
    var exported: ((URL) -> Void)?
    var result: ((String) -> Void)?

    init(owner: MusicViewModel, tempRoot: URL) {
        self.owner = owner
        service = owner.accountTransfers
        self.tempRoot = tempRoot
    }
    var canTransfer: Bool { active && !owner.isClosed && service != nil }
    func start() { active = true }
    func reconcileAccess() {
        guard active, owner.isClosed else { return }
        selectionCancelled()
    }
    private func current(_ account: [MusicAccountPlatform: MusicAccountSnapshot]) -> Bool {
        canTransfer && owner.accountSnapshots == account && busy && !Task.isCancelled
    }
    func beginSelection() -> Bool {
        guard canTransfer, !busy else { return false }
        busy = true; summary = nil
        return true
    }
    func importFile(_ url: URL) {
        guard busy, let service else { return }
        let account = owner.accountSnapshots
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let bytes = try await ImportedFileReader.read(url)
                guard current(account), task == work else { return }
                let next = try await service.prepareAccountImport(bytes)
                guard current(account), task == work else { return }
                plan = next
                if next.conflicts.isEmpty { commit(.overwrite) }
                else { confirm?(next) }
            } catch {
                guard current(account), task == work else { return }
                busy = false; result?(Self.message(error))
            }
        }
        task = work
    }
    func commit(_ policy: MusicAccountConflictResolution) {
        guard let plan, let service, !committing else { return }
        committing = true
        let account = owner.accountSnapshots
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self, current(account), task == work else { return }
            let report: MusicAccountImportSummary
            do {
                let receipt = try await service.executeAccountImport(plan, resolution: policy)
                var summary = MusicAccountImportSummary()
                summary.imported = receipt.imported; summary.skipped = receipt.skipped
                report = summary
            } catch {
                guard current(account), task == work else { return }
                committing = false; busy = false; result?(Self.message(error)); return
            }
            guard current(account), task == work else { return }
            self.plan = nil; committing = false; busy = false; summary = report
            result?(report.message)
        }
        task = work
    }
    func exportFile() {
        guard beginSelection(), let service else { return }
        let account = owner.accountSnapshots
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let payload = try await service.exportAccountDocument()
                guard current(account), task == work else { return }
                let url = try makeTemporaryFile(payload)
                guard current(account), task == work else { cleanupExport(); return }
                exported?(url)
            } catch {
                guard current(account), task == work else { return }
                cleanupExport(); busy = false; result?(Self.message(error))
            }
        }
        task = work
    }
    private func makeTemporaryFile(_ payload: Data) throws -> URL {
        cleanupExport()
        guard stagingFile == nil else { throw MusicAccountTransferError.fileOperation }
        let root = tempRoot
        let directory = root.appendingPathComponent("music-account-export-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete])
            stagingFile = MusicAccountExportStagingFile(directory: directory)
            let file = directory.appendingPathComponent("meowfilm-music-accounts.json")
            try payload.write(to: file, options: [.atomic, .completeFileProtection])
            return file
        } catch { cleanupExport(); throw MusicAccountTransferError.fileOperation }
    }
    func selectionCancelled() {
        task = nil
        plan = nil; committing = false; busy = false; summary = nil; cleanupExport()
    }
    func exportFinished() {
        cleanupExport(); busy = false
        if stagingFile != nil { result?(MusicAccountTransferError.fileOperation.localizedDescription) }
    }
    private func cleanupExport() {
        if let stagingFile {
            do {
                try stagingFile.remove()
                self.stagingFile = nil
            } catch {
                // Retain ownership for the next cleanup attempt. Never delete destination URLs.
            }
        }
    }
    func close() { active = false; selectionCancelled() }
    private static func message(_ error: Error) -> String {
        if let error = error as? MusicAccountTransferError { return error.localizedDescription }
        if let error = error as? ImportedFileError { return error.localizedDescription }
        if let error = error as? MusicServiceError { return error.message(operation: "账号导入导出") }
        return MusicAccountTransferError.fileOperation.localizedDescription
    }
    deinit {
        task?.cancel()
    }
}
#endif
