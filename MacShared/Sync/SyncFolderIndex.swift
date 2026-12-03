import CryptoKit
import Darwin
import Foundation

/// 폴더 하나의 이 기기 파일 목록 · 다른 기기 목록 · 디스크 훑기 · 디스크에 쓰기.
/// SyncEngine 안에서만(한 번에 하나씩) 쓴다.
final class SyncFolderIndex {
    /// 폴더 맨 위의 표시 파일. 이게 없으면 폴더를 멈춘다(디스크가 안 붙어 비어 보일 때 "다 지워짐" 을 퍼뜨리지 않게, Syncthing .stfolder)
    static let markerName = ".inasfolder"
    /// 받는 중인 임시 파일 접두어 (Syncthing .syncthing.이름.tmp)
    static let tempPrefix = ".inas-tmp."

    struct LocalMeta: Codable, Equatable {
        var inode: UInt64
        /// 디스크의 실제 이름 (NFC/NFD 가 다를 수 있음)
        var diskName: String
    }

    private struct Saved: Codable {
        var files: [String: SyncFile]
        var meta: [String: LocalMeta]
        var sequence: Int64
        /// 이 목록 다음에 이어 쓰는 기록 파일 번호 (옛 목록 파일엔 없음)
        var gen: Int?
    }

    /// 덧붙여 쓰는 기록 한 줄: 한 이름의 지금 상태
    private struct JournalEntry: Codable {
        var n: String
        var f: SyncFile?
        var m: LocalMeta?
        var s: Int64
    }

    private(set) var config: SyncFolderConfig
    let me: ShortID
    private let stateURL: URL
    private(set) var ignore: SyncIgnore
    /// 나중에 받을 파일 규칙 (예외 목록 문법)
    private(set) var later: SyncIgnore

    /// 이 기기 목록 (NFC 이름 → 항목). 바꾸기는 setFile · setMeta 로만 (바뀐 이름을 알아야 그 이름만 다시 계산 · 저장)
    private(set) var files: [String: SyncFile] = [:]
    private(set) var meta: [String: LocalMeta] = [:]
    private(set) var sequence: Int64 = 0
    /// 다른 기기 목록 (기기 아이디 → 이름 → 항목). 연결될 때 통째로 다시 받는다. 바꾸기는 applyIndex 로만
    private(set) var remote: [String: [String: SyncFile]] = [:]
    /// 마지막 오류 (폴더가 멈춘 이유)
    private(set) var stopReason: String?

    var root: URL { URL(fileURLWithPath: config.path, isDirectory: true) }

    static func stateURL(stateDir: URL, folderID: String) -> URL {
        stateDir.appendingPathComponent("folder-\(folderID).plist")
    }

    init(config: SyncFolderConfig, me: ShortID, stateDir: URL) {
        self.config = config
        self.me = me
        self.ignore = SyncIgnore(config.ignores)
        self.later = SyncIgnore(config.later)
        stateURL = Self.stateURL(stateDir: stateDir, folderID: config.id)
        load()
    }

    func update(config c: SyncFolderConfig) {
        if c.ignores != config.ignores { ignore = SyncIgnore(c.ignores); ignoredCache = [:]; allDirty = true }
        if c.later != config.later { later = SyncIgnore(c.later); laterCache = [:] }
        config = c
    }

    // MARK: 저장 (목록 파일 + 덧붙이는 기록)
    //
    // 큰 폴더(7만여 개)는 목록 전체를 쓰는 데 1초가 걸려, 디스크 변경 · 받기마다 저장하면 엔진이 그만큼 묶였다 (2026-11-29).
    // 그래서 바뀐 이름만 기록 파일(folder-<id>.journal-<번호>) 끝에 한 줄씩 덧붙이고, 기록이 목록의 1/4 을 넘으면
    // 목록 전체를 새로 쓰고(번호 +1) 기록을 비운다. 읽을 때는 목록 → 같은 번호의 기록 순서로 (번호가 다른 기록은 버림:
    // 목록을 새로 쓴 뒤 옛 기록을 지우기 전에 꺼졌을 때 옛 상태로 되돌리지 않게)

    /// 폴더를 지웠으면 true: 그 뒤 늦게 끝난 일이 목록 파일을 다시 만들지 않게
    var discard = false
    private var gen = 0
    private var journalCount = 0
    /// 마지막 저장 뒤 바뀐 이름
    private var unsaved = Set<String>()

    /// 기록이 이만큼(또는 목록의 1/4)을 넘으면 목록을 새로 쓴다
    nonisolated(unsafe) static var journalMin = 2000

    private func journalURL(_ g: Int) -> URL {
        stateURL.deletingPathExtension().appendingPathExtension("journal-\(g)")
    }

    /// 폴더의 목록 · 기록 파일을 다 지운다 (폴더가 iCloud 에서 지워졌을 때)
    static func removeState(stateDir: URL, folderID: String) {
        let fm = FileManager.default
        let prefix = "folder-\(folderID)."
        for n in (try? fm.contentsOfDirectory(atPath: stateDir.path)) ?? [] where n.hasPrefix(prefix) {
            try? fm.removeItem(at: stateDir.appendingPathComponent(n))
        }
    }

    private func load() {
        if let data = try? Data(contentsOf: stateURL), let s = try? PropertyListDecoder().decode(Saved.self, from: data) {
            files = s.files
            meta = s.meta
            sequence = s.sequence
            gen = s.gen ?? 0
        }
        if let data = try? Data(contentsOf: journalURL(gen)) {
            let d = JSONDecoder()
            // 마지막 줄이 쓰다 만 것이면 버린다
            for line in data.split(separator: UInt8(ascii: "\n")) {
                guard let e = try? d.decode(JournalEntry.self, from: line) else { continue }
                if let f = e.f { files[e.n] = f }
                meta[e.n] = e.m
                sequence = max(sequence, e.s)
                journalCount += 1
            }
        }
        removeOtherJournals()
        rebuildDerived()
    }

    private func removeOtherJournals() {
        let dir = stateURL.deletingLastPathComponent()
        let prefix = stateURL.deletingPathExtension().lastPathComponent + ".journal-"
        let keep = journalURL(gen).lastPathComponent
        for n in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where n.hasPrefix(prefix) && n != keep {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
        }
    }

    func save() {
        guard !discard, !unsaved.isEmpty else { return }
        if journalCount + unsaved.count > max(Self.journalMin, files.count / 4) || !appendJournal() {
            saveAll()
        }
    }

    /// 목록 전체를 새로 쓴다 (기록은 비움)
    func saveAll() {
        guard !discard else { return }
        let next = gen + 1
        guard let data = try? PropertyListEncoder().encode(Saved(files: files, meta: meta, sequence: sequence, gen: next)) else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: stateURL, options: .atomic)) != nil else { return }
        gen = next
        journalCount = 0
        unsaved = []
        removeOtherJournals()
    }

    private func appendJournal() -> Bool {
        let e = JSONEncoder()
        var out = Data()
        for n in unsaved {
            guard let line = try? e.encode(JournalEntry(n: n, f: files[n], m: meta[n], s: sequence)) else { return false }
            out.append(line)
            out.append(UInt8(ascii: "\n"))
        }
        let u = journalURL(gen)
        let fm = FileManager.default
        if !fm.fileExists(atPath: u.path) {
            try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: u.path, contents: nil) else { return false }
        }
        guard let h = try? FileHandle(forWritingTo: u) else { return false }
        defer { try? h.close() }
        guard (try? h.seekToEnd()) != nil, (try? h.write(contentsOf: out)) != nil else { return false }
        journalCount += unsaved.count
        unsaved = []
        return true
    }

    // MARK: 바꾸기 (여기로만)

    private func setFile(_ f: SyncFile) {
        let old = files.updateValue(f, forKey: f.name)
        account(old: old, new: f)
        if old == nil { link(f.name) }
        dirty.insert(f.name)
        unsaved.insert(f.name)
    }

    private func setMeta(_ name: String, _ m: LocalMeta?) {
        guard meta[name] != m else { return }
        meta[name] = m
        unsaved.insert(name)
    }

    /// 다른 기기가 알려 온 목록 (reset = 처음부터 다시)
    func applyIndex(from dev: String, files list: [SyncFile], reset: Bool) {
        if reset || remote[dev] == nil {
            remote[dev] = [:]
            remoteTotals[dev] = Totals()
            allDirty = true
        }
        for x in list {
            let old = remote[dev]?.updateValue(x, forKey: x.name)
            if let old, !old.deleted, old.kind != .directory { remoteTotals[dev]?.remove(old) }
            if !x.deleted, x.kind != .directory { remoteTotals[dev]?.add(x) }
            dirty.insert(x.name)
        }
    }

    // MARK: 증분 계산 (바뀐 이름만)
    //
    // 받을 것 · 저쪽이 받을 것 · 파일 수를 바퀴마다 폴더 전체로 다시 셌더니, 빌드처럼 수천 개가 몇 초 간격으로 바뀌는 동안
    // 바퀴마다 1–2초씩 계속 돌았다 (2026-11-29). Syncthing 처럼 결과를 들고 있다가 바뀐 이름만 다시 본다.
    // 전체를 다시 세는 것은 처음 읽을 때 · 예외 규칙이 바뀔 때 · 다른 기기 목록을 처음부터 받을 때뿐

    struct Totals: Equatable {
        var count = 0
        var bytes: Int64 = 0
        mutating func add(_ f: SyncFile) { count += 1; bytes += f.dataSize }
        mutating func remove(_ f: SyncFile) { count -= 1; bytes -= f.dataSize }
    }

    /// 이 기기 파일 수(폴더 빼고) · 크기(살아 있는 것 전부)
    private(set) var localFileCount = 0
    private(set) var localBytes: Int64 = 0
    /// 살아 있는 충돌 사본 이름
    private(set) var conflictNames = Set<String>()
    /// 다른 기기 목록의 파일 수 · 크기 (지움 · 폴더 빼고)
    private(set) var remoteTotals: [String: Totals] = [:]
    /// 블록 해시 → 그 블록을 가진 내 파일 (같은 내용은 저쪽에 안 묻고 복사)
    private var blockOwner: [Data: (name: String, offset: Int64)] = [:]
    /// 폴더 → 바로 아래 이름 (위 폴더가 목록에 없어도 이어 둔다). 일부만 훑을 때 지워진 것을 그 아래에서만 찾으려고
    private var children: [String: Set<String>] = ["": []]

    /// 받을 것: 이름 → (전역 항목, 가진 기기)
    private var need: [String: (file: SyncFile, from: String)] = [:]
    /// 기기마다 저쪽이 받아야 할 이름 / 그중 이 Mac 이 최신을 가진 파일 (= 이 Mac 이 보낼 것)
    private var theirNeed: [String: Set<String>] = [:]
    private var sendable: [String: Set<String>] = [:]
    private var dirty = Set<String>()
    private var allDirty = true

    private func account(old: SyncFile?, new: SyncFile) {
        if let old, !old.deleted {
            if old.kind != .directory { localFileCount -= 1 }
            localBytes -= old.dataSize
            if old.kind == .file { for b in old.blocks where blockOwner[b.hash]?.name == old.name { blockOwner[b.hash] = nil } }
        }
        if !new.deleted {
            if new.kind != .directory { localFileCount += 1 }
            localBytes += new.dataSize
            if new.kind == .file { for b in new.blocks where !b.isZero { blockOwner[b.hash] = (new.name, b.offset) } }
        }
        if !new.deleted, new.kind == .file, Self.isConflict(new.name) {
            conflictNames.insert(new.name)
        } else {
            conflictNames.remove(new.name)
        }
    }

    private static func parent(_ name: String) -> String {
        name.lastIndex(of: "/").map { String(name[..<$0]) } ?? ""
    }

    private func link(_ name: String) {
        var n = name
        while !n.isEmpty {
            let p = Self.parent(n)
            if children[p, default: []].insert(n).inserted == false { return }
            n = p
        }
    }

    /// 이 이름과 그 아래 이름들 (목록에 있던 적 있는 것)
    private func subtree(_ name: String, into out: inout Set<String>) {
        guard out.insert(name).inserted else { return }
        for c in children[name] ?? [] { subtree(c, into: &out) }
    }

    private func rebuildDerived() {
        localFileCount = 0
        localBytes = 0
        conflictNames = []
        blockOwner = [:]
        children = ["": []]
        for f in files.values {
            account(old: nil, new: f)
            link(f.name)
        }
        allDirty = true
    }

    private func refresh() {
        if allDirty {
            allDirty = false
            dirty = []
            need = [:]
            theirNeed = [:]
            sendable = [:]
            var names = Set(files.keys)
            for list in remote.values { names.formUnion(list.keys) }
            for n in names { recompute(n) }
        }
        while let n = dirty.popFirst() { recompute(n) }
    }

    private func recompute(_ name: String) {
        need[name] = nil
        // remote 의 기기들로 돈다 (theirNeed 를 돌며 고치면 바꿀 때마다 사전 전체가 복사된다)
        for d in remote.keys {
            theirNeed[d]?.remove(name)
            sendable[d]?.remove(name)
        }
        guard let g = global(name) else { return }
        // 예외 규칙(정규식)은 할 일이 있는 이름에만 본다: 처음 셀 때 모든 이름에 돌리면 7만여 개에 4초 걸렸다
        var ignored: Bool?
        func skip() -> Bool {
            if ignored == nil { ignored = isIgnored(name) }
            return ignored!
        }
        // 내가 받을 것: 전역 버전이 다른 기기 것이고 내 것과 버전이 다를 때 (지움인데 나도 없으면 목록만 맞춘다)
        if let from = g.from {
            let local = files[name]
            if local?.version != g.file.version, !skip() {
                if g.file.deleted && (local == nil || local!.deleted) {
                    adoptWithoutDisk(g.file)  // 이름이 다시 dirty 가 되어 한 번 더 본다
                    return
                }
                need[name] = (g.file, from)
            }
        }
        // 저쪽이 받을 것: 전역 버전과 저쪽 버전이 다를 때 (지움인데 저쪽에 없으면 빼고)
        let mineIsGlobal = g.file.kind == .file && !g.file.deleted && files[name]?.version == g.file.version
        for (d, list) in remote {
            let t = list[name]
            if let t, t.version == g.file.version { continue }
            if g.file.deleted && (t == nil || t!.deleted) { continue }
            if skip() { return }
            theirNeed[d, default: []].insert(name)
            if mineIsGlobal { sendable[d, default: []].insert(name) }
        }
    }

    /// 받을 것 (줄 세우지 않음)
    func pendingNeeds() -> [(file: SyncFile, from: String)] {
        refresh()
        return Array(need.values)
    }

    /// 저쪽이 받아야 할 수. 목록을 아직 안 보낸 기기면 내 것 전부가 받을 것
    func theirNeedCount(_ dev: String) -> Int {
        if remote[dev] == nil { applyIndex(from: dev, files: [], reset: true) }
        refresh()
        return theirNeed[dev]?.count ?? 0
    }

    /// 이 Mac 이 저쪽에 보낼 것 (내가 전역 최신을 가진 파일)
    func sendableFiles(_ dev: String) -> [SyncFile] {
        refresh()
        return (sendable[dev] ?? []).compactMap { files[$0] }
    }

    /// 같은 블록을 가진 내 파일
    func localBlock(_ hash: Data) -> (name: String, offset: Int64)? { blockOwner[hash] }

    /// 시험용: 증분 결과가 처음부터 다시 센 것과 같은지 (다르면 무엇이 다른지)
    func verifyIncremental() -> String? {
        refresh()
        let n0 = need, t0 = theirNeed, s0 = sendable, c0 = (localFileCount, localBytes, conflictNames, remoteTotals)
        let b0 = blockOwner
        rebuildDerived()
        var rt: [String: Totals] = [:]
        for (d, list) in remote {
            var t = Totals()
            for x in list.values where !x.deleted && x.kind != .directory { t.add(x) }
            rt[d] = t
        }
        remoteTotals = rt
        refresh()
        var diff: [String] = []
        if Set(n0.keys) != Set(need.keys) { diff.append("받을 것 \(n0.count) ≠ \(need.count)") }
        func clean(_ x: [String: Set<String>]) -> [String: Set<String>] { x.filter { !$0.value.isEmpty } }
        if clean(t0) != clean(theirNeed) { diff.append("저쪽 받을 것 \(t0.mapValues(\.count)) ≠ \(theirNeed.mapValues(\.count))") }
        if clean(s0) != clean(sendable) { diff.append("보낼 것 \(s0.mapValues(\.count)) ≠ \(sendable.mapValues(\.count))") }
        if c0.0 != localFileCount || c0.1 != localBytes { diff.append("파일 수 \(c0.0)/\(c0.1) ≠ \(localFileCount)/\(localBytes)") }
        if c0.2 != conflictNames { diff.append("충돌 사본 \(c0.2.count) ≠ \(conflictNames.count)") }
        if c0.3 != remoteTotals { diff.append("저쪽 합계 \(c0.3) ≠ \(remoteTotals)") }
        // 블록 찾기표는 같은 블록을 가진 파일이 여럿이면 하나를 잃을 수 있다(복사 기회만 줄어듦) → 가리키는 곳이 맞는지만
        let wrong = b0.filter { h, o in !(files[o.name].map { !$0.deleted && $0.blocks.contains { $0.hash == h && $0.offset == o.offset } } ?? false) }
        if !wrong.isEmpty { diff.append("틀린 블록 \(wrong.count)") }
        return diff.isEmpty ? nil : diff.joined(separator: ", ")
    }

    // MARK: 폴더 확인

    /// 폴더가 있고 표시 파일이 있는지. 처음(목록이 비었을 때)이면 표시 파일을 만든다
    func checkFolder() -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            stopReason = "폴더가 없습니다: \(config.path)"
            return false
        }
        let marker = root.appendingPathComponent(Self.markerName)
        if !FileManager.default.fileExists(atPath: marker.path) {
            if files.isEmpty {
                FileManager.default.createFile(atPath: marker.path, contents: Data(Self.markerText.utf8))
            } else {
                stopReason = "폴더 표시 파일(\(Self.markerName))이 없어 멈췄습니다. 디스크가 빠졌거나 폴더가 바뀌었을 수 있습니다."
                return false
            }
        }
        stopReason = nil
        return true
    }

    static let markerText = "iNAS 동기화 폴더 표시 — 지우지 마세요\n"

    /// 폴더를 지울 때 표시 파일을 치운다. 우리가 만든 것(내용이 같음)만 지운다. 지웠으면 true
    @discardableResult
    static func removeMarker(in folderPath: String) -> Bool {
        let u = URL(fileURLWithPath: folderPath).appendingPathComponent(markerName)
        guard let d = FileManager.default.contents(atPath: u.path), String(decoding: d, as: UTF8.self).hasPrefix("iNAS 동기화 폴더 표시") else {
            return false
        }
        return (try? FileManager.default.removeItem(at: u)) != nil
    }

    static func isInternal(_ name: String) -> Bool {
        let base = name.split(separator: "/").last.map(String.init) ?? name
        return name == markerName || base.hasPrefix(tempPrefix)
    }

    /// 규칙 판정 결과 (이름 → 맞음). 상태를 셀 때마다 폴더의 모든 이름에 정규식을 다시 돌리면,
    /// 큰 폴더(수십만 개)에서 다른 Mac 이 1초마다 받은 것을 알려 올 때 엔진이 그 계산에 묶여
    /// 새 변경을 늦게 알아채고 늦게 알렸다 (2026-11-29, 3.1.1). 규칙이 바뀌면 비운다
    private var ignoredCache: [String: Bool] = [:]
    private var laterCache: [String: Bool] = [:]

    func isIgnored(_ name: String) -> Bool {
        if let v = ignoredCache[name] { return v }
        let v = Self.isInternal(name) || ignore.isIgnored(name)
        ignoredCache[name] = v
        return v
    }

    /// 나중에 받을 파일인지 (이름이나 위 폴더가 나중 규칙에 맞음)
    func isLater(_ name: String) -> Bool {
        if later.isEmpty { return false }
        if let v = laterCache[name] { return v }
        let v = later.isIgnored(name)
        laterCache[name] = v
        return v
    }

    // MARK: 훑기

    private struct Stat {
        var kind: SyncFile.Kind
        var size: Int64
        var modified: Int64
        var permissions: UInt32
        var inode: UInt64
        var target: String?
    }

    private func stat(_ url: URL) -> Stat? {
        var st = Darwin.stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let mode = st.st_mode & S_IFMT
        let kind: SyncFile.Kind
        var target: String?
        switch mode {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file
        case S_IFLNK:
            kind = .symlink
            target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        default: return nil
        }
        let ns = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return Stat(kind: kind, size: kind == .file ? Int64(st.st_size) : 0, modified: ns,
                    permissions: UInt32(st.st_mode & 0o777), inode: UInt64(st.st_ino), target: target)
    }

    /// 목록과 디스크가 같은지 (크기 · 수정 시각 · inode · 권한)
    private func unchanged(_ name: String, _ s: Stat) -> Bool {
        guard let f = files[name], !f.deleted, f.kind == s.kind else { return false }
        switch s.kind {
        case .directory: return f.permissions == s.permissions
        case .symlink: return f.symlinkTarget == s.target
        case .file:
            return f.size == s.size && f.modified == s.modified && f.permissions == s.permissions && meta[name]?.inode == s.inode
        }
    }

    /// 폴더 경로 앞부분들: 받은 그대로 · 정리한 것 · 심볼릭 링크를 다 푼 것 (끝에 "/")
    /// resolvingSymlinksInPath · standardizingPath 는 /private/var 를 도로 /var 로 줄여서 실제 경로는 realpath 로
    static func pathPrefixes(_ path: String) -> [String] {
        let all = [path, (path as NSString).standardizingPath, realPath(path)]
        var out: [String] = []
        for p in all {
            let s = p.hasSuffix("/") ? p : p + "/"
            if !out.contains(s) { out.append(s) }
        }
        return out
    }

    /// 심볼릭 링크를 다 푼 실제 경로 (없으면 받은 그대로)
    static func realPath(_ path: String) -> String {
        realpath(path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? path
    }

    /// 마지막 훑기에서 새로 생긴(전에 없던) 이름 — 상세 창 "추가" / "고침" 구분용
    private(set) var lastScanNew = Set<String>()

    /// 디스크를 훑어 바뀐 항목을 목록에 넣고 돌려준다. subpaths 가 있으면 그 아래만(지움도 그 아래만).
    /// progress: 들어간 하위 폴더 · 확인한 개수 (200개마다)
    func scan(subpaths: [String]? = nil, progress: ((String, Int) -> Void)? = nil) -> [SyncFile] {
        guard checkFolder() else { return [] }
        var changed: [SyncFile] = []
        var seen = Set<String>()
        lastScanNew = []
        var checked = 0

        func visit(_ rel: String) -> Bool {  // true 면 그 아래로 내려간다 (폴더일 때만)
            let name = rel.precomposedStringWithCanonicalMapping
            if Self.isInternal(name) { return false }
            if ignore.matchSelf(name).ignored { return false }
            let url = root.appendingPathComponent(rel)
            guard let s = stat(url) else { return false }
            seen.insert(name)
            checked += 1
            if checked % 200 == 0, let progress {
                progress(s.kind == .directory ? name : (name as NSString).deletingLastPathComponent, checked)
            }
            let wasNew = files[name].map { $0.deleted } ?? true
            if !unchanged(name, s), let f = makeFile(name: name, diskName: rel, url: url, stat: s) {
                changed.append(f)
                if wasNew { lastScanNew.insert(name) }
            }
            return s.kind == .directory
        }

        let prefixes = Self.pathPrefixes(root.path)
        let realRoot = Self.realPath(root.path)
        func walk(_ rel: String) {
            // 폴더 자체가 심볼릭 링크면 열거자가 안으로 안 들어가서 실제 경로에서 시작한다
            let top = URL(fileURLWithPath: realRoot, isDirectory: true)
            let base = rel.isEmpty ? top : top.appendingPathComponent(rel)
            guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil, options: [],
                                                          errorHandler: { _, _ in true }) else { return }
            // 열거자는 심볼릭 링크를 푼 경로(/var → /private/var)를 돌려줄 수 있어 앞부분을 다 본다
            let rootPaths = prefixes
            for case let url as URL in e {
                let full = url.path
                guard let rootPath = rootPaths.first(where: { full.hasPrefix($0) }) else { continue }
                let r = String(full.dropFirst(rootPath.count))
                // skipDescendants 는 폴더에서만 부른다: 파일에서 부르면 그 폴더의 나머지 형제까지 건너뛴다
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
                    .map { $0.isDirectory == true && $0.isSymbolicLink != true } ?? false
                if !visit(r), isDir { e.skipDescendants() }
            }
        }

        let scopes = subpaths ?? [""]
        for scope in scopes {
            if scope.isEmpty {
                walk("")
            } else {
                // 위 폴더들도 목록에 있게 하고, 마지막이 폴더면 그 아래를 훑는다
                let parts = scope.split(separator: "/").map(String.init)
                for i in 1...parts.count {
                    let p = parts[0..<i].joined(separator: "/")
                    guard FileManager.default.fileExists(atPath: root.appendingPathComponent(p).path) else { break }
                    let descend = visit(p)
                    if i == parts.count {
                        if descend { walk(p) }
                    } else if !descend {
                        break
                    }
                }
            }
        }

        // 지워진 것: 목록에 있는데 안 보임 (예외가 된 것은 그대로 둔다)
        let now = Int64(Date().timeIntervalSince1970 * 1e9)
        // 훑은 범위: 경로를 한 번만 정규화해 두고, 이름마다 자기와 위 폴더들만 찾아본다.
        // (이름마다 경로 목록 전체를 정규화하며 비교하면, 변경 신호가 많은 바퀴에서 수십만 × 수천 번이 되어
        //  엔진이 몇 분씩 묶이고 그동안 다른 Mac 의 연결도 못 받았다 — 2026-11-29, 3.1.2)
        let scopeSet: Set<String>? = subpaths.flatMap { sub in
            sub.contains(where: \.isEmpty) ? nil : Set(sub.map { $0.precomposedStringWithCanonicalMapping })
        }
        func inScope(_ name: String) -> Bool {
            guard let scopeSet else { return true }
            var n = Substring(name)
            while true {
                if scopeSet.contains(String(n)) { return true }
                guard let slash = n.lastIndex(of: "/") else { return false }
                n = n[..<slash]
            }
        }
        // 일부만 훑었으면 그 아래 이름만 본다 (폴더 전체를 돌지 않게)
        var candidates: Set<String>?
        if let scopeSet {
            var c = Set<String>()
            for sc in scopeSet { subtree(sc, into: &c) }
            candidates = c
        }
        for name in candidates.map(Array.init) ?? Array(files.keys) {
            guard let f = files[name], !f.deleted, !seen.contains(name) else { continue }
            if !inScope(name) { continue }
            if isIgnored(name) { continue }
            sequence += 1
            var d = f
            d.deleted = true
            d.version = f.version.updated(me)
            d.modified = now
            d.size = 0
            d.blocks = []
            d.previousBlocksHash = f.blocksHash
            d.blocksHash = nil
            d.modifiedBy = me
            d.sequence = sequence
            d.symlinkTarget = nil
            setFile(d)
            setMeta(name, nil)
            changed.append(d)
        }
        if !changed.isEmpty { save() }
        return changed
    }

    private func makeFile(name: String, diskName: String, url: URL, stat s: Stat) -> SyncFile? {
        var blocks: [SyncBlock] = []
        var blocksHash: Data?
        if s.kind == .file {
            guard let b = Self.hashBlocks(url, size: s.size) else { return nil }
            // 읽는 동안 바뀌었으면 다음에
            guard let again = stat(url), again.size == s.size, again.modified == s.modified else { return nil }
            blocks = b
            blocksHash = SyncFile.hashOfBlocks(b)
        }
        let old = files[name]
        // 내용 · 종류 · 권한 · 수정 시각이 그대로면(inode 만 바뀜) 버전을 올리지 않고 기록만 맞춘다
        if let old, !old.deleted, old.kind == s.kind, old.permissions == s.permissions, old.symlinkTarget == s.target,
           s.kind != .file || (old.blocksHash == blocksHash && old.size == s.size && old.modified == s.modified) {
            setMeta(name, LocalMeta(inode: s.inode, diskName: diskName))
            return nil
        }
        sequence += 1
        let f = SyncFile(
            name: name, kind: s.kind, size: s.size, modified: s.modified, permissions: s.permissions, deleted: false,
            version: (old?.version ?? SyncVector()).updated(me), sequence: sequence, blocks: blocks, blocksHash: blocksHash,
            previousBlocksHash: old?.blocksHash, modifiedBy: me, symlinkTarget: s.target
        )
        setFile(f)
        setMeta(name, LocalMeta(inode: s.inode, diskName: diskName))
        return f
    }

    /// 블록마다 해시. 디스크의 빈칸(sparse) 구간은 읽지 않고 0 블록 해시를 넣는다
    /// (빈칸은 읽으면 0 이라 결과는 같고, 겉보기 수십 GB 인 파일도 실제 데이터만 읽는다)
    static func hashBlocks(_ url: URL, size: Int64) -> [SyncBlock]? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let bs = SyncFile.blockSize(for: size)
        let zero = SyncBlock.zeroHashes[Int32(bs)]
        var blocks: [SyncBlock] = []
        var buf = [UInt8](repeating: 0, count: bs)
        var offset: Int64 = 0
        /// offset 뒤 처음 데이터가 있는 자리 (그 앞은 빈칸). 모르면 -1
        var dataAt: Int64 = -1
        while true {
            if let zero, offset + Int64(bs) <= size {
                if dataAt < offset {
                    let d = lseek(fd, off_t(offset), SEEK_DATA)
                    // ENXIO: offset 뒤로 데이터가 없음 (끝까지 빈칸)
                    dataAt = d >= 0 ? Int64(d) : (errno == ENXIO ? size : offset)
                }
                if dataAt >= offset + Int64(bs) {
                    blocks.append(SyncBlock(offset: offset, size: Int32(bs), hash: zero))
                    offset += Int64(bs)
                    continue
                }
            }
            var n = 0
            while n < bs {
                let r = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + n, bs - n, off_t(offset) + off_t(n)) }
                if r < 0 { if errno == EINTR { continue }; return nil }
                if r == 0 { break }
                n += r
            }
            if n == 0 { break }
            let hash = buf.withUnsafeBytes { Data(SHA256.hash(data: UnsafeRawBufferPointer(rebasing: $0[0..<n]))) }
            blocks.append(SyncBlock(offset: offset, size: Int32(n), hash: hash))
            offset += Int64(n)
            if n < bs { break }
        }
        return blocks
    }

    // MARK: 전역 버전 · 받을 것

    /// 이 이름의 가장 좋은 버전과 그것을 가진 기기(nil = 나)
    func global(_ name: String) -> (file: SyncFile, from: String?)? {
        var best: (SyncFile, String?)? = files[name].map { ($0, nil) }
        for (dev, list) in remote {
            guard let f = list[name] else { continue }
            if let b = best {
                if f.isBetter(than: b.0) { best = (f, dev) }
            } else {
                best = (f, dev)
            }
        }
        return best
    }

    /// 받아야 할 것, 받을 순서로: 폴더 먼저(얕은 것부터), 그다음 파일, 지움(깊은 것부터) — Syncthing 순서.
    /// 나중에 받을 파일은 맨 끝 (폴더 만들기 · 지움은 네트워크 일이 없어 그대로 앞에서)
    func needed() -> [(file: SyncFile, from: String)] {
        refresh()
        let items = need.values.map { n -> (key: (Int, Int, String), item: (file: SyncFile, from: String)) in
            let f = n.file
            let rank = f.deleted ? 2 : (f.kind == .directory ? 0 : ((!later.isEmpty && isLater(f.name)) ? 3 : 1))
            let depth = f.name.utf8.reduce(1) { $0 + ($1 == UInt8(ascii: "/") ? 1 : 0) }
            return ((rank, rank == 2 ? -depth : depth, f.name), n)
        }
        return items.sorted { $0.key < $1.key }.map(\.item)
    }

    /// 디스크 일 없이 목록만 전역 버전으로 (지움끼리 등)
    private func adoptWithoutDisk(_ g: SyncFile) {
        guard files[g.name]?.version != g.version else { return }
        sequence += 1
        var f = g
        f.sequence = sequence
        setFile(f)
    }

    // MARK: 디스크에 쓰기 (받기)

    func url(of name: String) -> URL {
        root.appendingPathComponent(meta[name]?.diskName ?? name.decomposedStringWithCanonicalMapping)
    }

    /// 디스크가 목록과 다른가 (아직 안 훑은 내 쪽 변경). 다르면 받지 말고 다시 훑어야 한다 (Syncthing scanIfItemChanged)
    func diskDiffers(_ name: String) -> Bool {
        let u = url(of: name)
        let s = stat(u)
        guard let f = files[name], !f.deleted else { return s != nil }
        guard let s else { return true }
        return !unchanged(name, s)
    }

    /// 받은 것을 목록에 넣는다 (버전은 받은 그대로, 순번만 내 것)
    func record(_ g: SyncFile, diskName: String?) {
        sequence += 1
        var f = g
        f.sequence = sequence
        setFile(f)
        if g.deleted {
            setMeta(g.name, nil)
        } else if let diskName, let s = stat(root.appendingPathComponent(diskName)) {
            setMeta(g.name, LocalMeta(inode: s.inode, diskName: diskName))
        }
    }

    /// 충돌 사본 이름: 이름.sync-conflict-YYYYMMDD-HHMMSS-기기.확장자 (Syncthing conflictName)
    static func conflictName(_ name: String, by: ShortID) -> String {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let short = conflictTag(by)
        return base + ".sync-conflict-" + f.string(from: Date()) + "-" + short + (ext.isEmpty ? "" : "." + ext)
    }

    /// 충돌 사본 이름 끝의 기기 표시 (짧은 아이디 16진 앞 7자리)
    static func conflictTag(_ id: ShortID) -> String { String(String(format: "%016llX", id).prefix(7)) }

    /// 이름에서 기기 표시를 꺼낸다 ("a.sync-conflict-20261128-003404-F4A54E0.txt" → "F4A54E0")
    static func conflictTagOf(_ name: String) -> String? {
        let base = name.split(separator: "/").last.map(String.init) ?? name
        guard let r = base.range(of: #"\.sync-conflict-\d{8}-\d{6}-([0-9A-Za-z]+)"#, options: .regularExpression) else { return nil }
        return String(base[r].split(separator: "-").last ?? "")
    }

    static func isConflict(_ name: String) -> Bool {
        (name.split(separator: "/").last ?? "").contains(".sync-conflict-")
    }

    static let maxConflicts = 10

    /// 내 파일을 충돌 사본으로 옮긴다 (지우지 않는다). 충돌 사본에 또 충돌이면 사본을 더 만들지 않는다
    /// 돌려주는 값: 새로 생긴 사본의 디스크 상대 경로 (훑어서 목록에 넣을 것)
    func moveForConflict(_ name: String, by: ShortID) throws -> String? {
        let u = url(of: name)
        if Self.isConflict(name) {
            try? FileManager.default.removeItem(at: u)
            return nil
        }
        let disk = meta[name]?.diskName ?? name.decomposedStringWithCanonicalMapping
        let newDisk = Self.conflictName(disk, by: by)
        do {
            try FileManager.default.moveItem(at: u, to: root.appendingPathComponent(newDisk))
        } catch CocoaError.fileNoSuchFile {
            return nil
        }
        // 파일당 사본은 10개까지, 넘으면 오래된 것부터 지운다
        let dir = (newDisk as NSString).deletingLastPathComponent
        let fileBase = ((disk as NSString).lastPathComponent as NSString).deletingPathExtension
        let dirURL = dir.isEmpty ? root : root.appendingPathComponent(dir)
        if let list = try? FileManager.default.contentsOfDirectory(atPath: dirURL.path) {
            let copies = list.filter { $0.hasPrefix(fileBase + ".sync-conflict-") }.sorted(by: >)
            for old in copies.dropFirst(Self.maxConflicts) {
                try? FileManager.default.removeItem(at: dirURL.appendingPathComponent(old))
            }
        }
        return newDisk
    }
}
