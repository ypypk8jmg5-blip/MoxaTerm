import Foundation
import SwiftUI

/// 파일 전송 하나 (폴더면 하위까지)
@MainActor
final class TransferItem: ObservableObject, Identifiable {
    enum Direction { case upload, download }
    enum State: Equatable {
        case queued, running, done
        case failed(String)
        case cancelled
        var isFinished: Bool { switch self { case .done, .failed, .cancelled: return true; default: return false } }
    }

    let id = UUID()
    let direction: Direction
    let name: String
    let localURL: URL
    let remotePath: String
    let client: SFTPClient
    let serverName: String
    let method: TransferMethod
    let streams: Int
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
        self.name = direction == .upload ? localURL.lastPathComponent : (remotePath as NSString).lastPathComponent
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
@MainActor
final class TransferManager: ObservableObject {
    @Published private(set) var items: [TransferItem] = []
    private var busy: Set<ObjectIdentifier> = []

    var activeCount: Int { items.filter { !$0.state.isFinished }.count }

    func enqueue(_ item: TransferItem) {
        items.append(item)
        pump()
    }

    func clearFinished() {
        items.removeAll { $0.state.isFinished }
    }

    func retry(_ item: TransferItem) {
        let copy = TransferItem(direction: item.direction, localURL: item.localURL, remotePath: item.remotePath,
                                client: item.client, serverName: item.serverName, method: item.method, streams: item.streams)
        copy.onComplete = item.onComplete
        items.removeAll { $0.id == item.id }
        enqueue(copy)
    }

    private func pump() {
        for item in items where item.state == .queued {
            let key = ObjectIdentifier(item.client)
            guard !busy.contains(key) else { continue }
            busy.insert(key)
            run(item)
        }
    }

    private func run(_ item: TransferItem) {
        item.markStarted()
        let flag = item.cancelFlag
        let direction = item.direction
        let local = item.localURL
        let remote = item.remotePath
        let engine = Engine(method: item.method, client: item.client, streams: item.streams, flag: flag)

        // 진행률은 0.1초마다만 화면에 반영한다
        let progress = ProgressBox()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let (done, total, file) = progress.snapshot()
                item.doneBytes = done
                if total > 0 { item.totalBytes = total }
                item.currentFile = file
                if let n = engine.notice, item.notice != n { item.notice = n }
                item.objectWillChange.send()
            }
        }

        Task {
            do {
                try await item.client.run { c in
                    switch direction {
                    case .upload:
                        progress.setTotal(Self.localSize(local))
                        try Self.upload(c, engine: engine, local: local, remote: remote, progress: progress, flag: flag)
                    case .download:
                        progress.setTotal(Int64(try c.remoteSize(remote).bytes))
                        try Self.download(c, engine: engine, remote: remote, local: local, progress: progress, flag: flag)
                    }
                }
                engine.finish()
                item.notice = engine.notice
                item.state = .done
                announce("\(item.name) \(direction == .upload ? "올리기" : "내려받기") 완료")
                item.onComplete?()
            } catch SSHError.cancelled {
                engine.finish()
                item.state = .cancelled
            } catch {
                engine.finish()
                item.notice = engine.notice
                item.state = .failed(error.localizedDescription)
                announce("\(item.name) 전송 실패")
            }
            timer.invalidate()
            let (done, total, _) = progress.snapshot()
            item.doneBytes = done
            item.totalBytes = max(total, done)
            busy.remove(ObjectIdentifier(item.client))
            // 항목의 상태만 바뀌면 이 객체를 보는 화면(진행 중 건수, 상태 표시줄)은 갱신되지 않는다
            objectWillChange.send()
            pump()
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
