import Foundation
import Testing
@testable import AudioPriorityCore

private func withIsolatedDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let suite = "AppAudioPolicyTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults)
}

@Test
func untouchedAppsOnHardwareVolumeOutputNeedZeroTaps() {
    let plan = AppAudioPolicy.plan(
        playingApps: [
            PlayingApp(id: "com.apple.Music", name: "Music", processObjectIDs: [101]),
            PlayingApp(id: "com.spotify.client", name: "Spotify", processObjectIDs: [102, 103]),
        ],
        appLevels: [:],
        outputSoftwareLevel: AppAudioLevel(volume: 1, isMuted: false),
        isInputRecording: false,
        ducking: CallDuckingConfig(isEnabled: true, level: 0.2),
        selfProcessObjectID: 99
    )
    #expect(plan.isEmpty)
    #expect(plan.globalGain == nil)
    #expect(plan.appTaps.isEmpty)
}

@Test
func loweredOrMutedAppGetsIndividualTapWhileOtherAppsStayUntouched() {
    let plan = AppAudioPolicy.plan(
        playingApps: [
            PlayingApp(id: "com.apple.Music", name: "Music", processObjectIDs: [101]),
            PlayingApp(id: "com.spotify.client", name: "Spotify", processObjectIDs: [102, 103]),
            PlayingApp(id: "com.apple.Safari", name: "Safari", processObjectIDs: [104]),
        ],
        appLevels: [
            "com.spotify.client": AppAudioLevel(volume: 0.4, isMuted: false),
            "com.apple.Safari": AppAudioLevel(volume: 0.8, isMuted: true),
        ],
        selfProcessObjectID: 99
    )
    #expect(plan.globalGain == nil)
    #expect(plan.appTaps == [
        AppTapTarget(appID: "com.spotify.client", processObjectIDs: [102, 103], gain: 0.4),
        AppTapTarget(appID: "com.apple.Safari", processObjectIDs: [104], gain: 0),
    ])
}

@Test
func softwareDisplayVolumeUsesGlobalTapExcludingSelfAndIndividuallyTappedApps() {
    let plan = AppAudioPolicy.plan(
        playingApps: [
            PlayingApp(id: "com.apple.Music", name: "Music", processObjectIDs: [101]),
            PlayingApp(id: "com.spotify.client", name: "Spotify", processObjectIDs: [102, 103]),
        ],
        appLevels: [
            "com.spotify.client": AppAudioLevel(volume: 0.5, isMuted: false),
        ],
        outputSoftwareLevel: AppAudioLevel(volume: 0.6, isMuted: false),
        selfProcessObjectID: 99
    )
    #expect(plan.globalGain == 0.6)
    #expect(plan.globalExcludedProcessObjectIDs == [99, 102, 103])
    #expect(plan.appTaps == [
        AppTapTarget(appID: "com.spotify.client", processObjectIDs: [102, 103], gain: 0.3),
    ])
}

@Test
func callDuckingInAllOtherAppsModeExcludesRecordingApp() {
    let plan = AppAudioPolicy.plan(
        playingApps: [
            PlayingApp(id: "us.zoom.xos", name: "Zoom", processObjectIDs: [201], isRecordingInput: true),
            PlayingApp(id: "com.spotify.client", name: "Spotify", processObjectIDs: [202], isRecordingInput: false),
        ],
        appLevels: [
            "com.spotify.client": AppAudioLevel(volume: 0.5, isMuted: false),
        ],
        isInputRecording: true,
        ducking: CallDuckingConfig(isEnabled: true, level: 0.2, scope: .allOtherApps),
        selfProcessObjectID: 99
    )
    #expect(plan.globalGain == nil)
    #expect(plan.appTaps == [
        AppTapTarget(appID: "com.spotify.client", processObjectIDs: [202], gain: 0.1),
    ])
}

@Test
func callDuckingInChosenAppsModeDucksOnlyChosenNonRecordingApps() {
    let plan = AppAudioPolicy.plan(
        playingApps: [
            PlayingApp(id: "us.zoom.xos", name: "Zoom", processObjectIDs: [201], isRecordingInput: true),
            PlayingApp(id: "com.apple.Music", name: "Music", processObjectIDs: [202], isRecordingInput: false),
            PlayingApp(id: "com.apple.Safari", name: "Safari", processObjectIDs: [203], isRecordingInput: false),
        ],
        appLevels: [:],
        isInputRecording: true,
        ducking: CallDuckingConfig(
            isEnabled: true,
            level: 0.25,
            scope: .chosenApps,
            chosenAppIDs: ["us.zoom.xos", "com.apple.Music"]
        )
    )
    #expect(plan.appTaps == [
        AppTapTarget(appID: "com.apple.Music", processObjectIDs: [202], gain: 0.25),
    ])
}

@Test
func suspendingTapsClearsPlanEvenWhenOutputOrAppIsLowered() {
    let plan = AppAudioPolicy.plan(
        playingApps: [
            PlayingApp(id: "com.spotify.client", name: "Spotify", processObjectIDs: [102]),
        ],
        appLevels: ["com.spotify.client": AppAudioLevel(volume: 0.3)],
        outputSoftwareLevel: AppAudioLevel(volume: 0.5),
        isInputRecording: true,
        ducking: CallDuckingConfig(isEnabled: true, level: 0.2),
        selfProcessObjectID: 99,
        suspendsTaps: true
    )
    #expect(plan.isEmpty)
}

@Test
func storePersistsNonNeutralLevelsAndClearsNeutralOrForgottenEntries() throws {
    try withIsolatedDefaults { defaults in
        let store = PriorityStore(defaults: defaults)

        store.setAppAudioLevel(AppAudioLevel(volume: 0.45), for: "com.spotify.client")
        #expect(store.appAudioLevel(for: "com.spotify.client") == AppAudioLevel(volume: 0.45))

        // Returning to 100% unmuted removes the entry so UserDefaults stays clean.
        store.setAppAudioLevel(AppAudioLevel(volume: 1, isMuted: false), for: "com.spotify.client")
        #expect(store.appAudioLevels.isEmpty)

        // Display software level persists and is cleared when the output is forgotten.
        store.setDisplaySoftwareLevel(AppAudioLevel(volume: 0.7), for: "HDMI-1")
        #expect(store.displaySoftwareLevel(for: "HDMI-1") == AppAudioLevel(volume: 0.7))
        store.forget(uid: "HDMI-1", role: .output)
        #expect(store.displaySoftwareLevels.isEmpty)

        // Call ducking config round-trips.
        let config = CallDuckingConfig(
            isEnabled: true,
            level: 0.15,
            scope: .chosenApps,
            chosenAppIDs: ["com.apple.Music"]
        )
        store.callDucking = config
        #expect(store.callDucking == config)
    }
}
