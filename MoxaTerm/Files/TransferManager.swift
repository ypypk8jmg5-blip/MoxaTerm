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
    var onComplete: (() -> Void)?

    @Published var state: State = .queued
    @Published var totalBytes: Int64 = 0
    @Published var doneBytes: Int64 = 0
    @Published var currentFile = ""
    private(set) var startedAt: Date?

    fileprivate let cancelFlag = AtomicFlag()

    init(direction: Direction, localURL: URL, remotePath: String, client: SFTPClient, serverName: String) {
        self.direction = direction
        self.localURL = localURL
        self.remotePath = remotePath
        self.client = client
        self.serverName = serverName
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
                                client: item.client, serverName: item.serverName)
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

        // 진행률은 0.1초마다만 화면에 반영한다
        let progress = ProgressBox()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let (done, total, file) = progress.snapshot()
                item.doneBytes = done
                if total > 0 { item.totalBytes = total }
                item.currentFile = file
                item.objectWillChange.send()
            }
        }

        Task {
            do {
                try await item.client.run { c in
                    switch direction {
                    case .upload:
                        progress.setTotal(Self.localSize(local))
                        try Self.upload(c, local: local, remote: remote, progress: progress, flag: flag)
                    case .download:
                        progress.setTotal(Int64(try c.remoteSize(remote).bytes))
                        try Self.download(c, remote: remote, local: local, progress: progress, flag: flag)
                    }
                }
                item.state = .done
                announce("\(item.name) \(direction == .upload ? "올리기" : "내려받기") 완료")
                item.onComplete?()
            } catch SSHError.cancelled {
                item.state = .cancelled
            } catch {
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

    nonisolated private static func upload(_ c: SFTPClient, local: URL, remote: String, progress: ProgressBox, flag: AtomicFlag) throws {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir)
        if isDir.boolValue {
            if !c.exists(remote) { try c.mkdir(remote) }
            let children = try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil)
            for child in children {
                if flag.isSet { throw SSHError.cancelled }
                try upload(c, local: child, remote: remote + "/" + child.lastPathComponent, progress: progress, flag: flag)
            }
        } else {
            progress.setFile(local.lastPathComponent)
            let perms = (try? FileManager.default.attributesOfItem(atPath: local.path)[.posixPermissions] as? Int) ?? 0o644
            try c.upload(local, to: remote, mode: perms, progress: { progress.add($0) }, cancelled: { flag.isSet })
        }
    }

    nonisolated private static func download(_ c: SFTPClient, remote: String, local: URL, progress: ProgressBox, flag: AtomicFlag) throws {
        let attrs = try c.stat(remote)
        if SFTPClient.isDir(attrs) {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            for f in try c.list(remote) {
                if flag.isSet { throw SSHError.cancelled }
                if f.isSymlink && f.isDirectory { continue }  // 링크 폴더는 무한 반복 방지를 위해 건너뜀
                try download(c, remote: f.path, local: local.appendingPathComponent(f.name), progress: progress, flag: flag)
            }
        } else {
            progress.setFile((remote as NSString).lastPathComponent)
            try c.download(remote, to: local, progress: { progress.add($0) }, cancelled: { flag.isSet })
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
