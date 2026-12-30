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
            headerBar

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    if showsExpandedControls {
                        controlsPanel
                    } else {
                        collapsedControlsBar
                    }

                    resultsSection
                }
                .padding(.bottom, GTSpacing.medium)
            }
            .scrollIndicators(.automatic)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(minWidth: 560, minHeight: 580)
        .background(GTColor.panelBackground)
        .foregroundStyle(GTColor.primaryText)
        .overlay(dropBorderOverlay)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .onChange(of: viewModel.phase) { _, newPhase in
            switch newPhase {
            case .completed:
                if reduceMotion {
                    viewModel.isControlsExpanded = false
                    viewModel.isDetailsExpanded = false
                } else {
                    withAnimation(.easeOut(duration: 0.16)) {
                        viewModel.isControlsExpanded = false
                        viewModel.isDetailsExpanded = false
                    }
                }
            case .failed, .idle:
                viewModel.isControlsExpanded = true
            case .extractingOCR, .analyzing:
                break
            }
        }
    }

    private var showsExpandedControls: Bool {
        switch viewModel.phase {
        case .idle, .failed:
            return true
        case .extractingOCR, .analyzing, .completed:
            return viewModel.isControlsExpanded
        }
    }

    private var dropBorderOverlay: some View {
        RoundedRectangle(cornerRadius: GTRadius.card, style: .continuous)
            .strokeBorder(
                isDropTargeted ? GTColor.accent : Color.clear,
                style: StrokeStyle(lineWidth: 2, dash: [7, 5])
            )
            .padding(6)
            .allowsHitTesting(false)
    }

    // MARK: - Compact Single-Row Header Bar

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("微信意图理解与回复")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(GTColor.primaryText)
                    Text(statusSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(GTColor.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: GTSpacing.xSmall)

                Menu {
                    Button("选择本地截图…") {
                        viewModel.chooseScreenshotFiles()
                    }
                    Button("粘贴剪贴板图片") {
                        viewModel.pasteScreenshotsFromClipboard()
                    }
                    Button("框选屏幕区域") {
                        viewModel.captureScreenRegionForChat()
                    }
                } label: {
                    Label("加截图", systemImage: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(GTColor.primaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(minHeight: 30)
                        .background(GTColor.fieldFill)
                        .clipShape(RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                                .strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(!viewModel.canAddMoreScreenshots || viewModel.isBusy)
                .accessibilityLabel("添加微信聊天截图")

                if showsRerunInHeader {
                    Button("重新分析") {
                        viewModel.triggerAnalyze()
                    }
                    .buttonStyle(GTSecondaryPillButtonStyle())
                    .disabled(!viewModel.canAnalyze)
                    .accessibilityLabel("重新分析当前截图")
                }

                if !viewModel.screenshots.isEmpty || !viewModel.editableTranscript.isEmpty || viewModel.phase != .idle {
                    Button("清空") {
                        viewModel.clearAll()
                    }
                    .buttonStyle(GTSecondaryPillButtonStyle())
                    .disabled(viewModel.isBusy)
                    .accessibilityLabel("清空当前截图与分析结果")
                }
            }

            if let feedback = viewModel.transientFeedback, !feedback.isEmpty {
                Text(feedback)
                    .font(.system(size: 13))
                    .foregroundStyle(GTColor.accent)
                    .accessibilityLabel("操作提示")
                    .accessibilityValue(feedback)
            }
        }
    }

    private var statusSubtitle: String {
        let countText = viewModel.screenshots.isEmpty
            ? "未添加截图"
            : "\(viewModel.screenshots.count) 张截图"
        let backendText = viewModel.backendKind == .local ? "全程本机处理" : "原图仅本机识别"
        let privacyText = viewModel.redactSensitiveInfo ? "自动脱敏已开" : "未开启脱敏"
        return "\(countText) · \(backendText) · \(privacyText)"
    }

    private var showsRerunInHeader: Bool {
        if case .completed = viewModel.phase {
            return true
        }
        return false
    }

    // MARK: - Collapsed Controls Toggle Bar

    private var collapsedControlsBar: some View {
        Button {
            if reduceMotion {
                viewModel.isControlsExpanded.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    viewModel.isControlsExpanded.toggle()
                }
            }
        } label: {
            HStack(spacing: GTSpacing.xSmall) {
                Image(systemName: "photo.stack")
                    .font(.system(size: 13))
                    .foregroundStyle(GTColor.accent)
                    .accessibilityHidden(true)
                Text("管理截图（\(viewModel.screenshots.count) 张）· 补充背景 · 校对提取文字")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(GTColor.primaryText)
                Spacer(minLength: GTSpacing.xSmall)
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(GTColor.secondaryText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(reduceTransparency ? GTColor.sectionFill : GTColor.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: GTRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: GTRadius.card, style: .continuous)
                    .strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开截图管理与文字校对面板")
    }

    // MARK: - Expanded Controls Panel

    private var controlsPanel: some View {
        @Bindable var bindable = viewModel
        return GTSettingsCard {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                Text("截图与上下文（\(viewModel.screenshots.count)/\(WeChatChatAnalysisSupport.maxScreenshots)）")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GTColor.primaryText)
                Spacer(minLength: GTSpacing.xSmall)
                if case .completed = viewModel.phase {
                    Button {
                        if reduceMotion {
                            viewModel.isControlsExpanded = false
                        } else {
                            withAnimation(.easeOut(duration: 0.16)) {
                                viewModel.isControlsExpanded = false
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text("收起")
                            Image(systemName: "chevron.up")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(GTColor.secondaryText)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("按从早到晚排序")
                        .font(.system(size: 12))
                        .foregroundStyle(GTColor.secondaryText)
                }
            }

            HStack(spacing: GTSpacing.xSmall) {
                Button("选择截图…") {
                    viewModel.chooseScreenshotFiles()
                }
                .buttonStyle(GTSecondaryPillButtonStyle())
                .disabled(!viewModel.canAddMoreScreenshots || viewModel.isBusy)

                Button("粘贴剪贴板") {
                    viewModel.pasteScreenshotsFromClipboard()
                }
                .buttonStyle(GTSecondaryPillButtonStyle())
                .disabled(!viewModel.canAddMoreScreenshots || viewModel.isBusy)

                Button("框选截屏") {
                    viewModel.captureScreenRegionForChat()
                }
                .buttonStyle(GTSecondaryPillButtonStyle())
                .disabled(!viewModel.canAddMoreScreenshots || viewModel.isBusy)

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
            }

            Divider()

            Toggle(isOn: $bindable.redactSensitiveInfo) {
                Text("发送前自动隐藏敏感信息（手机号 / 证件号 / 验证码 / 密码）")
                    .font(.system(size: 13))
                    .foregroundStyle(GTColor.primaryText)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            TextField(
                "补充背景（选填，例如：对方是客户、想礼貌婉拒）",
                text: $bindable.userNote
            )
            .textFieldStyle(GTFieldTextStyle())
            .font(.system(size: 13))
            .accessibilityLabel("补充聊天背景")

            DisclosureGroup(isExpanded: $bindable.isTranscriptExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("可核对说话人标记，或补充未转文字的语音、表情包含义：")
                        .font(.system(size: 12))
                        .foregroundStyle(GTColor.secondaryText)
                    TextEditor(text: $bindable.editableTranscript)
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(minHeight: 110, maxHeight: 180)
                        .background(GTColor.fieldFill)
                        .clipShape(RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                                .strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
                        )
                        .accessibilityLabel("提取的聊天文字")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                Text(viewModel.hasManualTranscriptEdit ? "查看或校对提取的聊天记录（已手动修改）" : "查看或校对提取的聊天记录")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(GTColor.primaryText)
            }

            Text(viewModel.privacyBoundaryDescription)
                .font(.system(size: 12))
                .foregroundStyle(GTColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                viewModel.triggerAnalyze()
            } label: {
                HStack(spacing: GTSpacing.xSmall) {
                    if viewModel.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(viewModel.analyzeButtonTitle)
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 24)
            }
            .buttonStyle(GTPrimaryPillButtonStyle())
            .disabled(!viewModel.canAnalyze)
        }
    }

    private var emptyDropZone: some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        return VStack(spacing: 6) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.title2)
                .foregroundStyle(isDropTargeted ? GTColor.accent : GTColor.secondaryText)
                .accessibilityHidden(true)
            Text("将 1～8 张微信聊天截图拖到这里，或点击上方按钮导入")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(GTColor.primaryText)
                .multilineTextAlignment(.center)
            Text("支持 PNG / JPG / HEIC / TIFF / WebP；也可按 ⌘V 粘贴截图")
                .font(.system(size: 12))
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
        return VStack(alignment: .leading, spacing: 4) {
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
                .frame(width: 112, height: 80)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                Text("#\(index + 1)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(GTColor.selectedSegmentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(GTColor.accent.opacity(0.92))
                    .clipShape(Capsule())
                    .padding(4)
            }

            Text(draft.status.badgeText)
                .font(.system(size: 12))
                .foregroundStyle(statusColor(for: draft.status))
                .lineLimit(1)
                .frame(width: 112, alignment: .leading)

            HStack(spacing: 4) {
                Button {
                    viewModel.moveScreenshot(id: draft.id, direction: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(GTSecondaryPillButtonStyle(compact: true))
                .disabled(index == 0 || viewModel.isBusy)
                .accessibilityLabel("前移第 \(index + 1) 张截图")

                Button {
                    viewModel.moveScreenshot(id: draft.id, direction: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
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
                        .font(.system(size: 10, weight: .semibold))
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

    // MARK: - Results Section (Hero-First)

    @ViewBuilder
    private var resultsSection: some View {
        switch viewModel.phase {
        case .idle:
            EmptyView()
        case .extractingOCR:
            GTSettingsCard {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在本机识别聊天文字、说话人与时间顺序（自动过滤斜水印）…")
                        .font(.system(size: 14))
                        .foregroundStyle(GTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
            }
        case .analyzing:
            GTSettingsCard {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在结合上下文推断对方意图，并拟定 3 条回复建议…")
                        .font(.system(size: 14))
                        .foregroundStyle(GTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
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
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(GTColor.destructive)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(GTColor.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if let recoveryHint, !recoveryHint.isEmpty {
                        Text(recoveryHint)
                            .font(.system(size: 13))
                            .lineSpacing(3)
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
                    .padding(.top, 4)
                }
            }
        }
    }

    @ViewBuilder
    private func completedResults(_ result: ChatIntentAnalysisResult) -> some View {
        if !result.notices.isEmpty {
            compactNoticesStrip(result.notices)
        }

        intentSummaryCard(result)
        replySuggestionsCard(result)

        // Calm footer disclaimer — always present without crowding the top.
        Text(result.disclaimer)
            .font(.system(size: 12))
            .lineSpacing(3)
            .foregroundStyle(GTColor.secondaryText)
            .padding(.horizontal, 4)
            .padding(.top, 2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("参考提示：\(result.disclaimer)")
    }

    private func compactNoticesStrip(_ notices: [ChatQualityNotice]) -> some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(notices) { notice in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: notice.severity == .warning ? "exclamationmark.circle.fill" : "info.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(notice.severity == .warning ? GTColor.starAccent : GTColor.accent)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    Text(notice.message)
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .foregroundStyle(GTColor.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(reduceTransparency ? GTColor.sectionFill : GTColor.cardSurface)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
        )
    }

    private func intentSummaryCard(_ result: ChatIntentAnalysisResult) -> some View {
        @Bindable var bindable = viewModel
        let totalDetails = result.keySignals.count + result.uncertainties.count
        return GTSettingsCard {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                Text(result.addressedStatus == .likelyToOthers ? "对话意图解读" : "对方可能在想什么")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GTColor.primaryText)
                Spacer(minLength: GTSpacing.xSmall)
                badge(text: result.conversationKind.displayTitle, tinted: false)
                badge(text: "确定性：\(result.confidence.displayTitle)", tinted: result.confidence == .low)
            }

            if result.conversationKind == .group || result.addressedStatus != .likelyToUser {
                addresseeCalloutBanner(result)
            }

            Text(result.intentSummary)
                .font(.system(size: 15))
                .lineSpacing(5)
                .foregroundStyle(GTColor.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)

            if result.confidence == .low, !result.uncertainties.isEmpty, !viewModel.isDetailsExpanded {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(GTColor.starAccent)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                    Text("注意点：\(result.uncertainties.prefix(1).joined())")
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .foregroundStyle(GTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }

            if totalDetails > 0 {
                Divider()
                    .padding(.vertical, 2)
                DisclosureGroup(isExpanded: $bindable.isDetailsExpanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        if !result.keySignals.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("关键线索")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(GTColor.primaryText)
                                ForEach(Array(result.keySignals.enumerated()), id: \.offset) { _, signal in
                                    Text("• \(signal)")
                                        .font(.system(size: 13))
                                        .lineSpacing(3)
                                        .foregroundStyle(GTColor.secondaryText)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if !result.uncertainties.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("尚不确定的地方")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(GTColor.starAccent)
                                ForEach(Array(result.uncertainties.enumerated()), id: \.offset) { _, item in
                                    Text("• \(item)")
                                        .font(.system(size: 13))
                                        .lineSpacing(3)
                                        .foregroundStyle(GTColor.secondaryText)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 2)
                    .padding(.top, 8)
                } label: {
                    Text("查看判断依据与注意点（共 \(totalDetails) 条）")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(GTColor.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func addresseeCalloutBanner(_ result: ChatIntentAnalysisResult) -> some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        let isWarm: Bool
        let iconName: String
        let title: String
        let fallbackBody: String
        switch result.addressedStatus {
        case .likelyToOthers:
            isWarm = true
            iconName = "exclamationmark.bubble.fill"
            title = "可能不是在对你说"
            fallbackBody = "截图中更像是群内其他成员之间的交流，通常无需主动插话。"
        case .uncertain:
            isWarm = true
            iconName = "questionmark.bubble.fill"
            title = "暂不确定是否在对你说"
            fallbackBody = "缺少 @ 提及或你的发言记录，建议先结合群聊上下文确认。"
        case .groupBroadcast:
            isWarm = false
            iconName = "megaphone"
            title = "群内面向大家发言"
            fallbackBody = "对方更像是在群里同步信息或征询大家意见。"
        case .likelyToUser:
            isWarm = false
            iconName = "checkmark.bubble"
            title = "大概率在对你说"
            fallbackBody = "结合上下文或点名信息，这条消息大概率是在找你沟通。"
        }
        let trimmedReason = result.addressedExplanation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyText = (trimmedReason?.isEmpty == false) ? trimmedReason! : fallbackBody

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 14))
                .foregroundStyle(isWarm ? GTColor.starAccent : GTColor.accent)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(isWarm ? GTColor.starAccent : GTColor.primaryText)
                Text(bodyText)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .foregroundStyle(GTColor.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isWarm ? GTColor.starBannerFill : GTColor.fieldFill)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                isWarm ? GTColor.starBannerBorder : GTColor.hairline,
                lineWidth: GTControlMetrics.fieldStrokeWidth
            )
        )
    }

    private func replySuggestionsCard(_ result: ChatIntentAnalysisResult) -> some View {
        let isLikelyToOthers = result.addressedStatus == .likelyToOthers
        return GTSettingsCard {
            HStack(alignment: .center) {
                Text(isLikelyToOthers ? "如想参与，可参考以下回复" : "可直接发送的回复")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GTColor.primaryText)
                Spacer()
                Text(isLikelyToOthers ? "大概率无需回复；若想参与可复制" : "点击右侧按钮即可复制")
                    .font(.system(size: 12))
                    .foregroundStyle(GTColor.secondaryText)
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(result.replySuggestions) { suggestion in
                    replySuggestionRow(suggestion)
                }
            }
            .padding(.top, 2)
        }
    }

    private func badge(text: String, tinted: Bool) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(tinted ? GTColor.starAccent : GTColor.secondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(tinted ? GTColor.starBannerFill : GTColor.segmentTrack)
            .clipShape(Capsule())
    }

    private func replySuggestionRow(_ suggestion: ChatReplySuggestion) -> some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
        let isCopied = viewModel.copiedSuggestionID == suggestion.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: GTSpacing.xSmall) {
                Text(suggestion.strategy)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(GTColor.primaryText)
                badge(text: suggestion.tone, tinted: false)
                Spacer(minLength: GTSpacing.xSmall)
                Button {
                    viewModel.copyReplySuggestion(suggestion)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(isCopied ? "已复制" : "复制")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                }
                .buttonStyle(GTSecondaryPillButtonStyle())
                .accessibilityLabel(isCopied ? "已复制该条回复" : "复制\(suggestion.strategy)回复")
            }

            Text(suggestion.replyText)
                .font(.system(size: 15))
                .lineSpacing(5)
                .foregroundStyle(GTColor.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            Text(suggestion.rationale)
                .font(.system(size: 13))
                .lineSpacing(3)
                .foregroundStyle(GTColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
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
