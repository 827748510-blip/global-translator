import AppKit
import GlobalTranslatorCore
import SwiftUI
import UniformTypeIdentifiers

public struct WeChatChatAssistantView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var viewModel: WeChatChatAssistantViewModel

    @State private var isDropTargeted = false

    public init(viewModel: WeChatChatAssistantViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: GTSpacing.small) {
            headerSection

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: GTSpacing.small) {
                    screenshotsCard
                    optionsAndContextCard
                    resultsSection
                }
                .padding(.bottom, GTSpacing.small)
            }
            .scrollIndicators(.automatic)
        }
        .padding(GTSpacing.medium)
        .frame(minWidth: 520, minHeight: 540)
        .background(GTColor.panelBackground)
        .foregroundStyle(GTColor.primaryText)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    // MARK: - Header & Privacy

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: GTSpacing.xxSmall) {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("微信聊天意图与回复助手")
                        .font(GTType.stateLine)
                    Text(viewModel.privacyBoundaryDescription)
                        .font(GTType.caption)
                        .foregroundStyle(GTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: GTSpacing.xSmall)
                if !viewModel.screenshots.isEmpty || !viewModel.editableTranscript.isEmpty || viewModel.phase != .idle {
                    Button("清空") {
                        viewModel.clearAll()
                    }
                    .buttonStyle(GTSecondaryPillButtonStyle(compact: true))
                    .disabled(viewModel.isBusy)
                    .accessibilityLabel("清空当前截图与分析结果")
                }
            }

            if let feedback = viewModel.transientFeedback, !feedback.isEmpty {
                Text(feedback)
                    .font(GTType.caption)
                    .foregroundStyle(GTColor.accent)
                    .accessibilityLabel("操作提示")
                    .accessibilityValue(feedback)
            }
        }
    }

    // MARK: - Screenshots Card

    private var screenshotsCard: some View {
        GTSettingsCard {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                Text("1. 添加微信聊天截图（\(viewModel.screenshots.count)/\(WeChatChatAnalysisSupport.maxScreenshots)）")
                    .font(GTType.cardTitle)
                    .foregroundStyle(GTColor.secondaryText)
                Spacer(minLength: GTSpacing.xSmall)
                Text("按从早到晚排序")
                    .font(GTType.caption)
                    .foregroundStyle(GTColor.secondaryText)
            }

            HStack(spacing: GTSpacing.xSmall) {
                Button("选择截图…") {
                    viewModel.chooseScreenshotFiles()
                }
                .buttonStyle(GTSecondaryPillButtonStyle())
                .disabled(!viewModel.canAddMoreScreenshots || viewModel.isBusy)
                .accessibilityHint("从本地文件夹选择一张或多张微信聊天截图")

                Button("粘贴剪贴板") {
                    viewModel.pasteScreenshotsFromClipboard()
                }
                .buttonStyle(GTSecondaryPillButtonStyle())
                .disabled(!viewModel.canAddMoreScreenshots || viewModel.isBusy)
                .accessibilityHint("粘贴剪贴板中的图片，也可直接按 Command+V")

                Button("框选截屏") {
                    viewModel.captureScreenRegionForChat()
                }
                .buttonStyle(GTSecondaryPillButtonStyle())
                .disabled(!viewModel.canAddMoreScreenshots || viewModel.isBusy)
                .accessibilityHint("框选屏幕上的微信聊天窗口并加入分析列表")

                Spacer(minLength: 0)
            }

            if viewModel.screenshots.isEmpty {
                emptyDropZone
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: GTSpacing.xSmall) {
                        ForEach(Array(viewModel.screenshots.enumerated()), id: \.element.id) { index, draft in
                            screenshotTile(draft: draft, index: index, total: viewModel.screenshots.count)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.automatic)
                .overlay(
                    RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? GTColor.accent : Color.clear,
                            style: StrokeStyle(lineWidth: 2, dash: [5, 4])
                        )
                )
            }
        }
    }

    private var emptyDropZone: some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        return VStack(spacing: GTSpacing.xxSmall) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.title2)
                .foregroundStyle(isDropTargeted ? GTColor.accent : GTColor.secondaryText)
                .accessibilityHidden(true)
            Text("将 1～8 张微信聊天截图拖到这里，或使用上方按钮导入")
                .font(GTType.secondary)
                .foregroundStyle(GTColor.primaryText)
                .multilineTextAlignment(.center)
            Text("支持 PNG / JPG / HEIC / TIFF / WebP；也可按 ⌘V 粘贴截图")
                .font(GTType.caption)
                .foregroundStyle(GTColor.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, GTSpacing.large)
        .padding(.horizontal, GTSpacing.medium)
        .background(isDropTargeted ? GTColor.accent.opacity(0.08) : GTColor.fieldFill)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                isDropTargeted ? GTColor.accent : GTColor.hairline,
                style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6, 4])
            )
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isDropTargeted)
    }

    private func screenshotTile(draft: WeChatScreenshotDraft, index: Int, total: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        return VStack(alignment: .leading, spacing: GTSpacing.xxSmall) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let thumbnail = draft.thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle()
                            .fill(GTColor.segmentTrack)
                            .overlay(
                                Image(systemName: "photo")
                                    .foregroundStyle(GTColor.secondaryText)
                                    .accessibilityHidden(true)
                            )
                    }
                }
                .frame(width: 112, height: 84)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                Text("#\(index + 1)")
                    .font(GTType.caption.weight(.semibold))
                    .foregroundStyle(GTColor.selectedSegmentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(GTColor.accent.opacity(0.92))
                    .clipShape(Capsule())
                    .padding(4)
            }

            Text(draft.displayName)
                .font(GTType.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 112, alignment: .leading)

            Text(draft.status.badgeText)
                .font(GTType.caption)
                .foregroundStyle(statusColor(for: draft.status))
                .lineLimit(1)
                .frame(width: 112, alignment: .leading)

            HStack(spacing: 4) {
                Button {
                    viewModel.moveScreenshot(id: draft.id, direction: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(GTSecondaryPillButtonStyle(compact: true))
                .disabled(index == 0 || viewModel.isBusy)
                .accessibilityLabel("前移第 \(index + 1) 张截图")

                Button {
                    viewModel.moveScreenshot(id: draft.id, direction: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(GTSecondaryPillButtonStyle(compact: true))
                .disabled(index >= total - 1 || viewModel.isBusy)
                .accessibilityLabel("后移第 \(index + 1) 张截图")

                Spacer(minLength: 0)

                Button(role: .destructive) {
                    viewModel.removeScreenshot(id: draft.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(GTSecondaryPillButtonStyle(compact: true))
                .disabled(viewModel.isBusy)
                .accessibilityLabel("移除第 \(index + 1) 张截图")
            }
            .frame(width: 112)
        }
        .padding(GTSpacing.xSmall)
        .background(GTColor.fieldFill)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
        )
    }

    private func statusColor(for status: WeChatScreenshotDraftStatus) -> Color {
        switch status {
        case .pending, .recognizing:
            return GTColor.secondaryText
        case .ready:
            return GTColor.accent
        case .lowQuality, .failed:
            return GTColor.destructive
        }
    }

    // MARK: - Options & Context Card

    private var optionsAndContextCard: some View {
        @Bindable var bindable = viewModel
        return GTSettingsCard {
            Text("2. 隐私选项与上下文校对")
                .font(GTType.cardTitle)
                .foregroundStyle(GTColor.secondaryText)

            GTSettingsToggleRow(
                title: "发送前自动隐藏敏感信息",
                isOn: $bindable.redactSensitiveInfo,
                hint: "自动将手机号、身份证号、银行卡号、邮箱、验证码和密码替换为占位符"
            )

            TextField(
                "补充背景（选填，例如：对方是客户、我想礼貌婉拒）",
                text: $bindable.userNote
            )
            .textFieldStyle(GTFieldTextStyle())
            .accessibilityLabel("补充聊天背景")
            .accessibilityHint("可选填你与对方的关系或沟通目标，有助于生成更贴合语境的回复")

            DisclosureGroup(isExpanded: $bindable.isTranscriptExpanded) {
                VStack(alignment: .leading, spacing: GTSpacing.xxSmall) {
                    Text("可在下方检查说话人标记（对方/我/群成员），或补充未转文字的语音与表情包含义：")
                        .font(GTType.caption)
                        .foregroundStyle(GTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    TextEditor(text: $bindable.editableTranscript)
                        .font(GTType.secondary)
                        .scrollContentBackground(.hidden)
                        .padding(GTSpacing.xxSmall)
                        .frame(minHeight: 110, maxHeight: 180)
                        .background(GTColor.fieldFill)
                        .clipShape(RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                                .strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
                        )
                        .accessibilityLabel("提取的聊天文字")
                }
                .padding(.top, GTSpacing.xxSmall)
            } label: {
                Text(viewModel.hasManualTranscriptEdit ? "查看或校对提取的聊天记录（已手动修改）" : "查看或校对提取的聊天记录")
                    .font(GTType.secondary.weight(.medium))
                    .foregroundStyle(GTColor.primaryText)
            }

            HStack(spacing: GTSpacing.xSmall) {
                Button {
                    viewModel.triggerAnalyze()
                } label: {
                    HStack(spacing: GTSpacing.xSmall) {
                        if viewModel.isBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(viewModel.analyzeButtonTitle)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(GTPrimaryPillButtonStyle())
                .disabled(!viewModel.canAnalyze)
                .accessibilityHint("在本机提取聊天上下文并推断对方意图与回复建议")
            }
        }
    }

    // MARK: - Results Section

    @ViewBuilder
    private var resultsSection: some View {
        switch viewModel.phase {
        case .idle:
            EmptyView()
        case .extractingOCR:
            GTSettingsCard {
                HStack(spacing: GTSpacing.xSmall) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在本机使用 Apple Vision 识别聊天文字、说话人与时间顺序，原图不会离开你的电脑…")
                        .font(GTType.secondary)
                        .foregroundStyle(GTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .analyzing:
            GTSettingsCard {
                HStack(spacing: GTSpacing.xSmall) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在结合聊天上下文谨慎推断对方意图，并拟定不同语气的回复建议…")
                        .font(GTType.secondary)
                        .foregroundStyle(GTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .failed(let message, let recoveryHint, let showsOpenSettings):
            failureCard(message: message, recoveryHint: recoveryHint, showsOpenSettings: showsOpenSettings)
        case .completed(let result):
            completedResults(result)
        }
    }

    private func failureCard(
        message: String,
        recoveryHint: String?,
        showsOpenSettings: Bool
    ) -> some View {
        GTSettingsCard {
            HStack(alignment: .top, spacing: GTSpacing.xSmall) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(GTColor.destructive)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: GTSpacing.xxSmall) {
                    Text(message)
                        .font(GTType.body.weight(.semibold))
                        .foregroundStyle(GTColor.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if let recoveryHint, !recoveryHint.isEmpty {
                        Text(recoveryHint)
                            .font(GTType.secondary)
                            .foregroundStyle(GTColor.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: GTSpacing.xSmall) {
                        if showsOpenSettings {
                            Button("打开设置") {
                                viewModel.openSettings()
                            }
                            .buttonStyle(GTPrimaryPillButtonStyle())
                        }
                        if viewModel.canAnalyze {
                            Button("重试") {
                                viewModel.triggerAnalyze()
                            }
                            .buttonStyle(GTSecondaryPillButtonStyle())
                        }
                    }
                    .padding(.top, GTSpacing.xxSmall)
                }
            }
        }
    }

    @ViewBuilder
    private func completedResults(_ result: ChatIntentAnalysisResult) -> some View {
        // Always show explicit reference disclaimer at the top of analysis output.
        disclaimerBanner(text: result.disclaimer)

        if !result.notices.isEmpty {
            GTSettingsCard {
                Text("分析前提与边界提示")
                    .font(GTType.cardTitle)
                    .foregroundStyle(GTColor.secondaryText)
                ForEach(result.notices) { notice in
                    HStack(alignment: .top, spacing: GTSpacing.xSmall) {
                        Image(systemName: notice.severity == .warning ? "exclamationmark.circle" : "info.circle")
                            .font(GTType.secondary)
                            .foregroundStyle(notice.severity == .warning ? GTColor.starAccent : GTColor.accent)
                            .accessibilityHidden(true)
                        Text(notice.message)
                            .font(GTType.caption)
                            .foregroundStyle(GTColor.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        GTSettingsCard {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                Text("对方意图推断（参考）")
                    .font(GTType.cardTitle)
                    .foregroundStyle(GTColor.secondaryText)
                Spacer(minLength: GTSpacing.xSmall)
                badge(text: result.conversationKind.displayTitle, tinted: false)
                badge(text: "确定性：\(result.confidence.displayTitle)", tinted: result.confidence == .low)
            }

            Text(result.intentSummary)
                .font(GTType.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if !result.keySignals.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("观察到的关键线索")
                        .font(GTType.secondary.weight(.semibold))
                        .foregroundStyle(GTColor.secondaryText)
                    ForEach(Array(result.keySignals.enumerated()), id: \.offset) { _, signal in
                        Text("• \(signal)")
                            .font(GTType.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, GTSpacing.xxSmall)
            }

            if !result.uncertainties.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("尚不确定的地方 / 缺失信息")
                        .font(GTType.secondary.weight(.semibold))
                        .foregroundStyle(GTColor.starAccent)
                    ForEach(Array(result.uncertainties.enumerated()), id: \.offset) { _, item in
                        Text("• \(item)")
                            .font(GTType.secondary)
                            .foregroundStyle(GTColor.secondaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, GTSpacing.xxSmall)
            }
        }

        GTSettingsCard {
            Text("可直接使用的回复建议")
                .font(GTType.cardTitle)
                .foregroundStyle(GTColor.secondaryText)

            ForEach(result.replySuggestions) { suggestion in
                replySuggestionRow(suggestion)
            }
        }
    }

    private func disclaimerBanner(text: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        return HStack(alignment: .top, spacing: GTSpacing.xSmall) {
            Image(systemName: "info.circle.fill")
                .font(GTType.secondary)
                .foregroundStyle(GTColor.accent)
                .accessibilityHidden(true)
            Text(text)
                .font(GTType.caption)
                .foregroundStyle(GTColor.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, GTSpacing.small)
        .padding(.vertical, GTSpacing.xSmall)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(reduceTransparency ? GTColor.sectionFill : GTColor.accent.opacity(0.08))
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(GTColor.accent.opacity(0.25), lineWidth: GTControlMetrics.fieldStrokeWidth)
        )
        .accessibilityElement(children: .combine)
    }

    private func badge(text: String, tinted: Bool) -> some View {
        Text(text)
            .font(GTType.caption.weight(.medium))
            .foregroundStyle(tinted ? GTColor.starAccent : GTColor.secondaryText)
            .padding(.horizontal, GTSpacing.xSmall)
            .padding(.vertical, 2)
            .background(tinted ? GTColor.starBannerFill : GTColor.segmentTrack)
            .clipShape(Capsule())
    }

    private func replySuggestionRow(_ suggestion: ChatReplySuggestion) -> some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        let isCopied = viewModel.copiedSuggestionID == suggestion.id
        return VStack(alignment: .leading, spacing: GTSpacing.xxSmall) {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                Text(suggestion.strategy)
                    .font(GTType.secondary.weight(.semibold))
                    .foregroundStyle(GTColor.primaryText)
                badge(text: suggestion.tone, tinted: false)
                Spacer(minLength: GTSpacing.xSmall)
                Button(isCopied ? "已拷贝" : "复制") {
                    viewModel.copyReplySuggestion(suggestion)
                }
                .buttonStyle(GTSecondaryPillButtonStyle(compact: true))
                .accessibilityLabel(isCopied ? "已拷贝该条回复" : "复制\(suggestion.strategy)回复")
            }
            Text(suggestion.replyText)
                .font(GTType.body)
                .foregroundStyle(GTColor.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(suggestion.rationale)
                .font(GTType.caption)
                .foregroundStyle(GTColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(GTSpacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GTColor.fieldFill)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
        )
    }

    // MARK: - Drag and Drop

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }
        let targetViewModel = viewModel
        Task {
            var collected: [URL] = []
            for provider in fileProviders {
                if let url = await Self.loadFileURL(from: provider) {
                    collected.append(url)
                }
            }
            guard !collected.isEmpty else { return }
            await MainActor.run {
                targetViewModel.importDroppedFileURLs(collected)
            }
        }
        return true
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      url.isFileURL else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: url)
            }
        }
    }
}
