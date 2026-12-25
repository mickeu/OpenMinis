//
//  AIChatView+NavigationTitle.swift
//  Minis - chat page (AIChatView)
//
//  AIChatView, navigation title: the principal toolbar content hosted by
//  ChatToolbarHost and its equatable keys, the title / model selector view,
//  speed tier and fast-mode availability, the thinking-level badge, and the
//  session title snapshot used by the title pill.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

extension AIChatView {
    // MARK: - Navigation Title + Model Selector

    /// [T-navbar-model-leading] 左上角（原返回键位置）的「模型 / 思考强度」控件：
    /// 模型名按钮（点开 SessionModelPicker）+ 思考强度徽标（点开 ThinkingLevelSheetView）。
    /// `.principal` 换成了 ChatNavAvatar（头像居中，不带名字）。
    @ViewBuilder
    var chatNavModelControl: some View {
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId, draftEntryId: vm.draftEntryId)
        let modelName = display.displayName(for: vm.sessionId)
        let isGroupBound = display.isGroupBound(for: vm.sessionId)
        let currentEntry = vm.resolveCurrentEntry()
        let hasBinding = vm.sessionId != nil && configStore.binding(for: vm.sessionId!) != nil
        let hasProviders = !configStore.instances.isEmpty
        let isAuthed = hasBinding || hasProviders
        let quotaLow = isAuthed && ModelQuotaStatusDot.isLow(instanceId: currentEntry?.providerInstanceId,
                                                             modelId: currentEntry?.baseModel.id)
        let showThinking = !vm.availableThinkingLevels.isEmpty
            && (vm.currentThinkingLevel.isEnabled || vm.currentModelSupportsReasoning)

        HStack(spacing: 4) {
            Button {
                showModelPicker = true
            } label: {
                HStack(spacing: 3) {
                    ModelQuotaStatusDot(isAuthed: isAuthed,
                                        instanceId: currentEntry?.providerInstanceId,
                                        modelId: currentEntry?.baseModel.id)
                    // 绑定到模型组（策略组）时仍要能分辨：直连实例 vs 走组。
                    if isGroupBound {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 8))
                            .foregroundStyle(ChatColors.tertiaryText)
                    }
                    // [T-codex-speed-icons] 单色闪电：轮廓=Fast，实心=Ultrafast（原 titleView 的档位徽标）
                    if let symbol = displayedSpeedTier.badgeSymbol {
                        Image(systemName: symbol)
                            .resizable()
                            .scaledToFit()
                            .frame(height: 9)
                            .foregroundStyle(Color.orange)
                            .accessibilityLabel(Text(verbatim: displayedSpeedTier.title))
                    }
                    Text(modelName)
                        .font(.caption)
                        .foregroundStyle(ChatColors.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(ChatColors.tertiaryText)
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Model", comment: "VoiceOver label for the model picker button"))
            .accessibilityValue(Text(isGroupBound
                ? (isAuthed
                    ? AppLocalized("\(modelName), group, signed in", comment: "VoiceOver value: model picker, group-bound, authenticated")
                    : AppLocalized("\(modelName), group, not signed in", comment: "VoiceOver value: model picker, group-bound, not authenticated"))
                : (isAuthed
                    ? AppLocalized("\(modelName), signed in", comment: "VoiceOver value: model picker, authenticated")
                    : AppLocalized("\(modelName), not signed in", comment: "VoiceOver value: model picker, not authenticated")))
                + Text(quotaLow ? AppLocalized(", quota low", comment: "VoiceOver: appended to the model value when the model's quota or balance is low") : "")
                + Text(displayedSpeedTier == .standard ? "" : ", " + displayedSpeedTier.title))
            .accessibilityHint(Text("Opens the model picker", comment: "VoiceOver hint for the model picker button"))
            .accessibilityAddTraits(.isButton)

            Spacer(minLength: 4)
            if showThinking {
                thinkingLevelBadge
                    .fixedSize()
            }
        }
        // 头像居中后，导航栏左侧剩余空间全给这一排：模型名在左、思考强度贴最右。
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minWidth: 96, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.red.opacity(0.35 * fallbackPulseOpacity))
        )
        // 原 titleView 的锁屏保护：锁着的会话不露模型名、也不让点开模型/思考设置。
        .blur(radius: titleIsVisuallyLocked ? 8 : 0)
        .allowsHitTesting(!titleIsVisuallyLocked)
        .animation(.easeInOut(duration: 0.15), value: titleIsVisuallyLocked)
        .onChange(of: vm.fallbackTrigger) { _ in
            // 3× pulse: fade in then out, repeated 3 times
            fallbackPulseOpacity = 0
            withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 1 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
                withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 1 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.75) {
                withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
            }
        }
    }

    /// [T-ios-navbar-toolbar-host] Everything the toolbar DISPLAYS (principal
    /// title + trailing menu), snapshotted as one Equatable key gating the
    /// whole ToolbarContent rebuild.
    var chatToolbarKey: ChatToolbarKey {
        ChatToolbarKey(
            navTitle: navTitleKey,
            messagesEmpty: vm.messages.isEmpty,
            hasSession: vm.sessionId != nil,
            memoryEnabled: vm.memoryEnabled,
            speakEnabled: cached.vm.speakEnabled,
            showEnhancedCacheToggle: cached.vm.showEnhancedCacheToggle,
            enhancedCacheEnabled: cached.vm.enhancedCacheEnabled,
            showFastModeToggle: activeModelSupportsFastMode,
            speedTier: displayedSpeedTier,
            showUltrafast: activeModelSupportsUltrafast,
            overlayCloseEpoch: toolbarOverlayCloseEpoch,
            keepAwakeEnabled: keepAwakeThisChat,
            screenSaverNowEnabled: screenSaverNowThisChat
        )
    }

    /// [T-codex-fast-mode] True when the session's active model can use Fast
    /// Mode. Broadened from Codex-OAuth-only to: ANY
    /// Responses-API provider + a gpt-family model. Concretely the request
    /// must travel the Responses API path — providerType .openAIResponses
    /// (any credential/base, e.g. sub2api relays, which pass service_tier
    /// through), or the genuine Codex OAuth route (.openAI + OAuth + no
    /// custom base) — and the model id must contain "gpt" (mirrors the
    /// official fast catalog: gpt-5.6-sol/terra/luna, gpt-5.5, gpt-5.4).
    /// [T-codex-speed-tier] The chosen tier (tier key, else the legacy Bool).
    private var storedSpeedTier: SpeedTier {
        SpeedTier(rawValue: speedTierRaw) ?? (codexFastModeEnabled ? .fast : .standard)
    }

    /// [T-codex-speed-tier] Ultrafast is offered on top of Fast only for a
    /// whitelisted model on the Responses / Codex OAuth route — never xAI,
    /// whose Priority Processing has no Ultrafast. The whitelist and why it is
    /// one: SpeedTierSettings.supportsUltrafast.
    var activeModelSupportsUltrafast: Bool {
        guard activeModelSupportsFastMode else { return false }
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId, draftEntryId: vm.draftEntryId)
        guard let (instance, modelId) = display.resolvedInstanceAndModel(for: vm.sessionId),
              instance.providerType != .xAI else { return false }
        return SpeedTierSettings.supportsUltrafast(modelId: modelId)
    }

    /// [T-codex-speed-tier] The tier the menu and the badge show — the one the
    /// request will use: Ultrafast chosen but not offered for this model reads
    /// (and is sent) as Fast.
    var displayedSpeedTier: SpeedTier {
        guard activeModelSupportsFastMode else { return .standard }
        let stored = storedSpeedTier
        if stored == .ultrafast, !activeModelSupportsUltrafast { return .fast }
        return stored
    }

    var activeModelSupportsFastMode: Bool {
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId, draftEntryId: vm.draftEntryId)
        guard let (instance, modelId) = display.resolvedInstanceAndModel(for: vm.sessionId) else { return false }
        // [T-xai-priority-processing] xAI Priority Processing is the same
        // user-facing feature (pay more, go faster) reached through the same
        // "…" menu switch, so xAI models offer it too. Checked BEFORE the
        // gpt-family guard below: xAI ships grok-*, so requiring "gpt" in the
        // model id would silently never show the switch. Provider-type match
        // rather than a URL sniff, mirroring how the OpenAI branches identify
        // their route; the request-side `isXAI` host check in OpenAIProvider
        // stays as the second gate.
        if instance.providerType == .xAI { return true }
        guard modelId.lowercased().contains("gpt") else { return false }
        if instance.providerType == .openAIResponses { return true }
        return instance.providerType == .openAI
            && instance.credentialType == .oauth
            && (instance.customBaseURL?.isEmpty ?? true)
    }

    /// [T-ios-navbar-principal-streaming-stability] Snapshot of everything
    /// the toolbar's leading model control displays — must stay in lockstep
    /// with its reads (see NavTitleKey doc). Cheap to compute per body pass.
    private var navTitleKey: NavTitleKey {
        #if DEBUG
        NavbarEvalStats.toolbarPass += 1
        #endif
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId, draftEntryId: vm.draftEntryId)
        let entry = vm.resolveCurrentEntry()
        let hasBindingNow = vm.sessionId != nil && configStore.binding(for: vm.sessionId!) != nil
        let quotaLow = (hasBindingNow || !configStore.instances.isEmpty)
            && ModelQuotaStatusDot.isLow(instanceId: entry?.providerInstanceId, modelId: entry?.baseModel.id)
        return NavTitleKey(
            modelName: display.displayName(for: vm.sessionId),
            isGroupBound: display.isGroupBound(for: vm.sessionId),
            speedBadge: displayedSpeedTier,
            hasBinding: hasBindingNow,
            hasProviders: !configStore.instances.isEmpty,
            quotaLow: quotaLow,
            showThinkingBadge: !vm.availableThinkingLevels.isEmpty
                && (vm.currentThinkingLevel.isEnabled || vm.currentModelSupportsReasoning),
            thinkingLevelName: vm.currentThinkingLevel.displayName,
            fallbackTrigger: vm.fallbackTrigger,
            fallbackPulse: fallbackPulseOpacity,
            titleLocked: titleIsVisuallyLocked
        )
    }

    @ViewBuilder
    private var thinkingLevelBadge: some View {
        let level = vm.currentThinkingLevel
        // Sits on nav-bar row 2 (the 9pt "provider · model" line). Kept a
        // touch smaller than that text (8pt / 6px icon) so it stays the most
        // compact label in the title and never larger than the "is thinking…"
        // intensity pill in the message list.
        //
        // Also rendered when the level is Off (reasoning-capable model with
        // thinking disabled): the pill then reads icon + "Off" as a tap target
        // for enabling deep thinking. Dim the icon in that state — matches the
        // 0.4 Off-row convention in ThinkingLevelSheetView.
        HStack(spacing: 2) {
            Image("ThinkingIcon")
                .resizable()
                .frame(width: 6, height: 6)
                .opacity(level.isEnabled ? 1.0 : 0.4)
            Text(level.displayName)
                .font(.system(size: 8, weight: .medium))
        }
        .foregroundStyle(ChatColors.secondaryText)
        .padding(.horizontal, 3)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.secondary.opacity(0.10)))
        .onTapGesture {
            showThinkingLevelSheet = true
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(AppLocalized("Thinking level", comment: "VoiceOver label for the thinking level button")))
        .accessibilityValue(Text(level.displayName))
        .accessibilityHint(Text(AppLocalized("Opens the thinking level picker", comment: "VoiceOver hint for the thinking level button")))
        .sheet(isPresented: $showThinkingLevelSheet) {
            ThinkingLevelSheetView(
                currentLevel: level,
                availableLevels: vm.availableThinkingLevels,
                onSelect: { newLevel in
                    vm.setThinkingLevel(newLevel)
                    showThinkingLevelSheet = false
                }
            )
            .presentationDetents([.medium])
        }
    }

    /// True when the current session's navbar title must render blurred —
    /// observed via `@ObservedObject lockStore` so toggles to the lock
    /// state push a re-render of the toolbar synchronously with the gate.
    private var titleIsVisuallyLocked: Bool {
        guard let sid = vm.sessionId, !sid.isEmpty else { return false }
        return lockStore.isVisuallyLocked(sid)
    }

    // MARK: - Session Title Snapshot

    func refreshTitlePillSession() {
        guard let sid = vm.sessionId else {
            titlePillSession = nil
            return
        }
        // ChatStore is an actor — must await off the main actor. Bouncing
        // back to the main actor before mutating @State avoids the strlen /
        // SQLite data race that crashed when called synchronously from the
        // view body (concurrent with sync engine writes).
        Task {
            let next = await ChatStore.shared.getSession(sid)
            await MainActor.run {
                guard sid == vm.sessionId else { return }
                if next?.id != titlePillSession?.id
                    || next?.title != titlePillSession?.title
                    || next?.category != titlePillSession?.category {
                    // Direct replace — animating the toolbar title makes the
                    // old "Minis" string slide before the real title swaps
                    // in, which looks broken. SwiftUI's default crossfade
                    // for non-animated text changes is what we want.
                    titlePillSession = next
                }
            }
        }
    }
}
