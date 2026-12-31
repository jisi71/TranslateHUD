import SwiftUI

struct SpeechButton: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let text: String
    let id: String
    @ObservedObject var speech: SpeechController

    private var active: Bool { speech.speakingID == id }
    private var loading: Bool { speech.loadingID == id }
    private var title: String {
        if loading { return language.text("正在准备朗读，点击停止") }
        if active { return language.text("停止朗读") }
        return language.text(id == "translation.original" ? "朗读原文" : "朗读译文")
    }

    var body: some View {
        Button {
            speech.toggle(text: text, id: id)
        } label: {
            Group {
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: active ? "stop.fill" : "speaker.wave.2.fill")
                }
            }
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? Color.accentColor : Color.secondary)
        .disabled(!active && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .help(active ? title : title + " · " + language.text("朗读时，仅将本次文字发送给 MOSS 生成语音。"))
        .accessibilityLabel(title)
        .accessibilityIdentifier(id + ".play")
        .onDisappear { if active { speech.stop() } }
    }
}
