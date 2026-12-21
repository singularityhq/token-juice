// CONTRACT — HistoryStore
// GUARANTEES:
//   - Append-only SQLite time-series store (`history.sqlite`, WAL mode, file mode 0600) using system SQLite3.
//   - Records live quota readings (account_id, provider_id, plan_name, window_kind, used_pct, projected_pct,
//     resets_at, spent/budget amounts) for future trend analysis.
//   - Zero secrets stored: never writes credentials, emails, tokens, or file paths.
//   - Fail-soft on I/O errors so monitoring UI is never blocked by history persistence.

import Darwin
import Foundation
import SQLite3

public struct QuotaSample: Sendable, Equatable {
    public let ts: Int64
    public let accountId: String
    public let providerId: String
    public let accountLabel: String
    public let planName: String?
    public let status: String
    public let windowKind: String
    public let windowLabel: String
    public let usedPct: Double
    public let projectedPct: Double?
    public let resetsAt: Int64?
    public let spentAmount: Double?
    public let budgetAmount: Double?
    public let currency: String?
}

private final class SQLiteHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { sqlite3_close(pointer) }
}

public actor HistoryStore {
    public static var defaultURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("TokenJuice/history.sqlite")
    }

    private let dbURL: URL
    private var handleBox: SQLiteHandle?

    public init(url: URL = HistoryStore.defaultURL) {
        self.dbURL = url
    }

    private func openIfNeeded() -> OpaquePointer? {
        if let handleBox { return handleBox.pointer }
        let fm = FileManager.default
        let dir = dbURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        } catch {
            return nil
        }

        let existed = fm.fileExists(atPath: dbURL.path)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        if !existed {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbURL.path)
        }

        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS quota_samples (
            id            INTEGER PRIMARY KEY AUTOINCREMENT,
            ts            INTEGER NOT NULL,
            account_id    TEXT NOT NULL,
            provider_id   TEXT NOT NULL,
            account_label TEXT NOT NULL,
            plan_name     TEXT,
            status        TEXT NOT NULL,
            window_kind   TEXT NOT NULL,
            window_label  TEXT NOT NULL,
            used_pct      REAL NOT NULL,
            projected_pct REAL,
            resets_at     INTEGER,
            spent_amount  REAL,
            budget_amount REAL,
            currency      TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_quota_samples_acct_ts
            ON quota_samples(account_id, window_kind, ts);
        """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        self.handleBox = SQLiteHandle(handle)
        return handle
    }

    /// Appends one row per window for every `.live` snapshot in a single transaction.
    public func record(snapshots: [AccountSnapshot], at now: Date = Date()) {
        let live = snapshots.filter { $0.status == .live && !$0.windows.isEmpty }
        guard !live.isEmpty, let db = openIfNeeded() else { return }

        let ts = Int64(now.timeIntervalSince1970)
        let sql = """
        INSERT INTO quota_samples (
            ts, account_id, provider_id, account_label, plan_name, status,
            window_kind, window_label, used_pct, projected_pct, resets_at,
            spent_amount, budget_amount, currency
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else { return }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        func bindText(_ idx: Int32, _ value: String?) {
            if let value {
                sqlite3_bind_text(stmt, idx, value, -1, transient)
            } else {
                sqlite3_bind_null(stmt, idx)
            }
        }
        func bindDouble(_ idx: Int32, _ value: Double?) {
            if let value, value.isFinite {
                sqlite3_bind_double(stmt, idx, value)
            } else {
                sqlite3_bind_null(stmt, idx)
            }
        }

        var ok = true
        for snap in live {
            for w in snap.windows {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, ts)
                bindText(2, snap.account.id)
                bindText(3, snap.account.providerId.rawValue)
                bindText(4, snap.account.label)
                bindText(5, snap.planName)
                bindText(6, snap.status.rawValue)
                bindText(7, w.kind.rawValue)
                bindText(8, w.label)
                sqlite3_bind_double(stmt, 9, w.usedPct.isFinite ? w.usedPct : 0)
                bindDouble(10, w.projectedPct)
                if let reset = w.resetsAt {
                    sqlite3_bind_int64(stmt, 11, Int64(reset.timeIntervalSince1970))
                } else {
                    sqlite3_bind_null(stmt, 11)
                }
                bindDouble(12, w.spentAmount)
                bindDouble(13, w.budgetAmount)
                bindText(14, w.currency)

                if sqlite3_step(stmt) != SQLITE_DONE {
                    ok = false
                    break
                }
            }
            if !ok { break }
        }

        _ = sqlite3_exec(db, ok ? "COMMIT;" : "ROLLBACK;", nil, nil, nil)
    }

    /// Reads recorded samples (optionally filtered by accountId and minimum timestamp), ordered oldest-first.
    public func readSamples(accountId: String? = nil, since: Date? = nil) -> [QuotaSample] {
        guard let db = openIfNeeded() else { return [] }
        var clauses: [String] = []
        if accountId != nil { clauses.append("account_id = ?") }
        if since != nil { clauses.append("ts >= ?") }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT ts, account_id, provider_id, account_label, plan_name, status,
               window_kind, window_label, used_pct, projected_pct, resets_at,
               spent_amount, budget_amount, currency
        FROM quota_samples \(whereSQL)
        ORDER BY ts ASC, id ASC;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var bindIdx: Int32 = 1
        if let accountId {
            sqlite3_bind_text(stmt, bindIdx, accountId, -1, transient)
            bindIdx += 1
        }
        if let since {
            sqlite3_bind_int64(stmt, bindIdx, Int64(since.timeIntervalSince1970))
        }

        func colText(_ idx: Int32) -> String? {
            guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
                  let ptr = sqlite3_column_text(stmt, idx) else { return nil }
            return String(cString: ptr)
        }
        func colDouble(_ idx: Int32) -> Double? {
            sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, idx)
        }
        func colInt64(_ idx: Int32) -> Int64? {
            sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, idx)
        }

        var rows: [QuotaSample] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(QuotaSample(
                ts: sqlite3_column_int64(stmt, 0),
                accountId: colText(1) ?? "",
                providerId: colText(2) ?? "",
                accountLabel: colText(3) ?? "",
                planName: colText(4),
                status: colText(5) ?? "",
                windowKind: colText(6) ?? "",
                windowLabel: colText(7) ?? "",
                usedPct: sqlite3_column_double(stmt, 8),
                projectedPct: colDouble(9),
                resetsAt: colInt64(10),
                spentAmount: colDouble(11),
                budgetAmount: colDouble(12),
                currency: colText(13)
            ))
        }
        return rows
    }
}
