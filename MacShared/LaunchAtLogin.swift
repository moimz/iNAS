import Foundation
import Security

/// 설정 > 일반 > 로그인 시 실행. 앱 · 에이전트가 같이 읽는다.
///
/// 에이전트는 launchd 상주 항목(RunAtLoad, KeepAlive: 성공해서 끝나면 다시 안 띄움)으로 늘 등록돼 있고,
/// 이 설정이 꺼져 있으면 로그인할 때 떴다가 바로(성공으로) 끝난다. 그 로그인 세션에서 iNAS 앱을 열면
/// 앱이 "이 세션은 띄워도 됨" 을 적고 에이전트에 붙어(MachService 로 다시 뜸) 로그아웃할 때까지 돈다.
/// 끄는 순간 지금 떠 있는 에이전트를 내리지 않는다 — 다음 로그인부터만 (사용자 2026-11-29).
/// (등록 해제로 끄면 launchd 가 떠 있는 에이전트까지 내려 동기화가 바로 멈췄다)
enum LaunchAtLogin {
    private static let key = "launchAtLogin"
    private static let allowedKey = "agentAllowedSession"

    /// 켜짐이 기본
    static var isOn: Bool {
        get { Prefs.defaults.object(forKey: key) as? Bool ?? true }
        set { Prefs.defaults.set(newValue, forKey: key) }
    }

    /// 지금 로그인 세션 번호 (로그아웃 · 다시 로그인하면 바뀐다)
    static var currentSession: Int {
        var sid = SecuritySessionId()
        var attrs = SessionAttributeBits()
        // callerSecuritySession = (SecuritySessionId)-1
        guard SessionGetInfo(SecuritySessionId.max, &sid, &attrs) == errSecSuccess else { return 0 }
        return Int(sid)
    }

    /// 앱이 이 세션에서 열렸다: 설정이 꺼져 있어도 이 세션 동안은 에이전트가 돈다
    static func allowThisSession() {
        Prefs.defaults.set(currentSession, forKey: allowedKey)
    }

    /// 에이전트가 지금 일해야 하나 (설정이 켜져 있거나, 이 세션에서 앱이 열렸음)
    static var agentShouldRun: Bool {
        isOn || Prefs.defaults.integer(forKey: allowedKey) == currentSession
    }
}
