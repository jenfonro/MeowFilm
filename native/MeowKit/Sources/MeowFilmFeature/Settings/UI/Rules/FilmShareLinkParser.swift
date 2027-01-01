#if os(iOS)
import Foundation

struct FilmParsedShareLink {
    let provider: FilmPanProvider
    let canonicalURL: String
    let shareID: String
    let password: String
    var label: String { "\(provider.title) · 分享 …\(shareID.suffix(4))" }
}

enum FilmShareLinkParser {
    static func parse(_ raw: String) -> FilmParsedShareLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let annotated = capture(#"^(https?://[^\s（）()]+)\s*[（(]\s*(?:提取码|访问码|密码)\s*[:：]\s*([A-Za-z0-9]{1,16})\s*[）)]$"#, from: text)
        let address = annotated?.first ?? text
        guard let url = URL(string: address), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), let provider = provider(host: host) else { return nil }
        let queryItems = components.queryItems ?? []
        let path = url.path
        var shareID: String?
        switch provider {
        case .baidu:
            shareID = capture(#"^/s/([A-Za-z0-9_-]+)/?$"#, from: path)?.first
            if let code = shareID, code.hasPrefix("1") { shareID = String(code.dropFirst()) }
            if shareID == nil { shareID = queryItems.first(where: { $0.name == "surl" })?.value }
        case .quark, .uc:
            shareID = capture(#"^/s/([A-Za-z0-9_-]+)/?$"#, from: path)?.first
        case .tianyi:
            shareID = capture(#"^/t/([A-Za-z0-9_-]+)/?$"#, from: path)?.first
                ?? queryItems.first(where: { ["shareCode", "code"].contains($0.name) })?.value
        case .yidong:
            shareID = queryItems.first(where: { ["linkID", "linkId"].contains($0.name) })?.value
            if shareID == nil {
                let pathAndFragment = path + (url.fragment.map { "#\($0)" } ?? "")
                shareID = capture(#"/(?:m|w|p)/i/([A-Za-z0-9_-]+)"#, from: pathAndFragment)?.first
            }
            if shareID == nil && path == "/m/i" { shareID = components.percentEncodedQuery?.split(separator: "&").first.map(String.init) }
        }
        guard let id = shareID, id.count >= 4, id.count <= 256,
              id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              id.range(of: #"^(root\d*|share|nopass)$"#, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        let hashQuery: [URLQueryItem] = {
            guard let fragment = url.fragment, let marker = fragment.firstIndex(of: "?") else { return [] }
            return URLComponents(string: "?" + fragment[fragment.index(after: marker)...])?.queryItems ?? []
        }()
        let passwordNames = ["pwd", "passcode", "accessCode", "password", "passwd"]
        let queryPassword = queryItems.first(where: { passwordNames.contains($0.name) })?.value
        let hashPassword = hashQuery.first(where: { passwordNames.contains($0.name) })?.value
        let annotationPassword = annotated?.dropFirst().first
        let password = queryPassword ?? hashPassword ?? annotationPassword ?? ""
        let base: String
        switch provider {
        case .baidu: base = "https://pan.baidu.com/s/1\(id)"
        case .quark: base = "https://pan.quark.cn/s/\(id)"
        case .uc: base = "https://drive.uc.cn/s/\(id)"
        case .tianyi: base = "https://cloud.189.cn/t/\(id)"
        case .yidong: base = "https://caiyun.139.com/m/i?\(id)"
        }
        let canonical = base
        return FilmParsedShareLink(provider: provider, canonicalURL: canonical, shareID: id, password: password)
    }

    private static func provider(host: String) -> FilmPanProvider? {
        let domains: [(FilmPanProvider, [String])] = [
            (.baidu, ["pan.baidu.com"]), (.quark, ["pan.quark.cn", "drive.quark.cn", "drive-pc.quark.cn"]),
            (.uc, ["drive.uc.cn", "pc-api.uc.cn", "fast.uc.cn", "open-api-drive.uc.cn"]),
            (.tianyi, ["cloud.189.cn", "h5.cloud.189.cn", "content.21cn.com", "api.cloud.21cn.com"]),
            (.yidong, ["caiyun.139.com", "yun.139.com", "139.com"]),
        ]
        return domains.first(where: { _, hosts in hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) })?.0
    }

    private static func capture(_ pattern: String, from value: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: value).map { String(value[$0]) } }
    }

}
#endif
