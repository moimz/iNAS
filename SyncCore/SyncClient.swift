import CryptoKit
import Foundation
import Network

/// 손님 기기(아이폰 · 아이패드)가 Mac 하나에 붙어 동기화 폴더를 읽는 연결.
/// 폴더를 통째로 받지 않고 그때그때 목록 · 항목 · 바뀐 것을 묻고, 내용은 블록으로 받는다 (Mac 끼리와 같은 암호화 연결).
/// 연결은 하나만 두고, 끊기면 다음 물음 때 다시 붙는다.
actor SyncClient {
    /// 붙을 곳: Mac 하나의 주소 하나
    struct Target: Equatable, Sendable {
        var host: String
        var port: Int
        var peer: SyncPeer
        /// iCloud 기기 기록 아이디
        var deviceID: String
        /// 화면 · 기록용 ("내부 192.168.0.2:47731")
        var via: String
    }

    struct ClientError: LocalizedError {
        let message: String
        /// 길이 막힘 · 끊김처럼 다른 Mac · 다른 주소로 다시 해 볼 만한 것
        let unreachable: Bool
        var errorDescription: String? { message }
    }

    let identity: SyncIdentity
    let name: String
    private let queue = DispatchQueue(label: "iNAS.sync.client")
    private var conn: FrameConnection?
    private(set) var target: Target?
    private var helloWait: CheckedContinuation<Void, Error>?
    private var asks: [Int: CheckedContinuation<SyncMessage.ClientReply, Error>] = [:]
    private var blocks: [Int: CheckedContinuation<Data, Error>] = [:]
    private var nextID = 1

    init(identity: SyncIdentity, name: String) {
        self.identity = identity
        self.name = name
    }

    var isConnected: Bool { conn != nil && helloWait == nil }

    /// 이 주소로 붙고 인사까지 마친다 (이미 같은 곳에 붙어 있으면 그대로)
    func connect(_ t: Target, timeout: Double = 8) async throws {
        if target == t, isConnected { return }
        close("다른 곳으로")
        guard let port = NWEndpoint.Port(rawValue: UInt16(t.port)) else { throw ClientError(message: "틀린 포트", unreachable: true) }
        let params: NWParameters
        do { params = try SyncTLS.clientParameters(me: identity, peer: t.peer) } catch {
            throw ClientError(message: "키 오류", unreachable: false)
        }
        let nw = NWConnection(host: NWEndpoint.Host(t.host), port: port, using: params)
        let fc = FrameConnection(nw, queue: queue)
        conn = fc
        target = t
        let me = identity, myName = name
        fc.onReady = { [weak fc] in
            guard let fc, let proof = SyncTLS.helloProof(me: me, peer: t.peer, from: me.keyID, to: t.peer.keyID) else { return }
            fc.send(.hello(.init(keyID: me.keyID, name: myName, proof: proof, folders: [], client: true)))
        }
        fc.onMessage = { [weak self] m in Task { await self?.received(m, on: fc) } }
        fc.onClose = { [weak self] reason in Task { await self?.closed(fc, reason) } }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            helloWait = c
            fc.start()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                await self?.helloTimedOut(fc)
            }
        }
    }

    /// 폴더 목록 · 항목 · 바뀐 것 묻기
    func ask(_ folder: String, _ kind: SyncMessage.ClientAsk.Kind, timeout: Double = 30) async throws -> SyncMessage.ClientReply {
        guard let fc = conn, helloWait == nil else { throw ClientError(message: "연결 안 됨", unreachable: true) }
        let id = nextID
        nextID += 1
        let reply = try await withCheckedThrowingContinuation { (c: CheckedContinuation<SyncMessage.ClientReply, Error>) in
            asks[id] = c
            fc.send(.clientAsk(.init(id: id, folder: folder, kind: kind)))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                await self?.askTimedOut(id)
            }
        }
        if let e = reply.error { throw ClientError(message: e, unreachable: false) }
        return reply
    }

    /// 블록 하나 받기 (해시 확인)
    func block(_ folder: String, name: String, _ b: SyncBlock, timeout: Double = 60) async throws -> Data {
        if b.isZero { return Data(count: Int(b.size)) }
        guard let fc = conn, helloWait == nil else { throw ClientError(message: "연결 안 됨", unreachable: true) }
        let id = nextID
        nextID += 1
        let data = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            blocks[id] = c
            fc.send(.request(.init(id: id, folder: folder, name: name, offset: b.offset, size: b.size, hash: b.hash)))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                await self?.blockTimedOut(id)
            }
        }
        guard data.count == Int(b.size), Data(SHA256.hash(data: data)) == b.hash else {
            throw ClientError(message: "블록 해시가 다름", unreachable: false)
        }
        return data
    }

    func close(_ reason: String = "닫음") {
        conn?.close(reason)
        fail(ClientError(message: reason, unreachable: true))
        conn = nil
    }

    // MARK: 안쪽

    private func received(_ m: SyncMessage, on fc: FrameConnection) {
        guard fc === conn else { return }
        switch m {
        case .hello(let h):
            guard let t = target, h.keyID == t.peer.keyID,
                  let expect = SyncTLS.helloProof(me: identity, peer: t.peer, from: h.keyID, to: identity.keyID), expect == h.proof else {
                fc.close("인사 확인 실패")
                return
            }
            helloWait?.resume()
            helloWait = nil
        case .clientReply(let r):
            asks.removeValue(forKey: r.id)?.resume(returning: r)
        case .response(let r):
            if let c = blocks.removeValue(forKey: r.id) {
                if let d = r.data { c.resume(returning: d) } else { c.resume(throwing: ClientError(message: r.error ?? "받기 실패", unreachable: false)) }
            }
        default:
            break
        }
    }

    private func closed(_ fc: FrameConnection, _ reason: String?) {
        guard fc === conn else { return }
        conn = nil
        fail(ClientError(message: reason ?? "끊김", unreachable: true))
    }

    private func fail(_ e: Error) {
        helloWait?.resume(throwing: e)
        helloWait = nil
        for c in asks.values { c.resume(throwing: e) }
        asks = [:]
        for c in blocks.values { c.resume(throwing: e) }
        blocks = [:]
    }

    private func helloTimedOut(_ fc: FrameConnection) {
        guard fc === conn, helloWait != nil else { return }
        fc.close("시간 초과")
    }

    private func askTimedOut(_ id: Int) {
        asks.removeValue(forKey: id)?.resume(throwing: ClientError(message: "답이 없음", unreachable: true))
    }

    private func blockTimedOut(_ id: Int) {
        blocks.removeValue(forKey: id)?.resume(throwing: ClientError(message: "답이 없음", unreachable: true))
    }
}
