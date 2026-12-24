//
//  ChatNavAvatar.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-nav] 会话页左上角的动态头像，占用原来系统返回键的位置：
//  - 点头像弹改名（写 SOUL.md 的 name，走 SoulStore.save，.soulMdChanged 全页刷新）
//  - `soul.icon` 变化（自动换装 / 设置里换头像）时用 spring 缩放 + 淡入切换
//  - 隐藏返回键后保留右滑返回：ChatInteractivePopEnabler 重新挂上
//    interactivePopGestureRecognizer（系统回退手势在 navigationBarBackButtonHidden
//    之后默认失效）。
//

import Combine
import SwiftUI
import UIKit

struct ChatNavAvatar: View {
    @State private var icon: String = SoulMetadata.default.icon
    @State private var name: String = ""
    @State private var appeared = false

    private let tick = Timer.publish(every: 300, on: .main, in: .common).autoconnect()

    var body: some View {
        Button(action: renameTapped) {
            SoulIconView(icon: icon, size: 28, cornerRadius: 7)
                .id(icon)
                .transition(.asymmetric(
                    insertion: .scale(scale: 1.18).combined(with: .opacity),
                    removal: .opacity
                ))
                .frame(width: 34, height: 34)
                .scaleEffect(appeared ? 1 : 0.6)
                .opacity(appeared ? 1 : 0)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLocalized("Change name"))
        .onAppear {
            reload()
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) { appeared = true }
            AvatarAutoLook.shared.checkIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            withAnimation(.spring(response: 0.55, dampingFraction: 0.8)) { reload() }
        }
        .onReceive(tick) { _ in
            AvatarAutoLook.shared.checkIfNeeded()
        }
    }

    private func reload() {
        let meta = SoulStore.cachedMetadata
        if icon != meta.icon { icon = meta.icon }
        name = meta.name
    }

    /// [T-avatar-nav] 改名弹窗用 UIAlertController：toolbar item 里挂 SwiftUI
    /// .alert 在 bar 项上不保证能弹出，直接 present 到顶层 VC 稳。
    private func renameTapped() {
        guard let presenter = Self.topPresenter() else { return }
        let alert = UIAlertController(title: AppLocalized("Change name"), message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = name
            field.placeholder = AppLocalized("Name")
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: AppLocalized("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: AppLocalized("Save"), style: .default) { [weak alert] _ in
            self.saveName(alert?.textFields?.first?.text ?? "")
        })
        presenter.present(alert, animated: true)
    }

    private func saveName(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != name else { return }
        var file = SoulStore.load() ?? SoulFile(metadata: .default, body: "")
        file.metadata.name = trimmed
        do {
            try SoulStore.save(file)
            name = trimmed
        } catch {
            MinisToast.show(error.localizedDescription,
                            systemImage: "exclamationmark.triangle.fill")
        }
    }

    private static func topPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow
            ?? scenes.first?.keyWindow
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

#if os(iOS)
/// [T-avatar-nav] 隐藏系统返回键（navigationBarBackButtonHidden）后，
/// `interactivePopGestureRecognizer` 默认处于禁用状态。本视图在同一 responder
/// 链上找到 UINavigationController，给它挂一个自己的 delegate 重新启用右滑返回；
/// 只在栈深 > 1 时放行（根页不放行，避免 root 上误触发）。
struct ChatInteractivePopEnabler: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { EnablerView() }
    func updateUIView(_ uiView: UIView, context: Context) {}

    final class EnablerView: UIView {
        private let popDelegate = PopDelegate()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, let nav = findNav() else { return }
            popDelegate.nav = nav
            if nav.interactivePopGestureRecognizer?.delegate !== popDelegate {
                nav.interactivePopGestureRecognizer?.delegate = popDelegate
            }
            nav.interactivePopGestureRecognizer?.isEnabled = true
        }

        private func findNav() -> UINavigationController? {
            var responder: UIResponder? = self
            while let r = responder {
                if let nav = r as? UINavigationController { return nav }
                responder = r.next
            }
            return nil
        }
    }

    final class PopDelegate: NSObject, UIGestureRecognizerDelegate {
        weak var nav: UINavigationController?

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (nav?.viewControllers.count ?? 0) > 1
        }
    }
}
#endif
