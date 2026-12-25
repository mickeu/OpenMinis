//
//  AvatarStudioView.swift
//  Minis - settings
//
//  [T-avatar-ownclip] 头像工作室：你自己的视频（照 nanoMuse 的 OwnClip / NanoMuseOwnClip.swift）。
//  6 个槽位：默认（与待命 Idle 共用一套，落同一份 `own-idle`）+ 5 个 mood（idle / working / waiting / happy / error）。
//  规则同 nanoMuse：MP4 / MOV / M4V、H.264 或 HEVC、≤ 15 秒、≤ 30 MB、静音循环播放。
//  文件只落本机 `memory/AvatarStudio/motion/own-<mood>.{mp4,mov}`，
//  不上云、不同步；查找顺序见 AvatarAutoLook.motionVideo（own-<mood> → 自动生成 → 内置）。
//

import AVFoundation
import CoreTransferable
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 槽位

enum AvatarOwnClipSlot: String, CaseIterable, Identifiable {
    case `default`, idle, working, waiting, happy, error

    var id: String { rawValue }

    var title: String {
        switch self {
        case .default: return AppLocalized("Default")
        case .idle: return AppLocalized("Idle")
        case .working: return AppLocalized("Working")
        case .waiting: return AppLocalized("Waiting")
        case .happy: return AppLocalized("Done")
        case .error: return AppLocalized("Error")
        }
    }

    /// 默认槽 = 待命（idle）那一套：两个入口共用同一份 `own-idle.*`（内置/自动生成也按 idle 走）。
    var mood: AvatarMood {
        switch self {
        case .default, .idle: return .idle
        case .working: return .working
        case .waiting: return .waiting
        case .happy: return .happy
        case .error: return .error
        }
    }
}

// MARK: - 校验 / 落盘

enum AvatarOwnClipError: LocalizedError {
    case format
    case tooLong
    case tooLarge
    case unreadable

    var errorDescription: String? {
        switch self {
        case .format:
            return AppLocalized("MP4, MOV or M4V with H.264 or HEVC video only")
        case .tooLong:
            return AppLocalized("The clip is longer than 15 seconds")
        case .tooLarge:
            return AppLocalized("The clip is larger than 30 MB")
        case .unreadable:
            return AppLocalized("The video could not be read")
        }
    }
}

@MainActor
enum AvatarOwnClipStore {
    static let maxSeconds: Double = 15
    static let maxBytes: Int64 = 30 * 1024 * 1024
    /// H.264 (avc1 / avc3) 与 HEVC (hvc1 / hev1)，与 nanoMuse 的 NanoMuseOwnClip.codecs 一致。
    static let codecs: Set<String> = ["avc1", "avc3", "hvc1", "hev1"]
    static let extents: Set<String> = ["mp4", "mov", "m4v"]

    private static var dir: URL { AvatarAutoLook.motionDir }

    static func baseName(_ slot: AvatarOwnClipSlot) -> String { "own-" + slot.mood.rawValue }

    static func fileURL(_ slot: AvatarOwnClipSlot) -> URL? {
        let base = baseName(slot)
        for ext in ["mp4", "mov", "m4v"] {
            let url = dir.appendingPathComponent(base + "." + ext)
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
               size.intValue > 0 { return url }
        }
        return nil
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }

    /// 校验（格式 → 时长 → 体积，nanoMuse `check()` 的顺序）后把 source 拷进 motion/。
    /// 用 async load（`load(.isPlayable)` / `loadTracks` / `load(.formatDescriptions)`）：
    /// 拿到的是类型化的 `CMFormatDescription`，不用强转；损坏/未下载完的文件也在这里被挡下。
    /// @MainActor：`await` 之后仍回主线程发 `.avatarMoodsChanged`（否则 nonisolated async 在全局执行器上
    /// 投递通知，ChatNavAvatar 的 @State 会从后台线程被改）。
    @MainActor
    static func install(from source: URL, slot: AvatarOwnClipSlot) async throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let ext = source.pathExtension.lowercased()
        guard extents.contains(ext) else { throw AvatarOwnClipError.format }

        let asset = AVURLAsset(url: source)
        guard (try? await asset.load(.isPlayable)) == true else { throw AvatarOwnClipError.format }
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard let track = tracks.first,
              let desc = (try? await track.load(.formatDescriptions))?.first else { throw AvatarOwnClipError.format }
        let code = fourCC(CMFormatDescriptionGetMediaSubType(desc))
        guard codecs.contains(code) else { throw AvatarOwnClipError.format }

        let cm = try? await asset.load(.duration)
        let seconds = cm.map { CMTimeGetSeconds($0) } ?? .nan
        guard seconds.isFinite, seconds > 0 else { throw AvatarOwnClipError.unreadable }
        if seconds > maxSeconds + 0.05 { throw AvatarOwnClipError.tooLong }

        let bytes = ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size] as? NSNumber)?.int64Value ?? 0
        if bytes > maxBytes { throw AvatarOwnClipError.tooLarge }

        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // 可回滚替换：先拷临时文件 → 旧文件挪去备份 → 新文件挪到位 → 成功才删备份；
        // 任何一步失败都把旧文件还原，不会把用户原来的 clip 弄丢。
        let name = baseName(slot) + "." + ext
        let dst = dir.appendingPathComponent(name)
        let tmp = dir.appendingPathComponent(name + "." + UUID().uuidString + ".tmp")
        try fm.copyItem(at: source, to: tmp)
        let backup = dir.appendingPathComponent(name + "." + UUID().uuidString + ".bak")
        let hadOld = fm.fileExists(atPath: dst.path)
        if hadOld { try fm.moveItem(at: dst, to: backup) }
        do {
            try fm.moveItem(at: tmp, to: dst)
        } catch {
            // 还原旧片；还原成功就把 .bak 清掉（失败则留着 .bak 供手动找回）
            var restored = !hadOld
            if hadOld, (try? fm.moveItem(at: backup, to: dst)) != nil { restored = true }
            try? fm.removeItem(at: tmp)
            if restored { try? fm.removeItem(at: backup) }
            throw error
        }
        if hadOld { try? fm.removeItem(at: backup) }
        // 旧文件若是别的扩展名（例如 old own-idle.mov → new own-idle.mp4），一并清掉
        for other in extents where other != ext {
            let url = dir.appendingPathComponent(baseName(slot) + "." + other)
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        }
        NotificationCenter.default.post(name: .avatarMoodsChanged, object: nil)
    }

    static func remove(_ slot: AvatarOwnClipSlot) {
        let fm = FileManager.default
        for ext in extents {
            let url = dir.appendingPathComponent(baseName(slot) + "." + ext)
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        }
    }
}

// MARK: - 相册选择：把 PhotosPicker 给的视频拷成临时文件

struct AvatarOwnClipMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "." + ext)
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: received.file, to: dst)
            return AvatarOwnClipMovie(url: dst)
        }
    }
}

// MARK: - 界面

struct AvatarStudioView: View {
    @AppStorage("minis.avatar.headerSize") private var headerSize: Double = ChatAvatarSize.extraLarge.rawValue
    @State private var files: [AvatarOwnClipSlot: URL] = [:]
    @State private var errorMessage: String?
    @State private var importing = false
    @State private var photoSlot: AvatarOwnClipSlot?
    @State private var photoItem: PhotosPickerItem?
    @State private var showPhotoPicker = false
    @State private var fileSlot: AvatarOwnClipSlot?
    @State private var showFileImporter = false

    var body: some View {
        Form {
            Section {
                Picker(AppLocalized("Avatar size"), selection: $headerSize) {
                    ForEach(ChatAvatarSize.allCases) { size in
                        Text(size.label).tag(size.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text(AppLocalized("Avatar size"))
            } footer: {
                Text(AppLocalized("How big the face is at the top of the chat."))
            }

            Section {
                ForEach(AvatarOwnClipSlot.allCases) { slot in
                    row(slot)
                }
            } header: {
                Text(AppLocalized("Your own clip"))
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(AppLocalized("Default shares the Idle clip: a short video of yours plays when the avatar is at rest. MP4, MOV or M4V with H.264 or HEVC video, up to 15 seconds and 30 MB; it plays muted in a loop."))
                    Text(AppLocalized("The clip stays on this phone. It is not uploaded to the cloud or synced to your other devices."))
                }
            }

            if importing {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(AppLocalized("Importing…")).foregroundStyle(.secondary)
                    }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(AppLocalized("Avatar Studio"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .videos)
        .onChange(of: photoItem) { item in
            guard let item, let slot = photoSlot, !importing else { return }
            Task { await importPicked(item, slot: slot) }
        }
        .sheet(isPresented: $showFileImporter) {
            #if os(iOS)
            MinisDocumentPicker(contentTypes: Self.fileTypes) { result in
                showFileImporter = false
                guard let slot = fileSlot else { return }
                switch result {
                case .success(let urls):
                    fileSlot = nil
                    guard !importing, let url = urls.first else { return }
                    Task { await importFile(url, slot: slot) }
                case .failure(let error):
                    fileSlot = nil
                    // 用户在「文件」选择器点取消也会走 .failure(NSUserCancelledError)：不算错误。
                    let ns = error as NSError
                    if ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError { return }
                    errorMessage = error.localizedDescription
                }
            }
            #else
            EmptyView()
            #endif
        }
    }

    /// nanoMuse 的 containers：MP4 / MOV / M4V。
    private static var fileTypes: [UTType] {
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie]
        if let m4v = UTType(filenameExtension: "m4v") { types.append(m4v) }
        return types
    }

    private func row(_ slot: AvatarOwnClipSlot) -> some View {
        HStack(spacing: 12) {
            Text(slot.title)
            Spacer(minLength: 8)
            if files[slot] != nil {
                Button(AppLocalized("Remove"), role: .destructive) { remove(slot) }
                    .buttonStyle(.borderless)
                Button(AppLocalized("Replace the clip")) { chooseFromPhotos(slot) }
                    .buttonStyle(.borderless)
            } else {
                Button(AppLocalized("Choose a clip")) { chooseFromPhotos(slot) }
                    .buttonStyle(.borderless)
            }
            Button(AppLocalized("Files")) { chooseFromFiles(slot) }
                .buttonStyle(.borderless)
        }
        // 导入进行中整行不可点：防止并发导入（同槽位的 .tmp / remove 会互相踩）。
        .allowsHitTesting(!importing)
    }

    // MARK: - Actions

    private func reload() {
        var map: [AvatarOwnClipSlot: URL] = [:]
        for slot in AvatarOwnClipSlot.allCases {
            if let url = AvatarOwnClipStore.fileURL(slot) { map[slot] = url }
        }
        if map != files { files = map }
    }

    private func chooseFromPhotos(_ slot: AvatarOwnClipSlot) {
        photoSlot = slot
        photoItem = nil
        showPhotoPicker = true
    }

    private func chooseFromFiles(_ slot: AvatarOwnClipSlot) {
        fileSlot = slot
        showFileImporter = true
    }

    private func remove(_ slot: AvatarOwnClipSlot) {
        AvatarOwnClipStore.remove(slot)
        errorMessage = nil
        reload()
        NotificationCenter.default.post(name: .avatarMoodsChanged, object: nil)
    }

    @MainActor
    private func importPicked(_ item: PhotosPickerItem, slot: AvatarOwnClipSlot) async {
        guard !importing else { return }
        importing = true
        errorMessage = nil
        defer {
            importing = false
            photoItem = nil
            if photoSlot == slot { photoSlot = nil }
        }
        // 校验失败（超长/超体积/格式不对）也会走到 catch：临时拷贝必须在两种出口都删掉，
        // 不能只在 install 成功后删，否则每次失败都在 tmp 里留一份原片。
        var tempURL: URL?
        defer { if let u = tempURL { try? FileManager.default.removeItem(at: u) } }
        do {
            guard let movie = try await item.loadTransferable(type: AvatarOwnClipMovie.self) else {
                throw AvatarOwnClipError.unreadable
            }
            tempURL = movie.url
            try await AvatarOwnClipStore.install(from: movie.url, slot: slot)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func importFile(_ url: URL, slot: AvatarOwnClipSlot) async {
        guard !importing else { return }
        importing = true
        errorMessage = nil
        defer { importing = false }
        do {
            try await AvatarOwnClipStore.install(from: url, slot: slot)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
