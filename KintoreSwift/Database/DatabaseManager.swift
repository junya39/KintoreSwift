
//  DatabaseManager.swift

import Foundation
import SQLite3

final class DatabaseManager {
    static let shared = DatabaseManager()
    private var db: OpaquePointer?

    private let defaultExerciseCatalog: [(bodyPart: String, names: [String])] = [
        ("胸", ["ベンチプレス", "インクラインベンチプレス", "ダンベルプレス", "ペクトラルフライ", "ケーブルクロスオーバー"]),
        ("背中", ["ラットプルダウン", "シーテッドロー", "ワンハンドロー", "チンニング", "デッドリフト"]),
        ("脚", ["スクワット", "レッグプレス", "レッグエクステンション", "レッグカール", "ブルガリアンスクワット"]),
        ("肩", ["ショルダープレス", "サイドレイズ", "リアレイズ", "フロントレイズ", "アーノルドプレス"]),
        ("腕", ["アームカール", "ハンマーカール", "トライセプスプレスダウン", "ディップス", "オーバーヘッドエクステンション"]),
        ("腹筋", ["クランチ", "レッグレイズ", "アブローラー", "プランク", "ケーブルクランチ"])
    ]

    private var defaultExerciseNames: Set<String> {
        Set(defaultExerciseCatalog.flatMap { $0.names })
    }

    /// 旧バージョンで既定種目として配っていた種目名。
    /// 既定種目から外したときの後片付け（一度きり）にだけ使う。
    private let legacyDefaultExerciseNames: Set<String> = [
        "ペクトラル",
        "インクラインダンベルプレス",
        "ケーブルだっちゅーの",
        "Tバーロウ",
        "Tバーロウ（バーベル）",
        "ラットプル（ナロー）",
        "ラットプルダウン（ナロー）",
        "プーリーロウ",
        "アダクター",
        "インクラインアームカール",
        "ワンハンドオーバーエクステンション"
    ]

    /// 一度だけ実行するマイグレーションの適用済みフラグを表すキー
    private enum MigrationKey {
        static let legacyDefaultExerciseCleanup = "legacy_default_exercise_cleanup_v1"
    }

    private static func defaultDatabaseURL() -> URL {
        try! FileManager.default
            .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("kintore.db")
    }

    private convenience init() {
        self.init(databaseURL: DatabaseManager.defaultDatabaseURL())
    }

    /// テストから任意のDBファイルを指定して起動時処理を再現するための初期化。
    init(databaseURL: URL) {
        openDatabase(at: databaseURL)
        createTables()
    }

    deinit {
        if db != nil {
            sqlite3_close(db)
        }
    }

    // MARK: - Formatters
    /// DBに保存している日付フォーマット（insert / select で必ず統一）
    private lazy var isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        // insert() でこれを使って保存している前提（あなたの現状に合わせる）
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// 旧データ（小数秒なし）も混在している可能性があるためのフォールバック
    private lazy var isoFormatterNoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private func parseISODate(_ text: String) -> Date {
        if let d = isoFormatter.date(from: text) { return d }
        if let d = isoFormatterNoFraction.date(from: text) { return d }
        return Date()
    }

    // MARK: - DBを開く
    private func openDatabase(at fileURL: URL) {
        if sqlite3_open(fileURL.path, &db) != SQLITE_OK {
            print("❌ データベースを開けません")
        } else {
            print("✅ データベースを開きました: \(fileURL.path)")
        }
    }

    // MARK: - テーブル作成 & マイグレーション
    private func createTables() {
        guard db != nil else {
            print("❌ DBがnilのためテーブル作成できません")
            return
        }

        // 基本のsetsテーブル（新規インストール時用）
        let createTableQuery = """
        CREATE TABLE IF NOT EXISTS sets (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            date TEXT NOT NULL,
            bodyPart TEXT,
            exercise TEXT,
            weight REAL,
            reps INTEGER,
            note TEXT,
            side TEXT
        );
        """
        if sqlite3_exec(db, createTableQuery, nil, nil, nil) != SQLITE_OK {
            print("❌ sets テーブル作成失敗")
        } else {
            print("✅ sets テーブル確認完了")
        }

        // 既存DBに side カラムがなければ追加
        migrateSideColumnIfNeeded()

        createSchemaMetaTableIfNeeded()
        createExerciseTableIfNeeded()
        createDeletedExerciseTableIfNeeded()
        syncDefaultExercises()
        createUserStatusTableIfNeeded()
    }

    /// 既存の sets テーブルに side カラムが無い場合は追加する
    private func migrateSideColumnIfNeeded() {
        guard db != nil else { return }

        let pragmaQuery = "PRAGMA table_info(sets);"
        var stmt: OpaquePointer?
        var hasSideColumn = false

        if sqlite3_prepare_v2(db, pragmaQuery, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(stmt, 1) {
                    let name = String(cString: namePtr)
                    if name == "side" {
                        hasSideColumn = true
                        break
                    }
                }
            }
        }
        sqlite3_finalize(stmt)

        if !hasSideColumn {
            let alterQuery = "ALTER TABLE sets ADD COLUMN side TEXT;"
            if sqlite3_exec(db, alterQuery, nil, nil, nil) == SQLITE_OK {
                print("✅ sets テーブルに side カラムを追加しました")
            } else {
                print("❌ side カラム追加に失敗しました")
            }
        }
    }

    // MARK: - マイグレーション管理
    /// 一度だけ実行したいマイグレーションの適用状況を持つテーブル
    private func createSchemaMetaTableIfNeeded() {
        guard db != nil else { return }

        let query = """
        CREATE TABLE IF NOT EXISTS schema_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """
        if sqlite3_exec(db, query, nil, nil, nil) != SQLITE_OK {
            print("❌ schema_meta テーブル作成失敗")
        } else {
            print("✅ schema_meta テーブル確認完了")
        }
    }

    private func isMigrationApplied(_ key: String) -> Bool {
        let query = "SELECT 1 FROM schema_meta WHERE key = ? LIMIT 1;"
        var stmt: OpaquePointer?
        var applied = false

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, nil)
            applied = sqlite3_step(stmt) == SQLITE_ROW
        }
        sqlite3_finalize(stmt)

        return applied
    }

    private func markMigrationApplied(_ key: String) {
        let query = "INSERT OR REPLACE INTO schema_meta (key, value) VALUES (?, ?);"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (isoFormatter.string(from: Date()) as NSString).utf8String, -1, nil)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - 種目テーブル
    func createExerciseTableIfNeeded() {
        guard db != nil else { return }

        let query = """
        CREATE TABLE IF NOT EXISTS exercises (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            bodyPart TEXT NOT NULL
        );
        """
        if sqlite3_exec(db, query, nil, nil, nil) != SQLITE_OK {
            print("❌ exercises テーブル作成失敗")
        } else {
            print("✅ exercises テーブル確認完了")
        }
    }

    func createDeletedExerciseTableIfNeeded() {
        guard db != nil else { return }

        let query = """
        CREATE TABLE IF NOT EXISTS deleted_exercises (
            name TEXT PRIMARY KEY
        );
        """
        if sqlite3_exec(db, query, nil, nil, nil) != SQLITE_OK {
            print("❌ deleted_exercises テーブル作成失敗")
        } else {
            print("✅ deleted_exercises テーブル確認完了")
        }
    }

    /// 起動のたびに走る種目マスターの同期。
    ///
    /// 「不足している既定種目を補う」だけの非破壊処理に限定してある。
    /// ユーザーが自分で追加した種目や、自分で削除した種目には触れない。
    private func syncDefaultExercises() {
        guard db != nil else { return }

        cleanupLegacyDefaultExercisesOnce()

        // ユーザーが消した既定種目は復活させない（消したものが起動のたびに戻るのを防ぐ）
        let deletedNames = fetchDeletedExerciseNames()

        for item in defaultExerciseCatalog {
            for name in item.names where !deletedNames.contains(name) {
                ensureExerciseExists(name: name, bodyPart: item.bodyPart)
            }
        }
    }

    /// 既定種目から外した旧種目名の後片付けを、DBごとに一度だけ実行する。
    ///
    /// 以前はこの削除を起動のたびに無条件で走らせていたため、
    /// 「プーリーロウ」のように旧既定種目だった名前をユーザーが自分で追加し直しても、
    /// 次の起動で exercises テーブルから必ず消えてしまっていた。
    /// 適用済みフラグで一度きりに限定し、さらに1件でも記録がある種目は残すことで、
    /// ユーザーが実際に使っている種目を削除しないようにする。
    private func cleanupLegacyDefaultExercisesOnce() {
        guard !isMigrationApplied(MigrationKey.legacyDefaultExerciseCleanup) else { return }

        let currentDefaults = defaultExerciseNames

        for name in legacyDefaultExerciseNames
        where !currentDefaults.contains(name) && !hasWorkoutRecords(for: name) {
            deleteExerciseRow(named: name)
        }

        markMigrationApplied(MigrationKey.legacyDefaultExerciseCleanup)
    }

    /// その種目名の筋トレ記録が1件でもあるか
    private func hasWorkoutRecords(for exerciseName: String) -> Bool {
        let query = "SELECT 1 FROM sets WHERE exercise = ? LIMIT 1;"
        var stmt: OpaquePointer?
        var exists = false

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (exerciseName as NSString).utf8String, -1, nil)
            exists = sqlite3_step(stmt) == SQLITE_ROW
        }
        sqlite3_finalize(stmt)

        return exists
    }

    private func deleteExerciseRow(named name: String) {
        let query = "DELETE FROM exercises WHERE name = ?;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (name as NSString).utf8String, -1, nil)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func ensureExerciseExists(name: String, bodyPart: String) {
        let ids = fetchExerciseIDs(named: name)

        if let firstID = ids.first {
            updateExercise(id: firstID, bodyPart: bodyPart)
            deleteDuplicateExerciseRows(named: name, keeping: firstID)
        } else {
            insertDefaultExercise(name: name, bodyPart: bodyPart)
        }
    }

    private func fetchExerciseIDs(named name: String) -> [Int] {
        let query = "SELECT id FROM exercises WHERE name = ? ORDER BY id ASC;"
        var stmt: OpaquePointer?
        var ids: [Int] = []

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (name as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                ids.append(Int(sqlite3_column_int(stmt, 0)))
            }
        }
        sqlite3_finalize(stmt)

        return ids
    }

    private func updateExercise(id: Int, bodyPart: String) {
        let query = "UPDATE exercises SET bodyPart = ? WHERE id = ?;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (bodyPart as NSString).utf8String, -1, nil)
            sqlite3_bind_int(stmt, 2, Int32(id))
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func deleteDuplicateExerciseRows(named name: String, keeping id: Int) {
        let query = "DELETE FROM exercises WHERE name = ? AND id != ?;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (name as NSString).utf8String, -1, nil)
            sqlite3_bind_int(stmt, 2, Int32(id))
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func insertDefaultExercise(name: String, bodyPart: String) {
        let query = "INSERT INTO exercises (name, bodyPart) VALUES (?, ?);"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (name as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (bodyPart as NSString).utf8String, -1, nil)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    func createUserStatusTableIfNeeded() {
        guard db != nil else { return }

        let query = """
        CREATE TABLE IF NOT EXISTS user_status (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            level INTEGER NOT NULL DEFAULT 1,
            current_xp INTEGER NOT NULL DEFAULT 0,
            power INTEGER NOT NULL DEFAULT 0,
            endurance INTEGER NOT NULL DEFAULT 0,
            baselines TEXT NOT NULL DEFAULT '{}'
        );
        """

        if sqlite3_exec(db, query, nil, nil, nil) != SQLITE_OK {
            print("❌ user_status テーブル作成失敗")
            return
        }

        let seedQuery = """
        INSERT OR IGNORE INTO user_status (id, level, current_xp, power, endurance, baselines)
        VALUES (1, 1, 0, 0, 0, '{}');
        """

        if sqlite3_exec(db, seedQuery, nil, nil, nil) != SQLITE_OK {
            print("❌ user_status 初期データ作成失敗")
        } else {
            print("✅ user_status テーブル確認完了")
        }
    }

    func fetchUserStatus() -> (
        level: Int,
        currentXP: Int,
        power: Int,
        endurance: Int,
        baselinesJSON: String
    )? {
        guard db != nil else { return nil }

        let query = """
        SELECT level, current_xp, power, endurance, baselines
        FROM user_status
        WHERE id = 1
        LIMIT 1;
        """
        var stmt: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }

        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let level = Int(sqlite3_column_int(stmt, 0))
        let currentXP = Int(sqlite3_column_int(stmt, 1))
        let power = Int(sqlite3_column_int(stmt, 2))
        let endurance = Int(sqlite3_column_int(stmt, 3))
        let baselinesJSON = sqlite3_column_text(stmt, 4).flatMap { String(cString: $0) } ?? "{}"

        return (level, currentXP, power, endurance, baselinesJSON)
    }

    func saveUserStatus(
        level: Int,
        currentXP: Int,
        power: Int,
        endurance: Int,
        baselinesJSON: String
    ) {
        guard db != nil else { return }

        let query = """
        INSERT INTO user_status (id, level, current_xp, power, endurance, baselines)
        VALUES (1, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            level = excluded.level,
            current_xp = excluded.current_xp,
            power = excluded.power,
            endurance = excluded.endurance,
            baselines = excluded.baselines;
        """
        var stmt: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return
        }

        sqlite3_bind_int(stmt, 1, Int32(level))
        sqlite3_bind_int(stmt, 2, Int32(currentXP))
        sqlite3_bind_int(stmt, 3, Int32(power))
        sqlite3_bind_int(stmt, 4, Int32(endurance))
        sqlite3_bind_text(stmt, 5, (baselinesJSON as NSString).utf8String, -1, nil)

        if sqlite3_step(stmt) != SQLITE_DONE {
            print("❌ user_status 保存失敗")
        }

        sqlite3_finalize(stmt)
    }

    // MARK: - 種目追加
    func insertExercise(name: String, bodyPart: String) {
        guard db != nil else { return }

        // 同名の削除済みマークがあれば解除
        let restoreQuery = "DELETE FROM deleted_exercises WHERE name = ?;"
        var restoreStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, restoreQuery, -1, &restoreStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(restoreStmt, 1, (name as NSString).utf8String, -1, nil)
            _ = sqlite3_step(restoreStmt)
        }
        sqlite3_finalize(restoreStmt)

        let query = "INSERT INTO exercises (name, bodyPart) VALUES (?, ?);"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (name as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (bodyPart as NSString).utf8String, -1, nil)

            if sqlite3_step(stmt) == SQLITE_DONE {
                print("✅ 新しい種目を追加: \(bodyPart) - \(name)")
            } else {
                print("❌ 種目の追加失敗")
            }
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - 部位ごとの種目リスト取得
    func fetchExercisesByBodyPart() -> [String: [String]] {
        guard db != nil else { return [:] }

        var result: [String: [String]] = [:]
        let deletedNames = fetchDeletedExerciseNames()
        let query = "SELECT name, bodyPart FROM exercises ORDER BY id ASC;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(stmt, 0),
                   let bodyPartPtr = sqlite3_column_text(stmt, 1) {
                    let name = String(cString: namePtr)
                    let bodyPart = String(cString: bodyPartPtr)
                    if deletedNames.contains(name) { continue }
                    result[bodyPart, default: []].append(name)
                }
            }
        }
        sqlite3_finalize(stmt)

        return sortedExercisesByDefaultOrder(result)
    }

    private func sortedExercisesByDefaultOrder(_ exercises: [String: [String]]) -> [String: [String]] {
        var sorted = exercises

        for item in defaultExerciseCatalog {
            let order = Dictionary(uniqueKeysWithValues: item.names.enumerated().map { ($0.element, $0.offset) })
            sorted[item.bodyPart] = (sorted[item.bodyPart] ?? []).sorted {
                let lhsIndex = order[$0] ?? Int.max
                let rhsIndex = order[$1] ?? Int.max

                if lhsIndex != rhsIndex {
                    return lhsIndex < rhsIndex
                }
                return $0.localizedStandardCompare($1) == .orderedAscending
            }
        }

        return sorted
    }

    func fetchDeletedExerciseNames() -> Set<String> {
        guard db != nil else { return [] }

        var names = Set<String>()
        let query = "SELECT name FROM deleted_exercises;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(stmt, 0) {
                    names.insert(String(cString: namePtr))
                }
            }
        }
        sqlite3_finalize(stmt)
        return names
    }

    func deleteExercise(name: String) {
        guard db != nil else { return }

        let markQuery = "INSERT OR IGNORE INTO deleted_exercises (name) VALUES (?);"
        var markStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, markQuery, -1, &markStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(markStmt, 1, (name as NSString).utf8String, -1, nil)
            _ = sqlite3_step(markStmt)
        }
        sqlite3_finalize(markStmt)

        let deleteQuery = "DELETE FROM exercises WHERE name = ?;"
        var deleteStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, deleteQuery, -1, &deleteStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(deleteStmt, 1, (name as NSString).utf8String, -1, nil)
            _ = sqlite3_step(deleteStmt)
        }
        sqlite3_finalize(deleteStmt)
    }

    // MARK: - 種目名から部位取得
    func fetchBodyPart(for exerciseName: String) -> String? {
        guard db != nil else { return nil }

        let query = "SELECT bodyPart FROM exercises WHERE name = ? ORDER BY id DESC LIMIT 1;"
        var stmt: OpaquePointer?
        var bodyPart: String?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (exerciseName as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW,
               let bodyPartPtr = sqlite3_column_text(stmt, 0) {
                bodyPart = String(cString: bodyPartPtr)
            }
        }
        sqlite3_finalize(stmt)

        return bodyPart
    }

    // MARK: - セットを追加（side対応版）
    func insert(
        date: Date,
        bodyPart: String,
        exercise: String,
        weight: Double,
        reps: Int,
        note: String?,
        side: String? = nil
    ) -> Bool {
        guard db != nil else { return false }

        let query = "INSERT INTO sets (date, bodyPart, exercise, weight, reps, note, side) VALUES (?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        var didInsert = false

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            // ✅ 保存は必ず isoFormatter に統一
            let dateString = isoFormatter.string(from: date)

            sqlite3_bind_text(stmt, 1, (dateString as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (bodyPart as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 3, (exercise as NSString).utf8String, -1, nil)
            sqlite3_bind_double(stmt, 4, weight)
            sqlite3_bind_int(stmt, 5, Int32(reps))

            if let note = note {
                sqlite3_bind_text(stmt, 6, (note as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 6)
            }

            if let side = side, !side.isEmpty {
                sqlite3_bind_text(stmt, 7, (side as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 7)
            }

            if sqlite3_step(stmt) == SQLITE_DONE {
                print("✅ セット追加完了 (\(exercise), side: \(side ?? "nil"))")
                didInsert = true
            } else {
                print("❌ セット追加失敗")
            }
        }
        sqlite3_finalize(stmt)
        return didInsert
    }

    // MARK: - 全データ取得
    func fetchAll() -> [SetEntry] {
        guard db != nil else { return [] }

        var result: [SetEntry] = []
        let query = "SELECT * FROM sets ORDER BY date DESC;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Int(sqlite3_column_int(stmt, 0))
                let dateString = String(cString: sqlite3_column_text(stmt, 1))
                let date = parseISODate(dateString)

                let bodyPart = String(cString: sqlite3_column_text(stmt, 2))
                let exercise = String(cString: sqlite3_column_text(stmt, 3))
                let weight = sqlite3_column_double(stmt, 4)
                let reps = Int(sqlite3_column_int(stmt, 5))
                let note = sqlite3_column_text(stmt, 6).flatMap { String(cString: $0) }

                var side: String? = nil
                if sqlite3_column_count(stmt) > 7 && sqlite3_column_type(stmt, 7) != SQLITE_NULL {
                    side = String(cString: sqlite3_column_text(stmt, 7))
                }

                result.append(SetEntry(
                    id: id,
                    date: date,
                    bodyPart: bodyPart,
                    exercise: exercise,
                    weight: weight,
                    reps: reps,
                    note: note,
                    side: side
                ))
            }
        }
        sqlite3_finalize(stmt)
        return result
    }

    // MARK: - 直近2件取得
    func fetchLastTwoRecords(for exercise: String) -> [SetEntry] {
        guard db != nil else { return [] }

        var result: [SetEntry] = []
        let query = "SELECT * FROM sets WHERE exercise = ? ORDER BY id DESC LIMIT 2;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (exercise as NSString).utf8String, -1, nil)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Int(sqlite3_column_int(stmt, 0))
                let dateString = String(cString: sqlite3_column_text(stmt, 1))
                let date = parseISODate(dateString)

                let bodyPart = String(cString: sqlite3_column_text(stmt, 2))
                let ex = String(cString: sqlite3_column_text(stmt, 3))
                let weight = sqlite3_column_double(stmt, 4)
                let reps = Int(sqlite3_column_int(stmt, 5))
                let note = sqlite3_column_text(stmt, 6).flatMap { String(cString: $0) }

                var side: String? = nil
                if sqlite3_column_count(stmt) > 7 && sqlite3_column_type(stmt, 7) != SQLITE_NULL {
                    side = String(cString: sqlite3_column_text(stmt, 7))
                }

                result.append(SetEntry(
                    id: id,
                    date: date,
                    bodyPart: bodyPart,
                    exercise: ex,
                    weight: weight,
                    reps: reps,
                    note: note,
                    side: side
                ))
            }
        }
        sqlite3_finalize(stmt)
        return result
    }

    // MARK: - 記録を削除
    func delete(id: Int) {
        guard db != nil else { return }

        let query = "DELETE FROM sets WHERE id = ?;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, Int32(id))

            if sqlite3_step(stmt) == SQLITE_DONE {
                print("🗑️ 削除完了 id=\(id)")
            } else {
                print("❌ 削除失敗")
            }
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - 記録を更新
    func updateSet(_ entry: SetEntry) {
        guard db != nil else { return }

        let query = """
        UPDATE sets
        SET date = ?, bodyPart = ?, exercise = ?, weight = ?, reps = ?, note = ?, side = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {

            let dateString = isoFormatter.string(from: entry.date)
            sqlite3_bind_text(stmt, 1, (dateString as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (entry.bodyPart as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 3, (entry.exercise as NSString).utf8String, -1, nil)
            sqlite3_bind_double(stmt, 4, entry.weight)
            sqlite3_bind_int(stmt, 5, Int32(entry.reps))

            if let note = entry.note {
                sqlite3_bind_text(stmt, 6, (note as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 6)
            }

            if let side = entry.side, !side.isEmpty {
                sqlite3_bind_text(stmt, 7, (side as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 7)
            }

            sqlite3_bind_int(stmt, 8, Int32(entry.id))

            if sqlite3_step(stmt) == SQLITE_DONE {
                print("✏️ 更新完了 id=\(entry.id)")
            } else {
                print("❌ 更新失敗")
            }
        }
        sqlite3_finalize(stmt)
    }

    func updateExercise(name: String, newName: String, newBodyPart: String) {
        guard db != nil else { return }

        let query = "UPDATE exercises SET name = ?, bodyPart = ? WHERE name = ?;"
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (newName as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (newBodyPart as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 3, (name as NSString).utf8String, -1, nil)

            if sqlite3_step(stmt) == SQLITE_DONE {
                print("✏️ 種目更新: \(name) → \(newName) (\(newBodyPart))")
            } else {
                print("❌ 種目更新失敗")
            }
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - 種目別 全履歴取得
    func fetchSetsByExercise(_ exercise: String) -> [SetEntry] {
        guard db != nil else { return [] }

        var result: [SetEntry] = []
        let query = """
            SELECT * FROM sets
            WHERE exercise = ?
            ORDER BY date DESC;
        """
        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (exercise as NSString).utf8String, -1, nil)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Int(sqlite3_column_int(stmt, 0))
                let dateString = String(cString: sqlite3_column_text(stmt, 1))
                let date = parseISODate(dateString)

                let bodyPart = String(cString: sqlite3_column_text(stmt, 2))
                let ex = String(cString: sqlite3_column_text(stmt, 3))
                let weight = sqlite3_column_double(stmt, 4)
                let reps = Int(sqlite3_column_int(stmt, 5))
                let note = sqlite3_column_text(stmt, 6).flatMap { String(cString: $0) }

                var side: String? = nil
                if sqlite3_column_count(stmt) > 7 &&
                    sqlite3_column_type(stmt, 7) != SQLITE_NULL {
                    side = String(cString: sqlite3_column_text(stmt, 7))
                }

                result.append(SetEntry(
                    id: id,
                    date: date,
                    bodyPart: bodyPart,
                    exercise: ex,
                    weight: weight,
                    reps: reps,
                    note: note,
                    side: side
                ))
            }
        }

        sqlite3_finalize(stmt)
        return result
    }

    // MARK: - 日付別 取得（HistoryView 用）
    /// 「指定日の 00:00:00 〜 翌日 00:00:00」を ISO8601文字列で範囲検索
    func fetchSets(by date: Date) -> [SetEntry] {
        guard db != nil else { return [] }

        var result: [SetEntry] = []

        let cal = Calendar.current
        let startOfDay = cal.startOfDay(for: date)
        let endOfDay = cal.date(byAdding: .day, value: 1, to: startOfDay)!

        let startText = isoFormatter.string(from: startOfDay)
        let endText = isoFormatter.string(from: endOfDay)

        let query = """
        SELECT * FROM sets
        WHERE date >= ? AND date < ?
        ORDER BY date ASC;
        """

        var stmt: OpaquePointer?

        if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {

            sqlite3_bind_text(stmt, 1, (startText as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (endText as NSString).utf8String, -1, nil)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Int(sqlite3_column_int(stmt, 0))
                let dateString = String(cString: sqlite3_column_text(stmt, 1))
                let d = parseISODate(dateString)

                let bodyPart = String(cString: sqlite3_column_text(stmt, 2))
                let exercise = String(cString: sqlite3_column_text(stmt, 3))
                let weight = sqlite3_column_double(stmt, 4)
                let reps = Int(sqlite3_column_int(stmt, 5))
                let note = sqlite3_column_text(stmt, 6).flatMap { String(cString: $0) }

                var side: String? = nil
                if sqlite3_column_count(stmt) > 7 &&
                    sqlite3_column_type(stmt, 7) != SQLITE_NULL {
                    side = String(cString: sqlite3_column_text(stmt, 7))
                }

                result.append(
                    SetEntry(
                        id: id,
                        date: d,
                        bodyPart: bodyPart,
                        exercise: exercise,
                        weight: weight,
                        reps: reps,
                        note: note,
                        side: side
                    )
                )
            }
        }

        sqlite3_finalize(stmt)
        return result
    }
}
