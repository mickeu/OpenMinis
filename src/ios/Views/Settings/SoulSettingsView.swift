import SwiftUI

/// Settings page for SOUL.md — Minis's persistent personality file.
/// Lives between Skills and Memory in the Agent Runtime section.
struct SoulSettingsView: View {
    @State private var name: String = SoulMetadata.default.name
    /// Raw emoji value loaded from SOUL.md. Not user-editable; preserved
    /// verbatim on save so we don't rewrite a value the user (or another
    /// device) may have set in the file. UI always shows `displayEmoji`.
    @State private var rawEmoji: String = SoulMetadata.default.emoji
    /// [T-soul-custom-icon] The user's identity icon: an emoji, a
    /// `data:image/png;base64,…` URI, or empty for the default sparkle.
    @State private var icon: String = SoulMetadata.default.icon
    /// 上一次从 SoulStore 同步到的 icon：用来分辨「用户正在改 icon」与「icon 只是没动过」。
    @State private var storeIcon: String = SoulMetadata.default.icon
    @State private var style: String = SoulMetadata.default.style
    @State private var lang: String = SoulMetadata.default.lang
    @State private var bodyText: String = ""
    @State private var saveError: String? = nil
    @State private var showRestoreConfirm: Bool = false
    @StateObject private var loadedRef = LoadedFileRef()
    @State private var didLoadOnce = false
    private static var langOptions: [(label: String, value: String)] {
        [
            (AppLocalized("Auto"), "auto"),
            (AppLocalized("Chinese"), "zh"),
            (AppLocalized("English"), "en"),
        ]
    }

    var body: some View {
        Form {
            Section {
                previewCard
            }

            Section(AppLocalized("Identity")) {
                LabeledContent(AppLocalized("Name")) {
                    SettingsFormField("Minis", text: $name, name: Text(AppLocalized("Name")))
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                }
                LabeledContent(AppLocalized("Style")) {
                    SettingsFormField(AppLocalized("e.g. Warm, direct, opinionated"), text: $style,
                                      name: Text(AppLocalized("Style")))
                        .multilineTextAlignment(.trailing)
                }
                Picker(AppLocalized("Language"), selection: $lang) {
                    ForEach(Self.langOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
            }

            Section {
                personalityEditor
            } header: {
                Text(AppLocalized("Personality Prompt"))
            } footer: {
                bodyLengthFooter
            }

            Section {
                Button(role: .destructive) {
                    showRestoreConfirm = true
                } label: {
                    Label(AppLocalized("Restore Default"), systemImage: "arrow.uturn.backward")
                }

            }

            if let saveError {
                Section {
                    Text(saveError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(AppLocalized("Soul"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(AppLocalized("Save")) { save() }
                    .disabled(!isDirty || isBodyOverLimit)
            }
        }
        // 只载入一次：从 Avatar Studio 等子页面返回时 onAppear 会再触发，不能把未保存的编辑冲掉。
        .onAppear {
            if !didLoadOnce {
                didLoadOnce = true
                reload()
            }
        }
        // 别处写了 SOUL.md（自动换装会更新 icon）：没在编辑就整页刷新；正在编辑只同步 icon，
        // 不把用户未保存的 name/body 冲掉，也不让保存时把新 icon 盖回旧值。
        // 用户正在改 icon 时（icon != storeIcon）保留他的编辑，不拿后台换装的 icon 覆盖。
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            if isDirty {
                let fresh = SoulStore.cachedMetadata.icon
                if icon == storeIcon, icon != fresh {
                    icon = fresh
                    // 同步刷进 loadedRef：否则用户把别的字段改回原样后 isDirty 仍恒为 true。
                    loadedRef.value.metadata.icon = fresh
                }
                storeIcon = fresh
            } else {
                reload()
            }
        }
        // Using .alert (not .confirmationDialog) so the dialog stays
        // centered on iPad / Mac. confirmationDialog without a source
        // rect renders as a popover anchored to the screen's top edge
        // on regular-width size classes.
        .alert(
            AppLocalized("Restore Default"),
            isPresented: $showRestoreConfirm
        ) {
            Button(AppLocalized("Restore Default"), role: .destructive, action: restoreDefault)
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("Restore default SOUL.md? Your current personality will be replaced."))
        }
    }

    // MARK: - Subviews

    // Standard Form row — the insetGrouped section provides the rounded
    // card chrome automatically, so we only render content here. Matches
    // the visual width of every other section on the page.
    private var previewCard: some View {
        HStack(alignment: .center, spacing: 12) {
            SoulPreviewAvatar(icon: icon)
                .frame(width: 44, height: 44)
                .frame(width: 52, height: 52)
                .background(Circle().fill(Color.secondary.opacity(0.12)))
                .overlay(Circle().strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name.isEmpty ? "Minis" : name)
                    .font(.title3.weight(.semibold))
                if !style.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(style)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private var personalityEditor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $bodyText)
                .frame(minHeight: 220)
                .font(.system(.body, design: .monospaced))
                .settingsFieldAccessibilityLabel(AppLocalized("Personality Prompt"))
                .scrollContentBackground(.hidden)
            // SwiftUI's TextEditor has no native placeholder. We render
            // a greyed hint on top when the body is empty + not being
            // typed into. allowsHitTesting(false) so taps fall through
            // to the editor below.
            if bodyText.isEmpty {
                Text(AppLocalized("Describe the personality and voice you want for your agent"))
                    // Proportional in Arabic / Persian, which the
                    // monospaced font draws as unjoined letters.
                    .monospacedInput("")
                    .foregroundStyle(.tertiary)
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
        // [FEAT-261105-11] SOUL.md source stays left-to-right.
        .keepsLeftToRight()
    }

    /// Footer under the personality editor. Renders a green count when the
    /// body is within budget and a red over-limit message when it isn't.
    /// Save is disabled in the over-limit branch.
    private var bodyLengthFooter: some View {
        let check = SoulStore.isOverLimit(bodyText)
        return HStack(spacing: 6) {
            if check.isOverLimit {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            switch check {
            case .ok:
                Text(soulBodyCountText(bodyText))
                    .foregroundStyle(.secondary)
            case .overLimit(let count, let cap):
                Text(AppLocalized("Over limit: \(count) / \(cap) tokens. Each CJK character and each Latin word counts as one."))
                    .foregroundStyle(.red)
            }
        }
        .font(.footnote)
    }

    /// Counter shown when the body is within budget.
    private func soulBodyCountText(_ body: String) -> String {
        let count = SoulStore.tokenCount(body)
        return AppLocalized("\(count) / \(SoulStore.bodyTokenLimit) tokens")
    }

    private var isBodyOverLimit: Bool {
        SoulStore.isOverLimit(bodyText).isOverLimit
    }

    // MARK: - Persistence

    private var currentFile: SoulFile {
        SoulFile(
            metadata: SoulMetadata(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                // Round-trip the on-disk emoji untouched — UI no longer
                // edits this field, but a SOUL.md authored elsewhere
                // (other device / hand-edit) should not have its emoji
                // rewritten on save.
                emoji: rawEmoji,
                style: style,
                lang: lang,
                icon: icon
            ),
            body: bodyText
        )
    }

    private var isDirty: Bool {
        currentFile != loadedRef.value
    }

    private func reload() {
        let file = SoulStore.load() ?? SoulFile(metadata: .default, body: "")
        name = file.metadata.name
        rawEmoji = file.metadata.emoji
        icon = file.metadata.icon
        storeIcon = file.metadata.icon
        style = file.metadata.style
        lang = file.metadata.lang
        bodyText = file.body
        loadedRef.value = file
        saveError = nil
    }

    private func save() {
        do {
            let f = currentFile
            try SoulStore.save(f)
            loadedRef.value = f
            storeIcon = f.metadata.icon
            saveError = nil
            // [UI-261105-01] Same floating "Saved" toast as the GLOBAL.md and
            // SKILL.md editors (it also stays above the keyboard).
            MinisToast.show(AppLocalized("Saved"))
        } catch {
            saveError = "Save failed: \(error.localizedDescription)"
        }
    }

    private func restoreDefault() {
        let parsed = SoulMDParser.parse(SoulStore.defaultContent)
        name = parsed.metadata.name
        rawEmoji = parsed.metadata.emoji
        style = parsed.metadata.style
        lang = parsed.metadata.lang
        bodyText = parsed.body
        save()
    }

    private final class LoadedFileRef: ObservableObject {
        var value: SoulFile = SoulFile(metadata: .default, body: "")
    }
}


/// 灵魂页预览用的只读头像：媒体优先级与会话页大头像 `ChatNavAvatar` 相同（待命态）——
/// 自传槽位视频（own-idle → idle）→ 自动换装 idle 图 → 内置 HEVC 动画 → 内置静图 → soul.icon。
private struct SoulPreviewAvatar: View {
    let icon: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var moodGeneration = 0

    var body: some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .avatarMoodsChanged)) { _ in
                moodGeneration &+= 1
            }
    }

    @ViewBuilder
    private var content: some View {
        if let video = AvatarAutoLook.motionVideo(.idle) {
            AvatarMotionView(url: video).id("motion-\(moodGeneration)")
        } else if let image = AvatarAutoLook.moodImage(.idle) {
            Image(uiImage: image).resizable().scaledToFit()
        } else if !reduceMotion, let video = AvatarAutoLook.bundledMotionVideo(.idle) {
            AvatarMotionView(url: video).id("bundled-\(moodGeneration)")
        } else if let image = AvatarAutoLook.bundledMoodImage(.idle) {
            Image(uiImage: image).resizable().scaledToFit()
        } else {
            SoulIconView(icon: icon, size: SoulIconImage.renderPoints)
        }
    }
}
