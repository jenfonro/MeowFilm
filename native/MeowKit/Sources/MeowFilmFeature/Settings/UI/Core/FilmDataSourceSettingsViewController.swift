#if os(iOS)
import UIKit
import MeowRuntime
import MeowUI

public enum FilmDoubanDataRoute: String, CaseIterable {
    case direct, cors, cdnTX, cdnAli, custom
    public var title: String {
        switch self {
        case .direct: return "无"
        case .cors: return "Cors Proxy By Zwei"
        case .cdnTX: return "豆瓣 CDN By CMLiussss（腾讯云）"
        case .cdnAli: return "豆瓣 CDN By CMLiussss（阿里云）"
        case .custom: return "自定义代理"
        }
    }
    public var addresses: (api: String, search: String, proxy: String)? {
        switch self {
        case .direct: return ("https://m.douban.com", "https://search.douban.com", "")
        case .cors: return ("https://m.douban.com", "https://search.douban.com", "https://ciao-cors.is-an.org/")
        case .cdnTX: return ("https://m.douban.cmliussss.net", "https://search.douban.com", "")
        case .cdnAli: return ("https://m.douban.cmliussss.com", "https://search.douban.com", "")
        case .custom: return nil
        }
    }
}

public enum FilmDoubanImageRoute: String, CaseIterable {
    case direct, cdnTX, cdnAli, custom
    public var title: String {
        switch self {
        case .direct: return "无"
        case .cdnTX: return "豆瓣 CDN By CMLiussss（腾讯云）"
        case .cdnAli: return "豆瓣 CDN By CMLiussss（阿里云）"
        case .custom: return "自定义代理"
        }
    }
    public var base: String? {
        switch self {
        case .direct: return "https://img3.doubanio.com"
        case .cdnTX: return "https://img.doubanio.cmliussss.net"
        case .cdnAli: return "https://img.doubanio.cmliussss.com"
        case .custom: return nil
        }
    }
}

@MainActor
public final class FilmDataSourceSettingsViewController: SettingsListViewController {
    private let tmdb: FilmTMDBService
    private let douban: FilmDoubanSettingsService
    private let onTMDBChanged: @MainActor () -> Void
    private var tmdbSaved: FilmTMDBSettings?
    private var doubanSaved: FilmDoubanSettings?
    private var tmdbBusy = false, doubanBusy = false
    private var tmdbSaving = false, doubanSaving = false
    private var tmdbApiBase = "", tmdbImageBase = "", tmdbApiToken = "", tmdbLanguage = "", tmdbRegion = ""
    private var tmdbIncludeAdult = false
    private var doubanDataRoute: FilmDoubanDataRoute = .direct
    private var doubanImageRoute: FilmDoubanImageRoute = .direct
    private var doubanApiProxy = "", doubanImageProxy = "", doubanCookie = ""
    private let provider = SettingsSegmentedControl(items: ["TMDB", "豆瓣"])
    private lazy var api = field("TMDB 数据代理地址", id: "film.tmdb.apiBase") { [weak self] in self?.tmdbApiBase = $0 }
    private lazy var images = field("TMDB 图片代理地址", id: "film.tmdb.imageBase") { [weak self] in self?.tmdbImageBase = $0 }
    private lazy var token = field("TMDB API TOKEN", id: "film.tmdb.apiToken") { [weak self] in self?.tmdbApiToken = $0 }
    private lazy var language = field("语言", id: "film.tmdb.language") { [weak self] in self?.tmdbLanguage = $0 }
    private lazy var region = field("地区", id: "film.tmdb.region") { [weak self] in self?.tmdbRegion = $0 }
    private lazy var cookie = field("豆瓣搜索 Cookie", id: "film.douban.cookie") { [weak self] in self?.doubanCookie = $0 }
    private lazy var dataProxy = field("豆瓣代理地址", id: "film.douban.apiProxy") { [weak self] in self?.doubanApiProxy = $0 }
    private lazy var imageProxy = field("豆瓣图片代理地址", id: "film.douban.imageProxy") { [weak self] in self?.doubanImageProxy = $0 }

    public init(tmdb: FilmTMDBService, douban: FilmDoubanSettingsService, onTMDBChanged: @escaping @MainActor () -> Void, themeProvider: any PageThemeProviding) {
        self.tmdb = tmdb; self.douban = douban; self.onTMDBChanged = onTMDBChanged
        super.init(themeProvider: themeProvider)
        pageTitle = "刮削设置"
    }
    public override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "film.dataSources.settings"
        table.accessibilityIdentifier = "film.dataSources.form"
        provider.style = .accentPill; provider.selectedSegmentIndex = 0
        provider.accessibilityIdentifier = "film.dataSources.provider"
        provider.accessibilityLabel = "数据源"
        provider.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.view.endEditing(true); self.render(); self.loadSelectedProvider()
        }, for: .valueChanged)
        for input in [api, images, dataProxy, imageProxy] { input.keyboardType = .URL }
        for input in [token, cookie, language, region] { input.keyboardType = .asciiCapable }
        render()
    }
    public override func pageDidBecomeActive() { render(); loadSelectedProvider() }
    public override func pageDidBecomeInactive() {
        if tmdbSaving || doubanSaving { tmdbSaving = false; doubanSaving = false; render() }
    }

    private func field(_ title: String, id: String, change: @escaping (String) -> Void) -> SettingsTextField {
        let input = filmTextField(title, id: id)
        input.addAction(UIAction { [weak input] _ in change(input?.text ?? "") }, for: .editingChanged)
        return input
    }
    private func loadSelectedProvider() {
        let isTMDB = provider.selectedSegmentIndex == 0
        runPageTask(key: "loadDataSourceSettings") { [weak self] in
            guard let self else { return }
            do {
                if isTMDB { try await self.loadTMDB() } else { try await self.loadDouban() }
                self.render()
            } catch is CancellationError { } catch {
                guard self.isPageActive else { return }
                self.enqueueError(error.localizedDescription)
            }
        }
    }
    private func render() {
        guard isViewLoaded else { return }
        for (input, value) in [(api, tmdbApiBase), (images, tmdbImageBase), (token, tmdbApiToken),
                               (language, tmdbLanguage), (region, tmdbRegion), (cookie, doubanCookie),
                               (dataProxy, doubanApiProxy), (imageProxy, doubanImageProxy)] {
            if !input.isFirstResponder, input.text != value { input.text = value }
        }
        let isTMDB = provider.selectedSegmentIndex == 0
        let enabled = isTMDB
            ? tmdbSaved != nil && !tmdbBusy && !tmdbSaving
            : doubanSaved != nil && !doubanBusy && !doubanSaving
        var sections = [SettingsListSection(id: "provider", rows: [SettingsListRow(id: "film.dataSources.provider.row", embeddedContent: provider)])]
        func inputSection(_ title: String, _ input: SettingsTextField) -> SettingsListSection {
            input.isEnabled = enabled
            return SettingsListSection(id: input.accessibilityIdentifier!, title: title,
                rows: [SettingsListRow(id: input.accessibilityIdentifier! + ".row", embeddedContent: input)])
        }
        if isTMDB {
            sections += [inputSection("TMDB 数据代理地址", api), inputSection("TMDB 图片代理地址", images),
                inputSection("TMDB API TOKEN", token), inputSection("语言", language), inputSection("地区", region)]
            sections.append(SettingsListSection(id: "adult", rows: [SettingsListRow(id: "film.tmdb.includeAdult", title: "包含成人内容",
                accessory: .toggle(isOn: tmdbIncludeAdult, enabled: enabled) { [weak self] in self?.tmdbIncludeAdult = $0 }, enabled: enabled)]))
        } else {
            sections.append(SettingsListSection(id: "routes", rows: [
                SettingsListRow(id: "film.douban.dataRoute", title: "豆瓣数据代理", detail: doubanDataRoute.title, enabled: enabled,
                    action: { [weak self] in self?.chooseDataRoute() }),
                SettingsListRow(id: "film.douban.imageRoute", title: "豆瓣图片代理", detail: doubanImageRoute.title, enabled: enabled,
                    action: { [weak self] in self?.chooseImageRoute() }),
            ]))
            if doubanDataRoute == .custom { sections.append(inputSection("豆瓣代理地址", dataProxy)) }
            if doubanImageRoute == .custom { sections.append(inputSection("豆瓣图片代理地址", imageProxy)) }
            sections.append(inputSection("豆瓣搜索 Cookie", cookie))
        }
        let saving = isTMDB ? tmdbSaving : doubanSaving
        sections.append(SettingsListSection(id: "save", rows: [
            SettingsListRow(id: isTMDB ? "film.tmdb.save" : "film.douban.save", title: "保存",
                accessory: saving ? .loading(accessibilityLabel: "保存") : .none,
                enabled: enabled,
                action: { [weak self] in self?.save(isTMDB: isTMDB) }),
        ]))
        applySections(sections)
    }
    private func chooseDataRoute() {
        presentPageActionSheet(title: "豆瓣数据代理", sourceView: view, actions: FilmDoubanDataRoute.allCases.map { route in
            PageAlertAction(title: route.title) { [weak self] in self?.doubanDataRoute = route; self?.render() }
        })
    }
    private func chooseImageRoute() {
        presentPageActionSheet(title: "豆瓣图片代理", sourceView: view, actions: FilmDoubanImageRoute.allCases.map { route in
            PageAlertAction(title: route.title) { [weak self] in self?.doubanImageRoute = route; self?.render() }
        })
    }
    private func save(isTMDB: Bool) {
        guard isPageActive else { return }
        view.endEditing(true)
        if isTMDB { tmdbSaving = true } else { doubanSaving = true }
        render()
        runPageTask(key: "saveDataSourceSettings", onFinally: { [weak self] in
            guard let self else { return }
            if isTMDB { self.tmdbSaving = false } else { self.doubanSaving = false }
            self.render()
        }) { [weak self] in
            guard let self else { return }
            do {
                if isTMDB { try await self.saveTMDB() } else { try await self.saveDouban() }
                self.render(); self.enqueueNotice(title: "已保存")
            } catch is CancellationError { } catch {
                guard self.isPageActive else { return }
                self.enqueueError(error.localizedDescription)
            }
        }
    }
    private func loadTMDB() async throws {
        guard tmdbSaved == nil, !tmdbBusy else { return }
        tmdbBusy = true; defer { tmdbBusy = false }
        let value = try await tmdb.settings()
        try Task.checkCancellation()
        applyTMDB(value)
    }
    private func saveTMDB() async throws {
        guard tmdbSaved != nil else { return }
        tmdbBusy = true; defer { tmdbBusy = false }
        let previous = tmdbSaved
        let patch: RuntimeObject = [
            "apiBase": .string(tmdbApiBase.trimmingCharacters(in: .whitespacesAndNewlines)),
            "imageBase": .string(tmdbImageBase.trimmingCharacters(in: .whitespacesAndNewlines)),
            "apiKey": .string(tmdbApiToken), "accessToken": .string(""),
            "language": .string(tmdbLanguage), "region": .string(tmdbRegion), "includeAdult": .bool(tmdbIncludeAdult),
        ]
        let value = try await tmdb.updateSettings(patch)
        applyTMDB(value)
        if value != previous { onTMDBChanged() }
    }
    private func applyTMDB(_ value: FilmTMDBSettings) {
        tmdbApiBase = value.apiBase == "https://api.themoviedb.org/3" ? "" : value.apiBase
        tmdbImageBase = value.imageBase == "https://image.tmdb.org" ? "" : value.imageBase
        tmdbApiToken = value.apiToken; tmdbLanguage = value.language; tmdbRegion = value.region; tmdbIncludeAdult = value.includeAdult
        tmdbSaved = value
    }
    private func loadDouban() async throws {
        guard doubanSaved == nil, !doubanBusy else { return }
        doubanBusy = true; defer { doubanBusy = false }
        let value = try await douban.settings()
        try Task.checkCancellation()
        applyDouban(value)
    }
    private func saveDouban() async throws {
        guard doubanSaved != nil else { return }
        doubanBusy = true; defer { doubanBusy = false }
        let previous = doubanSaved
        let data = doubanDataRoute.addresses
        let patch: RuntimeObject = [
            "apiBase": .string(data?.api ?? previous?.apiBase ?? FilmDoubanSettings.defaults.apiBase),
            "searchBase": .string(data?.search ?? previous?.searchBase ?? FilmDoubanSettings.defaults.searchBase),
            "apiProxy": .string(data?.proxy ?? doubanApiProxy.trimmingCharacters(in: .whitespacesAndNewlines)),
            "imageBase": .string(doubanImageRoute.base ?? previous?.imageBase ?? FilmDoubanSettings.defaults.imageBase),
            "imageProxy": .string(doubanImageRoute == .custom ? doubanImageProxy.trimmingCharacters(in: .whitespacesAndNewlines) : ""),
            "cookie": .string(doubanCookie),
        ]
        let value = try await douban.updateSettings(patch)
        applyDouban(value)
        if value != previous { render() }
    }
    private func applyDouban(_ value: FilmDoubanSettings) {
        doubanApiProxy = value.apiProxy; doubanImageProxy = value.imageProxy; doubanCookie = value.cookie
        doubanDataRoute = FilmDoubanDataRoute.allCases.first {
            guard let addresses = $0.addresses else { return false }
            return addresses.api == value.apiBase && addresses.search == value.searchBase && addresses.proxy == value.apiProxy
        } ?? .custom
        doubanImageRoute = FilmDoubanImageRoute.allCases.first { $0.base == value.imageBase && value.imageProxy.isEmpty } ?? .custom
        doubanSaved = value
    }

}
#endif
