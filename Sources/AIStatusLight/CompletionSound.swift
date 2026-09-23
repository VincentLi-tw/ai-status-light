import AppKit

enum CompletionSound {
    private static let sound = NSSound(named: NSSound.Name("Glass"))
        ?? NSSound(named: NSSound.Name("Ping"))

    static func play() {
        guard let sound else {
            NSSound.beep()
            return
        }

        sound.stop()
        sound.currentTime = 0
        sound.play()
    }
}
