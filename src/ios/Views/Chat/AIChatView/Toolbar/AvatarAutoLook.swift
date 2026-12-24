//
//  AvatarAutoLook.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-autolook] 按时间自动换装（自签包没有天气权限，所以只按时段）。
//  每个时段（早/午/晚/深夜）生成一次新 look：
//    - 模型：agent loop 里带 image_output 的模型；当前头像是图片时优先带
//      image_input 的（真实照片走图生图，保持同一个人，只换装/换姿态）
//    - 姿态：站立 / 坐下 / 工作带电脑，按时段轮换，全套三种都有
//    - 生成后用 Vision 前景实例蒙版抠出透明底 PNG（iOS 17+，失败退回原图）
//    - 经 SoulIconImage.encode 写回 soul.icon（SoulStore.save → .soulMdChanged）
//  触发点：ChatNavAvatar onAppear / 5 分钟定时器 / 前台回来。
//

import SwiftUI
import UIKit
import Vision
import CoreImage

@MainActor
final class AvatarAutoLook: ObservableObject {
    static let shared = AvatarAutoLook()

    @Published private(set) var isWorking = false
    @Published private(set) var lastError: String?

    private let dir = AIChatViewModel.minisMemoryPersistentDir
        .appendingPathComponent("AvatarStudio", isDirectory: true)
    private var stateURL: URL { dir.appendingPathComponent("state.json") }
    private var looksDir: URL { dir.appendingPathComponent("looks", isDirectory: true) }

    struct State: Codable {
        var lastSlotKey: String?
        var lastChangeAt: Date?
        var lastPrompt: String?
    }

    struct Slot {
        let key: String
        let pose: String
        let theme: String
    }

    enum AvatarLookError: LocalizedError {
        case noImageModel
        case generationFailed(String)
        case unreadable

        var errorDescription: String? {
            switch self {
            case .noImageModel:
                return AppLocalized("No image model in Agent Loop")
            case .generationFailed(let m):
                return m
            case .unreadable:
                return AppLocalized("Couldn't read the generated image")
            }
        }
    }

    // MARK: - 时段 + 姿态

    static func currentSlot(now: Date = Date(), calendar: Calendar = .current) -> Slot {
        let c = calendar.dateComponents([.year, .month, .day, .hour], from: now)
        let hour = c.hour ?? 12
        let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        let kind: String
        let pose: String
        let theme: String
        switch hour {
        case 5..<11:
            kind = "morning"
            pose = "站立"
            theme = "清晨出门的站立造型：浅色外套、清爽配饰，晨光气色"
        case 11..<17:
            kind = "afternoon"
            pose = "坐下"
            theme = "午后休闲的坐姿造型：放松的日常穿搭，明亮舒适"
        case 17..<22:
            kind = "evening"
            pose = "工作带电脑"
            theme = "傍晚工作的造型：坐在桌前、面前一台笔记本电脑，专注的办公穿搭"
        default:
            kind = "night"
            pose = "坐下"
            theme = "深夜居家的坐姿造型：舒适的家居服，温柔的夜灯氛围"
        }
        return Slot(key: day + "-" + kind, pose: pose, theme: theme)
    }

    // MARK: - 状态

    func loadState() -> State {
        guard let data = try? Data(contentsOf: stateURL),
              let s = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return s
    }

    private func saveState(_ s: State) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(s) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    // MARK: - 入口

    /// 会话页出现 / 定时器 / 前台回来自动调用；当前时段已经换过就直接返回。
    func checkIfNeeded() {
        guard !isWorking else { return }
        let slot = Self.currentSlot()
        guard loadState().lastSlotKey != slot.key else { return }
        start(slot: slot)
    }

    private func start(slot: Slot) {
        isWorking = true
        lastError = nil
        Task { @MainActor in
            defer { isWorking = false }
            do {
                let png = try await Self.generateLookPNG(
                    theme: slot.theme,
                    reference: Self.currentIconPNG(),
                    destination: looksDir
                )
                let transparent = Self.removingBackground(png) ?? png
                guard let image = UIImage(data: transparent) else { throw AvatarLookError.unreadable }
                let dataURI: String
                switch SoulIconImage.encode(image) {
                case .success(let s): dataURI = s
                case .failure: throw AvatarLookError.unreadable
                }
                var file = SoulStore.load() ?? SoulFile(metadata: .default, body: "")
                file.metadata.icon = dataURI
                try SoulStore.save(file)
                var st = loadState()
                st.lastSlotKey = slot.key
                st.lastChangeAt = Date()
                st.lastPrompt = slot.theme
                saveState(st)
                MinisToast.show(AppLocalized("Changed look"))
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    private static func currentIconPNG() -> Data? {
        SoulIconImage.pngData(from: SoulStore.cachedMetadata.icon)
    }

    // MARK: - 生成

    private static func generateLookPNG(theme: String, reference: Data?, destination: URL) async throws -> Data {
        let store = ProviderConfigStore.shared
        let entries = store.resolvedAgentLoopEntries.filter {
            $0.model.capabilities.supportedModalities.contains(.imageOutput)
        }
        guard !entries.isEmpty else { throw AvatarLookError.noImageModel }
        let editable = entries.filter {
            $0.model.capabilities.supportedModalities.contains(.imageInput)
        }
        let entry: ModelEntry
        if reference != nil, let e = editable.first {
            entry = e
        } else if let e = entries.first {
            entry = e
        } else {
            throw AvatarLookError.noImageModel
        }

        let usesReference = reference != nil
            && entry.model.capabilities.supportedModalities.contains(.imageInput)

        let prompt: String
        if usesReference {
            prompt = "以这张图片里的主体为唯一角色（脸、发型、体型保持完全一致，不要换成别人），"
                + "只更换服装和配饰并摆出指定姿态：\(theme)。"
                + "纯透明背景，无场景、无地面、无投影、无文字，角色居中，抠图贴纸风格，1:1 正方形。"
        } else {
            prompt = "\(theme)。单个角色居中，纯透明背景（alpha 透明、无场景、无投影、无文字），"
                + "贴纸抠图风格，1:1 正方形。"
        }

        var message: [String: Any] = ["role": "user"]
        if usesReference, let reference {
            message["content"] = [
                ["type": "text", "text": prompt],
                ["type": "image_url",
                 "image_url": ["url": "data:image/png;base64," + reference.base64EncodedString()]]
            ] as [[String: Any]]
        } else {
            message["content"] = prompt
        }
        let payload: [String: Any] = [
            "messages": [message],
            "generation_config": ["aspect_ratio": "1:1", "image_size": "1K",
                                  "size": "1024x1024", "n": 1]
        ]
        let json = String(data: try JSONSerialization.data(withJSONObject: payload),
                          encoding: .utf8) ?? ""

        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let outURL = destination.appendingPathComponent(UUID().uuidString + ".png")
        let providerLabel = store.instance(for: entry.providerInstanceId)?.label

        let result: [String: Any] = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
            ModelUseOffloadBridge.runModel(
                idOrName: entry.model.id,
                providerFilter: providerLabel,
                inputJSON: json,
                systemPrompt: nil,
                maxTokens: 1024,
                temperature: 1.0,
                outputHostPath: outURL.path,
                streamFd: -1,
                fsContext: 0
            ) { dict, error in
                if let dict {
                    cont.resume(returning: dict)
                } else {
                    cont.resume(throwing: AvatarLookError.generationFailed(error ?? "unknown"))
                }
            }
        }
        if let data = try? Data(contentsOf: outURL), !data.isEmpty { return data }
        throw AvatarLookError.generationFailed(
            (result["error"] as? String) ?? "no output file")
    }

    // MARK: - 透明背景

    /// iOS 17+ Vision 前景实例蒙版 → 透明底 PNG；失败返回 nil（调用方退回原图）。
    private static func removingBackground(_ png: Data) -> Data? {
        guard #available(iOS 17.0, *) else { return nil }
        guard let ui = UIImage(data: png), let cg = ui.cgImage else { return nil }
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        do { try handler.perform([request]) } catch { return nil }
        guard let observation = request.results?.first,
              let buffer = try? observation.generateMaskedImage(
                  ofInstances: observation.allInstances,
                  from: handler,
                  croppedToInstancesExtent: true) else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        let context = CIContext(options: nil)
        guard let out = context.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: out).pngData()
    }
}
