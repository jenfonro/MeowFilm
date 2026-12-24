#if os(iOS)
import UIKit
import Combine
import MeowStorage
import MeowUI

@MainActor
extension PageViewController {
    func presentNovelExport(_ text: String, name: String, tempRoot: URL) throws {
        guard canPresentPageAlert else { return }
        let root = tempRoot.appendingPathComponent("novel-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let safeName = AppTempDirectory.sanitizedFilename(name, fallback: "novel-export.json")
        let url = root.appendingPathComponent(safeName, isDirectory: false)
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o644))], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        presentExportDocumentPicker(fileURL: url, cleanupDirectoryURL: root)
    }
}
#endif
