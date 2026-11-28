import Foundation

/// 联通云盘（沃盘）同步传输层。
///
/// 把 SyncCore 的 `PortableRecord` 落成云盘上的 JSON 文件：
///
///     minis-sync/
///       records/<Type>/<id>__<millis>.json     每个 (type,id) 只保留最新一份
///       tombstones/<Type>/<id>__<millis>.json  删除墓碑，对端据此清理
///
/// 沃盘 API 没有 record zone、change token、mtime，所以：
/// - 增量靠文件名里的 `<millis>`，本地记 seen 表，只下载新的；
/// - 覆盖写 = 先删同 id 旧文件再上传新文件（两次 API 调用）；
/// - 变更感知靠 60s 轮询（`observe` 回调），没有服务端推送。
///
/// 自签环境没有 iCloud entitlement，本 transport 是唯一可用的远端后端。
final class WopanTransport: SyncTransport, @unchecked Sendable {
    static let shared = WopanTransport()

    let name = "wopan"
    let capabilities: TransportCapabilities = [.pushObserve, .deltaFetch, .assets, .persistence]

    /// 云盘根目录名（位于个人空间根目录下）。
    static let rootDirName = "minis-sync"
    private let pollInterval: TimeInterval = 60

    private let ioLock = NSLock()

    private var observer: ((SyncInboundBatch) -> Void)?
    private var pollTask: Task<Void, Never>?
    private var running = false

    // 目录 id 缓存：路径 -> 目录 id
    private var dirCache: [String: String] = [:]
    private let seenKey = "wopan.sync.seen"

    private var client: WopanClient { WopanCredentials.client() }

    // MARK: - SyncTransport

    func start() async throws {
        guard WopanCredentials.hasToken else { throw WopanError.invalidAccessToken }
        _ = try? await WopanCredentials.client().refreshToken()
        // 预热目录，顺带验证 token 可用。
        _ = try await recordsDir(root: try await rootDirId())
        running = true
        startPolling()
    }

    func stop() async {
        running = false
        pollTask?.cancel()
        pollTask = nil
        observer = nil
    }

    func observe(handler: @escaping (SyncInboundBatch) -> Void) {
        observer = handler
        startPolling()
    }

    func send(_ batch: SyncOutboundBatch, trigger: SyncSendTrigger) async throws -> [SyncOutcome] {
        var outcomes: [SyncOutcome] = []
        let root = try await rootDirId()

        for record in batch.records {
            do {
                try await write(record, root: root)
                outcomes.append(.success(record.id))
            } catch let e as WopanError {
                if case .network(_) = e {
                    outcomes.append(.transientFailure(record.id, retryAfter: 30))
                } else {
                    outcomes.append(.permanentFailure(record.id, reason: e.localizedDescription))
                }
            } catch {
                outcomes.append(.transientFailure(record.id, retryAfter: 30))
            }
        }

        for id in batch.deletes {
            do {
                try await writeTombstone(id, root: root)
                outcomes.append(.success(id))
            } catch {
                outcomes.append(.transientFailure(id, retryAfter: 30))
            }
        }
        return outcomes
    }

    func fullFetch(trigger: SyncFetchTrigger) async throws -> SyncInboundBatch {
        try await fetch(useSeen: false)
    }

    func fetchChanges(trigger: SyncFetchTrigger) async throws -> SyncInboundBatch {
        try await fetch(useSeen: true)
    }

    func delete(_ ids: [SyncRecordID]) async throws -> [SyncOutcome] {
        let root = try await rootDirId()
        var outcomes: [SyncOutcome] = []
        for id in ids {
            do {
                try await writeTombstone(id, root: root)
                outcomes.append(.success(id))
            } catch {
                outcomes.append(.transientFailure(id, retryAfter: 30))
            }
        }
        return outcomes
    }

    // MARK: - 轮询

    private func startPolling() {
        guard running, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64((self?.pollInterval ?? 60) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                guard let handler = self.observer else { return }
                if let batch = try? await self.fetch(useSeen: true),
                   !batch.records.isEmpty || !batch.deletes.isEmpty {
                    handler(batch)
                }
            }
        }
    }

    // MARK: - 目录

    private func rootDirId() async throws -> String {
        try await dirId(path: Self.rootDirName, parent: "0")
    }

    private func recordsDir(root: String) async throws -> String {
        try await dirId(path: "records", parent: root)
    }

    private func tombstonesDir(root: String) async throws -> String {
        try await dirId(path: "tombstones", parent: root)
    }

    private func typeDir(_ type: String, under parentId: String, parentKey: String) async throws -> String {
        try await dirId(path: Self.sanitize(type), parent: parentId, keyPrefix: parentKey)
    }

    private func dirId(path: String, parent: String, keyPrefix: String = "") async throws -> String {
        let key = "\(keyPrefix)/\(path)"
        ioLock.lock()
        let cached = dirCache[key]
        ioLock.unlock()
        if let cached { return cached }

        let children = try await listAll(parent: parent)
        if let found = children.first(where: { $0.name == path && $0.fid == nil })?.id {
            ioLock.lock(); dirCache[key] = found; ioLock.unlock()
            return found
        }
        let created = try await client.createDirectory(name: path, parentDirectoryId: parent)
        ioLock.lock(); dirCache[key] = created; ioLock.unlock()
        return created
    }

    // MARK: - 读

    private func fetch(useSeen: Bool) async throws -> SyncInboundBatch {
        let root = try await rootDirId()
        let recRoot = try await recordsDir(root: root)
        var seen = useSeen ? loadSeen() : [:]
        var records: [PortableRecord] = []
        var deletes: [SyncRecordID] = []

        for typeDirFile in try await listAll(parent: recRoot) where typeDirFile.fid == nil {
            guard let typeName = typeDirFile.name, let typeId = typeDirFile.id else { continue }
            for file in try await listAll(parent: typeId) {
                guard let fid = file.fid, let fileName = file.name else { continue }
                guard let millis = Self.millis(from: fileName) else { continue }
                guard let record = try? await downloadRecord(fid: fid) else { continue }
                let key = record.id.description
                if useSeen, let prev = seen[key], prev >= millis { continue }
                records.append(record)
                seen[key] = millis
            }
        }

        if let tombRoot = try? await tombstonesDir(root: root) {
            for typeDirFile in (try? await listAll(parent: tombRoot)) ?? [] where typeDirFile.fid == nil {
                guard let typeName = typeDirFile.name, let typeId = typeDirFile.id else { continue }
                for file in (try? await listAll(parent: typeId)) ?? [] {
                    guard let fid = file.fid, let fileName = file.name, let millis = Self.millis(from: fileName) else { continue }
                    let key = "tomb/\(typeName)/\(Self.stripMillis(fileName))"
                    if useSeen, let prev = seen[key], prev >= millis { continue }
                    if let id = try? await downloadTombstone(fid: fid) {
                        deletes.append(id)
                        seen[key] = millis
                    }
                }
            }
        }

        if useSeen { saveSeen(seen) }
        return SyncInboundBatch(records: records, deletes: deletes, sourceDeviceId: nil)
    }

    private func downloadRecord(fid: String) async throws -> PortableRecord {
        let data = try await client.downloadFile(fid: fid)
        let wire = try JSONDecoder.minis.decode(WireRecord.self, from: data)
        return wire.materialize()
    }

    private func downloadTombstone(fid: String) async throws -> SyncRecordID? {
        let data = try await client.downloadFile(fid: fid)
        let t = try JSONDecoder.minis.decode(WireTombstone.self, from: data)
        return SyncRecordID(type: t.type, id: t.id)
    }

    // MARK: - 写

    private func write(_ record: PortableRecord, root: String) async throws {
        let recRoot = try await recordsDir(root: root)
        let tDir = try await typeDir(record.id.type, under: recRoot, parentKey: "records")
        let millis = Int(Date().timeIntervalSince1970 * 1000)
        let fileName = "\(Self.sanitize(record.id.id))__\(millis).json"

        let wire = WireRecord(record: record, inlineAssets: try Self.readAssets(record.assets))
        let data = try JSONEncoder.minis.encode(wire)

        // 先清同 id 的旧版本，再写新的（沃盘不保证同名覆盖语义）。
        let prefix = Self.sanitize(record.id.id) + "__"
        let stale = try await listAll(parent: tDir).filter {
            ($0.fid != nil) && ($0.name?.hasPrefix(prefix) ?? false)
        }.compactMap { $0.fid }
        if !stale.isEmpty { try await client.delete(fids: stale) }

        _ = try await client.uploadFile(data: data, fileName: fileName, targetDirId: tDir)
    }

    private func writeTombstone(_ id: SyncRecordID, root: String) async throws {
        // 删记录文件
        if let recRoot = try? await recordsDir(root: root),
           let tDir = try? await typeDir(id.type, under: recRoot, parentKey: "records") {
            let prefix = Self.sanitize(id.id) + "__"
            let files = (try? await listAll(parent: tDir)) ?? []
            let fids = files.filter { ($0.fid != nil) && ($0.name?.hasPrefix(prefix) ?? false) }.compactMap { $0.fid }
            if !fids.isEmpty { try await client.delete(fids: fids) }
        }

        let tombRoot = try await tombstonesDir(root: root)
        let tDir = try await typeDir(id.type, under: tombRoot, parentKey: "tombstones")
        let millis = Int(Date().timeIntervalSince1970 * 1000)
        let fileName = "\(Self.sanitize(id.id))__\(millis).json"
        let data = try JSONEncoder.minis.encode(WireTombstone(type: id.type, id: id.id, at: millis))

        let prefix = Self.sanitize(id.id) + "__"
        let stale = (try? await listAll(parent: tDir)) ?? []
        let fids = stale.filter { ($0.fid != nil) && ($0.name?.hasPrefix(prefix) ?? false) }.compactMap { $0.fid }
        if !fids.isEmpty { try await client.delete(fids: fids) }

        _ = try await client.uploadFile(data: data, fileName: fileName, targetDirId: tDir)
    }

    // MARK: - 列表

    private func listAll(parent: String, pageSize: Int = 100) async throws -> [WopanFile] {
        var out: [WopanFile] = []
        var page = 1
        while true {
            let chunk = try await client.queryAllFiles(parentDirectoryId: parent, pageNum: page, pageSize: pageSize)
            out.append(contentsOf: chunk)
            if chunk.count < pageSize { break }
            page += 1
            if page > 50 { break }   // 防御：单目录 5000 条上限
        }
        return out
    }

    // MARK: - seen 表

    private func loadSeen() -> [String: Int] {
        (UserDefaults.standard.dictionary(forKey: seenKey) as? [String: Int]) ?? [:]
    }

    private func saveSeen(_ map: [String: Int]) {
        // 只保留最近 5000 条，避免无限增长。
        var trimmed = map
        if map.count > 5000 {
            let pairs = map.sorted { $0.value > $1.value }.prefix(5000).map { ($0.key, $0.value) }
            trimmed = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        }
        UserDefaults.standard.set(trimmed, forKey: seenKey)
    }

    // MARK: - 工具

    static func sanitize(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let mapped = s.map { allowed.contains($0) ? $0 : "_" }
        let out = String(mapped)
        return out.isEmpty ? "untitled" : String(out.prefix(80))
    }

    static func millis(from fileName: String) -> Int? {
        guard let r = fileName.range(of: "__", options: .backwards) else { return nil }
        let tail = fileName[r.upperBound...].replacingOccurrences(of: ".json", with: "")
        return Int(tail)
    }

    static func stripMillis(_ fileName: String) -> String {
        guard let r = fileName.range(of: "__", options: .backwards) else { return fileName }
        return String(fileName[..<r.lowerBound])
    }

    private static func readAssets(_ assets: [String: PortableAsset]) throws -> [String: String] {
        var out: [String: String] = [:]
        for (key, asset) in assets {
            guard let data = try? Data(contentsOf: asset.fileURL) else { continue }
            guard data.count <= 8 * 1024 * 1024 else { continue }
            out[key] = data.base64EncodedString()
        }
        return out
    }
}

// MARK: - 线格式

private struct WireRecord: Codable {
    let record: PortableRecord
    let inlineAssets: [String: String]

    func materialize() -> PortableRecord {
        guard !inlineAssets.isEmpty else { return record }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("minis-wopan-assets", isDirectory: true)
            .appendingPathComponent(PortableRecordPath.safe(record.id), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var assets: [String: PortableAsset] = [:]
        for (key, b64) in inlineAssets {
            guard let data = Data(base64Encoded: b64) else { continue }
            let url = dir.appendingPathComponent(key)
            try? data.write(to: url)
            assets[key] = PortableAsset(
                key: key,
                fileURL: url,
                size: data.count,
                mimeType: record.assets[key]?.mimeType
            )
        }
        return PortableRecord(
            id: record.id,
            fields: record.fields,
            assets: assets,
            schemaVersion: record.schemaVersion,
            minimumCompatibleVersion: record.minimumCompatibleVersion,
            unknownFields: record.unknownFields,
            updatedAt: record.updatedAt
        )
    }
}

private struct WireTombstone: Codable {
    let type: String
    let id: String
    let at: Int
}

private enum PortableRecordPath {
    static func safe(_ id: SyncRecordID) -> String {
        "\(WopanTransport.sanitize(id.type))_\(WopanTransport.sanitize(id.id))"
    }
}

extension JSONEncoder {
    static var minis: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var minis: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
