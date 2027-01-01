import Foundation
import CoreAudio
import os

/// The last few thousand mono samples, handed from Core Audio's realtime thread
/// to the main thread. Nothing here is ever written to disk.
///
/// The realtime side only ever *tries* the lock: if the reader is mid-copy it
/// drops that buffer, which costs a few milliseconds of a visual effect instead
/// of a glitch in the user's audio.
final class AudioRing: @unchecked Sendable {
    private let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var written = 0
    private var heardSound = false

    init(capacity: Int = 32768) {
        self.capacity = capacity
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        samples.deallocate()
        lock.deallocate()
    }

    /// Mixes interleaved Float32 frames down to mono. Realtime safe.
    func write(_ data: UnsafePointer<Float>, frames: Int, channels: Int) {
        guard channels > 0, frames > 0, os_unfair_lock_trylock(lock) else { return }
        var index = written % capacity
        let gain = 1 / Float(channels)
        var loudest: Float = 0
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels { sum += data[frame * channels + channel] }
            samples[index] = sum * gain
            loudest = max(loudest, abs(sum))
            index += 1
            if index == capacity { index = 0 }
        }
        written += frames
        if loudest > 0 { heardSound = true }
        os_unfair_lock_unlock(lock)
    }

    /// Everything written since `cursor`, oldest first, and moves the cursor.
    /// A reader that fell a whole buffer behind gets only what is still there.
    func read(after cursor: inout Int) -> [Float] {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let start = max(cursor > written ? 0 : cursor, written - capacity)
        cursor = written
        return (start..<written).map { samples[$0 % capacity] }
    }

    /// Whether anything but pure digital silence arrived since the last call.
    /// A denied capture permission looks like success that only delivers zeros.
    func takeHeardSound() -> Bool {
        os_unfair_lock_lock(lock)
        defer { heardSound = false; os_unfair_lock_unlock(lock) }
        return heardSound
    }

    func reset() {
        os_unfair_lock_lock(lock)
        samples.update(repeating: 0, count: capacity)
        written = 0
        heardSound = false
        os_unfair_lock_unlock(lock)
    }
}
