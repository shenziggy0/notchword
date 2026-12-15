import AVFoundation
import Combine

/// 设置和查词共用同一个点读任务。停止时同时取消下载、录音和合成。
@MainActor
final class Speaker: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = Speaker()
    static let unavailable = "无法播放，请检查音频输出或在系统设置中安装英语语音。"

    enum Source: String {
        case bundled = "随包真人录音"
        case commons = "Wikimedia Commons 真人录音"
        case system = "系统合成语音"
    }

    @Published private(set) var playingWord: String?
    @Published private(set) var source: Source?
    @Published private(set) var onlineEnabled: Bool
    @Published private var statusWord: String?
    @Published private var failure: String?
    private(set) var activeIPA: String?
    private var owner: UUID?

    private let catalog: AppResources.PronunciationCatalog?
    private let audio: PronunciationAudio
    private let defaults: UserDefaults
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var utterance: AVSpeechUtterance?
    private var pending: Task<Void, Never>?
    private var requestID = UUID()

    init(catalog: AppResources.PronunciationCatalog? = AppResources.pronunciationCatalog,
         defaults: UserDefaults = .standard, audio: PronunciationAudio? = nil) {
        self.catalog = catalog
        self.defaults = defaults
        self.audio = audio ?? PronunciationAudio()
        onlineEnabled = defaults.object(forKey: "pronunciation.online") as? Bool ?? true
        super.init()
        synthesizer.delegate = self
    }

    func setOnline(_ enabled: Bool) {
        onlineEnabled = enabled
        defaults.set(enabled, forKey: "pronunciation.online")
        if !enabled, pending != nil, let word = playingWord {
            pending?.cancel()
            pending = nil
            requestID = UUID()
            synthesize(word, ipa: activeIPA)
        }
    }

    func clearCache() -> Bool {
        stop()
        source = nil
        statusWord = nil
        return audio.clear()
    }

    func status(for word: String) -> (text: String, credit: URL?)? {
        guard statusWord == word else { return nil }
        if let failure { return (failure, nil) }
        if let source { return (source.rawValue, source == .commons ? PronunciationAudio.urls(for: word)?.credit : nil) }
        return playingWord == word ? ("正在获取发音…", nil) : nil
    }

    func readings(for word: String) -> [AppResources.PronunciationReading] {
        catalog?.readings[word] ?? []
    }

    func isPlaying(_ word: String, owner: UUID? = nil) -> Bool {
        playingWord == word && self.owner == owner
    }

    func speak(_ input: String, reading: AppResources.PronunciationReading? = nil, owner: UUID? = nil) {
        guard let word = PronunciationAudio.playbackKey(input) else { return }
        let ipa = reading?.ipa ?? readings(for: word).first?.ipa
        let toggleOff = isPlaying(word, owner: owner) && activeIPA == ipa
        stop()
        guard !toggleOff else { return }

        self.owner = owner
        statusWord = word
        playingWord = word
        activeIPA = ipa
        source = nil
        failure = nil

        // 同形异音词用显式 IPA，通用文件名不能保证对应选中的读法。
        if ipa != nil || catalog?.unavailableReason(for: word) == .ambiguous {
            synthesize(word, ipa: ipa)
        } else if let url = catalog?.url(for: word),
                  let recording = try? AVAudioPlayer(contentsOf: url),
                  play(recording, source: .bundled) {
            return
        } else {
            playCommonsOrSynthesize(word)
        }
    }

    // 短语包含多个词，只把实际命中的短语交给系统语音，不向录音站点发送原句。
    func speakPhrase(_ phrase: String, owner: UUID?) {
        let toggleOff = isPlaying(phrase, owner: owner)
        stop()
        guard !toggleOff, !phrase.isEmpty else { return }
        self.owner = owner
        statusWord = phrase
        playingWord = phrase
        source = nil
        failure = nil
        synthesize(phrase, ipa: nil)
    }

    func stop(owner: UUID? = nil) {
        if let owner, self.owner != owner { return }
        self.owner = nil
        requestID = UUID()
        pending?.cancel()
        pending = nil
        let previous = player
        player = nil
        previous?.stop()
        if utterance != nil {
            utterance = nil
            synthesizer.stopSpeaking(at: .immediate)
        }
        playingWord = nil
        activeIPA = nil
    }

    private func playCommonsOrSynthesize(_ word: String) {
        if let cached = audio.cached(word) {
            if playMP3(cached) { return }
            audio.discard(word)
        }
        guard onlineEnabled, PronunciationAudio.key(word) != nil else {
            synthesize(word, ipa: nil)
            return
        }
        source = nil
        let id = requestID
        pending = Task { [weak self, audio] in
            let data = try? await audio.download(word)
            guard let self, !Task.isCancelled, requestID == id else { return }
            pending = nil
            if let data, playMP3(data) {
                audio.save(data, for: word)
            } else {
                synthesize(word, ipa: nil)
            }
        }
    }

    private func playMP3(_ data: Data) -> Bool {
        guard let recording = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.mp3.rawValue) else { return false }
        return play(recording, source: .commons)
    }

    private func play(_ recording: AVAudioPlayer, source: Source) -> Bool {
        guard (0.08...15).contains(recording.duration), recording.prepareToPlay() else { return false }
        recording.delegate = self
        guard recording.play() else { return false }
        player = recording
        self.source = source
        return true
    }

    static func speech(_ word: String, ipa: String?, voice: AVSpeechSynthesisVoice) -> AVSpeechUtterance {
        let speech: AVSpeechUtterance
        if let ipa {
            speech = AVSpeechUtterance(attributedString: NSAttributedString(
                string: word, attributes: [NSAttributedString.Key(rawValue: AVSpeechSynthesisIPANotationAttribute): ipa]))
        } else {
            speech = AVSpeechUtterance(string: word)
        }
        speech.voice = voice
        speech.rate = AVSpeechUtteranceDefaultSpeechRate
        return speech
    }

    private func synthesize(_ word: String, ipa: String?) {
        guard let voice = AVSpeechSynthesisVoice(language: "en-US") ??
            AVSpeechSynthesisVoice.speechVoices().first(where: { $0.language.hasPrefix("en-") }) else {
            fail()
            return
        }
        let speech = Self.speech(word, ipa: ipa, voice: voice)
        utterance = speech
        source = .system
        synthesizer.speak(speech)
    }

    private func fail() {
        stop()
        source = nil
        failure = Self.unavailable
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finish(player, succeeded: flag)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finish(player, succeeded: false)
    }

    private func finish(_ recording: AVAudioPlayer, succeeded: Bool) {
        guard player === recording, let word = playingWord else { return }
        player = nil
        if succeeded {
            playingWord = nil
        } else {
            recording.stop()
            if source == .bundled {
                playCommonsOrSynthesize(word)
            } else {
                audio.discard(word)
                synthesize(word, ipa: nil)
            }
        }
    }

    private struct SpeechReference: @unchecked Sendable { let value: AVSpeechUtterance }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish speech: AVSpeechUtterance) {
        complete(speech, failed: false)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel speech: AVSpeechUtterance) {
        complete(speech, failed: true)
    }

    private nonisolated func complete(_ speech: AVSpeechUtterance, failed: Bool) {
        DispatchQueue.main.async { [weak self, reference = SpeechReference(value: speech)] in
            guard let self, utterance === reference.value else { return }
            utterance = nil
            if failed { fail() } else { playingWord = nil }
        }
    }
}
