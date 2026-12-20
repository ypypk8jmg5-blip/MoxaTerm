import Foundation
import SwiftUI

/// 파일 전송 하나 (폴더면 하위까지)
@MainActor
final class TransferItem: ObservableObject, Identifiable {
    enum Direction { case upload, download, relay }

    /// 패널 → 패널 전송에서 받는 쪽 (보내는 쪽은 client · remotePath · serverName)
    struct RelayTarget {
        let client: SFTPClient
        let directory: String
        let serverName: String
        let method: TransferMethod
        let conflict: ConflictPolicy
        /// 보내는 패널과 같은 서버·같은 계정 (서버 안에서 cp -a 로 복사)
        let sameServer: Bool
        /// 보내는 서버가 이 서버에 직접 접속할 주소 (user@host:port). 있으면 먼저 서버끼리 직접 보내 본다.
        var directAddress: String? = nil
    }

    /// 패널 → 패널 전송 옵션
    struct RelayOptions {
        /// 큰 파일을 연결 여러 쌍으로 나눠 보낼 때의 쌍 수 (1 이면 나누지 않음)
        var streams: Int = 1
        /// 보낸 뒤 sha256 으로 내용 비교
        var verify = false
    }
    enum State: Equatable {
        case queued, running, done
        case failed(String)
        case cancelled
        var isFinished: Bool { switch self { case .done, .failed, .cancelled: return true; default: return false } }
    }

    let id = UUID()
    let direction: Direction
    let name: String
    /// 올리기·내려받기의 Mac 쪽 파일 (패널 → 패널 전송에는 없음)
    let localURL: URL?
    let remotePath: String
    let client: SFTPClient
    let serverName: String
    let method: TransferMethod
    let streams: Int
    /// 패널 → 패널 전송에서 받는 서버들 (그룹 전체로 보내면 여러 대)
    let relays: [RelayTarget]
    let options: RelayOptions
    var relay: RelayTarget? { relays.first }
    /// 받는 서버별 결과 (여러 대로 보낼 때 목록에 보인다)
    @Published var results: [(server: String, text: String, ok: Bool)] = []
    /// 실제로 쓴 길 (예: 중계·병렬×4, 직접, 같은 서버)
    @Published var via: String?
    /// 실패한 받는 서버 (다시 보내기는 이 서버들에만)
    fileprivate var failedTargets: [RelayTarget] = []
    /// 패널 → 패널 전송이 끝난 뒤 받는 서버에 실제로 만든 경로
    @Published var resultPath: String?
    /// 같은 이름이 있어 건너뜀 (패널 → 패널)
    @Published var skipped = false
    var onComplete: (() -> Void)?
    /// 전송 중 알릴 것 (예: 서버에 scp 가 없어 SFTP 로 바꿈, 병렬 연결 수가 줄어듦)
    @Published var notice: String?

    @Published var state: State = .queued
    @Published var totalBytes: Int64 = 0
    @Published var doneBytes: Int64 = 0
    @Published var currentFile = ""
    private(set) var startedAt: Date?

    fileprivate let cancelFlag = AtomicFlag()

    init(direction: Direction, localURL: URL, remotePath: String, client: SFTPClient, serverName: String,
         method: TransferMethod = .scp, streams: Int = 4) {
        self.direction = direction
        self.localURL = localURL
        self.remotePath = remotePath
        self.client = client
        self.serverName = serverName
        self.method = method
        self.streams = streams
        self.relays = []
        self.options = RelayOptions()
        self.name = direction == .upload ? localURL.lastPathComponent : (remotePath as NSString).lastPathComponent
    }

    /// 패널 → 패널: 보내는 서버의 remotePath 를 받는 서버의 폴더로
    init(relayFrom remotePath: String, client: SFTPClient, serverName: String, method: TransferMethod, to targets: [RelayTarget],
         options: RelayOptions = RelayOptions()) {
        self.direction = .relay
        self.localURL = nil
        self.remotePath = remotePath
        self.client = client
        self.serverName = serverName
        self.method = method
        self.streams = options.streams
        self.relays = targets
        self.options = options
        self.name = (remotePath as NSString).lastPathComponent
    }

    /// 목록에 보일 서버 이름 (패널 → 패널은 ‘A → B’)
    var route: String {
        guard let r = relay else { return serverName }
        if relays.count > 1 { return "\(serverName) → \(r.serverName) 외 \(relays.count - 1)대" }
        return "\(serverName) → \(r.serverName)"
    }

    /// 이 전송이 쓰는 연결들 (같은 연결로 동시에 두 전송을 돌리지 않는다)
    var clientKeys: [ObjectIdentifier] {
        [ObjectIdentifier(client)] + relays.map { ObjectIdentifier($0.client) }
    }

    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }

    var speedText: String {
        guard let s = startedAt, state == .running else { return "" }
        let secs = max(Date().timeIntervalSince(s), 0.1)
        return ByteCountFormatter.string(fromByteCount: Int64(Double(doneBytes) / secs), countStyle: .file) + "/s"
    }

    func cancel() {
        cancelFlag.set()
        if state == .queued { state = .cancelled }
    }

    fileprivate func markStarted() {
        startedAt = Date()
        state = .running
    }
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// 전송 대기열. 서버(SFTP 연결)마다 한 번에 하나씩 보내고, 서로 다른 서버는 동시에 진행한다.
/// 창마다 대기열이 따로 있지만 ‘사용 중인 연결’은 모든 창이 함께 본다.
/// 그래야 두 창이 같은 두 연결로 서로 반대 방향 중계를 동시에 시작해 서로를 기다리는 일이 없다.
@MainActor
final class TransferManager: ObservableObject {
    @Published private(set) var items: [TransferItem] = []
    private static var busy: Set<ObjectIdentifier> = []
    private static let managers = NSHashTable<TransferManager>.weakObjects()

    init() {
        Self.managers.add(self)
    }

    var activeCount: Int { items.filter { !$0.state.isFinished }.count }

    func enqueue(_ item: TransferItem) {
        items.append(item)
        pump()
    }

    func clearFinished() {
        items.removeAll { $0.state.isFinished }
    }

    func retry(_ item: TransferItem) {
        let copy: TransferItem
        if !item.relays.isEmpty {
            // 여러 대 중 일부만 실패했으면 그 서버들에만 다시 보낸다
            let targets = item.failedTargets.isEmpty ? item.relays : item.failedTargets
            copy = TransferItem(relayFrom: item.remotePath, client: item.client, serverName: item.serverName, method: item.method,
                                to: targets, options: item.options)
        } else {
            copy = TransferItem(direction: item.direction, localURL: item.localURL!, remotePath: item.remotePath,
                                client: item.client, serverName: item.serverName, method: item.method, streams: item.streams)
        }
        copy.onComplete = item.onComplete
        items.removeAll { $0.id == item.id }
        enqueue(copy)
    }

    private func pump() {
        for item in items where item.state == .queued {
            let keys = item.clientKeys
            guard Self.busy.isDisjoint(with: keys) else { continue }
            Self.busy.formUnion(keys)
            run(item)
        }
    }

    private func run(_ item: TransferItem) {
        item.markStarted()
        let flag = item.cancelFlag
        let direction = item.direction
        let local = item.localURL
        let remote = item.remotePath
        // 패널 → 패널 전송은 RelayEngine 이 옮긴다 (Engine 은 쓰지 않으므로 보조 연결을 만들지 않게 sftp 로 둔다)
        let engine = Engine(method: item.relay == nil ? item.method : .sftp, client: item.client, streams: item.streams, flag: flag)
        let relayEngine = item.relay == nil ? nil
            : RelayEngine(source: item.client, sourceMethod: item.method, streams: item.options.streams, verify: item.options.verify, flag: flag)
        let dests = item.relays.map {
            RelayDestination(client: $0.client, method: $0.method, name: $0.serverName, directory: $0.directory, conflict: $0.conflict,
                             sameServer: $0.sameServer, directAddress: $0.sameServer ? nil : $0.directAddress)
        }

        // 진행률은 0.1초마다만 화면에 반영한다
        let progress = ProgressBox()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let (done, total, file) = progress.snapshot()
                item.doneBytes = done
                if total > 0 { item.totalBytes = total }
                item.currentFile = file
                if let n = relayEngine?.notice ?? engine.notice, item.notice != n { item.notice = n }
                item.objectWillChange.send()
            }
        }

        Task {
            do {
                if let relayEngine {
                    let outcomes = try await relayEngine.send(remote, to: dests, progress: progress)
                    try Self.apply(outcomes, to: item)
                } else {
                    try await item.client.run { c in
                        switch direction {
                        case .upload:
                            progress.setTotal(Self.localSize(local!))
                            try Self.upload(c, engine: engine, local: local!, remote: remote, progress: progress, flag: flag)
                        case .download:
                            progress.setTotal(Int64(try c.remoteSize(remote).bytes))
                            try Self.download(c, engine: engine, remote: remote, local: local!, progress: progress, flag: flag)
                        case .relay:
                            break
                        }
                    }
                }
                engine.finish()
                item.notice = relayEngine?.notice ?? engine.notice
                item.state = .done
                let verb = switch direction { case .upload: "올리기"; case .download: "내려받기"; case .relay: "보내기" }
                let count = item.relays.count > 1 ? " (\(item.relays.count)대)" : ""
                announce(item.skipped ? "\(item.name) 같은 이름이 있어 건너뜀" : "\(item.name) \(verb) 완료\(count)")
                item.onComplete?()
            } catch SSHError.cancelled {
                engine.finish()
                item.state = .cancelled
            } catch {
                engine.finish()
                item.notice = relayEngine?.notice ?? engine.notice
                item.state = .failed(error.localizedDescription)
                announce("\(item.name) 전송 실패")
            }
            timer.invalidate()
            let (done, total, _) = progress.snapshot()
            item.doneBytes = done
            item.totalBytes = max(total, done)
            Self.busy.subtract(item.clientKeys)
            // 항목의 상태만 바뀌면 이 객체를 보는 화면(진행 중 건수, 상태 표시줄)은 갱신되지 않는다
            objectWillChange.send()
            // 풀린 연결을 기다리던 다른 창의 전송도 시작한다
            for m in Self.managers.allObjects { m.pump() }
        }
    }

    /// 받는 서버별 결과를 항목에 적는다. 하나라도 실패했으면 실패로 던진다 (나머지 결과는 목록에 남는다).
    private static func apply(_ outcomes: [RelayOutcome], to item: TransferItem) throws {
        var results: [(server: String, text: String, ok: Bool)] = []
        var failed: [TransferItem.RelayTarget] = []
        var firstError: Error?
        var vias: [String] = []
        for (t, o) in zip(item.relays, outcomes) {
            switch o {
            case .done(let path, let via):
                results.append((t.serverName, "\(path) · \(via)", true))
                if !vias.contains(via) { vias.append(via) }
            case .skipped(let why):
                results.append((t.serverName, "건너뜀 · \(why)", true))
            case .failed(let e):
                results.append((t.serverName, "실패: \(e.localizedDescription)", false))
                failed.append(t)
                if firstError == nil { firstError = e }
            }
        }
        item.results = item.relays.count > 1 ? results : []
        item.via = vias.isEmpty ? nil : vias.joined(separator: "·")
        item.failedTargets = failed
        item.resultPath = outcomes.compactMap(\.path).first
        item.skipped = outcomes.allSatisfy { if case .skipped = $0 { return true }; return false }
        if let firstError {
            if item.relays.count == 1 { throw firstError }
            throw SSHError.sftp("\(item.relays.count)대 중 \(failed.count)대 실패 — " + failed.map { $0.serverName }.joined(separator: ", "))
        }
    }

    // MARK: 재귀 전송 (SFTP 큐 안에서 실행)

    nonisolated private static func localSize(_ url: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0
        }
        var total: Int64 = 0
        if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let f as URL in e {
                if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true {
                    total += Int64(v.fileSize ?? 0)
                }
            }
        }
        return total
    }

    nonisolated private static func upload(_ c: SFTPClient, engine: Engine, local: URL, remote: String, progress: ProgressBox, flag: AtomicFlag) throws {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir)
        if isDir.boolValue {
            if !c.exists(remote) { try c.mkdir(remote) }
            let children = try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil)
            for child in children {
                if flag.isSet { throw SSHError.cancelled }
                try upload(c, engine: engine, local: child, remote: remote + "/" + child.lastPathComponent, progress: progress, flag: flag)
            }
        } else {
            progress.setFile(local.lastPathComponent)
            let perms = (try? FileManager.default.attributesOfItem(atPath: local.path)[.posixPermissions] as? Int) ?? 0o644
            try engine.upload(local, to: remote, mode: perms, progress: progress)
        }
    }

    nonisolated private static func download(_ c: SFTPClient, engine: Engine, remote: String, local: URL, progress: ProgressBox, flag: AtomicFlag) throws {
        let attrs = try c.stat(remote)
        if SFTPClient.isDir(attrs) {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            for f in try c.list(remote) {
                if flag.isSet { throw SSHError.cancelled }
                if f.isSymlink && f.isDirectory { continue }  // 링크 폴더는 무한 반복 방지를 위해 건너뜀
                try download(c, engine: engine, remote: f.path, local: local.appendingPathComponent(f.name), progress: progress, flag: flag)
            }
        } else {
            progress.setFile((remote as NSString).lastPathComponent)
            try engine.download(remote, to: local, progress: progress)
        }
    }
}

/// 백그라운드 전송 스레드 → 화면 사이의 진행률 공유
final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done: Int64 = 0
    private var total: Int64 = 0
    private var file = ""
    func add(_ n: Int) { lock.withLock { done += Int64(n) } }
    func setTotal(_ t: Int64) { lock.withLock { total = t } }
    func setFile(_ f: String) { lock.withLock { file = f } }
    func snapshot() -> (Int64, Int64, String) { lock.withLock { (done, total, file) } }
}

/// 파일 하나의 내용을 정해진 방식으로 옮긴다. 폴더 목록·만들기는 SFTP 로 하고, 파일 내용만 여기를 거친다.
/// 전송 스레드(SFTP 큐) 안에서만 쓴다.
final class Engine: @unchecked Sendable {
    let method: TransferMethod
    let client: SFTPClient
    let flag: AtomicFlag
    private let parallel: ParallelTransfer?
    private let lock = NSLock()
    private var _notice: String?
    var notice: String? { lock.withLock { _notice } }

    init(method: TransferMethod, client: SFTPClient, streams: Int, flag: AtomicFlag) {
        self.method = method
        self.client = client
        self.flag = flag
        parallel = method == .parallel ? ParallelTransfer(primary: client, streams: streams) : nil
    }

    private func note(_ s: String) { lock.withLock { _notice = s } }

    /// 보조 연결을 닫는다 (병렬 전송)
    func finish() { parallel?.close() }

    func upload(_ local: URL, to remote: String, mode: Int, progress: ProgressBox) throws {
        let cancelled = { [flag] in flag.isSet }
        switch method {
        case .sftp:
            try client.upload(local, to: remote, mode: mode, progress: { progress.add($0) }, cancelled: cancelled)
        case .scp:
            if client.scpAvailable(),
               case .sent = try client.scpUpload(local, to: remote, mode: mode, progress: { progress.add($0) }, cancelled: cancelled) {
                return
            }
            scpFellBack()
            try client.upload(local, to: remote, mode: mode, progress: { progress.add($0) }, cancelled: cancelled)
        case .parallel:
            try parallel!.upload(local, to: remote, mode: mode, progress: { progress.add($0) }, cancelled: cancelled)
            parallelNote()
        }
    }

    func download(_ remote: String, to local: URL, progress: ProgressBox) throws {
        let cancelled = { [flag] in flag.isSet }
        switch method {
        case .sftp:
            try client.download(remote, to: local, progress: { progress.add($0) }, cancelled: cancelled)
        case .scp:
            if client.scpAvailable(),
               case .sent = try client.scpDownload(remote, to: local, progress: { progress.add($0) }, cancelled: cancelled) {
                return
            }
            scpFellBack()
            try client.download(remote, to: local, progress: { progress.add($0) }, cancelled: cancelled)
        case .parallel:
            try parallel!.download(remote, to: local, progress: { progress.add($0) }, cancelled: cancelled)
            parallelNote()
        }
    }

    /// scp 를 시작하지 못하면(서버에 scp 가 없거나 막힘) 아무것도 쓰기 전이므로 SFTP 로 다시 보낸다
    private func scpFellBack() {
        note("서버에서 scp 를 쓸 수 없어 SFTP 로 보냈습니다")
    }

    private func parallelNote() {
        guard let p = parallel else { return }
        if p.activeStreams > 1, p.activeStreams < p.streams {
            note("서버가 연결 수를 제한해 \(p.activeStreams)개 연결로 보냈습니다 (요청 \(p.streams)개)")
        }
    }
}
