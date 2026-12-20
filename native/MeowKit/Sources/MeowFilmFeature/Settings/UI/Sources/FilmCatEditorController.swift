#if os(iOS)
import UIKit
import UniformTypeIdentifiers
import MeowContracts
import MeowUI
import Foundation
import MeowStorage

@MainActor
final class FilmCatEditorController: SettingsListViewController, UIDocumentPickerDelegate {
    enum Mode {
        case importLocal, edit(FilmCatSource), updateLocal(FilmCatSource)
    }
    let service: FilmSourceService
    let mode: Mode
    let name = filmTextField("名称", id: "film.cat.editor.name")
    let sourceURL = filmTextField("URL", id: "film.cat.editor.url")
    private(set) var file: FilmScriptFileSnapshot?
    private var busy = false
    private var busyRowID: String?
    var onSaved: (() -> Void)?

    init(service: FilmSourceService, mode: Mode, themeProvider: any PageThemeProviding) {
        self.service = service; self.mode = mode
        super.init(themeProvider: themeProvider)
        switch mode {
        case .importLocal: pageTitle = "导入猫源"
        case .edit(let cat): pageTitle = "编辑猫源"; name.text = cat.name; sourceURL.text = cat.sourceUrl
        case .updateLocal(let cat): pageTitle = "更新猫源"; name.text = cat.name
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        sourceURL.keyboardType = .URL
        render()
    }

    private var local: Bool {
        switch mode {
        case .importLocal, .updateLocal: return true
        case .edit(let cat): return cat.sourceType == "local"
        }
    }

    private var importing: Bool { if case .importLocal = mode { return true }; return false }
    private var isUpdatingLocal: Bool { if case .updateLocal = mode { return true }; return false }

    func render() {
        guard isViewLoaded else { return }
        name.isEnabled = !busy; sourceURL.isEnabled = !busy
        var sections: [SettingsListSection] = []
        if isUpdatingLocal {
            // No name field when updating local script.
        } else {
            sections.append(SettingsListSection(id: "name", title: "名称", rows: [
                SettingsListRow(id: "film.cat.editor.name.row", embeddedContent: name),
            ]))
        }
        if !local {
            sections.append(SettingsListSection(id: "url", title: "URL", rows: [
                SettingsListRow(id: "film.cat.editor.url.row", embeddedContent: sourceURL),
            ]))
        }
        if local, importing || isUpdatingLocal {
            sections.append(SettingsListSection(id: "file", title: "文件", rows: [
                SettingsListRow(
                    id: "film.cat.editor.file",
                    title: file?.fileName ?? "选择 .js 文件",
                    accessory: busyAccessory("film.cat.editor.file"),
                    enabled: !busy,
                    action: { [weak self] in self?.chooseFile() }
                ),
            ]))
        }
        sections.append(SettingsListSection(id: "save", rows: [
            SettingsListRow(
                id: "film.cat.editor.save",
                title: "保存",
                accessory: busyAccessory("film.cat.editor.save"),
                enabled: !busy,
                action: { [weak self] in self?.save() }
            ),
        ]))
        applySections(sections)
    }

    private func busyAccessory(_ rowID: String) -> SettingsListRow.Accessory {
        busy && busyRowID == rowID ? .loading(accessibilityLabel: "处理中") : .none
    }

    func chooseFile() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType(filenameExtension: "js") ?? .javaScript], asCopy: true)
        picker.allowsMultipleSelection = false; picker.delegate = self
        presentPageModal(picker)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { dismissPageModal(controller); return }
        dismissPageModal(controller) { [weak self] in self?.readFile(url) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { dismissPageModal(controller) }

    func readFile(_ url: URL) {
        guard !busy else { return }
        busy = true; busyRowID = "film.cat.editor.file"; render()
        runPageTask(
            key: "readFile",
            onFinally: { [weak self] in
                guard let self else { return }
                self.busy = false
                self.busyRowID = nil
                self.render()
            }
        ) { [weak self] in
            let value = try await FilmScriptFileSnapshot.read(url)
            guard let self, !Task.isCancelled else { return }
            self.file = value
            if self.name.text?.isEmpty != false {
                self.name.text = URL(fileURLWithPath: value.fileName).deletingPathExtension().lastPathComponent
            }
        }
    }

    override func pageDidBecomeInactive() {
        onSaved = nil
        if busy {
            busy = false
            busyRowID = nil
            render()
        }
    }

    override func pageDidBecomeHidden() { onSaved = nil }

    func save() {
        guard !busy else { return }
        if importing || isUpdatingLocal, file == nil {
            enqueueError(FilmScriptFileSnapshot.FileError.scriptRequired.localizedDescription)
            return
        }
        commit()
    }

    private func commit() {
        guard !busy else { return }
        view.endEditing(true); busy = true; busyRowID = "film.cat.editor.save"; render()
        let name = name.text ?? "", url = sourceURL.text ?? "", source = file?.source
        Task { [weak self] in
            guard let self else { return }
            do {
                switch mode {
                case .importLocal:
                    guard let source else { throw FilmScriptFileSnapshot.FileError.scriptRequired }
                    _ = try await service.importLocal(name: name, source: source)
                case .edit(let cat): _ = try await service.editCat(cat.installationId, name: name, sourceURL: local ? nil : url)
                case .updateLocal(let cat): _ = try await service.updateCat(cat.installationId, source: source)
                }
                busy = false; busyRowID = nil; render()
                if isPageActive, isPageVisible, let onSaved { onSaved() }
                else { enqueueNotice(title: "已保存") }
            } catch {
                busy = false; busyRowID = nil; render()
                if error is CancellationError || (error as? CancellationErrorRepresentable)?.isCancellationError == true || (error as? FilmSourceError)?.code == "CANCELLED" { return }
                enqueueError(error.localizedDescription)
            }
        }
    }
}
#endif

#if os(iOS)

/// Transient picker bytes only. Saving hands them to the runtime-owned source
/// store; neither this temporary picker URL nor script text enters settings.
struct FilmScriptFileSnapshot: Sendable {
    let fileName: String
    let source: String

    static func read(_ url: URL) async throws -> Self {
        guard url.isFileURL, url.pathExtension.lowercased() == "js" else { throw FileError.scriptRequired }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw FileError.scriptRequired }
        let data = try await ImportedFileReader.read(url)
        guard let source = String(data: data, encoding: .utf8) else { throw FileError.invalidUTF8 }
        return Self(fileName: url.lastPathComponent, source: source)
    }
    enum FileError: Error, LocalizedError {
        case scriptRequired, invalidUTF8
        var errorDescription: String? {
            switch self {
            case .scriptRequired: return "请选择 .js 文件"
            case .invalidUTF8: return "文件不是有效的 UTF-8"
            }
        }
    }
}
#endif
