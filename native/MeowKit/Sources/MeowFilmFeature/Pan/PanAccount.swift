import Foundation
import MeowRuntime

public enum PanProviderID: String, CaseIterable, Sendable, Hashable, Identifiable {
    case baidu, quark, uc, tianyi, yidong
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .baidu: return "百度网盘"
        case .quark: return "夸克网盘"
        case .uc: return "UC 网盘"
        case .tianyi: return "天翼云盘"
        case .yidong: return "移动云盘"
        }
    }
}

public enum PanCredentialField: String, Sendable, Equatable, Identifiable {
    case cookie, username, password, authorization, refreshedAt
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .cookie: return "Cookie"
        case .username: return "账号"
        case .password: return "密码"
        case .authorization: return "Authorization"
        case .refreshedAt: return "刷新时间（毫秒）"
        }
    }
    public var isNumber: Bool { self == .refreshedAt }
    public var isSecret: Bool { false }
}

public struct PanProvider: Equatable, Sendable, Identifiable {
    public let id: PanProviderID
    public let credentialFields: [PanCredentialField]
    public let login: Bool
    public let refresh: Bool
    static let all = PanProviderID.allCases.map { id -> PanProvider in
        let fields: [PanCredentialField]
        switch id {
        case .baidu, .quark, .uc: fields = [.cookie]
        case .tianyi: fields = [.cookie, .username, .password]
        case .yidong: fields = [.authorization, .refreshedAt]
        }
        return PanProvider(id: id, credentialFields: fields,
                           login: [.baidu, .quark, .uc].contains(id), refresh: true)
    }
    /// Fields a manual login form may supply. `refreshedAt` is runtime-owned state
    /// carried in the credential row, never user input.
    public var editableCredentialFields: [PanCredentialField] {
        credentialFields.filter { $0 != .refreshedAt }
    }
    private init(id: PanProviderID, credentialFields: [PanCredentialField], login: Bool, refresh: Bool) {
        self.id = id; self.credentialFields = credentialFields; self.login = login; self.refresh = refresh
    }
    public func credentials(from draft: [String: String]) throws -> RuntimeValue {
        let editable = editableCredentialFields
        guard Set(draft.keys).isSubset(of: Set(editable.map(\.rawValue))) else {
            throw RuntimeHTTPError.remote("INVALID_REQUEST")
        }
        var fields = RuntimeObject()
        for field in editable {
            let raw = draft[field.rawValue] ?? ""
            let text = field == .password ? raw : raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if field.isNumber {
                guard let number = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                      number.isFinite, number >= 0, number.rounded(.towardZero) == number,
                      number <= 9_007_199_254_740_991 else { throw PanAccountError.invalidNumber(field.title) }
                fields[field.rawValue] = .number(number)
            } else { fields[field.rawValue] = .string(text) }
        }
        let credentials = RuntimeValue.object(fields)
        try PanSettingsStore.validateCredentials(id, credentials)
        return credentials
    }
}

public enum PanAccountStatus: String, Sendable, Equatable {
    case signedIn, expired, signedOut, unverified
    public var title: String {
        switch self {
        case .signedIn: return "已登录"
        case .expired: return "已失效"
        case .signedOut: return "未登录"
        case .unverified: return "未验证"
        }
    }
    public var actions: [PanAccountAction] {
        switch self {
        case .signedIn: return [.replaceCredentials, .refresh, .logout]
        case .expired: return [.login, .logout]
        case .signedOut: return [.login]
        case .unverified: return [.replaceCredentials, .refresh, .logout]
        }
    }
}

public enum PanAccountAction: Sendable, Equatable { case login, replaceCredentials, refresh, logout }

/// A display snapshot only. Native credentials imply `unverified`, never a
/// successful login. Only an online receipt can publish signedIn or expired.
public struct PanAccount: Equatable, Sendable {
    public enum ErrorCode: String, Equatable, Sendable {
        case corruptStorage = "CORRUPT_STORAGE"
        case storageError = "STORAGE_ERROR"
        case closed = "CLOSED"
    }
    public let provider: PanProviderID
    public let revision: Int64?
    public let configured: Bool?
    public let fields: [String]?
    public let status: PanAccountStatus?
    public let errorCode: ErrorCode?
    init(provider: PanProviderID, revision: Int64, fields: [String], status: PanAccountStatus) {
        self.provider = provider; self.revision = revision; self.fields = fields
        configured = !fields.isEmpty; self.status = status; errorCode = nil
    }
    init(corrupt provider: PanProviderID) {
        self.init(error: .corruptStorage, provider: provider)
    }
    init(error: ErrorCode, provider: PanProviderID) {
        self.provider = provider; errorCode = error
        revision = nil; configured = nil; fields = nil; status = nil
    }
    init(_ value: RuntimeValue) throws {
        guard let fieldsObj = value.objectValue,
              let provider = fieldsObj["provider"]?.stringValue.flatMap(PanProviderID.init(rawValue:)) else {
            throw PanAccountError.invalidResponse
        }
        if let error = fieldsObj["errorCode"] {
            guard let code = error.stringValue.flatMap(ErrorCode.init(rawValue:)) else { throw PanAccountError.invalidResponse }
            self.init(error: code, provider: provider)
            return
        }
        guard let revision = fieldsObj["revision"]?.panInteger,
              let configured = fieldsObj["configured"]?.boolValue,
              let status = fieldsObj["status"]?.stringValue.flatMap(PanAccountStatus.init(rawValue:)),
              status != .unverified,
              let fields = fieldsObj["fields"]?.arrayValue else { throw PanAccountError.invalidResponse }
        let names = try fields.map {
            guard let field = $0.stringValue else { throw PanAccountError.invalidResponse }
            return field
        }
        let allowed = PanProvider.all.first { $0.id == provider }!.credentialFields.map(\.rawValue)
        guard Set(names).count == names.count, names.allSatisfy(allowed.contains),
              configured == !names.isEmpty, configured || status == .signedOut else {
            throw PanAccountError.invalidResponse
        }
        self.init(provider: provider, revision: revision, fields: names, status: status)
    }
}

public enum PanAccountError: Error, LocalizedError, Equatable {
    case invalidResponse, invalidNumber(String), invalidQRCode, unconfirmed, challengeExpired
    case invalidCredentials, storageConflict, corruptStorage, storageClosed, storageFailed
    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return "网盘服务返回格式错误"
        case .invalidNumber(let field): return field + "须为非负安全整数"
        case .invalidQRCode: return "无法读取登录二维码"
        case .unconfirmed: return "网盘登录未确认"
        case .challengeExpired: return PanLoginProgress.expired.title
        case .invalidCredentials: return "网盘凭据格式无效"
        case .storageConflict: return "网盘账号已被其他操作修改"
        case .corruptStorage: return "网盘本地账号数据已损坏"
        case .storageClosed: return "网盘本地存储已关闭"
        case .storageFailed: return "网盘账号本地保存失败"
        }
    }
}

struct PanAccountNotice: Identifiable, Equatable {
    let id = UUID()
    let message: String
    init(_ message: String) { self.message = message }
    init(_ error: Error) {
        if let error = error as? PanAccountError { message = error.localizedDescription; return }
        if let error = error as? FilmSettingsStorageError { message = error.localizedDescription; return }
        if let error = error as? RuntimeLaunchError { message = error.localizedDescription; return }
        guard let error = error as? RuntimeHTTPError else {
            let desc = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            message = desc.isEmpty ? "网盘操作失败" : desc
            return
        }
        switch error {
        case .timeout: message = "网盘请求超时"
        case .closed: message = "本地运行器已关闭"
        case .connectionFailed(let code): message = "本地运行器连接中断（错误码 \(code)）"
        case .invalidResponse: message = "网盘服务返回格式错误"
        case .cancelled: message = "网盘操作已取消"
        case .invalidRequest: message = "网盘请求无效"
        case .remote(let code):
            switch code {
            case "SHARE_EXPIRED": message = "分享已取消或已过期"
            case "SHARE_NOT_FOUND": message = "分享不存在或文件已删除"
            case "SHARE_PASSWORD_REQUIRED": message = "该分享需要提取码"
            case "SHARE_PASSWORD_INVALID": message = "分享提取码错误"
            case "PERMISSION_DENIED": message = "无权访问该资源"
            case "CHALLENGE_REQUIRED": message = "需要完成账号安全验证"
            case "AUTH_REQUIRED": message = "请先登录对应网盘账号"
            case "AUTH_FAILED": message = "网盘登录态已失效，请重新登录"
            case "RATE_LIMITED": message = "请求过于频繁，请稍后重试"
            case "NETWORK_ERROR": message = "网络连接失败"
            case "TIMEOUT": message = "请求超时，请稍后重试"
            case "UPSTREAM_HTTP", "UPSTREAM_ERROR": message = "上游服务请求失败"
            case "STORAGE_ERROR", "CORRUPT_STORAGE": message = "网盘账号保存失败"
            case "STALE_ACCOUNT": message = "网盘账号已变更"
            case "INVALID_REQUEST": message = "网盘凭据无效"
            case "LOGIN_EXPIRED": message = "登录二维码已过期"
            case "UNSUPPORTED_OPERATION": message = "网盘暂不支持此操作"
            case "NOT_CONFIGURED": message = "尚未配置网盘账号"
            case "NOT_FOUND": message = "未找到网盘资源"
            case "UPSTREAM_FORMAT", "INVALID_RESPONSE": message = "网盘服务返回格式错误"
            case "CANCELLED": message = "网盘操作已取消"
            case "CLOSED": message = "本地运行器已关闭"
            case "PAN_FAILURE": message = "网盘服务操作失败"
            default: message = "网盘操作失败（\(code)）"
            }
        }
    }
}

extension RuntimeValue {
    var panInteger: Int64? {
        guard case .number(let value) = self, value.isFinite, value >= 0,
              value.rounded(.towardZero) == value, value <= 9_007_199_254_740_991 else { return nil }
        return Int64(value)
    }
}

func panAuthenticationFailed(_ error: Error) -> Bool {
    guard case .remote(let code)? = error as? RuntimeHTTPError else { return false }
    return code == "AUTH_FAILED" || code == "AUTH_REQUIRED"
}

func panCancelled(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    guard let error = error as? RuntimeHTTPError else { return false }
    return error.isCancellationError
}
