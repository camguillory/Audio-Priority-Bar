import Foundation

/// Per-app or software-display volume and mute state.
public struct AppAudioLevel: Codable, Equatable, Sendable {
    public var volume: Float
    public var isMuted: Bool

    public init(volume: Float = 1, isMuted: Bool = false) {
        self.volume = Self.clamp(volume)
        self.isMuted = isMuted
    }

    /// True when this level does not alter audio, so no process tap is needed.
    public var isNeutral: Bool {
        !isMuted && volume >= 1 - Self.neutralTolerance
    }

    public var effectiveGain: Float {
        isMuted ? 0 : Self.clamp(volume)
    }

    static let neutralTolerance: Float = 0.0005

    static func clamp(_ value: Float) -> Float {
        guard value.isFinite else { return 1 }
        return min(1, max(0, value))
    }
}

/// Which playing apps call ducking lowers while a microphone is in use.
public enum CallDuckingScope: String, Codable, Equatable, Sendable, CaseIterable {
    case allOtherApps
    case chosenApps
}

/// User settings for lowering other apps while a call or recording is active.
public struct CallDuckingConfig: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var level: Float
    public var scope: CallDuckingScope
    public var chosenAppIDs: Set<String>

    public init(
        isEnabled: Bool = false,
        level: Float = 0.2,
        scope: CallDuckingScope = .allOtherApps,
        chosenAppIDs: Set<String> = []
    ) {
        self.isEnabled = isEnabled
        self.level = AppAudioLevel.clamp(level)
        self.scope = scope
        self.chosenAppIDs = chosenAppIDs
    }
}

/// An application currently outputting audio, with all of its CoreAudio
/// process object IDs grouped together.
public struct PlayingApp: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let processObjectIDs: [UInt32]
    public let isRecordingInput: Bool

    public init(
        id: String,
        name: String,
        processObjectIDs: [UInt32],
        isRecordingInput: Bool = false
    ) {
        self.id = id
        self.name = name
        self.processObjectIDs = processObjectIDs
        self.isRecordingInput = isRecordingInput
    }
}

/// One per-app tap entry inside a `TapPlan`.
public struct AppTapTarget: Equatable, Sendable {
    public let appID: String
    public let processObjectIDs: [UInt32]
    public let gain: Float

    public init(appID: String, processObjectIDs: [UInt32], gain: Float) {
        self.appID = appID
        self.processObjectIDs = processObjectIDs
        self.gain = gain
    }
}

/// The exact set of CoreAudio process taps that should be active right now.
/// An empty plan tears down every tap so untouched apps keep the native path.
public struct TapPlan: Equatable, Sendable {
    public let globalGain: Float?
    public let globalExcludedProcessObjectIDs: [UInt32]
    public let appTaps: [AppTapTarget]

    public static let empty = TapPlan(
        globalGain: nil,
        globalExcludedProcessObjectIDs: [],
        appTaps: []
    )

    public var isEmpty: Bool {
        globalGain == nil && appTaps.isEmpty
    }

    public init(
        globalGain: Float?,
        globalExcludedProcessObjectIDs: [UInt32],
        appTaps: [AppTapTarget]
    ) {
        self.globalGain = globalGain
        self.globalExcludedProcessObjectIDs = globalExcludedProcessObjectIDs
        self.appTaps = appTaps
    }
}

/// Computes which process taps are needed and at what gain, combining
/// per-app volume, call ducking, and software display volume in one place.
public enum AppAudioPolicy {
    public static func plan(
        playingApps: [PlayingApp],
        appLevels: [String: AppAudioLevel],
        outputSoftwareLevel: AppAudioLevel = AppAudioLevel(),
        isInputRecording: Bool = false,
        ducking: CallDuckingConfig = CallDuckingConfig(),
        selfProcessObjectID: UInt32? = nil,
        suspendsTaps: Bool = false
    ) -> TapPlan {
        guard !suspendsTaps else { return .empty }

        let outputGain = outputSoftwareLevel.effectiveGain
        let needsGlobalTap = !outputSoftwareLevel.isNeutral

        var appTaps: [AppTapTarget] = []
        for app in playingApps where !app.processObjectIDs.isEmpty {
            let appGain = (appLevels[app.id] ?? AppAudioLevel()).effectiveGain
            let shouldDuck = isInputRecording
                && ducking.isEnabled
                && !app.isRecordingInput
                && (ducking.scope == .allOtherApps || ducking.chosenAppIDs.contains(app.id))
            let duckGain = shouldDuck ? AppAudioLevel.clamp(ducking.level) : 1
            let appFactor = appGain * duckGain

            if appFactor < 1 - AppAudioLevel.neutralTolerance {
                appTaps.append(AppTapTarget(
                    appID: app.id,
                    processObjectIDs: app.processObjectIDs,
                    gain: outputGain * appFactor
                ))
            }
        }

        guard needsGlobalTap else {
            return TapPlan(
                globalGain: nil,
                globalExcludedProcessObjectIDs: [],
                appTaps: appTaps
            )
        }

        var seen = Set<UInt32>()
        var excluded: [UInt32] = []
        if let selfID = selfProcessObjectID, seen.insert(selfID).inserted {
            excluded.append(selfID)
        }
        for id in appTaps.flatMap(\.processObjectIDs) where seen.insert(id).inserted {
            excluded.append(id)
        }

        return TapPlan(
            globalGain: outputGain,
            globalExcludedProcessObjectIDs: excluded,
            appTaps: appTaps
        )
    }
}
