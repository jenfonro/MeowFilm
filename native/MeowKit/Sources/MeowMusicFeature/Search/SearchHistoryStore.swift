// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowStorage
#if os(iOS) || os(macOS)
import Combine

public struct SearchHistoryEntry: Codable, Equatable, Sendable, Identifiable {
    public let text: String
    // Match exact keyword identity; do not fold case or Unicode spelling.
    public var id: String { Data(text.utf8).base64EncodedString() }
    public init(text: String) { self.text = text }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

/// Device-local keyword history, not music platform/account preferences.
/// Its typed keyword rows are independent of platform search preferences.
@MainActor public final class SearchHistoryStore: ObservableObject {
    @Published public private(set) var entries: [SearchHistoryEntry] = []
    @Published public private(set) var persistenceError: String?
    private var database: SQLiteDatabase?
    private var closed = false

    public init(database: SQLiteDatabase? = nil) { self.database = database }
    public func bind(database: SQLiteDatabase) async {
        guard self.database == nil, !closed else { return }
        self.database = database
        await reload()
    }
    public func reload() async {
        guard !closed, let database else { return }
        do {
            let result = try await database.read { try SearchHistoryRepository.load($0) }
            guard !closed else { return }
            entries = result
            persistenceError = nil
        } catch { if !closed { persistenceError = "搜索历史读取失败" } }
    }
    public func record(_ keyword: String) async {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !keyword.isEmpty else { return }
        do {
            let result: [SearchHistoryEntry]
            if let database {
                result = try await database.transaction { db in
                    try SearchHistoryRepository.record(keyword, db)
                }
            } else {
                let entry = SearchHistoryEntry(text: keyword)
                result = [entry] + entries.filter { $0.id != entry.id }
            }
            if !closed { entries = result; persistenceError = nil }
        } catch { if !closed { persistenceError = "搜索历史保存失败" } }
    }
    public func remove(_ keyword: String) async {
        guard !closed, !keyword.isEmpty else { return }
        do {
            let result: [SearchHistoryEntry]
            if let database {
                result = try await database.transaction { db in
                    try SearchHistoryRepository.remove(keyword, db)
                }
            } else {
                let id = SearchHistoryEntry(text: keyword).id
                result = entries.filter { $0.id != id }
            }
            if !closed { entries = result; persistenceError = nil }
        } catch { if !closed { persistenceError = "搜索历史删除失败" } }
    }
    public func clear() async {
        guard !closed else { return }
        do {
            if let database { try await database.transaction { try SearchHistoryRepository.clear($0) } }
            if !closed { entries = []; persistenceError = nil }
        } catch { if !closed { persistenceError = "搜索历史清除失败" } }
    }
    public func flush() async throws {
        guard let database, database.isAvailable else { return }
        try await database.flush()
    }
    public func close() async throws {
        closed = true
        try await flush()
    }
}
#endif
