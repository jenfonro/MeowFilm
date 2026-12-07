#if os(iOS)
import UIKit
import MeowUI

@MainActor
public final class FilmDataSourceSettingsViewController: SettingsListViewController {
    private let tmdb: FilmTMDBSettingsModel
    private let douban: FilmDoubanSettingsModel
    private let provider = SettingsSegmentedControl(items: ["TMDB", "豆瓣"])
    private lazy var api = field("TMDB 数据代理地址", id: "film.tmdb.apiBase") { [weak self] in self?.tmdb.apiBase = $0 }
    private lazy var images = field("TMDB 图片代理地址", id: "film.tmdb.imageBase") { [weak self] in self?.tmdb.imageBase = $0 }
    private lazy var token = field("TMDB API TOKEN", id: "film.tmdb.apiToken") { [weak self] in self?.tmdb.apiToken = $0 }
    private lazy var language = field("语言", id: "film.tmdb.language") { [weak self] in self?.tmdb.language = $0 }
    private lazy var region = field("地区", id: "film.tmdb.region") { [weak self] in self?.tmdb.region = $0 }
    private lazy var cookie = field("豆瓣搜索 Cookie", id: "film.douban.cookie") { [weak self] in self?.douban.cookie = $0 }
    private lazy var dataProxy = field("豆瓣代理地址", id: "film.douban.apiProxy") { [weak self] in self?.douban.apiProxy = $0 }
    private lazy var imageProxy = field("豆瓣图片代理地址", id: "film.douban.imageProxy") { [weak self] in self?.douban.imageProxy = $0 }

    public init(tmdb: FilmTMDBSettingsModel, douban: FilmDoubanSettingsModel, themeProvider: any PageThemeProviding) {
        self.tmdb = tmdb; self.douban = douban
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
        observeDistinct(tmdb.$saved.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(tmdb.$busy.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(douban.$saved.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(douban.$busy.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        render()
    }
    public override func pageDidBecomeActive() { render(); loadSelectedProvider() }

    private func field(_ title: String, id: String, change: @escaping (String) -> Void) -> SettingsTextField {
        let input = filmTextField(title, id: id)
        input.addAction(UIAction { [weak input] _ in change(input?.text ?? "") }, for: .editingChanged)
        return input
    }
    private func loadSelectedProvider() {
        let isTMDB = provider.selectedSegmentIndex == 0
        Task { [weak self, tmdb, douban] in
            do {
                if isTMDB { try await tmdb.load() } else { try await douban.load() }
                self?.render()
            } catch { self?.enqueueError(error.localizedDescription, retry: { [weak self] in self?.loadSelectedProvider() }) }
        }
    }
    private func render() {
        guard isViewLoaded else { return }
        for (input, value) in [(api, tmdb.apiBase), (images, tmdb.imageBase), (token, tmdb.apiToken),
                               (language, tmdb.language), (region, tmdb.region), (cookie, douban.cookie),
                               (dataProxy, douban.apiProxy), (imageProxy, douban.imageProxy)] {
            if !input.isFirstResponder, input.text != value { input.text = value }
        }
        let isTMDB = provider.selectedSegmentIndex == 0
        let enabled = isTMDB ? tmdb.saved != nil && !tmdb.busy : douban.saved != nil && !douban.busy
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
                accessory: .toggle(isOn: tmdb.includeAdult, enabled: enabled) { [weak self] in self?.tmdb.includeAdult = $0 }, enabled: enabled)]))
        } else {
            sections.append(SettingsListSection(id: "routes", rows: [
                SettingsListRow(id: "film.douban.dataRoute", title: "豆瓣数据代理", detail: douban.dataRoute.title, enabled: enabled,
                    action: { [weak self] in self?.chooseDataRoute() }),
                SettingsListRow(id: "film.douban.imageRoute", title: "豆瓣图片代理", detail: douban.imageRoute.title, enabled: enabled,
                    action: { [weak self] in self?.chooseImageRoute() }),
            ]))
            if douban.dataRoute == .custom { sections.append(inputSection("豆瓣代理地址", dataProxy)) }
            if douban.imageRoute == .custom { sections.append(inputSection("豆瓣图片代理地址", imageProxy)) }
            sections.append(inputSection("豆瓣搜索 Cookie", cookie))
        }
        sections.append(SettingsListSection(id: "save", rows: [SettingsListRow(id: isTMDB ? "film.tmdb.save" : "film.douban.save", title: "保存", enabled: enabled,
            action: { [weak self] in self?.save(isTMDB: isTMDB) })]))
        applySections(sections)
    }
    private func chooseDataRoute() {
        presentPageActionSheet(title: "豆瓣数据代理", sourceView: view, actions: FilmDoubanDataRoute.allCases.map { route in
            PageAlertAction(title: route.title) { [weak self] in self?.douban.dataRoute = route; self?.render() }
        })
    }
    private func chooseImageRoute() {
        presentPageActionSheet(title: "豆瓣图片代理", sourceView: view, actions: FilmDoubanImageRoute.allCases.map { route in
            PageAlertAction(title: route.title) { [weak self] in self?.douban.imageRoute = route; self?.render() }
        })
    }
    private func save(isTMDB: Bool) {
        view.endEditing(true)
        Task { [weak self, tmdb, douban] in
            do {
                if isTMDB { try await tmdb.save() } else { try await douban.save() }
                self?.render(); self?.enqueueNotice(title: "已保存")
            } catch { self?.enqueueError(error.localizedDescription, retry: { [weak self] in self?.save(isTMDB: isTMDB) }) }
        }
    }
}
#endif
