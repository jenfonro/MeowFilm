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
public final class FilmDataSourceSettingsViewController: SettingsFormViewController {
    private let model: FilmSettingsModel
    private var tmdbSaved: FilmTMDBSettings?, doubanSaved: FilmDoubanSettings?
    private var tmdbBusy = false, doubanBusy = false, tmdbSaving = false, doubanSaving = false
    private var tmdbLoadFailed = false, doubanLoadFailed = false
    private var tmdbApiBase = "", tmdbImageBase = "", tmdbApiToken = "", tmdbLanguage = "", tmdbRegion = "", tmdbIncludeAdult = false
    private var doubanDataRoute: FilmDoubanDataRoute = .direct, doubanImageRoute: FilmDoubanImageRoute = .direct
    private var doubanApiProxy = "", doubanImageProxy = "", doubanCookie = ""
    private let provider = SettingsCapsuleSegmentView(items: ["TMDB", "豆瓣"])
    private var api: SettingsTextField!, images: SettingsTextField!, token: SettingsTextField!, language: SettingsTextField!, region: SettingsTextField!
    private var cookie: SettingsTextField!, dataProxy: SettingsTextField!, imageProxy: SettingsTextField!
    private var dataRouteButton: UIButton!, imageRouteButton: UIButton!
    private var saveButton: SettingsActionButton!
    private let loadingLabel = UILabel()
    private var adultToggle: UISwitch!
    public init(model: FilmSettingsModel, themeProvider: any PageThemeProviding) { self.model = model; super.init(themeProvider: themeProvider); pageTitle = "刮削设置"; if let v=model.cachedTMDBSettings { applyTMDB(v) }; if let v=model.cachedDoubanSettings { applyDouban(v) } }
    public override var formHeader: UIView? { provider }
    public override var usesFormCardSurface: Bool { false }
    public override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "film.dataSources.settings"
        provider.accessibilityIdentifier = "film.dataSources.provider"; provider.addAction(UIAction { [weak self] _ in self?.loadSelectedProvider(); self?.render() }, for: .valueChanged); registerThemeable(provider)
        api=addCapsuleTextField(label:"TMDB 数据代理地址", text:tmdbApiBase){[weak self] in self?.tmdbApiBase=$0}; images=addCapsuleTextField(label:"TMDB 图片代理地址", text:tmdbImageBase){[weak self] in self?.tmdbImageBase=$0}; token=addCapsuleTextField(label:"TMDB API TOKEN", text:tmdbApiToken){[weak self] in self?.tmdbApiToken=$0}; language=addCapsuleTextField(label:"语言", text:tmdbLanguage){[weak self] in self?.tmdbLanguage=$0}; region=addCapsuleTextField(label:"地区", text:tmdbRegion){[weak self] in self?.tmdbRegion=$0}
        adultToggle=addCapsuleToggleRow(label:"包含成人内容",isOn:tmdbIncludeAdult){[weak self] in self?.tmdbIncludeAdult=$0}
        dataRouteButton=addCapsuleMenuField(label:"豆瓣数据代理", value:doubanDataRoute.title){}
        dataRouteButton.accessibilityIdentifier="film.douban.dataRoute"
        dataRouteButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            return PageMenu(title: "豆瓣数据代理", items: FilmDoubanDataRoute.allCases.map { r in
                PageMenuItem(title: r.title, isSelected: r == self.doubanDataRoute) { [weak self] in
                    guard let self else { return }
                    self.doubanDataRoute = r
                    self.setMenuTitle(self.dataRouteButton, r.title)
                    self.render()
                }
            })
        }
        dataProxy=addCapsuleTextField(label:"豆瓣代理地址", text:doubanApiProxy){[weak self] in self?.doubanApiProxy=$0}
        imageRouteButton=addCapsuleMenuField(label:"豆瓣图片代理", value:doubanImageRoute.title){}
        imageRouteButton.accessibilityIdentifier="film.douban.imageRoute"
        imageRouteButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            return PageMenu(title: "豆瓣图片代理", items: FilmDoubanImageRoute.allCases.map { r in
                PageMenuItem(title: r.title, isSelected: r == self.doubanImageRoute) { [weak self] in
                    guard let self else { return }
                    self.doubanImageRoute = r
                    self.setMenuTitle(self.imageRouteButton, r.title)
                    self.render()
                }
            })
        }
        imageProxy=addCapsuleTextField(label:"豆瓣图片代理地址", text:doubanImageProxy){[weak self] in self?.doubanImageProxy=$0}
        cookie=addCapsuleTextField(label:"豆瓣搜索 Cookie", text:doubanCookie){[weak self] in self?.doubanCookie=$0}
        for f: SettingsTextField in [api, images, dataProxy, imageProxy] { f.keyboardType = .URL }; for f: SettingsTextField in [token, cookie, language, region] { f.keyboardType = .asciiCapable }
        saveButton=addPrimaryCapsuleButton(title:"保存", action:{[weak self] in self?.save(isTMDB:self?.provider.selectedSegmentIndex == 0)})
        loadingLabel.text = "加载中"
        loadingLabel.font = .preferredFont(forTextStyle: .body)
        loadingLabel.textAlignment = .center
        loadingLabel.isHidden = true
        registerMutedLabel(loadingLabel)
        form.addSection(loadingLabel)
        render()
    }
    public override func pageDidBecomeActive() { loadSelectedProvider(); render() }
    private func loadSelectedProvider() {
        let tmdb = provider.selectedSegmentIndex == 0
        guard tmdb ? tmdbSaved == nil && !tmdbBusy : doubanSaved == nil && !doubanBusy else { return }
        if tmdb { tmdbBusy = true; tmdbLoadFailed = false }
        else { doubanBusy = true; doubanLoadFailed = false }
        render()
        runPageTask(key: "loadDataSourceSettings") { [weak self] in
            guard let self else { return }
            defer {
                if tmdb { tmdbBusy = false } else { doubanBusy = false }
                render()
            }
            do {
                if tmdb { applyTMDB(try await model.tmdb.settings()) }
                else { applyDouban(try await model.douban.settings()) }
            } catch is CancellationError {
            } catch {
                if tmdb { tmdbLoadFailed = true } else { doubanLoadFailed = true }
                enqueueError(error.localizedDescription)
            }
        }
    }
    private func render() {
        guard isViewLoaded else{return}; let tmdb=provider.selectedSegmentIndex == 0
        let loaded = tmdb ? tmdbSaved != nil : doubanSaved != nil
        loadingLabel.text = (tmdb ? tmdbBusy : doubanBusy) ? "加载中" : (tmdb ? tmdbLoadFailed : doubanLoadFailed) ? "加载失败" : "暂无设置"
        loadingLabel.isHidden = loaded
        saveButton.superview?.isHidden = !loaded
        let fields: [SettingsTextField] = [api, images, token, language, region, dataProxy, imageProxy, cookie]
        let values = [tmdbApiBase,tmdbImageBase,tmdbApiToken,tmdbLanguage,tmdbRegion,doubanApiProxy,doubanImageProxy,doubanCookie]
        for (f,v) in zip(fields,values) { f.superview?.isHidden = !loaded; if !f.isFirstResponder && f.text != v { f.text=v } }
        for f: SettingsTextField in [api, images, token, language, region] { f.superview?.isHidden = !loaded || !tmdb }
        adultToggle.superview?.isHidden = !loaded || !tmdb
        dataRouteButton.superview?.isHidden = !loaded || tmdb
        imageRouteButton.superview?.isHidden = !loaded || tmdb
        dataProxy.superview?.isHidden = !loaded || tmdb || doubanDataRoute != .custom
        imageProxy.superview?.isHidden = !loaded || tmdb || doubanImageRoute != .custom
        cookie.superview?.isHidden = !loaded || tmdb
        setMenuTitle(dataRouteButton, doubanDataRoute.title)
        setMenuTitle(imageRouteButton, doubanImageRoute.title)
        let enabled = tmdb ? (tmdbSaved != nil && !tmdbBusy && !tmdbSaving) : (doubanSaved != nil && !doubanBusy && !doubanSaving)
        for f: SettingsTextField in fields { f.isEnabled = enabled }
        dataRouteButton.isEnabled = enabled
        imageRouteButton.isEnabled = enabled
        adultToggle.isEnabled = enabled
        saveButton.isBusy = tmdb ? tmdbSaving : doubanSaving; saveButton.isEnabled=enabled
    }
    private func setMenuTitle(_ button: UIButton, _ title: String) {
        var config = button.configuration
        config?.title = title
        config?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var value = attrs
            value.font = .systemFont(ofSize: 15, weight: .regular)
            return value
        }
        button.configuration = config
    }
    private func save(isTMDB: Bool){ guard isPageActive else{return}; view.endEditing(true); if isTMDB {tmdbSaving=true}else{doubanSaving=true}; render(); runPageTask(key:"saveDataSourceSettings",onFinally:{[weak self] in if isTMDB{self?.tmdbSaving=false}else{self?.doubanSaving=false};self?.render()}){[weak self] in guard let self else{return}; do{if isTMDB{try await saveTMDB()}else{try await saveDouban()};enqueueNotice(title:"已保存")}catch is CancellationError{}catch{enqueueError(error.localizedDescription)}} }
    private func saveTMDB() async throws { guard tmdbSaved != nil else{return};tmdbBusy=true;defer{tmdbBusy=false};let old=tmdbSaved;let p:RuntimeObject=["apiBase":.string(tmdbApiBase.trimmingCharacters(in:.whitespacesAndNewlines)),"imageBase":.string(tmdbImageBase.trimmingCharacters(in:.whitespacesAndNewlines)),"apiKey":.string(tmdbApiToken),"accessToken":.string(""),"language":.string(tmdbLanguage),"region":.string(tmdbRegion),"includeAdult":.bool(tmdbIncludeAdult)];let v=try await model.tmdb.updateSettings(p);applyTMDB(v);if v != old {model.onTMDBChanged()} }
    private func applyTMDB(_ v:FilmTMDBSettings){tmdbApiBase=v.apiBase=="https://api.themoviedb.org/3" ? "":v.apiBase;tmdbImageBase=v.imageBase=="https://image.tmdb.org" ? "":v.imageBase;tmdbApiToken=v.apiToken;tmdbLanguage=v.language;tmdbRegion=v.region;tmdbIncludeAdult=v.includeAdult;model.updateCachedTMDB(v);tmdbSaved=v}
    private func saveDouban() async throws {guard doubanSaved != nil else{return};doubanBusy=true;defer{doubanBusy=false};let old=doubanSaved;let data=doubanDataRoute.addresses;let p:RuntimeObject=["apiBase":.string(data?.api ?? old?.apiBase ?? FilmDoubanSettings.defaults.apiBase),"searchBase":.string(data?.search ?? old?.searchBase ?? FilmDoubanSettings.defaults.searchBase),"apiProxy":.string(data?.proxy ?? doubanApiProxy.trimmingCharacters(in:.whitespacesAndNewlines)),"imageBase":.string(doubanImageRoute.base ?? old?.imageBase ?? FilmDoubanSettings.defaults.imageBase),"imageProxy":.string(doubanImageRoute == .custom ? doubanImageProxy.trimmingCharacters(in:.whitespacesAndNewlines):""),"cookie":.string(doubanCookie)];applyDouban(try await model.douban.updateSettings(p));if doubanSaved != old {model.onTMDBChanged()} }
    private func applyDouban(_ v:FilmDoubanSettings){doubanApiProxy=v.apiProxy;doubanImageProxy=v.imageProxy;doubanCookie=v.cookie;doubanDataRoute=FilmDoubanDataRoute.allCases.first{guard let a=$0.addresses else{return false};return a.api==v.apiBase&&a.search==v.searchBase&&a.proxy==v.apiProxy} ?? .custom;doubanImageRoute=FilmDoubanImageRoute.allCases.first{$0.base==v.imageBase&&v.imageProxy.isEmpty} ?? .custom;model.updateCachedDouban(v);doubanSaved=v}
}
#endif
