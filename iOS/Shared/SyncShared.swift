import CloudKit
import CryptoKit
import FileProvider
import Foundation
import Security

// 아이폰 · 아이패드에서 Mac 의 동기화 폴더를 파일 앱에 보이기 (읽기만).
// 앱과 파일 제공 확장이 같이 쓴다: 이 기기 키(App Group 키체인), iCloud 기기 · 폴더 기록 캐시(App Group UserDefaults),
// 폴더별 "파일 앱에 보이기" 설정, 붙을 Mac 고르기.

/// 이 기기(손님)의 신원: 동기화 키와 iCloud 기기 기록 아이디. 앱을 지웠다 깔아도 키체인에 남아 같은 기기로 보인다
enum SyncMe {
    private static let service = "com.moimz.iNAS.sync-key"

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: Shared.appGroup,
        ]
    }

    private static func read(_ account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func write(_ account: String, _ data: Data) {
        SecItemDelete(query(account) as CFDictionary)
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    /// 확장이 키를 처음 만들지 않게: 키는 앱만 만든다 (둘이 동시에 만들면 서로 다른 키가 된다)
    static func identity(create: Bool) -> SyncIdentity? {
        if let d = read("device"), let k = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: d) {
            return SyncIdentity(privateKey: k)
        }
        guard create else { return nil }
        let k = Curve25519.KeyAgreement.PrivateKey()
        write("device", k.rawRepresentation)
        return SyncIdentity(privateKey: k)
    }

    /// iCloud 기기 기록 아이디 (처음 한 번 만들어 둠)
    static func deviceID(create: Bool) -> String? {
        if let d = read("deviceID"), let s = String(data: d, encoding: .utf8) { return s }
        guard create else { return nil }
        let id = "ios-" + UUID().uuidString
        write("deviceID", Data(id.utf8))
        return id
    }
}

/// iCloud 기록 캐시 (앱 · 확장이 같이 읽음). 앱이 열릴 때와 확장이 오래된 캐시를 볼 때 새로 받는다
enum SyncCache {
    private static let devicesKey = "sync.devices"
    private static let foldersKey = "sync.folders"
    private static let fetchedKey = "sync.fetchedAt"
    private static let shownKey = "sync.shownFolders"

    static var devices: [SyncDevice] {
        Shared.defaults.data(forKey: devicesKey).flatMap { try? SyncCloud.jsonDecoder.decode([SyncDevice].self, from: $0) } ?? []
    }

    static var folders: [SyncFolder] {
        Shared.defaults.data(forKey: foldersKey).flatMap { try? JSONDecoder().decode([SyncFolder].self, from: $0) } ?? []
    }

    static var fetchedAt: Date? { Shared.defaults.object(forKey: fetchedKey) as? Date }

    static func store(devices: [SyncDevice], folders: [SyncFolder]) {
        Shared.defaults.set(try? SyncCloud.json.encode(devices), forKey: devicesKey)
        Shared.defaults.set(try? JSONEncoder().encode(folders), forKey: foldersKey)
        Shared.defaults.set(Date(), forKey: fetchedKey)
    }

    /// 파일 앱에 보이기로 켠 폴더 아이디 (이 기기에만 둔다, 기본 꺼짐)
    static var shownFolders: Set<String> {
        get { Set(Shared.defaults.stringArray(forKey: shownKey) ?? []) }
        set { Shared.defaults.set(Array(newValue).sorted(), forKey: shownKey) }
    }

    static let domainPrefix = "sync."

    /// 항목 모양(권한 등) 번호. 바꾸면 확장은 정보 버전 · 폴더 기준점을 바꾸고, 앱은 위치를 한 번 다시 등록한다
    /// (파일 앱은 이미 본 폴더 목록을 오래 들고 있어서 기준점만으로는 맨 위 폴더의 옛 권한이 남았다 — 128)
    static let itemShape = 4

    static func folderID(ofDomain id: String) -> String? {
        id.hasPrefix(domainPrefix) ? String(id.dropFirst(domainPrefix.count)) : nil
    }

    static func domain(for folder: SyncFolder) -> NSFileProviderDomain {
        let d = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(domainPrefix + folder.id), displayName: folder.name)
        d.supportsSyncingTrash = false
        return d
    }
}

/// iCloud 개인 DB 의 Sync 영역 읽기 · 이 기기 기록 올리기
enum SyncCloudFetch {
    private static var database: CKDatabase { CKContainer(identifier: SyncCloud.containerID).privateCloudDatabase }

    /// 기기 · 폴더 기록을 모두 받아 캐시에 넣는다 (영역이 작아 매번 처음부터)
    @discardableResult
    static func refresh() async throws -> (devices: [SyncDevice], folders: [SyncFolder]) {
        var devices: [SyncDevice] = []
        var folders: [SyncFolder] = []
        var token: CKServerChangeToken?
        while true {
            let r = try await database.recordZoneChanges(inZoneWith: SyncCloud.zoneID, since: token)
            for (_, result) in r.modificationResultsByID {
                guard case .success(let m) = result else { continue }
                if let d = SyncCloud.device(from: m.record) { devices.append(d) }
                if let f = SyncCloud.folder(from: m.record) { folders.append(f) }
            }
            token = r.changeToken
            if !r.moreComing { break }
        }
        folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        SyncCache.store(devices: devices, folders: folders)
        return (devices, folders)
    }

    /// 이 기기를 iCloud 기기 기록에 올린다: Mac 들이 이 키로 들어오는 연결을 받게 (손님이라 주소 · 포트는 없음)
    static func saveMe(name: String, model: String, modelID: String, os: String, appVersion: String) async throws {
        guard let identity = SyncMe.identity(create: true), let id = SyncMe.deviceID(create: true) else { return }
        let me = SyncDevice(id: id, name: name, model: model, modelID: modelID, os: os, appVersion: appVersion,
                            localIP: "", publicIP: "", port: 0, internalPort: 0, portMethod: "손님 (들어오는 연결 없음)",
                            reachable: false, updatedAt: Date(), links: [:],
                            publicKey: identity.publicKey.rawRepresentation.base64EncodedString(), folders: [:])
        let r = try await database.modifyRecords(saving: [SyncCloud.record(from: me)], deleting: [], savePolicy: .allKeys, atomically: false)
        for (_, result) in r.saveResults {
            if case .failure(let e) = result { throw e }
        }
    }
}

/// 이 폴더를 읽으려고 붙어 볼 Mac 과 주소 (앞에서부터 해 본다)
enum SyncTargets {
    static func candidates(folderID: String, devices: [SyncDevice] = SyncCache.devices, now: Date = Date()) -> [SyncClient.Target] {
        let macs = devices.filter { d in
            !d.isClient && d.folders[folderID] != nil && d.syncPeer != nil && now.timeIntervalSince(d.updatedAt) < SyncCloud.staleAfter
        }
        // 동기화 완료(받을 것 없음)인 Mac 먼저, 그다음 바깥에서 붙을 수 있는 Mac
        let ordered = macs.sorted { a, b in
            let sa = a.folders[folderID]?.needItems == 0, sb = b.folders[folderID]?.needItems == 0
            if sa != sb { return sa }
            if a.reachable != b.reachable { return a.reachable }
            return a.name < b.name
        }
        var out: [SyncClient.Target] = []
        // 같은 공유기 안이면 내부 주소가 빠르다. 어느 망인지 모르니 Mac 마다 내부 → 바깥 순서로 (내부는 짧게 기다림)
        for d in ordered {
            guard let peer = d.syncPeer else { continue }
            if !d.localIP.isEmpty, d.internalPort > 0 {
                out.append(.init(host: d.localIP, port: d.internalPort, peer: peer, deviceID: d.id, via: "\(d.name) 내부 \(d.localIP):\(d.internalPort)"))
            }
            if !d.publicIP.isEmpty, d.port > 0, d.reachable {
                out.append(.init(host: d.publicIP, port: d.port, peer: peer, deviceID: d.id, via: "\(d.name) 외부 \(d.publicIP):\(d.port)"))
            }
        }
        return out
    }
}
