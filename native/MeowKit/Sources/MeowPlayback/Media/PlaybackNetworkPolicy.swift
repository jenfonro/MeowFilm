import Foundation
import MeowContracts
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum PlaybackNetworkError: Error, Equatable, LocalizedError, Sendable {
    case invalidHeaders, invalidURL, headersOnLocalFile
    case hlsRequiresExplicitFormat
    case redirectLimit, rangeUnsupported, invalidResponse
    case resourceChanged, unsupportedContent, httpStatus(Int)
    case cancelled, transportFailed
    case hlsUnsupportedFeature, hlsPlaylistInvalid, loopbackUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidHeaders: return "媒体请求头无效"
        case .invalidURL: return "媒体地址无效"
        case .headersOnLocalFile: return "本地媒体不支持 HTTP 请求头"
        case .hlsRequiresExplicitFormat: return "此资源需要 HLS 播放路径"
        case .redirectLimit: return "媒体重定向次数超限"
        case .rangeUnsupported: return "媒体服务器不支持所需字节范围"
        case .invalidResponse: return "媒体字节响应无效"
        case .resourceChanged: return "媒体资源已变更，请重新播放"
        case .unsupportedContent: return "当前加载路径不支持此媒体类型"
        case .httpStatus(let status): return "媒体请求失败（\(status)）"
        case .cancelled: return "媒体加载已取消"
        case .transportFailed: return "媒体网络请求失败"
        case .hlsUnsupportedFeature: return "此 HLS 扩展尚不支持"
        case .hlsPlaylistInvalid: return "HLS 清单无效"
        case .loopbackUnavailable: return "本机媒体通道不可用"
        }
    }
}

/// Network loading options. Automatic recognizes HLS extensions; opaque HLS endpoints must
/// explicitly select httpLiveStreaming.
public struct PlaybackNetworkOptions: Equatable, Sendable {
    public enum Format: Equatable, Sendable { case automatic, progressive, httpLiveStreaming }
    public var format: Format

    public init(format: Format = .automatic) {
        self.format = format
    }
}

struct PlaybackHTTPContentInformation: Equatable {
    let length: Int64?
    let mime: String
    let supportsRanges: Bool
}

struct PlaybackNetworkPlan {
    enum Route: Equatable { case local, http, scopedHLS }
    let url: URL
    let headers: [String: String]
    let route: Route

    static let hlsExtensions: Set<String> = ["m3u8", "m3u"]
    static let hlsMIMEs: Set<String> = [
        "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"
    ]

    init(resource: PlaybackResource, options: PlaybackNetworkOptions = .init()) throws {
        headers = try Self.validate(resource.headers)
        if resource.url.isFileURL {
            guard headers.isEmpty else { throw PlaybackNetworkError.headersOnLocalFile }
            url = resource.url
            route = .local
            return
        }
        url = try Self.httpURL(resource.url)
        let isHLSExtension = Self.hlsExtensions.contains(url.pathExtension.lowercased())
        if options.format == .progressive && isHLSExtension {
            throw PlaybackNetworkError.unsupportedContent
        }
        let hls = options.format == .httpLiveStreaming || (options.format == .automatic && isHLSExtension)
        route = hls ? .scopedHLS : .http
    }

    static func httpURL(_ input: URL) throws -> URL {
        guard let scheme = input.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = input.host, !host.isEmpty else {
            throw PlaybackNetworkError.invalidURL
        }
        guard var parts = URLComponents(url: input, resolvingAgainstBaseURL: false) else {
            throw PlaybackNetworkError.invalidURL
        }
        parts.fragment = nil
        guard let url = parts.url else { throw PlaybackNetworkError.invalidURL }
        return url
    }

    /// Returns the URL without userinfo so Basic credentials are sent explicitly via Authorization.
    static func strippedUserInfoURL(_ url: URL) -> URL {
        guard url.user != nil || url.password != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.user = nil
        parts.password = nil
        return parts.url ?? url
    }

    /// Converts URL userinfo to Basic Authorization when no explicit Authorization header is set,
    /// matching Windows NativeHttpMediaOptions.ApplyUserInfo.
    static func applyBasicAuthIfNeeded(from url: URL, headers: [String: String], to request: inout URLRequest) {
        guard headers["authorization"] == nil, let user = url.user, !user.isEmpty else { return }
        let password = url.password ?? ""
        let encoded = Data("\(user):\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
    }

    static func parseContentRange(_ raw: String) -> (start: Int64, end: Int64, total: Int64)? {
        guard raw.hasPrefix("bytes ") else { return nil }
        let pieces = raw.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return nil }
        let ends = pieces[0].split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2,
              let start = unsignedInt64(String(ends[0])),
              let end = unsignedInt64(String(ends[1])),
              let total = unsignedInt64(String(pieces[1])),
              end >= start, total > end else { return nil }
        return (start, end, total)
    }

    static func isPlaylistPrefix(_ data: Data) -> Bool {
        var bytes = Array(data.prefix(16))
        if bytes.starts(with: [0xef, 0xbb, 0xbf]) { bytes.removeFirst(3) }
        return bytes.starts(with: Array("#EXTM3U".utf8))
    }

    static func unsignedInt64(_ value: String) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }

    static func validate(_ input: [String: String]) throws -> [String: String] {
        do {
            return try PlaybackHTTPHeaderPolicy.normalize(input)
        } catch {
            throw PlaybackNetworkError.invalidHeaders
        }
    }
}

/// Preserves caller media headers (including Referer and custom headers) across CDN redirects.
struct PlaybackHTTPRequestPolicy {
    static let maxRedirects = 10
    private(set) var headers: [String: String]
    private(set) var redirects = 0
    private(set) var current: URL
    private let source: URL
    private var allowsURLCredentials = true

    init(plan: PlaybackNetworkPlan) {
        current = plan.url
        source = plan.url
        headers = plan.headers
    }

    init(plan: PlaybackNetworkPlan, url: URL) throws {
        headers = plan.headers
        source = plan.url
        current = try PlaybackNetworkPlan.httpURL(url)
    }

    mutating func resetRedirects() { redirects = 0 }

    mutating func redirect(to target: URL) throws {
        guard redirects < Self.maxRedirects else { throw PlaybackNetworkError.redirectLimit }
        let destination = try PlaybackNetworkPlan.httpURL(target)
        if !Self.isSameOrigin(source, destination) {
            headers = headers.filter { !["cookie", "authorization", "proxy-authorization"].contains($0.key.lowercased()) }
            allowsURLCredentials = false
        }
        current = destination
        redirects += 1
    }

    var requestURL: URL { PlaybackNetworkPlan.strippedUserInfoURL(current) }

    func request(method: String = "GET", rangeHeader: String?) -> URLRequest {
        var request = URLRequest(url: requestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if allowsURLCredentials {
            PlaybackNetworkPlan.applyBasicAuthIfNeeded(from: current, headers: headers, to: &request)
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let rangeHeader { request.setValue(rangeHeader, forHTTPHeaderField: "Range") }
        return request
    }

    func request(start: Int64) throws -> URLRequest {
        guard start >= 0 else { throw PlaybackNetworkError.invalidResponse }
        return request(method: "GET", rangeHeader: "bytes=\(start)-")
    }

    private static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int?) {
            let scheme = url.scheme?.lowercased() ?? ""
            let port = URLComponents(url: url, resolvingAgainstBaseURL: false)?.port
                ?? (scheme == "https" ? 443 : 80)
            return (scheme, url.host?.lowercased() ?? "", port)
        }
        let left = origin(lhs), right = origin(rhs)
        return left.0 == right.0 && left.1 == right.1 && left.2 == right.2
    }
}
