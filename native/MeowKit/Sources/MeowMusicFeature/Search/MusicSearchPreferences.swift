// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
#if os(iOS) || os(macOS)
import Combine

@MainActor public final class MusicSearchPreferencesStore: ObservableObject {
    @Published public private(set) var preferences = MusicSearchPreferences()
    @Published public private(set) var persistenceError: String?
    private let service: MusicPreferencesService
    private var revision = 0
    private var closed = false

    public init(service: MusicPreferencesService) { self.service = service }
    public func reload() async {
        guard !closed else { return }
        do {
            let result = try await service.searchPreferences()
            guard !closed else { return }
            preferences = result.preferences; revision = result.revision; persistenceError = nil
        } catch { persistenceError = MusicServiceError.sanitized(error).localizedDescription }
    }
    @discardableResult
    public func update(_ value: MusicSearchPreferences) async -> Bool {
        guard !closed else { return false }
        guard preferences != value else { return true }
        do {
            let result = try await service.updateSearchPreferences(value, expectedRevision: revision)
            preferences = result.preferences; revision = result.revision; persistenceError = nil
            return true
        } catch {
            persistenceError = MusicServiceError.sanitized(error).localizedDescription
            return false
        }
    }
    public func close() async { closed = true }
}
#endif
