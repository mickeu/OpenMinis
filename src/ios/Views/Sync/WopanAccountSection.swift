import SwiftUI

/// 联通云盘（沃盘）账号登录区。自签包没有 iCloud entitlement，
/// 云同步的凭据来源从这里取代 Apple ID。
struct WopanAccountSection: View {
    @ObservedObject private var store = WopanAccountStore.shared

    @State private var phone = ""
    @State private var password = ""
    @State private var sms = ""
    @State private var needSMS = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section {
            if store.isSignedIn {
                LabeledContent("已登录") {
                    Text(maskPhone(store.phone)).foregroundStyle(.secondary)
                }
                Button("退出登录", role: .destructive) {
                    store.signOut()
                    needSMS = false
                    sms = ""
                }
            } else if needSMS {
                TextField("短信验证码", text: $sms)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                Button {
                    Task { await submitSMS() }
                } label: {
                    HStack {
                        Text("登录")
                        if busy { Spacer(); ProgressView() }
                    }
                }
                .disabled(busy || sms.isEmpty)
                Button("重新填写账号") {
                    needSMS = false
                    sms = ""
                    error = nil
                }
                .font(.caption)
            } else {
                TextField("手机号", text: $phone)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                SecureField("云盘密码", text: $password)
                    .textContentType(.password)
                Button {
                    Task { await submitCredentials() }
                } label: {
                    HStack {
                        Text("继续")
                        if busy { Spacer(); ProgressView() }
                    }
                }
                .disabled(busy || phone.isEmpty || password.isEmpty)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("联通云盘账号")
        } footer: {
            Text(needSMS
                 ? "联通云盘会给这个手机号发一条登录验证码。"
                 : "同步数据存在云盘 minis-sync/ 目录；token 只保存在本机 Keychain。")
                .font(.caption)
        }
    }

    // MARK: - 动作

    private func submitCredentials() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let needsCode = try await store.needsSMS(phone: phone, password: password)
            if needsCode {
                needSMS = true
            } else {
                // 账号不需要短信码时直接走登录（兼容旧账号）。
                try await store.signIn(phone: phone, password: password, smsCode: "")
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func submitSMS() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await store.signIn(phone: phone, password: password, smsCode: sms)
            sms = ""
            needSMS = false
            password = ""
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func maskPhone(_ p: String) -> String {
        guard p.count >= 7 else { return p }
        let head = p.prefix(3)
        let tail = p.suffix(4)
        return "\(head)****\(tail)"
    }
}