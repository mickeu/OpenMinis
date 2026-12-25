//
//  AvatarAutoLook.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-autolook] 头像媒体的读取入口（只读——不生成、不改 soul.icon）：
//  - 自传槽位视频：`motion/own-<mood>.*` → `motion/<mood>.*`（用户上传的 Clip）
//  - App 内置一套：`Resources/AvatarDefault/avatar-default-<mood>.{png,mov}`
//
//  以前这里的「按时间自动换装」（按时段调图模型生成新造型并把生成图写回 soul.icon）
//  已删：它会把用户自己给的头像顶掉，且不需要用户任何操作就会触发。
//

import SwiftUI
import UIKit

/// nanoMuse 的固定 5 个 State/姿态（`NanoMuseMood`）。
enum AvatarMood: String, CaseIterable {
    case idle, working, waiting, happy, error
}

extension Notification.Name {
    /// mood 图/视频文件落盘后发出（ChatNavAvatar、Soul 预览重读）。
    static let avatarMoodsChanged = Notification.Name("MinisAvatarMoodsChanged")
}

/// 头像媒体查找。所有函数只读文件，不写盘、不调模型。
@MainActor
enum AvatarAutoLook {
    private static var studioDir: URL {
        AIChatViewModel.minisMemoryPersistentDir
            .appendingPathComponent("AvatarStudio", isDirectory: true)
    }
    /// `motion/<mood>.mp4` 或 `.mov`（ProRes 4444 带 alpha 的透明视频）；没有返回 nil。
    /// [T-avatar-ownclip] 先看用户自己上传的 clip（nanoMuse OwnClip 同款，默认槽 = idle）：
    /// `motion/own-<mood>.*` → `motion/<mood>.*`。
    static var motionDir: URL { studioDir.appendingPathComponent("motion", isDirectory: true) }

    static func motionVideo(_ mood: AvatarMood) -> URL? {
        for name in ["own-" + mood.rawValue, mood.rawValue] {
            for ext in ["mp4", "mov", "m4v"] {
                let url = motionDir.appendingPathComponent(name + "." + ext)
                if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
                   size.intValue > 0 { return url }
            }
        }
        return nil
    }

    /// App 内置的一套默认头像（`Resources/AvatarDefault/avatar-default-<mood>.*`）：
    /// 用户没自己传过 clip 时，聊天页大头像也有完整 5 态（透明 PNG + HEVC 透明循环视频）。
    static func bundledMoodImage(_ mood: AvatarMood) -> UIImage? {
        guard let url = Bundle.main.url(forResource: "avatar-default-" + mood.rawValue, withExtension: "png") else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    static func bundledMotionVideo(_ mood: AvatarMood) -> URL? {
        Bundle.main.url(forResource: "avatar-default-" + mood.rawValue, withExtension: "mov")
    }
}
