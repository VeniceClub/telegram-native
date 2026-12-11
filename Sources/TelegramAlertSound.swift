import AppKit

struct MessageAlertQueue {
    private var playing = false
    private var pending = false

    mutating func request(queueIfBusy: Bool) -> Bool {
        guard !playing else {
            if queueIfBusy { pending = true }
            return false
        }
        playing = true
        return true
    }

    mutating func finished() -> Bool {
        let replay = pending
        pending = false
        playing = replay
        return replay
    }

    mutating func discardPending() {
        pending = false
    }
}

@MainActor
final class TelegramAlertSound: NSObject, NSSoundDelegate {
    private let chime: NSSound?
    private var queue = MessageAlertQueue()

    override init() {
        chime = Bundle.main.url(forResource: "NotificationTone", withExtension: "mp3")
            .flatMap { NSSound(contentsOf: $0, byReference: false) } ?? NSSound(named: NSSound.Name("Glass"))
        super.init()
        chime?.delegate = self
    }

    func notify() {
        if queue.request(queueIfBusy: true) { play() }
    }

    func preview() {
        if queue.request(queueIfBusy: false) { play() }
    }

    func discardPending() {
        queue.discardPending()
    }

    private func play() {
        if chime?.play() == true { return }
        NSSound.beep()
        _ = queue.finished()
    }

    nonisolated func sound(_ sound: NSSound, didFinishPlaying finishedPlaying: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !finishedPlaying { NSSound.beep() }
            if self.queue.finished() { self.play() }
        }
    }
}
