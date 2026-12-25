//
//  ChatBigFaceHeader.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-bigface] 会话页顶部居中的大头像（照 nanoMuse 的 NanoMuseMuseHeader）：
//  圆形、不带名字，直径默认 76pt，可在 Avatar Studio 里选 44 / 56 / 66 / 76。
//  挂在 topBanners 的安全区顶，消息列表从它下面开始。
//

import SwiftUI

/// 头像直径档位（nanoMuse `NanoMuseAvatarSize`：Small 44 / Medium 56 / Large 66 / Extra large 76）。
enum ChatAvatarSize: Double, CaseIterable, Identifiable {
    case small = 44
    case medium = 56
    case large = 66
    case extraLarge = 76

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .small: return AppLocalized("Small")
        case .medium: return AppLocalized("Medium")
        case .large: return AppLocalized("Large")
        case .extraLarge: return AppLocalized("Extra large")
        }
    }
}

/// 大头像与外部（PendingAskJump 浮钮定位）共用的几何量。
enum ChatBigFaceMetrics {
    /// 头部整体上移进导航栏的量（头像贴到灵动岛下沿）。
    static let topOverlap: CGFloat = 40
    static let bottomPadding: CGFloat = 6
}

struct ChatBigFaceHeader: View {
    /// 默认 Extra large = 76（与 nanoMuse 一致）。存 UserDefaults，Avatar Studio 的「Avatar size」可改。
    @AppStorage("minis.avatar.headerSize") private var headerSize: Double = ChatAvatarSize.extraLarge.rawValue

    /// UserDefaults 里可能是旧值/脏值（0、负数、NaN 之类）：只认四个合法档位，其余回落 76。
    private var resolvedSize: CGFloat {
        CGFloat((ChatAvatarSize(rawValue: headerSize) ?? .extraLarge).rawValue)
    }

    var body: some View {
        ChatNavAvatar(size: resolvedSize)
            .frame(maxWidth: .infinity)
            // 贴到灵动岛下方：上移进导航栏区域。
            .padding(.top, -ChatBigFaceMetrics.topOverlap)
            .padding(.bottom, ChatBigFaceMetrics.bottomPadding)
    }
}
