import FileProvider
import Foundation
import UniformTypeIdentifiers

/// Mac 동기화 폴더 하나 = 파일 앱 위치 하나 (도메인 "sync.<폴더 고유값>").
/// 켜져 있는 Mac 하나에 붙어(SyncClient) 폴더를 열 때 그 폴더 목록만, 파일을 열 때 그 파일 블록만 받는다.
/// 항목 식별자 = 폴더 기준 경로(NFC, "a/b.txt"), 맨 위 = rootContainer.
final class SyncFolderProvider {
    let folderID: String
    let domain: NSFileProviderDomain
    let session: SyncSession

    init(domain: NSFileProviderDomain, folderID: String) {
        self.domain = domain
        self.folderID = folderID
        session = SyncSession(folderID: folderID)
    }

    static func path(of id: NSFileProviderItemIdentifier) -> String {
        id == .rootContainer ? "" : id.rawValue
    }

    func item(for identifier: NSFileProviderItemIdentifier, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        if identifier == .rootContainer {
            completionHandler(SyncItem.root(name: domain.displayName), nil)
            return Progress()
        }
        if identifier == .trashContainer || identifier == .workingSet {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }
        let folder = folderID
        Task { [session] in
            do {
                let r = try await session.ask(folder, .item(identifier.rawValue))
                guard let f = r.entries.first, let item = SyncItem(f) else { throw NSFileProviderError(.noSuchItem) }
                completionHandler(item, nil)
            } catch {
                completionHandler(nil, SyncSession.mapped(error))
            }
        }
        return Progress()
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let name = itemIdentifier.rawValue
        let folder = folderID
        let directory = (try? NSFileProviderManager(for: domain)?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent(UUID().uuidString)
        Task { [session] in
            do {
                let r = try await session.ask(folder, .item(name))
                guard let f = r.entries.first, f.kind == .file, let item = SyncItem(f) else { throw NSFileProviderError(.noSuchItem) }
                progress.totalUnitCount = max(f.size, 1)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                let out = try FileHandle(forWritingTo: url)
                defer { try? out.close() }
                let gate = ProgressGate(total: progress.totalUnitCount)
                var written: Int64 = 0
                // 블록을 16개씩 같이 받는다 (Mac 끼리 받기와 같음)
                var index = 0
                while index < f.blocks.count {
                    if progress.isCancelled { throw CocoaError(.userCancelled) }
                    let batch = Array(f.blocks[index..<min(index + 16, f.blocks.count)])
                    index += batch.count
                    let parts = try await withThrowingTaskGroup(of: (SyncBlock, Data).self) { group in
                        for b in batch { group.addTask { (b, try await session.block(folder, name: name, b)) } }
                        var got: [(SyncBlock, Data)] = []
                        for try await p in group { got.append(p) }
                        return got
                    }
                    for (b, d) in parts {
                        try out.seek(toOffset: UInt64(b.offset))
                        try out.write(contentsOf: d)
                        written += Int64(d.count)
                    }
                    if gate.shouldReport(written) { progress.completedUnitCount = written }
                }
                try out.truncate(atOffset: UInt64(f.size))
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(url, item, nil)
            } catch {
                try? FileManager.default.removeItem(at: url)
                completionHandler(nil, nil, progress.isCancelled ? CocoaError(.userCancelled) : SyncSession.mapped(error))
            }
        }
        return progress
    }

    /// 새로 만들기: 폴더면 mkdir, 파일이면 내용을 조각으로 올린다 (새 파일이라 base 없음 — 그사이 같은 이름이 생겼으면 충돌 사본)
    func createItem(basedOn template: NSFileProviderItem, contents url: URL?, options: NSFileProviderCreateItemOptions,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let parent = Self.path(of: template.parentItemIdentifier)
        let leaf = template.filename.precomposedStringWithCanonicalMapping
        let name = parent.isEmpty ? leaf : parent + "/" + leaf
        let folder = folderID
        let isFolder = template.contentType?.conforms(to: .folder) ?? false
        Task { [session] in
            do {
                // 위치를 다시 들일 때(이미 있을 수 있음) Mac 에 있으면 올리지 않고 그것으로 답한다
                if options.contains(.mayAlreadyExist), let have = try? await session.ask(folder, .item(name)).entries.first, let item = SyncItem(have) {
                    completionHandler(item, [], false, nil)
                    return
                }
                let r: SyncMessage.ClientReply
                if isFolder {
                    r = try await session.ask(folder, .mkdir(name))
                } else if let url {
                    r = try await Self.upload(url, as: name, base: nil, session: session, folder: folder, progress: progress,
                                              modified: template.contentModificationDate ?? nil)
                } else {
                    throw CocoaError(.fileWriteUnknown)
                }
                guard let f = r.entries.first, let item = SyncItem(f) else { throw NSFileProviderError(.noSuchItem) }
                completionHandler(item, [], false, nil)
            } catch {
                completionHandler(nil, [], false, progress.isCancelled ? CocoaError(.userCancelled) : SyncSession.mapped(error))
            }
        }
        return progress
    }

    /// 고치기: 이름 · 자리가 바뀌면 옮기고, 내용이 바뀌면 올린다. 그사이 Mac 쪽이 바뀌었으면 Mac 이 이 기기 것을
    /// 충돌 사본으로 남기므로, 원본은 Mac 의 지금 것으로 답하고 다시 받게 한다. 그 밖의 정보(마지막 사용 시각 · 태그)는 받아만 준다
    func modifyItem(_ item: NSFileProviderItem, baseVersion: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        if changedFields.isDisjoint(with: [.filename, .parentItemIdentifier, .contents]) {
            return self.item(for: item.itemIdentifier) { found, _ in completionHandler(found ?? item, [], false, nil) }
        }
        let progress = Progress(totalUnitCount: 1)
        let folder = folderID
        let old = Self.path(of: item.itemIdentifier)
        let parent = Self.path(of: item.parentItemIdentifier)
        let leaf = item.filename.precomposedStringWithCanonicalMapping
        let new = parent.isEmpty ? leaf : parent + "/" + leaf
        var base = SyncItem.vector(of: baseVersion)
        Task { [session] in
            do {
                var name = old
                var result: SyncFile?
                if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier), new != old {
                    let r = try await session.ask(folder, .move(old, new, base))
                    name = new
                    result = r.entries.first
                    base = result?.version ?? base
                }
                if changedFields.contains(.contents), let newContents {
                    let r = try await Self.upload(newContents, as: name, base: base, session: session, folder: folder, progress: progress,
                                                  modified: item.contentModificationDate ?? nil)
                    if r.conflict == true {
                        // 내 것은 사본으로 남았다 → 원본은 Mac 것으로 다시 받게
                        let cur = try await session.ask(folder, .item(name)).entries.first
                        guard let cur, let original = SyncItem(cur) else { throw NSFileProviderError(.noSuchItem) }
                        completionHandler(original, [], true, nil)
                        return
                    }
                    result = r.entries.first
                }
                guard let f = result, let out = SyncItem(f) else { throw NSFileProviderError(.noSuchItem) }
                completionHandler(out, [], false, nil)
            } catch {
                completionHandler(nil, [], false, progress.isCancelled ? CocoaError(.userCancelled) : SyncSession.mapped(error))
            }
        }
        return progress
    }

    /// 지우기: Mac 이 자기 휴지통으로 옮긴다(다른 Mac 에는 지움으로 퍼짐). 그사이 고쳐졌으면 거절 → 파일 앱이 되살린다
    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let folder = folderID
        let name = Self.path(of: identifier)
        let base = SyncItem.vector(of: baseVersion)
        Task { [session] in
            do {
                _ = try await session.ask(folder, .remove(name, base))
                completionHandler(nil)
            } catch let e as SyncClient.ClientError where !e.unreachable {
                completionHandler(e.message.contains("바뀌") ? NSFileProviderError(.deletionRejected) : SyncSession.mapped(e))
            } catch {
                completionHandler(SyncSession.mapped(error))
            }
        }
        return Progress()
    }

    /// 파일 내용을 4MB 조각으로 올린다 (마지막 조각의 답이 결과)
    private static func upload(_ url: URL, as name: String, base: SyncVector?, session: SyncSession, folder: String,
                               progress: Progress, modified: Date?) async throws -> SyncMessage.ClientReply {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        progress.totalUnitCount = max(size, 1)
        let upload = UUID().uuidString
        let when = Int64((modified ?? Date()).timeIntervalSince1970 * 1e9)
        var offset: Int64 = 0
        while true {
            if progress.isCancelled { throw CocoaError(.userCancelled) }
            let data = try h.read(upToCount: 4 << 20) ?? Data()
            let final = offset + Int64(data.count) >= size || data.isEmpty
            let r = try await session.ask(folder, .put(.init(name: name, upload: upload, offset: offset, data: data, final: final,
                                                             base: base, modified: when)))
            offset += Int64(data.count)
            progress.completedUnitCount = offset
            if final { return r }
        }
    }

    func enumerator(for container: NSFileProviderItemIdentifier) throws -> NSFileProviderEnumerator {
        if container == .trashContainer { throw NSFileProviderError(.noSuchItem) }
        return SyncEnumerator(container: container, folderID: folderID, session: session, manager: NSFileProviderManager(for: domain))
    }
}

/// 붙어 있는 Mac 하나와의 연결. 끊기거나 안 닿으면 다음 Mac · 다음 주소로 다시 붙는다
actor SyncSession {
    let folderID: String
    private var client: SyncClient?
    /// 지금 붙은 Mac (iCloud 기기 기록 아이디)
    private(set) var deviceID: String?

    init(folderID: String) {
        self.folderID = folderID
    }

    func ask(_ folder: String, _ kind: SyncMessage.ClientAsk.Kind) async throws -> SyncMessage.ClientReply {
        try await withRetry { try await $0.ask(folder, kind) }
    }

    func block(_ folder: String, name: String, _ b: SyncBlock) async throws -> Data {
        try await withRetry { try await $0.block(folder, name: name, b) }
    }

    /// 끊겨서 실패하면 한 번 다시 붙어 해 본다
    private func withRetry<T>(_ body: (SyncClient) async throws -> T) async throws -> T {
        let c = try await connected()
        do {
            return try await body(c)
        } catch let e as SyncClient.ClientError where e.unreachable {
            client = nil
            return try await body(try await connected())
        }
    }

    private func connected() async throws -> SyncClient {
        if let client, await client.isConnected { return client }
        guard let identity = SyncMe.identity(create: false) else {
            throw SyncClient.ClientError(message: "iNAS 앱을 한 번 열어 주세요 (이 기기 키가 없음)", unreachable: false)
        }
        // 캐시가 오래됐거나 붙을 곳이 없으면 iCloud 에서 새로 받는다 (Mac 주소 · 상태는 1분마다 바뀜)
        var targets = SyncTargets.candidates(folderID: folderID)
        if targets.isEmpty || Date().timeIntervalSince(SyncCache.fetchedAt ?? .distantPast) > 120 {
            if let fresh = try? await SyncCloudFetch.refresh() {
                targets = SyncTargets.candidates(folderID: folderID, devices: fresh.devices)
            }
        }
        guard !targets.isEmpty else { throw SyncClient.ClientError(message: "이 폴더를 가진 켜진 Mac 이 없음", unreachable: true) }
        let c = client ?? SyncClient(identity: identity, name: "iPhone")
        var last: Error?
        for t in targets {
            do {
                // 내부 주소는 같은 공유기일 때만 닿으니 짧게 기다린다
                try await c.connect(t, timeout: t.via.contains("내부") ? 3 : 8)
                client = c
                deviceID = t.deviceID
                log.notice("동기화 폴더 연결 \(t.via, privacy: .public)")
                return c
            } catch {
                last = error
                log.notice("동기화 폴더 연결 실패 \(t.via, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        throw last ?? SyncClient.ClientError(message: "연결 안 됨", unreachable: true)
    }

    static func mapped(_ error: Error) -> Error {
        if error is NSFileProviderError || error is CocoaError { return error }
        if let e = error as? SyncClient.ClientError {
            if e.unreachable { return NSFileProviderError(.serverUnreachable) }
            if e.message.hasPrefix("없는") { return NSFileProviderError(.noSuchItem) }
        }
        return NSFileProviderError(.serverUnreachable)
    }
}

final class SyncItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let itemVersion: NSFileProviderItemVersion
    let capabilities: NSFileProviderItemCapabilities

    /// 링크는 보이지 않는다 (Mac 이 내용을 주지 않음)
    init?(_ f: SyncFile) {
        guard !f.deleted, f.kind != .symlink else { return nil }
        itemIdentifier = NSFileProviderItemIdentifier(f.name)
        let parent = (f.name as NSString).deletingLastPathComponent
        parentItemIdentifier = parent.isEmpty ? .rootContainer : NSFileProviderItemIdentifier(parent)
        // 파일 앱에 주는 이름은 NFD (아이폰 파일 앱 · 다른 앱 열기와 맞춤, NAS 위치와 같음)
        filename = (f.name as NSString).lastPathComponent.decomposedStringWithCanonicalMapping
        if f.kind == .directory {
            contentType = .folder
            documentSize = nil
            capabilities = [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting, .allowsEvicting]
        } else {
            contentType = UTType(filenameExtension: (f.name as NSString).pathExtension) ?? .data
            documentSize = NSNumber(value: f.size)
            // .allowsEvicting: 파일 앱 "다운로드 항목 제거" (없으면 "제거" = 모든 기기에서 지우기만 보임, NAS 항목과 같게)
            capabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting, .allowsEvicting]
        }
        contentModificationDate = f.modifiedDate
        // 버전: 내용 = 버전 벡터(JSON — 고칠 때 Mac 에 "이 버전을 고쳤다" 로 돌려 보낸다), 정보 = 거기에 수정 시각 · 크기
        let content = (try? JSONEncoder().encode(f.version)) ?? Data()
        itemVersion = NSFileProviderItemVersion(contentVersion: content, metadataVersion: content + Data("|\(f.modified)|\(f.size)|\(Self.shape)".utf8))
    }

    /// 항목 모양(권한 등)을 바꾸면 올린다. 정보 버전이 같으면 파일 앱은 다시 봐도 옛 권한을 그대로 둔다 (127 에서 겪음:
    /// "다운로드 항목 제거" 권한을 넣었는데 폴더에 잠금 표시가 남음). 폴더 기준점(folderAnchor)도 같이 올려 다시 읽게 한다
    static var shape: Int { SyncCache.itemShape }

    /// 파일 앱이 돌려준 버전에서 버전 벡터 (예전 빌드의 해시 버전이면 nil → Mac 이 충돌 사본으로 받는다)
    static func vector(of v: NSFileProviderItemVersion) -> SyncVector? {
        try? JSONDecoder().decode(SyncVector.self, from: v.contentVersion)
    }

    private init(root name: String) {
        itemIdentifier = .rootContainer
        parentItemIdentifier = .rootContainer
        filename = name
        contentType = .folder
        documentSize = nil
        contentModificationDate = nil
        // 맨 위도 모양 번호를 넣는다: "root" 로 고정해 두었더니 파일 앱이 맨 위(와 그 바로 아래 폴더)를 옛 권한(읽기 전용)으로 두었다 (129)
        itemVersion = NSFileProviderItemVersion(contentVersion: Data("root".utf8), metadataVersion: Data("root-\(SyncCache.itemShape)".utf8))
        capabilities = [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsEvicting]
    }

    static func root(name: String) -> SyncItem { SyncItem(root: name) }
}

/// 폴더 목록: 열 때마다 Mac 에 묻는다. 바뀐 것은 working set 으로: Mac 목록의 순번(어느 Mac 의 몇 번까지 봤나)을 기준점으로
/// 그 뒤로 바뀐 것만 받아 넘긴다. 폴더를 보고 있는 동안 10초마다 순번을 봐서 바뀌었으면 알린다 (NAS 위치와 같은 방식)
final class SyncEnumerator: NSObject, NSFileProviderEnumerator {
    let container: NSFileProviderItemIdentifier
    let folderID: String
    let session: SyncSession
    let manager: NSFileProviderManager?
    private var watcher: Task<Void, Never>?

    init(container: NSFileProviderItemIdentifier, folderID: String, session: SyncSession, manager: NSFileProviderManager?) {
        self.container = container
        self.folderID = folderID
        self.session = session
        self.manager = manager
        super.init()
        if container != .workingSet {
            watcher = Self.watch(folderID: folderID, session: session, manager: manager)
        }
    }

    func invalidate() {
        watcher?.cancel()
    }

    /// 폴더를 보는 동안 10초마다(처음엔 바로) Mac 순번을 working set 이 마지막으로 넘긴 순번과 견준다.
    /// 다르면 working set 에 신호 → 그 사이 Mac 에서 지우고 고친 것이 넘어간다.
    /// (처음 본 순번을 기준으로만 삼았더니, 안 보는 동안 Mac 에서 지운 파일이 폴더를 열어도 남아 있었다 — 130)
    private static func watch(folderID: String, session: SyncSession, manager: NSFileProviderManager?) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                if let r = try? await session.ask(folderID, .changes(Int64.max)) {
                    let device = await session.deviceID ?? ""
                    if Self.delivered(folderID) != Self.mark(device, r.sequence) {
                        try? await manager?.signalEnumerator(for: .workingSet)
                    }
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    /// working set 이 마지막으로 넘긴 곳 ("Mac 기기 아이디|순번", App Group 에 둠 — 확장이 다시 떠도 남게)
    private static func delivered(_ folderID: String) -> String? { Shared.defaults.string(forKey: "sync.delivered.\(folderID)") }
    private static func setDelivered(_ folderID: String, _ device: String, _ seq: Int64) {
        Shared.defaults.set(mark(device, seq), forKey: "sync.delivered.\(folderID)")
    }
    private static func mark(_ device: String, _ seq: Int64) -> String { "\(device)|\(seq)" }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if container == .workingSet {
            observer.finishEnumerating(upTo: nil)
            return
        }
        let path = SyncFolderProvider.path(of: container)
        Task { [session, folderID] in
            do {
                let r = try await session.ask(folderID, .list(path))
                observer.didEnumerate(r.entries.compactMap(SyncItem.init))
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(SyncSession.mapped(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard container == .workingSet else {
            // 폴더 기준점은 고정 (바뀐 것은 working set 이 넘긴다 — NAS 위치와 같은 까닭)
            if anchor == Self.folderAnchor {
                observer.finishEnumeratingChanges(upTo: Self.folderAnchor, moreComing: false)
            } else {
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            }
            return
        }
        Task { [session, folderID] in
            do {
                let current = try await session.ask(folderID, .changes(Int64.max))
                let device = await session.deviceID ?? ""
                guard let (seenDevice, since) = Self.parse(anchor), seenDevice == device else {
                    // 다른 Mac 이거나 처음: 그 Mac 의 지금 순번부터 본다
                    Self.setDelivered(folderID, device, current.sequence)
                    observer.finishEnumeratingChanges(upTo: Self.anchor(device, current.sequence), moreComing: false)
                    return
                }
                let r = try await session.ask(folderID, .changes(since))
                let updates = r.entries.compactMap(SyncItem.init)
                let deletes = r.entries.filter { $0.deleted }.map { NSFileProviderItemIdentifier($0.name) }
                if !deletes.isEmpty { observer.didDeleteItems(withIdentifiers: deletes) }
                if !updates.isEmpty { observer.didUpdate(updates) }
                log.notice("동기화 폴더 바뀐 것 넘김 바뀜=\(updates.count) 지움=\(deletes.count)")
                if !r.more { Self.setDelivered(folderID, device, r.sequence) }
                observer.finishEnumeratingChanges(upTo: Self.anchor(device, r.sequence), moreComing: r.more)
            } catch {
                observer.finishEnumeratingWithError(SyncSession.mapped(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        guard container == .workingSet else {
            completionHandler(Self.folderAnchor)
            return
        }
        Task { [session, folderID] in
            if let r = try? await session.ask(folderID, .changes(Int64.max)) {
                let device = await session.deviceID ?? ""
                Self.setDelivered(folderID, device, r.sequence)
                completionHandler(Self.anchor(device, r.sequence))
            } else {
                completionHandler(nil)
            }
        }
    }

    /// 항목 모양이 바뀌면 이 값도 바뀌어, 파일 앱이 들고 있던 폴더 기준점이 만료 → 폴더를 다시 읽는다
    private static let folderAnchor = NSFileProviderSyncAnchor(Data("sync-folder-\(SyncItem.shape)".utf8))

    private static func anchor(_ device: String, _ seq: Int64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data("\(device)|\(seq)".utf8))
    }

    private static func parse(_ a: NSFileProviderSyncAnchor) -> (String, Int64)? {
        let parts = String(decoding: a.rawValue, as: UTF8.self).split(separator: "|")
        guard parts.count == 2, let n = Int64(parts[1]) else { return nil }
        return (String(parts[0]), n)
    }
}
