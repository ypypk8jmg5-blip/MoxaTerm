import CLibSSH2
import CryptoKit
import Darwin
import Foundation

/// 받는 폴더에 같은 이름이 있을 때
enum ConflictPolicy: String, CaseIterable, Identifiable, Sendable {
    case rename, overwrite, skip
    var id: String { rawValue }
    var label: String {
        switch self {
        case .rename: return "이름을 바꿔 둘 다 두기 (‘이름 (1)’)"
        case .overwrite: return "덮어쓰기 (폴더는 안의 내용을 합침)"
        case .skip: return "건너뛰기"
        }
    }
}

/// 받는 서버 하나 (패널 → 패널 전송)
struct RelayDestination: @unchecked Sendable {
    let client: SFTPClient
    let method: TransferMethod
    /// 목록·알림에 보일 이름
    let name: String
    let directory: String
    let conflict: ConflictPolicy
    /// 보내는 패널과 같은 서버·같은 계정 (서버 안에서 cp -a)
    var sameServer = false
    /// 보내는 서버가 이 서버에 직접 접속할 주소 (user@host:port). 있으면 먼저 직접 보내기를 해 본다.
    var directAddress: String? = nil
}

/// 받는 서버 하나의 결과
enum RelayOutcome {
    case done(path: String, via: String)
    case skipped(String)
    case failed(Error)

    var path: String? { if case .done(let p, _) = self { return p }; return nil }
}

/// 서버 A 의 파일을 서버 B(여러 대일 수 있음)로 옮긴다 (패널 → 패널 전송).
/// - 같은 서버·같은 계정이면 서버 안에서 cp -a
/// - 직접 보내기를 고르면 A 에서 tar | ssh 로 B 에 바로 (A 가 B 에 키로 접속할 수 있을 때만, 안 되면 중계)
/// - 나머지는 Mac 중계: A 에서 읽은 조각을 메모리에서 바로 B 에 쓴다. 디스크에 남기지 않고 비밀번호를 서버로 보내지 않는다.
///   받는 서버가 여러 대면 한 번 읽어 모두에게 쓰고, 한 대면서 병렬 방식이면 큰 파일을 조각내 연결 여러 쌍으로 보낸다.
final class RelayEngine: @unchecked Sendable {
    let source: SFTPClient
    let sourceMethod: TransferMethod
    let streams: Int
    let verify: Bool
    let flag: AtomicFlag
    private let lock = NSLock()
    private var notes: [String] = []
    /// 예전 한 대용 API(relay(_:intoDir:conflict:progress:))가 쓰는 받는 쪽
    private let single: (client: SFTPClient, method: TransferMethod, sameServer: Bool)?

    var notice: String? { lock.withLock { notes.isEmpty ? nil : notes.joined(separator: "\n") } }

    init(source: SFTPClient, sourceMethod: TransferMethod, streams: Int = 4, verify: Bool = false, flag: AtomicFlag) {
        self.source = source
        self.sourceMethod = sourceMethod
        self.streams = max(1, min(16, streams))
        self.verify = verify
        self.flag = flag
        self.single = nil
    }

    init(source: SFTPClient, sourceMethod: TransferMethod, dest: SFTPClient, destMethod: TransferMethod,
         sameServer: Bool = false, streams: Int = 4, verify: Bool = false, flag: AtomicFlag) {
        self.source = source
        self.sourceMethod = sourceMethod
        self.streams = max(1, min(16, streams))
        self.verify = verify
        self.flag = flag
        self.single = (dest, destMethod, sameServer)
    }

    private func note(_ s: String) { lock.withLock { if !notes.contains(s) { notes.append(s) } } }

    /// 옮길 파일·폴더 하나 (원본 기준 상대 경로)
    struct Entry: Sendable {
        var relative: String
        var isDirectory: Bool
        var size: UInt64
        var mode: Int
        var mtime: UInt
        /// 심볼릭 링크면 링크가 가리키는 곳 (내용 대신 링크를 그대로 만든다)
        var link: String? = nil
    }

    /// 한 대로 보내기 (예전 API). 만든 경로, 건너뛰면 nil, 실패하면 그 오류를 던진다.
    func relay(_ srcPath: String, intoDir destDir: String, conflict: ConflictPolicy, progress: ProgressBox,
               directAddress: String? = nil) async throws -> String? {
        guard let d = single else { throw SSHError.sftp("받는 서버가 없습니다") }
        let dest = RelayDestination(client: d.client, method: d.method, name: "", directory: destDir, conflict: conflict,
                                    sameServer: d.sameServer, directAddress: directAddress)
        let result = try await send(srcPath, to: [dest], progress: progress)
        switch result[0] {
        case .done(let path, _): return path
        case .skipped: return nil
        case .failed(let e): throw e
        }
    }

    /// srcPath(파일 또는 폴더)를 받는 서버들의 폴더 안에 같은 이름으로 옮긴다. 서버마다 결과를 돌려준다.
    /// 취소하면 SSHError.cancelled 를 던진다. 한 서버가 실패해도 나머지는 계속한다.
    func send(_ srcPath: String, to dests: [RelayDestination], progress: ProgressBox) async throws -> [RelayOutcome] {
        var outcomes = [RelayOutcome?](repeating: nil, count: dests.count)
        var toRelay: [Int] = []
        let many = dests.count > 1
        for (i, d) in dests.enumerated() {
            if flag.isSet { throw SSHError.cancelled }
            do {
                if d.sameServer, case .done(let made) = try await copyOnServer(srcPath, to: d, setTotal: !many, progress: progress) {
                    outcomes[i] = made.map { .done(path: $0, via: "같은 서버") } ?? .skipped("같은 이름이 있음")
                    continue
                }
                if let address = d.directAddress, !d.sameServer {
                    switch try await sendDirect(srcPath, to: d, address: address, setTotal: !many, progress: progress) {
                    case .done(let made):
                        outcomes[i] = made.map { .done(path: $0, via: "직접") } ?? .skipped("같은 이름이 있음")
                        continue
                    case .unavailable(let why):
                        note("\(many ? d.name + ": " : "")직접 보내기가 안 되어 Mac 을 거쳐 보냈습니다 — \(why)")
                    }
                }
                toRelay.append(i)
            } catch SSHError.cancelled {
                throw SSHError.cancelled
            } catch {
                outcomes[i] = .failed(error)
            }
        }
        if !toRelay.isEmpty {
            try await relayTo(srcPath, dests: dests, indices: toRelay, outcomes: &outcomes, setTotal: !many || toRelay.count == dests.count,
                              progress: progress)
        }
        if verify {
            let done = dests.indices.compactMap { i -> (Int, String)? in
                if case .done(let path, _) = outcomes[i] { return (i, path) }
                return nil
            }
            if !done.isEmpty {
                progress.setFile("내용 비교 중 (sha256)")
                let flag = self.flag
                // 원본(-1)과 받은 서버들을 한 그룹에서 동시에 계산한다
                let source = self.source
                let hashed = await withTaskGroup(of: (Int, Result<[String: String], Error>).self) { group in
                    // 주의: 자식 작업 안에서 do { return (i, .success(try await …)) } catch { … } 로 쓰면
                    // Swift 6.4 최적화 빌드에서 i 가 틀리게 나온다. 결과를 따로 만든 뒤 묶는다.
                    group.addTask { (-1, await Self.hashResult(srcPath, on: source, flag: flag)) }
                    for (i, path) in done {
                        let c = dests[i].client
                        group.addTask { (i, await Self.hashResult(path, on: c, flag: flag)) }
                    }
                    var out: [Int: Result<[String: String], Error>] = [:]
                    for await (i, r) in group { out[i] = r }
                    return out
                }
                if flag.isSet { throw SSHError.cancelled }
                guard let srcResult = hashed[-1] else { throw SSHError.sftp("원본의 sha256 을 계산하지 못했습니다") }
                let src = try srcResult.get()
                for (i, path) in done {
                    do {
                        guard let r = hashed[i] else { throw SSHError.sftp("받은 쪽의 sha256 을 계산하지 못했습니다") }
                        let dst = try r.get()
                        for (rel, h) in src where dst[rel] != h {
                            let shown = rel == "." ? (path as NSString).lastPathComponent : String(rel.dropFirst(2))
                            throw SSHError.sftp(dst[rel] == nil ? "받은 쪽에 없습니다 — \(shown)" : "내용이 다릅니다 (sha256) — \(shown)")
                        }
                    } catch {
                        outcomes[i] = .failed(error)
                    }
                }
                let ok = done.filter { if case .done = outcomes[$0.0] { return true }; return false }.count
                if ok > 0 { note("내용 비교: " + (many ? "\(ok)대 " : "") + "파일 \(src.count)개 sha256 일치") }
            }
        }
        return outcomes.map { $0 ?? .failed(SSHError.sftp("결과 없음")) }
    }

    // MARK: Mac 중계 (한 번 읽어 여러 대에 쓰기, 한 대면 병렬 조각 전송)

    private func relayTo(_ srcPath: String, dests: [RelayDestination], indices: [Int], outcomes: inout [RelayOutcome?],
                         setTotal: Bool, progress: ProgressBox) async throws {
        // 1) 보내는 쪽: 목록과 크기
        let (entries, srcSCP) = try await source.run { [sourceMethod, flag] c -> ([Entry], Bool) in
            let attrs = try c.stat(srcPath)
            let name = (srcPath as NSString).lastPathComponent
            var list: [Entry] = []
            if SFTPClient.isDir(attrs) {
                list.append(Entry(relative: name, isDirectory: true, size: 0, mode: Int(attrs.permissions & 0o7777), mtime: attrs.mtime))
                try Self.walk(c, path: srcPath, relative: name, into: &list, flag: flag)
            } else {
                list.append(Entry(relative: name, isDirectory: false, size: attrs.filesize, mode: Int(attrs.permissions & 0o7777), mtime: attrs.mtime))
            }
            return (list, sourceMethod != .sftp && sourceMethod != .parallel && c.scpAvailable())
        }
        let bytes = entries.reduce(UInt64(0)) { $0 + $1.size }
        if setTotal { progress.setTotal(Int64(bytes) * Int64(indices.count)) }
        let top = entries[0]

        // 2) 받는 쪽마다: 이름 정하기, 폴더 만들기
        var active: [(index: Int, root: String, scp: Bool)] = []
        for i in indices {
            let d = dests[i]
            do {
                let placed = try await d.client.run { c -> (String, Bool)? in
                    guard let (target, _) = try Self.target(for: top.relative, isDirectory: top.isDirectory, in: d.directory,
                                                            conflict: d.conflict, on: c) else { return nil }
                    if d.sameServer, try self.isSameSpot(srcPath, target) { return nil }
                    for e in entries where e.isDirectory {
                        let path = Self.join(target, String(e.relative.dropFirst(top.relative.count)))
                        if !c.exists(path) { try c.mkdir(path, mode: (e.mode & 0o777) | 0o700) }
                    }
                    return (target, d.method == .scp && c.scpAvailable())
                }
                if let (root, scp) = placed {
                    active.append((i, root, scp))
                } else {
                    outcomes[i] = .skipped("같은 이름이 있음")
                    if notice == nil { note("받는 폴더에 같은 이름이 있어 건너뛰었습니다") }
                }
            } catch SSHError.cancelled {
                throw SSHError.cancelled
            } catch {
                outcomes[i] = .failed(error)
            }
        }
        if active.isEmpty { return }
        if (sourceMethod == .scp && !srcSCP) || active.contains(where: { dests[$0.index].method == .scp && !$0.scp }) {
            note("서버에서 scp 를 쓸 수 없어 SFTP 로 보냈습니다")
        }

        // 한 대에만 보내고 어느 쪽이든 병렬 방식이면, 큰 파일은 연결 여러 쌍으로 조각내 보낸다
        let wantsParallel = active.count == 1 && streams > 1 && (sourceMethod == .parallel || dests[active[0].index].method == .parallel)
        let pool = wantsParallel ? RelayPool(source: source, dest: dests[active[0].index].client, streams: streams) : nil
        defer { pool?.close() }
        var usedStreams = 1

        // 3) 파일 내용
        for e in entries where !e.isDirectory {
            if flag.isSet { throw SSHError.cancelled }
            if active.isEmpty { break }
            let rest = String(e.relative.dropFirst(top.relative.count))
            let from = rest.isEmpty ? srcPath : Self.join(srcPath, rest)
            progress.setFile((from as NSString).lastPathComponent)
            if let link = e.link {
                for a in active {
                    let to = rest.isEmpty ? a.root : Self.join(a.root, rest)
                    do {
                        try await dests[a.index].client.run { c in try c.placeSymlink(to, pointingTo: link) }
                    } catch {
                        outcomes[a.index] = .failed(error)
                    }
                }
                active.removeAll { outcomes[$0.index] != nil }
                continue
            }
            if let pool, e.size >= ParallelTransfer.threshold, pool.prepare() > 1 {
                let a = active[0]
                let to = rest.isEmpty ? a.root : Self.join(a.root, rest)
                do {
                    try await parallelFile(from: from, to: to, entry: e, pool: pool, progress: progress)
                    usedStreams = max(usedStreams, pool.count)
                } catch SSHError.cancelled {
                    throw SSHError.cancelled
                } catch {
                    outcomes[a.index] = .failed(error)
                    active.removeAll()
                }
                continue
            }
            let targets = active.map { a in (a.index, rest.isEmpty ? a.root : Self.join(a.root, rest), a.scp) }
            let failures = try await fanOutFile(from: from, targets: targets, dests: dests, entry: e, srcSCP: srcSCP, progress: progress)
            for (i, err) in failures { outcomes[i] = .failed(err) }
            active.removeAll { outcomes[$0.index] != nil }
        }
        if wantsParallel, let pool {
            if usedStreams > 1 {
                note("연결 \(usedStreams)쌍으로 나눠 보냈습니다 (병렬)")
            } else if pool.prepared && pool.count < 2 {
                note("병렬 연결을 더 열 수 없어 연결 하나로 보냈습니다")
            }
        }
        let via = usedStreams > 1 ? "중계·병렬×\(usedStreams)" : (dests.count > 1 ? "중계·동시" : "중계")
        for a in active { outcomes[a.index] = .done(path: a.root, via: via) }
    }

    /// 파일 하나를 한 번 읽어 여러 서버에 동시에 쓴다. 읽는 쪽과 쓰는 쪽이 각자의 연결(직렬 큐)에서 돌고 ChunkPipe 가 잇는다.
    /// 가장 느린 서버 속도에 맞춰 진행하고, 한 서버가 실패해도 나머지는 계속한다. 실패한 서버별 오류를 돌려준다.
    private func fanOutFile(from: String, targets: [(index: Int, to: String, scp: Bool)], dests: [RelayDestination],
                            entry: Entry, srcSCP: Bool, progress: ProgressBox) async throws -> [Int: Error] {
        let pipes = targets.map { _ in ChunkPipe(capacity: 8, flag: flag) }
        let fan = FanOut(pipes)
        let readTask = Task { () -> Error? in
            do {
                try await self.source.run { c in try c.relayRead(from, size: entry.size, useSCP: srcSCP, into: fan) }
                fan.finish()
                return nil
            } catch {
                fan.fail(error)
                return error
            }
        }
        let writeErrors = await withTaskGroup(of: (Int, Error?).self) { group -> [Int: Error] in
            for (k, t) in targets.enumerated() {
                let pipe = pipes[k]
                let client = dests[t.index].client
                group.addTask {
                    do {
                        try await client.run { c in
                            let part = t.to + ".moxapart"
                            do {
                                try c.relayWrite(to: part, size: entry.size, mode: entry.mode, mtime: entry.mtime, useSCP: t.scp,
                                                 from: pipe, progress: { progress.add($0) })
                                try c.finishRelay(part: part, final: t.to, mode: entry.mode, mtime: entry.mtime)
                            } catch {
                                pipe.fail(error)
                                _ = try? c.removeQuietly(part)
                                throw error
                            }
                        }
                        return (t.index, nil)
                    } catch {
                        pipe.fail(error)
                        return (t.index, error)
                    }
                }
            }
            var out: [Int: Error] = [:]
            for await (i, e) in group { if let e { out[i] = e } }
            return out
        }
        let readError = await readTask.value
        if flag.isSet { throw SSHError.cancelled }
        // 읽는 쪽이 원인이면 모든 서버가 그 오류로 실패한 것이다
        if let readError, !(readError is ChunkPipe.OtherSideFailed) {
            return Dictionary(uniqueKeysWithValues: targets.map { ($0.index, readError) })
        }
        return writeErrors.filter { !($0.value is ChunkPipe.OtherSideFailed) || readError == nil }
    }

    /// 큰 파일 하나를 구간으로 나눠, 구간마다 (A 연결, B 연결) 한 쌍이 맡아 같은 위치에 쓴다
    private func parallelFile(from: String, to: String, entry: Entry, pool: RelayPool, progress: ProgressBox) async throws {
        let part = to + ".moxapart"
        let dest = pool.dst[0]
        try await dest.run { c in try c.createEmpty(part, mode: (entry.mode & 0o777) | 0o600) }
        let ranges = ParallelTransfer.ranges(size: entry.size, parts: pool.count)
        let abort = AtomicFlag()
        let lock = NSLock()
        var firstError: Error?
        let flag = self.flag
        let stop = { flag.isSet || abort.isSet }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for (k, range) in ranges.enumerated() {
                let pipe = ChunkPipe(capacity: 4, flag: abort)
                let record: (Error) -> Void = { e in
                    abort.set()
                    pipe.fail(e)
                    if case SSHError.cancelled = e { return }
                    if e is ChunkPipe.OtherSideFailed { return }
                    lock.withLock { if firstError == nil { firstError = e } }
                }
                for side in 0..<2 {
                    group.enter()
                    let t = Thread {
                        defer { group.leave() }
                        do {
                            if side == 0 {
                                try pool.src[k].runSync { c in
                                    try c.relayReadRange(from, offset: range.0, length: range.1, into: pipe, cancelled: stop)
                                }
                                pipe.finish()
                            } else {
                                try pool.dst[k].runSync { c in
                                    try c.relayWriteRange(part, offset: range.0, from: pipe, progress: { progress.add($0) })
                                }
                            }
                        } catch {
                            record(flag.isSet ? SSHError.cancelled : error)
                        }
                    }
                    t.qualityOfService = .userInitiated
                    t.start()
                }
            }
            group.notify(queue: .global()) { done.resume() }
        }
        if flag.isSet || firstError != nil || abort.isSet {
            _ = try? await dest.run { c in try c.removeQuietly(part) }
            if flag.isSet { throw SSHError.cancelled }
            throw firstError ?? SSHError.cancelled
        }
        try await dest.run { c in try c.finishRelay(part: part, final: to, mode: entry.mode, mtime: entry.mtime) }
    }

    /// 받는 쪽에서 쓸 경로를 정한다. 건너뛰면 nil. merge 가 참이면 이미 있는 폴더에 합친다.
    static func target(for name: String, isDirectory: Bool, in destDir: String, conflict: ConflictPolicy,
                       on c: SFTPClient) throws -> (path: String, merge: Bool)? {
        let dir = try resolve(destDir, on: c)
        guard c.exists(dir), SFTPClient.isDir(try c.stat(dir)) else {
            throw SSHError.sftp("받을 폴더가 없습니다 — \(dir)")
        }
        let target = join(dir, name)
        guard let existing = try? c.stat(target, follow: false) else { return (target, false) }
        switch conflict {
        case .skip:
            return nil
        case .rename:
            return (uniqueName(for: target, on: c), false)
        case .overwrite:
            // 파일 자리에 폴더(또는 그 반대)는 덮어쓰지 않고 이름을 바꾼다
            if SFTPClient.isDir(existing) != isDirectory { return (uniqueName(for: target, on: c), false) }
            return (target, isDirectory)
        }
    }

    /// 같은 서버에서 보낼 것과 받을 곳이 같은 자리인가. 같으면 건너뛰고, 폴더를 제 안으로 보내면 거절한다.
    private func isSameSpot(_ src: String, _ target: String) throws -> Bool {
        if target == src {
            note("보낼 것과 받을 곳이 같아 건너뛰었습니다")
            return true
        }
        if target.hasPrefix(src + "/") {
            throw SSHError.sftp("폴더를 그 폴더 안으로 보낼 수 없습니다 — \(target)")
        }
        return false
    }

    // MARK: 같은 서버 안 복사

    private enum ServerCopy { case done(String?), unavailable }

    /// 같은 서버면 받는 쪽 연결에서 cp -a 를 실행한다. 명령을 쓸 수 없거나 원본이 안 보이면 .unavailable (중계로 넘어감).
    private func copyOnServer(_ srcPath: String, to d: RelayDestination, setTotal: Bool, progress: ProgressBox) async throws -> ServerCopy {
        try await d.client.run { [flag] c -> ServerCopy in
            guard let a = try? c.stat(srcPath) else { return .unavailable }
            let isDir = SFTPClient.isDir(a)
            let name = (srcPath as NSString).lastPathComponent
            guard let (target, merge) = try Self.target(for: name, isDirectory: isDir, in: d.directory, conflict: d.conflict, on: c) else {
                self.note("받는 폴더에 같은 이름이 있어 건너뛰었습니다")
                return .done(nil)
            }
            if try self.isSameSpot(srcPath, target) { return .done(nil) }
            if !isDir && setTotal { progress.setTotal(Int64(a.filesize)) }
            progress.setFile(name)
            let cancelled = { flag.isSet }
            if merge {
                // 이미 있는 폴더에 안의 내용을 합친다 (취소하면 그때까지 복사한 것은 남는다)
                let r = try c.exec(Self.watched(#"cp -a -- "$1" "$2""#, srcPath + "/.", target), cancelled: cancelled)
                if r.status == 126 || r.status == 127 { return .unavailable }
                if flag.isSet { throw SSHError.cancelled }
                guard r.status == 0 else { throw SSHError.sftp("서버 안 복사 실패: \(r.message)") }
            } else {
                let part = target + ".moxapart"
                let r: SFTPClient.ExecResult
                do {
                    r = try c.exec(Self.watched(#"cp -a -- "$1" "$2""#, srcPath, part), cancelled: cancelled)
                } catch is SFTPClient.ExecUnavailable {
                    return .unavailable
                }
                if r.status == 126 || r.status == 127 { c.removeTreeQuietly(part); return .unavailable }
                if flag.isSet { c.removeTreeQuietly(part); throw SSHError.cancelled }
                guard r.status == 0 else {
                    c.removeTreeQuietly(part)
                    throw SSHError.sftp("서버 안 복사 실패: \(r.message)")
                }
                try Self.putInPlace(part, at: target, on: c)
            }
            if !isDir { progress.add(Int(a.filesize)) }
            self.note("같은 서버라 서버 안에서 바로 복사했습니다 (cp -a)")
            return .done(target)
        }
    }

    /// 다 만든 part 를 제 이름으로 (덮어쓰기면 같은 종류의 파일만 여기 온다)
    private static func putInPlace(_ part: String, at target: String, on c: SFTPClient) throws {
        if let old = try? c.stat(target, follow: false), !SFTPClient.isDir(old) {
            try c.removeFile(target)
        }
        try c.rename(part, to: target)
    }

    // MARK: 서버 → 서버 직접 (tar | ssh)

    private enum Direct { case done(String?), unavailable(String) }

    /// 보내는 서버에서 tar | ssh 로 받는 서버에 바로 보낸다. 보내는 서버가 이미 키로 접속할 수 있어야 한다 (BatchMode: 묻지 않음).
    /// 비밀번호는 어디에도 보내지 않는다. 안 되면 .unavailable 과 이유 (중계로 넘어감).
    private func sendDirect(_ srcPath: String, to d: RelayDestination, address: String, setTotal: Bool,
                            progress: ProgressBox) async throws -> Direct {
        guard let (user, host, port) = Self.parseAddress(address) else { return .unavailable("주소 형식이 맞지 않습니다: \(address)") }
        let (isDir, size) = try await source.run { c -> (Bool, UInt64) in
            let a = try c.stat(srcPath)
            return (SFTPClient.isDir(a), SFTPClient.isDir(a) ? 0 : a.filesize)
        }
        let name = (srcPath as NSString).lastPathComponent
        let placed = try await d.client.run { c -> (String, Bool)? in
            guard let (target, merge) = try Self.target(for: name, isDirectory: isDir, in: d.directory, conflict: d.conflict, on: c) else {
                return nil
            }
            return (target, merge)
        }
        guard let (target, merge) = placed else {
            note("받는 폴더에 같은 이름이 있어 건너뛰었습니다")
            return .done(nil)
        }
        if merge { return .unavailable("폴더 합치기는 Mac 중계로 합니다") }
        // 받는 쪽에 임시 폴더를 만들어 그 안에 풀고, 끝나면 제 이름으로 옮긴다
        let stage = (target as NSString).deletingLastPathComponent + "/.moxapart-" + UUID().uuidString.prefix(8).lowercased()
        let remote = "mkdir -p -- \(Self.shellQuote(stage)) && tar -xpf - -C \(Self.shellQuote(stage))"
        let parent = (srcPath as NSString).deletingLastPathComponent
        let inner = #"cd -- "$1" && tar -cf - "./$2" | ssh -o BatchMode=yes -o ConnectTimeout=8 -p "$3" "$4" "$5""#
        if setTotal { progress.setTotal(Int64(size)) }
        progress.setFile(name)
        let r: SFTPClient.ExecResult
        do {
            r = try await source.run { [flag] c in
                try c.exec(Self.watched(inner, parent.isEmpty ? "/" : parent, name, String(port), "\(user)@\(host)", remote),
                           cancelled: { flag.isSet })
            }
        } catch is SFTPClient.ExecUnavailable {
            return .unavailable("보내는 서버에서 명령을 실행할 수 없습니다")
        }
        let cleanup = { _ = try? await d.client.run { c in c.removeTreeQuietly(stage) } }
        if flag.isSet { await cleanup(); throw SSHError.cancelled }
        guard r.status == 0 else {
            await cleanup()
            let why = r.stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("Warning") } ?? "종료 코드 \(r.status)"
            return .unavailable(why)
        }
        do {
            try await d.client.run { c in
                try Self.putInPlace(Self.join(stage, name), at: target, on: c)
                c.removeTreeQuietly(stage)
            }
        } catch {
            await cleanup()
            throw error
        }
        progress.add(Int(size))
        note("서버끼리 직접 보냈습니다 (\(host))")
        return .done(target)
    }

    /// user@host:port, user@host, host:port, host → (user, host, port). user 가 없으면 nil.
    static func parseAddress(_ s: String) -> (String, String, Int)? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let at = t.firstIndex(of: "@") else { return nil }
        let user = String(t[..<at])
        var rest = String(t[t.index(after: at)...])
        var port = 22
        if let colon = rest.lastIndex(of: ":"), let p = Int(rest[rest.index(after: colon)...]) {
            port = p
            rest = String(rest[..<colon])
        }
        guard !user.isEmpty, !rest.isEmpty, !rest.contains(" ") else { return nil }
        return (user, rest, port)
    }

    // MARK: 내용 비교 (sha256)

    /// 경로 기준 상대 경로("./a/b", 파일 하나면 ".") → sha256
    static func hashResult(_ path: String, on client: SFTPClient, flag: AtomicFlag) async -> Result<[String: String], Error> {
        do { return .success(try await hashes(path, on: client, flag: flag)) } catch { return .failure(error) }
    }

    static func hashes(_ path: String, on c: SFTPClient, flag: AtomicFlag) async throws -> [String: String] {
        try await c.run { c in
            let script = #"H=sha256sum; command -v sha256sum >/dev/null 2>&1 || H="shasum -a 256"; "#
                + #"if [ -d "$1" ]; then cd -- "$1" && find . -type f -exec $H {} + ; else h=$($H < "$1") || exit $?; echo "${h%% *}  ."; fi"#
            if let r = try? c.exec("sh -c \(shellQuote(script)) sh \(shellQuote(path))", cancelled: { flag.isSet }, captureOutput: true),
               r.status == 0 {
                var out: [String: String] = [:]
                for line in String(decoding: r.stdout, as: UTF8.self).split(separator: "\n") {
                    guard line.count > 66 else { continue }
                    let hash = String(line.prefix(64))
                    let rel = String(line.dropFirst(66))
                    out[rel] = hash.lowercased()
                }
                return out
            }
            if flag.isSet { throw SSHError.cancelled }
            // 서버에서 계산할 수 없으면 Mac 에서 (내용을 한 번 더 읽는다)
            return try c.hashesOverSFTP(path, cancelled: { flag.isSet })
        }
    }

    /// 서버 명령을 감시 아래 실행한다: 연결 쪽에서 입력을 닫으면(취소) 명령과 그 자식(cp, tar, ssh)을 멈춘다.
    /// 백그라운드 작업은 입력이 /dev/null 로 바뀌므로 원래 입력을 fd 3 으로 넘겨 감시가 읽게 한다.
    static func watched(_ inner: String, _ args: String...) -> String {
        let outer = #"i=$1; shift; exec 3<&0; sh -c "$i" sh "$@" </dev/null & p=$!; "#
            + #"{ cat >/dev/null 2>&1; pkill -P $p 2>/dev/null; kill $p 2>/dev/null; } <&3 >/dev/null 2>&1 & w=$!; exec 3<&-; "#
            + #"wait $p; s=$?; kill $w 2>/dev/null; exit $s"#
        return "sh -c \(shellQuote(outer)) sh \(shellQuote(inner)) " + args.map(shellQuote).joined(separator: " ")
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    // MARK: 경로 도우미

    private static func walk(_ c: SFTPClient, path: String, relative: String, into list: inout [Entry], flag: AtomicFlag) throws {
        for f in try c.list(path) {
            if flag.isSet { throw SSHError.cancelled }
            let rel = relative + "/" + f.name
            // 폴더 안의 심볼릭 링크는 따라가지 않고 링크 그대로 만든다 (cp -a 와 같게, 링크 폴더 무한 반복도 막음)
            if f.isSymlink {
                list.append(Entry(relative: rel, isDirectory: false, size: 0, mode: 0, mtime: 0, link: try c.readlink(f.path)))
                continue
            }
            if f.isDirectory {
                let a = try c.stat(f.path)
                list.append(Entry(relative: rel, isDirectory: true, size: 0, mode: Int(a.permissions & 0o7777), mtime: a.mtime))
                try walk(c, path: f.path, relative: rel, into: &list, flag: flag)
            } else {
                let a = try c.stat(f.path)
                list.append(Entry(relative: rel, isDirectory: false, size: a.filesize, mode: Int(a.permissions & 0o7777), mtime: a.mtime))
            }
        }
    }

    /// "~" 와 "~/…" 는 SFTP 가 풀어 주지 않으므로 로그인 폴더로 바꾼다
    static func resolve(_ dir: String, on c: SFTPClient) throws -> String {
        var d = dir.trimmingCharacters(in: .whitespaces)
        if d.isEmpty || d == "~" { return try c.realpath(".") }
        if d.hasPrefix("~/") { d = try c.realpath(".") + String(d.dropFirst(1)) }
        if !d.hasPrefix("/") { d = try c.realpath(".") + "/" + d }
        while d.count > 1 && d.hasSuffix("/") { d.removeLast() }
        return d
    }

    static func join(_ dir: String, _ name: String) -> String {
        let n = name.hasPrefix("/") ? String(name.dropFirst()) : name
        if n.isEmpty { return dir }
        return dir == "/" ? "/" + n : dir + "/" + n
    }

    /// 파일.txt → 파일 (1).txt, 폴더 → 폴더 (1)
    static func uniqueName(for path: String, on c: SFTPClient) -> String {
        let ns = path as NSString
        let dir = ns.deletingLastPathComponent
        let name = ns.lastPathComponent
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty || name.hasPrefix(".") ? name : (name as NSString).deletingPathExtension
        for i in 1...999 {
            let candidate = ext.isEmpty || name.hasPrefix(".") ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            let full = join(dir, candidate)
            if !c.lexists(full) { return full }
        }
        return join(dir, "\(name) (\(UUID().uuidString.prefix(6)))")
    }
}

/// 읽는 쪽이 조각을 넣는 곳 (파이프 하나, 또는 여러 파이프에 똑같이)
protocol ChunkSink: AnyObject {
    func put(_ d: Data) throws
}

/// 두 전송 스레드 사이의 제한된 버퍼. 쓰는 쪽이 느리면 읽는 쪽이 기다린다 (메모리 상한 = capacity × 조각 크기).
final class ChunkPipe: ChunkSink, @unchecked Sendable {
    /// 상대편이 실패하거나 멈춰서 이쪽도 그만두는 경우
    struct OtherSideFailed: LocalizedError {
        var errorDescription: String? { "상대 서버 쪽 전송이 멈췄습니다" }
    }

    private let cond = NSCondition()
    private var chunks: [Data] = []
    private var finished = false
    private var broken = false
    private let capacity: Int
    private let flag: AtomicFlag

    init(capacity: Int, flag: AtomicFlag) {
        self.capacity = capacity
        self.flag = flag
    }

    func put(_ d: Data) throws {
        cond.lock(); defer { cond.unlock() }
        while chunks.count >= capacity && !broken && !flag.isSet {
            cond.wait(until: Date().addingTimeInterval(0.2))
        }
        if flag.isSet { throw SSHError.cancelled }
        if broken { throw OtherSideFailed() }
        chunks.append(d)
        cond.broadcast()
    }

    /// 다음 조각. 읽는 쪽이 다 보냈으면 nil.
    func take() throws -> Data? {
        cond.lock(); defer { cond.unlock() }
        while chunks.isEmpty && !finished && !broken && !flag.isSet {
            cond.wait(until: Date().addingTimeInterval(0.2))
        }
        if flag.isSet { throw SSHError.cancelled }
        if broken { throw OtherSideFailed() }
        if chunks.isEmpty { return nil }
        let d = chunks.removeFirst()
        cond.broadcast()
        return d
    }

    func finish() {
        cond.lock(); finished = true; cond.broadcast(); cond.unlock()
    }

    func fail(_ error: Error) {
        cond.lock(); broken = true; cond.broadcast(); cond.unlock()
    }

    var isBroken: Bool { cond.lock(); defer { cond.unlock() }; return broken }
}

/// 한 번 읽은 조각을 여러 파이프(받는 서버들)에 똑같이 넣는다. 멈춘 서버는 빼고 계속하며, 모두 멈추면 읽기도 멈춘다.
final class FanOut: ChunkSink, @unchecked Sendable {
    private let pipes: [ChunkPipe]
    init(_ pipes: [ChunkPipe]) { self.pipes = pipes }

    func put(_ d: Data) throws {
        var alive = 0
        for p in pipes where !p.isBroken {
            do {
                try p.put(d)
                alive += 1
            } catch is ChunkPipe.OtherSideFailed {
                continue
            }
        }
        if alive == 0 { throw ChunkPipe.OtherSideFailed() }
    }

    func finish() { pipes.forEach { $0.finish() } }
    func fail(_ e: Error) { pipes.forEach { $0.fail(e) } }
}

/// 병렬 중계용 연결 쌍들: 보내는 쪽 [대표 + 보조], 받는 쪽 [대표 + 보조]. 전송 항목 하나 동안 쓰고 닫는다.
final class RelayPool: @unchecked Sendable {
    private(set) var src: [SFTPClient]
    private(set) var dst: [SFTPClient]
    private let streams: Int
    private(set) var prepared = false
    private var extra: [SFTPClient] = []

    init(source: SFTPClient, dest: SFTPClient, streams: Int) {
        src = [source]
        dst = [dest]
        self.streams = streams
    }

    /// 쓸 수 있는 쌍의 수
    var count: Int { min(src.count, dst.count) }

    /// 보조 연결을 양쪽에 동시에 연다 (한 번만). 일부가 실패하면 열린 만큼만 쓴다. 쌍의 수를 돌려준다.
    func prepare() -> Int {
        if prepared { return count }
        prepared = true
        let n = streams - 1
        guard n > 0 else { return 1 }
        let candidates = (0..<n).map { i in SFTPClient(config: src[0].config, interaction: src[0].interaction, label: "relay-src\(i)") }
            + (0..<n).map { i in SFTPClient(config: dst[0].config, interaction: dst[0].interaction, label: "relay-dst\(i)") }
        let ok = UnsafeMutableBufferPointer<Bool>.allocate(capacity: candidates.count)
        ok.initialize(repeating: false)
        defer { ok.deallocate() }
        DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
            ok[i] = (try? candidates[i].runSync { _ in true }) ?? false
        }
        let s = (0..<n).filter { ok[$0] }.map { candidates[$0] }
        let d = (n..<(2 * n)).filter { ok[$0] }.map { candidates[$0] }
        let pairs = min(s.count, d.count)
        src += s.prefix(pairs)
        dst += d.prefix(pairs)
        extra = candidates
        candidates.indices.filter { !ok[$0] }.forEach { candidates[$0].disconnect() }
        (s.dropFirst(pairs) + d.dropFirst(pairs)).forEach { $0.disconnect() }
        return count
    }

    func close() {
        extra.forEach { $0.disconnect() }
        extra = []
        src = Array(src.prefix(1))
        dst = Array(dst.prefix(1))
    }
}

// MARK: - 연결별 읽기·쓰기 (각 SFTPClient 의 직렬 큐 안에서 호출)

extension SFTPClient {
    /// 원격 파일 내용을 조각으로 pipe 에 넣는다
    func relayRead(_ remote: String, size: UInt64, useSCP: Bool, into pipe: ChunkSink) throws {
        let bufSize = Self.fastBufferSize
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: bufSize)
        defer { buf.deallocate() }
        if useSCP {
            guard let ssh, let session = ssh.session else { throw SSHError.closed }
            var st = libssh2_struct_stat()
            guard let ch = libssh2_scp_recv2(session, remote, &st) else {
                if isSocketError { throw SSHError.closed }
                throw SSHError.channel("scp 로 읽을 수 없습니다 — \(remote): \(ssh.lastError)")
            }
            defer { libssh2_channel_free(ch) }
            let total = UInt64(st.st_size)
            guard total == size else { throw SSHError.channel("보내는 동안 원본 크기가 바뀌었습니다 — \(remote)") }
            var got: UInt64 = 0
            while got < total {
                let n = libssh2_channel_read_ex(ch, 0, buf, Int(min(UInt64(bufSize), total - got)))
                if n < 0 { throw SSHError.channel("scp 받기 실패 — \(remote): \(ssh.lastError)") }
                if n == 0 {
                    if libssh2_channel_eof(ch) != 0 { throw SSHError.channel("scp 연결이 중간에 끊겼습니다 — \(remote)") }
                    continue
                }
                try pipe.put(Data(bytes: buf, count: n))
                got += UInt64(n)
            }
            return
        }
        guard let sftp else { throw SSHError.closed }
        guard let handle = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(handle) }
        while true {
            let n = libssh2_sftp_read(handle, buf, bufSize)
            if n == 0 { break }
            if n < 0 { throw error("읽기 실패", remote) }
            try pipe.put(Data(bytes: buf, count: n))
        }
    }

    /// pipe 의 조각을 원격 파일(part)에 쓴다. scp 는 크기를 미리 알려야 하므로 받은 양이 다르면 실패로 본다.
    func relayWrite(to remote: String, size: UInt64, mode: Int, mtime: UInt, useSCP: Bool,
                    from pipe: ChunkPipe, progress: (Int) -> Void) throws {
        if useSCP {
            guard let ssh, let session = ssh.session else { throw SSHError.closed }
            let t = time_t(mtime)
            guard let ch = libssh2_scp_send64(session, remote, Int32(mode & 0o777), Int64(size), t, t) else {
                if isSocketError { throw SSHError.closed }
                throw SSHError.channel("scp 로 쓸 수 없습니다 — \(remote): \(ssh.lastError)")
            }
            defer { libssh2_channel_free(ch) }
            var sent: UInt64 = 0
            while let chunk = try pipe.take() {
                guard sent + UInt64(chunk.count) <= size else { throw SSHError.channel("보내는 동안 원본 크기가 바뀌었습니다") }
                try chunk.withUnsafeBytes { raw in
                    let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                    var off = 0
                    while off < raw.count {
                        let w = libssh2_channel_write_ex(ch, 0, base + off, raw.count - off)
                        guard w >= 0 else { throw SSHError.channel("scp 보내기 실패 — \(remote): \(ssh.lastError)") }
                        off += w
                        progress(w)
                    }
                }
                sent += UInt64(chunk.count)
            }
            guard sent == size else { throw SSHError.channel("원본을 끝까지 읽지 못했습니다 (\(sent)/\(size) 바이트)") }
            var zero: CChar = 0
            _ = libssh2_channel_write_ex(ch, 0, &zero, 1)
            libssh2_channel_send_eof(ch)
            libssh2_channel_wait_eof(ch)
            libssh2_channel_wait_closed(ch)
            let code = libssh2_channel_get_exit_status(ch)
            if code != 0 { throw SSHError.channel("scp 가 오류로 끝났습니다 (종료 코드 \(code)) — \(remote)") }
            return
        }
        guard let sftp else { throw SSHError.closed }
        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
        guard let handle = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), flags, mode & 0o777 | 0o600, LIBSSH2_SFTP_OPENFILE) else {
            throw error("원격 파일 만들기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(handle) }
        while let chunk = try pipe.take() {
            try chunk.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                var off = 0
                while off < raw.count {
                    let n = libssh2_sftp_write(handle, base + off, raw.count - off)
                    if n < 0 { throw error("쓰기 실패", remote) }
                    off += n
                    progress(n)
                }
            }
        }
    }

    /// 원격 파일의 [offset, offset+length) 를 pipe 로 (병렬 중계의 한 구간)
    func relayReadRange(_ remote: String, offset: UInt64, length: UInt64, into pipe: ChunkSink, cancelled: () -> Bool) throws {
        guard let sftp else { throw SSHError.closed }
        guard let h = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(h) }
        libssh2_sftp_seek64(h, offset)
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Self.fastBufferSize)
        defer { buf.deallocate() }
        var done: UInt64 = 0
        while done < length {
            if cancelled() { throw SSHError.cancelled }
            let want = Int(min(UInt64(Self.fastBufferSize), length - done))
            let n = libssh2_sftp_read(h, buf, want)
            if n < 0 { throw error("읽기 실패", remote) }
            if n == 0 { throw SSHError.sftp("파일이 예상보다 짧습니다 (전송 중 바뀌었을 수 있음) — \(remote)") }
            try pipe.put(Data(bytes: buf, count: n))
            done += UInt64(n)
        }
    }

    /// pipe 의 조각을 원격 파일의 offset 부터 쓴다 (파일은 미리 만들어 둔다)
    func relayWriteRange(_ remote: String, offset: UInt64, from pipe: ChunkPipe, progress: (Int) -> Void) throws {
        guard let sftp else { throw SSHError.closed }
        guard let h = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_WRITE), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("원격 파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(h) }
        libssh2_sftp_seek64(h, offset)
        while let chunk = try pipe.take() {
            try chunk.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                var off = 0
                while off < raw.count {
                    let n = libssh2_sftp_write(h, base + off, raw.count - off)
                    if n < 0 { throw error("쓰기 실패", remote) }
                    off += n
                    progress(n)
                }
            }
        }
    }

    /// 서버에서 sha256 을 계산할 수 없을 때: Mac 이 SFTP 로 읽어 계산한다 (경로 기준 "./상대경로", 파일 하나면 ".")
    func hashesOverSFTP(_ path: String, cancelled: () -> Bool) throws -> [String: String] {
        var out: [String: String] = [:]
        func visit(_ p: String, _ rel: String) throws {
            if cancelled() { throw SSHError.cancelled }
            let a = try stat(p, follow: false)
            if (a.permissions & UInt(LIBSSH2_SFTP_S_IFMT)) == UInt(LIBSSH2_SFTP_S_IFLNK) { return }
            if SFTPClient.isDir(a) {
                for f in try list(p) { try visit(f.path, rel + "/" + f.name) }
            } else {
                out[rel] = try sha256(p, cancelled: cancelled)
            }
        }
        let top = try stat(path)
        if SFTPClient.isDir(top) {
            for f in try list(path) { try visit(f.path, "./" + f.name) }
        } else {
            out["."] = try sha256(path, cancelled: cancelled)
        }
        return out
    }

    func sha256(_ remote: String, cancelled: () -> Bool) throws -> String {
        guard let sftp else { throw SSHError.closed }
        guard let h = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(h) }
        var hasher = SHA256()
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Self.fastBufferSize)
        defer { buf.deallocate() }
        while true {
            if cancelled() { throw SSHError.cancelled }
            let n = libssh2_sftp_read(h, buf, Self.fastBufferSize)
            if n == 0 { break }
            if n < 0 { throw error("읽기 실패", remote) }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 다 쓴 part 파일을 제 이름으로 바꾸고, 원본의 권한과 수정 시각을 입힌다
    func finishRelay(part: String, final: String, mode: Int, mtime: UInt) throws {
        guard let sftp else { throw SSHError.closed }
        // OpenSSH 의 SFTP 는 이미 있는 이름으로 바꾸기를 거절하므로 덮어쓸 파일은 먼저 지운다
        if lexists(final) {
            if SFTPClient.isDir(try stat(final, follow: false)) {
                throw SSHError.sftp("같은 이름의 폴더가 있어 덮어쓸 수 없습니다 — \(final)")
            }
            guard libssh2_sftp_unlink_ex(sftp, final, UInt32(final.utf8.count)) == 0 else { throw error("덮어쓰기 실패", final) }
        }
        try rename(part, to: final)
        var attrs = LIBSSH2_SFTP_ATTRIBUTES()
        attrs.flags = UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS | LIBSSH2_SFTP_ATTR_ACMODTIME)
        attrs.permissions = UInt(mode & 0o7777)
        attrs.atime = mtime
        attrs.mtime = mtime
        // 권한·시각은 못 바꿔도(다른 소유자 등) 전송 자체는 성공으로 본다
        _ = libssh2_sftp_stat_ex(sftp, final, UInt32(final.utf8.count), LIBSSH2_SFTP_SETSTAT, &attrs)
    }

    /// 링크 자체도 있는 것으로 본다 (끊어진 링크 포함)
    func lexists(_ path: String) -> Bool {
        (try? stat(path, follow: false)) != nil
    }

    func removeFile(_ path: String) throws {
        guard let sftp else { throw SSHError.closed }
        guard libssh2_sftp_unlink_ex(sftp, path, UInt32(path.utf8.count)) == 0 else { throw error("삭제 실패", path) }
    }

    /// 실패·취소 뒤 정리용: 파일이든 폴더든 지우고, 없으면 조용히 넘어간다
    func removeTreeQuietly(_ path: String) {
        guard lexists(path) else { return }
        try? remove(path)
    }

    func readlink(_ path: String) throws -> String {
        guard let sftp else { throw SSHError.closed }
        var buf = [CChar](repeating: 0, count: 4096)
        let n = libssh2_sftp_symlink_ex(sftp, path, UInt32(path.utf8.count), &buf, UInt32(buf.count), LIBSSH2_SFTP_READLINK)
        guard n >= 0 else { throw error("링크 읽기 실패", path) }
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// link 자리에 target 을 가리키는 심볼릭 링크를 만든다. 그 자리에 파일·링크가 있으면 바꾼다.
    func placeSymlink(_ link: String, pointingTo target: String) throws {
        guard let sftp else { throw SSHError.closed }
        if let old = try? stat(link, follow: false) {
            if SFTPClient.isDir(old) { throw SSHError.sftp("같은 이름의 폴더가 있어 링크를 만들 수 없습니다 — \(link)") }
            try removeFile(link)
        }
        // OpenSSH 는 SYMLINK 요청의 두 값을 (가리킬 곳, 링크 경로) 순서로 읽는다 (규격 초안과 반대)
        var linkPath = Array(link.utf8CString)
        let r = libssh2_sftp_symlink_ex(sftp, target, UInt32(target.utf8.count), &linkPath, UInt32(link.utf8.count), LIBSSH2_SFTP_SYMLINK)
        guard r == 0 else { throw error("링크 만들기 실패", link) }
    }

    // MARK: 서버 명령

    struct ExecResult {
        var status: Int32
        var stderr: String
        var stdout = Data()
        var message: String { stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "종료 코드 \(status)" : stderr.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    /// 서버가 명령 실행을 받지 않음 (sftp 전용 계정 등)
    struct ExecUnavailable: Error {}

    /// 서버에서 명령을 실행하고 끝날 때까지 기다린다. 취소되면 입력을 닫는다
    /// (명령 쪽이 입력 끝을 보고 멈추도록 짜 둔다 — RelayEngine.watched).
    func exec(_ command: String, cancelled: () -> Bool, captureOutput: Bool = false) throws -> ExecResult {
        guard let ssh, let session = ssh.session else { throw SSHError.closed }
        guard let ch = libssh2_channel_open_ex(session, "session", 7, 2 * 1024 * 1024, 32768, nil, 0) else {
            if isSocketError { throw SSHError.closed }
            throw ExecUnavailable()
        }
        defer { libssh2_channel_free(ch) }
        guard libssh2_channel_process_startup(ch, "exec", 4, command, UInt32(command.utf8.count)) == 0 else {
            throw ExecUnavailable()
        }
        libssh2_session_set_blocking(session, 0)
        var err = Data()
        var stdout = Data()
        var out = [CChar](repeating: 0, count: 32768)
        var stopped: Date?
        do {
            defer { libssh2_session_set_blocking(session, 1) }
            while libssh2_channel_eof(ch) == 0 {
                var moved = false
                let n = libssh2_channel_read_ex(ch, 0, &out, out.count)
                if n > 0 {
                    moved = true
                    if captureOutput && stdout.count < 256 * 1024 * 1024 {
                        stdout.append(contentsOf: out.prefix(n).map { UInt8(bitPattern: $0) })
                    }
                } else if n < 0 && n != LIBSSH2_ERROR_EAGAIN { throw SSHError.closed }
                let e = libssh2_channel_read_ex(ch, Int32(SSH_EXTENDED_DATA_STDERR), &out, out.count)
                if e > 0 {
                    moved = true
                    if err.count < 8192 { err.append(contentsOf: out.prefix(e).map { UInt8(bitPattern: $0) }) }
                } else if e < 0 && e != LIBSSH2_ERROR_EAGAIN { throw SSHError.closed }
                if stopped == nil && cancelled() {
                    while libssh2_channel_send_eof(ch) == LIBSSH2_ERROR_EAGAIN { ssh.waitSocket(timeoutMs: 200) }
                    stopped = Date()
                }
                // 취소했는데 명령이 끝나지 않으면 더 기다리지 않는다
                if let t = stopped, Date().timeIntervalSince(t) > 10 { break }
                if !moved { ssh.waitSocket(timeoutMs: 200) }
            }
        }
        libssh2_channel_close(ch)
        libssh2_channel_wait_closed(ch)
        return ExecResult(status: libssh2_channel_get_exit_status(ch), stderr: String(decoding: err, as: UTF8.self), stdout: stdout)
    }

    /// 실패·취소 뒤 정리용. 없는 파일이면 조용히 넘어간다.
    func removeQuietly(_ path: String) throws {
        guard let sftp, exists(path) else { return }
        _ = libssh2_sftp_unlink_ex(sftp, path, UInt32(path.utf8.count))
    }
}
