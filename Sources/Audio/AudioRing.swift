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

    init(capacity: Int = 8192) {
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

    /// Copies the newest samples, oldest first, and returns how many have been
    /// written in total so the caller can tell a stalled stream from a live one.
    func readLatest(into out: inout [Float]) -> Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let count = min(out.count, capacity)
        for i in 0..<count {
            let position = written - count + i
            out[i] = position >= 0 ? samples[position % capacity] : 0
        }
        return written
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
