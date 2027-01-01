import Foundation
import CoreAudio

/// Listens to Spotify's own output, and nothing else, through a private Core
/// Audio process tap. Spotify keeps playing normally.
///
/// All Core Audio calls run on a private queue: starting the device blocks while
/// macOS asks the user for permission.
@available(macOS 14.2, *)
final class SpotifyAudioTap: @unchecked Sendable {
    static let bundleID = "com.spotify.client"

    enum Event: Equatable {
        /// `outputLatency` is how long a sample takes from here to the speakers,
        /// which is a few milliseconds for wires and much more for Bluetooth.
        case started(sampleRate: Double, outputLatency: TimeInterval)
        /// Spotify has no audio process yet; the tap builds itself when one appears.
        case noSource
        case failed(String)
    }

    let ring = AudioRing()
    /// Delivered on the main queue.
    var onEvent: ((Event) -> Void)?

    private let queue = DispatchQueue(label: "com.yalyric.audio-tap", qos: .userInitiated)

    // Everything below is touched on `queue` only
    private var wanted = false
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var built: Source?
    private var pendingCheck: DispatchWorkItem?
    private var rateDevice = AudioObjectID(kAudioObjectUnknown)
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleCheck() }

    /// What a tap was built for. A change in any of it means building a new one.
    private struct Source: Equatable {
        var processes: [AudioObjectID]
        var device: AudioObjectID
        var deviceUID: String
        var sampleRate: Double
    }

    func start() {
        queue.async { [self] in
            guard !wanted else { return }
            wanted = true
            for selector in Self.systemSelectors {
                var address = Self.address(selector)
                AudioObjectAddPropertyListenerBlock(Self.system, &address, queue, listener)
            }
            check()
        }
    }

    func stop() {
        queue.async { [self] in shutDown() }
    }

    /// For quitting. Gives up rather than hang if the permission prompt is still
    /// open; Core Audio removes private objects along with the process.
    func stopAndWait() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in shutDown(); done.signal() }
        _ = done.wait(timeout: .now() + 1)
    }

    /// Tears everything down and starts over, for a tap that only hears zeros.
    func rebuild() {
        queue.async { [self] in
            guard wanted else { return }
            tearDown()
            check()
        }
    }

    private func shutDown() {
        guard wanted else { return }
        wanted = false
        pendingCheck?.cancel()
        for selector in Self.systemSelectors {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(Self.system, &address, queue, listener)
        }
        tearDown()
    }

    // MARK: - Following Spotify and the output device

    /// Switching headphones fires a burst of notifications; act once it settles.
    private func scheduleCheck() {
        pendingCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.check() }
        pendingCheck = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func check() {
        guard wanted else { return }
        do {
            let source = try Self.currentSource()
            if let source, source == built { return }
            tearDown()
            guard let source else {
                report(.noSource)
                return
            }
            let rate = try build(source)
            built = source
            report(.started(sampleRate: rate, outputLatency: Self.outputLatency(of: source)))
        } catch {
            tearDown()
            report(.failed("\(error)"))
        }
    }

    private func report(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }

    /// Nil when Spotify has no audio process. The reads are plain `try` with typed
    /// results: under `try?` the generic value is inferred as an Optional, whose
    /// larger size Core Audio rejects.
    private static func currentSource() throws -> Source? {
        let processes = spotifyProcesses()
        guard !processes.isEmpty else { return nil }
        let device: AudioObjectID = try read(system, kAudioHardwarePropertyDefaultOutputDevice, default: 0)
        guard device != kAudioObjectUnknown, let uid = readString(device, kAudioDevicePropertyDeviceUID) else { return nil }
        let rate: Double = try read(device, kAudioDevicePropertyNominalSampleRate, default: 0)
        return Source(processes: processes, device: device, deviceUID: uid, sampleRate: rate)
    }

    /// Spotify plays from a helper process, so match the whole family by bundle
    /// ID and catch any without one through its parent process.
    static func spotifyProcesses() -> [AudioObjectID] {
        let all = (try? readArray(system, kAudioHardwarePropertyProcessObjectList)) ?? []
        let entries = all.map { object -> (object: AudioObjectID, pid: pid_t, bundle: String) in
            (object, (try? read(object, kAudioProcessPropertyPID, default: pid_t(-1))) ?? -1,
             readString(object, kAudioProcessPropertyBundleID) ?? "")
        }
        let family = Set(entries.filter { isSpotify(bundleID: $0.bundle) }.map(\.pid))
        return entries.filter { entry in
            isSpotify(bundleID: entry.bundle) || hasAncestor(entry.pid, in: family)
        }.map(\.object).sorted()
    }

    static func isSpotify(bundleID id: String) -> Bool {
        id == bundleID || id.hasPrefix(bundleID + ".")
    }

    private static func hasAncestor(_ pid: pid_t, in family: Set<pid_t>) -> Bool {
        guard !family.isEmpty else { return false }
        var current = pid
        for _ in 0..<8 {
            guard current > 1 else { return false }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
            current = pid_t(info.pbi_ppid)
            if family.contains(current) { return true }
        }
        return false
    }

    // MARK: - Building and tearing down

    private func build(_ source: Source) throws -> Double {
        let description = CATapDescription(stereoMixdownOfProcesses: source.processes)
        description.name = "yalyric lyrics pulse"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID), "create tap")

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "yalyric lyrics pulse",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: source.deviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Not "tap auto start": that makes AudioDeviceStart wait for Spotify's first
            // sound, which would hold up stopping.
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: source.deviceUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try Self.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateID), "create device")

        let format = try Self.read(tapID, kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        guard format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { throw Failure(step: "tap format", status: 0) }

        ring.reset()
        let context = Unmanaged.passUnretained(ring).toOpaque()
        try Self.check(AudioDeviceCreateIOProcID(aggregateID, { _, _, input, _, _, _, context in
            guard let context else { return noErr }
            let ring = Unmanaged<AudioRing>.fromOpaque(context).takeUnretainedValue()
            // The tap follows the output device's own inputs, if it has any
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let buffer = buffers.last, let data = buffer.mData else { return noErr }
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0 else { return noErr }
            ring.write(data.assumingMemoryBound(to: Float.self),
                       frames: Int(buffer.mDataByteSize) / (4 * channels), channels: channels)
            return noErr
        }, context, &procID), "create io proc")
        useOnlyTheTapStream()

        var address = Self.address(kAudioDevicePropertyNominalSampleRate)
        rateDevice = source.device
        AudioObjectAddPropertyListenerBlock(rateDevice, &address, queue, listener)

        try Self.check(AudioDeviceStart(aggregateID, procID), "start")
        let rate: Double = (try? Self.read(aggregateID, kAudioDevicePropertyNominalSampleRate, default: 0)) ?? 0
        YalyricLog.info("[yalyric] Audio pulse: tapping \(source.processes.count) Spotify process(es), "
            + "\(format.mChannelsPerFrame) ch at \(Int(format.mSampleRate)) Hz, device \(Int(rate)) Hz")
        return rate > 0 ? rate : format.mSampleRate
    }

    private static func outputLatency(of source: Source) -> TimeInterval {
        func frames(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Double {
            var address = Self.address(selector, scope: kAudioObjectPropertyScopeOutput)
            var value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return 0 }
            return Double(value)
        }
        var total = frames(source.device, kAudioDevicePropertyLatency)
            + frames(source.device, kAudioDevicePropertySafetyOffset)
            + frames(source.device, kAudioDevicePropertyBufferFrameSize)
        var address = Self.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var stream = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        // Only the first stream fits, and it is the one that plays
        if AudioObjectGetPropertyData(source.device, &address, 0, nil, &size, &stream) == noErr, stream != 0 {
            total += frames(stream, kAudioStreamPropertyLatency)
        }
        return source.sampleRate > 0 ? min(0.5, total / source.sampleRate) : 0
    }

    /// Some output devices also have a microphone. Switch every stream but the
    /// tap's off for this IO proc, so the app never opens it.
    private func useOnlyTheTapStream() {
        guard let procID else { return }
        for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput] {
            var address = Self.address(kAudioDevicePropertyIOProcStreamUsage, scope: scope)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(aggregateID, &address, 0, nil, &size) == noErr, size > 0 else { continue }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
            defer { raw.deallocate() }
            raw.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
            let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            usage.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)
            guard AudioObjectGetPropertyData(aggregateID, &address, 0, nil, &size, raw) == noErr else { continue }
            let count = Int(usage.pointee.mNumberStreams)
            let flags = raw.advanced(by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
                .assumingMemoryBound(to: UInt32.self)
            for i in 0..<count {
                flags[i] = scope == kAudioObjectPropertyScopeInput && i == count - 1 ? 1 : 0
            }
            let status = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, size, raw)
            if status != noErr { YalyricLog.error("[yalyric] Audio pulse: stream usage \(status)") }
        }
    }

    private func tearDown() {
        built = nil
        if rateDevice != kAudioObjectUnknown {
            var address = Self.address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(rateDevice, &address, queue, listener)
            rateDevice = AudioObjectID(kAudioObjectUnknown)
        }
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Property access

    struct Failure: Error, CustomStringConvertible {
        let step: String
        let status: OSStatus
        var description: String { "\(step) failed (\(status))" }
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let systemSelectors = [kAudioHardwarePropertyDefaultOutputDevice,
                                          kAudioHardwarePropertyProcessObjectList]

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw Failure(step: step, status: status) }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, default value: T) throws -> T {
        var address = address(selector), value = value, size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        try check(status, "read property")
        return value
    }

    private static func readArray(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> [AudioObjectID] {
        var address = address(selector), size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size), "read size")
        var values = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &values), "read list")
        return Array(values.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector), size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
