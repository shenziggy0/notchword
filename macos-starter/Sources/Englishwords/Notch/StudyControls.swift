import SwiftUI

/// 每次查词独立持有。面板测量高度或切换滚动容器时，复用在途请求和已返回的答案。
@MainActor
final class StudySession: ObservableObject {
    @Published var reminder: LookupReminder?
    @Published var example: String?
    @Published private(set) var progress: ReviewAction?
    @Published private(set) var saving = false
    @Published private(set) var saveError = false
    @Published private(set) var explaining = false
    @Published private(set) var answer: String?
    @Published private(set) var issue: String?
    @Published var preview = false
    private var task: Task<Void, Never>?
    var busyChanged: (() -> Void)?

    func mark(_ action: ReviewAction, word: String, store: NotebookStore, entry: Entry? = nil) {
        guard !saving else { return }
        saving = true
        saveError = false
        Task {
            defer { saving = false }
            do {
                try await store.review(word: word, action: action, entry: entry)
                progress = action
            } catch { saveError = true }
        }
    }

    func explain(using translator: TranslationCoordinator, sentence: String, word: String) {
        guard !explaining, answer == nil else { return }
        issue = nil
        explaining = true
        busyChanged?()
        task = Task { [weak self] in
            do {
                let result = try await translator.explain(sentence: sentence, word: word)
                guard !Task.isCancelled else { return }
                self?.answer = result.text
            } catch {
                guard !Task.isCancelled else { return }
                self?.issue = error.localizedDescription
            }
            self?.explaining = false
            self?.task = nil
            self?.busyChanged?()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        explaining = false
    }
}

struct StudyButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(enabled ? Lexicon.link : Lexicon.secondary)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(configuration.isPressed ? Lexicon.selected : Lexicon.subtle, in: Capsule())
            .contentShape(Capsule())
    }
}

struct StudyControls: View {
    @ObservedObject var session: StudySession
    let request: LookupRequest
    let result: LookupResult?
    let notebook: NotebookModel?
    let translator: TranslationCoordinator
    let openSettings: (() -> Void)?

    private var passage: String {
        if let context = request.context, context.selected != nil { return context.sentence }
        return request.text
    }

    private var target: String {
        if let phrase = result?.phraseMatch { return phrase.text }
        if let selected = request.context?.selected { return selected }
        if case .word = TextFilter.classify(request.text) { return request.text }
        return ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reminder = session.reminder, let last = reminder.lastDate {
                Text("第 \(reminder.count + 1) 次查询 · 上次 \(last.formatted(.relative(presentation: .numeric)))")
                    .foregroundStyle(Lexicon.secondary)
            }
            if let example = session.example {
                Text("收藏过的原句").fontWeight(.medium)
                Text(verbatim: example).lineLimit(3).foregroundStyle(Lexicon.secondary)
            }
            FlowLayout(spacing: 8) {
                if let notebook, let word = result?.notebookWord, let reminder = session.reminder {
                    let mastered = session.progress.map { $0 == .mastered } ?? reminder.mastered
                    let focused = session.progress.map { $0 == .focus } ?? reminder.focused
                    Button(mastered ? "已掌握" : "标为已掌握") {
                        session.mark(.mastered, word: word, store: notebook.store)
                    }.disabled(mastered || session.saving)
                    Button(focused ? "已加入重点" : "加入重点复习") {
                        session.mark(.focus, word: word, store: notebook.store, entry: result?.notebookEntry)
                    }.disabled(focused || session.saving)
                }
                Button(session.preview ? "收起讲解" : "AI 讲解") { session.preview.toggle() }
                    .disabled(session.explaining)
            }
            if session.saveError { Text("未能保存复习进度，请重试。") }
            if session.preview {
                explanation
            }
        }
        .buttonStyle(StudyButtonStyle())
        .font(.system(size: 13))
        .padding(.top, 12)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var explanation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: passage).foregroundStyle(Lexicon.secondary)
            if let answer = session.answer {
                Text(verbatim: answer).textSelection(.enabled).lineSpacing(4).font(.system(size: 15))
            } else if session.explaining {
                Text("正在讲解…")
            } else {
                Text("将以上内容发送至设置中的翻译服务，可能产生费用。")
                if let issue = session.issue { Text(verbatim: issue).foregroundStyle(Lexicon.link) }
                HStack {
                    Button("发送并讲解") {
                        session.explain(using: translator, sentence: passage, word: target)
                    }
                    if let openSettings { Button("翻译设置", action: openSettings) }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Lexicon.subtle, in: RoundedRectangle(cornerRadius: 12))
    }
}
