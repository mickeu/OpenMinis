//
//  ChatNavAvatar.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-nav] 会话页左上角的动态头像，占用原来系统返回键的位置：
//  - 点它改名（UIAlertController 写 SOUL.md 的 name，SoulStore.save → .soulMdChanged）
//  - 显示两层换装结果（[T-avatar-autolook]）：
//      look（时段造型）→ `soul.icon`（idle 待命图，透明底）
//      mood（状态姿态）→ `memory/AvatarStudio/moods/<mood>.png`
//        error   报错（vm.errorMessage != nil）
//        waiting 等用户回答（UserAskCenter 有本会话 pending ask）
//        working agent 处理中（vm.isProcessing）
//        happy   刚处理完 8 秒
//        idle    默认，回退 soul.icon
//    所有切图都走 spring 缩放 + 淡入过渡
//  - 隐藏返回键后保留右滑返回：ChatInteractivePopEnabler 重挂
//    interactivePopGestureRecognizer。
//

import Combine
import SwiftUI
import UIKit

struct ChatNavAvatar: View {
    @EnvironmentObject private var vm: AIChatViewModel
    @ObservedObject private var asks = UserAskCenter.shared
    @State private var icon: String = SoulMetadata.default.icon
    @State private var name: String = ""
    @State private var appeared = false
    @State private var mood: AvatarMood = .idle
    @State private var moodImage: UIImage?
    @State private var motionURL: URL?
    @State private var happyUntil = Date.distantPast

    private let tick = Timer.publish(every: 300, on: .main, in: .common).autoconnect()
    private let second = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Button(action: renameTapped) {
            Group {
                if let motionURL {
                    AvatarMotionView(url: motionURL)
                        .id("motion-" + mood.rawValue)
                } else if let moodImage {
                    Image(uiImage: moodImage)
                        .resizable()
                        .scaledToFit()
                        .id("mood-" + mood.rawValue)
                } else {
                    SoulIconView(icon: icon, size: 28, cornerRadius: 7)
                        .id("icon-" + icon)
                }
            }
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
            refreshMood(animated: false)
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) { appeared = true }
            AvatarAutoLook.shared.checkIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            withAnimation(.spring(response: 0.55, dampingFraction: 0.8)) {
                reload()
                refreshMood(animated: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .avatarMoodsChanged)) { _ in
            refreshMood(animated: true)
        }
        .onReceive(tick) { _ in
            AvatarAutoLook.shared.checkIfNeeded()
        }
        .onReceive(second) { _ in
            if happyUntil != .distantPast, happyUntil <= Date() {
                happyUntil = .distantPast
                refreshMood(animated: true)
            }
        }
        .onChange(of: vm.isProcessing) { processing in
            if !processing { happyUntil = Date().addingTimeInterval(8) }
            refreshMood(animated: true)
        }
        .onChange(of: vm.errorMessage) { _ in refreshMood(animated: true) }
        .onChange(of: asks.asks.count) { _ in refreshMood(animated: true) }
    }

    // MARK: - 状态 → mood

    private func computeMood() -> AvatarMood {
        if vm.errorMessage != nil { return .error }
        if !asks.pendingAsks(inSession: vm.sessionId ?? "").isEmpty { return .waiting }
        if vm.isProcessing { return .working }
        if happyUntil > Date() { return .happy }
        return .idle
    }

    private func refreshMood(animated: Bool) {
        let next = computeMood()
        let video = AvatarAutoLook.motionVideo(next)
        let image: UIImage? = next == .idle ? nil : AvatarAutoLook.moodImage(next)
        // 该 mood 既没有视频也没有姿态图 → 回退 idle（视频或 soul.icon）
        let resolved: AvatarMood = (next != .idle && video == nil && image == nil) ? .idle : next
        let finalVideo = resolved == next ? video : AvatarAutoLook.motionVideo(.idle)
        let finalImage: UIImage? = resolved == next ? image : nil
        let apply = {
            self.mood = resolved
            self.motionURL = finalVideo
            self.moodImage = finalImage
        }
        if animated {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.78)) { apply() }
        } else {
            apply()
        }
    }

    private func reload() {
        let meta = SoulStore.cachedMetadata
        if icon != meta.icon { icon = meta.icon }
        name = meta.name
    }

    // MARK: - 改名

    /// toolbar item 里挂 SwiftUI `.alert` 不保证能弹（尤其 iOS 16 bar 项），
    /// 直接对顶层 VC present UIAlertController。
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
