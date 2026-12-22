import AppKit
import SwiftUI

// Command Line Tools 不带 SwiftUI 宏插件，直接引用 State 属性包装器。
private typealias ResultViewState<Value> = State<Value>

/// 顶部留出摄像头空间。长释义只滚动下方文字，内容始终与屏幕边缘对齐。
struct NotchViewport<Content: View>: View {
    let width: CGFloat
    let topInset: CGFloat
    var maxHeight: CGFloat?
    var compact = false
    var onHeightChanged: ((CGFloat) -> Void)? = nil
    @ViewBuilder let content: () -> Content

    private var measuredContent: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { onHeightChanged?($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: topInset).accessibilityHidden(true)
            if let maxHeight {
                ScrollView { measuredContent }
                    .frame(height: max(0, maxHeight - topInset))
            } else {
                measuredContent
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .notchSurface(compact: compact)
    }
}

struct ResultView: View {
    let state: LookupState
    let mode: PanelController.Mode
    let topInset: CGFloat
    let width: CGFloat
    let maxHeight: CGFloat?
    var showWordParts = true
    let lookupShortcut: String
    var notebook: NotebookModel? = nil
    var study: StudySession?
    var translator: TranslationCoordinator?
    var relatedWords: ((Int32, String) async -> [Entry])? = nil
    var lookupRelated: ((String, LookupRequest) -> Void)? = nil
    var lookupPrevious: ((String, NSScreen?) -> Void)? = nil
    @ResultViewState private var morphologyExpanded = false
    @ResultViewState private var family: [Entry] = []
    @ResultViewState private var familyRoot: String?
    @ResultViewState private var loadingFamily = false
    @ResultViewState private var familyRevision = 0
    @ResultViewState private var savingExample = false
    @ResultViewState private var exampleStatus = ""
    @ResultViewState private var savingInProgress = false
    var pronunciationOwner: UUID? = nil
    var onBackToSubtitle: (() -> Void)? = nil
    var onOpenTranslationSettings: (() -> Void)? = nil
    var onHeightChanged: ((CGFloat) -> Void)? = nil
    var onExpand: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onAccessibilityFocusChanged: ((Bool) -> Void)? = nil
    var isStaticPreview = false

    @ObservedObject private var speaker = Speaker.shared
    @AccessibilityFocusState(for: .voiceOver) private var accessibilityFocus: Focus?
    @ResultViewState private var focusHeadingOnExpand = false
    @ScaledMetric(relativeTo: .largeTitle) private var headwordSize: CGFloat = 38
    @ScaledMetric(relativeTo: .body) private var definitionSize: CGFloat = 15
    @ScaledMetric(relativeTo: .title2) private var translationSize: CGFloat = 18

    private enum Focus: Hashable {
        case expand, back, heading, source, trigger, definition, note, speech, favorite, phonetic, input
        case morphology, segment(Int), origin, shortcut, dismiss, translationSettings
    }

    var body: some View {
        NotchViewport(width: width, topInset: topInset, maxHeight: maxHeight,
                      compact: mode == .compact, onHeightChanged: onHeightChanged) {
            if mode == .compact {
                compactContent
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if let onBackToSubtitle {
                        Button(action: onBackToSubtitle) {
                            Label("返回字幕", systemImage: "chevron.backward").font(.callout.weight(.medium))
                                .padding(.horizontal, 12).frame(minHeight: 40)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .lexiconGlass(in: Capsule())
                        .accessibilityFocused($accessibilityFocus, equals: .back)
                        .padding(.bottom, 10)
                    }
                    if let previous = state.request.previous, let lookupPrevious {
                        Button("返回 \(previous)") { lookupPrevious(previous, state.request.screen) }
                            .padding(.bottom, 8)
                    }
                    expandedContent
                }
                .padding(.horizontal, 22)
                .padding(.top, 10)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onChange(of: mode) {
            if mode == .expanded, focusHeadingOnExpand {
                focusHeadingOnExpand = false
                accessibilityFocus = .heading
            }
        }
        .onChange(of: accessibilityFocus != nil) { _, inside in
            onAccessibilityFocusChanged?(inside)
        }
    }

    private var compactContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let onExpand {
                    Button {
                        focusHeadingOnExpand = accessibilityFocus == .expand
                        onExpand()
                    } label: {
                        compactRow
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(compactTitle)，\(compactSubtitle)")
                    .accessibilityHint("展开查词结果")
                    .accessibilityFocused($accessibilityFocus, equals: .expand)
                } else {
                    compactRow
                }
                if let word = pronunciationWord {
                    pronunciationButton(word)
                }
                if let onBackToSubtitle {
                    Button(action: onBackToSubtitle) {
                        Image(systemName: "chevron.backward")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .buttonStyle(LexiconIconButtonStyle())
                    .accessibilityLabel("返回字幕")
                    .accessibilityFocused($accessibilityFocus, equals: .back)
                    .help("返回字幕")
                }
            }
            pronunciationStatus
                .padding(.bottom, 4)
        }
        .padding(.leading, 15)
        .padding(.trailing, 8)
    }

    private var compactRow: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(compactTitle)
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(Lexicon.ink)
                    .lineLimit(1)
                if !compactSubtitle.isEmpty {
                    Text(compactSubtitle)
                        .font(.system(size: 13)).foregroundStyle(Lexicon.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if onExpand != nil {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Lexicon.secondary)
            }
        }
        .padding(.vertical, 7)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }

    private var pronunciationWord: String? {
        let request = state.request
        switch state {
        case .loading: return nil
        case .result(_, let result):
            guard result.kind == .word else { return nil }
            if result.phrase == nil, let phrase = result.phraseMatch { return phrase.text }
        default:
            guard request.mode == .lookup else { return nil }
        }
        guard case .word(let normalized) = TextFilter.classify(request.text) else { return nil }
        let edge = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: #""'“”‘’()[]{}.,!?;:「」『』【】《》"#))
        return PronunciationAudio.playbackKey(request.text.trimmingCharacters(in: edge))
            ?? PronunciationAudio.playbackKey(normalized)
    }

    private var pronunciationHeadword: String? {
        guard let word = pronunciationWord, case .result(_, let result) = state,
              let headword = PronunciationAudio.playbackKey(result.title), headword != word else { return nil }
        return headword
    }

    private var pronunciationWords: [String] {
        var words = [pronunciationWord, pronunciationHeadword].compactMap { $0 }
        if case .result(_, let result) = state, let phrase = result.phraseMatch { words.append(phrase.text) }
        return words
    }

    @ViewBuilder
    private var pronunciationStatus: some View {
        if let status = pronunciationWords.compactMap({ speaker.status(for: $0) }).first {
            Group {
                if let credit = status.credit {
                    Link(status.text + " · 署名与许可", destination: credit)
                } else {
                    Text(status.text).foregroundStyle(Lexicon.secondary)
                }
            }
            .font(.system(size: 13))
        }
    }

    private var compactTitle: String {
        if let word = pronunciationWord { return word }
        switch state {
        case .loading: return "查询中…"
        case .result(_, let result):
            return result.kind == .sentence ? "翻译" : (result.title.isEmpty ? result.input : result.title)
        case .miss: return "未收录"
        case .failure: return "查询失败"
        case .languagePackRequired: return "缺少语言包"
        }
    }

    private var compactSubtitle: String {
        switch state {
        case .loading(let request): return request.text
        case .miss(let request): return pronunciationWord == nil ? request.text : "未收录"
        case .result(_, let result): return result.phrase ?? firstLine(result.body)
        case .failure(_, let message), .languagePackRequired(_, let message): return firstLine(message)
        }
    }

    @ViewBuilder
    private var expandedContent: some View {
        switch state {
        case .loading(let request):
            status(title: "正在查询", message: request.text)
        case .result(_, let result):
            if result.kind == .sentence {
                Text(result.originalText ?? result.input)
                    .font(.system(size: translationSize, weight: .semibold)).foregroundStyle(Lexicon.ink)
                    .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                    .accessibilityFocused($accessibilityFocus, equals: .heading)
                Text(result.body)
                    .font(.system(size: definitionSize)).foregroundStyle(Lexicon.ink)
                    .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Lexicon.subtle, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.top, 12)
                    .accessibilityFocused($accessibilityFocus, equals: .definition)
            } else {
                header(result)
                Divider().padding(.top, 12)
                if let phrase = result.phraseMatch {
                    if result.phrase != nil {
                        phraseCard(phrase)
                    } else if phrase.text.lowercased() != phrase.canonical {
                        Text("原形 \(phrase.canonical)").foregroundStyle(Lexicon.link).padding(.top, 8)
                    }
                }
                ForEach(result.readings, id: \.self) { reading in
                    Text(reading).foregroundStyle(Lexicon.ink).padding(.top, 8)
                }
                Text(result.body)
                    .font(.system(size: definitionSize)).foregroundStyle(Lexicon.ink)
                    .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.top, 12)
                    .accessibilityFocused($accessibilityFocus, equals: .definition)
                if let original = result.originalText {
                    Text(original)
                        .font(.system(size: definitionSize - 1)).foregroundStyle(Lexicon.secondary)
                        .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.top, 8)
                }
                if let notebook, let word = result.notebookWord, let context = state.request.context,
                   context.selected.map({ TextFilter.normalizeWord($0) == result.input }) == true {
                    exampleControls(notebook, word: word, context: context, result: result)
                }
                if showWordParts, !result.segments.isEmpty { morphology(result) }
            }
            if let note = result.note {
                Text(note).font(.callout).foregroundStyle(Lexicon.link)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
                    .accessibilityFocused($accessibilityFocus, equals: .note)
            }
            studyControls(result)
            sourceLine(result)
            footer
        case .miss(let request):
            status(title: "未收录", message: "词典里没有「\(request.text)」。选中一句话可以直接翻译。")
        case .failure(_, let message):
            status(title: "没能完成查询", message: message)
            studyControls(nil)
        case .languagePackRequired(_, let message):
            status(title: "缺少语言包", message: message, settingsAction: onOpenTranslationSettings)
            studyControls(nil)
        }
    }

    @ViewBuilder private func studyControls(_ result: LookupResult?) -> some View {
        if let study, let translator, state.request.trigger != .example {
            switch TextFilter.classify(state.request.text) {
            case .rejected: EmptyView()
            default:
                StudyControls(session: study, request: state.request, result: result, notebook: notebook,
                              translator: translator, openSettings: onOpenTranslationSettings)
            }
        }
    }

    private func phraseCard(_ phrase: PhraseMatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: phrase.text).font(.headline).foregroundStyle(Lexicon.link)
                pronunciationButton(phrase.text)
                Spacer(minLength: 0)
                if let notebook {
                    NotebookStar(model: notebook, word: phrase.canonical,
                                 entry: Entry(word: phrase.canonical, translation: phrase.gloss, dictionary: "内置短语"))
                }
            }
            if phrase.text.lowercased() != phrase.canonical {
                Text("原形 \(phrase.canonical)").font(.callout).foregroundStyle(Lexicon.secondary)
            }
            Text(verbatim: phrase.gloss).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Lexicon.subtle, in: RoundedRectangle(cornerRadius: 12))
        .padding(.top, 10)
    }

    private func saveExample(_ notebook: NotebookModel, word: String, context: LookupContext, meaning: String) {
        savingInProgress = true
        Task {
            let saved = await notebook.saveExample(word: word, context: context, meaning: meaning)
            exampleStatus = saved ? (word.contains(" ") ? "已收藏短语和原句" : "已收藏原句") : (notebook.error ?? "保存失败")
            savingInProgress = false
            if saved { savingExample = false }
        }
    }

    private func exampleControls(_ notebook: NotebookModel, word: String, context: LookupContext,
                                 result: LookupResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if savingExample {
                Text(context.sentence).fixedSize(horizontal: false, vertical: true)
                if let phrase = result.phraseMatch {
                    Button("收藏短语和原句 · \(phrase.canonical)") {
                        saveExample(notebook, word: phrase.canonical, context: phrase.context, meaning: phrase.gloss)
                    }.disabled(savingInProgress)
                }
                ForEach(Array((result.readings + [firstLine(result.body)]).enumerated()),
                        id: \.offset) { _, meaning in
                    Button("保存 · \(firstLine(meaning))") {
                        saveExample(notebook, word: word, context: context, meaning: meaning)
                    }.disabled(savingInProgress)
                }
                Button("取消") { savingExample = false }.disabled(savingInProgress)
            } else {
                Button("连同原句收藏") { savingExample = true }
            }
            if !exampleStatus.isEmpty { Text(exampleStatus).font(.callout) }
        }
        .buttonStyle(StudyButtonStyle())
        .padding(.top, 10)
    }

    private func sourceLine(_ result: LookupResult) -> some View {
        HStack(spacing: 8) {
            Text(result.kind == .word && result.originalText != nil ? "\(result.source) · Apple 本地翻译" : result.source)
                .fontWeight(.semibold)
                .accessibilityFocused($accessibilityFocus, equals: .source)
            Text(state.request.trigger.label)
                .accessibilityFocused($accessibilityFocus, equals: .trigger)
        }
        .font(.system(size: 13))
        .foregroundStyle(Lexicon.secondary)
        .padding(.top, 14)
    }

    private func pronunciationButton(_ word: String, isHeadword: Bool = false) -> some View {
        let speaking = speaker.isPlaying(word, owner: pronunciationOwner)
        let label = (speaking ? "停止播放" : "播放") + (isHeadword ? "词头 " : "发音 ") + word
        let readings = speaker.readings(for: word)
        return HStack(spacing: 2) {
            Button {
                if speaking { speaker.stop(owner: pronunciationOwner) }
                else if word.contains(where: { $0.isWhitespace }) { speaker.speakPhrase(word, owner: pronunciationOwner) }
                else { speaker.speak(word, owner: pronunciationOwner) }
            } label: {
                LexiconIcon(speaking ? .stop : .volume, size: 17)
            }
            .buttonStyle(LexiconIconButtonStyle(active: speaking))
            .help(label)
            .accessibilityLabel(label)
            .accessibilityValue(speaker.status(for: word)?.text ?? "")
            .accessibilityFocused($accessibilityFocus, equals: isHeadword ? .input : .speech)

            if !readings.isEmpty {
                Menu {
                    ForEach(readings) { reading in
                        Button("/\(reading.ipa)/ \(reading.label)") {
                            speaker.speak(word, reading: reading, owner: pronunciationOwner)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 10))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("选择 \(word) 的读音")
                .help("选择 \(word) 的读音")
            }
        }
    }

    private func header(_ result: LookupResult) -> some View {
        let title = pronunciationWord ?? (result.title.isEmpty ? result.input : result.title)
        let phonetic = [Self.displayPhonetic(result.phonetic), result.pos].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Text(title)
                    .font(.system(size: headwordSize, weight: .semibold))
                    .foregroundStyle(Lexicon.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($accessibilityFocus, equals: .heading)
                if let word = pronunciationWord { pronunciationButton(word) }
                Spacer(minLength: 0)
                if state.request.trigger != .example, let notebook, let word = result.notebookWord {
                    NotebookStar(model: notebook, word: word, entry: result.notebookEntry)
                        .accessibilityFocused($accessibilityFocus, equals: .favorite)
                }
            }
            HStack(spacing: 5) {
                if let headword = pronunciationHeadword {
                    Text("原形 \(headword)").fontWeight(.semibold)
                    pronunciationButton(headword, isHeadword: true)
                }
                if !phonetic.isEmpty {
                    Text(phonetic)
                        .accessibilityFocused($accessibilityFocus, equals: .phonetic)
                }
            }
            .font(.system(size: 15)).foregroundStyle(Lexicon.secondary)
            pronunciationStatus
            if !result.tags.isEmpty {
                Text(result.tags.joined(separator: " · "))
                    .font(.system(size: 13)).foregroundStyle(Lexicon.secondary)
            }
        }
    }

    private func morphology(_ result: LookupResult) -> some View {
        let firstRoot = result.segments.first { $0.role == "root" && $0.partID != nil }
        let canLoadFamily = firstRoot != nil && relatedWords != nil
        let summary = result.segments.map { $0.label }.joined(separator: " + ")

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("词根词缀")
                    .fontWeight(.semibold)
                Text(summary)
                    .foregroundStyle(Lexicon.secondary)
                    .lineLimit(1)
                    .accessibilityFocused($accessibilityFocus, equals: .morphology)
                Spacer(minLength: 0)
                Button {
                    morphologyExpanded.toggle()
                    if morphologyExpanded, familyRoot == nil,
                       let root = firstRoot, let id = root.partID, let relatedWords {
                        loadFamily(id: id, root: root.label, word: result.title, using: relatedWords)
                    }
                } label: {
                    Label(morphologyExpanded ? "收起" : (canLoadFamily ? "查看同族词" : "查看拆词"),
                          systemImage: morphologyExpanded ? "chevron.up" : "chevron.down")
                        .fontWeight(.medium)
                        .fixedSize()
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Lexicon.link)
            }
            .font(.system(size: 13))

            if morphologyExpanded {
                morphologyDetails(result)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Lexicon.subtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.top, 14)
    }

    @ViewBuilder
    private func morphologyDetails(_ result: LookupResult) -> some View {
        FlowLayout(spacing: 7, lineSpacing: 7) {
            ForEach(Array(result.segments.enumerated()), id: \.offset) { index, segment in
                if segment.role == "root", let id = segment.partID, let relatedWords {
                    Button {
                        loadFamily(id: id, root: segment.label, word: result.title, using: relatedWords)
                    } label: { SegmentChip(seg: segment, opensFamily: true) }
                    .buttonStyle(.plain)
                    .accessibilityHint("查看同族词")
                    .accessibilityFocused($accessibilityFocus, equals: .segment(index))
                } else {
                    SegmentChip(seg: segment)
                        .accessibilityFocused($accessibilityFocus, equals: .segment(index))
                }
            }
        }
        if let familyRoot {
            let heading = loadingFamily ? "正在查找同族词…" :
                family.isEmpty ? "暂无 \(familyRoot) 同族词" : "\(familyRoot) 的同族词"
            Text(heading).font(.callout.weight(.semibold))
            ForEach(family, id: \.word) { item in
                Button("\(item.word) · \(firstLine(item.translation))") { lookupRelated?(item.word, state.request) }
                    .buttonStyle(.plain).foregroundStyle(Lexicon.link)
            }
        }
        if !result.origin.isEmpty {
            Text(result.origin).font(.callout).foregroundStyle(Lexicon.secondary)
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("词源，\(result.origin)")
                .accessibilityFocused($accessibilityFocus, equals: .origin)
        }
    }

    private func loadFamily(id: Int32, root: String, word: String,
                            using relatedWords: @escaping (Int32, String) async -> [Entry]) {
        familyRevision += 1
        let revision = familyRevision
        familyRoot = root
        family = []
        loadingFamily = true
        Task {
            let entries = await relatedWords(id, word)
            guard familyRevision == revision else { return }
            family = entries
            loadingFamily = false
        }
    }

    private var footer: some View {
        HStack(spacing: 7) {
            HStack(spacing: 7) {
                Text(lookupShortcut).font(.system(size: 11, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Lexicon.subtle, in: RoundedRectangle(cornerRadius: 5))
                Text("查词")
            }
            .accessibilityElement(children: .combine)
            .accessibilityFocused($accessibilityFocus, equals: .shortcut)
            Spacer()
            if let onDismiss {
                Button(action: onDismiss) {
                    HStack(spacing: 5) {
                        Text("Esc").fontWeight(.semibold)
                        Text("收起")
                    }.padding(.horizontal, 12).frame(minHeight: 40)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .lexiconGlass(in: Capsule())
                .accessibilityLabel("收起面板")
                .accessibilityFocused($accessibilityFocus, equals: .dismiss)
            } else {
                Text("Esc  收起")
            }
        }
        .font(.system(size: 13)).foregroundStyle(Lexicon.secondary)
        .padding(.top, 12)
    }

    private func status(title: String, message: String, settingsAction: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                if case .loading = state, !isStaticPreview {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else {
                    Image(systemName: "info.circle").foregroundStyle(Lexicon.link).accessibilityHidden(true)
                }
                Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($accessibilityFocus, equals: .heading)
            }
            Text(message).font(.body).foregroundStyle(Lexicon.secondary)
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(.top, 9)
                .accessibilityFocused($accessibilityFocus, equals: .definition)
            if let word = pronunciationWord {
                HStack(spacing: 6) {
                    Text(word).font(.callout.weight(.semibold))
                    pronunciationButton(word)
                    pronunciationStatus
                }
                .padding(.top, 4)
            }
            if let settingsAction {
                Button(action: settingsAction) {
                    Label("打开翻译设置", systemImage: "gearshape")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(Lexicon.accent, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
                .accessibilityFocused($accessibilityFocus, equals: .translationSettings)
            }
            footer
        }
        .foregroundStyle(Lexicon.ink)
    }

    /// ECDICT 的音标不带斜杠，展示时补上，保持词典排版习惯。
    static func displayPhonetic(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("[") { return trimmed }
        return "/\(trimmed)/"
    }

    private func firstLine(_ text: String) -> String {
        text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
    }
}

// MARK: - 语素片段

/// 标签按自然宽度换行，单个超长释义可以占满一行并继续向下换行。
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0

        for subview in subviews {
            let size = measured(subview, limit: maxWidth)
            if x > 0, x + size.width > maxWidth {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            x += size.width
            widest = max(widest, x)
            lineHeight = max(lineHeight, size.height)
            x += spacing
        }
        return CGSize(width: proposal.width ?? widest, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = measured(subview, limit: bounds.width)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += lineHeight + lineSpacing
                x = bounds.minX
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }

    private func measured(_ subview: LayoutSubview, limit: CGFloat) -> CGSize {
        let natural = subview.sizeThatFits(.unspecified)
        guard natural.width > limit else { return natural }
        return subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
    }
}

struct SegmentChip: View {
    let seg: Segment
    var opensFamily = false

    private var roleName: String {
        switch seg.role {
        case "prefix": "前缀"
        case "suffix": "后缀"
        default: "词根"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(seg.label).font(.system(size: 16, weight: .semibold, design: .rounded))
                if opensFamily {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Lexicon.link).accessibilityHidden(true)
                }
                Text(roleName).font(.system(size: 11)).foregroundStyle(Lexicon.secondary)
            }
            Text(seg.gloss).font(.system(size: 12)).foregroundStyle(Lexicon.secondary)
        }
        .foregroundStyle(Lexicon.ink)
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(opensFamily ? Lexicon.selected : Lexicon.surface, in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
    }
}
