import Accelerate
import AppKit
import CoreAudio
import Foundation
import os

@MainActor protocol WallpaperAudioClient: AnyObject {
    var monoSpectrum: Bool { get }
    var spectrumInterval: Int { get }
    func sendAudio(_ bands: [Float])
    func showAudioWarning(_ denied: Bool)
}

@MainActor @Observable final class WallpaperAudio {
    static let shared = WallpaperAudio()
    private let clients = NSHashTable<AnyObject>.weakObjects()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?
    private(set) var unavailable = false

    private func warn(_ value: Bool) {
        guard value != unavailable else { return }
        unavailable = value
        for case let client as any WallpaperAudioClient in clients.allObjects { client.showAudioWarning(value) }
    }

    func beginCapture(while listening: () -> Bool, open: () async throws -> Void,
                      sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async -> Bool {
        var delay = 2
        while !Task.isCancelled && listening() {
            do {
                try await open()
                if !Task.isCancelled { warn(false) }
                // Successful opens must be balanced by end(), even if cancelled during the actor hop.
                return true
            } catch {
                guard !Task.isCancelled else { return false }
                warn(true)
                do { try await sleep(.seconds(delay)) } catch { return false }
                delay = min(30, delay * 2)
            }
        }
        return false
    }

    func listen(_ client: any WallpaperAudioClient, enabled: Bool) {
        guard enabled else {
            if unavailable && clients.contains(client) { client.showAudioWarning(false) }
            clients.remove(client)
            if clients.allObjects.isEmpty {
                wake?.finish()
                wake = nil
                task?.cancel()
                task = nil
                warn(false)
            }
            return
        }
        if !clients.contains(client) {
            if unavailable { client.showAudioWarning(true) }
            clients.add(client)
            wake?.yield()
        }
        guard task == nil, #available(macOS 14.2, *) else { return }
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake = signal
        task = Task {
            var changes = events.makeAsyncIterator()
            let audio = WallpaperSpectrum.shared
            guard await beginCapture(while: { !clients.allObjects.isEmpty }, open: { try await audio.begin(signal) }) else {
                if !Task.isCancelled { task = nil; warn(false) }
                return
            }
            while !Task.isCancelled {
                let active = clients.allObjects.compactMap { $0 as? any WallpaperAudioClient }
                guard !active.isEmpty else { task = nil; warn(false); break }
                let mono = active.allSatisfy(\.monoSpectrum)
                let (bands, waiting) = await audio.frame(mono: mono)
                guard !Task.isCancelled else { break }
                warn(bands == nil)
                if let bands {
                    for client in active where clients.contains(client) { client.sendAudio(bands) }
                }
                if waiting {
                    guard await changes.next() != nil else { break }
                } else {
                    try? await Task.sleep(for: .milliseconds(active.map(\.spectrumInterval).min() ?? 45))
                }
            }
            await audio.end()
        }
    }
}

// The audio callback must never block on the consumer or schedule a Swift task.
final class SpectrumInput: Sendable {
    static let silenceThreshold: Float = 1e-6
    struct Samples {
        var left = [Float](repeating: 0, count: 2048)
        var right = [Float](repeating: 0, count: 2048)
        var count = 0
    }
    struct Buffers {
        var writing = Samples()
        var latest = Samples()
        var updated: ContinuousClock.Instant?
        var waiting = false

        mutating func reset() {
            writing.count = 0
            latest.count = 0
            updated = nil
            waiting = false
        }

        mutating func read(into frame: inout Samples, since previous: ContinuousClock.Instant?,
                           now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
            guard let updated, updated.duration(to: now) < .milliseconds(200) else { return nil }
            if updated != previous { swap(&frame, &latest) }
            return updated
        }

        mutating func arm(after previous: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now) -> Bool {
            // A complete frame may have arrived between reading and arming.
            if let updated, updated != previous, updated.duration(to: now) < .milliseconds(200) { return false }
            waiting = true
            return true
        }
    }
    let samples = OSAllocatedUnfairLock(initialState: Buffers())
    private let signal = DispatchSource.makeUserDataAddSource(queue: .global())

    init() {
        signal.setEventHandler { if #available(macOS 14.2, *) { WallpaperSpectrum.wake() } }
        signal.activate()
    }

    deinit { signal.cancel() }

    func push(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let a = list.first, let b = list.last, (list.count == 1 || list.count == 2),
              a.mNumberChannels == 3 - list.count, b.mNumberChannels == a.mNumberChannels,
              let l = a.mData?.assumingMemoryBound(to: Float.self),
              let r = b.mData?.assumingMemoryBound(to: Float.self) else { return }
        let stride = Int(a.mNumberChannels)
        let frames = Int(min(a.mDataByteSize, b.mDataByteSize)) / (4 * stride)
        samples.withLockIfAvailableUnchecked { s in
            for i in 0..<frames {
                let j = s.writing.count
                s.writing.left[j] = l[i * stride]
                s.writing.right[j] = r[i * stride + stride - 1]
                s.writing.count += 1
                if s.writing.count == s.writing.left.count {
                    // Reduced motion reads once per second. Keep the newest complete window.
                    swap(&s.writing, &s.latest)
                    s.writing.count = 0
                    s.updated = .now
                    // A silent stream can resume without a change to the HAL process list.
                    if s.waiting && (vDSP.maximumMagnitude(s.latest.left) > Self.silenceThreshold ||
                                     vDSP.maximumMagnitude(s.latest.right) > Self.silenceThreshold) {
                        s.waiting = false
                        signal.add(data: 1)
                    }
                }
            }
        }
    }
}

@available(macOS 14.2, *)
actor WallpaperSpectrum {
    struct FilterRetry {
        private var target = [AudioObjectID]()
        private(set) var deadline: ContinuousClock.Instant?
        private var delay = 0
        private var missingTap = false
        private(set) var unavailable = false

        func ready(for ids: [AudioObjectID], now: ContinuousClock.Instant = .now) -> Bool {
            guard let deadline else { return true }
            // HAL may notify us about our own tap. Only a new exclusion set bypasses the delay.
            return ids != target || now >= deadline
        }

        mutating func failed(for ids: [AudioObjectID], retainingTap: Bool, now: ContinuousClock.Instant = .now) {
            unavailable = missingTap && !retainingTap
            missingTap = !retainingTap
            delay = ids == target ? min(30, max(1, delay * 2)) : 1
            target = ids
            deadline = now + .seconds(delay)
        }
    }

    static let shared = WallpaperSpectrum()
    private var users = 0
    private var tap = AudioObjectID(0)
    // Publish on the main actor. The next spectrum read applies only the latest set.
    private static let filter = OSAllocatedUnfairLock(initialState:
        (pids: Set<pid_t>(), changed: false, signal: AsyncStream<Void>.Continuation?.none))
    private var outputs = Set<AudioObjectID>()
    private var outputRunning = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    // Some HAL versions only notify IsRunning. Watch both and read the actual output state.
    private var activity = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertySelectorWildcard,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var stopped = false
    private var lastSound = ContinuousClock.now
    private var idleCheck: Task<Void, Never>?
    private var tapDescription: CATapDescription?
    private var processList = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var processListener: AudioObjectPropertyListenerBlock?
    private var retry = FilterRetry()
    private var device = AudioObjectID(0)
    private var proc: AudioDeviceIOProcID?
    private let input = SpectrumInput()
    private static let silent = [Float](repeating: 0, count: 128)
    private static let silentMono = [Float](repeating: 0, count: 64)
    private var last = WallpaperSpectrum.silent
    private var processed: ContinuousClock.Instant?
    private var reading = SpectrumInput.Samples()
    private var mix = [Float](repeating: 0, count: 2048)
    private let transform = vDSP_DFT_zrop_CreateSetup(nil, 2048, .FORWARD)
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 2048, isHalfWindow: false)
    private var even = [Float](repeating: 0, count: 1024)
    private var odd = [Float](repeating: 0, count: 1024)
    private var real = [Float](repeating: 0, count: 1024)
    private var imaginary = [Float](repeating: 0, count: 1024)
    private var magnitudes = [Float](repeating: 0, count: 1024)
    private nonisolated static let bandRanges: [(start: Int, end: Int)] = {
        var ranges = [(Int, Int)]()
        ranges.reserveCapacity(64)
        var start = 1
        for i in 1...64 {
            let end = max(start + 1, Int(pow(1024.0, Double(i) / 64)))
            ranges.append((start, end))
            start = end
        }
        return ranges
    }()

    static func sceneObjects(resolve: (pid_t) -> AudioObjectID) -> [AudioObjectID] {
        let pids = filter.withLock { state in
            state.changed = false
            return state.pids
        }
        return pids.filter { $0 > 0 && $0 != getpid() }.compactMap {
            let id = resolve($0)
            return id == kAudioObjectUnknown ? nil : id
        }.sorted()
    }

    private func exclusions() -> [AudioObjectID] {
        Self.sceneObjects { pid in
            var selector = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var id = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
            var pid = pid
            let result = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &selector,
                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &id)
            return result == noErr ? id : 0
        }
    }

    @MainActor static func excludeScenes(_ pids: Set<pid_t>) {
        filter.withLock { $0.pids = pids }
        wake(refresh: true)
    }

    fileprivate static func wake(refresh: Bool = false) {
        let signal = filter.withLock { state in
            if refresh { state.changed = true }
            return state.signal
        }
        signal?.yield()
    }

    private func refreshFilter() {
        let ids = exclusions()
        guard retry.ready(for: ids) else { return }
        if let description = tapDescription {
            let old = description.processes
            guard ids != old else { retry = .init(); return }
            description.processes = ids
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let result = withUnsafePointer(to: description) {
                AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
            }
            if result == noErr {
                retry = .init()
                input.samples.withLock { $0.reset() }
                processed = nil
                return
            }
            // A tap that only excludes extra processes is still safe to use during a retry.
            description.processes = old
            if ids.allSatisfy(old.contains) {
                retry.failed(for: ids, retainingTap: true)
                return
            }
            closeTap()
        }
        do {
            try openTap(excluding: ids)
            retry = .init()
        } catch {
            closeTap()
            retry.failed(for: ids, retainingTap: false)
        }
    }

    func begin(_ signal: AsyncStream<Void>.Continuation) throws {
        try Task.checkCancellation()
        Self.filter.withLock { $0.signal = signal }
        if users > 0 { users += 1; return }
        defer { if users == 0 { close() } }
        // An audio object can appear after its renderer starts or unmutes.
        let changed: AudioObjectPropertyListenerBlock = { @Sendable count, addresses in
            for address in UnsafeBufferPointer(start: addresses, count: Int(count)) {
                switch address.mSelector {
                case kAudioHardwarePropertyProcessObjectList: Self.wake(refresh: true)
                case kAudioProcessPropertyIsRunning, kAudioProcessPropertyIsRunningOutput,
                     kAudioProcessPropertyDevices: Self.wake()
                default: continue
                }
                break
            }
        }
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &processList,
            nil, changed) == noErr else { throw LumenError("无法监听系统音频进程。") }
        processListener = changed
        lastSound = .now
        try openTap(excluding: exclusions())
        users = 1
    }

    private func openTap(excluding ids: [AudioObjectID]) throws {
        let failure = LumenError("请允许 Lumen 采集系统音频，或关闭壁纸音乐频谱。")
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: ids)
        description.name = "Lumen · 壁纸频谱"
        description.isPrivate = true
        guard transform != nil, AudioHardwareCreateProcessTap(description, &tap) == noErr else { throw failure }
        tapDescription = description
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        var property = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(tap, &property, 0, nil, &size, &format) == noErr,
              format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame == 2 else { throw failure }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: description.name,
            kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceIsPrivateKey: true,
            // We already wake on output activity. Waiting for the first packet again can stall the player.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]]
        ]
        guard AudioHardwareCreateAggregateDevice(config as CFDictionary, &device) == noErr else { throw failure }
        // Two callbacks per FFT. Larger buffers can delay the first spectrum after resume.
        var range = AudioValueRange()
        property.mSelector = kAudioDevicePropertyBufferFrameSizeRange
        size = UInt32(MemoryLayout.size(ofValue: range))
        if AudioObjectGetPropertyData(device, &property, 0, nil, &size, &range) == noErr,
           size == MemoryLayout.size(ofValue: range), range.mMinimum <= 1024, range.mMaximum >= 1024 {
            property.mSelector = kAudioDevicePropertyBufferFrameSize
            var writable = DarwinBoolean(false)
            var frames: UInt32 = 1024
            if AudioObjectIsPropertySettable(device, &property, &writable) == noErr, writable.boolValue {
                // Optional hint on our private aggregate only. push() accepts the actual size.
                _ = AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout.size(ofValue: frames)), &frames)
            }
        }
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil, { @Sendable [input] _, buffers, _, _, _ in
                  input.push(buffers)
              }) == noErr, let proc, AudioDeviceStart(device, proc) == noErr else { throw failure }
    }

    func end() {
        guard users > 0 else { return }
        users -= 1
        if users == 0 { close() }
    }

    private func close() {
        idleCheck?.cancel()
        idleCheck = nil
        Self.filter.withLock { $0.signal = nil }
        if let processListener {
            for id in outputs { AudioObjectRemovePropertyListenerBlock(id, &activity, nil, processListener) }
            outputs.removeAll()
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &processList, nil, processListener)
            self.processListener = nil
        }
        retry = .init()
        closeTap()
    }

    private func closeTap() {
        tapDescription = nil
        if let proc {
            if !stopped { AudioDeviceStop(device, proc) }
            stopped = false
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
        }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        input.samples.withLock { $0.reset() }
        last = Self.silent
        processed = nil
    }

    // Subscribe before reading. An unknown output must never leave capture stopped.
    private func hasOutput() -> Bool {
        guard let processListener, let tapDescription else { return true }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &processList, 0, nil, &size) == noErr,
              size % stride == 0 else { return true }
        var ids = [AudioObjectID](repeating: 0, count: Int(size / stride))
        if !ids.isEmpty {
            guard AudioObjectGetPropertyData(system, &processList, 0, nil, &size, &ids) == noErr,
                  size % stride == 0, size / stride <= ids.count else { return true }
        }
        let watched = Set(ids.prefix(Int(size / stride))).subtracting(tapDescription.processes)
        for id in outputs.subtracting(watched) {
            AudioObjectRemovePropertyListenerBlock(id, &activity, nil, processListener)
            outputs.remove(id)
        }
        for id in watched.subtracting(outputs) {
            guard AudioObjectAddPropertyListenerBlock(id, &activity, nil, processListener) == noErr else { return true }
            outputs.insert(id)
        }
        return watched.contains { id in
            var running: UInt32 = 0
            var bytes = UInt32(MemoryLayout.size(ofValue: running))
            return AudioObjectGetPropertyData(id, &outputRunning, 0, nil, &bytes, &running) != noErr ||
                bytes != MemoryLayout.size(ofValue: running) || running != 0
        }
    }

    func frame(mono: Bool) -> ([Float]?, Bool) {
        guard let bands = levels(mono: mono) else { return (nil, false) }
        return (bands, waitForChange(after: bands))
    }

    private func waitForChange(after bands: [Float]) -> Bool {
        guard retry.deadline == nil, let proc else { return false }
        if bands.contains(where: { $0 != 0 }) {
            idleCheck?.cancel()
            idleCheck = nil
            lastSound = .now
            return false
        }
        if stopped { return true }
        // Arm the next nonzero window immediately. Only stopping the device needs a grace period.
        let deadline = lastSound + .seconds(1)
        if .now < deadline {
            if idleCheck == nil {
                idleCheck = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    Self.wake()
                }
            }
        } else if !hasOutput(), AudioDeviceStop(device, proc) == noErr {
            stopped = true
            input.samples.withLock { $0.reset() }
            processed = nil
            return true
        }
        let previous = processed
        return input.samples.withLock { $0.arm(after: previous) }
    }

    private func levels(mono: Bool) -> [Float]? {
        if users > 0, Self.filter.withLock({ $0.changed }) || (retry.deadline.map { $0 <= .now } ?? false) {
            refreshFilter()
        }
        if stopped, let proc, hasOutput() {
            if AudioDeviceStart(device, proc) == noErr {
                // Keep the silence latch armed until the first nonzero window arrives.
                stopped = false
            } else {
                closeTap()
                retry.failed(for: exclusions(), retainingTap: false)
            }
        }
        if retry.unavailable { return nil }
        let previous = processed
        let stamp = input.samples.withLockUnchecked { $0.read(into: &reading, since: previous) }
        guard let stamp else { return mono ? Self.silentMono : Self.silent }
        guard stamp != previous || last.count != (mono ? 64 : 128) else { return last }
        processed = stamp
        last = stereo(reading.left, reading.right, mono: mono)
        return last
    }

    func stereo(_ left: [Float], _ right: [Float], mono: Bool = false) -> [Float] {
        var result = mono ? Self.silentMono : Self.silent
        guard left.count == 2048, right.count == 2048, let transform else { return result }
        let first: [Float]
        if mono {
            guard vDSP.maximumMagnitude(left) > SpectrumInput.silenceThreshold ||
                  vDSP.maximumMagnitude(right) > SpectrumInput.silenceThreshold else { return result }
            var scale: Float = 0.5
            vDSP_vasm(left, 1, right, 1, &scale, &mix, 1, 2048)
            // Avoid losing the entire signal when the channels are out of phase.
            first = vDSP.maximumMagnitude(mix) > SpectrumInput.silenceThreshold ? mix : left
        } else {
            first = left
        }
        for channel in 0..<(mono ? 1 : 2) {
            let samples = channel == 0 ? first : right
            guard vDSP.maximumMagnitude(samples) > SpectrumInput.silenceThreshold else { continue }
            samples.withUnsafeBufferPointer { x in
                window.withUnsafeBufferPointer { w in
                    vDSP_vmul(x.baseAddress!, 2, w.baseAddress!, 2, &even, 1, 1024)
                    vDSP_vmul(x.baseAddress! + 1, 2, w.baseAddress! + 1, 2, &odd, 1, 1024)
                }
            }
            vDSP_DFT_Execute(transform, even, odd, &real, &imaginary)
            // The real forward transform doubles amplitudes. Bin zero also packs Nyquist.
            Self.bands(&real, &imaginary, magnitudes: &magnitudes, into: &result, offset: channel * 64)
        }
        return result
    }

    private nonisolated static func bands(_ real: inout [Float], _ imaginary: inout [Float],
                                          magnitudes: inout [Float], into result: inout [Float], offset: Int) {
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                vDSP_zvmags(&split, 1, &magnitudes, 1, 1024)
            }
        }
        magnitudes.withUnsafeBufferPointer { mag in
            let base = mag.baseAddress!
            for (index, range) in bandRanges.enumerated() {
                var peak: Float = 0
                vDSP_maxv(base.advanced(by: range.start), 1, &peak, vDSP_Length(range.end - range.start))
                let amplitude = sqrt(peak) / 1024
                result[offset + index] = amplitude.isFinite ? min(1, max(0, 1 + log10(max(0.0001, amplitude)) / 3)) : 0
            }
        }
    }
}
