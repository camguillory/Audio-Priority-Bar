import AppKit
import AudioPriorityCore
import CoreAudio
import Foundation
import os

/// Manages CoreAudio process taps (macOS 14.2+) for per-app volume, call
/// ducking, and software display volume. Creates taps only for plans that
/// actually alter audio so untouched apps keep the native macOS path.
@available(macOS 14.2, *)
@MainActor
final class ProcessTapEngine {
    struct Discovery {
        let playingApps: [PlayingApp]
        let selfProcessObjectID: UInt32?
    }

    private final class GainState: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: (target: Float(1), current: Float(1)))

        init(initial: Float) {
            let clamped = min(1, max(0, initial))
            lock.withLock { $0 = (clamped, clamped) }
        }

        func setTarget(_ value: Float) {
            let clamped = min(1, max(0, value))
            lock.withLock { $0.target = clamped }
        }

        /// Advances the smoothed gain across one audio buffer without locking
        /// per sample.
        nonisolated func nextBufferRange() -> (start: Float, end: Float) {
            lock.withLock { state in
                let start = state.current
                let end = state.target
                state.current = end
                return (start, end)
            }
        }
    }

    private final class ActiveTap {
        let outputUID: String
        let processObjectIDs: [UInt32]
        let isGlobal: Bool
        let gainState: GainState
        let tapID: AudioObjectID
        let aggregateID: AudioObjectID
        let ioProcID: AudioDeviceIOProcID

        init(
            outputUID: String,
            processObjectIDs: [UInt32],
            isGlobal: Bool,
            gainState: GainState,
            tapID: AudioObjectID,
            aggregateID: AudioObjectID,
            ioProcID: AudioDeviceIOProcID
        ) {
            self.outputUID = outputUID
            self.processObjectIDs = processObjectIDs
            self.isGlobal = isGlobal
            self.gainState = gainState
            self.tapID = tapID
            self.aggregateID = aggregateID
            self.ioProcID = ioProcID
        }

        func stop() {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
        }
    }

    private static let ignoredBundlePrefixes = [
        "com.apple.audio.",
    ]

    private static let ignoredProcessNames: Set<String> = [
        "coreaudiod",
        "audiomxd",
        "AirPlayXPCHelper",
    ]

    private var globalTap: ActiveTap?
    private var appTaps: [String: ActiveTap] = [:]

    var hasActiveTaps: Bool {
        globalTap != nil || !appTaps.isEmpty
    }

    /// Lists applications currently outputting audio, grouping helper processes
    /// under the owning bundle identifier.
    func discoverPlayingApps() -> Discovery {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let myPID = getpid()
        var selfObjectID: UInt32?

        struct Bucket {
            var name: String
            var objectIDs: [UInt32]
            var isRecordingInput: Bool
        }
        var buckets: [String: Bucket] = [:]
        var order: [String] = []

        for objectID in Self.objectIDs(system, selector: kAudioHardwarePropertyProcessObjectList) {
            var pid: pid_t = 0
            guard Self.read(objectID, selector: kAudioProcessPropertyPID, into: &pid) == noErr else {
                continue
            }
            if pid == myPID {
                selfObjectID = objectID
                continue
            }

            let isOutput = Self.readUInt32(objectID, selector: kAudioProcessPropertyIsRunningOutput) != 0
            let isInput = Self.readUInt32(objectID, selector: kAudioProcessPropertyIsRunningInput) != 0
            guard isOutput else { continue }

            let runningApp = NSRunningApplication(processIdentifier: pid)
            let enclosingApp = Self.enclosingAppBundle(
                bundleURL: runningApp?.bundleURL ?? Self.executableURL(pid)
            )
            let xpcHost = enclosingApp == nil
                ? Self.matchRunningHostApp(forXPCName: runningApp?.localizedName)
                : nil
            let rawBundle = enclosingApp?.bundleIdentifier
                ?? xpcHost?.bundleIdentifier
                ?? runningApp?.bundleIdentifier
                ?? Self.readString(objectID, selector: kAudioProcessPropertyBundleID)
            let procName = Self.processName(pid)

            if Self.shouldIgnore(bundleID: rawBundle, processName: procName) {
                continue
            }

            let appID = (rawBundle?.isEmpty == false ? rawBundle! : "pid:\(pid)")
            let displayName = enclosingApp?.displayName
                ?? xpcHost?.displayName
                ?? runningApp?.localizedName
                ?? (procName.isEmpty ? appID : procName)

            if var existing = buckets[appID] {
                if !existing.objectIDs.contains(objectID) {
                    existing.objectIDs.append(objectID)
                }
                existing.isRecordingInput = existing.isRecordingInput || isInput
                if let resolvedName = enclosingApp?.displayName
                    ?? xpcHost?.displayName
                    ?? runningApp?.localizedName,
                   !resolvedName.isEmpty {
                    existing.name = resolvedName
                }
                buckets[appID] = existing
            } else {
                buckets[appID] = Bucket(
                    name: displayName,
                    objectIDs: [objectID],
                    isRecordingInput: isInput
                )
                order.append(appID)
            }
        }

        let apps = order.compactMap { id -> PlayingApp? in
            guard let bucket = buckets[id] else { return nil }
            return PlayingApp(
                id: id,
                name: bucket.name,
                processObjectIDs: bucket.objectIDs.sorted(),
                isRecordingInput: bucket.isRecordingInput
            )
        }
        return Discovery(playingApps: apps, selfProcessObjectID: selfObjectID)
    }

    /// Reconciles live process taps with `plan` on `outputUID`.
    /// Existing taps whose target set and output match update their gain
    /// smoothly in place without tearing down the aggregate device.
    func apply(plan: TapPlan, outputUID: String) {
        guard !plan.isEmpty, !outputUID.isEmpty else {
            stopAll()
            return
        }

        let desiredAppIDs = Set(plan.appTaps.map(\.appID))
        for existingID in Array(appTaps.keys) where !desiredAppIDs.contains(existingID) {
            appTaps.removeValue(forKey: existingID)?.stop()
        }

        for target in plan.appTaps {
            let sortedIDs = target.processObjectIDs.sorted()
            if let existing = appTaps[target.appID],
               existing.outputUID == outputUID,
               existing.processObjectIDs == sortedIDs {
                existing.gainState.setTarget(target.gain)
                continue
            }
            appTaps.removeValue(forKey: target.appID)?.stop()
            if let created = createTap(
                label: "APB-\(target.appID)",
                outputUID: outputUID,
                processObjectIDs: sortedIDs,
                isGlobal: false,
                initialGain: target.gain
            ) {
                appTaps[target.appID] = created
            }
        }

        if let globalGain = plan.globalGain {
            let excluded = plan.globalExcludedProcessObjectIDs.sorted()
            if let existing = globalTap,
               existing.outputUID == outputUID,
               existing.processObjectIDs == excluded {
                existing.gainState.setTarget(globalGain)
            } else {
                globalTap?.stop()
                globalTap = createTap(
                    label: "APB-Display",
                    outputUID: outputUID,
                    processObjectIDs: excluded,
                    isGlobal: true,
                    initialGain: globalGain
                )
            }
        } else {
            globalTap?.stop()
            globalTap = nil
        }
    }

    func stopAll() {
        globalTap?.stop()
        globalTap = nil
        for tap in appTaps.values {
            tap.stop()
        }
        appTaps.removeAll()
    }

    private func createTap(
        label: String,
        outputUID: String,
        processObjectIDs: [UInt32],
        isGlobal: Bool,
        initialGain: Float
    ) -> ActiveTap? {
        let tapDesc = isGlobal
            ? CATapDescription(stereoGlobalTapButExcludeProcesses: processObjectIDs)
            : CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        tapDesc.name = label
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        var tapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            DebugLog.shared.write("process tap create failed (\(label)): \(tapStatus)")
            return nil
        }

        let aggregateUID = "app.audioprioritybar.tap.\(UUID().uuidString)"
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: label,
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var aggregateID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggregateID)
        guard aggStatus == noErr, aggregateID != kAudioObjectUnknown else {
            DebugLog.shared.write("aggregate device create failed (\(label)): \(aggStatus)")
            AudioHardwareDestroyProcessTap(tapID)
            return nil
        }

        let gainState = GainState(initial: initialGain)
        var ioProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &ioProcID,
            aggregateID,
            nil,
            Self.makeIOProc(gainState: gainState)
        )
        guard ioStatus == noErr, let ioProcID else {
            DebugLog.shared.write("tap IOProc create failed (\(label)): \(ioStatus)")
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            return nil
        }

        let startStatus = AudioDeviceStart(aggregateID, ioProcID)
        guard startStatus == noErr else {
            DebugLog.shared.write("tap start failed (\(label)): \(startStatus)")
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            return nil
        }

        return ActiveTap(
            outputUID: outputUID,
            processObjectIDs: processObjectIDs,
            isGlobal: isGlobal,
            gainState: gainState,
            tapID: tapID,
            aggregateID: aggregateID,
            ioProcID: ioProcID
        )
    }

    /// Created from a `nonisolated` function so Swift 6 does not bind the
    /// real-time CoreAudio callback to `@MainActor`.
    nonisolated private static func makeIOProc(gainState: GainState) -> AudioDeviceIOBlock {
        { _, inInputData, _, outOutputData, _ in
            let (startGain, endGain) = gainState.nextBufferRange()
            let inList = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: inInputData)
            )
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
            let bufferCount = min(inList.count, outList.count)
            let ramp = endGain != startGain

            for i in 0..<bufferCount {
                guard let src = inList[i].mData?.assumingMemoryBound(to: Float.self),
                      let dst = outList[i].mData?.assumingMemoryBound(to: Float.self) else {
                    continue
                }
                let sampleCount = min(Int(inList[i].mDataByteSize), Int(outList[i].mDataByteSize))
                    / MemoryLayout<Float>.size
                guard sampleCount > 0 else { continue }
                if !ramp {
                    for s in 0..<sampleCount {
                        dst[s] = src[s] * endGain
                    }
                } else {
                    let denom = Float(max(1, sampleCount - 1))
                    let delta = endGain - startGain
                    for s in 0..<sampleCount {
                        let g = startGain + delta * (Float(s) / denom)
                        dst[s] = src[s] * g
                    }
                }
            }
        }
    }

    private static func shouldIgnore(bundleID: String?, processName: String) -> Bool {
        if ignoredProcessNames.contains(processName) { return true }
        if let bundleID {
            for prefix in ignoredBundlePrefixes where bundleID.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    private static func objectIDs(
        _ id: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func read<T>(
        _ id: AudioObjectID,
        selector: AudioObjectPropertySelector,
        into value: inout T
    ) -> OSStatus {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
    }

    private static func readUInt32(
        _ id: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> UInt32 {
        var value: UInt32 = 0
        return read(id, selector: selector, into: &value) == noErr ? value : 0
    }

    private static func readString(
        _ id: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var value: Unmanaged<CFString>?
        guard read(id, selector: selector, into: &value) == noErr,
              let cf = value?.takeRetainedValue() else {
            return nil
        }
        return cf as String
    }

    private static func processName(_ pid: pid_t) -> String {
        var name = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &name, UInt32(name.count)) > 0 ? String(cString: name) : ""
    }

    private static func executableURL(_ pid: pid_t) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer))
    }

    /// Walks up from a helper process path (such as Chrome Helper or an
    /// Electron renderer nested under `Contents/Frameworks`) to the outermost
    /// `.app` bundle so the panel shows the real app name, bundle ID, and icon.
    static func outermostAppBundleURL(for url: URL) -> URL? {
        let components = url.standardizedFileURL.pathComponents
        guard let index = components.firstIndex(where: { $0.hasSuffix(".app") }) else {
            return nil
        }
        return NSURL.fileURL(withPathComponents: Array(components.prefix(index + 1)))
    }

    private static func enclosingAppBundle(
        bundleURL: URL?
    ) -> (bundleIdentifier: String?, displayName: String?)? {
        guard let bundleURL,
              let appURL = outermostAppBundleURL(for: bundleURL),
              let bundle = Bundle(url: appURL) else {
            return nil
        }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        return (bundle.bundleIdentifier, name)
    }

    /// Resolves an out-of-bundle XPC service (such as `com.apple.WebKit.GPU`,
    /// which macOS names `"Safari Graphics and Media"` or `"Google Drive
    /// Graphics and Media"`) back to its owning running app.
    static func matchHostApp(
        xpcName: String,
        candidates: [(bundleIdentifier: String, displayName: String)]
    ) -> (bundleIdentifier: String, displayName: String)? {
        guard !xpcName.isEmpty else { return nil }
        return candidates
            .filter { candidate in
                let name = candidate.displayName
                guard !name.isEmpty, xpcName.hasPrefix(name) else { return false }
                if xpcName.count == name.count { return true }
                let next = xpcName[xpcName.index(xpcName.startIndex, offsetBy: name.count)]
                return next == " " || next == "("
            }
            .max { $0.displayName.count < $1.displayName.count }
    }

    private static func matchRunningHostApp(
        forXPCName xpcName: String?
    ) -> (bundleIdentifier: String, displayName: String)? {
        guard let xpcName, !xpcName.isEmpty else { return nil }
        let candidates = NSWorkspace.shared.runningApplications.compactMap {
            app -> (bundleIdentifier: String, displayName: String)? in
            guard app.activationPolicy != .prohibited,
                  let id = app.bundleIdentifier,
                  let name = app.localizedName,
                  !name.isEmpty else {
                return nil
            }
            return (id, name)
        }
        return matchHostApp(xpcName: xpcName, candidates: candidates)
    }
}
