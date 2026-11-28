import Foundation
import Security

/// 联通云盘凭据（Keychain）+ 客户端工厂。非隔离：同步层与 UI 都能直接取。
enum WopanCredentials {
    private static let service = "com.openminis.wopan"
    private static let lock = NSLock()
    private static var cached: WopanClient?

    static var phone: String { read("phone") ?? "" }
    static var hasToken: Bool { !(read("access") ?? "").isEmpty }

    static func client() -> WopanClient {
        lock.lock(); defer { lock.unlock() }
        if let c = cached { return c }
        let c = WopanClient(accessToken: read("access"), refreshToken: read("refresh"))
        c.onTokenRefreshed = { access, refresh in
            write("access", access)
            write("refresh", refresh)
        }
        cached = c
        return c
    }

    static func store(access: String, refresh: String, phone: String) {
        write("access", access)
        write("refresh", refresh)
        write("phone", phone)
    }

    static func clear() {
        lock.lock(); cached = nil; lock.unlock()
        delete("access"); delete("refresh"); delete("phone")
    }

    // MARK: - Keychain

    private static func write(_ account: String, _ value: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        } else {
            var add = query
            add.merge(attrs) { _, new in new }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    private static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str
    }

    private static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// 设置页用的账号状态（登录 / 退出 / 短信码流程）。
/// 不标 @MainActor：同步层在后台读写凭据，UI 侧状态更新统一跳主线程。
final class WopanAccountStore: ObservableObject, @unchecked Sendable {
    static let shared = WopanAccountStore()

    @Published private(set) var phone: String
    @Published private(set) var isSignedIn: Bool
    @Published private(set) var busy = false
    @Published var lastError: String?

    private init() {
        phone = WopanCredentials.phone
        isSignedIn = WopanCredentials.hasToken
    }

    /// 第一步：手机号 + 密码。true = 需要短信验证码。
    func needsSMS(phone: String, password: String) async throws -> Bool {
        try await WopanCredentials.client().pcWebLogin(phone: phone, password: password)
    }

    /// 第二步：短信码换 token。
    @discardableResult
    func signIn(phone: String, password: String, smsCode: String) async throws -> WopanToken {
        await setBusy(true)
        defer { Task { await self.setBusy(false) } }
        do {
            let token = try await WopanCredentials.client().login(
                phone: phone, password: password, messageCode: smsCode)
            WopanCredentials.store(access: token.accessToken, refresh: token.refreshToken, phone: phone)
            await MainActor.run {
                self.phone = phone
                self.isSignedIn = true
                self.lastError = nil
            }
            return token
        } catch {
            await MainActor.run { self.lastError = error.localizedDescription }
            throw error
        }
    }

    func refresh() async {
        guard isSignedIn else { return }
        _ = try? await WopanCredentials.client().refreshToken()
    }

    func signOut() {
        WopanCredentials.clear()
        Task { @MainActor in
            self.phone = ""
            self.isSignedIn = false
        }
    }

    @MainActor
    private func setBusy(_ value: Bool) {
        busy = value
    }
}
