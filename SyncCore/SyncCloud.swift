import CloudKit
import Foundation

// Mac 과 아이폰이 같이 쓰는 iCloud(CloudKit) 기록 모양. 개인 DB 의 Sync 영역에 기기마다 SyncDevice, 폴더마다 SyncFolder.

/// 동기화할 폴더. iCloud 에는 고유값(레코드 이름) · 폴더명 · 예외 목록이 올라가고 모든 Mac 에서 같게 보인다.
struct SyncFolder: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var name: String
    /// 동기화 예외 목록 (한 줄에 하나, Syncthing .stignore 문법). 모든 Mac 공통
    var ignores: String = SyncFolder.defaultIgnores
    /// 나중에 받을 파일 (예외 목록과 같은 문법, 모든 Mac 공통). nil = 정한 적 없음 → 기본값
    var later: String?

    /// 나중에 받을 파일 기본값: 빌드 · 패키지 결과물 (다시 만들 수 있고 수가 많음)
    static let defaultLater = """
    DerivedData*
    node_modules
    .build
    build
    dist
    Pods
    .gradle
    """

    var effectiveLater: String { later ?? Self.defaultLater }

    /// 새 폴더의 예외 목록 기본값: 맥이 저절로 만드는 파일
    static let defaultIgnores = """
    // 맥이 저절로 만드는 파일
    (?d).DS_Store
    (?d)._*
    (?d).Spotlight-V100
    (?d).Trashes
    (?d).fseventsd
    (?d).TemporaryItems
    """

    init(id: String, name: String, ignores: String = SyncFolder.defaultIgnores, later: String? = nil) {
        self.id = id
        self.name = name
        self.ignores = ignores
        self.later = later
    }

    // 예외 목록이 없던 옛 캐시도 읽히게
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        ignores = try c.decodeIfPresent(String.self, forKey: .ignores) ?? ""
        later = try c.decodeIfPresent(String.self, forKey: .later)
    }
}

/// 같은 iCloud 계정의 기기에 기록한 "나는 누구, 어디서 기다림"
struct SyncDevice: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var model: String
    var modelID: String
    var os: String
    var appVersion: String
    var localIP: String
    var publicIP: String
    /// 바깥에서 붙을 포트 (공유기에 연 포트, 공인 IP 바로면 대기 포트)
    var port: Int
    /// 이 기기 안에서 기다리는 포트
    var internalPort: Int
    /// "UPnP (ipTIME A3008-MU)", "공인 IP 바로", "열지 못함: …"
    var portMethod: String
    /// 바깥에서 붙을 수 있다고 보는지 (포트를 열었거나 공인 IP 바로)
    var reachable: Bool
    var updatedAt: Date
    /// 이 기기가 본 다른 기기(아이디)와의 연결. CloudKit 칸 이름은 reach (운영 스키마를 다시 안 올리려고 그대로 씀)
    var links: [String: SyncLinkInfo]
    /// 동기화 공개 키(Curve25519, base64). 같은 iCloud 계정의 이 키를 가진 기기만 암호화 연결을 맺을 수 있다
    var publicKey: String = ""
    /// 이 기기가 동기화하는 폴더(고유값 → 상태). 각 기기가 자기 기록에만 쓰므로 충돌이 없다 (아이폰은 이걸 보고 붙을 Mac 을 고른다)
    var folders: [String: SyncDeviceFolder] = [:]
}

/// 기기 기록에 올리는 폴더 상태 (로컬 경로는 안 올린다)
struct SyncDeviceFolder: Codable, Equatable {
    var state: String
    var needItems: Int
    var lastSync: Date?
}

/// 지운(차단한) 기기: 이 키는 다시 올라와도 믿지 않는다 (기록 이름 = 키 아이디)
struct SyncBlockedDevice: Codable, Equatable, Identifiable {
    var keyID: String
    var name: String
    var revokedAt: Date
    var id: String { keyID }
}

/// 한 기기와의 연결 상태
struct SyncLinkInfo: Codable, Equatable {
    var up: Bool
    /// 내가 붙었는지(아니면 저쪽이 붙어 옴)
    var outgoing: Bool
    /// "외부 1.2.3.4:47731", "내부 192.168.0.5:47731", 받은 쪽은 상대 주소
    var via: String
    var since: Date?
    var lastSeen: Date?
    var rtt: Int?
    var error: String?
    var at: Date
    /// 접속 떠보기(TCP 만 열었다 닫음, 10분마다): 이 기기가 저쪽 지금 주소로 닿는지. 연결 기록이 바뀌어도 남긴다
    var probeOK: Bool? = nil
    var probeVia: String? = nil
    var probeAt: Date? = nil
    var probeError: String? = nil
}

/// 두 기기 사이에 누가 붙을지
/// CloudKit 이름 · 기록 바꾸기 (Mac SyncDiscovery · SyncFolderStore 와 아이폰이 같이 씀)
enum SyncCloud {
    static let containerID = "iCloud.com.moimz.iNAS"
    static let zoneID = CKRecordZone.ID(zoneName: "Sync", ownerName: CKCurrentUserDefaultName)
    static let deviceRecordType = "SyncDevice"
    static let folderRecordType = "SyncFolder"
    /// 이만큼 소식이 없으면 꺼진 기기로 본다 (Mac 은 iCloud 기록을 1분마다 올림)
    static let staleAfter: TimeInterval = 3 * 60

    /// 앱 전체가 같이 쓰는 컨테이너. 컨테이너를 붙잡지 않고 DB 만 들고 있으면 언젠가 iCloud 데몬과의 연결이 끊긴 채로 남아
    /// 그 DB 로 내는 요청이 모두 "Client went away before operation … could be validated" 로 실패했다 (맥북 에이전트, 3.1)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var shared = CKContainer(identifier: containerID)

    static var container: CKContainer { lock.withLock { shared } }
    static var database: CKDatabase { container.privateCloudDatabase }

    /// 연결이 끊긴 채 남은 것 같으면 컨테이너를 새로 만든다 (다음 요청부터 새 연결)
    static func resetContainer() {
        lock.withLock { shared = CKContainer(identifier: containerID) }
    }

    /// 다시 해도 같은 실패가 나는 연결 끊김인지: CloudKit 이 따로 코드를 주지 않아 글로 본다
    static func isClientGone(_ error: Error) -> Bool {
        let text = (error as NSError).localizedDescription + " " + String(describing: error)
        return text.contains("Client went away")
    }

    static func record(from d: SyncDevice) -> CKRecord {
        let rec = CKRecord(recordType: deviceRecordType, recordID: CKRecord.ID(recordName: d.id, zoneID: zoneID))
        rec["name"] = d.name
        rec["model"] = d.model
        rec["modelID"] = d.modelID
        rec["os"] = d.os
        rec["appVersion"] = d.appVersion
        rec["localIP"] = d.localIP
        rec["publicIP"] = d.publicIP
        rec["port"] = d.port
        rec["internalPort"] = d.internalPort
        rec["portMethod"] = d.portMethod
        rec["reachable"] = d.reachable ? 1 : 0
        rec["updatedAt"] = d.updatedAt
        rec["reach"] = String(decoding: (try? json.encode(d.links)) ?? Data("{}".utf8), as: UTF8.self)  // 칸 이름은 운영 스키마 그대로 reach
        rec["publicKey"] = d.publicKey
        rec["folders"] = String(decoding: (try? json.encode(d.folders)) ?? Data("{}".utf8), as: UTF8.self)
        return rec
    }

    static let json: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let jsonDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func device(from r: CKRecord) -> SyncDevice? {
        guard r.recordType == deviceRecordType else { return nil }
        let links = (r["reach"] as? String).flatMap { try? jsonDecoder.decode([String: SyncLinkInfo].self, from: Data($0.utf8)) } ?? [:]
        return SyncDevice(
            id: r.recordID.recordName, name: r["name"] as? String ?? "?", model: r["model"] as? String ?? "",
            modelID: r["modelID"] as? String ?? "", os: r["os"] as? String ?? "", appVersion: r["appVersion"] as? String ?? "",
            localIP: r["localIP"] as? String ?? "", publicIP: r["publicIP"] as? String ?? "",
            port: r["port"] as? Int ?? 0, internalPort: r["internalPort"] as? Int ?? 0,
            portMethod: r["portMethod"] as? String ?? "", reachable: (r["reachable"] as? Int ?? 0) != 0,
            updatedAt: r["updatedAt"] as? Date ?? .distantPast, links: links,
            publicKey: r["publicKey"] as? String ?? "",
            folders: (r["folders"] as? String).flatMap { try? jsonDecoder.decode([String: SyncDeviceFolder].self, from: Data($0.utf8)) } ?? [:]
        )
    }

    static func folder(from r: CKRecord) -> SyncFolder? {
        guard r.recordType == folderRecordType else { return nil }
        return SyncFolder(id: r.recordID.recordName, name: r["name"] as? String ?? "",
                          ignores: r["ignores"] as? String ?? SyncFolder.defaultIgnores, later: r["later"] as? String)
    }
}

extension SyncDevice {
    /// 이 기기와 암호화 연결을 맺을 상대 (공개 키가 없으면 nil)
    var syncPeer: SyncPeer? {
        guard let k = Data(base64Encoded: publicKey), k.count == 32 else { return nil }
        return SyncPeer(publicKey: k, name: name)
    }

    /// 이 기기에서 사용자가 동기화를 끈 폴더는 folders 에 "off:<고유값>" 으로 남긴다 (lastSync = 끈 시각).
    /// 새 CloudKit 칸을 만들면 운영 스키마를 다시 올려야 하고, 옛 빌드(아이폰 등)는 고유값으로만 찾아 이 열쇠를 모른 척한다
    static let offPrefix = "off:"

    /// 이 기기가 이 폴더를 동기화한다고 올렸는지
    func syncs(_ folderID: String) -> Bool { folders[folderID] != nil }

    /// 이 기기가 이 폴더의 동기화를 껐다고 올렸는지 (켜져 있다는 기록이 같이 있으면 켜진 쪽)
    func turnedOff(_ folderID: String) -> Bool { !syncs(folderID) && folders[Self.offPrefix + folderID] != nil }

    /// 아이폰 · 아이패드처럼 들어오는 연결을 받지 않는 손님 기기 (Mac 이 붙으러 가지 않는다)
    var isClient: Bool { internalPort == 0 && (model.hasPrefix("iPhone") || model.hasPrefix("iPad")) }
}
