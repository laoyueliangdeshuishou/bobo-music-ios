import Foundation
import Security
import SwiftUI

/// 配对码（佬 2026-12-31 定）：设置里输一次存钥匙串，仓库/IPA
/// 不写任何凭证。仅佬 uid 的 library 路径请求带
/// X-Bobo-Library-Token 头；没存配对码就不带头，行为与此前
/// 一致。配对码本身由服务器侧生成、安全交付，不进聊天/代码。
enum PairingCodeStore {
    private static let keychainService = "bobo-music.library-pairing"
    private static let keychainAccount = "pairing-code"

    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
    }

    /// 已存配对码（无则 nil）。每次现读钥匙串，清除后立即生效，
    /// 不做内存缓存避免旧码残留。
    static func load() -> String? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess,
              let data = item as? Data,
              let code = String(data: data, encoding: .utf8),
              !code.isEmpty else { return nil }
        return code
    }

    static var hasCode: Bool { load() != nil }

    /// 写入钥匙串（AfterFirstUnlockThisDeviceOnly，与登录凭证
    /// 同级：不进设备备份）。返回是否存成功，失败不回退明文。
    @discardableResult
    static func save(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(keychainQuery as CFDictionary,
                                   attributes as CFDictionary)
        if status == errSecSuccess { return true }
        // 侧载重签后旧条目可能在别的 access group（与 Session
        // 同一处理）：Update 非 NotFound、Add Duplicate 时删后重加。
        var addQuery = keychainQuery
        for (key, value) in attributes { addQuery[key] = value }
        if status == errSecItemNotFound,
           SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess {
            return true
        }
        clear()
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func clear() {
        SecItemDelete(keychainQuery as CFDictionary)
    }

    /// 给请求加配对码头，门禁三重全过才加：
    /// ①当前登录 uid 是佬的 uid；②域名是 library 候选域名
    /// （网关/旧备用）；③路径在 /api/v1/library/ 下。
    /// 网易云/LRCLIB/其他域名请求绝不带头；没存配对码不带头。
    static func applyToken(to request: inout URLRequest) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              UserDefaults.standard.integer(forKey: "netease_uid")
                == LibrarySyncService.ownerUID,
              let host = url.host,
              LibrarySyncService.candidateBaseURLs
                .compactMap(\.host).contains(host),
              url.path.hasPrefix("/api/v1/library/"),
              let code = load() else { return }
        request.setValue(code, forHTTPHeaderField: "X-Bobo-Library-Token")
    }
}

/// 设置页「配对码」一行（佬已确认预览）：无解释文字。
/// 未配对：遮蔽输入 + 保存（空输入置灰）；已配对：绿色对勾
/// 「已配对」+ 固定 8 圆点 + 重新输入/清除；重新输入可取消。
struct PairingCodeSettingsRow: View {
    @State private var hasSaved = PairingCodeStore.hasCode
    @State private var editing = false
    @State private var input = ""
    @FocusState private var inputFocused: Bool

    private var trimmedInput: String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("配对码")
                    .font(.system(size: 15, weight: .medium))
                Spacer()
                if hasSaved && !editing {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 17))
                            .foregroundColor(
                                Color(red: 0.19, green: 0.82, blue: 0.35))
                        Text("已配对")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white.opacity(0.85))
                    }
                }
            }
            .frame(minHeight: 24)

            if hasSaved && !editing {
                HStack(spacing: 8) {
                    field {
                        Text("••••••••")
                            .font(.system(size: 15))
                            .kerning(4.8)
                            .foregroundColor(.white.opacity(0.85))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ghostButton("重新输入") { startEditing() }
                    ghostButton("清除") {
                        PairingCodeStore.clear()
                        hasSaved = false
                        editing = false
                        input = ""
                    }
                }
            } else {
                HStack(spacing: 8) {
                    field {
                        SecureField(
                            hasSaved ? "输入新配对码" : "输入配对码",
                            text: $input)
                            .font(.system(size: 16))
                            .foregroundColor(.white)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .submitLabel(.done)
                            .focused($inputFocused)
                            .onSubmit { save() }
                    }
                    if hasSaved {
                        ghostButton("取消") {
                            editing = false
                            input = ""
                            inputFocused = false
                        }
                    }
                    Button("保存") { save() }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(
                            trimmedInput.isEmpty
                                ? .white.opacity(0.45) : .black)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 42)
                        .background(
                            trimmedInput.isEmpty
                                ? Color.white.opacity(0.22) : Color.white,
                            in: Capsule())
                        .disabled(trimmedInput.isEmpty)
                }
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture {
            // 整块可点：未保存点任意处聚焦输入；已保存点遮蔽区
            // 重新输入（按钮自带点击，不受此手势影响）。
            if hasSaved && !editing {
                startEditing()
            } else if !inputFocused {
                inputFocused = true
            }
        }
        .onAppear { hasSaved = PairingCodeStore.hasCode }
    }

    private func field<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 12)
            .frame(minHeight: 42)
            .background(Color(red: 0.46, green: 0.46, blue: 0.5)
                .opacity(0.24), in: RoundedRectangle(cornerRadius: 10))
    }

    private func ghostButton(
        _ title: String, action: @escaping () -> Void
    ) -> some View {
        Button(title, action: action)
            .font(.system(size: 14, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .frame(minHeight: 42)
            .background(Color(red: 0.46, green: 0.46, blue: 0.5)
                .opacity(0.24), in: Capsule())
    }

    private func startEditing() {
        editing = true
        input = ""
        inputFocused = true
    }

    private func save() {
        guard !trimmedInput.isEmpty else { return }
        // 存钥匙串成功才切已配对态；失败留在输入态，不假装已存。
        guard PairingCodeStore.save(trimmedInput) else { return }
        input = ""
        editing = false
        hasSaved = true
        inputFocused = false
    }
}
