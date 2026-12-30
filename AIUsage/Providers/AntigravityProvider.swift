import Foundation

/// Antigravity（桌面 App、IDE 扩展与 `agy` CLI）的会话与 token 解析器。
///
/// 会话转录位于 `<appDataDir>/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`：
/// - `.system_generated` 是隐藏目录，不能走带 `.skipsHiddenFiles` 的 `ParseUtil.files`。
/// - `input_tokens` 已经是扣除 `cache_read_tokens` 之后的未缓存输入，不能再相减。
/// - `SYSTEM` / `CHECKPOINT` 步骤带 token 但省略了 `model`，沿用当前转录的活跃模型。
/// - 早期版本只有步骤没有 token 的转录，以及遗留的 `conversations/*.pb`，退回 `<sessions-only>` 记录，
///   与已有转录按 `conversationId` 去重，避免双计。
/// - 子代理转录不复制父历史，token 与请求数全部计入，但 `sessionId` 沿 `parent_conversation_id` 归并到根会话。
struct AntigravityProvider: UsageProvider {
    private static let tokenMarkers = [
        "\"input_tokens\"".data(using: .utf8)!,
        "\"output_tokens\"".data(using: .utf8)!,
        "\"cache_read_tokens\"".data(using: .utf8)!,
        "\"cache_write_tokens\"".data(using: .utf8)!,
        "\"cache_creation_tokens\"".data(using: .utf8)!,
        "\"model\"".data(using: .utf8)!,
    ]
    private static let workspaceMarker = ["\"workspace\"".data(using: .utf8)!]
    private static let sessionsOnlyModel = "<sessions-only>"

    private struct ConvMeta {
        var provider: ProviderKind?
        var parentId: String = ""
        var projectCwd: String = ""
    }

    private struct TranscriptJob {
        let url: URL
        let convId: String
        let provider: ProviderKind
        let sessionId: String
        let projectCwd: String
    }

    func scan(paths: [String]) -> [UsageRecord] {
        scan(paths: paths, useCache: true)
    }

    /// **可见性是 internal 而不是 private**：`--selftest` 传 `useCache: false` 直接跑临时目录 fixture，
    /// 避免碰用户真实的 `ScanCache.shared`。
    func scan(paths: [String], useCache: Bool) -> [UsageRecord] {
        let fm = FileManager.default
        var roots: [URL] = []
        var seenRoots = Set<String>()
        var standaloneTranscripts: [URL] = []
        var standalonePBs: [URL] = []

        for raw in paths {
            let trimmed = (raw as NSString).expandingTildeInPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: trimmed, isDirectory: &isDir) else { continue }
            let url = URL(fileURLWithPath: trimmed)
            if !isDir.boolValue {
                switch url.pathExtension.lowercased() {
                case "jsonl": standaloneTranscripts.append(url)
                case "pb": standalonePBs.append(url)
                default: break
                }
                continue
            }
            let root = Self.resolveAppDataRoot(url)
            let key = root.standardizedFileURL.path
            if seenRoots.insert(key).inserted { roots.append(root) }
        }

        var jobs: [TranscriptJob] = []
        var seenConversations = Set<String>()
        var legacyRecords: [UsageRecord] = []

        for root in roots {
            let rootDefault = Self.defaultProvider(forPath: root.path)
            var meta = Self.loadSummaries(under: root)
            Self.mergeHistoryWorkspaces(under: root, into: &meta)

            let brainURL = root.appendingPathComponent("brain", isDirectory: true)
            let conversationsURL = root.appendingPathComponent("conversations", isDirectory: true)

            if let convNames = try? fm.contentsOfDirectory(atPath: brainURL.path).sorted() {
                var discoveredConvIds: [String] = []
                for convId in convNames {
                    let transcript = brainURL
                        .appendingPathComponent(convId, isDirectory: true)
                        .appendingPathComponent(".system_generated", isDirectory: true)
                        .appendingPathComponent("logs", isDirectory: true)
                        .appendingPathComponent("transcript.jsonl")
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: transcript.path, isDirectory: &isDir),
                          !isDir.boolValue else { continue }
                    guard seenConversations.insert(convId).inserted else { continue }

                    var entry = meta[convId] ?? ConvMeta()
                    if entry.projectCwd.isEmpty || entry.provider == nil {
                        let dbURL = conversationsURL.appendingPathComponent("\(convId).db")
                        if fm.fileExists(atPath: dbURL.path) {
                            Self.fillMeta(fromConversationDB: dbURL.path, defaultProvider: rootDefault, into: &entry)
                        }
                    }
                    meta[convId] = entry
                    discoveredConvIds.append(convId)
                }

                // 先补齐全部会话元数据再归并父子，避免子代理排在父会话前面时漏继承根会话的工作目录。
                for convId in discoveredConvIds {
                    let transcript = brainURL
                        .appendingPathComponent(convId, isDirectory: true)
                        .appendingPathComponent(".system_generated", isDirectory: true)
                        .appendingPathComponent("logs", isDirectory: true)
                        .appendingPathComponent("transcript.jsonl")
                    let entry = meta[convId] ?? ConvMeta()
                    let rootSession = Self.resolveRootSessionId(for: convId, in: meta)
                    let cwd = entry.projectCwd.isEmpty ? (meta[rootSession]?.projectCwd ?? "") : entry.projectCwd
                    let provider = entry.provider ?? rootDefault
                    jobs.append(TranscriptJob(url: transcript, convId: convId, provider: provider,
                                              sessionId: rootSession, projectCwd: cwd))
                }
            }

            // 遗留 `conversations/*.pb` 回退：仅补录没有对应转录的旧会话。
            var pbDirs: [URL] = []
            var isConvDir: ObjCBool = false
            if fm.fileExists(atPath: conversationsURL.path, isDirectory: &isConvDir), isConvDir.boolValue {
                pbDirs.append(conversationsURL)
            }
            if pbDirs.isEmpty { pbDirs.append(root) }
            for dir in pbDirs {
                guard let names = try? fm.contentsOfDirectory(atPath: dir.path).sorted() else { continue }
                for name in names where name.hasSuffix(".pb") {
                    let pbURL = dir.appendingPathComponent(name)
                    var isSubDir: ObjCBool = false
                    guard fm.fileExists(atPath: pbURL.path, isDirectory: &isSubDir), !isSubDir.boolValue else { continue }
                    let pbId = pbURL.deletingPathExtension().lastPathComponent
                    guard seenConversations.insert(pbId).inserted,
                          let attrs = try? fm.attributesOfItem(atPath: pbURL.path),
                          let mtime = attrs[.modificationDate] as? Date else { continue }
                    let provider = meta[pbId]?.provider ?? rootDefault
                    let sessionId = Self.resolveRootSessionId(for: pbId, in: meta)
                    legacyRecords.append(UsageRecord(provider: provider, sessionId: sessionId,
                                                     model: Self.sessionsOnlyModel, timestamp: mtime,
                                                     inputUncached: 0, cacheRead: 0, cacheWrite: 0, output: 0))
                }
            }
        }

        // 支持用户直接把单个 transcript.jsonl 或 .pb 文件写进路径配置。
        for file in standaloneTranscripts {
            let convId = Self.conversationId(for: file)
            guard seenConversations.insert(convId).inserted else { continue }
            jobs.append(TranscriptJob(url: file, convId: convId,
                                      provider: Self.defaultProvider(forPath: file.path),
                                      sessionId: convId, projectCwd: ""))
        }
        for file in standalonePBs {
            let pbId = file.deletingPathExtension().lastPathComponent
            guard seenConversations.insert(pbId).inserted,
                  let attrs = try? fm.attributesOfItem(atPath: file.path),
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            legacyRecords.append(UsageRecord(provider: Self.defaultProvider(forPath: file.path),
                                             sessionId: pbId, model: Self.sessionsOnlyModel, timestamp: mtime,
                                             inputUncached: 0, cacheRead: 0, cacheWrite: 0, output: 0))
        }

        let jobByConvId = Dictionary(uniqueKeysWithValues: jobs.map { ($0.convId, $0) })
        let urls = jobs.map(\.url)
        let parsed: [UsageRecord] = useCache
            ? ScanCache.shared.scan(urls, parse: Self.scanTranscript)
            : urls.flatMap(Self.scanTranscript)

        var out: [UsageRecord] = []
        out.reserveCapacity(parsed.count + legacyRecords.count)
        for record in parsed {
            if let job = jobByConvId[record.sessionId] {
                let cwd = record.projectCwd.isEmpty ? job.projectCwd : record.projectCwd
                out.append(record.with(provider: job.provider, sessionId: job.sessionId, projectCwd: cwd))
            } else {
                out.append(record)
            }
        }
        out.append(contentsOf: legacyRecords)
        return out
    }

    // MARK: - 路径与环境识别

    static func resolveAppDataRoot(_ url: URL) -> URL {
        let leaf = url.lastPathComponent.lowercased()
        guard leaf == "conversations" || leaf == "brain" else { return url }
        let parent = url.deletingLastPathComponent()
        let fm = FileManager.default
        for marker in ["brain", "conversations", "conversation_summaries.db"] {
            if fm.fileExists(atPath: parent.appendingPathComponent(marker).path) {
                return parent
            }
        }
        return url
    }

    static func defaultProvider(forPath path: String) -> ProviderKind {
        let parts = path.split(separator: "/").map { $0.lowercased() }
        if parts.contains(where: { $0 == "antigravity-cli" || $0.hasSuffix("-cli") }) {
            return .antigravityCLI
        }
        return .antigravity
    }

    static func conversationId(for file: URL) -> String {
        let logsDir = file.deletingLastPathComponent()
        let sysDir = logsDir.deletingLastPathComponent()
        if logsDir.lastPathComponent == "logs", sysDir.lastPathComponent == ".system_generated" {
            let convDir = sysDir.deletingLastPathComponent()
            if !convDir.lastPathComponent.isEmpty { return convDir.lastPathComponent }
        }
        return file.deletingPathExtension().lastPathComponent
    }

    // MARK: - 元数据读取

    private static func loadSummaries(under root: URL) -> [String: ConvMeta] {
        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        guard let db = SQLiteReader(path: dbURL.path), db.hasTable("conversation_summaries") else { return [:] }
        var out: [String: ConvMeta] = [:]
        db.query("SELECT conversation_id, workspace_uris, source, app_data_dir, parent_conversation_id FROM conversation_summaries") { stmt in
            let cid = SQLiteReader.text(stmt, 0)
            guard !cid.isEmpty else { return }
            var meta = ConvMeta()
            let urisRaw = SQLiteReader.text(stmt, 1)
            if !urisRaw.isEmpty,
               let data = urisRaw.data(using: .utf8),
               let uris = try? JSONSerialization.jsonObject(with: data) as? [String] {
                meta.projectCwd = pickWorkspace(from: uris)
            }
            let source = SQLiteReader.text(stmt, 2).lowercased()
            let appDataDir = SQLiteReader.text(stmt, 3).lowercased()
            if source.contains("cli") || appDataDir.contains("cli") {
                meta.provider = .antigravityCLI
            } else if !appDataDir.isEmpty {
                meta.provider = .antigravity
            }
            meta.parentId = SQLiteReader.text(stmt, 4)
            out[cid] = meta
        }
        return out
    }

    private static func mergeHistoryWorkspaces(under root: URL, into meta: inout [String: ConvMeta]) {
        let historyURL = root.appendingPathComponent("history.jsonl")
        guard FileManager.default.fileExists(atPath: historyURL.path) else { return }
        ParseUtil.forEachLine(in: historyURL, containingAny: workspaceMarker) { obj in
            guard let cid = obj["conversationId"] as? String, !cid.isEmpty,
                  let ws = obj["workspace"] as? String, !ws.isEmpty else { return }
            if let existing = meta[cid], !existing.projectCwd.isEmpty { return }
            let picked = pickWorkspace(from: [ws])
            guard !picked.isEmpty else { return }
            var entry = meta[cid] ?? ConvMeta()
            entry.projectCwd = picked
            meta[cid] = entry
        }
    }

    private static func fillMeta(fromConversationDB path: String, defaultProvider: ProviderKind, into entry: inout ConvMeta) {
        guard let db = SQLiteReader(path: path) else { return }
        if entry.provider == nil, db.hasTable("trajectory_meta") {
            db.query("SELECT source FROM trajectory_meta LIMIT 1") { stmt in
                let source = SQLiteReader.int64(stmt, 0)
                if source == 17 {
                    entry.provider = .antigravityCLI
                } else if source > 0 {
                    entry.provider = defaultProvider
                }
            }
        }
        if entry.projectCwd.isEmpty, db.hasTable("trajectory_metadata_blob") {
            db.query("SELECT data FROM trajectory_metadata_blob WHERE id = 'main' LIMIT 1") { stmt in
                guard let blob = SQLiteReader.data(stmt, 0) else { return }
                let uris = extractProtobufWorkspaceURIs(from: blob)
                let picked = pickWorkspace(from: uris)
                if !picked.isEmpty { entry.projectCwd = picked }
            }
        }
    }

    private static func resolveRootSessionId(for convId: String, in meta: [String: ConvMeta]) -> String {
        var current = convId
        var visited: Set<String> = [convId]
        while let parent = meta[current]?.parentId, !parent.isEmpty, visited.insert(parent).inserted {
            current = parent
        }
        return current
    }

    // MARK: - 工作目录挑选与 Protobuf URI 提取

    static func pickWorkspace(from rawCandidates: [String]) -> String {
        for raw in rawCandidates {
            let normalized = ProjectResolver.normalize(raw)
            guard !normalized.isEmpty, !isInternalHelperWorkspace(normalized) else { continue }
            return normalized
        }
        return ""
    }

    private static func isInternalHelperWorkspace(_ path: String) -> Bool {
        if path.hasSuffix("/.local/share/agy-acp") || path.contains("/.local/share/agy-acp/") {
            return true
        }
        return path.hasSuffix("/.gemini/antigravity")
            || path.hasSuffix("/.gemini/antigravity-cli")
            || path.hasSuffix("/.gemini/antigravity-ide")
    }

    /// 解析 `trajectory_metadata_blob.data`：顶层 repeated field 1（length-delimited 子消息）中的
    /// field 1（length-delimited UTF-8 字符串）即工作区 URI。遇到非法 wire type 或越界立刻终止。
    static func extractProtobufWorkspaceURIs(from data: Data) -> [String] {
        var uris: [String] = []
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let buf = UnsafeBufferPointer(start: base, count: raw.count)
            forEachProtobufField(in: buf) { fieldNumber, wireType, slice in
                guard fieldNumber == 1, wireType == 2 else { return }
                forEachProtobufField(in: slice) { innerField, innerWire, innerSlice in
                    guard innerField == 1, innerWire == 2,
                          let uri = String(bytes: innerSlice, encoding: .utf8),
                          !uri.isEmpty else { return }
                    uris.append(uri)
                }
            }
        }
        return uris
    }

    private static func forEachProtobufField(
        in buf: UnsafeBufferPointer<UInt8>,
        _ body: (_ fieldNumber: UInt64, _ wireType: UInt64, _ slice: UnsafeBufferPointer<UInt8>) -> Void
    ) {
        var offset = 0
        let count = buf.count
        while offset < count {
            guard let tag = readVarint(in: buf, offset: &offset) else { return }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            guard fieldNumber > 0 else { return }
            switch wireType {
            case 0: // varint
                guard readVarint(in: buf, offset: &offset) != nil else { return }
            case 1: // 64-bit
                guard count - offset >= 8 else { return }
                offset += 8
            case 2: // length-delimited
                guard let len64 = readVarint(in: buf, offset: &offset),
                      len64 <= UInt64(count - offset) else { return }
                let len = Int(len64)
                let slice = UnsafeBufferPointer(rebasing: buf[offset..<(offset + len)])
                offset += len
                body(fieldNumber, wireType, slice)
            case 5: // 32-bit
                guard count - offset >= 4 else { return }
                offset += 4
            default:
                return
            }
        }
    }

    private static func readVarint(in buf: UnsafeBufferPointer<UInt8>, offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        for _ in 0..<10 {
            guard offset < buf.count else { return nil }
            let byte = buf[offset]
            offset += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return result }
            shift += 7
        }
        return nil
    }

    // MARK: - 单文件转录解析

    /// **可见性是 internal 而不是 private**：`--selftest` 直接喂合成转录，绕开 `ScanCache.shared`。
    static func scanTranscript(_ file: URL) -> [UsageRecord] {
        let convId = conversationId(for: file)
        let provider = defaultProvider(forPath: file.path)
        var records: [UsageRecord] = []
        var bestByStep: [Int: Int] = [:]
        var activeModel = ""
        var firstModel = ""

        ParseUtil.forEachLine(in: file, containingAny: tokenMarkers) { obj in
            if let m = obj["model"] as? String, !m.isEmpty {
                activeModel = m
                if firstModel.isEmpty { firstModel = m }
            }
            let inputUncached = max(0, ParseUtil.int(obj["input_tokens"]))
            let cacheRead = max(0, ParseUtil.int(obj["cache_read_tokens"]))
            let cacheWrite = max(0, ParseUtil.int(obj["cache_write_tokens"] ?? obj["cache_creation_tokens"]))
            let output = max(0, ParseUtil.int(obj["output_tokens"]))
            guard inputUncached + cacheRead + cacheWrite + output > 0 else { return }
            guard let ts = ParseUtil.date(from: obj["created_at"] ?? obj["timestamp"]) else { return }

            let model = activeModel.isEmpty ? "unknown" : activeModel
            let record = UsageRecord(provider: provider, sessionId: convId, model: model, timestamp: ts,
                                     inputUncached: inputUncached, cacheRead: cacheRead,
                                     cacheWrite: cacheWrite, output: output)

            if let step = parseStepIndex(obj["step_index"]) {
                if let idx = bestByStep[step] {
                    let prev = records[idx]
                    let betterTotal = record.total > prev.total
                    let betterModel = record.total == prev.total && prev.model == "unknown" && record.model != "unknown"
                    if betterTotal || betterModel {
                        records[idx] = record
                    }
                } else {
                    bestByStep[step] = records.count
                    records.append(record)
                }
            } else {
                records.append(record)
            }
        }

        if !firstModel.isEmpty {
            for i in records.indices where records[i].model == "unknown" {
                records[i] = records[i].with(model: firstModel)
            }
        }

        if !records.isEmpty { return records }

        // 早期转录只有步骤、尚未记录 token 字段：保留 1 条仅会话记录。
        var hasStep = false
        var latestTS: Date?
        ParseUtil.forEachLine(in: file, containingAny: []) { obj in
            guard obj["step_index"] != nil || obj["created_at"] != nil || obj["type"] != nil else { return }
            hasStep = true
            if let ts = ParseUtil.date(from: obj["created_at"] ?? obj["timestamp"]) {
                if let prev = latestTS {
                    if ts > prev { latestTS = ts }
                } else {
                    latestTS = ts
                }
            }
        }
        guard hasStep else { return [] }
        let fallbackTS = latestTS
            ?? (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            ?? Date()
        return [UsageRecord(provider: provider, sessionId: convId, model: sessionsOnlyModel, timestamp: fallbackTS,
                            inputUncached: 0, cacheRead: 0, cacheWrite: 0, output: 0)]
    }

    private static func parseStepIndex(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double, d.rounded() == d { return Int(d) }
        if let s = any as? String, let i = Int(s) { return i }
        return nil
    }
}
