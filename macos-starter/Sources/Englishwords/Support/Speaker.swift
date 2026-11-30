import AVFoundation
import Combine

/// 单词朗读共用一个播放状态，设置试听和查词面板不会叠音。
@MainActor
final class Speaker: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = Speaker()
    static let failureMessage = "无法朗读，请检查音频输出或安装英语声音。"

    @Published private(set) var playingWord: String?
    @Published private(set) var failedWord: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var utterance: AVSpeechUtterance?
    private var recording: (player: AVAudioPlayer, fallbackRate: Double)?

    /// 跨线程只保留对象用于身份比较，语句的状态始终在主线程读写。
    private struct UtteranceReference: @unchecked Sendable {
        let value: AVSpeechUtterance
    }

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, voiceID: String = "", rate: Double = 0.48) {
        guard !text.isEmpty else { return }
        let toggleOff = playingWord == text
        stop()
        failedWord = nil
        guard !toggleOff else { return }

        playingWord = text
        if !voiceID.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: voiceID), voice.language.hasPrefix("en-") {
            synthesize(text, rate: rate, voice: voice)
            return
        }
        if let url = AppResources.pronunciationURL(for: text), playRecording(url, rate: rate) { return }
        synthesize(text, rate: rate)
    }

    private func stop() {
        let player = recording?.player
        recording = nil
        player?.stop()
        if utterance != nil {
            utterance = nil
            synthesizer.stopSpeaking(at: .immediate)
        }
        playingWord = nil
    }

    private func playRecording(_ url: URL, rate: Double) -> Bool {
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            guard player.play() else { return false }
            recording = (player, rate)
            return true
        } catch {
            FileLog.write("随包录音播放失败，改用系统语音：\(error.localizedDescription)")
            return false
        }
    }

    private static func automaticVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en-") }
        let best = voices.max { lhs, rhs in
            if lhs.quality != rhs.quality { return lhs.quality.rawValue < rhs.quality.rawValue }
            return lhs.language != "en-US" && rhs.language == "en-US"
        }
        if let best, best.quality != .default { return best }
        return AVSpeechSynthesisVoice(language: "en-US") ?? best
    }

    private func synthesize(_ word: String, rate: Double, voice: AVSpeechSynthesisVoice? = nil) {
        guard let voice = voice ?? Self.automaticVoice() else {
            failedWord = word
            playingWord = nil
            return
        }
        let speech = AVSpeechUtterance(string: word)
        speech.voice = voice
        speech.rate = Float(min(0.65, max(0.15, rate)))
        utterance = speech
        synthesizer.speak(speech)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finishRecording(player, succeeded: flag)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finishRecording(player, succeeded: false)
    }

    private func finishRecording(_ player: AVAudioPlayer, succeeded: Bool) {
        guard let current = recording, player === current.player, let word = playingWord else { return }
        recording = nil
        if succeeded {
            playingWord = nil
        } else {
            player.stop()
            synthesize(word, rate: current.fallbackRate)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishSynthesis(utterance, cancelled: false)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishSynthesis(utterance, cancelled: true)
    }

    private nonisolated func finishSynthesis(_ speech: AVSpeechUtterance, cancelled: Bool) {
        DispatchQueue.main.async { [weak self, reference = UtteranceReference(value: speech)] in
            guard let self, reference.value === self.utterance else { return }
            self.utterance = nil
            if cancelled { self.failedWord = self.playingWord }
            self.playingWord = nil
        }
    }
}
