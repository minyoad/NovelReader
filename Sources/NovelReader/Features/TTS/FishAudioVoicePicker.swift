#if canImport(SwiftUI)
import SwiftUI
import NovelKit

/// Voice picker for fish.audio: load the popular voices from the library and
/// select one, or paste an ID for anything not in the list.
///
/// Main-actor bound because it owns the fetch task and its loading state; the
/// network call itself runs off the actor through `FishAudioVoiceList`.
@MainActor
struct FishAudioVoicePicker: View {
    let service: Binding<SpeechServiceSettings>
    var proxy: String = ""

    @State private var models: [FishAudioModel] = []
    @State private var state: State = .idle
    @State private var showManualEntry = false
    @State private var manualID = ""

    enum State: Equatable {
        case idle, loading, loaded, failed(String)
    }

    var body: some View {
        LabeledContent("音色") {
            HStack {
                Text(displayName)
                    .foregroundStyle(selectedID.isEmpty ? .secondary : .primary)
                Menu {
                    Button("默认声音（不选音色）") {
                        service.wrappedValue.voice = ""
                    }
                    if !selectedID.isEmpty {
                        Button("清除当前音色") {
                            service.wrappedValue.voice = ""
                        }
                    }
                    Button("手动输入音色 ID…") {
                        manualID = selectedID
                        showManualEntry = true
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote)
                }
            }
        }
        .onTapGesture { Task { await loadIfNeeded() } }

        if case .failed(let message) = state {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption2).foregroundStyle(.orange)
        }

        if state == .loading {
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
        } else {
            // Recommended narration voices first — usable before any network
            // call and immune to the library's meme-heavy popularity ranking —
            // then the fetched popular list once loaded.
            let recommended = FishAudioVoiceList.recommended.filter { $0.id != selectedID }
            let fetched = models.filter { model in
                !FishAudioVoiceList.recommended.contains { $0.id == model.id }
            }.prefix(18)
            if !recommended.isEmpty || !models.isEmpty {
                Text("推荐 · 小说朗读")
                    .font(.caption).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                    ForEach(recommended) { model in
                        voiceCard(model)
                    }
                }
                if !fetched.isEmpty {
                    Text("音色库热门")
                        .font(.caption).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                        ForEach(Array(fetched)) { model in
                            voiceCard(model)
                        }
                    }
                }
            }
        }

        TextField("音色 ID（可手动粘贴）", text: Binding(
            get: { service.wrappedValue.voice },
            set: { service.wrappedValue.voice = $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        ))
        .multilineTextAlignment(.trailing)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.footnote)
        .alert("手动输入音色 ID", isPresented: $showManualEntry) {
            TextField("32 位十六进制 ID", text: $manualID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("确定") { service.wrappedValue.voice = manualID.trimmingCharacters(in: .whitespacesAndNewlines) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("在 fish.audio 音色页面复制模型 ID 粘贴到这里。")
        }
    }

    private func voiceCard(_ model: FishAudioModel) -> some View {
        Button {
            service.wrappedValue.voice = model.id
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .lineLimit(1)
                    .font(.footnote)
                Text("\(model.taskCount) 次使用")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(model.id == selectedID ? Color.accentColor.opacity(0.18) : Color(.secondarySystemFill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(model.id == selectedID ? Color.accentColor : .clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var selectedID: String {
        service.wrappedValue.voice.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var displayName: String {
        let id = selectedID
        guard !id.isEmpty else { return "默认声音" }
        if let model = models.first(where: { $0.id == id }) {
            return model.title
        }
        return FishAudioVoiceList.recommended.first { $0.id == id }?.title ?? id
    }

    private func loadIfNeeded() async {
        let key = service.wrappedValue.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            state = .failed("先填写 API Key 再加载音色列表")
            return
        }
        if state == .loaded || state == .loading { return }
        state = .loading
        do {
            let fetched = try await FishAudioVoiceList.fetch(apiKey: key, proxy: proxy)
            models = fetched
            state = .loaded
        } catch {
            state = .failed("音色列表加载失败：\(error.localizedDescription)")
        }
    }
}
#endif
