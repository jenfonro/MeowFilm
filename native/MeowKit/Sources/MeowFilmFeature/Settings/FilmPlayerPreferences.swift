import Foundation
import MeowJSON
import Combine
import MeowContracts
import MeowDebug
import MeowStorage

public enum FilmPlayerTapAction: String, Codable, Sendable, CaseIterable {
    case none, toggleControls, playPause, seek

    public var title: String {
        switch self {
        case .none: return "无操作"
        case .toggleControls: return "显示/隐藏播放栏"
        case .playPause: return "播放/暂停"
        case .seek: return "快进/快退"
        }
    }
}

/// Device-local playback controls, separate from Node-owned matching preferences.
public struct FilmPlayerPreferences: Codable, Equatable, Sendable {
    public var engine: PlaybackVideoEngine = .ksplayer
    public var videoScale: FilmVideoScale = .fit
    public var defaultRate: Double = 1
    public var holdRate: Double = 2
    public var seekStep: Double = 15
    public var showsControlCenter = true
    public var recognizesChapters = true
    public var singleTapCenter: FilmPlayerTapAction = .toggleControls
    public var singleTapSides: FilmPlayerTapAction = .toggleControls
    public var doubleTapCenter: FilmPlayerTapAction = .playPause
    public var doubleTapSides: FilmPlayerTapAction = .playPause
    public var swipeVolume = true
    public var swipeBrightness = true
    public var swipeSeek = true
    public var swipeEpisodes = true
    public var hapticHold = true
    public var hapticBrightness = true
    public var hapticVolume = true
    public var hapticSeek = true

    public init() {}

    public static func defaultRates(for engine: PlaybackVideoEngine) -> [Double] {
        [1, 1.25, 1.5, 2, 3].filter { $0 <= engine.maximumRate }
    }

    public static func holdRates(for engine: PlaybackVideoEngine) -> [Double] {
        [2, 3, 4, 6, 8].filter { $0 <= engine.maximumRate }
    }

    public static let seekSteps: [Double] = [5, 10, 15, 20, 30, 60]

    /// Validate product choices before applying the selected engine's rate limit.
    /// Switching back restores choices, not the former high-rate values.
    public mutating func normalize() throws {
        guard Self.defaultRates(for: .ksplayer).contains(defaultRate),
              Self.holdRates(for: .ksplayer).contains(holdRate),
              Self.seekSteps.contains(seekStep),
              singleTapCenter != .seek,
              doubleTapCenter == .none || doubleTapCenter == .playPause,
              doubleTapSides != .toggleControls else {
            throw FilmPlayerPreferencesError.invalidPreferences
        }
        defaultRate = min(defaultRate, engine.maximumRate)
        holdRate = min(holdRate, engine.maximumRate)
    }

    func hasSameGestureSettings(as other: Self) -> Bool {
        holdRate == other.holdRate && seekStep == other.seekStep &&
            singleTapCenter == other.singleTapCenter && singleTapSides == other.singleTapSides &&
            doubleTapCenter == other.doubleTapCenter && doubleTapSides == other.doubleTapSides &&
            swipeVolume == other.swipeVolume && swipeBrightness == other.swipeBrightness &&
            swipeSeek == other.swipeSeek && swipeEpisodes == other.swipeEpisodes &&
            hapticHold == other.hapticHold && hapticBrightness == other.hapticBrightness &&
            hapticVolume == other.hapticVolume && hapticSeek == other.hapticSeek
    }
}

private enum FilmPlayerPreferencesError: LocalizedError {
    case invalidPreferences
    var errorDescription: String? { "播放器偏好无效" }
}

/// App composition shares this owner with settings and the film player.
@MainActor
public final class FilmPlayerPreferencesStore: ObservableObject {
    @Published public private(set) var preferences = FilmPlayerPreferences()
    @Published public private(set) var persistenceError: String?
    public var hasLoadError: Bool { persistenceError != nil }
    private var database: SQLiteDatabase?
    private var tail: Task<Void, Never>?
    private var closed = false

    /// An unbound owner is ephemeral. The product binds its one database before
    /// publishing settings or admitting playback.
    public init(database: SQLiteDatabase? = nil) {
        self.database = database
    }
    public func bind(database: SQLiteDatabase) async {
        guard self.database == nil, !closed else { return }
        self.database = database
        await reload()
    }

    public func reload() async {
        guard !closed, let database else { return }
        let previous = tail
        let work = Task {
            await previous?.value
            do {
                let next = try await database.read { try FilmPlayerPreferencesRepository.load($0) }
                if preferences != next { preferences = next }; persistenceError = nil
            } catch { persistenceError = "播放器偏好读取失败" }
        }
        tail = work
        await work.value
    }

    @discardableResult
    public func set<Value>(_ keyPath: WritableKeyPath<FilmPlayerPreferences, Value>, _ value: Value) async -> Bool {
        await mutate { $0[keyPath: keyPath] = value }
    }

    @discardableResult
    public func replace(_ candidate: FilmPlayerPreferences) async -> Bool {
        await mutate { $0 = candidate }
    }

    private func mutate(_ apply: @escaping @Sendable (inout FilmPlayerPreferences) -> Void) async -> Bool {
        guard !closed, !hasLoadError else { return false }
        let previous = tail
        let work = Task {
            await previous?.value
            do {
                let next: FilmPlayerPreferences
                if let database {
                    next = try await database.transaction { db in
                        var updated = try FilmPlayerPreferencesRepository.load(db)
                        apply(&updated)
                        try updated.normalize()
                        try FilmPlayerPreferencesRepository.save(updated, db)
                        return updated
                    }
                } else {
                    var local = preferences; apply(&local); try local.normalize(); next = local
                }
                if preferences != next { preferences = next }; persistenceError = nil
                return true
            } catch {
                persistenceError = "播放器偏好保存失败"
                return false
            }
        }
        tail = Task { _ = await work.value }
        return await work.value
    }
    public func close() async {
        closed = true
        await tail?.value
        guard let database, database.isAvailable, !hasLoadError else { return }
        do { try await database.flush() }
        catch { DebugRuntime.logError(.storage, sub: "film.player-preferences", event: "flush.error", error: error) }
    }
}

extension FilmPlayerPreferencesStore {
    public func exportTransferFields() -> [String: Any] {
        [
                    "engine": preferences.engine.rawValue,
                    "videoScale": preferences.videoScale.rawValue,
                    "defaultRate": preferences.defaultRate,
                    "holdRate": preferences.holdRate,
                    "seekStep": preferences.seekStep,
                    "showsControlCenter": preferences.showsControlCenter,
                    "recognizesChapters": preferences.recognizesChapters,
                    "singleTapCenter": preferences.singleTapCenter.rawValue,
                    "singleTapSides": preferences.singleTapSides.rawValue,
                    "doubleTapCenter": preferences.doubleTapCenter.rawValue,
                    "doubleTapSides": preferences.doubleTapSides.rawValue,
                    "swipeVolume": preferences.swipeVolume,
                    "swipeBrightness": preferences.swipeBrightness,
                    "swipeSeek": preferences.swipeSeek,
                    "swipeEpisodes": preferences.swipeEpisodes,
                    "hapticHold": preferences.hapticHold,
                    "hapticBrightness": preferences.hapticBrightness,
                    "hapticVolume": preferences.hapticVolume,
                    "hapticSeek": preferences.hapticSeek,
                ]
    }
    public func importTransferFields(_ fields: JSONObject.Fields) async throws {
            let current = preferences
            var candidate = current
            if let value = fields["videoScale"] {
                guard let raw = value as? String, let scale = FilmVideoScale(rawValue: raw) else {
                    throw FilmPlayerPreferencesError.invalidPreferences
                }
                candidate.videoScale = scale
            }
            if let raw = JSONObject.str(fields["engine"]), let eng = PlaybackVideoEngine(rawValue: raw) {
                candidate.engine = eng
            }
            if let r = JSONObject.double(fields["defaultRate"]), FilmPlayerPreferences.defaultRates(for: .ksplayer).contains(r) {
                candidate.defaultRate = min(r, candidate.engine.maximumRate)
            }
            if let hr = JSONObject.double(fields["holdRate"]), FilmPlayerPreferences.holdRates(for: .ksplayer).contains(hr) {
                candidate.holdRate = min(hr, candidate.engine.maximumRate)
            }
            if let ss = JSONObject.double(fields["seekStep"]), FilmPlayerPreferences.seekSteps.contains(ss) {
                candidate.seekStep = ss
            }
            if let b = JSONObject.bool(fields["showsControlCenter"]) { candidate.showsControlCenter = b }
            if let b = JSONObject.bool(fields["recognizesChapters"]) { candidate.recognizesChapters = b }
            if let raw = JSONObject.str(fields["singleTapCenter"]), let act = FilmPlayerTapAction(rawValue: raw), act != .seek {
                candidate.singleTapCenter = act
            }
            if let raw = JSONObject.str(fields["singleTapSides"]), let act = FilmPlayerTapAction(rawValue: raw) {
                candidate.singleTapSides = act
            }
            if let raw = JSONObject.str(fields["doubleTapCenter"]), let act = FilmPlayerTapAction(rawValue: raw),
               act == .none || act == .playPause {
                candidate.doubleTapCenter = act
            }
            if let raw = JSONObject.str(fields["doubleTapSides"]), let act = FilmPlayerTapAction(rawValue: raw),
               act != .toggleControls {
                candidate.doubleTapSides = act
            }
            if let b = JSONObject.bool(fields["swipeVolume"]) { candidate.swipeVolume = b }
            if let b = JSONObject.bool(fields["swipeBrightness"]) { candidate.swipeBrightness = b }
            if let b = JSONObject.bool(fields["swipeSeek"]) { candidate.swipeSeek = b }
            if let b = JSONObject.bool(fields["swipeEpisodes"]) { candidate.swipeEpisodes = b }
            if let b = JSONObject.bool(fields["hapticHold"]) { candidate.hapticHold = b }
            if let b = JSONObject.bool(fields["hapticBrightness"]) { candidate.hapticBrightness = b }
            if let b = JSONObject.bool(fields["hapticVolume"]) { candidate.hapticVolume = b }
            if let b = JSONObject.bool(fields["hapticSeek"]) { candidate.hapticSeek = b }
            try candidate.normalize()
            guard !closed else { throw SQLiteStorageError.closed }
            let candidateToSave = candidate
            await tail?.value
            if let database { try await database.transaction { try FilmPlayerPreferencesRepository.save(candidateToSave, $0) } }
            preferences = candidate; persistenceError = nil
    }
}
