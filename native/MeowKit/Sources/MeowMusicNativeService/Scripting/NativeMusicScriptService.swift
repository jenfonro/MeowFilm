import Foundation
import MeowContracts
import MeowJSON
import MeowDebug
import MeowMusicPlatform
import MeowRuntime
import MeowStorage

private struct MusicScriptTransport: Sendable {
    let connection: RuntimeHTTPClient
    func call(_ operation: String, _ parameters: RuntimeObject = [:]) async throws -> RuntimeValue {
        try await connection.call(module: .music, operation: operation, parameters: .object(parameters))
    }
    func upload(_ source: Data, installationID: String, revision: Int, basename: String) async throws {
        let receipt = try await connection.upload(module: .music, installationID: installationID,
            sourceRevision: revision, source: source, basename: basename)
        guard receipt.scriptField("installationId") == .string(installationID),
              receipt.scriptField("sourceRevision")?.scriptInteger == revision,
              receipt.scriptField("sourceBytes")?.scriptInteger == source.count else {
            throw MusicServiceError.invalidResponse
        }
    }
}

private extension RuntimeValue {
    func scriptField(_ key: String) -> RuntimeValue? {
        if case .object(let fields) = self { return fields[key] }; return nil
    }
    var scriptText: String? { if case .string(let value) = self { return value }; return nil }
    var scriptInteger: Int? {
        guard case .number(let value) = self, value.rounded(.towardZero) == value,
              abs(value) <= 9_007_199_254_740_991 else { return nil }
        return Int(value)
    }
}

/// Thin adapter of music.script.v3. The shared module owns installations,
/// source bytes, checks and request-bound guest storage under the App data root.
public actor NativeMusicScriptService {
    private let dataDatabase: SQLiteDatabase?
    private let connect: @Sendable () async throws -> RuntimeHTTPClient
    private var connection: RuntimeHTTPClient?
    private var connecting: Task<RuntimeHTTPClient, Error>?
    private var starting: Task<Void, Error>?
    private var started = false
    private var closing: Task<Void, Error>?
    private var closed = false
    private var onRemoved: (@Sendable (String) async throws -> Void)?
    private var onSourceInvalidated: (@Sendable (String) async throws -> Void)?
    private struct Work: Sendable {
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }
    private var pending: [UUID: Work] = [:]

    public init(dataDatabase: SQLiteDatabase? = nil, connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        self.dataDatabase = dataDatabase
        connect = connection
    }

    private func isNetworkInstallation(_ installationID: String) async -> Bool {
        guard let dataDatabase else { return false }
        return (try? await dataDatabase.read { db in
            try db.queryOne(
                "SELECT origin_kind FROM music_script_installations WHERE installation_id = ?",
                [.text(installationID)],
                map: { try $0.text(0) }
            ) == "network"
        }) ?? false
    }

    private func notifyOutboxIfNetwork(_ installationID: String, suppressed: Bool) async {
        guard !suppressed else { return }
        if await isNetworkInstallation(installationID) {
            SyncOutboxWriter.notifyReady(domain: "music_sources")
        }
    }

    /// App assembly starts the borrower explicitly; subsequent calls automatically
    /// re-borrow a live connection after runtime loopback rebind or recovery.
    public func start() {
        guard !started, !closed else { return }
        started = true
        starting = Task {
            _ = try await ensureConnection()
        }
    }

    private func ensureConnection() async throws -> RuntimeHTTPClient {
        guard !closed else { throw MusicServiceError.closed }
        if let connection, !connection.isClosed { return connection }
        connection = nil
        if let connecting { return try await connecting.value }
        let task = Task {
            let value = try await connect()
            try Task.checkCancellation()
            let description = try await value.describe()
            guard description.scriptField("protocol") == .string("runtime.http.v1"),
                  case .array(let modules)? = description.scriptField("modules"),
                  modules.contains(where: {
                      $0.scriptField("id") == .string("music") &&
                      $0.scriptField("version") == .string("0.8.0") &&
                      $0.scriptField("contract") == .string("music.script.v3")
                  }) else {
                throw MusicServiceError.scriptRuntimeUnavailable
            }
            return value
        }
        connecting = task
        defer { connecting = nil }
        let value = try await task.value
        guard !closed else { throw MusicServiceError.closed }
        connection = value
        return value
    }

    /// Retires this borrower and drains its local work. RuntimeSession owns
    /// module shutdown and confirms the executor's actual exit.
    public func close() async throws {
        if let closing { return try await closing.value }
        closed = true
        onRemoved = nil
        onSourceInvalidated = nil
        starting?.cancel()
        let work = Array(pending.values)
        for item in work { item.cancel() }
        let task = Task<Void, Error> {
            _ = await starting?.result
            for item in work { await item.drain() }
        }
        closing = task
        // Waiting caller cancellation must not cancel this shared terminal task.
        try await task.value
    }

    private func perform<T: Sendable>(
        _ operation: @escaping @Sendable (isolated NativeMusicScriptService) async throws -> T
    ) async throws -> T {
        guard !closed else { throw MusicServiceError.closed }
        let id = UUID()
        let task = Task {
            try Task.checkCancellation()
            let value = try await operation(self)
            try Task.checkCancellation()
            return value
        }
        pending[id] = Work(cancel: { task.cancel() }, drain: { _ = await task.result })
        defer { pending[id] = nil }
        do {
            return try await task.value
        } catch {
            if Task.isCancelled || task.isCancelled { throw MusicServiceError.cancelled }
            if let declaration = error as? MusicSourceDeclarationFailure { throw declaration }
            throw Self.failure(error)
        }
    }

    private func transport() async throws -> MusicScriptTransport {
        try Task.checkCancellation()
        guard started, !closed else { throw MusicServiceError.scriptRuntimeUnavailable }
        if let starting { _ = await starting.result }
        try Task.checkCancellation()
        let live = try await ensureConnection()
        try Task.checkCancellation()
        guard !live.isClosed else { throw MusicServiceError.closed }
        return MusicScriptTransport(connection: live)
    }

    private func call(_ operation: String, _ parameters: RuntimeObject = [:]) async throws -> RuntimeValue {
        do {
            return try await runtimeRead(idempotent: ["sources.list", "invoke", "resolve"].contains(operation)) {
                try await self.transport().call(operation, parameters)
            }
        }
        catch { throw Self.failure(error) }
    }

    private func row(_ operation: String, _ parameters: RuntimeObject) async throws -> RuntimeObject {
        let result = try await call(operation, parameters)
        guard case .object(let value)? = result.scriptField("item") else { throw MusicServiceError.invalidResponse }
        return value
    }

    public func scriptSources() async throws -> [MusicScriptSourceItem] {
        try await perform { service in
            try await service.rows().map(Self.item)
        }
    }
    private func rows() async throws -> [RuntimeObject] {
        guard case .array(let values)? = try await call("sources.list").scriptField("items") else {
            throw MusicServiceError.invalidResponse
        }
        return try values.map { value in
            guard case .object(let row) = value else { throw MusicServiceError.invalidResponse }
            return row
        }
    }
    public func importScriptSource(_ data: Data, fileName: String) async throws -> MusicScriptSourceItem {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let item = try await perform { service in
            try await service.upload(data, fileName: fileName, operation: "sources.add",
                                     installationID: UUID().uuidString.lowercased(),
                                     suppressOutbox: suppressed)
        }
        await notifyOutboxIfNetwork(item.id, suppressed: suppressed)
        return item
    }
    private var uploadRevision = 0

    private func upload(_ data: Data, fileName: String, operation: String,
                        installationID: String, suppressOutbox: Bool = false) async throws -> MusicScriptSourceItem {
        uploadRevision += 1
        let revision = uploadRevision
        do {
            try await transport().upload(data, installationID: installationID, revision: revision, basename: fileName)
            try Task.checkCancellation()
            var params: RuntimeObject = [
                "installationId": .string(installationID),
                "sourceRevision": .number(Double(revision)),
            ]
            if suppressOutbox { params["suppressOutbox"] = .bool(true) }
            let result = try await row(operation, params)
            return try Self.item(result)
        } catch { throw Self.failure(error) }
    }
    public func downloadScriptSource(from url: URL, installationID: String? = nil, enabled: Bool? = nil) async throws -> MusicScriptSourceItem {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let item = try await perform { service in
            var parameters: RuntimeObject = ["url": .string(url.absoluteString)]
            if let installationID, !installationID.isEmpty {
                parameters["installationId"] = .string(installationID)
            }
            if let enabled { parameters["enabled"] = .bool(enabled) }
            if suppressed { parameters["suppressOutbox"] = .bool(true) }
            let updated = try Self.item(await service.row("sources.download", parameters))
            if let installationID, !installationID.isEmpty {
                try await service.onSourceInvalidated?(installationID)
            }
            return updated
        }
        await notifyOutboxIfNetwork(item.id, suppressed: suppressed)
        return item
    }
    public func setScriptSourceEnabled(_ id: String, enabled: Bool) async throws -> MusicScriptSourceItem {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let item = try await perform { service in
            var parameters: RuntimeObject = ["installationId": .string(id)]
            if suppressed { parameters["suppressOutbox"] = .bool(true) }
            let updated = try Self.item(await service.row(enabled ? "sources.enable" : "sources.disable", parameters))
            if !enabled { try await service.onSourceInvalidated?(id) }
            return updated
        }
        await notifyOutboxIfNetwork(item.id, suppressed: suppressed)
        return item
    }
    public func setOnRemoved(_ handler: (@Sendable (String) async throws -> Void)?) { onRemoved = handler }
    public func setOnSourceInvalidated(_ handler: (@Sendable (String) async throws -> Void)?) { onSourceInvalidated = handler }
    public func removeScriptSource(_ id: String) async throws {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let wasNetwork = suppressed ? false : await isNetworkInstallation(id)
        try await perform { service in
            var parameters: RuntimeObject = ["installationId": .string(id)]
            if suppressed { parameters["suppressOutbox"] = .bool(true) }
            _ = try await service.call("sources.remove", parameters)
            try await service.onRemoved?(id)
        }
        if wasNetwork && !suppressed {
            SyncOutboxWriter.notifyReady(domain: "music_sources")
        }
    }
    public func scriptSourceDetail(_ id: String) async throws -> MusicScriptSourceDetail {
        try await perform { service in
            let value = try await service.row("sources.detail", ["installationId": .string(id)])
            return .init(item: try Self.item(value), networkURL: value["origin"]?.scriptField("url")?.scriptText,
                         rollbackAvailable: value["rollbackAvailable"] == .bool(true))
        }
    }
    public func editScriptSource(_ id: String, name: String, networkURL: String? = nil) async throws -> MusicScriptSourceItem {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let item = try await perform { service in
            var parameters: RuntimeObject = ["installationId": .string(id), "name": .string(name)]
            if let networkURL { parameters["url"] = .string(networkURL) }
            if suppressed { parameters["suppressOutbox"] = .bool(true) }
            return try Self.item(await service.row("sources.edit", parameters))
        }
        await notifyOutboxIfNetwork(item.id, suppressed: suppressed)
        return item
    }
    public func updateScriptSource(_ id: String) async throws -> MusicScriptSourceItem {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let item = try await perform { service in
            var parameters: RuntimeObject = ["installationId": .string(id)]
            if suppressed { parameters["suppressOutbox"] = .bool(true) }
            let updated = try Self.item(await service.row("sources.update", parameters))
            try await service.onSourceInvalidated?(id)
            return updated
        }
        await notifyOutboxIfNetwork(item.id, suppressed: suppressed)
        return item
    }
    public func updateScriptSource(_ id: String, data: Data, fileName: String) async throws -> MusicScriptSourceItem {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let item = try await perform { service in
            let updated = try await service.upload(data, fileName: fileName, operation: "sources.update",
                                                   installationID: id, suppressOutbox: suppressed)
            try await service.onSourceInvalidated?(id)
            return updated
        }
        await notifyOutboxIfNetwork(item.id, suppressed: suppressed)
        return item
    }
    public func rollbackScriptSource(_ id: String) async throws -> MusicScriptSourceItem {
        let suppressed = SQLiteSyncOutboxSuppression.isActive
        let item = try await perform { service in
            var parameters: RuntimeObject = ["installationId": .string(id)]
            if suppressed { parameters["suppressOutbox"] = .bool(true) }
            let updated = try Self.item(await service.row("sources.rollback", parameters))
            try await service.onSourceInvalidated?(id)
            return updated
        }
        await notifyOutboxIfNetwork(item.id, suppressed: suppressed)
        return item
    }
    public func checkScriptSource(_ id: String) async throws -> MusicScriptSourceItem {
        try await perform { service in
            try Self.item(await service.row("sources.check", ["installationId": .string(id)]))
        }
    }

    public func sources() async throws -> [MusicScriptDeclaration] {
        try await perform { service in
            try await service.rows().filter { $0["enabled"] == .bool(true) }.map(Self.declaration)
        }
    }
    public func source(installationID: String) async throws -> MusicScriptDeclaration {
        try await perform { service in
            try Self.declaration(await service.row("sources.detail", ["installationId": .string(installationID)]))
        }
    }
    public func resolve(source: MusicScriptDeclaration, songSource: MusicSongSource, quality: String) async throws -> MusicAudioDeliveryResult {
        try await perform { service in
            let result = try await service.execute(source, operation: "resolve", parameters: [
                "installationId": .string(source.item.id), "platform": .string(songSource.platform),
                "quality": .string(quality), "musicInfo": try MusicWireCodec.toRuntimeValue(songSource.musicInfo)
            ])
            guard let url = URL(string: try result[music: "url"].musicRequiredText()),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false else { throw MusicServiceError.invalidMediaCandidate }
            var headers: [String: String] = [:]
            for (key, value) in result[music: "headers"].objectValue ?? [:] {
                guard let text = value.stringValue else { throw MusicServiceError.invalidMediaCandidate }
                headers[key] = text
            }
            return .init(url: url, headers: headers, expiresAt: MusicWireCodec.date(result[music: "expiresAt"]),
                fileCachePolicy: true, duration: result[music: "duration"].musicNumber)
        }
    }
    public func lyrics(source: MusicScriptDeclaration, songSource: MusicSongSource) async throws -> MusicLyricsResult {
        try await perform { service in
            let result = try await service.execute(source, operation: "invoke", parameters: [
                "installationId": .string(source.item.id), "siteId": .string(songSource.platform),
                "operation": .string("lyric"), "payload": .object(["musicInfo": try MusicWireCodec.toRuntimeValue(songSource.musicInfo)])
            ])
            guard let text = result[music: "lyric"].stringValue else { throw MusicServiceError.invalidLyricResponse }
            return .init(sourceKey: songSource.sourceKey, text: text,
                translation: result[music: "tlyric"].musicText, romanization: result[music: "rlyric"].musicText)
        }
    }
    private func execute(_ source: MusicScriptDeclaration, operation: String, parameters: RuntimeObject) async throws -> RuntimeValue {
        guard source.item.enabled, [.idle, .starting, .ready].contains(source.item.state) else { throw MusicServiceError.sourceUnavailable }
        let value = try await call(operation, parameters)
        if operation == "resolve" {
            guard value[music: "installationId"] == .string(source.item.id),
                  value[music: "contentHash"] == .string(source.identity.contentHash),
                  let generation = value[music: "generation"].intValue, generation > 0 else { throw MusicServiceError.sourceUnavailable }
        }
        return value
    }

    private static func item(_ value: RuntimeObject) throws -> MusicScriptSourceItem {
        guard let id = value["installationId"]?.scriptText, let name = value["name"]?.scriptText,
              let version = value["version"]?.scriptText, case .bool(let enabled)? = value["enabled"],
              let state = value["state"]?.scriptText else { throw MusicServiceError.invalidResponse }
        guard let status = MusicScriptSourceItem.State(rawValue: state) else { throw MusicServiceError.invalidResponse }
        let origin: MusicScriptSourceItem.Origin
        switch value["origin"]?.scriptField("kind") {
        case .string("file"): origin = .file
        case .string("network"):
            guard let host = value["origin"]?.scriptField("host")?.scriptText else { throw MusicServiceError.invalidResponse }
            origin = .network(host: host)
        default: throw MusicServiceError.invalidResponse
        }
        let networkURL = value["origin"]?.scriptField("url")?.scriptText
        let capabilities = try capabilities(value)
        var check: MusicScriptSourceCheck?
        if case .object(let checked)? = value["check"] {
            guard let summary = checked["summary"]?.scriptText, let at = checked["checkedAt"]?.scriptInteger,
                  case .object(let sites)? = checked["sites"] else { throw MusicServiceError.invalidResponse }
            var states: [String: String] = [:]
            for platform in MusicPlatformID.allCases.map(\.rawValue) {
                guard let result = sites[platform] else { continue }
                guard let state = result.scriptField("state")?.scriptText else { throw MusicServiceError.invalidResponse }
                states[platform] = state
            }
            check = .init(summary: summary, checkedAt: Date(timeIntervalSince1970: Double(at) / 1000), platforms: states)
        }
        return .init(id: id, name: name, version: version, author: value["author"]?.scriptText ?? "",
            summary: value["description"]?.scriptText ?? "", homepage: value["homepage"]?.scriptText ?? "",
            origin: origin, platforms: capabilities.compactMap { MusicPlatformID(rawValue: $0.siteID) },
            enabled: enabled, state: status, check: check, networkURL: networkURL)
    }
    private static func capabilities(_ value: RuntimeObject) throws -> [MusicScriptCapability] {
        if value["sites"] == .null { return [] }
        guard case .object(let sites)? = value["sites"] else { throw MusicServiceError.invalidResponse }
        return try MusicPlatformID.allCases.compactMap { platform in
            guard let site = sites[platform.rawValue] else { return nil }
            guard case .array(let actions)? = site.scriptField("actions"), case .array(let qualities)? = site.scriptField("qualitys"),
                  actions.allSatisfy({ $0.scriptText != nil }), qualities.allSatisfy({ $0.scriptText != nil }) else {
                throw MusicServiceError.invalidResponse
            }
            guard actions.contains(where: { $0.scriptText == "musicUrl" }) else { return nil }
            return .init(siteID: platform.rawValue, title: value["name"]?.scriptText ?? "",
                         actions: actions.compactMap(\.scriptText), qualities: qualities.compactMap(\.scriptText))
        }
    }
    private static func declaration(_ value: RuntimeObject) throws -> MusicScriptDeclaration {
        let item = try item(value)
        guard let generation = value["generation"]?.intValue,
              let hash = value["contentHash"]?.stringValue,
              let execution = value["executionHash"]?.stringValue else { throw MusicServiceError.invalidResponse }
        return .init(item: item, generation: generation,
            identity: .init(version: item.version, contentHash: hash, revisionHash: execution),
            capabilities: try capabilities(value))
    }

    private static func failure(_ error: Error) -> MusicServiceError {
        if Task.isCancelled || error is CancellationError { return .cancelled }
        if let error = error as? MusicServiceError { return error }
        if let error = error as? RuntimeHTTPError {
            switch error {
            case .cancelled: return .cancelled
            case .timeout: return .timeout
            case .closed: return .closed
            case .connectionFailed: return .runtimeConnectionFailed
            case .invalidRequest: return .invalidRequest
            case .invalidResponse: return .invalidResponse
            case .remote(let code):
                switch code {
                case "NETWORK_ERROR", "UPSTREAM_HTTP": return .upstreamFailed
                case "UPSTREAM_FORMAT": return .upstreamInvalid
                case "TIMEOUT": return .timeout
                case "CANCELLED": return .cancelled
                case "STALE_SOURCE", "SOURCE_NOT_FOUND", "SOURCE_DISABLED", "CAPABILITY_UNAVAILABLE": return .sourceUnavailable
                case "CLOSED": return .closed
                case "SCRIPT_CLEANUP": return .scriptCleanupFailed
                case "CORRUPT_STORAGE": return .corruptStorage
                case "STORAGE_ERROR": return .storageFailed
                case "SCRIPT_ENCODING", "SCRIPT_INTEGRITY", "SCRIPT_PROTOCOL_ERROR": return .invalidScript
                case "INVALID_MEDIA_CANDIDATE", "MEDIA_UNAVAILABLE", "EXPIRED_MEDIA_CANDIDATE", "MEDIA_HEADERS_UNSUPPORTED", "RECORDING_MISMATCH":
                    return .invalidMediaCandidate
                case "TARGET_CHANGED": return .targetChanged
                case "INVALID_SOURCE_URL": return .insecureScriptURL
                case "SOURCE_DOWNLOAD_FAILED": return .scriptDownloadFailed
                case "ROLLBACK_UNAVAILABLE": return .sourceUnavailable
                case "PERMISSION_DENIED": return .permissionDenied
                case "LIMIT": return .limit
                case "PAYLOAD_TOO_LARGE": return .limit
                case "INVALID_REQUEST": return .invalidRequest
                default: return .scriptFailed
                }
            }
        }
        if error is RuntimeLaunchError { return .runtimeLaunchFailed }
        return .scriptFailed
    }
}

extension NativeMusicScriptService {
    public func exportTransferFields() async throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        let list = try await scriptSources()
        for item in list {
            guard case .network = item.origin else { continue }
            guard let url = item.networkURL, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            result.append([
                "installationId": item.id,
                "name": item.name,
                "sourceUrl": url,
                "enabled": item.enabled,
            ])
        }
        return result

    }
    public func importTransferFields(_ scriptsArr: [Any]) async throws -> SettingsTransferGroupResult {
        let allSources = try await scriptSources()
        let existing = allSources.filter { if case .network = $0.origin { return true }; return false }
        func normalizedURL(_ url: URL) -> String {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return url.absoluteString
            }
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            components.fragment = nil
            if (components.scheme == "http" && components.port == 80) || (components.scheme == "https" && components.port == 443) {
                components.port = nil
            }
            return components.url?.absoluteString ?? url.absoluteString
        }
        var existingByID: [String: MusicScriptSourceItem] = [:]
        var existingByKey: [String: [MusicScriptSourceItem]] = [:]
        var occupiedIDs = Set(allSources.map { $0.id.lowercased() })
        for item in existing {
            existingByID[item.id.lowercased()] = item
            if let raw = item.networkURL, let url = URL(string: raw) {
                existingByKey[normalizedURL(url), default: []].append(item)
            }
        }
        var imported: [MusicScriptSourceItem] = []
        var retainedIDs = Set<String>()
        var rows: [(url: URL, key: String, installationID: String?, name: String?, enabled: Bool?)] = []
        var seenIDs = Set<String>()
        var invalid = 0
        do {
            for raw in scriptsArr {
                try Task.checkCancellation()
                guard let obj = JSONObject.dict(raw) else { invalid += 1; continue }
                let urlText = (JSONObject.str(obj["sourceUrl"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !urlText.isEmpty, let url = URL(string: urlText),
                      let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host?.isEmpty == false,
                      url.user == nil, url.password == nil else { invalid += 1; continue }
                let installationID = JSONObject.str(obj["installationId"]).flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines))?.uuidString.lowercased() }
                if obj["installationId"] != nil && installationID == nil { invalid += 1; continue }
                if let installationID, !seenIDs.insert(installationID).inserted { invalid += 1; continue }
                let desiredName = JSONObject.str(obj["name"]).flatMap { let value = $0.trimmingCharacters(in: .whitespacesAndNewlines); return value.isEmpty ? nil : value }
                if obj["name"] != nil && desiredName == nil { invalid += 1 }
                let enabled = JSONObject.bool(obj["enabled"])
                if obj["enabled"] != nil && enabled == nil { invalid += 1 }
                rows.append((url, normalizedURL(url), installationID, desiredName, enabled))
            }
            if !scriptsArr.isEmpty && rows.isEmpty { return SettingsTransferGroupResult(domain: "music", group: "scripts", unadopted: invalid) }
            if invalid > 0 { retainedIDs.formUnion(existing.map { $0.id.lowercased() }) }
            var matches: [Int: MusicScriptSourceItem] = [:]
            var claimed = Set<String>()
            for (index, row) in rows.enumerated() {
                guard let id = row.installationID, let item = existingByID[id], claimed.insert(item.id.lowercased()).inserted else { continue }
                matches[index] = item
            }
            for (index, row) in rows.enumerated() where matches[index] == nil {
                if let item = existingByKey[row.key]?.first(where: { !claimed.contains($0.id.lowercased()) }) {
                    claimed.insert(item.id.lowercased())
                    matches[index] = item
                }
            }
            for (index, row) in rows.enumerated() {
                try Task.checkCancellation()
                let url = row.url
                let key = row.key
                let normalizedID = row.installationID
                let desiredName = row.name
                    let enabled = row.enabled ?? false
                let existingItem = matches[index]
                if let existingItem {
                    let idKey = existingItem.id.lowercased()
                    retainedIDs.insert(idKey)
                    occupiedIDs.insert(idKey)
                    var currentItem = existingItem
                    let existingKey = existingItem.networkURL.flatMap(URL.init(string:)).map(normalizedURL)
                    let targetEnabled = row.enabled ?? existingItem.enabled
                    if existingKey != key {
                        currentItem = try await downloadScriptSource(from: url, installationID: existingItem.id, enabled: targetEnabled)
                    }
                    if let desiredName, desiredName != currentItem.name {
                        currentItem = try await editScriptSource(currentItem.id, name: desiredName, networkURL: nil)
                    }
                    if existingKey == key && currentItem.enabled != targetEnabled {
                        currentItem = try await setScriptSourceEnabled(currentItem.id, enabled: targetEnabled)
                    }
                    continue
                }
                let targetID = normalizedID.flatMap { occupiedIDs.contains($0) ? nil : $0 }
                let downloaded = try await downloadScriptSource(from: url, installationID: targetID, enabled: enabled)
                occupiedIDs.insert(downloaded.id.lowercased())
                imported.append(downloaded)
                if let desiredName, desiredName != downloaded.name {
                    imported[imported.count - 1] = try await editScriptSource(downloaded.id, name: desiredName, networkURL: nil)
                }
                if enabled != imported[imported.count - 1].enabled {
                    imported[imported.count - 1] = try await setScriptSourceEnabled(imported[imported.count - 1].id, enabled: enabled)
                }
            }
        } catch {
            for item in imported {
                do { try await removeScriptSource(item.id) }
                catch { throw error }
            }
            throw error
        }
        let removed = existing.filter { !retainedIDs.contains($0.id.lowercased()) }
        for item in removed {
            try await removeScriptSource(item.id)
        }
        return SettingsTransferGroupResult(domain: "music", group: "scripts", applied: rows.count,
            removed: removed.count, unadopted: invalid, touched: !rows.isEmpty || !removed.isEmpty)
    }
}

public struct MusicScriptDeclaration: Sendable, Equatable {
    public let item: MusicScriptSourceItem
    public let generation: Int
    public let identity: MusicScriptIdentity
    public let capabilities: [MusicScriptCapability]
}

public struct MusicScriptSourceDetail: Sendable {
    public let item: MusicScriptSourceItem
    public let networkURL: String?
    public let rollbackAvailable: Bool
}
