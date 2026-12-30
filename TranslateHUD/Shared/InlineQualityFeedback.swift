import AppKit
import SwiftUI

/// A compact extension of the current HUD. Text is always literal and comes
/// from the immutable submission, never from the clipboard or a later edit.
struct InlineQualityFeedback: View {
    @ObservedObject var model: QualityFeedbackPreview
    let onCancel: @MainActor () -> Void
    let onSubmitted: @MainActor () -> Void
    @Environment(\.panelColors) private var colors
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @State private var showsDetails = false

    private var english: Bool { language.locale.language.languageCode?.identifier == "en" }
    private func label(_ zh: String, _ en: String) -> String { english ? en : zh }

    private var submitLabel: String {
        switch model.phase {
        case .submitting: return label("提交中…", "Sending…")
        case .failed: return label("重试", "Retry")
        case .submitted: return label("已提交", "Sent")
        default: return label("提交", "Submit")
        }
    }

    private func row(_ name: String, value: String, empty: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: name)
                .font(.system(size: 12))
                .foregroundStyle(colors.muted)
                .frame(width: english ? 68 : 50, alignment: .leading)
            Text(verbatim: value.isEmpty ? empty : value)
                .font(.system(size: 13))
                .foregroundStyle(value.isEmpty ? colors.muted : colors.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var details: some View {
        ScrollView {
            Text(verbatim: model.previewText)
                .font(.system(size: 12))
                .foregroundStyle(colors.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(height: 116)
        .background(colors.quietWell, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("quality-feedback-diagnostics")
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if model.hasScreenshot {
                FeedbackScreenshotToggle(model: model, title: label("附上本次截图", "Include screenshot"))
                    .fixedSize()
            }
            Button {
                showsDetails.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showsDetails ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 11)
                    Text(verbatim: label("提交明细", "Details"))
                }
                .foregroundStyle(colors.muted)
            }
            .buttonStyle(.borderless)
            .accessibilityValue(Text(verbatim: showsDetails ? label("已展开", "Expanded") : label("已收起", "Collapsed")))
            .accessibilityIdentifier("quality-feedback-details")

            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Button(action: onCancel) {
                    Text(verbatim: label("取消", "Cancel"))
                        .padding(.horizontal, 11).frame(minWidth: 56, minHeight: 26)
                        .background(colors.chip, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("quality-feedback-cancel")
                let enabled = model.phase == .ready || model.phase == .failed
                Button { model.confirm() } label: {
                    Text(verbatim: submitLabel)
                        .fontWeight(.medium)
                        .foregroundStyle(enabled ? .white : colors.muted)
                        .padding(.horizontal, 11).frame(minWidth: 56, minHeight: 26)
                        .background(enabled ? Color.accentColor : colors.chip, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.borderless)
                .disabled(!enabled)
                .accessibilityIdentifier("quality-feedback-confirm")
            }
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .controlSize(.regular)
    }

    var body: some View {
        VStack(spacing: 0) {
            colors.border.frame(height: 1)
            VStack(alignment: .leading, spacing: 7) {
                row(label("当前原文", "Original"), value: model.report.previewSource,
                    empty: label("未识别到文字", "No text recognized"))
                row(label("当次译文", "Translation"), value: model.report.previewTranslation,
                    empty: label("暂无译文", "No translation"))
                if showsDetails { details }
                if [.adjust, .capabilityUnavailable, .failed].contains(model.phase) {
                    Text(verbatim: model.message)
                        .font(.caption).foregroundStyle(colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("quality-feedback-state")
                }
                actions.padding(.top, 4)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(colors.quietWell)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quality-feedback-inline")
        .task { model.open(savedLoginBlocked: TrialAccountStore.shared.savedLoginBlocked) }
        .onChange(of: model.phase) { _, phase in
            if phase == .submitted { onSubmitted() }
        }
    }
}

/// Both the label and the checkmark activate the same control. If the request
/// becomes immutable during a click, keep the checkmark in sync with its bytes.
private struct FeedbackScreenshotToggle: NSViewRepresentable {
    @ObservedObject var model: QualityFeedbackPreview
    let title: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: context.coordinator,
                              action: #selector(Coordinator.change(_:)))
        button.font = .systemFont(ofSize: 12)
        button.setAccessibilityIdentifier("quality-feedback-screenshot")
        button.allowsMixedState = false
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.model = model
        button.title = title
        button.state = model.includesScreenshot ? .on : .off
        button.isEnabled = model.canChange
    }

    @MainActor final class Coordinator: NSObject {
        weak var model: QualityFeedbackPreview?

        @objc func change(_ sender: NSButton) {
            model?.setScreenshot(sender.state == .on)
            sender.state = model?.includesScreenshot == true ? .on : .off
        }
    }
}
