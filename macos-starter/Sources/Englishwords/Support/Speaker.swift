import AVFoundation
import Combine

/// 词条和设置试听共用一个播放器，同一时刻只播放一段真人录音。
@MainActor
final class Speaker: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = Speaker()

    @Published private(set) var playingWord: String?
    @Published private var failure: (word: String, message: String)?

    private let catalog: AppResources.PronunciationCatalog?
    private var player: AVAudioPlayer?

    init(catalog: AppResources.PronunciationCatalog? = AppResources.pronunciationCatalog) {
        self.catalog = catalog
    }

    func failure(for word: String) -> String? {
        failure?.word == word ? failure?.message : nil
    }

    func speak(_ word: String) {
        guard !word.isEmpty else { return }
        let toggleOff = playingWord == word
        let previousPlayer = player
        player = nil
        previousPlayer?.stop()
        playingWord = nil
        failure = nil
        guard !toggleOff else { return }

        switch catalog?.unavailableReason(for: word) {
        case .ambiguous:
            failure = (word, "需区分读音")
            return
        case .missing:
            failure = (word, "暂无真人发音")
            return
        case nil:
            break
        }

        guard let url = catalog?.url(for: word) else {
            failure = (word, "录音播放失败")
            return
        }
        do {
            let recording = try AVAudioPlayer(contentsOf: url)
            recording.delegate = self
            guard recording.play() else {
                failure = (word, "录音播放失败")
                return
            }
            player = recording
            playingWord = word
        } catch {
            FileLog.write("随包录音播放失败：\(error.localizedDescription)")
            failure = (word, "录音播放失败")
        }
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
        playingWord = nil
        if !succeeded {
            recording.stop()
            failure = (word, "录音播放失败")
        }
    }
}
