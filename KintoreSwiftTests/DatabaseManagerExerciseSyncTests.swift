// DatabaseManagerExerciseSyncTests.swift
// 起動時の種目マスター同期のテスト。
// 一時ファイル上にDBを作り、DatabaseManagerを作り直すことで「アプリの再起動」を再現する。

import Foundation
import SQLite3
import Testing
@testable import KintoreSwift

/// 一時ディレクトリ上のDBファイルを扱うヘルパー
private struct TempDatabase {
    let url: URL

    init() {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("KintoreSwiftTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("kintore.db")
    }

    /// アプリを1回起動したときの初期化・同期処理を実行する
    func launch() -> DatabaseManager {
        DatabaseManager(databaseURL: url)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// 修正前のバージョンが残していた状態のDB（schema_meta を持たない旧DB）を手で用意する
    func seedLegacyDatabase(
        exercises: [(name: String, bodyPart: String)],
        sets: [(exercise: String, bodyPart: String)] = []
    ) {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            Issue.record("テスト用DBを開けませんでした")
            return
        }
        defer { sqlite3_close(db) }

        exec(db, """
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
        """)
        exec(db, """
        CREATE TABLE IF NOT EXISTS exercises (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            bodyPart TEXT NOT NULL
        );
        """)

        for exercise in exercises {
            exec(db, """
            INSERT INTO exercises (name, bodyPart)
            VALUES ('\(quoted(exercise.name))', '\(quoted(exercise.bodyPart))');
            """)
        }

        for set in sets {
            exec(db, """
            INSERT INTO sets (date, bodyPart, exercise, weight, reps, note, side)
            VALUES ('2026-01-01T10:00:00.000Z', '\(quoted(set.bodyPart))', '\(quoted(set.exercise))', 50.0, 10, NULL, NULL);
            """)
        }
    }

    private func exec(_ db: OpaquePointer?, _ sql: String) {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            Issue.record("テスト用DBのSQL実行に失敗: \(sql)")
        }
    }

    private func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "'", with: "''")
    }
}

/// 現行の既定種目カタログ（DatabaseManager側と一致していることを確認するために持つ）
private let expectedDefaultCatalog: [(bodyPart: String, names: [String])] = [
    ("胸", ["ベンチプレス", "インクラインベンチプレス", "ダンベルプレス", "ペクトラルフライ", "ケーブルクロスオーバー"]),
    ("背中", ["ラットプルダウン", "シーテッドロー", "ワンハンドロー", "チンニング", "デッドリフト"]),
    ("脚", ["スクワット", "レッグプレス", "レッグエクステンション", "レッグカール", "ブルガリアンスクワット"]),
    ("肩", ["ショルダープレス", "サイドレイズ", "リアレイズ", "フロントレイズ", "アーノルドプレス"]),
    ("腕", ["アームカール", "ハンマーカール", "トライセプスプレスダウン", "ディップス", "オーバーヘッドエクステンション"]),
    ("腹筋", ["クランチ", "レッグレイズ", "アブローラー", "プランク", "ケーブルクランチ"])
]

/// 旧バージョンで既定種目として配っていた種目名。
/// 修正前はこの一覧に載っている種目が起動のたびに削除されていた。
private let legacyDefaultNames: [String] = [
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

@Suite("起動時の種目マスター同期")
struct DatabaseManagerExerciseSyncTests {

    // MARK: - 再現テスト（本件の不具合）

    @Test("ユーザーが追加した「プーリーロウ」は再起動しても消えない")
    func pulleyRowSurvivesRelaunch() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        do {
            let db = temp.launch()
            db.insertExercise(name: "プーリーロウ", bodyPart: "背中")
            #expect(db.insert(
                date: Date(),
                bodyPart: "背中",
                exercise: "プーリーロウ",
                weight: 50,
                reps: 10,
                note: nil
            ))
        }

        // 再起動を3回繰り返しても消えないこと
        for _ in 0..<3 {
            let db = temp.launch()
            let backExercises = db.fetchExercisesByBodyPart()["背中"] ?? []
            #expect(backExercises.contains("プーリーロウ"))
            #expect(db.fetchSetsByExercise("プーリーロウ").count == 1)
        }
    }

    @Test("旧既定種目名すべてについて、ユーザーが追加し直したら再起動後も残る")
    func allLegacyNamesSurviveRelaunch() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        do {
            let db = temp.launch()
            for name in legacyDefaultNames {
                db.insertExercise(name: name, bodyPart: "背中")
            }
        }

        let db = temp.launch()
        let backExercises = db.fetchExercisesByBodyPart()["背中"] ?? []
        for name in legacyDefaultNames {
            #expect(backExercises.contains(name), "「\(name)」が再起動で消えました")
        }
    }

    @Test("ユーザーが追加した独自種目は再起動しても消えない")
    func customExerciseSurvivesRelaunch() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        do {
            let db = temp.launch()
            db.insertExercise(name: "マイオリジナル種目", bodyPart: "胸")
        }

        let db = temp.launch()
        #expect((db.fetchExercisesByBodyPart()["胸"] ?? []).contains("マイオリジナル種目"))
    }

    // MARK: - 記録の保全

    @Test("再起動しても過去の筋トレ記録は消えない")
    func workoutRecordsSurviveRelaunch() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        do {
            let db = temp.launch()
            db.insertExercise(name: "プーリーロウ", bodyPart: "背中")
            for reps in [8, 10, 12] {
                #expect(db.insert(
                    date: Date(),
                    bodyPart: "背中",
                    exercise: "プーリーロウ",
                    weight: 45,
                    reps: reps,
                    note: nil
                ))
            }
            #expect(db.insert(
                date: Date(),
                bodyPart: "胸",
                exercise: "ベンチプレス",
                weight: 60,
                reps: 10,
                note: nil
            ))
        }

        let db = temp.launch()
        #expect(db.fetchSetsByExercise("プーリーロウ").count == 3)
        #expect(db.fetchSetsByExercise("ベンチプレス").count == 1)
        #expect(db.fetchAll().count == 4)
    }

    // MARK: - 既定種目の補完

    @Test("初回起動で既定種目がすべて登録される")
    func defaultExercisesAreSeededOnFirstLaunch() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        let db = temp.launch()
        let exercises = db.fetchExercisesByBodyPart()

        for item in expectedDefaultCatalog {
            let registered = exercises[item.bodyPart] ?? []
            for name in item.names {
                #expect(registered.contains(name), "既定種目「\(name)」が登録されていません")
            }
        }
    }

    @Test("初期化処理を何度実行しても既定種目が重複しない")
    func defaultExercisesAreNotDuplicatedAcrossLaunches() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        for _ in 0..<5 {
            _ = temp.launch()
        }

        let db = temp.launch()
        let exercises = db.fetchExercisesByBodyPart()

        for item in expectedDefaultCatalog {
            let registered = exercises[item.bodyPart] ?? []
            for name in item.names {
                let count = registered.filter { $0 == name }.count
                #expect(count == 1, "既定種目「\(name)」が\(count)件に重複しています")
            }
        }
    }

    @Test("既定種目が欠けている旧DBでも、補完されるのは既定種目だけでユーザーの種目は残る")
    func missingDefaultExerciseIsRestored() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        // 既定種目が1件も登録されていない旧DBを用意する
        temp.seedLegacyDatabase(exercises: [(name: "マイオリジナル種目", bodyPart: "背中")])

        let db = temp.launch()
        let backExercises = db.fetchExercisesByBodyPart()["背中"] ?? []

        // 不足していた既定種目が補完される
        #expect(backExercises.contains("ラットプルダウン"))
        #expect(backExercises.contains("デッドリフト"))
        // 元からあったユーザーの種目は消えない
        #expect(backExercises.contains("マイオリジナル種目"))
    }

    // MARK: - ユーザーの削除操作を尊重する

    @Test("ユーザーが削除した既定種目は再起動しても復活しない")
    func deletedDefaultExerciseStaysDeleted() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        do {
            let db = temp.launch()
            db.deleteExercise(name: "プランク")
            #expect(!(db.fetchExercisesByBodyPart()["腹筋"] ?? []).contains("プランク"))
        }

        let db = temp.launch()
        #expect(!(db.fetchExercisesByBodyPart()["腹筋"] ?? []).contains("プランク"))
        #expect(db.fetchDeletedExerciseNames().contains("プランク"))
    }

    // MARK: - 旧既定種目の後片付け

    @Test("使われていない旧既定種目の後片付けは一度きりで、追加し直したものは消さない")
    func legacyCleanupRunsOnlyOnce() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        // 記録が無い旧既定種目だけを持つ旧DB
        temp.seedLegacyDatabase(exercises: [(name: "ペクトラル", bodyPart: "胸")])

        do {
            // 初回起動: 使われていない旧既定種目は片付けられる
            let db = temp.launch()
            #expect(!(db.fetchExercisesByBodyPart()["胸"] ?? []).contains("ペクトラル"))

            // ユーザーが同じ名前で追加し直す
            db.insertExercise(name: "ペクトラル", bodyPart: "胸")
        }

        // 2回目以降の起動では後片付けは走らない
        for _ in 0..<3 {
            let db = temp.launch()
            #expect((db.fetchExercisesByBodyPart()["胸"] ?? []).contains("ペクトラル"))
        }
    }

    @Test("記録がある旧既定種目は初回の後片付けでも削除されない")
    func legacyCleanupKeepsExercisesThatHaveRecords() {
        let temp = TempDatabase()
        defer { temp.cleanUp() }

        temp.seedLegacyDatabase(
            exercises: [(name: "プーリーロウ", bodyPart: "背中")],
            sets: [(exercise: "プーリーロウ", bodyPart: "背中")]
        )

        let db = temp.launch()
        #expect((db.fetchExercisesByBodyPart()["背中"] ?? []).contains("プーリーロウ"))
        #expect(db.fetchSetsByExercise("プーリーロウ").count == 1)
    }
}
