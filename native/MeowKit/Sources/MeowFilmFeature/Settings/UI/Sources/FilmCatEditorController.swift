#if os(iOS)
import UIKit
import MeowContracts
import MeowUI
import Foundation
import UniformTypeIdentifiers
import MeowStorage

@MainActor
final class FilmCatEditorController: SettingsFormViewController {
    override var usesFormCardSurface: Bool { false }
    enum Mode {
        case importLocal, importNetwork, edit(FilmCatSource), updateLocal(FilmCatSource)
    }
    let service: FilmSourceService
    let mode: Mode
    var name: SettingsTextField!
    var sourceURL: SettingsTextField!
    private(set) var file: FilmScriptFileSnapshot?
    private var chooseFileButton: UIButton!
    private var saveButton: SettingsActionButton!
    private var initialName = ""
    private var initialURL = ""
    private var busy = false
    private var busyRowID: String?
    var onSaved: (() -> Void)?

    init(service: FilmSourceService, mode: Mode, themeProvider: any PageThemeProviding) {
        self.service = service; self.mode = mode
        super.init(themeProvider: themeProvider)
        switch mode {
        case .importLocal: pageTitle = "导入猫源"
        case .importNetwork: pageTitle = "导入猫源"
        case .edit(let cat): pageTitle = "编辑猫源"; initialName = cat.name; initialURL = cat.sourceUrl ?? ""
        case .updateLocal(let cat): pageTitle = "更新猫源"; initialName = cat.name
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        name = addCapsuleTextField(label: "名称", text: initialName)
        sourceURL = addCapsuleTextField(label: "URL", text: initialURL)
        sourceURL.keyboardType = .URL
        chooseFileButton = addCapsuleActionRow(title: "选择 .js 文件") { [weak self] in self?.chooseFile() }
        saveButton = addPrimaryCapsuleButton(title: "保存", action: { [weak self] in self?.save() })
        render()
    }

    private var local: Bool {
        switch mode {
        case .importLocal, .updateLocal: return true
        case .importNetwork: return false
        case .edit(let cat): return cat.sourceType == "local"
        }
    }

    private var importing: Bool { if case .importLocal = mode { return true }; if case .importNetwork = mode { return true }; return false }
    private var isUpdatingLocal: Bool { if case .updateLocal = mode { return true }; return false }

    func render() {
        saveButton?.isBusy = busy
        name?.superview?.isHidden = isUpdatingLocal
        sourceURL?.superview?.isHidden = local
        chooseFileButton?.isHidden = !(local && importing) && !isUpdatingLocal
    }

    private func busyAccessory(_ rowID: String) -> SettingsListRow.Accessory {
        busy && busyRowID == rowID ? .loading(accessibilityLabel: "处理中") : .none
    }

    func chooseFile() {
        _ = presentImportDocumentPicker(contentTypes: [.javaScript], allowsMultiple: false, onPick: { [weak self] urls in
            guard let url = urls.first else { return }; self?.readFile(url)
        })
    }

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

    func save() {
        guard !busy else { return }
        if (isLocalImport || isUpdatingLocal), file == nil {
            enqueueError(FilmScriptFileSnapshot.FileError.scriptRequired.localizedDescription)
            return
        }
        commit()
    }

    private var isLocalImport: Bool { if case .importLocal = mode { return true }; return false }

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
                case .importNetwork:
                    _ = try await service.importNetwork(name: name, sourceURL: url)
                case .edit(let cat): _ = try await service.editCat(cat.installationId, name: name, sourceURL: local ? nil : url)
                case .updateLocal(let cat): _ = try await service.updateCat(cat.installationId, source: source)
                }
                busy = false; busyRowID = nil; render()
                if let onSaved { onSaved() }
                else if navigationController?.topViewController === self {
                    navigationController?.popViewController(animated: true)
                }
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
