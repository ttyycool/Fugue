import AppKit

/// App-owned playback keeps repeated previews bounded and independent of the
/// user's system alert selection. Audio comes from the packaged local catalog.
final class ProgramActivityAudio {
    private var current: NSSound?
    static func soundURL(for choice: ProgramActivitySound, in bundle: Bundle? = FugueResources.bundle) -> URL? {
        bundle?.url(forResource: choice.rawValue, withExtension: "caf", subdirectory: "ActivitySounds")
            ?? bundle?.url(forResource: choice.rawValue, withExtension: "wav", subdirectory: "ActivitySounds")
    }
    @discardableResult func play(_ choice: ProgramActivitySound) -> Bool {
        current?.stop()
        guard let url = Self.soundURL(for: choice), let sound = NSSound(contentsOf: url, byReference: false) else {
            current = nil
            return false
        }
        current = sound
        return sound.play()
    }
    func stop() {
        current?.stop()
        current = nil
    }
    deinit { stop() }
}
