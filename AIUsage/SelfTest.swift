import AppKit
import Foundation
import SQLite3

/// `--selftest`：一套不需要窗口、不联网、不碰用户数据的断言。
///
/// 为什么要有它：这个 app 里最容易出的错是**静默错** —— 解析口径差一档、桶键拼错、
/// 跨设备 schema 少读一个字段，屏幕上给出的都是「看着挺合理」的数字。没有断言就只能靠肉眼，
/// 而肉眼在缩略图和深色模式下不可靠（本项目已经栽过一次：明细表列错位，看了一轮才发现）。
///
/// 跑法：`AI\ Usage.app/Contents/MacOS/AI\ Usage --selftest`，全过退出码 0。
///
/// **两条数据安全红线，改这个文件时不要越过：**
/// 1. **绝不碰 `ScanCache.shared`。** 它读写用户的
///    `~/Library/Application Support/AIUsage/scan_cache_v4.json`，而且
///    `removeSupersededCacheFiles()` 会删掉同目录下别的 `scan_cache_v*.json` ——
///    拿 fixture 跑一遍公开的 `scan(paths:)` 就会污染甚至误删用户的真实缓存。
///    所以解析器的断言一律直接调 `scanFile(_:)`（为此把两个 provider 的 `scanFile`
///    从 private 提到了 internal，**只动可见性、没动逻辑**），fixture 建在临时目录里、跑完自删。
/// 2. **绝不写 `UserDefaults.standard`，也绝不写用户配置所在的任何域。** 尤其
///    `PricingService.overrides` 带 `didSet { saveOverrides() }`：给它赋个测试价就等于覆盖用户手填的单价。
///    需要验读写的设置项（第 8 组的 `AppBehaviorSettings`）走**注入的一次性 suite**
///    —— `UserDefaults(suiteName: "aiusage.selftest.<UUID>")`，跑完 `removePersistentDomain` 拆掉，
///    它与 App 的配置域没有任何关系。**不许为了方便直接 `AppBehaviorSettings()`**：那会拿到
///    `.standard`，写一下就把用户设置改了，而且是**静默**改（这一组恰好就是在验写入）。
///    其余全程只读，需要确定价格的地方用 `ModelPrice` 这个纯值类型自己构造。
///
/// `@MainActor`：`PricingService` 上的纯函数（如 `candidates(for:)`）是主线程隔离的，
/// 而整个自测本来就在 `applicationDidFinishLaunching` 里同步跑，隔离在同一处，不需要跨线程。
@MainActor
enum SelfTest {
    static var isRequested: Bool { CommandLine.arguments.contains("--selftest") }

    // MARK: 断言工装

    private static var passes = 0
    private static var failures: [String] = []

    private static func group(_ title: String) {
        print("\n\(title)")
    }

    private static func expect(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        if ok {
            passes += 1
            print("  ✓ \(name)")
        } else {
            let d = detail()
            failures.append(d.isEmpty ? name : "\(name) — \(d)")
            print("  ✗ \(name)\(d.isEmpty ? "" : " — \(d)")")
        }
    }

    private static func equal<T: Equatable>(_ name: String, _ got: T, _ want: T) {
        expect(name, got == want, "得到 \(got)，期望 \(want)")
    }

    // MARK: 入口

    /// 同步跑完并 exit。**同步**是有意的：这样 `applicationDidFinishLaunching` 还没返回，
    /// SwiftUI 也就还没建窗口 —— 跑测试不会在屏幕上闪一个窗口出来。
    static func runAndExit() -> Never {
        print("AI 用量统计 · 自测")
        testSchemaCompatibility()
        testClaudeCodeParser()
        testCodexParser()
        testAntigravityParser()
        testAggregate()
        testProjectGrouping()
        testProjectOpener()
        testProjectAliases()
        testPureFunctions()
        testExport()
        testRetention()
        testMenuBarLabel()
        testWindowLifecycle()
        testUpdateLogic()
        testLaunchAtLogin()
        print("\n" + String(repeating: "─", count: 46))
        if failures.isEmpty {
            print("自测通过：\(passes) 项断言全部成立")
            exit(0)
        }
        print("自测失败：\(failures.count) 项不成立（通过 \(passes) 项）")
        for f in failures { print("  · \(f)") }
        exit(1)
    }

    // MARK: 1. 跨设备 schema 兼容（最高危的一组）

    /// 每台设备只写自己那份档案，所以本机读到的常常是**旧版本 App 写的文件**。
    /// `AggregateRow.requests` 是后加的字段，缺了必须当 0 而不是让整份档案解析失败 ——
    /// 一台还没升级的设备会让它全部历史从汇总里消失，而且界面上只表现为「数字变小了」。
    private static func testSchemaCompatibility() {
        group("1. 跨设备档案兼容")
        // 这个版本号是**单向闸门**（读到更高版本会跳过整份档案），改它必须是有意识的决定
        equal("DeviceFile.currentSchema 仍是 1", DeviceFile.currentSchema, 1)

        let withoutRequests = """
        {"schema":1,"deviceId":"old-device","deviceName":"老机器","appVersion":"0.0.9","updatedAt":790000000,
         "rows":[{"day":"2026-05-01","provider":"claudeCode","model":"m",
                  "inputUncached":10,"cacheRead":2,"cacheWrite":3,"output":5}],
         "sessions":[{"day":"2026-05-01","provider":"claudeCode","count":4}]}
        """
        guard let old = try? JSONDecoder().decode(DeviceFile.self, from: Data(withoutRequests.utf8)) else {
            expect("旧档案（无 requests 字段）能解码", false, "解码直接失败 —— 旧设备的历史会整份消失")
            return
        }
        expect("旧档案（无 requests 字段）能解码", true)
        equal("旧档案 rows 读得出来", old.rows.count, 1)
        equal("旧档案 token 桶不受影响", old.rows.first?.total, 20)
        equal("缺 requests 当 0", old.rows.first?.requests, 0)
        expect("缺 requests 标记为「只有下界」", old.rows.first?.requestsUnknown == true)
        equal("旧档案会话数读得出来", old.sessions.first?.count, 4)
        // 项目两列也是后加的：旧设备升级前写的档案没有路径，读成空串 → 归入「未归类」。
        // 这是如实反映，不是丢数据（token 桶与费用都在）。
        equal("旧档案缺 project cwd → 空串", old.rows.first?.cwd, "")
        equal("旧档案缺 project gitRoot → 空串", old.rows.first?.gitRoot, "")

        let withRequests = """
        {"schema":1,"deviceId":"new-device","deviceName":"新机器","appVersion":"0.1.0","updatedAt":790000000,
         "rows":[{"day":"2026-05-01","provider":"claudeCode","model":"m",
                  "inputUncached":10,"cacheRead":0,"cacheWrite":0,"output":5,"requests":7,
                  "cwd":"/Users/you/work/acme","gitRoot":"/Users/you/work/acme"}],
         "sessions":[]}
        """
        guard let new = try? JSONDecoder().decode(DeviceFile.self, from: Data(withRequests.utf8)) else {
            expect("新档案能解码", false, "解码失败")
            return
        }
        equal("有 requests 就原样保留", new.rows.first?.requests, 7)
        expect("有 requests 时不标下界", new.rows.first?.requestsUnknown == false)
        equal("新档案的 cwd 原样保留", new.rows.first?.cwd, "/Users/you/work/acme")
        equal("新档案的 gitRoot 原样保留", new.rows.first?.gitRoot, "/Users/you/work/acme")

        // 「真的是 0 次」和「数不出来」必须分得开：只有 total > 0 且 requests == 0 才算未知
        let zeroTotal = AggregateRow(day: "2026-05-01", provider: .windsurf, model: "m",
                                     inputUncached: 0, cacheRead: 0, cacheWrite: 0, output: 0, requests: 0)
        expect("没有 token 的行不算「请求数未知」，它本来就数不出来", zeroTotal.requestsUnknown == false)
    }

    // MARK: 2a. Claude Code 解析

    private static func testClaudeCodeParser() {
        group("2a. Claude Code 解析器")
        let dir = tempDir("claude")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("session.jsonl")

        write([
            // 同一次响应写了三行：前两行是流式占位（usage 全 0），只有最后一行带真实用量。
            // 这是实测踩过的坑 —— 按「先到先得」去重会让整个请求消失（占位行把 key 占了位）。
            // 只有第一行带 cwd：后面的行要沿用文件级路径，不能因此变成「未归类」
            ccLine(uuid: "u1", msgId: "m1", requestId: "r1", input: 0, cacheRead: 0, cacheWrite: 0, output: 0,
                   cwd: "/Users/you/work/acme"),
            ccLine(uuid: "u2", msgId: "m1", requestId: "r1", input: 0, cacheRead: 0, cacheWrite: 0, output: 0),
            ccLine(uuid: "u3", msgId: "m1", requestId: "r1", input: 100, cacheRead: 40, cacheWrite: 10, output: 7),
            // 同一次响应重复写了两遍，**后来那条更小**：不能被顶掉（要取用量大的那条）
            ccLine(uuid: "u4", msgId: "m2", requestId: "r2", input: 500, cacheRead: 0, cacheWrite: 0, output: 100),
            ccLine(uuid: "u5", msgId: "m2", requestId: "r2", input: 20, cacheRead: 0, cacheWrite: 0, output: 20),
            // 完全不带用量的记录（既不是 assistant 的 usage，也没有 token）不进表
            ccLine(uuid: "u6", msgId: "m3", requestId: "r3", input: 0, cacheRead: 0, cacheWrite: 0, output: 0),
        ], to: file)

        let recs = ClaudeCodeProvider().scanFile(file)
        equal("两次响应算两条记录（占位行与重复行都不算）", recs.count, 2)
        equal("用量取「最大的那条」而不是「最早的那条」", recs.map(\.total).sorted(), [157, 600])
        if let small = recs.first(where: { $0.total == 157 }) {
            equal("分量对得上：uncached", small.inputUncached, 100)
            equal("分量对得上：cache read", small.cacheRead, 40)
            equal("分量对得上：cache write", small.cacheWrite, 10)
            equal("分量对得上：output", small.output, 7)
            equal("处理量 = 四个分量之和", small.total,
                  small.inputUncached + small.cacheRead + small.cacheWrite + small.output)
        } else {
            expect("分量对得上", false, "没找到那条 157 token 的记录")
        }
        expect("用量为 0 的记录不进表（tokens > 0 ⟺ requests ≥ 1 的根）",
               recs.allSatisfy { $0.total > 0 })
        equal("环境归属正确", recs.first?.provider, .claudeCode)
        equal("会话 id 取文件内字段", recs.first?.sessionId, "sess-1")
        // 项目路径：第一行写下的 cwd 是整个会话文件的；后面没带 cwd 的行必须沿用
        equal("带 cwd 的行把工作目录写进记录", recs.first?.projectCwd, "/Users/you/work/acme")
        expect("没带 cwd 的行沿用文件级路径，不会变成未归类",
               recs.count == 2 && recs.allSatisfy { $0.projectCwd == "/Users/you/work/acme" })
    }

    private static func ccLine(uuid: String, msgId: String, requestId: String,
                              input: Int, cacheRead: Int, cacheWrite: Int, output: Int,
                              cwd: String? = nil) -> String {
        let cwdField = cwd.map { ",\"cwd\":\"\($0)\"" } ?? ""
        return """
        {"type":"assistant","uuid":"\(uuid)","requestId":"\(requestId)","sessionId":"sess-1"\(cwdField),
         "timestamp":"2026-05-01T10:00:00.000Z",
         "message":{"id":"\(msgId)","model":"claude-sonnet-4-5",
                    "usage":{"input_tokens":\(input),"output_tokens":\(output),
                             "cache_read_input_tokens":\(cacheRead),"cache_creation_input_tokens":\(cacheWrite)}}}
        """
    }

    // MARK: 2b. Codex 解析

    private static func testCodexParser() {
        group("2b. Codex 解析器")
        let dir = tempDir("codex")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("rollout-2026-05-01T10-00-00-abc.jsonl")

        func tokenCount(at ts: String, input: Int, cached: Int, cacheWrite: Int, output: Int) -> String {
            """
            {"type":"event_msg","timestamp":"\(ts)",
             "payload":{"type":"token_count","info":{"last_token_usage":
               {"input_tokens":\(input),"cached_input_tokens":\(cached),
                "cache_write_input_tokens":\(cacheWrite),"output_tokens":\(output)}}}}
            """
        }
        write([
            // 子代理 / fork 线程：文件开头把父线程历史整批复制过来，时间戳重打成同一秒
            """
            {"type":"session_meta","timestamp":"2026-05-01T10:00:00.000Z",
             "payload":{"id":"forked-1","forked_from_id":"parent-1","originator":"codex_cli_rs",
                        "cwd":"/Users/you/work/acme-api"}}
            """,
            // 模型来自最近一条 turn_context，且**它出现之前的 token_count 一律不计** ——
            // 所以这条必须在事件前面，否则整个文件一条记录都算不出来
            """
            {"type":"turn_context","timestamp":"2026-05-01T10:00:00.050Z","payload":{"model":"gpt-5-codex"}}
            """,
            tokenCount(at: "2026-05-01T10:00:00.100Z", input: 900, cached: 0, cacheWrite: 0, output: 100),
            tokenCount(at: "2026-05-01T10:00:00.300Z", input: 800, cached: 0, cacheWrite: 0, output: 200),
            // 真实的首次响应（数秒之后）—— 这条必须留下
            tokenCount(at: "2026-05-01T10:00:07.000Z", input: 1000, cached: 400, cacheWrite: 100, output: 50),
            // 连续重复投递（限额刷新时重发）只算一次
            tokenCount(at: "2026-05-01T10:00:08.000Z", input: 1000, cached: 400, cacheWrite: 100, output: 50),
            // 换一次真实用量：算新的一次
            tokenCount(at: "2026-05-01T10:00:09.000Z", input: 2000, cached: 500, cacheWrite: 0, output: 60),
            tokenCount(at: "2026-05-01T10:00:10.000Z", input: 300, cached: 100, cacheWrite: 0, output: 20),
        ], to: file)

        let recs = CodexProvider().scanFile(file)
        // fork 复制的那两条被丢掉；重复投递的那条被丢掉；剩下三条
        equal("fork 复制的父线程历史全部丢弃，重复投递只算一次", recs.count, 3)
        expect("fork 复制的那两条不在结果里", !recs.contains { $0.inputUncached == 900 || $0.inputUncached == 800 })
        // input_tokens 含 cached 与 cache_write，必须扣掉才是「未缓存输入」：
        // 1000-400-100=500，2000-500=1500，300-100=200
        equal("input_tokens 扣掉 cached 与 cache_write", recs.map(\.inputUncached), [500, 1500, 200])
        if let first = recs.first {
            equal("cached 进 cache read 桶", first.cacheRead, 400)
            equal("cache_write 单独成桶", first.cacheWrite, 100)
            equal("output 原样", first.output, 50)
        }
        equal("模型取自最近的 turn_context", recs.last?.model, "gpt-5-codex")
        equal("originator 含 cli 时归到 Codex CLI", recs.first?.provider, .codexCLI)
        equal("会话 id 取 session_meta 里的那个", recs.first?.sessionId, "forked-1")
        equal("session_meta 的 cwd 写进每条记录", recs.first?.projectCwd, "/Users/you/work/acme-api")
        expect("同一会话的后续事件都带同一个路径",
               recs.allSatisfy { $0.projectCwd == "/Users/you/work/acme-api" })
    }

    // MARK: 2c. Antigravity 解析

    private static func testAntigravityParser() {
        group("2c. Antigravity 解析器")
        let fm = FileManager.default
        let root = tempDir("antigravity")
        defer { try? fm.removeItem(at: root) }

        // ── 单文件转录：四桶口径、CHECKPOINT 模型继承、ERROR 有用量保留、step_index 去重 ──
        let sampleFile = root.appendingPathComponent("transcript.jsonl")
        write([
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-30T10:00:00Z","content":"hi"}"#,
            // input_tokens 已扣除 cache_read_tokens（远小于 cache_read_tokens），不能再相减
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-30T10:00:05Z","model":"gemini-4-neon-high","input_tokens":1200,"cache_read_tokens":50000,"output_tokens":300}"#,
            // 同一 step_index 重复写出且用量更大：保留 total 更大的那条
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-30T10:00:06Z","model":"gemini-4-neon-high","input_tokens":1200,"cache_read_tokens":50000,"output_tokens":400}"#,
            // CHECKPOINT 带 token 但省略 model 字段：沿用活跃模型
            #"{"step_index":2,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","created_at":"2026-12-30T10:00:10Z","input_tokens":200,"cache_read_tokens":1000,"cache_write_tokens":50,"output_tokens":100}"#,
            // ERROR 状态但已产生 token：照常统计
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","created_at":"2026-12-30T10:00:15Z","model":"gemini-pro-orchestrator","input_tokens":80,"cache_read_tokens":0,"output_tokens":20}"#,
            // 0 token 错误行：不进表
            #"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","created_at":"2026-12-30T10:00:20Z","model":"gemini-pro-orchestrator","input_tokens":0,"cache_read_tokens":0,"output_tokens":0}"#,
        ], to: sampleFile)

        let single = AntigravityProvider.scanTranscript(sampleFile)
        equal("3 条带用量步骤保留（0 token 与重复 step_index 排除）", single.count, 3)
        if single.count == 3 {
            equal("input_tokens 直接进 inputUncached（不减 cache_read_tokens）", single[0].inputUncached, 1200)
            equal("cache_read_tokens 进 cacheRead", single[0].cacheRead, 50000)
            equal("重复 step_index 保留用量更大的那条（output=400）", single[0].output, 400)
            equal("CHECKPOINT 省略 model 时继承活跃模型", single[1].model, "gemini-4-neon-high")
            equal("CHECKPOINT cache_write_tokens 保留", single[1].cacheWrite, 50)
            equal("ERROR 状态但有用量的步骤照常计入", single[2].model, "gemini-pro-orchestrator")
            equal("ERROR 步骤 total 正确", single[2].total, 100)
        }

        // 旧版无 token 转录与空文件
        let legacyTranscript = root.appendingPathComponent("legacy-transcript.jsonl")
        write([
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-08-16T13:26:16Z"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-08-16T13:27:00Z"}"#,
        ], to: legacyTranscript)
        let legacyRecs = AntigravityProvider.scanTranscript(legacyTranscript)
        equal("旧版无 token 转录产出 1 条仅会话记录", legacyRecs.count, 1)
        equal("旧版仅会话记录 model 为 <sessions-only>", legacyRecs.first?.model, "<sessions-only>")
        equal("旧版仅会话记录 total 为 0", legacyRecs.first?.total, 0)

        let emptyTranscript = root.appendingPathComponent("empty-transcript.jsonl")
        write([], to: emptyTranscript)
        equal("空转录不产出记录", AntigravityProvider.scanTranscript(emptyTranscript).count, 0)

        // ── 三套完整目录结构（useCache: false，不碰用户 ScanCache）──
        func writeTranscript(base: URL, convId: String, lines: [String]) {
            let dir = base
                .appendingPathComponent("brain/\(convId)/.system_generated/logs", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            write(lines, to: dir.appendingPathComponent("transcript.jsonl"))
        }

        func execSQL(_ dbPath: String, _ statements: [String], blobParams: [(String, [Any])] = []) {
            var db: OpaquePointer?
            guard sqlite3_open(dbPath, &db) == SQLITE_OK, let db else {
                expect("能创建测试 SQLite \(dbPath)", false)
                return
            }
            defer { sqlite3_close(db) }
            for sql in statements {
                if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                    expect("SQL 执行成功: \(sql)", false)
                }
            }
            for (sql, params) in blobParams {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    expect("SQL 准备成功: \(sql)", false)
                    continue
                }
                defer { sqlite3_finalize(stmt) }
                for (idx, p) in params.enumerated() {
                    let col = Int32(idx + 1)
                    if let d = p as? Data {
                        d.withUnsafeBytes { raw in
                            sqlite3_bind_blob(stmt, col, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                        }
                    } else if let s = p as? String {
                        sqlite3_bind_text(stmt, col, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                }
                if sqlite3_step(stmt) != SQLITE_DONE {
                    expect("SQL 写入成功: \(sql)", false)
                }
            }
        }

        func makeTrajectoryBlob(uri: String) -> Data {
            func encodeVarint(_ value: Int) -> [UInt8] {
                var v = UInt64(value)
                var out: [UInt8] = []
                repeat {
                    var b = UInt8(v & 0x7F)
                    v >>= 7
                    if v != 0 { b |= 0x80 }
                    out.append(b)
                } while v != 0
                return out
            }
            let uriBytes = Array(uri.utf8)
            var inner: [UInt8] = [0x0A]
            inner.append(contentsOf: encodeVarint(uriBytes.count))
            inner.append(contentsOf: uriBytes)
            inner.append(contentsOf: [0x1A, 0x00])
            var outer: [UInt8] = [0x0A]
            outer.append(contentsOf: encodeVarint(inner.count))
            outer.append(contentsOf: inner)
            return Data(outer)
        }

        let appDir = root.appendingPathComponent("antigravity", isDirectory: true)
        let ideDir = root.appendingPathComponent("antigravity-ide", isDirectory: true)
        let cliDir = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        for d in [appDir, ideDir, cliDir] {
            try? fm.createDirectory(at: d.appendingPathComponent("conversations", isDirectory: true), withIntermediateDirectories: true)
        }

        // 1) App：一个普通会话 + 一个无转录空目录 + 一个重叠 .pb + 一个仅 .pb 旧会话
        writeTranscript(base: appDir, convId: "app-conv", lines: [
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-24T03:21:17Z","model":"gemini-4-neon-medium","input_tokens":500,"cache_read_tokens":2000,"output_tokens":100}"#,
        ])
        try? fm.createDirectory(at: appDir.appendingPathComponent("brain/empty-conv/scratch", isDirectory: true), withIntermediateDirectories: true)
        try? Data([0x01]).write(to: appDir.appendingPathComponent("conversations/app-conv.pb"))
        try? Data([0x02]).write(to: appDir.appendingPathComponent("conversations/pb-only.pb"))
        execSQL(appDir.appendingPathComponent("conversation_summaries.db").path, [
            "CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, workspace_uris text, source text, app_data_dir text, parent_conversation_id text);",
            #"INSERT INTO conversation_summaries VALUES ('app-conv', '["file:///Users/you/.local/share/agy-acp","file:///Users/you/work/%E4%B8%AD%E6%96%87"]', '', 'antigravity', '');"#,
        ])

        // 2) IDE：无 conversation_summaries.db，靠 conversations/<id>.db 的 protobuf blob 取项目路径
        writeTranscript(base: ideDir, convId: "ide-conv", lines: [
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-25T03:00:00Z","model":"gemini-4-neon-high","input_tokens":300,"cache_read_tokens":0,"output_tokens":50}"#,
        ])
        execSQL(ideDir.appendingPathComponent("conversations/ide-conv.db").path, [
            "CREATE TABLE trajectory_meta (trajectory_id text PRIMARY KEY, source integer);",
            "INSERT INTO trajectory_meta VALUES ('t1', 1);",
            "CREATE TABLE trajectory_metadata_blob (id text PRIMARY KEY, data blob);",
        ], blobParams: [
            ("INSERT INTO trajectory_metadata_blob VALUES (?, ?);", ["main", makeTrajectoryBlob(uri: "file:///Users/you/work/ide-proj")]),
        ])

        // 3) CLI：父会话 + 子代理（通过 parent_conversation_id 归并）+ history.jsonl 回退会话 + trajectory_meta source==17
        writeTranscript(base: cliDir, convId: "cli-parent", lines: [
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T04:00:00Z","model":"gemini-pro-orchestrator","input_tokens":1000,"cache_read_tokens":3000,"output_tokens":200}"#,
        ])
        writeTranscript(base: cliDir, convId: "cli-child", lines: [
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T04:01:00Z","model":"gemini-flash-worker-agy","input_tokens":400,"cache_read_tokens":1000,"output_tokens":100}"#,
        ])
        writeTranscript(base: cliDir, convId: "cli-hist", lines: [
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T05:00:00Z","model":"gemini-4-neon-high","input_tokens":200,"cache_read_tokens":0,"output_tokens":50}"#,
        ])
        write([
            #"{"conversationId":"cli-hist","workspace":"/Users/you/work/hist-proj","display":"hi"}"#,
        ], to: cliDir.appendingPathComponent("history.jsonl"))
        execSQL(cliDir.appendingPathComponent("conversation_summaries.db").path, [
            "CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, workspace_uris text, source text, app_data_dir text, parent_conversation_id text);",
            #"INSERT INTO conversation_summaries VALUES ('cli-parent', '["file:///Users/you/work/cli-proj","file:///Users/you/.local/share/agy-acp"]', 'CORTEX_TRAJECTORY_SOURCE_CLI', 'antigravity-cli', '');"#,
            #"INSERT INTO conversation_summaries VALUES ('cli-child', '["file:///Users/you/.local/share/agy-acp"]', 'CORTEX_TRAJECTORY_SOURCE_CLI', 'antigravity-cli', 'cli-parent');"#,
        ])
        // 用非 cli 名字目录配合 source == 17 单独验证 DB source 识别
        let customCliDir = root.appendingPathComponent("custom-root", isDirectory: true)
        try? fm.createDirectory(at: customCliDir.appendingPathComponent("conversations", isDirectory: true), withIntermediateDirectories: true)
        writeTranscript(base: customCliDir, convId: "src17-conv", lines: [
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-27T01:00:00Z","model":"gemini-4-neon-high","input_tokens":100,"cache_read_tokens":0,"output_tokens":10}"#,
        ])
        execSQL(customCliDir.appendingPathComponent("conversations/src17-conv.db").path, [
            "CREATE TABLE trajectory_meta (trajectory_id text PRIMARY KEY, source integer);",
            "INSERT INTO trajectory_meta VALUES ('t17', 17);",
        ])

        // 传入旧版 `<root>/conversations` 子目录也应能向上还原 `<root>` 扫到 brain/ 与 summaries
        let scanned = AntigravityProvider().scan(paths: [
            appDir.appendingPathComponent("conversations").path,
            ideDir.path,
            cliDir.path,
            customCliDir.path,
        ], useCache: false)

        let appRecs = scanned.filter { $0.sessionId == "app-conv" }
        equal("隐藏目录 .system_generated 下的转录能被扫出且与同 ID .pb 不重复计", appRecs.count, 1)
        equal("App 会话归属 .antigravity", appRecs.first?.provider, .antigravity)
        equal("workspace_uris 过滤 agy-acp 并解码百分号中文路径", appRecs.first?.projectCwd, "/Users/you/work/中文")
        expect("无转录的空会话目录不产生假会话", !scanned.contains { $0.sessionId == "empty-conv" })

        let pbOnlyRecs = scanned.filter { $0.sessionId == "pb-only" }
        equal("仅 .pb 的旧会话补录 1 条仅会话记录", pbOnlyRecs.count, 1)
        equal("仅 .pb 的旧会话 model 为 <sessions-only>", pbOnlyRecs.first?.model, "<sessions-only>")

        let ideRec = scanned.first { $0.sessionId == "ide-conv" }
        equal("IDE 会话归属 .antigravity", ideRec?.provider, .antigravity)
        equal("无 summaries.db 时从 trajectory_metadata_blob protobuf 提取项目路径", ideRec?.projectCwd, "/Users/you/work/ide-proj")

        let cliParentGroup = scanned.filter { $0.sessionId == "cli-parent" }
        equal("CLI 子代理通过 parent_conversation_id 归并到父会话", cliParentGroup.count, 2)
        expect("CLI 子代理归属 .antigravityCLI", cliParentGroup.allSatisfy { $0.provider == .antigravityCLI })
        expect("子代理无有效项目路径时继承父会话工作目录",
               cliParentGroup.allSatisfy { $0.projectCwd == "/Users/you/work/cli-proj" })
        let agg = UsageStore.aggregate(cliParentGroup)
        equal("聚合后父子合并为 1 个会话", agg.sessions.first?.count, 1)
        equal("聚合后父子 token 与请求数完整相加", agg.rows.reduce(0) { $0 + $1.total }, 5700)
        equal("聚合后父子 requests 相加为 2", agg.rows.reduce(0) { $0 + $1.requests }, 2)

        equal("history.jsonl 回退提取 workspace", scanned.first { $0.sessionId == "cli-hist" }?.projectCwd, "/Users/you/work/hist-proj")
        equal("trajectory_meta.source == 17 识别为 .antigravityCLI",
              scanned.first { $0.sessionId == "src17-conv" }?.provider, .antigravityCLI)

        // 旧默认路径迁移：精确匹配才迁移，用户自定义路径不动
        let fakeHome = "/Users/you"
        let legacyPaths = [
            "\(fakeHome)/.gemini/antigravity/conversations",
            "\(fakeHome)/.gemini/antigravity-ide/conversations",
        ]
        equal("旧版默认路径自动迁到三目录新默认路径",
              SourceKind.migratedAntigravityPaths(legacyPaths, home: fakeHome),
              [
                "\(fakeHome)/.gemini/antigravity",
                "\(fakeHome)/.gemini/antigravity-ide",
                "\(fakeHome)/.gemini/antigravity-cli",
              ])
        let customPaths = ["\(fakeHome)/custom/agy"]
        equal("用户自定义路径不被迁移覆盖",
              SourceKind.migratedAntigravityPaths(customPaths, home: fakeHome),
              customPaths)
    }

    // MARK: 3. 聚合

    private static func testAggregate() {
        group("3. 聚合口径")
        let d1 = ParseUtil.date(from: "2026-05-01T10:00:00Z")!
        let d2 = ParseUtil.date(from: "2026-05-02T10:00:00Z")!
        let day1 = DayKey.key(Calendar.current.startOfDay(for: d1))
        let day2 = DayKey.key(Calendar.current.startOfDay(for: d2))

        func rec(_ day: Date, _ model: String, _ session: String,
                 _ i: Int, _ cr: Int, _ cw: Int, _ o: Int,
                 cwd: String = "", gitRoot: String = "") -> UsageRecord {
            UsageRecord(provider: .claudeCode, sessionId: session, model: model, timestamp: day,
                        inputUncached: i, cacheRead: cr, cacheWrite: cw, output: o,
                        projectCwd: cwd, projectGitRoot: gitRoot)
        }
        let records = [
            rec(d1, "model-a", "s1", 10, 0, 0, 5),
            rec(d1, "model-a", "s2", 20, 0, 0, 5),
            // 仅会话记录（本地数据加密的环境就是这个形状）：只计会话，不进 token 桶
            rec(d1, "model-b", "s3", 0, 0, 0, 0),
            rec(d2, "model-a", "s4", 1, 0, 0, 1),
        ]
        let out = UsageStore.aggregate(records)

        equal("桶键 = 日 × 环境 × 模型，两天两模型 → 2 行", out.rows.count, 2)
        let a1 = out.rows.first { $0.day == day1 && $0.model == "model-a" }
        equal("同一桶里的 tokens 相加", a1?.total, 40)
        equal("同一桶里的请求数 = 记录条数（一条记录 ≈ 一次响应）", a1?.requests, 2)
        expect("仅会话记录不进 token 桶", !out.rows.contains { $0.model == "model-b" })

        let s1 = out.sessions.first { $0.day == day1 && $0.provider == .claudeCode }
        equal("会话数把「仅会话」那条也算上", s1?.count, 3)
        equal("每天的会话行独立", out.sessions.count, 2)

        // 桶的顺序必须稳定：它决定了档案文件的字节内容，顺序飘了每次同步都在改文件
        let again = UsageStore.aggregate(records.reversed())
        equal("输入顺序不影响输出行序", again.rows.map(\.model), out.rows.map(\.model))
        equal("输入顺序不影响输出行数", again.rows.count, out.rows.count)

        // ── 项目进桶键 ──
        // 同 day/provider/model、不同工作目录必须是两行。少一列的话，两个项目会被
        // 悄悄加在一起，看板上谁都不多、谁都少不了 —— 而且不会报任何错。
        let p1 = rec(d1, "model-a", "s1", 10, 0, 0, 5, cwd: "/Users/you/a", gitRoot: "/Users/you/a")
        let p2 = rec(d1, "model-a", "s2", 10, 0, 0, 5, cwd: "/Users/you/b", gitRoot: "/Users/you/b")
        let p3 = rec(d1, "model-a", "s3", 10, 0, 0, 5)
        let byProject = UsageStore.aggregate([p1, p2, p3])
        equal("同 day/provider/model、不同 cwd 聚成三行（含空路径）", byProject.rows.count, 3)
        expect("空 cwd 单独成桶，不和有路径的混在一起",
               byProject.rows.filter { $0.cwd.isEmpty }.count == 1)
        equal("输入顺序不影响项目行序",
              UsageStore.aggregate([p3, p2, p1]).rows.map(\.cwd), byProject.rows.map(\.cwd))
    }

    // MARK: 3b. 项目归组

    /// 项目这一层最容易出的静默错是「两个项目被合成一个」或反过来：
    /// 界面上数字都挺合理，只是归属错了。这一组把归组的三个环节各自钉住 ——
    /// 桶键里的路径、口径切换、显示名消歧 —— 再加一条真目录树上的 Git 根探测。
    private static func testProjectGrouping() {
        group("3b. 项目归组")

        // ── 记录解码：旧 ScanCache / DevinCache 没有这两个字段 ──
        let oldRecord = """
        {"provider":"claudeCode","sessionId":"s","model":"m","timestamp":790000000,
         "inputUncached":1,"cacheRead":0,"cacheWrite":0,"output":0}
        """
        if let r = try? JSONDecoder().decode(UsageRecord.self, from: Data(oldRecord.utf8)) {
            equal("旧缓存记录缺 projectCwd → 空串", r.projectCwd, "")
            equal("旧缓存记录缺 projectGitRoot → 空串", r.projectGitRoot, "")
        } else {
            expect("旧缓存记录能解码", false, "解码直接失败 —— 升级会让用户整份缓存作废")
        }

        // 新字段必须能往返：ScanCache 下一次读的就是这次写下去的 JSON
        let newRecord = UsageRecord(provider: .claudeCode, sessionId: "s", model: "m",
                                    timestamp: Date(timeIntervalSince1970: 790_000_000),
                                    inputUncached: 1, cacheRead: 0, cacheWrite: 0, output: 0,
                                    projectCwd: "/Users/you/a", projectGitRoot: "/Users/you/a")
        if let data = try? JSONEncoder().encode(newRecord),
           let back = try? JSONDecoder().decode(UsageRecord.self, from: data) {
            equal("项目路径往返保留（cwd）", back.projectCwd, "/Users/you/a")
            equal("项目路径往返保留（gitRoot）", back.projectGitRoot, "/Users/you/a")
        } else {
            expect("记录能往返编解码", false)
        }

        // ── 口径切换 ──
        equal("键名不许随手改", ProjectGrouping.key, "projects.grouping.v1")
        equal("Git 根口径优先用仓库根", ProjectGrouping.gitRoot.key(cwd: "/a/sub", gitRoot: "/a"), "/a")
        equal("没有仓库根时回退到工作目录",
              ProjectGrouping.gitRoot.key(cwd: "/a/sub", gitRoot: ""), "/a/sub")
        equal("会话目录口径原样",
              ProjectGrouping.workingDirectory.key(cwd: "/a/sub", gitRoot: "/a"), "/a/sub")
        equal("没有路径就是空键", ProjectGrouping.gitRoot.key(cwd: "", gitRoot: ""), "")
        equal("导出 fileTag 是 ASCII", BreakdownMode.project.fileTag, "project")

        // ── 配置读写：一次性 suite，不碰用户真实配置域 ──
        let suite = "aiusage.selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            expect("能开出一次性 suite", false, suite)
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            // `removePersistentDomain` 只清内容，文件壳还留在 ~/Library/Preferences
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            try? FileManager.default.removeItem(at: plist)
        }
        equal("没设过 → 默认 Git 根", ProjectGrouping.stored(in: defaults), .gitRoot)
        ProjectGrouping.store(.workingDirectory, in: defaults)
        equal("写得进读得出", ProjectGrouping.stored(in: defaults), .workingDirectory)
        defaults.set("不认得的值", forKey: ProjectGrouping.key)
        equal("坏值回退到 Git 根，不留在无效档位", ProjectGrouping.stored(in: defaults), .gitRoot)

        // ── 路径规范化 ──
        equal("normalize: 尾斜杠去掉",
              ProjectResolver.normalize("/Users/you/work/acme/"), "/Users/you/work/acme")
        equal("normalize: 折叠 . 与 ..",
              ProjectResolver.normalize("/Users/you/work/./acme/../acme"), "/Users/you/work/acme")
        equal("normalize: file:// URI",
              ProjectResolver.normalize("file:///Users/you/work/acme/"), "/Users/you/work/acme")
        equal("normalize: 展开 ~",
              ProjectResolver.normalize("~/work/acme"), NSHomeDirectory() + "/work/acme")
        equal("normalize: 空串就是空", ProjectResolver.normalize("  "), "")
        equal("normalize: 相对路径不收", ProjectResolver.normalize("work/acme"), "")
        equal("normalize: 根目录保留 /", ProjectResolver.normalize("/"), "/")

        // ── Git 根：临时目录树，跑完自删 ──
        let dir = tempDir("projects")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let repo = dir.appendingPathComponent("repo", isDirectory: true)
        let sub = repo.appendingPathComponent("sub", isDirectory: true)
        let nested = sub.appendingPathComponent("nested", isDirectory: true)
        let deep = nested.appendingPathComponent("src", isDirectory: true)
        let plain = dir.appendingPathComponent("plain/dir", isDirectory: true)
        try? fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try? fm.createDirectory(at: plain, withIntermediateDirectories: true)
        try? fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: nested.appendingPathComponent(".git"), withIntermediateDirectories: true)

        equal("gitRoot: 子目录找到仓库根",
              ProjectResolver.gitRoot(for: sub.path), ProjectResolver.normalize(repo.path))
        equal("gitRoot: 嵌套仓库取最近的那个",
              ProjectResolver.gitRoot(for: deep.path), ProjectResolver.normalize(nested.path))
        equal("gitRoot: 没有 .git 的目录返回空", ProjectResolver.gitRoot(for: plain.path), "")

        // worktree / submodule 的 `.git` 是文件而不是目录，也算
        let worktree = dir.appendingPathComponent("worktree/child", isDirectory: true)
        try? fm.createDirectory(at: worktree, withIntermediateDirectories: true)
        try? Data("gitdir: /tmp/elsewhere\n".utf8)
            .write(to: dir.appendingPathComponent("worktree/.git"))
        equal("gitRoot: .git 是文件也算",
              ProjectResolver.gitRoot(for: worktree.path),
              ProjectResolver.normalize(dir.appendingPathComponent("worktree").path))

        // enrich：一次扫描里补 gitRoot，顺手规范化 cwd
        let enriched = ProjectResolver.enrich([
            UsageRecord(provider: .claudeCode, sessionId: "s", model: "m", timestamp: Date(),
                        inputUncached: 1, cacheRead: 0, cacheWrite: 0, output: 0,
                        projectCwd: sub.path)
        ])
        equal("enrich 补上 Git 根", enriched.first?.projectGitRoot, ProjectResolver.normalize(repo.path))
        equal("enrich 顺手规范化 cwd", enriched.first?.projectCwd, ProjectResolver.normalize(sub.path))

        // ── 显示名消歧 ──
        let labels = ProjectResolver.labels(for: ["/Users/you/a/foo", "/Users/you/b/foo", "/Users/you/a/bar"])
        equal("重名末级目录逐级加父目录", labels["/Users/you/a/foo"], "a/foo")
        equal("另一个同名目录", labels["/Users/you/b/foo"], "b/foo")
        equal("不重名的直接用末级", labels["/Users/you/a/bar"], "bar")

        let reserved = ProjectResolver.labels(for: ["/x/未归类", "/y/bar"])
        equal("真叫「未归类」的目录要消歧，不能和页脚混在一起",
              reserved["/x/未归类"], "x/未归类")
        equal("旁边的普通项目照常", reserved["/y/bar"], "bar")
        equal("workspace 文件去掉扩展名显示",
              ProjectResolver.labels(for: ["/Users/you/work/acme.code-workspace"])["/Users/you/work/acme.code-workspace"],
              "acme")
        equal("空键不参与命名", ProjectResolver.labels(for: ["", "/a/foo"]).count, 1)

        // ── 显示路径 ──
        equal("displayPath: home 换成 ~",
              ProjectResolver.displayPath(NSHomeDirectory() + "/work/acme"), "~/work/acme")
        equal("displayPath: home 本身", ProjectResolver.displayPath(NSHomeDirectory()), "~")
        equal("displayPath: 其它路径原样", ProjectResolver.displayPath("/opt/work"), "/opt/work")
        equal("displayPath: 空串原样", ProjectResolver.displayPath(""), "")
    }

    // MARK: 3c. 在访达中打开项目

    /// 这里只钉「判断」这一层：`open(path:)` 会真的拉起访达，自测不能碰。
    /// 判断错了的症状是「点了没反应」或者「打开到别的地方」，比崩溃更难发现。
    private static func testProjectOpener() {
        group("3c. 在访达中打开项目")

        // 未归类 / 空路径：不是「打不开就算了」，要能说清楚是什么
        equal("空路径判为未归类", ProjectOpener.resolve(path: ""), .failure(.unassigned))
        equal("纯空白同样", ProjectOpener.resolve(path: "   "), .failure(.unassigned))

        let dir = tempDir("opener")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let project = dir.appendingPathComponent("project", isDirectory: true)
        let file = dir.appendingPathComponent("acme.code-workspace")
        try? fm.createDirectory(at: project, withIntermediateDirectories: true)
        try? Data("{}".utf8).write(to: file)

        let projectURL = URL(fileURLWithPath: ProjectResolver.normalize(project.path))
        equal("存在的目录能解析", ProjectOpener.resolve(path: project.path), .success(projectURL))
        equal("尾斜杠照常解析", ProjectOpener.resolve(path: project.path + "/"), .success(projectURL))
        equal("首尾空白照常解析", ProjectOpener.resolve(path: "  \(project.path)  "), .success(projectURL))

        // 文件也算「存在」：Cursor 的 workspace 路径可能是 `.code-workspace`，
        // 交给访达在所在目录里选中它，不能因为「不是目录」就拒绝
        if case .success(let url) = ProjectOpener.resolve(path: file.path) {
            equal("存在的文件也能解析", url.lastPathComponent, "acme.code-workspace")
        } else {
            expect("存在的文件也能解析", false)
        }

        let gone = dir.appendingPathComponent("deleted")
        equal("找不到的路径如实报 missing",
              ProjectOpener.resolve(path: gone.path),
              .failure(.missing(ProjectResolver.normalize(gone.path))))

        // 提示要带上用户认得出的路径（home 显示成 ~），并说清「可能来自另一台设备」
        let missing = ProjectOpener.message(for: .missing(gone.path))
        expect("缺失提示带上路径", missing.contains(ProjectResolver.displayPath(gone.path)), missing)
        expect("缺失提示说明另一种可能", missing.contains("另一台设备"), missing)
        expect("未归类提示说清原因", ProjectOpener.message(for: .unassigned).contains("没有提供工作目录"))
    }

    // MARK: 3d. 项目合并（手动别名）

    /// 合并是**路径前缀替换**，不是改数据。这里钉住三件容易错的事：
    /// 前缀不能跨目录边界命中、链式映射要走到最终目标、环不能把刷新卡死。
    private static func testProjectAliases() {
        group("3d. 项目合并")

        equal("键名带版本", ProjectAliases.key, "projects.aliases.v1")

        let merge = [ProjectAlias(from: "/Users/you/work/old", to: "/Users/you/work/new")]
        equal("精确匹配",
              ProjectAliases.rewrite("/Users/you/work/old", using: merge),
              "/Users/you/work/new")
        equal("子目录按前缀跟着走",
              ProjectAliases.rewrite("/Users/you/work/old/apps/admin", using: merge),
              "/Users/you/work/new/apps/admin")
        equal("前缀必须落在目录边界上",
              ProjectAliases.rewrite("/Users/you/work/oldish", using: merge),
              "/Users/you/work/oldish")
        equal("没有映射时原样返回",
              ProjectAliases.rewrite("/Users/you/work/old", using: []),
              "/Users/you/work/old")

        // 最长前缀优先；外层目录后来也搬家时，第二步继续改写 —— 这正是「先并到新目录、
        // 之后整个父目录又改了一次名」时该有的行为（先命中 /old，再命中 /work）
        let layered = [
            ProjectAlias(from: "/Users/you/work", to: "/Users/you/archive"),
            ProjectAlias(from: "/Users/you/work/old", to: "/Users/you/work/new"),
        ]
        equal("最长前缀优先，外层再搬家也继续跟",
              ProjectAliases.rewrite("/Users/you/work/old/app", using: layered),
              "/Users/you/archive/new/app")

        // 链式：A→B、B→C 一步到位（用户可能先合到中间名，后来又改了主意）
        let chain = [
            ProjectAlias(from: "/a", to: "/b"),
            ProjectAlias(from: "/b", to: "/c"),
        ]
        equal("链式映射走到最终目标", ProjectAliases.rewrite("/a/sub", using: chain), "/c/sub")

        // 环不能死循环。结果停在第一个重复路径上，至少是确定的
        let cycle = [
            ProjectAlias(from: "/a", to: "/b"),
            ProjectAlias(from: "/b", to: "/a"),
        ]
        equal("环被 seen 拦住，不会卡死", ProjectAliases.rewrite("/a", using: cycle), "/b")

        // 分组键：两种口径都先改写路径
        let alias = [ProjectAlias(from: "/Users/you/work/old", to: "/Users/you/work/new")]
        equal("Git 根口径：旧仓库并到新仓库",
              ProjectAliases.projectKey(cwd: "/Users/you/work/old/sub", gitRoot: "/Users/you/work/old",
                                        grouping: .gitRoot, aliases: alias),
              "/Users/you/work/new")
        equal("会话目录口径：子目录保留相对结构",
              ProjectAliases.projectKey(cwd: "/Users/you/work/old/sub", gitRoot: "/Users/you/work/old",
                                        grouping: .workingDirectory, aliases: alias),
              "/Users/you/work/new/sub")
        equal("空路径不会被别名凭空造出来",
              ProjectAliases.projectKey(cwd: "", gitRoot: "", grouping: .gitRoot, aliases: alias), "")

        // 配置读写：一次性 suite，不碰真实配置域
        let suite = "aiusage.selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            expect("能开出一次性 suite", false, suite)
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            // `removePersistentDomain` 只清内容，文件壳还留在 ~/Library/Preferences
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            try? FileManager.default.removeItem(at: plist)
        }
        expect("没设过 → 空", ProjectAliases.stored(in: defaults).isEmpty)
        ProjectAliases.store([ProjectAlias(from: "/a/", to: "/b/")], in: defaults)
        equal("写得进读得出，顺带规范化",
              ProjectAliases.stored(in: defaults),
              [ProjectAlias(from: "/a", to: "/b")])
        ProjectAliases.store([], in: defaults)
        expect("空列表把键删掉，不留下一个空数组", defaults.object(forKey: ProjectAliases.key) == nil)

        // 坏值 / 自指 / 同源重复：读的时候清洗掉，分组行为不能随文件内容漂
        defaults.set(Data("not json".utf8), forKey: ProjectAliases.key)
        expect("坏 JSON 回退为空", ProjectAliases.stored(in: defaults).isEmpty)
        let dirty = [
            ProjectAlias(from: "/a", to: "/a"),
            ProjectAlias(from: "/x", to: "/y"),
            ProjectAlias(from: "/x", to: "/z"),
        ]
        if let data = try? JSONEncoder().encode(dirty) {
            defaults.set(data, forKey: ProjectAliases.key)
        }
        equal("自指丢弃、同源只留第一条",
              ProjectAliases.stored(in: defaults),
              [ProjectAlias(from: "/x", to: "/y")])
    }

    // MARK: 4. 纯函数（便宜就一起钉住）

    private static func testPureFunctions() {
        group("4. 格式化 / 排序 / 计价")

        // 机器读的日期列必须钉住 POSIX 区域：跟机的 locale 下可能吐出非 ASCII 数字
        let day = DayKey.date("2026-05-01")!
        equal("DayKey 往返一致", DayKey.key(day), "2026-05-01")
        expect("DayKey 输出是纯 ASCII 数字", DayKey.key(Date()).allSatisfy { $0.isASCII })
        expect("DayKey 输出形状是 yyyy-MM-dd", DayKey.key(Date()).range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil)

        func row(_ label: String, tokens: Int, cost: Double?, requests: Int) -> BreakdownRow {
            BreakdownRow(id: label, label: label, providers: [.claudeCode], tokens: tokens,
                         cost: cost, day: nil, requests: requests)
        }
        let rows = [row("a", tokens: 100, cost: 1.0, requests: 5),
                    row("b", tokens: 300, cost: nil, requests: 0),
                    row("c", tokens: 200, cost: 2.0, requests: 9)]

        equal("默认按费用降序", BreakdownSort().apply(to: rows).map(\.label), ["c", "a", "b"])
        expect("未计价行（cost 为 nil）在降序里沉底", BreakdownSort().apply(to: rows).last?.label == "b")

        var byTokens = BreakdownSort(); byTokens.key = .tokens
        equal("按 tokens 降序", byTokens.apply(to: rows).map(\.label), ["b", "c", "a"])

        var byRequests = BreakdownSort(); byRequests.key = .requests
        equal("按请求数降序", byRequests.apply(to: rows).map(\.label), ["c", "a", "b"])

        // 每一档都得有兜底键，否则同值的两行位置会随重排漂移（sorted 在 Swift 里不稳定）
        let ties = [row("x", tokens: 5, cost: 1.0, requests: 1), row("y", tokens: 5, cost: 1.0, requests: 1)]
        equal("同值时按名称兜底，顺序确定", BreakdownSort().apply(to: ties).map(\.label), ["x", "y"])

        // 占比口径跟着排序口径走：排费用读费用占比，排 tokens 读 token 占比
        var snap = UsageSnapshot()
        snap.totals.processed = 400
        snap.totals.cost = 4.0
        snap.totals.requests = 14
        equal("费用口径占比 = 本行 / 总额", snap.share(of: rows[0], by: .cost), 1.0 / 4.0)
        equal("tokens 口径占比", snap.share(of: rows[0], by: .tokens), 100.0 / 400.0)
        equal("请求数口径占比", snap.share(of: rows[0], by: .requests), 5.0 / 14.0)
        expect("未计价行在费用口径下没有占比（下界不该当分子）", snap.share(of: rows[1], by: .cost) == nil)

        // 计价对四个桶是线性的 —— 跨设备只传桶、不传钱，全靠这条
        let p = ModelPrice.perMillion(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)
        expect("百万 tokens 输入 = $3", abs(p.cost(inputUncached: 1_000_000, cacheRead: 0, cacheWrite: 0, output: 0) - 3) < 1e-9)
        expect("百万 tokens 输出 = $15", abs(p.cost(inputUncached: 0, cacheRead: 0, cacheWrite: 0, output: 1_000_000) - 15) < 1e-9)
        expect("未填 cache 价时沿用 input 价",
               ModelPrice.perMillion(input: 3, output: 15).cacheReadRate == ModelPrice.perMillion(input: 3, output: 15).inputRate)

        // 模型标识的模糊匹配：账单上写的是带日期/档位后缀的名字，价格表里是短名字
        let c = PricingService.candidates(for: "claude-sonnet-4-5-20250929-medium")
        expect("候选里含去掉档位后缀的名字", c.contains("claude-sonnet-4-5-20250929"))
        expect("候选里含去掉日期后缀的名字", c.contains("claude-sonnet-4-5"))
        expect("候选里含点号写法", c.contains("claude-sonnet-4.5"))
        expect("候选里含去掉 -xhigh 后缀的名字",
               PricingService.candidates(for: "gemini-4-neon-xhigh").contains("gemini-4-neon"))
        let samplePrice = ModelPrice.perMillion(input: 4, output: 20, cacheRead: 0.2)
        let officialRank = PricingService.providerPriority(for: "gemini/gemini-4-carbon", price: samplePrice)
        let replicateRank = PricingService.providerPriority(for: "replicate/google/gemini-4-carbon", price: samplePrice)
        let gmiRank = PricingService.providerPriority(for: "gmi/google/gemini-4-carbon", price: samplePrice)
        expect("价格渠道归一化：官方 gemini/ 优先于 replicate/ 与 gmi/",
               officialRank < replicateRank && officialRank < gmiRank)

        // 逐行解析：只吐带标记的行，坏行跳过而不是整份失败
        let dir = tempDir("parse")
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("x.jsonl")
        write(["{\"keep\":1}", "{\"skip\":2}", "这不是 JSON", "{\"keep\":3}"], to: f)
        var kept: [Int] = []
        ParseUtil.forEachLine(in: f, containingAny: ["\"keep\"".data(using: .utf8)!]) { obj in
            kept.append(ParseUtil.int(obj["keep"]))
        }
        equal("只吐带标记的行，坏行跳过", kept, [1, 3])
        equal("ParseUtil.int 认得字符串数字", ParseUtil.int("42" as Any), 42)
        expect("ParseUtil.date 认得 ISO8601 毫秒", ParseUtil.date(from: "2026-05-01T10:00:00.000Z") != nil)
    }

    // MARK: 5. 导出（黄金输出）

    /// 导出是「所见即所得」的最后一环，也是最容易悄悄坏的一环：BOM 少一个字节、
    /// 行尾从 CRLF 变成 LF、含逗号的中文标签没加引号 —— 屏幕上一切正常，
    /// 拿到 Excel 里才炸。所以这一组断言全部按**字节**比，而不是「看着像对」。
    private static func testExport() {
        group("5. 导出")

        // 一个「按模型」的样本：一行有价、一行未计价、一行的标签同时含**半角逗号与全角括号**
        // （这是最容易验出转义写错的那种值），标签本身也是真实形状
        let day = DayKey.date("2026-05-01")!
        let commaLabel = "gpt-5（日常, 常用）"
        let unpricedLabel = "某未计价模型"
        let rows = [
            BreakdownRow(id: "with-comma", label: commaLabel, providers: [.claudeCode, .codex],
                         tokens: 300, cost: 1.5, day: nil, requests: 12,
                         deviceIds: ["d1"], providerTokens: [.claudeCode: 200, .codex: 100],
                         components: TokenComponents(inputUncached: 100, cacheRead: 150, cacheWrite: 20, output: 30)),
            BreakdownRow(id: "unpriced", label: unpricedLabel, providers: [.devin],
                         tokens: 100, cost: nil, day: nil, requests: 0,
                         components: TokenComponents(inputUncached: 40, cacheRead: 60, cacheWrite: 0, output: 0)),
        ]
        var totals = UsageTotals()
        totals.processed = 400
        totals.cost = 1.5
        totals.requests = 12
        totals.unpricedTokens = 100

        let ctx = ExportContext(
            mode: .model, sort: BreakdownSort(),
            rows: rows, totals: totals,
            share: { r in r.cost.map { $0 / 1.5 } },
            // 「按模型」维度下行的 label 就是模型标识，所以查询键是 label
            price: { $0 == commaLabel ? ModelPrice.perMillion(input: 3, output: 15) : nil },
            priceSource: { $0 == commaLabel ? .table : .none },
            priceTableUpdated: Date(timeIntervalSince1970: 1_790_000_000),
            rangeStart: day, rangeEnd: day,
            selectedProviders: [.claudeCode, .codex, .devin],
            deviceLabel: "全部设备 · 2 台", appVersion: "0.1.0")

        // ── 表格格式：BOM、CRLF、转义 ──
        for format in [ExportFormat.csv, .tsv] {
            let sep: Character = format == .tsv ? "\t" : ","
            let text = UsageExporter.table(ctx, format: format)
            let bytes = Array(text.utf8)
            expect("\(format.fileTag): 前三字节是 UTF-8 BOM（Excel 打开中文才不乱码）",
                   bytes.count > 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF,
                   "实际 \(bytes.prefix(3).map { String(format: "%02X", $0) }.joined(separator: " "))")
            expect("\(format.fileTag): 行尾是 CRLF 不是 LF",
                   text.contains("\r\n") && !text.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
            expect("\(format.fileTag): 末尾有换行（最后一行的行尾也补全）", text.hasSuffix("\r\n"))
            expect("\(format.fileTag): 表头固定且是 ASCII",
                   text.contains("dimension\(sep)date\(sep)label\(sep)providers\(sep)tokens\(sep)requests\(sep)requests_partial\(sep)cost_usd\(sep)cost_partial\(sep)share\(sep)project_path"))
            // 「按需加引号」是 RFC 4180 的要求，两种格式的**触发条件不同**：
            // CSV 里这个标签含逗号所以要包引号，TSV 里逗号不是分隔符、原样写才对。
            if format == .csv {
                expect("csv: 含逗号与全角括号的标签被引号包住", text.contains("\"\(commaLabel)\""))
            } else {
                expect("tsv: 逗号不是分隔符，标签原样写（不加无谓的引号）", text.contains("\t\(commaLabel)\t"))
            }
            expect("\(format.fileTag): 多个环境用分号连接",
                   text.contains("Claude Code;Codex"))
            expect("\(format.fileTag): 未计价行的 cost_usd 留空而不是 0",
                   text.contains("\(unpricedLabel)\(sep)Devin\(sep)100\(sep)\(sep)true\(sep)\(sep)true\(sep)"))
            expect("\(format.fileTag): 量不到的请求数留空、requests_partial 为 true",
                   text.contains("\(sep)\(sep)true\(sep)"))
            expect("\(format.fileTag): 数得准的请求数原样写、partial 为 false",
                   text.contains("\(sep)12\(sep)false\(sep)"))
            expect("\(format.fileTag): 金额保留 6 位小数（不截成 1.5）", text.contains("1.500000"))
            expect("\(format.fileTag): 维度列写 ASCII 的 fileTag 而不是中文",
                   text.contains("model\(sep)") && !text.contains("按模型\(sep)"))
        }

        // 转义规则单独钉一遍：只在该加的时候加
        equal("转义：干净的值不加引号", UsageExporter.escape("abc", separator: ","), "abc")
        equal("转义：含分隔符要加引号", UsageExporter.escape("a,b", separator: ","), "\"a,b\"")
        equal("转义：含引号要翻倍", UsageExporter.escape("a\"b", separator: ","), "\"a\"\"b\"")
        equal("转义：换行要加引号", UsageExporter.escape("a\nb", separator: ","), "\"a\nb\"")
        equal("转义：TSV 里逗号不用引号", UsageExporter.escape("a,b", separator: "\t"), "a,b")
        equal("转义：TSV 里的制表符要引号", UsageExporter.escape("a\tb", separator: "\t"), "\"a\tb\"")

        // ── JSON ──
        let jsonText = UsageExporter.json(ctx)
        expect("JSON: 不带 BOM（读取方按 UTF-8 解，多一个 BOM 会噎住）",
               !jsonText.hasPrefix("\u{FEFF}"))
        guard let obj = try? JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any],
              let meta = obj["meta"] as? [String: Any],
              let jsonRows = obj["rows"] as? [[String: Any]], jsonRows.count == 2 else {
            expect("JSON: 能解析回来", false, "解析失败或行数不对")
            return
        }
        expect("JSON: 能解析回来", true)
        equal("JSON: 维度写 ASCII fileTag", meta["dimension"] as? String, "model")
        equal("JSON: 元信息带范围", meta["range_start"] as? String, "2026-05-01")
        equal("JSON: 币种写死 USD", meta["currency"] as? String, "USD")
        expect("JSON: 元信息带价格表版本（否则几个月后这份账没法复算）",
               meta["price_table_updated"] is String)
        // 两个键**先确认找得到、再比位置**。写成 `range(of:)!` 的话，哪天 JSON 的键改了名，
        // 这里不会打印一条失败项，而是直接 SIGTRAP —— 崩溃报告躺进 `~/Library/Logs/DiagnosticReports`，
        // 看着像产品崩了，其实是自测自己踩空了（2026-09-25 19:37 那份报告就是这么来的）。
        // 自测红了必须能一眼看到是哪一项，不能以「炸了」的形式表达。
        if let dimAt = jsonText.range(of: "\"dimension\"")?.lowerBound,
           let expAt = jsonText.range(of: "\"exported_at\"")?.lowerBound {
            expect("JSON: 排序键有序输出（每次导出 diff 不该是噪音）", dimAt < expAt)
        } else {
            expect("JSON: 排序键有序输出（每次导出 diff 不该是噪音）", false,
                   "JSON 里找不到 dimension / exported_at 键")
        }
        expect("JSON: 汇总数与明细行平级，不塞进元信息",
               obj["totals"] is [String: Any] && meta["totals"] == nil)

        let priced = jsonRows.first { ($0["label"] as? String) == commaLabel }
        expect("JSON: 找得到那一行含逗号的标签", priced != nil)
        guard let priced else { return }
        let comp = priced["tokens_components"] as? [String: Any]
        equal("JSON: 分量齐四个", comp?.count, 5)
        equal("JSON: 分量和的差额写进 unclassified", comp?["unclassified"] as? Int, 0)
        expect("JSON: 单价来自价格表时 source 写 table",
               (priced["prices"] as? [String: Any])?["source"] as? String == "table")
        equal("JSON: 请求数原样", priced["requests"] as? Int, 12)

        let unpriced = jsonRows.first { ($0["label"] as? String) == unpricedLabel }
        expect("JSON: 找得到那一行未计价的", unpriced != nil)
        guard let unpriced else { return }
        expect("JSON: 未计价行的 cost_usd 是 null 而不是 0", unpriced["cost_usd"] is NSNull)
        expect("JSON: 未计价行标 cost_partial（下游求和时要知道它偏小）", unpriced["cost_partial"] as? Bool == true)
        expect("JSON: 未计价行的单价是 null", unpriced["prices"] is NSNull)
        expect("JSON: 数不出来的请求数是 null，不是 0", unpriced["requests"] is NSNull)
        expect("JSON: 数不出来的请求数标 partial", unpriced["requests_partial"] as? Bool == true)
        expect("JSON: 未计价行没有占比", unpriced["share"] is NSNull)
        expect("JSON: 非项目维度下 project_path 是 null，不是空串",
               priced["project_path"] is NSNull && unpriced["project_path"] is NSNull)
        equal("JSON: 默认项目口径写进 meta（回看时才能解释行数）",
              meta["project_grouping"] as? String, "gitRoot")

        // ── 项目维度：原始路径进 project_path，显示名仍是消歧后的 label ──
        // 路径里故意带逗号：CSV 必须按 RFC 4180 给它加引号，否则下游会多切一列。
        var projectCtx = ctx
        projectCtx.mode = .project
        projectCtx.projectGrouping = .workingDirectory
        // 手动合并的映射要跟着导出的元信息走：project_path 已经是目标路径，
        // 不把映射写下来，回看时没法解释两条历史为什么算在了一起
        projectCtx.projectAliases = [ProjectAlias(from: "/Users/you/work/old",
                                                  to: "/Users/you/work/acme,web")]
        projectCtx.rows = [
            BreakdownRow(id: "/Users/you/work/acme,web", label: "acme,web",
                         providers: [.claudeCode], tokens: 100, cost: 0.5, day: nil, requests: 2,
                         components: TokenComponents(inputUncached: 60, cacheRead: 20,
                                                     cacheWrite: 10, output: 10)),
            BreakdownRow(id: "", label: "未归类", providers: [.qoder], tokens: 20, cost: 0.1,
                         day: nil, requests: 1,
                         components: TokenComponents(inputUncached: 20, cacheRead: 0,
                                                     cacheWrite: 0, output: 0)),
        ]
        let projectCSV = UsageExporter.table(projectCtx, format: .csv)
        expect("csv: 项目路径进最后一列，含逗号时按 RFC 4180 加引号",
               projectCSV.contains(",\"/Users/you/work/acme,web\"\r\n"))
        let unassignedLine = projectCSV.split(separator: "\r\n").first { $0.contains("未归类") }
        expect("csv: 未归类行的 project_path 留空（行尾就是那个空列）",
               unassignedLine?.hasSuffix(",") == true)

        if let o = try? JSONSerialization.jsonObject(with: Data(UsageExporter.json(projectCtx).utf8)) as? [String: Any],
           let m = o["meta"] as? [String: Any],
           let projectRows = o["rows"] as? [[String: Any]], projectRows.count == 2 {
            equal("JSON: meta.project_grouping 跟随设置",
                  m["project_grouping"] as? String, "workingDirectory")
            let aliases = m["project_aliases"] as? [[String: Any]]
            equal("JSON: 手动合并的来源写进 meta",
                  aliases?.first?["from"] as? String, "/Users/you/work/old")
            equal("JSON: 手动合并的目标写进 meta",
                  aliases?.first?["to"] as? String, "/Users/you/work/acme,web")
            equal("JSON: 项目行的 project_path 是原始绝对路径",
                  projectRows[0]["project_path"] as? String, "/Users/you/work/acme,web")
            equal("JSON: label 仍是消歧后的显示名",
                  projectRows[0]["label"] as? String, "acme,web")
            expect("JSON: 未归类行的 project_path 是 null，不是空串",
                   projectRows[1]["project_path"] is NSNull)
        } else {
            expect("JSON: 项目维度能解析", false, "解析失败或行数不对")
        }

        // 非「按模型」维度：单价那一列恒为 null，下游不用先判断维度
        var dayCtx = ctx
        dayCtx.mode = .day
        dayCtx.rows = [BreakdownRow(id: "d", label: "05-01", providers: [.codex], tokens: 10,
                                    cost: 0.5, day: day, requests: 3)]
        if let d = try? JSONSerialization.jsonObject(with: Data(UsageExporter.json(dayCtx).utf8)) as? [String: Any],
           let r = (d["rows"] as? [[String: Any]])?.first {
            expect("JSON: 按日期维度下单价列是 null", r["prices"] is NSNull)
            equal("JSON: 按日期维度下 date 是 ISO 那一天", r["date"] as? String, "2026-05-01")
        } else {
            expect("JSON: 按日期维度能解析", false, "解析失败")
        }

        // 分量对不上时必须如实报差额，不许摊进 input：
        // 造一行「总数 400、分量和只有 300」的，导出里的 unclassified 必须是 100
        let inconsistent = BreakdownRow(id: "x", label: "对不上的行", providers: [.codex],
                                        tokens: 400, cost: nil, day: nil, requests: 1,
                                        components: TokenComponents(inputUncached: 100, cacheRead: 150,
                                                                    cacheWrite: 20, output: 30))
        var inconsistentCtx = ctx
        inconsistentCtx.rows = [inconsistent]
        if let o = try? JSONSerialization.jsonObject(with: Data(UsageExporter.json(inconsistentCtx).utf8)) as? [String: Any],
           let comp = ((o["rows"] as? [[String: Any]])?.first)?["tokens_components"] as? [String: Any] {
            equal("分量和小于总数时如实报 unclassified", comp["unclassified"] as? Int, 100)
            equal("分量本身照原样报，不被摊平", comp["input_uncached"] as? Int, 100)
        } else {
            expect("分量和不一致的行能导出", false, "解析失败")
        }

        // ── 默认文件名 ──
        let name = UsageExporter.defaultFileName(ctx, format: .csv)
        expect("文件名带维度与范围，且后缀正确",
               name.hasSuffix(".csv") && name.contains("按模型") && name.contains("2026-05-01至2026-05-01"),
               name)

        // ── 空数据 ──
        var emptyCtx = ctx
        emptyCtx.rows = []
        let emptyCSV = UsageExporter.table(emptyCtx, format: .csv)
        expect("空结果只出表头，不出垃圾行",
               emptyCSV.replacingOccurrences(of: "\u{FEFF}", with: "").split(separator: "\r\n").count == 1)
        expect("空结果也是合法 JSON", (try? JSONSerialization.jsonObject(with: Data(UsageExporter.json(emptyCtx).utf8))) != nil)
    }

    // MARK: 6. 留存报告（纯计算）

    /// 「显示与留存」那一页的说服力全在两个**天的集合**的差上：
    /// 「档案里有、本机日志里已经没有的天数」要是算错，页面就会把「另一台设备的日子」
    /// 说成「本地被删了的日子」，或者反过来把真丢了的日子藏起来 —— 两种都是静默错。
    ///
    /// 这里**只用临时目录里的 fixture 跑**：`readCleanupPeriodDays(path:)` 显式传路径，
    /// `make(...)` 走那个不碰文件系统的重载，所以自测一次都不会读用户真实的那份设置文件。
    private static func testRetention() {
        group("6. 留存报告")

        // ── 读 cleanupPeriodDays：只取这一个键 ──
        // fixture 里那个 token 是**明显假的占位串**，用来证明我们不去看别的键 ——
        // 与任何真实凭据无关，也不会被打印出来（只有 cleanupPeriodDays 会进断言）
        let dir = tempDir("retention")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfg = dir.appendingPathComponent("settings.json")
        write(["{\"cleanupPeriodDays\": 370, \"env\": {\"ANTHROPIC_AUTH_TOKEN\": \"sk-FIXTURE-NOT-A-REAL-KEY\"}}"], to: cfg)
        let r1 = RetentionReport.readCleanupPeriodDays(path: cfg.path)
        equal("只取 cleanupPeriodDays，别的键一律不看", r1.value, 370)
        expect("文件在就说在", r1.fileExists)

        write(["{\"env\": {}}"], to: cfg)
        let r2 = RetentionReport.readCleanupPeriodDays(path: cfg.path)
        equal("没设过这个键 → nil（不是 0）", r2.value, Int?.none)
        expect("没设过键但文件存在，两件事要分得开", r2.fileExists)

        write(["{\"cleanupPeriodDays\": \"90\"}"], to: cfg)
        equal("写成字符串也认", RetentionReport.readCleanupPeriodDays(path: cfg.path).value, 90)

        write(["这不是 JSON"], to: cfg)
        equal("文件坏了 → 当作没设置，不抛不崩", RetentionReport.readCleanupPeriodDays(path: cfg.path).value, Int?.none)

        let missing = RetentionReport.readCleanupPeriodDays(path: dir.appendingPathComponent("nope.json").path)
        equal("文件不存在 → nil", missing.value, Int?.none)
        expect("文件不存在要说清楚（跟「没设置」不是一回事）", missing.fileExists == false)
        expect("建议值 370 在片段里", RetentionReport.cleanupSnippet().contains("370"))

        // ── 天的集合：计数与首尾 ──
        let span = CoverageSpan(provider: .claudeCode, dayKeys: ["2026-09-25", "2026-09-13", "2026-09-20"])
        equal("「天」= 集合大小，不是首尾相隔的天数", span.days, 3)
        equal("首 = 最小键（ASCII 定长，字典序即时间序）", span.first, "2026-09-13")
        equal("尾 = 最大键", span.last, "2026-09-25")
        expect("空集合没有首尾", CoverageSpan(provider: .codex).first == nil)
        expect("空集合的日子文本是「无」", CoverageSpan(provider: .codex).rangeText == "无")

        // ── 集合差：这一页的判据 ──
        let local = CoverageSpan(provider: .claudeCode, dayKeys: ["2026-09-13", "2026-09-14", "2026-09-15"])
        let archive = CoverageSpan(provider: .claudeCode,
                                   dayKeys: ["2026-09-11", "2026-09-12", "2026-09-13", "2026-09-14"])
        let cmp = RetentionComparison(provider: .claudeCode, local: local, archive: archive)
        equal("只在档案里 = 差集大小", cmp.archiveOnlyDays, 2)
        equal("只在本机 = 反向差集", cmp.localOnlyDays, 1)

        // 只比首尾会漏掉这一种：首尾一模一样，中间少了一片
        let l2 = CoverageSpan(provider: .codex, dayKeys: ["2026-04-18", "2026-04-19", "2026-09-14"])
        let a2 = CoverageSpan(provider: .codex,
                              dayKeys: ["2026-04-18", "2026-04-19", "2026-04-20", "2026-09-14"])
        equal("首尾相同、中间缺天也要算得出来（只比首尾就漏了）",
              RetentionComparison(provider: .codex, local: l2, archive: a2).archiveOnlyDays, 1)

        // ── 拼一份现状 ──
        func rec(_ p: ProviderKind, _ day: String) -> UsageRecord? {
            guard let d = DayKey.date(day) else { return nil }
            return UsageRecord(provider: p, sessionId: "s", model: "m", timestamp: d,
                               inputUncached: 10, cacheRead: 0, cacheWrite: 0, output: 1)
        }
        func row(_ day: String, _ p: ProviderKind, requests: Int, model: String = "m") -> AggregateRow {
            AggregateRow(day: day, provider: p, model: model,
                         inputUncached: 1, cacheRead: 0, cacheWrite: 0, output: 1, requests: requests)
        }
        let recs = ["2026-09-13", "2026-09-14"].compactMap { rec(.claudeCode, $0) }
        let file = DeviceFile(deviceId: "A", deviceName: "本机", appVersion: "0.1.0", updatedAt: Date(),
                              rows: [row("2026-09-13", .claudeCode, requests: 1),
                                     row("2026-09-10", .claudeCode, requests: 1),
                                     row("2026-09-11", .claudeCode, requests: 0)],
                              sessions: [SessionCountRow(day: "2026-09-12", provider: .windsurf, count: 2)])

        let report = RetentionReport.make(records: recs, deviceFiles: [file],
                                          cleanupPeriodDays: nil, settingsFileExists: true)
        equal("生效值：没设置就是默认 30", report.effectiveCleanupDays, 30)
        equal("没设置 → 配置态是 false", report.isCleanupConfigured, false)
        equal("只出有数据的环境，顺序照 ProviderKind.allCases（全无数据的环境不占行）",
              report.comparison.map(\.provider.rawValue), ["claudeCode", "windsurf"])
        let cc = report.comparison.first { $0.provider == .claudeCode }
        equal("本机 Claude Code 2 天", cc?.local.days, 2)
        equal("档案 Claude Code 3 天", cc?.archive.days, 3)
        equal("只在档案里 2 天（09-10 / 09-11）", cc?.archiveOnlyDays, 2)
        equal("只在本机 1 天（09-14）", cc?.localOnlyDays, 1)
        equal("只有会话行的环境也算档案覆盖（Windsurf 唯一的日子来源）",
              report.comparison.first { $0.provider == .windsurf }?.archive.days, 1)
        equal("档案里有请求数缺失的行，要数出来", report.archiveRequestsMissing, 1)
        equal("档案份数", report.archiveDeviceCount, 1)
        // 2（Claude Code 的 09-10 / 09-11）+ 1（Windsurf 那条只有会话的 09-12）= 3
        equal("只在档案里的总天数（跨环境求和）", report.archiveOnlyDaysTotal, 3)
        equal("Claude Code 那一行能单独取到（30 天警示要用它说话）", report.claudeCodeLocal?.first, "2026-09-13")
    }

    // MARK: 7. 菜单栏那行字

    /// 菜单栏是**唯一一处把标签和数值拼成一串**的地方（面板里是两列，表格里是两格），
    /// 所以只有这里会出「贴两次」的毛病 —— 2026-09-25 用户在菜单栏上看到的就是
    /// `今日 $ $16.86`：`shortLabel` 写了个 `$`，而 `Formatters.cost` 自己带一个。
    /// 这一组把拼出来的整串按住，而不是只按住其中一半。
    private static func testMenuBarLabel() {
        group("7. 菜单栏文字")

        var s = MenuBarSummary()
        s.today.cost = 16.86
        s.today.tokens = 337_000_000
        s.today.requests = 3144
        s.today.sessions = 4
        s.month.cost = 5237.33
        s.month.tokens = 7_048_594_528
        s.month.requests = 30107
        s.month.unpriced = true
        s.month.requestsPartial = true

        // 根因那一半：标签里不许自带币种符号，符号只由 `Formatters.cost` 提供
        for m in MenuBarMetric.allCases {
            expect("\(m.rawValue): 标签不自带 $（币种由数值那侧给）", !m.shortLabel.contains("$"), m.shortLabel)
        }

        var cfg = MenuBarConfig()
        equal("默认只显示今日费用", cfg.labelText(s), "今日 $16.86")

        cfg.label = [.todayCost, .todayTokens]
        let two = cfg.labelText(s)
        equal("两项的形态", two, "今日 $16.86 · 今日 tokens 337M")
        equal("金额只出现一个 $（这就是用户抓到的那处）", two.filter { $0 == "$" }.count, 1)

        cfg.label = [.monthCost, .monthRequests]
        equal("下界要跟着走：金额与请求数各自带 ≥", cfg.labelText(s), "本月 ≥$5,237.33 · 本月请求 ≥30,107")

        // 菜单栏长度是所有 app 共享的，第三项会把别人的图标挤走
        cfg.label = [.todayCost, .todayTokens, .todayRequests]
        equal("最多只拼两项", cfg.labelText(s), "今日 $16.86 · 今日 tokens 337M")

        cfg.label = []
        equal("一项都不选 = 只留图标，不留一串空格", cfg.labelText(s), "")

        // 请求数数不出来时是「—」，不是 0 —— 跟表格里那一格同一个口径
        var zero = MenuBarSummary()
        zero.today.requests = 0
        cfg.label = [.todayRequests]
        equal("请求数数不出来写「—」", cfg.labelText(zero), "今日请求 —")

        var partial = MenuBarSummary()
        partial.today.requests = 0
        partial.today.requestsPartial = true
        cfg.label = [.todayRequests]
        equal("只有下界时仍写「—」（0 次和数不出来是两回事）", cfg.labelText(partial), "今日请求 —")
    }

    // MARK: 8. 生命周期与关窗行为

    /// 「关掉主窗口之后 Dock 图标该不该消失」这条线的判据。
    ///
    /// 为什么非要离屏钉住它：活的那条路径读的是 `NSApp.windows`，而**这个环境里启动路径建不出窗口**
    /// （从终端跑二进制或 `open -a` 都只得到 `active=0`），也就是说这条线在本机根本没法稳定复现。
    /// 判据是纯函数，正好把它按住 —— 挑错一个 `canBecomeMain`，症状是「点一下菜单栏图标 Dock 图标就冒出来」，
    /// 肉眼极难归因。
    private static func testWindowLifecycle() {
        group("8. 生命周期与关窗行为")

        typealias Snap = ActivationPolicyController.WindowSnapshot

        // 判据：屏幕上还有没有「真窗口」
        expect("一个窗口都没有 → 没有真窗口", !ActivationPolicyController.hasRealWindow([]))

        let panel = Snap(isVisible: true, isMiniaturized: false, canBecomeMain: false)
        expect("菜单栏面板那种窗口不算数（canBecomeMain=false）",
               !ActivationPolicyController.hasRealWindow([panel]),
               "漏掉这条：点一下菜单栏图标 Dock 图标就会被招回来")

        let main = Snap(isVisible: true, isMiniaturized: false, canBecomeMain: true)
        expect("主窗口算数", ActivationPolicyController.hasRealWindow([main]))

        // 本项目比日历多算的一条 —— 少了它，主窗口缩到 Dock 之后关掉设置窗口会让 Dock 图标消失，
        // 而主窗口还挂在 Dock 里点不开
        let mini = Snap(isVisible: false, isMiniaturized: true, canBecomeMain: true)
        expect("**最小化的主窗口算数**（缩到 Dock 之后 isVisible 会变 false）",
               ActivationPolicyController.hasRealWindow([mini]),
               "漏掉这条：Dock 图标会在窗口还在时消失，且那个窗口点不开")

        let hidden = Snap(isVisible: false, isMiniaturized: false, canBecomeMain: true)
        expect("藏起来的普通窗口不算数", !ActivationPolicyController.hasRealWindow([hidden]))
        expect("藏起来的窗口旁边有真窗口时仍算有", ActivationPolicyController.hasRealWindow([hidden, main]))

        // 关窗决策。四种参数组合都要断，尤其「关的不是主窗口」那一列
        equal("关主窗口 + 不保留 → 退出",
              ActivationPolicyController.closeOutcome(isMainWindow: true, keepRunning: false, hasMenuBarIcon: true), .terminate)
        equal("关主窗口 + 保留 + 有菜单栏图标 → 重新判形态",
              ActivationPolicyController.closeOutcome(isMainWindow: true, keepRunning: true, hasMenuBarIcon: true), .refresh)
        // 死路兜底：菜单栏图标也没了，再退成纯状态栏就三个入口全无
        equal("关主窗口 + 保留 + 没有菜单栏图标 → 留在 Dock",
              ActivationPolicyController.closeOutcome(isMainWindow: true, keepRunning: true, hasMenuBarIcon: false), .stayInDock)

        for keep in [true, false] {
            for icon in [true, false] {
                let outcome = ActivationPolicyController.closeOutcome(isMainWindow: false, keepRunning: keep, hasMenuBarIcon: icon)
                expect("关非主窗口（保留=\(keep), 图标=\(icon)）绝不退出", outcome != .terminate,
                       "得到 \(outcome)：「关个设置窗口把 App 带走」就是这类实现最常见的事故")
            }
        }

        // ⌘Q 的落点：关掉当前窗口，**不退出 App**（用户报上来的毛病：一下 ⌘Q 连状态栏一起没了）
        expect("⌘Q 关主窗口", ActivationPolicyController.closesOnQuitKey(main))
        let settings = Snap(isVisible: true, isMiniaturized: false, canBecomeMain: true)
        expect("⌘Q 关设置窗口（它也是真窗口）", ActivationPolicyController.closesOnQuitKey(settings))
        expect("⌘Q 不关藏起来的窗口", !ActivationPolicyController.closesOnQuitKey(hidden),
               "藏起来的窗口不可能是 key window，判据跟着 `canBecomeMain` 走就好，别再放宽")
        expect("**⌘Q 在菜单栏面板上什么都不做**", !ActivationPolicyController.closesOnQuitKey(panel),
               "漏掉这条：判据一旦放宽成「只要 isVisible」，点开面板按 ⌘Q 就会误关一次窗口")

        testBehaviorSettings()
        testQuitKeyShape()
        testRefreshInterval()
    }

    /// ⌘Q 的按键形状。
    ///
    /// 用真的 `NSEvent` 构造，不把判据在这里重写一遍 —— 重写等于测了个同义反复。
    /// 形状判错有两头，两头都只在按键那一刻才看得见：
    /// 一头是**漏**（⌘Q 被放行回系统那套 → 状态栏又被一起收掉，本次修的就是这个），
    /// 另一头是**吞**（⌘⇧Q 也被吃掉 → 那个组合在别处的用途失灵）。
    private static func testQuitKeyShape() {
        func key(_ chars: String, _ flags: NSEvent.ModifierFlags) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: chars,
                             charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 12)
        }

        expect("⌘Q 被拦下", key("q", [.command]).map(QuitShortcut.isQuitKey) == true)
        // 大写锁定开着时 `charactersIgnoringModifiers` 给的是大写 Q，而 caps lock 也在修饰键集合里。
        // 这两件事都必须被吸收掉，否则「大写锁定一开，⌘Q 就时灵时不灵」。
        expect("大写锁定开着（字符是大写 Q）照样认",
               key("Q", [.command, .capsLock]).map(QuitShortcut.isQuitKey) == true)

        for (name, flags) in [("⌘⇧Q", NSEvent.ModifierFlags([.command, .shift])),
                              ("⌘⌥Q", NSEvent.ModifierFlags([.command, .option])),
                              ("⌘⌃Q", NSEvent.ModifierFlags([.command, .control])),
                              ("光按 Q", NSEvent.ModifierFlags([]))] {
            expect("\(name) 放行（不是「退出」的写法）", key("q", flags).map(QuitShortcut.isQuitKey) == false)
        }
        expect("⌘W 之类的别的键放行", key("w", [.command]).map(QuitShortcut.isQuitKey) == false)
    }

    // MARK: 9. 定时刷新

    /// 档位这组纯函数，外加最要命的那一条：**「从没设过」必须是 30 分钟，不是 0**。
    ///
    /// 读盘写成 `integer(forKey:)` 的话这里会得到 0，而 0 是「关闭」—— 默认档永远轮不到，
    /// 新装的用户一上来就是关着的，界面上还看不出来哪里不对（下拉里就写着「关闭」，
    /// 看着像是用户自己选的）。`AppBehaviorSettings` 为同一个坑记过一次账。
    private static func testRefreshInterval() {
        group("9. 定时刷新")

        equal("默认档是 30 分钟", RefreshInterval.defaultMinutes, 30)
        equal("关闭就是 0", RefreshInterval.off, 0)

        // 规整：手改过 plist、或者哪天预设改了，界面上都不该出现「每 0 分钟」这种字
        equal("负数当关闭", RefreshInterval.sanitize(-3), RefreshInterval.off)
        equal("0 还是 0（关闭）", RefreshInterval.sanitize(0), RefreshInterval.off)
        equal("正常值原样", RefreshInterval.sanitize(10), 10)
        equal("超上限收到 1440", RefreshInterval.sanitize(100_000), RefreshInterval.validRange.upperBound)

        // 分档：下拉里给谁打勾全靠这一条
        equal("关闭档的文字", RefreshInterval.label(RefreshInterval.off), "关闭")
        equal("分钟档的文字", RefreshInterval.label(10), "10 分钟")
        // 不带「每」是有意的：按钮上那一格定宽，而「每 30 分钟」比「30 分钟」宽 15.2pt，
        // 主窗口工具组掏不出这 15pt（见 RefreshIntervalControl.labelWidth 那段账）
        expect("档位文字里不许把「每」加回来", !RefreshInterval.label(30).contains("每"),
               "加了「每」就等于把按钮那格定宽撑破，日期会被挤去换行")
        equal("最长的一档是四位数", RefreshInterval.label(RefreshInterval.validRange.upperBound), "1440 分钟")
        // 定宽常量够不够，是量出来的，不是估的：把 0…1440 全量一遍去撞它。
        // 改字号 / 改文案 / 把上限调大，这一条会先红。
        let need = RefreshIntervalControl.measuredLabelWidth(compact: false)
        let needCompact = RefreshIntervalControl.measuredLabelWidth(compact: true)
        expect("主窗口那格的定宽放得下最宽的一档", need <= RefreshIntervalControl.labelWidth,
               String(format: "最宽要 %.2fpt，定宽 %0.2fpt", need, RefreshIntervalControl.labelWidth))
        expect("面板那格的定宽放得下最宽的一档", needCompact <= RefreshIntervalControl.compactLabelWidth,
               String(format: "最宽要 %.2fpt，定宽 %0.2fpt", needCompact, RefreshIntervalControl.compactLabelWidth))
        expect("预设不算自定义", !RefreshInterval.isCustom(30))
        expect("关闭不算自定义", !RefreshInterval.isCustom(RefreshInterval.off))
        expect("7 分钟算自定义", RefreshInterval.isCustom(7))
        expect("自定义预填值不落在预设上（预填了预设里的数，那一档就没有存在感）",
               !RefreshInterval.presets.contains(RefreshInterval.customDefault))

        // 读写往返。用**注入的一次性 suite**，不是 `.standard` —— 这一组验的就是写入，
        // 拿真实配置域跑一遍等于把用户自己选的档位改掉，而且是静默改。
        let suite = "aiusage.selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            expect("能开出一次性 suite", false, suite)
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            // 光 `removePersistentDomain` 不够：cfprefsd 之后会把一份**空 plist** 再写回来，
            // 文件留在 `~/Library/Preferences/` 里（清掉内容、清不掉壳）。这里把壳扫一次，
            // 能扫掉就当赚了 —— 它偶尔会被 cfprefsd 抢先重建，那不是这里能管的事。
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            try? FileManager.default.removeItem(at: plist)
        }

        // 这一条单拎出来说：写成 `integer(forKey:)` 这里会得到 0，而 0 是「关闭」
        equal("**从没设过 → 30 分钟（不是 0）**", RefreshInterval.stored(in: defaults), 30)
        RefreshInterval.store(7, in: defaults)
        equal("写 7 读回 7", RefreshInterval.stored(in: defaults), 7)
        defaults.removeObject(forKey: RefreshInterval.key)
        equal("removeObject 之后读回 30", RefreshInterval.stored(in: defaults), 30)
        RefreshInterval.store(-9, in: defaults)
        equal("手改 plist 塞个负数 → 当关闭", RefreshInterval.stored(in: defaults), RefreshInterval.off)
        equal("自定义那份没设过 → 15", RefreshInterval.storedCustom(in: defaults), RefreshInterval.customDefault)
        RefreshInterval.storeCustom(45, in: defaults)
        equal("自定义写 45 读回 45", RefreshInterval.storedCustom(in: defaults), 45)

        // 键名是有用户数据挂着的事实来源，改它等于清空所有人这个设置
        equal("间隔键名不许随手改", RefreshInterval.key, "refresh.minutes.v1")
        equal("自定义键名不许随手改", RefreshInterval.customKey, "refresh.customMinutes.v1")
    }

    /// 关窗行为这个设置项的读写。
    ///
    /// 用**注入的一次性 suite**，不是 `.standard` —— 这一组验的就是写入，拿 `.standard` 跑一遍
    /// 等于把用户自己选的关窗行为改掉，而且是静默改。跑完把整个域拆掉。
    ///
    /// 最有价值的是「`removeObject` 之后读回 `true`」那条：它直接钉住实现里那个
    /// `object(forKey:) as? Bool ?? true`。写成 `bool(forKey:)` 的话「从没设过」和「设成 false」
    /// 分不出来，症状是**开关永远打不开**（默认值恰好是 true，一改成 false 就再也回不去）。
    private static func testBehaviorSettings() {
        let suite = "aiusage.selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            expect("能开出一次性 suite", false, suite)
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            // 光 `removePersistentDomain` 不够：它把里面清空成一份**空 plist**，
            // 文件本身留在 `~/Library/Preferences/` 里。每跑一次自测留一个空文件，
            // 用户那个目录会越积越多（一次开发里跑几十遍很正常）。这里把壳也扫掉。
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            try? FileManager.default.removeItem(at: plist)
        }

        func fresh() -> AppBehaviorSettings { AppBehaviorSettings(defaults: defaults) }

        expect("全新配置 → 默认保留在菜单栏", fresh().keepRunningAfterMainWindowClose)

        fresh().keepRunningAfterMainWindowClose = false
        expect("写 false 之后读回 false（同一个 suite）", !fresh().keepRunningAfterMainWindowClose)

        defaults.removeObject(forKey: AppBehaviorSettings.keepRunningKey)
        expect("**removeObject 之后读回 true**（这条钉的是 `object(forKey:) as? Bool`）",
               fresh().keepRunningAfterMainWindowClose,
               "写成 bool(forKey:) 的话这里会得到 false —— 开关一旦关掉就再也打不开")

        // 显式写 true 再读，跟「没设过」走的是同一条默认路径，但写盘确实发生了
        fresh().keepRunningAfterMainWindowClose = true
        equal("写 true 之后磁盘上确实是 true",
              defaults.object(forKey: AppBehaviorSettings.keepRunningKey) as? Bool, true)

        // 键盘名一旦改动，老用户的设置会被静默丢弃 —— 键名是有用户数据挂在上面的事实来源
        equal("键名不许随手改（改它等于清空所有用户的这个设置）",
              AppBehaviorSettings.keepRunningKey, "general.keepRunningAfterMainWindowClose.v1")
    }

    // MARK: 更新检查

    /// 更新器的纯逻辑。**不联网、不落盘** —— `UpdateSupport` 与 `UpdateSettings` 能被测起来，
    /// 靠的就是把版本比较和资产挑选从网络那条路上摘干净（见这两个文件开头）。
    ///
    /// 这里**不测**下载与换 bundle：那要真包、真盘、真重启，`SelfTest.swift` 开头的红线不允许
    /// （跑自测时用户可能正开着这个 App，换掉它自己的 bundle 是最糟的一种「测试副作用」）。
    private static func testUpdateLogic() {
        group("10. 更新检查")

        // ── 版本解析 ──
        equal("v 前缀去掉", SemanticVersion.parse("v0.1.0"), SemanticVersion(major: 0, minor: 1, patch: 0))
        equal("带不带 v 是同一个版本", SemanticVersion.parse("v0.1.0"), SemanticVersion.parse("0.1.0"))
        equal("prerelease 逐段切开", SemanticVersion.parse("1.2.3-beta.1")?.prerelease, ["beta", "1"])
        equal("build metadata 不参与", SemanticVersion.parse("1.2.3+build.9"),
              SemanticVersion(major: 1, minor: 2, patch: 3))
        expect("两段版本不猜成 x.y.0", SemanticVersion.parse("1.2") == nil, "猜了就等于替发布者做决定")
        expect("前导零是畸形", SemanticVersion.parse("v1.02.3") == nil)
        expect("非数字是畸形", SemanticVersion.parse("abc") == nil)
        expect("空串是畸形", SemanticVersion.parse("") == nil)
        expect("尾巴空的 prerelease 是畸形", SemanticVersion.parse("1.0.0-") == nil)

        // ── 排序：这一组是更新器最容易错的地方 ──
        expect("**0.1.0 < 0.1.10**（字符串比较会得出反的结论，这就是那个经典 bug）",
               SemanticVersion.parse("0.1.0")! < SemanticVersion.parse("0.1.10")!)
        expect("正式版高于同核心版本的 prerelease",
               SemanticVersion.parse("1.0.0-beta")! < SemanticVersion.parse("1.0.0")!)
        expect("主版本优先于次版本", SemanticVersion.parse("2.0.0")! > SemanticVersion.parse("1.99.99")!)
        expect("段数多的 prerelease 更大",
               SemanticVersion.parse("1.0.0-alpha")! < SemanticVersion.parse("1.0.0-alpha.1")!)
        expect("数字段小于字母段",
               SemanticVersion.parse("1.0.0-1")! < SemanticVersion.parse("1.0.0-alpha")!)
        expect("字母段按字典序",
               SemanticVersion.parse("1.0.0-alpha")! < SemanticVersion.parse("1.0.0-beta")!)

        // ── 要不要提示 ──
        expect("更高 → 提示", SemanticVersion.isNewer(tag: "v0.2.0", than: "0.1.0"))
        expect("**相等 → 不提示**（否则每次启动都重新提示同一个版本）",
               !SemanticVersion.isNewer(tag: "v0.1.0", than: "0.1.0"))
        expect("更低 → 不提示（绝不降级）", !SemanticVersion.isNewer(tag: "v0.0.9", than: "0.1.0"))
        expect("解析不出来 → 不提示", !SemanticVersion.isNewer(tag: "latest", than: "0.1.0"))

        // ── 挑资产 ──
        let v020 = SemanticVersion(major: 0, minor: 2, patch: 0)
        let canonical = UpdatePolicy.canonicalAssetName(v020)
        equal("规范名与 README、export.sh 三处必须一致", canonical, "AiToolsUsage-0.2.0-macos-universal.zip")
        equal("规范名优先",
              UpdatePolicy.selectAsset([relAsset("AiToolsUsage-0.2.0-other.zip"), relAsset(canonical)], version: v020)?.name,
              canonical)
        equal("zip 胜过 dmg",
              UpdatePolicy.selectAsset([relAsset("AiToolsUsage-0.2.0.dmg"), relAsset(canonical)], version: v020)?.name,
              canonical)
        expect("**版本对不上的 zip 要排除**（提示升 0.2.0、装上去还是 0.1.0 就是这么来的）",
               UpdatePolicy.selectAsset([relAsset("AiToolsUsage-0.1.0-macos-universal.zip")], version: v020) == nil)
        equal("只剩一个候选就是它",
              UpdatePolicy.selectAsset([relAsset("whatever-0.2.0.zip")], version: v020)?.name, "whatever-0.2.0.zip")
        expect("两个非规范名 → 有歧义，不猜",
               UpdatePolicy.selectAsset([relAsset("a-0.2.0.zip"), relAsset("b-0.2.0.zip")], version: v020) == nil)
        expect("一个 zip 都没有 → nil", UpdatePolicy.selectAsset([relAsset("x-0.2.0.dmg")], version: v020) == nil)

        // ── host 白名单 ──
        expect("api.github.com 放行", UpdatePolicy.isAllowedHost("api.github.com"))
        expect("github.com 放行", UpdatePolicy.isAllowedHost("github.com"))
        expect("**实测那个 302 目标必须放行**（写成 objects.githubusercontent.com 的话下载必失败）",
               UpdatePolicy.isAllowedHost("release-assets.githubusercontent.com"))
        expect("陌生域名拦下", !UpdatePolicy.isAllowedHost("evil.example.com"))
        expect("nil 拦下", !UpdatePolicy.isAllowedHost(nil))

        // ── 从 release 列表里挑 ──
        let withStable = [ghRelease("v0.1.0"), ghRelease("v0.2.0")]
        equal("同一批里取版本最高的", UpdatePolicy.pickRelease(from: withStable, current: "0.1.0")?.version,
              SemanticVersion(major: 0, minor: 2, patch: 0))
        expect("draft 不算数",
               UpdatePolicy.pickRelease(from: [ghRelease("v0.9.0", draft: true)], current: "0.1.0") == nil)
        equal("**一个正式版都没有时退回落 prerelease**（本仓库现在就是这样）",
              UpdatePolicy.pickRelease(from: [ghRelease("v0.1.0", prerelease: true)], current: "0.0.9")?.version,
              SemanticVersion(major: 0, minor: 1, patch: 0))
        expect("有正式版时就不看 prerelease 了",
               UpdatePolicy.pickRelease(from: [ghRelease("v0.2.0-rc1", prerelease: true), ghRelease("v0.1.0")],
                                        current: "0.1.0") == nil)
        expect("全都比当前旧 → 已是最新",
               UpdatePolicy.pickRelease(from: [ghRelease("v0.1.0")], current: "0.1.0") == nil)
        expect("用户跳过过的版本不再提示",
               UpdatePolicy.pickRelease(from: [ghRelease("v0.2.0")], current: "0.1.0", skipped: "v0.2.0") == nil)
        equal("没有 zip 资产时 asset 为 nil（界面据此退成「打开下载页」）",
              UpdatePolicy.pickRelease(from: [ghRelease("v0.2.0", assets: [ghAsset("x-0.2.0.dmg")])],
                                       current: "0.1.0")?.asset == nil, true)
        equal("正文里的 SHA-256 要捞出来",
              UpdatePolicy.pickRelease(from: [ghRelease("v0.2.0", body: "包：\n\n\(sampleDigest)  AiToolsUsage-0.2.0-macos-universal.zip\n")],
                                       current: "0.1.0")?.checksum,
              sampleDigest)
        expect("正文里没有 SHA-256 就是 nil，不因此失败",
               UpdatePolicy.pickRelease(from: [ghRelease("v0.2.0", body: "没有校验和")], current: "0.1.0")?.checksum == nil)

        // ── 键名与默认值 ──
        // **不能走 /releases/latest**：那个端点排除 prerelease，而本仓库唯一那个 release 就是 prerelease
        // （实测 404）。改成 latest 等于把功能改成永远不提示，而且不报任何错。
        equal("发布列表 URL 不许改成 /releases/latest",
              UpdatePolicy.releasesURL.absoluteString,
              "https://api.github.com/repos/vincerise/ai-tools-usage/releases?per_page=20")
        testUpdateSettingsKeys()
    }

    /// `UpdateSettings` 的读写。用**注入的一次性 suite**，理由与 `testBehaviorSettings` 完全一样：
    /// 这一组验的就是写入，拿 `.standard` 跑一遍等于把用户自己的开关改掉。
    private static func testUpdateSettingsKeys() {
        equal("自动检查键名不许随手改", UpdateSettings.autoCheckKey, "update.autoCheck.v1")
        equal("跳过版本键名不许随手改", UpdateSettings.skippedVersionKey, "update.skippedVersion.v1")
        equal("上次检查键名不许随手改", UpdateSettings.lastCheckKey, "update.lastCheck.v1")

        let suite = "aiusage.selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            expect("能开出一次性 suite", false, suite)
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            // `removePersistentDomain` 只把内容清空成一份空 plist，文件壳还留在
            // `~/Library/Preferences/` 里 —— 每跑一次自测留一个，见 testBehaviorSettings 那段账
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            try? FileManager.default.removeItem(at: plist)
        }

        func fresh() -> UpdateSettings { UpdateSettings(defaults: defaults) }

        expect("全新配置 → 默认自动检查", fresh().autoCheckEnabled)
        fresh().autoCheckEnabled = false
        expect("写 false 之后读回 false", !fresh().autoCheckEnabled)
        defaults.removeObject(forKey: UpdateSettings.autoCheckKey)
        expect("**removeObject 之后读回 true**（这条钉的是 `object(forKey:) as? Bool`）",
               fresh().autoCheckEnabled,
               "写成 bool(forKey:) 的话这里会得到 false —— 开关一旦关掉就再也打不开")

        expect("没跳过过任何版本时是 nil", fresh().skippedVersion == nil)
        fresh().skippedVersion = "v0.2.0"
        equal("跳过的版本写得进读得出", fresh().skippedVersion, "v0.2.0")

        expect("没检查过时 lastCheck 为 nil", fresh().lastCheck == nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        fresh().lastCheck = now
        equal("lastCheck 往返不掉精度", fresh().lastCheck, now)
    }

    // MARK: 工装

    private static func ghRelease(_ tag: String, prerelease: Bool = false, draft: Bool = false,
                                  assets: [GHAsset] = [], body: String? = nil) -> GHRelease {
        GHRelease(tagName: tag, body: body, draft: draft, prerelease: prerelease,
                  htmlURL: URL(string: "https://github.com/\(UpdatePolicy.owner)/\(UpdatePolicy.repo)/releases/tag/\(tag)")!,
                  assets: assets)
    }

    private static func ghAsset(_ name: String, size: Int = 2_514_069) -> GHAsset {
        GHAsset(name: name,
                browserDownloadURL: URL(string: "https://github.com/\(UpdatePolicy.owner)/\(UpdatePolicy.repo)/releases/download/v1/\(name)")!,
                size: size)
    }

    /// `selectAsset` 收的是已经映射好的 `ReleaseAsset`，所以挑资产那几条单用这个。
    private static func relAsset(_ name: String, size: Int = 2_514_069) -> ReleaseAsset {
        ReleaseAsset(name: name,
                     url: URL(string: "https://github.com/\(UpdatePolicy.owner)/\(UpdatePolicy.repo)/releases/download/v1/\(name)")!,
                     size: size)
    }

    /// 64 位 hex，取值照线上 v0.1.0 那份 release 正文（真实存在，不是编的）。
    private static let sampleDigest = "713a34396f6725f22ad85db7beafc9175101b7820f109f4ec4f91a163818b3ab"

    // MARK: 11. 登录时启动

    /// 「登录时自动启动」的状态机。**这个组一个真系统调用都不发**：注册登录项是在用户的机器上
    /// 留东西（而且是留在他系统设置的「登录项」里），跑一次自测留一个，还不能像临时目录那样自删。
    /// 所以这里全程拿 `FakeLoginItem` —— `LaunchAtLoginSettings` 的 service 是可注入的，
    /// 正是为了这一组（`LaunchAtLogin.Service` 那段注释里也是这个理由）。
    /// **绝不要为了「更真实」在这里建 `LaunchAtLogin.SystemService()`。**
    private static func testLaunchAtLogin() {
        group("11. 登录时启动")

        // 系统那四种状态怎么翻成界面上的三种（`.notFound` 与 `.notRegistered` 归到同一个「关」）
        equal("已登记 → 开", LaunchAtLogin.state(of: .enabled), .on)
        equal("没登记 → 关", LaunchAtLogin.state(of: .notRegistered), .off)
        equal("等批准 → 等批准", LaunchAtLogin.state(of: .requiresApproval), .needsApproval)
        // 这一条是**量出来的**：没登记过的 App，系统给的就是 `.notFound`，而 register() 照样成功。
        // 它要是被翻成「用不了」，所有还没开过这一项的人看到的都是一个灰开关 —— 功能等于没有。
        equal("**系统里还没有这条记录 → 关（不是「用不了」）**", LaunchAtLogin.state(of: .notFound), .off)

        // 拨开关：真的去调系统，调完回头问状态，而不是自己记一个 bool
        let fake = FakeLoginItem()
        let settings = LaunchAtLoginSettings(service: fake)
        expect("刚建出来跟着系统走", settings.state == .off && !settings.isOn)
        settings.setEnabled(true)
        equal("打开 → 登记了一次", fake.registerCalls, 1)
        equal("打开后状态回头问系统", settings.state, .on)
        expect("打开后开关是开的", settings.isOn)
        settings.setEnabled(false)
        equal("关掉 → 注销了一次", fake.unregisterCalls, 1)
        expect("关掉后开关是关的", !settings.isOn)
        expect("这一步没有报错", settings.errorMessage == nil)

        // 「等批准」算开：登记是登记上了的。画成关着的话，用户会以为刚才那下没生效、
        // 再点一次 —— 而那一次是注销，正好把想开的这项关掉。
        let pending = LaunchAtLoginSettings(service: FakeLoginItem(state: .needsApproval))
        expect("**等批准时开关算开**（不然用户再点一次就变成注销了）", pending.isOn)
        equal("但状态要单独说得出「还差个批准」", pending.state, .needsApproval)

        // 系统没接受：状态不许跟着动，只留一句话
        let failing = FakeLoginItem()
        failing.failure = FakeError()
        let failingSettings = LaunchAtLoginSettings(service: failing)
        failingSettings.setEnabled(true)
        expect("系统拒绝时开关不许自己变成开", !failingSettings.isOn)
        expect("系统拒绝要留下一句话", failingSettings.errorMessage?.isEmpty == false)
        expect("那句话里带上系统的原话", failingSettings.errorMessage?.contains("假装的失败") == true)
        failing.failure = nil
        failingSettings.setEnabled(false)
        expect("下一次成功了要把上一次的错清掉", failingSettings.errorMessage == nil)

        // 演示模式那份实现：只动内存
        let demo = LaunchAtLogin.DemoService()
        equal("演示模式默认报「没开」", demo.state, .off)
        demo.register()
        equal("演示模式点一下也能显示成开（只动内存，不碰系统）", demo.state, .on)
        demo.unregister()
        equal("再点一下回到关", demo.state, .off)
    }

    /// 假系统。只记账，一个真登录项都不会被注册。
    @MainActor
    private final class FakeLoginItem: LaunchAtLogin.Service {
        var state: LaunchAtLogin.State
        var registerCalls = 0
        var unregisterCalls = 0
        /// 设上就让两个动作都抛错，用来验「系统没接受」那条路
        var failure: Error?

        init(state: LaunchAtLogin.State = .off) { self.state = state }

        func register() throws {
            registerCalls += 1
            if let failure { throw failure }
            state = .on
        }

        func unregister() throws {
            unregisterCalls += 1
            if let failure { throw failure }
            state = .off
        }
    }

    private struct FakeError: LocalizedError {
        var errorDescription: String? { "假装的失败" }
    }

    private static func tempDir(_ tag: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusage-selftest-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func write(_ lines: [String], to url: URL) {
        let text = lines.map { $0.replacingOccurrences(of: "\n", with: "") }.joined(separator: "\n") + "\n"
        try? text.data(using: .utf8)?.write(to: url)
    }
}
