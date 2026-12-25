//
//  AvatarAutoLook.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-autolook] 两层换装（Muse 的时间轴 × nanoMuse 的 mood 轴）：
//  - 时间轴（look / 穿什么）：按时段（早/午/晚/深夜）生成新 look，整套服装/配饰主题随时段变。
//    自签包没有天气权限，所以只按时间（用户确认：只能按时间换装）。
//  - mood 轴（姿态 / 什么动作）：每个 look 生成 5 张工作姿态图
//    idle 待命 / working 戴耳机坐电脑前工作 / waiting 水晶球等待 /
//    happy 抱星星开心 / error 流汗抱歉（nanoMuse 的固定 5 态，prompt 同一套）。
//    ChatNavAvatar 按会话状态（vm.isProcessing / 等用户回答 / 报错 / 刚完成）切图。
//  生成：agent loop 里 image_output 模型；当前头像是图片时优先 image_input 的
//  （真实照片走图生图，保持同一个人只换装/换姿势）。生成后用 Vision 前景蒙版抠透明底 PNG。
//  落盘：memory/AvatarStudio/state.json，moods/<mood>.png；idle 经 SoulIconImage.encode
//  写回 soul.icon（SoulStore.save → .soulMdChanged）。
//

import SwiftUI
import UIKit
import Vision
import CoreImage

/// nanoMuse 的固定 5 个 State/姿态（`NanoMuseMood`）。
enum AvatarMood: String, CaseIterable {
    case idle, working, waiting, happy, error
}

extension Notification.Name {
    /// 新 look 的各 mood 姿态图落盘后发出（ChatNavAvatar 重读）。
    static let avatarMoodsChanged = Notification.Name("MinisAvatarMoodsChanged")
}

@MainActor
final class AvatarAutoLook: ObservableObject {
    static let shared = AvatarAutoLook()

    @Published private(set) var isWorking = false
    @Published private(set) var lastError: String?

    private static var studioDir: URL {
        AIChatViewModel.minisMemoryPersistentDir
            .appendingPathComponent("AvatarStudio", isDirectory: true)
    }
    private static var moodsDir: URL { studioDir.appendingPathComponent("moods", isDirectory: true) }
    private var stateURL: URL { Self.studioDir.appendingPathComponent("state.json") }
    private var looksDir: URL { Self.studioDir.appendingPathComponent("looks", isDirectory: true) }

    struct State: Codable {
        var lastSlotKey: String?
        /// 姿态图（working/waiting/happy/error）已换到同一时段的记号：
        /// 只有两者都等于当前 slot 才算这个时段换装完成；生成中途被杀下一次会补做。
        var moodsSlotKey: String?
        var lastChangeAt: Date?
        var lastPrompt: String?
        /// 失败退避：同一时段失败后 30 分钟内不再重试（否则每 5 分钟的 tick 会反复发真实请求）。
        var lastFailureKey: String?
        var lastFailureAt: Date?
    }

    struct Slot {
        let key: String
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

    // MARK: - 时间轴（look）

    static func currentSlot(now: Date = Date(), calendar: Calendar = .current) -> Slot {
        let c = calendar.dateComponents([.year, .month, .day, .hour], from: now)
        let hour = c.hour ?? 12
        // 0–4 点仍属前一晚的 night 槽：key 用前一天日期，跨零点不会再换一次同一套深夜造型。
        let dayBase = hour < 5 ? (calendar.date(byAdding: .day, value: -1, to: now) ?? now) : now
        let dc = calendar.dateComponents([.year, .month, .day], from: dayBase)
        let day = String(format: "%04d-%02d-%02d", dc.year ?? 0, dc.month ?? 0, dc.day ?? 0)
        let kind: String
        let theme: String
        switch hour {
        case 5..<11:
            kind = "morning"
            theme = "清晨出门的通勤造型：浅色外套、清爽配饰，晨光气色"
        case 11..<17:
            kind = "afternoon"
            theme = "午后休闲的造型：放松的日常穿搭，明亮舒适"
        case 17..<22:
            kind = "evening"
            theme = "傍晚办公的造型：利落的办公穿搭，专注干练"
        default:
            kind = "night"
            theme = "深夜居家的造型：舒适的家居服，温柔的夜灯氛围"
        }
        return Slot(key: day + "-" + kind, theme: theme)
    }

    // MARK: - mood 轴（姿态，nanoMuse 的 5 态）

    /// 保持同一个真人的前缀（nanoMuse keep 句改写为写实照片：同一张脸、不改画风）。
    private static let keepCharacter = "Use this exact same real person from the reference photo: same face, identity, "
        + "hairstyle, body build, skin tone, photorealistic photo style, framing, camera angle and pure white background. "
        + "Change only the pose and props described; keep the same outfit unless described otherwise; "
        + "do not change the face, do not cartoonify, do not make a 3D toy. "

    /// 每张姿态图的追加描述（nanoMuse 原文）。
    static func moodPrompt(_ mood: AvatarMood) -> String {
        switch mood {
        case .idle:
            return "Full body, standing, facing the viewer, centred, whole figure visible with margin on all sides, "
                + "natural friendly expression, pure white background, soft ground shadow only. "
                + "Square composition. No text, no watermark, no border, one person only."
        case .working:
            return keepCharacter
                + "It now sits on a simple chair at a small desk, wearing over-ear headphones and typing on "
                + "a small open laptop in front of it, focused and content, a faint glow from the screen on its face; "
                + "keep the chair visible in frame."
        case .waiting:
            return keepCharacter
                + "It now holds a small glowing crystal ball in both hands at chest height and gazes into it "
                + "with wide curious eyes, waiting for an answer."
        case .happy:
            return keepCharacter
                + "It is now celebrating, hugging a big glowing yellow five-pointed star, eyes closed with a wide smile. "
                + "Same white background; no confetti, no night sky, no extra decoration."
        case .error:
            return keepCharacter
                + "It now looks sheepish and apologetic, a small sweat drop beside its head, "
                + "one hand behind its head, shoulders slightly raised."
        }
    }

    /// 当前 look 的某个 mood 姿态图（idle 也有全尺寸 `moods/idle.png`，供视频首帧用；
    /// 导航头像 idle 仍显示 `soul.icon`）。
    static func moodImage(_ mood: AvatarMood) -> UIImage? {
        UIImage(contentsOfFile: moodsDir.appendingPathComponent(mood.rawValue + ".png").path)
    }

    private static func moodURL(_ mood: AvatarMood) -> URL {
        moodsDir.appendingPathComponent(mood.rawValue + ".png")
    }

    /// 换装生成期的暂存路径：全部 mood 生成完再统一换到 `moodURL`。
    private static func stagedMoodURL(_ mood: AvatarMood) -> URL {
        moodsDir.appendingPathComponent(mood.rawValue + ".new.png")
    }

    /// `motion/<mood>.mp4` 或 `.mov`（ProRes 4444 带 alpha 的透明视频）；没有返回 nil。
    /// [T-avatar-ownclip] 先看用户自己上传的 clip（nanoMuse OwnClip 同款）：
    /// `motion/own-<mood>.*` → `motion/own.*` → 自动生成的 `motion/<mood>.*`。
    static var motionDir: URL { studioDir.appendingPathComponent("motion", isDirectory: true) }

    static func motionVideo(_ mood: AvatarMood) -> URL? {
        for name in ["own-" + mood.rawValue, "own", mood.rawValue] {
            for ext in ["mp4", "mov", "m4v"] {
                let url = motionDir.appendingPathComponent(name + "." + ext)
                if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
                   size.intValue > 0 { return url }
            }
        }
        return nil
    }

    // MARK: - 状态

    func loadState() -> State {
        guard let data = try? Data(contentsOf: stateURL),
              let s = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return s
    }

    private func saveState(_ s: State) {
        try? FileManager.default.createDirectory(at: Self.studioDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(s) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    // MARK: - 入口

    /// 会话页出现 / 定时器 / 前台回来自动调用；当前时段已经换过就直接返回。
    func checkIfNeeded() {
        guard !isWorking else { return }
        let slot = Self.currentSlot()
        let state = loadState()
        let complete = state.lastSlotKey == slot.key && state.moodsSlotKey == slot.key
        guard !complete else { return }
        if state.lastFailureKey == slot.key, let t = state.lastFailureAt,
           Date().timeIntervalSince(t) < 1800 { return }
        // 身份图标是 emoji 时跳过：自动换装生成的写实照片会把它顶掉（空图标仍按主题从零生成）。
        let icon = SoulStore.cachedMetadata.icon
        if !icon.isEmpty, SoulIconImage.pngData(from: icon) == nil { return }
        start(slot: slot)
    }

    private func start(slot: Slot) {
        isWorking = true
        lastError = nil
        // 新 look 一开始就作废上一代视频任务：否则它在换装期间写回旧造型的视频，
        // 会把刚刚 clearAutoMotionVideos() 清掉的文件又填回来。
        Self.animateGeneration &+= 1
        let generation = Self.animateGeneration
        Task { @MainActor in
            defer { isWorking = false }
            do {
                let idlePNG = try await Self.generateIdlePNG(theme: slot.theme,
                                                             reference: Self.currentIconPNG(),
                                                             destination: looksDir)
                let transparentIdle = Self.removingBackground(idlePNG) ?? idlePNG
                // 生成期间用户手动换了图标（resetForNewIcon 会把代次 +1）：放弃这次换装，
                // 别把新图标盖回去。
                guard generation == Self.animateGeneration else { return }
                guard let image = UIImage(data: transparentIdle) else { throw AvatarLookError.unreadable }
                let dataURI: String
                switch SoulIconImage.encode(image) {
                case .success(let s): dataURI = s
                case .failure: throw AvatarLookError.unreadable
                }
                // 先把新 icon 写进 SOUL.md 并记账：后面写 mood 文件即使失败/中断，
                // 头像回退到的 idle 也是新造型，不会出现「旧 icon + 新姿态图」分裂。
                var file = SoulStore.load() ?? SoulFile(metadata: .default, body: "")
                file.metadata.icon = dataURI
                try SoulStore.save(file)
                var st = loadState()
                st.lastSlotKey = slot.key
                st.lastChangeAt = Date()
                st.lastPrompt = slot.theme
                saveState(st)
                // 上一套造型的自动生成视频（motion/<mood>.*）作废：不删的话新图已经换好、
                // 头像还在播旧衣服的视频，直到新视频写完（或一直失败就永远错位）。
                Self.clearAutoMotionVideos()
                // 上一套造型的姿态图作废：各张先写 <mood>.new.png，全部生成完再统一替换；
                // 生成期间仍沿用旧图（状态切换不闪回 idle），生成失败的删掉旧图、统一回退新 idle。
                try? FileManager.default.createDirectory(at: Self.moodsDir, withIntermediateDirectories: true)
                try? transparentIdle.write(to: Self.moodURL(.idle), options: .atomic)
                var staged: [AvatarMood] = []
                let editable = Self.editableEntry()
                if let entry = editable {
                    // 参考图用刚抠好的新 idle（之前取 currentIconPNG() 是上一个时段/用户的旧图，
                    // 从第二次换装起 mood 图会穿上一时段的衣服）。
                    let ref = transparentIdle
                    for mood in [AvatarMood.working, .waiting, .happy, .error] {
                        let prompt = "以这张图片里的同一角色为参考，只改姿势和道具：" + Self.moodPrompt(mood)
                        if let png = try? await Self.callImageModel(prompt: prompt,
                                                                    reference: ref,
                                                                    entry: entry,
                                                                    destination: Self.moodsDir) {
                            let cut = Self.removingBackground(png) ?? png
                            if (try? cut.write(to: Self.stagedMoodURL(mood), options: .atomic)) != nil {
                                staged.append(mood)
                            }
                        }
                    }
                }
                // 生成 mood 期间又换了一套 look / 手动换了图标：丢弃这次的中间产物。
                guard generation == Self.animateGeneration else {
                    for mood in [AvatarMood.working, .waiting, .happy, .error] {
                        try? FileManager.default.removeItem(at: Self.stagedMoodURL(mood))
                    }
                    return
                }
                // 没有 image_input 模型（只有文生图）时根本没尝试生成姿态图：保留旧图不动，
                // 不能把四张旧图当成「生成失败」全删。
                if editable != nil {
                    for mood in [AvatarMood.working, .waiting, .happy, .error] {
                        let dst = Self.moodURL(mood)
                        let tmp = Self.stagedMoodURL(mood)
                        try? FileManager.default.removeItem(at: dst)
                        if staged.contains(mood) { try? FileManager.default.moveItem(at: tmp, to: dst) }
                        try? FileManager.default.removeItem(at: tmp)
                    }
                }
                // 姿态图这一半也处理完了，才记「本时段换装完成」。
                st.moodsSlotKey = slot.key
                saveState(st)
                NotificationCenter.default.post(name: .avatarMoodsChanged, object: nil)
                MinisToast.show(AppLocalized("Changed look"))
                // [T-avatar-video-endpoint] 有 video_output 模型时再画 4 段循环短视频
                //（idle/working/waiting/happy）。每段要上传+轮询（可能数分钟），放到独立 Task 里，
                // 不阻塞换装完成提示、也不让 isWorking 卡住；没配 video_output 模型时直接返回。
                Task { await Self.animateMoodsIfAvailable(generation: generation) }
            } catch {
                // 已被新一次换装/手动换图标作废的失败不记退避，也不盖 lastError。
                guard generation == Self.animateGeneration else { return }
                lastError = error.localizedDescription
                var st = loadState()
                st.lastFailureKey = slot.key
                st.lastFailureAt = Date()
                saveState(st)
            }
        }
    }

    private static func currentIconPNG() -> Data? {
        SoulIconImage.pngData(from: SoulStore.cachedMetadata.icon)
    }

    // MARK: - 模型选择

    private static func imageEntries() -> [ModelEntry] {
        ProviderConfigStore.shared.resolvedAgentLoopEntries.filter {
            $0.model.capabilities.supportedModalities.contains(.imageOutput)
        }
    }

    private static func editableEntry() -> ModelEntry? {
        imageEntries().first {
            $0.model.capabilities.supportedModalities.contains(.imageInput)
        }
    }

    // MARK: - 生成

    /// 时段 look 的待命图：有参考图（当前头像）且模型能读图时保持同一角色只换穿搭，
    /// 否则按主题从零画一个站立角色。
    private static func generateIdlePNG(theme: String, reference: Data?, destination: URL) async throws -> Data {
        let entries = imageEntries()
        guard !entries.isEmpty else { throw AvatarLookError.noImageModel }
        let editable = editableEntry()
        let entry: ModelEntry
        if reference != nil, let e = editable {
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
            prompt = "Use the real person in this reference photo as the only subject: same face, identity, hairstyle, "
                + "body build and skin tone. Do not change the face, do not cartoonify, do not make a 3D toy; "
                + "keep a photorealistic photo look. Change only the outfit and accessories: \(theme). "
                + moodPrompt(.idle)
        } else {
            prompt = "Photorealistic full-body photo of a real person: \(theme). " + moodPrompt(.idle)
        }
        return try await callImageModel(prompt: prompt, reference: usesReference ? reference : nil,
                                        entry: entry, destination: destination)
    }

    /// 调 `ModelUseOffloadBridge.runModel` 出图并读回 PNG。
    private static func callImageModel(prompt: String, reference: Data?, entry: ModelEntry,
                                       destination: URL) async throws -> Data {
        var message: [String: Any] = ["role": "user"]
        if let reference {
            message["content"] = [
                ["type": "text", "text": prompt],
                ["type": "image_url",
                 "image_url": ["url": "data:image/png;base64," + reference.base64EncodedString()]]
            ] as [[String: Any]]
        } else {
            message["content"] = prompt
        }
        // Gemini 的 generation_config 不认 n/size（会 400 Unknown name），只给
        // aspect_ratio/image_size；OpenAI 兼容的吃 size/n。
        let isGemini = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.providerType == .gemini
        let genConfig: [String: Any] = isGemini
            ? ["aspect_ratio": "1:1", "image_size": "1K"]
            : ["size": "1024x1024", "n": 1]
        let payload: [String: Any] = [
            "messages": [message],
            "generation_config": genConfig
        ]
        let json = String(data: try JSONSerialization.data(withJSONObject: payload),
                          encoding: .utf8) ?? ""

        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let outURL = destination.appendingPathComponent(UUID().uuidString + ".png")
        let providerLabel = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label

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
        if let data = try? Data(contentsOf: outURL), !data.isEmpty {
            // 读回后删掉 UUID 临时 PNG（否则每次换装留 5 张垃圾在 AvatarStudio 里）。
            try? FileManager.default.removeItem(at: outURL)
            return data
        }
        try? FileManager.default.removeItem(at: outURL)
        throw AvatarLookError.generationFailed((result["error"] as? String) ?? "no output file")
    }

    // MARK: - 视频（预留端点，nanoMuse 的四段动作）

    /// nanoMuse 的固定动作（`NanoMuseAvatarMotion.motionPrompt`）：每段循环 4 秒；
    /// error 不做视频。只负责给「图→视频」端点的 prompt，播放侧后续再接。
    static func motionPrompt(_ mood: AvatarMood) -> String {
        let action: String
        switch mood {
        case .idle:
            action = "The character stays in place and gently shakes its head left and right while its round body sways very slightly, calm and friendly, like the idle animation of a mascot."
        case .waiting:
            action = "The character holds a small glowing crystal ball in its hands and plays with it, turning it slowly and peeking into it with curiosity."
        case .happy:
            action = "The character plays happily with a small golden five-pointed star, tossing it up a little and catching it, bouncing gently with joy."
        case .working:
            action = "The character wears headphones and types busily on the small laptop in front of it, nodding slightly to the rhythm, focused and content."
        case .error:
            action = "The character looks a little flustered, a sweat drop on its brow, then takes a breath and settles."
        }
        return action + " Plain white background, static camera, no zoom, no cuts, soft even studio lighting, "
            + "the same 3D toy look as the picture throughout, nothing else appears in the frame, "
            + "and the motion loops naturally with the character back in its starting pose at the end."
    }

    /// 换装代次：每次新 look 落盘后 +1。后台视频任务写盘前对一次，不是当代就退出。
    private static var animateGeneration = 0

    /// agent loop 里配了 video_output 模型（`AvatarVideoEndpoint.current != nil`）时，
    /// 才为 4 个会动的 mood 逐段调 DashScope 图生视频，写入 `motion/<mood>.mp4`（会消耗该模型的额度）；
    /// 没配就什么都不做。失败的单段被 `try?` 跳过，不影响其余段。
    private static func animateMoodsIfAvailable(generation: Int) async {
        guard generation == animateGeneration, let endpoint = AvatarVideoEndpoint.current else { return }
        let motionDir = studioDir.appendingPathComponent("motion", isDirectory: true)
        try? FileManager.default.createDirectory(at: motionDir, withIntermediateDirectories: true)
        // 没有 image_input 模型时姿态图不随换装更新（保留上一套的旧图）：
        // 只有 idle.png 是新造型，其余 mood 拿旧图当首帧会生成旧衣服的视频。
        let videoMoods: [AvatarMood] = editableEntry() != nil
            ? [AvatarMood.idle, .working, .waiting, .happy]
            : [AvatarMood.idle]
        for mood in videoMoods {
            guard generation == animateGeneration else { return }
            // 用户自己上传的 clip 永远优先显示（own-<mood> / own），自动生成的同 mood 会被遮住，
            // 不再白花一次付费图生视频。
            let hasOwnClip = AvatarOwnClipStore.fileURL(.default) != nil
                || AvatarOwnClipSlot(rawValue: mood.rawValue).flatMap { AvatarOwnClipStore.fileURL($0) } != nil
            if hasOwnClip { continue }
            let frame: Data? = moodImage(mood)?.pngData()
            guard let frame else { continue }
            guard let mp4 = try? await AvatarVideoEndpoint.imageToVideo(
                endpoint: endpoint, firstFrame: frame,
                prompt: motionPrompt(mood), seconds: 4) else { continue }
            // 生成期间已经换到下一套 look：这张是旧造型的视频，丢掉。
            guard generation == animateGeneration else { return }
            try? mp4.write(to: motionDir.appendingPathComponent(mood.rawValue + ".mp4"),
                           options: .atomic)
        }
        guard generation == animateGeneration else { return }
        NotificationCenter.default.post(name: .avatarMoodsChanged, object: nil)
    }

    /// 用户在设置里手动换了身份图标：旧的换装产物（姿态图 / 自动视频）立刻作废，
    /// 顶部头像马上显示新图标；在跑的生成任务作废，不会把新图标盖回去。
    func resetForNewIcon() {
        Self.animateGeneration &+= 1
        Self.clearAutoMotionVideos()
        for mood in AvatarMood.allCases {
            try? FileManager.default.removeItem(at: Self.moodURL(mood))
        }
        NotificationCenter.default.post(name: .avatarMoodsChanged, object: nil)
    }

    /// 删掉自动生成的 `motion/<mood>.*`；用户自传的 `own*` 不动。
    private static func clearAutoMotionVideos() {
        for mood in AvatarMood.allCases {
            for ext in ["mp4", "mov", "m4v"] {
                try? FileManager.default.removeItem(at: motionDir.appendingPathComponent(mood.rawValue + "." + ext))
            }
        }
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
