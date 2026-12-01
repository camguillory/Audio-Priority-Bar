import AudioPriorityCore
import CoreAudio
import Foundation
import Testing
@testable import AudioPriorityBar

@MainActor
final class FakeAudio {
    var catalog: [AudioDevice] = []
    var defaults: [DeviceRole: UInt32] = [:]
    var volume: Float?
    var muted: Set<String> = []
    var selections: [(DeviceRole, UInt32)] = []
    var selectionSucceeds = true
    var failedSelectionRoles: Set<DeviceRole> = []
    var volumeReadCount = 0
    var muteReadCount = 0
    /// Devices without a settable mute property, like ZoomAudioDevice or a
    /// Scarlett Solo.
    var noMuteProperty: Set<UInt32> = []
    var inputVolumes: [UInt32: Float] = [:]
    var running: Set<UInt32> = []

    var operations: AudioOperations {
        AudioOperations(
            devices: { self.catalog },
            defaultDevice: { self.defaults[$0] },
            setDefault: {
                guard self.selectionSucceeds,
                      !self.failedSelectionRoles.contains($0) else {
                    return false
                }
                self.defaults[$0] = $1
                self.selections.append(($0, $1))
                return true
            },
            outputVolume: {
                self.volumeReadCount += 1
                return self.volume
            },
            setOutputVolume: {
                self.volume = $0
                return true
            },
            isMuted: {
                self.muteReadCount += 1
                return self.muted.contains("\($0.rawValue):\($1)")
            },
            setMute: { role, id, muted in
                guard !self.noMuteProperty.contains(id) else { return false }
                if muted {
                    self.muted.insert("\(role.rawValue):\(id)")
                } else {
                    self.muted.remove("\(role.rawValue):\(id)")
                }
                return true
            },
            canSetMute: { !self.noMuteProperty.contains($1) },
            inputVolume: { self.inputVolumes[$0] },
            setInputVolume: {
                guard self.inputVolumes[$0] != nil else { return false }
                self.inputVolumes[$0] = $1
                return true
            },
            isRunning: { self.running.contains($0) }
        )
    }
}

@MainActor
func testModel(
    audio: FakeAudio,
    defaults: UserDefaults,
    usable: @escaping (AudioDevice) -> Bool = { _ in true },
    state: @escaping (AudioDevice) -> LinkState? = { _ in nil },
    taps: TapOperations = TapOperations(),
    isUserPicking: @escaping () -> Bool = { false }
) -> AppModel {
    AppModel(
        store: PriorityStore(defaults: defaults),
        audio: audio.operations,
        link: LinkOperations(isUsable: usable, state: state),
        taps: taps,
        isUserPicking: isUserPicking
    )
}

func output(
    _ id: UInt32,
    _ uid: String,
    _ name: String = "Speaker"
) -> AudioDevice {
    AudioDevice(platformID: id, uid: uid, name: name, role: .output)
}

func input(
    _ id: UInt32,
    _ uid: String,
    _ name: String = "Microphone"
) -> AudioDevice {
    AudioDevice(platformID: id, uid: uid, name: name, role: .input)
}

func isolatedDefaults() -> UserDefaults {
    let suite = "AppModelTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

@Test
@MainActor
func startupSelectsHighestPriorityInputAndOutput() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    audio.catalog = [input(1, "mic"), output(2, "speaker")]
    let model = testModel(audio: audio, defaults: defaults)

    model.start()

    #expect(audio.selections.map(\.0) == [.output, .input])
    #expect(model.currentInputID == 1)
    #expect(model.currentOutputID == 2)
}

@Test
@MainActor
func startupScansMuteStateOnceAfterSelectingDefaults() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    audio.catalog = [input(1, "mic"), output(2, "speaker")]
    let model = testModel(audio: audio, defaults: defaults)

    model.start()

    #expect(audio.muteReadCount == 4)
}

@Test
@MainActor
func muteAndVolumeCallbacksAreCoalesced() async {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.volumeReadCount = 0

    model.handleMuteOrVolumeChanged()
    model.handleMuteOrVolumeChanged()
    for _ in 0..<100 where audio.volumeReadCount == 0 {
        await Task.yield()
    }

    #expect(audio.volumeReadCount == 1)
}

@Test
@MainActor
func failedSelectionDoesNotClaimDeviceIsCurrent() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    audio.selectionSucceeds = false
    let model = testModel(audio: audio, defaults: defaults)

    model.start()

    #expect(model.currentOutputID == nil)
    #expect(audio.selections.isEmpty)
}

@Test
@MainActor
func startupPrefersHeadphonesOverSpeakers() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults)

    model.start()

    #expect(model.currentOutputID == headphones.platformID)
    #expect(model.activeOutputCategory == .headphone)
}

@Test
@MainActor
func startupFallsBackWhenHeadphonesAreUnusable() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let unavailable = output(2, "jabra", "Jabra Link 380")
    audio.catalog = [speaker, unavailable]
    let model = testModel(
        audio: audio,
        defaults: defaults,
        usable: { $0.uid != "jabra" }
    )

    model.start()

    #expect(audio.selections.last?.1 == speaker.platformID)
    #expect(model.activeOutputCategory == .speaker)
}

@Test
@MainActor
func neverAutoSelectDeviceRemainsVisible() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    let speaker = output(1, "speaker")
    store.setNeverUse(speaker, true)
    let audio = FakeAudio()
    audio.catalog = [speaker]
    let model = testModel(audio: audio, defaults: defaults)

    model.start()

    #expect(model.speakerDevices == [speaker])
    #expect(audio.selections.isEmpty)
}

@Test
@MainActor
func showAllRevealsHiddenDevicesInTheirOwnList() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    let kept = output(1, "speaker")
    let hidden = output(2, "hdmi", "HDMI")
    store.hide(hidden, in: .speaker)
    let audio = FakeAudio()
    audio.catalog = [kept, hidden]
    let model = testModel(audio: audio, defaults: defaults)

    model.start()

    #expect(model.speakerDevices == [kept])
    #expect(model.hiddenSpeakerDevices == [hidden])

    model.showAll = true
    model.refreshDevices()

    #expect(model.speakerDevices == [kept, hidden])
    #expect(model.hiddenSpeakerDevices.isEmpty)
}

/// A started model whose Bluetooth read returns the Echo Dot under `list`,
/// `device_connected` or `device_not_connected`.
@MainActor
private func modelWithPairedEcho(
    _ audio: FakeAudio,
    list: String,
    defaults: UserDefaults = isolatedDefaults()
) async throws -> AppModel {
    let profile = Data("""
    {"SPBluetoothDataType": [{"\(list)": [
      {"Echo Dot-65W": {"device_address": "AC:41:6A:C5:C3:F1", "device_minorType": "Speaker"}}
    ]}]}
    """.utf8)
    let battery = BluetoothBatteryMonitor(read: { profile })
    let model = AppModel(
        store: PriorityStore(defaults: defaults),
        audio: audio.operations,
        link: LinkOperations(isUsable: { _ in true }, state: { _ in nil }),
        battery: battery
    )
    model.start()
    for _ in 0..<1000 where battery.report.pairedAudio.isEmpty { await Task.yield() }
    try #require(!battery.report.pairedAudio.isEmpty)
    return model
}

private let echo = output(2, "AC-41-6A-C5-C3-F1:output", "Echo Dot-65W")

@Test
@MainActor
func aDisconnectedBluetoothSpeakerStaysListedDimmedWithoutWaitingForTheProfiler() async throws {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker"), echo]
    // Measured: right after the Echo Dot dropped, system_profiler still listed
    // it as connected.
    let model = try await modelWithPairedEcho(audio, list: "device_connected")
    #expect(model.speakerDevices.map(\.uid) == ["speaker", echo.uid])
    #expect(model.speakerDevices.map(\.isConnected) == [true, true])

    audio.catalog = [output(1, "speaker")]
    model.handleDevicesChanged()

    #expect(model.speakerDevices.map(\.uid) == ["speaker", echo.uid])
    #expect(model.speakerDevices.map(\.isConnected) == [true, false])
    #expect(model.canConnect(try #require(model.speakerDevices.last)))
}

@Test
@MainActor
func aBluetoothSpeakerClickedWhileOffIsSelectedOnceItConnects() async throws {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = try await modelWithPairedEcho(audio, list: "device_not_connected")
    #expect(model.currentOutputID == 1)
    model.selectingBluetoothAddress = "AC-41-6A-C5-C3-F1"

    // The built-in speaker ranks first, so automatic switching alone would
    // keep it.
    audio.catalog.append(echo)
    model.handleDevicesChanged()

    #expect(model.currentOutputID == echo.platformID)
    #expect(!model.isManualMode)
    #expect(model.selectingBluetoothAddress == nil)
}

@Test
@MainActor
func aClickedBluetoothSpeakerStaysWhenItsMicrophoneArrivesLater() async throws {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = try await modelWithPairedEcho(audio, list: "device_not_connected")
    model.selectingBluetoothAddress = "AC-41-6A-C5-C3-F1"
    audio.catalog.append(echo)
    model.handleDevicesChanged()

    audio.catalog.append(input(3, "AC-41-6A-C5-C3-F1:input", "Echo Dot-65W"))
    model.handleDevicesChanged()

    #expect(model.currentOutputID == echo.platformID)
}

@Test
@MainActor
func aHiddenBluetoothSpeakerIsListedOnlyWhenShowingEverything() async throws {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = try await modelWithPairedEcho(audio, list: "device_not_connected")
    let paired = try #require(model.speakerDevices.first { $0.uid == echo.uid })

    model.hide(paired)
    #expect(model.speakerDevices.map(\.uid) == ["speaker"])
    #expect(model.hiddenSpeakerDevices.map(\.uid) == [echo.uid])

    model.showAll = true
    model.refreshDevices()
    #expect(model.speakerDevices.map(\.uid) == ["speaker", echo.uid])
}

@Test
@MainActor
func aForgottenBluetoothSpeakerStaysGoneUntilItConnectsAgain() async throws {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = try await modelWithPairedEcho(audio, list: "device_not_connected")
    let paired = try #require(model.speakerDevices.first { $0.uid == echo.uid })

    model.forget(paired)
    model.showAll = true
    model.refreshDevices()
    #expect(model.speakerDevices.map(\.uid) == ["speaker"])

    audio.catalog.append(echo)
    model.handleDevicesChanged()
    audio.catalog.removeLast()
    model.handleDevicesChanged()
    #expect(model.speakerDevices.map(\.uid) == ["speaker", echo.uid])
}

@Test
@MainActor
func aPairedSpeakerRememberedAsHeadphonesIsListedUnderSpeakers() async throws {
    // Measured: a JBL Xtreme was remembered as headphones before a Bluetooth
    // headphones claim was ignored, while Bluetooth reports it as a speaker.
    let defaults = isolatedDefaults()
    var remembered = echo
    remembered.declaredCategory = .headphone
    PriorityStore(defaults: defaults).remember([remembered])
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]

    let model = try await modelWithPairedEcho(audio, list: "device_not_connected", defaults: defaults)

    #expect(model.speakerDevices.map(\.uid) == ["speaker", echo.uid])
    #expect(model.headphoneDevices.isEmpty)
}

@Test
@MainActor
func connectedBluetoothDevicesFollowTheirBluetoothClassOfDevice() async throws {
    let pill = AudioDevice(
        platformID: 2,
        uid: "11-22-33-44-55-66:output",
        name: "Beats Pill",
        role: .output,
        transportType: kAudioDeviceTransportTypeBluetooth
    )
    let unnamedHeadset = AudioDevice(
        platformID: 3,
        uid: "AA-BB-CC-DD-EE-FF:output",
        name: "Studio BT-10",
        role: .output,
        transportType: kAudioDeviceTransportTypeBluetooth
    )
    let profile = Data("""
    {"SPBluetoothDataType": [{"device_connected": [
      {"Beats Pill": {"device_address": "11:22:33:44:55:66", "device_minorType": "Speaker"}},
      {"Studio BT-10": {"device_address": "AA:BB:CC:DD:EE:FF", "device_minorType": "Headphones"}}
    ]}]}
    """.utf8)
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker"), pill, unnamedHeadset]
    let battery = BluetoothBatteryMonitor(read: { profile })
    let model = AppModel(
        store: PriorityStore(defaults: defaults),
        audio: audio.operations,
        link: LinkOperations(isUsable: { _ in true }, state: { _ in nil }),
        battery: battery
    )
    model.start()
    for _ in 0..<1000 where battery.report.pairedAudio.isEmpty { await Task.yield() }
    try #require(!battery.report.pairedAudio.isEmpty)

    // Without the Bluetooth class, "beats" would file Beats Pill under
    // Headphones and "Studio BT-10" would land in Speakers.
    #expect(model.speakerDevices.map(\.uid) == ["speaker", pill.uid])
    #expect(model.headphoneDevices.map(\.uid) == [unnamedHeadset.uid])
    #expect(model.store.storedDevice(uid: pill.uid, role: .output)?.declaredCategory == .speaker)
    #expect(model.store.storedDevice(uid: unnamedHeadset.uid, role: .output)?.declaredCategory == .headphone)
}

@Test
@MainActor
func theIdleMicOfHeadphonesPlayingCountsAsInUse() {
    // AirPods play while the Mac's own mic records, so the AirPods mic row is
    // not current yet disconnecting it would cut the sound.
    let airpods = output(1, "70-AE-2A-5E-21-CD:output", "AirPods Pro")
    let airpodsMic = input(3, "70-AE-2A-5E-21-CD:input", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [airpods, echo, airpodsMic, input(4, "BuiltInMicrophoneDevice")]
    audio.defaults = [.output: 1, .input: 4]
    let model = testModel(audio: audio, defaults: isolatedDefaults())

    model.refreshDevices()

    #expect(model.isInUse(airpodsMic))
    #expect(!model.isInUse(echo))
}

@Test
@MainActor
func aBluetoothDeviceStopsShowingConnectingOnceCoreAudioHasIt() {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    model.connectingBluetoothAttempts = ["AC-41-6A-C5-C3-F1": UUID()]

    audio.catalog.append(output(2, "AC-41-6A-C5-C3-F1:output", "Echo Dot-65W"))
    model.handleDevicesChanged()

    #expect(model.connectingBluetoothAttempts.isEmpty)
}

@Test
@MainActor
func aBluetoothDeviceWithAnUnfamiliarUIDIsMatchedByName() async throws {
    // Not seen on hardware: an LE Audio device whose UID is not built from its
    // address must be listed once, not also as a paired device that is off,
    // and offer Disconnect.
    var oddEcho = output(2, "le-audio-echo", "Echo Dot-65W")
    oddEcho.transportType = kAudioDeviceTransportTypeBluetoothLE
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker"), oddEcho]

    let model = try await modelWithPairedEcho(audio, list: "device_connected")

    #expect(model.speakerDevices.map(\.uid) == ["speaker", "le-audio-echo"])
    #expect(model.bluetoothAddress(of: oddEcho) == "AC-41-6A-C5-C3-F1")
    #expect(model.canDisconnect(oddEcho))
}

@Test
@MainActor
func anOutsideChangeIsSwitchedBackAndAutomaticStaysOn() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.selections.removeAll()
    var notices: [[AudioDevice]] = []
    model.onAutomaticSwitch = { notices.append($0) }

    audio.defaults[.output] = speaker.platformID
    model.handleDefaultChanged(.output)

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == headphones.platformID)
    #expect(audio.selections.map(\.1) == [headphones.platformID])
    #expect(notices.map { $0.map(\.uid) } == [["headphones"]])
}

@Test
@MainActor
func speakersTakingOverFromDisconnectedHeadphonesStartMuted() {
    let defaults = isolatedDefaults()
    PriorityStore(defaults: defaults).mutesSpeakersWhenHeadphonesDisconnect = true
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    #expect(model.currentOutputID == headphones.platformID)

    audio.catalog = [speaker]
    model.handleDevicesChanged()

    #expect(model.currentOutputID == speaker.platformID)
    #expect(model.isActiveOutputMuted)
}

@Test
@MainActor
func speakersTakingOverFromAPoweredOffJabraHeadsetStartMuted() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.mutesSpeakersWhenHeadphonesDisconnect = true
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let jabra = output(2, "jabra", "Jabra Link 380")
    store.setCategory(.headphone, for: jabra)
    audio.catalog = [speaker, jabra]
    var isHeadsetOn = true
    let model = testModel(
        audio: audio,
        defaults: defaults,
        usable: { $0.uid != "jabra" || isHeadsetOn }
    )
    model.start()
    #expect(model.currentOutputID == jabra.platformID)

    // The dongle stays plugged in, so only the link verdict changes.
    isHeadsetOn = false
    model.handleLinkChanged()

    #expect(model.currentOutputID == speaker.platformID)
    #expect(model.isActiveOutputMuted)
}

@Test
@MainActor
func speakersStartMutedWhenMacOSMovesTheOutputAfterTheHeadphonesLeave() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    store.mutesSpeakersWhenHeadphonesDisconnect = true
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    audio.defaults[.output] = headphones.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    // The device list can change while the default still names the
    // headphones that are already gone.
    audio.catalog = [speaker]
    model.handleDevicesChanged()
    audio.defaults[.output] = speaker.platformID
    model.handleDefaultChanged(.output)

    #expect(model.isActiveOutputMuted)
}

@Test
@MainActor
func speakersStayUnmutedUnlessThePlayingHeadphonesLeaveWithTheOptionOn() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    store.mutesSpeakersWhenHeadphonesDisconnect = false
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    audio.defaults[.output] = headphones.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    audio.catalog = [speaker]
    audio.defaults[.output] = speaker.platformID
    model.handleDevicesChanged()
    #expect(!model.isActiveOutputMuted)

    model.setMutesSpeakersWhenHeadphonesDisconnect(true)
    audio.catalog = [speaker, headphones]
    model.handleDevicesChanged()
    audio.catalog = [speaker]
    model.handleDevicesChanged()
    #expect(!model.isActiveOutputMuted)
}

@Test
@MainActor
func aPickInControlCenterStaysUntilADeviceTheListWouldUseConnects() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { true })
    model.start()
    audio.selections.removeAll()

    audio.defaults[.output] = speaker.platformID
    model.handleDefaultChanged(.output)
    // A Jabra verdict refreshes the lists without connecting anything.
    model.handleLinkChanged()

    #expect(!model.isManualMode)
    #expect(audio.selections.isEmpty)
    #expect(model.currentOutputID == speaker.platformID)

    // Neither a microphone nor the headphones leaving changes what the
    // output list would use next.
    audio.catalog.append(input(3, "usb-mic", "USB Mic"))
    model.handleDevicesChanged()
    audio.catalog.removeAll { $0.uid == headphones.uid }
    model.handleDevicesChanged()

    #expect(model.currentOutputID == speaker.platformID)

    audio.catalog.append(headphones)
    model.handleDevicesChanged()

    #expect(model.currentOutputID == headphones.platformID)
}

@Test
@MainActor
func aJabraHeadsetEndsAPickOnlyOnceItsCheckSaysItIsOn() {
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let monitor = output(2, "monitor", "Studio Monitor")
    let jabra = output(3, "jabra", "Jabra Link 380")
    audio.catalog = [speaker, monitor]
    var linkState: LinkState = .checking
    let model = testModel(
        audio: audio,
        defaults: isolatedDefaults(),
        usable: { device in
            device.uid == jabra.uid
                ? JabraLink.allowsSelection(isSupported: true, state: linkState)
                : true
        },
        state: { $0.uid == jabra.uid ? linkState : nil }
    )
    model.start()
    let other = model.currentOutputID == speaker.platformID ? monitor : speaker
    model.selectManually(other)
    model.handleDefaultChanged(.output)

    audio.catalog.append(jabra)
    model.handleDevicesChanged()
    #expect(model.currentOutputID == other.platformID)

    linkState = .down
    model.handleLinkChanged()
    #expect(model.currentOutputID == other.platformID)

    linkState = .up
    model.handleLinkChanged()
    #expect(model.currentOutputID == jabra.platformID)
}

@Test
@MainActor
func airPodsTakingTheMicrophoneOnEarDetectionIsSwitchedBack() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    let airPods = output(1, "airpods-out", "AirPods Pro")
    let airPodsMic = input(2, "airpods-in", "AirPods Pro")
    let scarlett = input(3, "scarlett", "Scarlett Solo USB")
    store.savePriorities([scarlett, airPodsMic], role: .input)
    let audio = FakeAudio()
    audio.catalog = [airPods, airPodsMic, scarlett]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    #expect(model.currentInputID == scarlett.platformID)

    // Long after they connected, putting them in makes macOS move the mic.
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDefaultChanged(.input)

    #expect(!model.isManualMode)
    #expect(model.currentInputID == scarlett.platformID)
    #expect(model.currentOutputID == airPods.platformID)
}

@Test
@MainActor
func airPodsTakingTheOutputBackInManualModeIsSwitchedBack() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let airPodsMic = input(3, "airpods-in", "AirPods Pro")
    let scarlett = input(4, "scarlett", "Scarlett Solo USB")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods, airPodsMic, scarlett]
    audio.defaults[.output] = airPods.platformID
    audio.defaults[.input] = scarlett.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    model.selectManually(speaker)
    model.handleDefaultChanged(.output)
    audio.selections.removeAll()

    // Seen in a real trace: seconds after the pick, with nothing connecting,
    // macOS moves the output and microphone to the AirPods in the user's ears.
    audio.defaults[.output] = airPods.platformID
    model.handleDefaultChanged(.output)
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDefaultChanged(.input)

    #expect(model.isManualMode)
    #expect(model.currentOutputID == speaker.platformID)
    #expect(model.currentInputID == scarlett.platformID)
    #expect(audio.selections.map(\.1) == [speaker.platformID, scarlett.platformID])
}

@Test
@MainActor
func airPodsTakingTheOutputAfterAPickAreSwitchedBackWithAutomaticOn() {
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    model.selectManually(speaker)
    model.handleDefaultChanged(.output)
    audio.selections.removeAll()

    audio.defaults[.output] = airPods.platformID
    model.handleDefaultChanged(.output)

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == speaker.platformID)
    #expect(audio.selections.map(\.1) == [speaker.platformID])
}

@Test
@MainActor
func airPodsTakingBothDevicesAtOnceInManualModeAreBothSwitchedBack() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let airPodsMic = input(3, "airpods-in", "AirPods Pro")
    let scarlett = input(4, "scarlett", "Scarlett Solo USB")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods, airPodsMic, scarlett]
    audio.defaults[.output] = speaker.platformID
    audio.defaults[.input] = scarlett.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    // Seen in a real trace: macOS moves both 3 ms apart, so the input has
    // already moved when the output's event is handled.
    audio.defaults[.output] = airPods.platformID
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDefaultChanged(.output)
    model.handleDefaultChanged(.input)

    #expect(model.currentOutputID == speaker.platformID)
    #expect(model.currentInputID == scarlett.platformID)
    #expect(audio.defaults[.output] == speaker.platformID)
    #expect(audio.defaults[.input] == scarlett.platformID)
}

@Test
@MainActor
func airPodsConnectingInManualModeTakeTheOutputButNotTheMicrophone() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    store.selectsPairedDevice = false
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let airPodsMic = input(3, "airpods-in", "AirPods Pro")
    let scarlett = input(4, "scarlett", "Scarlett Solo USB")
    let audio = FakeAudio()
    audio.catalog = [speaker, scarlett]
    audio.defaults[.output] = speaker.platformID
    audio.defaults[.input] = scarlett.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    // Seen in a real trace (AirPods Pro out of the case, macOS 26.6.2): they
    // join the device list with both defaults already on them, so the
    // default-change events that follow find nothing moved.
    audio.catalog += [airPods, airPodsMic]
    audio.defaults[.output] = airPods.platformID
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDevicesChanged()
    model.handleDefaultChanged(.output)
    model.handleDefaultChanged(.input)

    #expect(model.currentOutputID == airPods.platformID)
    #expect(model.currentInputID == scarlett.platformID)
    #expect(audio.selections.map(\.1) == [scarlett.platformID])
    let reasons = model.recentSwitches.map { "\($0.role.rawValue) \($0.reason)" }
    #expect(reasons.contains("output by macOS, Control Center or another app"))
    #expect(reasons.contains("input switched back"))
}

@Test
@MainActor
func aUSBHeadsetConnectingInManualModeBringsItsMicrophoneWhenHalvesGoTogether() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let headset = output(2, "AppleUSBAudioEngine:Vendor:Headset:SN1:1", "USB Headset")
    let headsetMic = input(3, "AppleUSBAudioEngine:Vendor:Headset:SN1:2", "USB Headset")
    let scarlett = input(4, "scarlett", "Scarlett Solo USB")
    let audio = FakeAudio()
    audio.catalog = [speaker, scarlett]
    audio.defaults[.output] = speaker.platformID
    audio.defaults[.input] = scarlett.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    audio.catalog += [headset, headsetMic]
    audio.defaults[.output] = headset.platformID
    audio.defaults[.input] = headsetMic.platformID
    model.handleDevicesChanged()
    model.handleDefaultChanged(.output)
    model.handleDefaultChanged(.input)

    #expect(model.currentInputID == headsetMic.platformID)
    #expect(audio.selections.isEmpty)
}

@Test
@MainActor
func theMicrophoneMacOSPicksWhenTheHeldOneLeavesIsHeldInstead() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let airPodsMic = input(3, "airpods-in", "AirPods Pro")
    let scarlett = input(4, "scarlett", "Scarlett Solo USB")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods, airPodsMic, scarlett]
    audio.defaults[.output] = airPods.platformID
    audio.defaults[.input] = airPodsMic.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    // Back in the case, macOS moves the microphone to the Scarlett.
    audio.catalog = [speaker, scarlett]
    audio.defaults[.output] = speaker.platformID
    audio.defaults[.input] = scarlett.platformID
    model.handleDevicesChanged()
    audio.catalog = [speaker, scarlett, airPods, airPodsMic]
    audio.defaults[.output] = airPods.platformID
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDevicesChanged()

    #expect(model.currentInputID == scarlett.platformID)
    #expect(audio.selections.map(\.1) == [scarlett.platformID])
}

@Test
@MainActor
func aControlCenterWindowWhileAirPodsConnectIsNotTakenForAPick() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    store.selectsPairedDevice = false
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let airPodsMic = input(3, "airpods-in", "AirPods Pro")
    let scarlett = input(4, "scarlett", "Scarlett 2i2 USB")
    let audio = FakeAudio()
    audio.catalog = [speaker, scarlett]
    audio.defaults[.output] = speaker.platformID
    audio.defaults[.input] = scarlett.platformID
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { true })
    model.start()

    // Seen in a real trace (AirPods Pro out of the case, macOS 26.6.2): the
    // output joins with the defaults on it and no known input, the
    // microphone joins 0.2 s later, and takes the default 1.6 s after that.
    audio.catalog.append(airPods)
    audio.defaults[.output] = airPods.platformID
    audio.defaults[.input] = nil
    model.handleDevicesChanged()
    audio.catalog.append(airPodsMic)
    model.handleDevicesChanged()
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDefaultChanged(.input)

    #expect(model.currentOutputID == airPods.platformID)
    #expect(model.currentInputID == scarlett.platformID)
}

@Test
@MainActor
func aMicrophoneFirstSeenByADefaultChangeStillCountsAsJustConnected() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    store.selectsPairedDevice = false
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let airPodsMic = input(3, "airpods-in", "AirPods Pro")
    let scarlett = input(4, "scarlett", "Scarlett 2i2 USB")
    let audio = FakeAudio()
    audio.catalog = [speaker, scarlett]
    audio.defaults[.output] = speaker.platformID
    audio.defaults[.input] = scarlett.platformID
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { true })
    model.start()

    audio.catalog.append(airPods)
    audio.defaults[.output] = airPods.platformID
    audio.defaults[.input] = nil
    model.handleDevicesChanged()
    audio.catalog.append(airPodsMic)
    model.handleDefaultChanged(.output)
    model.handleDevicesChanged()
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDefaultChanged(.input)

    #expect(model.currentInputID == scarlett.platformID)
}

@Test
@MainActor
func aSlowAirPodsHandoverIsNotTakenForAPickWithAutomaticOn() {
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let airPods = output(2, "airpods-out", "AirPods Pro")
    let airPodsMic = input(3, "airpods-in", "AirPods Pro")
    let scarlett = input(4, "scarlett", "Scarlett 2i2 USB")
    PriorityStore(defaults: defaults).savePriorities([scarlett, airPodsMic], role: .input)
    let audio = FakeAudio()
    audio.catalog = [speaker, scarlett]
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { true })
    var clock: TimeInterval = 100
    model.uptime = { clock }
    model.start()

    audio.catalog += [airPods, airPodsMic]
    audio.defaults[.output] = airPods.platformID
    model.handleDevicesChanged()
    clock += 3
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDefaultChanged(.input)

    #expect(model.currentInputID == scarlett.platformID)
}

@Test
@MainActor
func aMicrophonePickedInControlCenterIsHeldInManualMode() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let airPodsMic = input(1, "airpods-in", "AirPods Pro")
    let builtIn = input(2, "builtin-mic", "MacBook Air Microphone")
    let scarlett = input(3, "scarlett", "Scarlett Solo USB")
    let audio = FakeAudio()
    audio.catalog = [airPodsMic, builtIn, scarlett]
    audio.defaults[.input] = scarlett.platformID
    var isPicking = true
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { isPicking })
    model.start()

    audio.defaults[.input] = builtIn.platformID
    model.handleDefaultChanged(.input)
    isPicking = false
    audio.defaults[.input] = airPodsMic.platformID
    model.handleDefaultChanged(.input)

    #expect(model.currentInputID == builtIn.platformID)
    #expect(audio.selections.map(\.1) == [builtIn.platformID])
}

@Test
@MainActor
func aPickInControlCenterStaysInManualMode() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker")
    let airPods = output(2, "airpods", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods]
    audio.defaults[.output] = speaker.platformID
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { true })
    model.start()

    audio.defaults[.output] = airPods.platformID
    model.handleDefaultChanged(.output)

    #expect(model.isManualMode)
    #expect(model.currentOutputID == airPods.platformID)
    #expect(audio.selections.isEmpty)
}

@Test
@MainActor
func aNewlyConnectedOutputStaysInManualMode() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker")
    let airPods = output(2, "airpods", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker]
    audio.defaults[.output] = speaker.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    audio.catalog.append(airPods)
    audio.defaults[.output] = airPods.platformID
    model.handleDefaultChanged(.output)

    #expect(model.currentOutputID == airPods.platformID)
    #expect(audio.selections.isEmpty)
}

@Test
@MainActor
func macOSTakingTheOutputAgainAfterASwitchBackIsLeftAndNamed() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker")
    let airPods = output(2, "airpods", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods]
    audio.defaults[.output] = speaker.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    // Smart Routing retries about 4 seconds after each switch back.
    for _ in 0..<3 {
        audio.defaults[.output] = airPods.platformID
        model.handleDefaultChanged(.output)
    }

    #expect(audio.selections.map(\.1) == [speaker.platformID])
    #expect(model.takeoverDevice?.uid == airPods.uid)

    model.selectManually(speaker)

    #expect(model.takeoverDevice == nil)
    #expect(model.currentOutputID == speaker.platformID)
}

@Test
@MainActor
func theMicrophoneIsHeldThroughSmartRoutingRetakes() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    let airPods = output(1, "airpods-out", "AirPods Pro")
    let airPodsMic = input(2, "airpods-in", "AirPods Pro")
    let scarlett = input(3, "scarlett", "Scarlett Solo USB")
    store.savePriorities([scarlett, airPodsMic], role: .input)
    let audio = FakeAudio()
    audio.catalog = [airPods, airPodsMic, scarlett]
    let model = testModel(audio: audio, defaults: defaults)
    var clock: TimeInterval = 100
    model.uptime = { clock }
    model.start()

    // The 4.4 s cadence measured on AirPods Pro, macOS 26.6.2.
    for _ in 0..<10 {
        clock += 4.4
        audio.defaults[.input] = airPodsMic.platformID
        model.handleDefaultChanged(.input)
    }

    #expect(!model.isManualMode)
    #expect(model.currentInputID == scarlett.platformID)
    #expect(model.takeoverDevice == nil)
}

@Test
@MainActor
func aFastFightOverTheMicrophonePausesTheHoldThenResumes() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let airPodsMic = input(2, "airpods-in", "AirPods Pro")
    let scarlett = input(3, "scarlett", "Scarlett Solo USB")
    let audio = FakeAudio()
    audio.catalog = [airPodsMic, scarlett]
    audio.defaults[.input] = scarlett.platformID
    let model = testModel(audio: audio, defaults: defaults)
    var clock: TimeInterval = 100
    model.uptime = { clock }
    model.start()

    // Another app taking it back within a fraction of a second, every time.
    for _ in 0..<4 {
        clock += 0.1
        audio.defaults[.input] = airPodsMic.platformID
        model.handleDefaultChanged(.input)
    }
    #expect(model.currentInputID == airPodsMic.platformID)
    #expect(model.takeoverDevice?.uid == airPodsMic.uid)

    clock += 30
    model.resumeMicrophoneHold()
    #expect(model.currentInputID == scarlett.platformID)
    #expect(model.takeoverDevice == nil)
    #expect(model.isManualMode)
}

@Test
@MainActor
func aPickDuringAPausedHoldEndsIt() {
    let defaults = isolatedDefaults()
    let airPodsMic = input(2, "airpods-in", "AirPods Pro")
    let scarlett = input(3, "scarlett", "Scarlett Solo USB")
    PriorityStore(defaults: defaults).savePriorities([scarlett, airPodsMic], role: .input)
    let audio = FakeAudio()
    audio.catalog = [airPodsMic, scarlett]
    let model = testModel(audio: audio, defaults: defaults)
    var clock: TimeInterval = 100
    model.uptime = { clock }
    model.start()
    for _ in 0..<4 {
        clock += 0.1
        audio.defaults[.input] = airPodsMic.platformID
        model.handleDefaultChanged(.input)
    }
    #expect(model.takeoverDevice?.uid == airPodsMic.uid)

    model.selectManually(airPodsMic)
    model.resumeMicrophoneHold()

    #expect(model.currentInputID == airPodsMic.platformID)
}

@Test
@MainActor
func outputMovingBeforeTheDisconnectArrivesKeepsAutomaticOn() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    // Seen in a real trace: the default moves to the speakers 40 ms before
    // the AirPods leave the device list.
    audio.defaults[.output] = speaker.platformID
    model.handleDefaultChanged(.output)
    audio.catalog = [speaker]
    model.handleDevicesChanged()

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == speaker.platformID)
}

@Test
@MainActor
func newHeadphoneBecomesAutomaticOutput() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.selections.removeAll()

    audio.catalog.append(headphones)
    model.handleDevicesChanged()

    #expect(!model.isManualMode)
    #expect(audio.selections.last?.1 == headphones.platformID)
    #expect(model.activeOutputCategory == .headphone)
}

@Test
@MainActor
func losingAndReturningHeadphonesSwitchesAutomaticOutput() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.selections.removeAll()

    audio.catalog = [speaker]
    model.handleDevicesChanged()

    #expect(audio.selections.last?.1 == speaker.platformID)
    #expect(model.activeOutputCategory == .speaker)

    audio.catalog.append(headphones)
    model.handleDevicesChanged()

    #expect(audio.selections.last?.1 == headphones.platformID)
    #expect(model.activeOutputCategory == .headphone)
}

@Test
@MainActor
func manualModeNeverChangesDevicesAutomatically() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    audio.catalog.append(output(2, "headphones", "AirPods Pro"))
    model.handleDevicesChanged()

    #expect(audio.selections.isEmpty)
    #expect(model.isManualMode)
}

@Test
@MainActor
func aPickInThePanelStaysUntilADeviceConnects() {
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let monitor = output(2, "monitor", "Studio Monitor")
    audio.catalog = [speaker, monitor]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    let other = model.currentOutputID == speaker.platformID ? monitor : speaker

    model.selectManually(other)
    model.handleDefaultChanged(.output)
    audio.selections.removeAll()
    model.handleDevicesChanged()

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == other.platformID)
    #expect(audio.selections.isEmpty)

    audio.catalog.append(output(3, "headphones", "AirPods Pro"))
    model.handleDevicesChanged()

    #expect(model.currentOutputID == 3)
}

@Test
@MainActor
func appDefaultChangeEchoKeepsAutomaticOn() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let headphones = output(1, "headphones", "AirPods Pro")
    audio.catalog = [headphones]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    model.handleDefaultChanged(.output)

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == headphones.platformID)
}

@Test
@MainActor
func systemFallbackAfterDisconnectKeepsAutomaticOn() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    audio.catalog = [speaker]
    audio.defaults[.output] = speaker.platformID
    model.handleDefaultChanged(.output)

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == speaker.platformID)
}

@Test
@MainActor
func systemChoiceDuringConnectionStillAppliesPriority() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let preferred = output(2, "preferred", "AirPods Pro")
    let newcomer = output(3, "newcomer", "USB Headphones")
    audio.catalog = [speaker, preferred]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.selections.removeAll()

    audio.catalog.append(newcomer)
    audio.defaults[.output] = newcomer.platformID
    model.handleDefaultChanged(.output)

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == preferred.platformID)
    #expect(audio.selections.last?.1 == preferred.platformID)
}

@Test
@MainActor
func unlinkedHeadsetIsSkippedDuringAutomaticSelection() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let unlinked = output(1, "jabra", "Jabra Link 380")
    let fallback = output(2, "airpods", "AirPods Pro")
    audio.catalog = [unlinked, fallback]
    let model = testModel(
        audio: audio,
        defaults: defaults,
        usable: { $0.uid != "jabra" },
        state: { $0.uid == "jabra" ? .down : nil }
    )

    model.start()

    #expect(audio.selections.last?.1 == fallback.platformID)
    #expect(model.linkState(for: unlinked) == .down)
    // The menu bar warning follows the active output only, so a powered-off
    // device we already switched away from must not raise it.
    #expect(!model.isActiveOutputLinkDown)
}

@Test
@MainActor
func menuBarWarningTracksOnlyTheActiveOutputBeingUnplayable() {
    let defaults = isolatedDefaults()

    // Manual mode parks the user on a headset that is powered off, which is
    // the case automatic switching cannot rescue them from.
    let audio = FakeAudio()
    let jabra = output(1, "jabra", "Jabra Link 380")
    audio.catalog = [jabra]
    let stranded = testModel(
        audio: audio,
        defaults: defaults,
        usable: { _ in true },
        state: { $0.uid == "jabra" ? .down : nil }
    )
    stranded.start()
    #expect(stranded.currentOutputID == jabra.platformID)
    #expect(stranded.isActiveOutputLinkDown)

    // Every other link state leaves the warning off, including the transient
    // checking window and the two states that mean "not known".
    for state in [LinkState.up, .checking, .unknown, .monitoringUnavailable] {
        let audio = FakeAudio()
        audio.catalog = [jabra]
        let model = testModel(
            audio: audio,
            defaults: defaults,
            usable: { _ in true },
            state: { _ in state }
        )
        model.start()
        #expect(!model.isActiveOutputLinkDown)
    }

    // No selected output at all.
    let empty = FakeAudio()
    let idle = testModel(audio: empty, defaults: defaults)
    idle.start()
    #expect(idle.currentOutputDevice == nil)
    #expect(!idle.isActiveOutputLinkDown)
}

@Test
@MainActor
func fullDuplexMuteStateIsRoleScoped() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    audio.catalog = [input(7, "shared"), output(7, "shared")]
    audio.muted = ["input:7"]
    let model = testModel(audio: audio, defaults: defaults)

    model.start()

    #expect(model.isMuted(input(7, "shared")))
    #expect(!model.isMuted(output(7, "shared")))
}

@Test
@MainActor
func reduceMotionKeepsMutedMicrophoneIndicatorSteady() {
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let microphone = input(1, "microphone")
    audio.catalog = [microphone]
    audio.defaults[.input] = microphone.platformID
    audio.muted = ["input:1"]
    let model = AppModel(
        store: PriorityStore(defaults: defaults),
        audio: audio.operations,
        link: LinkOperations(isUsable: { _ in true }, state: { _ in nil }),
        reduceMotion: { true }
    )

    model.start()

    #expect(model.isActiveInputMuted)
    #expect(model.micFlashState)
    model.stop()
    #expect(!model.micFlashState)
}

@Test
@MainActor
func turningOffThePulseKeepsTheMutedMicrophoneSteady() {
    let defaults = isolatedDefaults()
    PriorityStore(defaults: defaults).pulsesMutedMicrophone = false
    let audio = FakeAudio()
    let microphone = input(1, "microphone")
    audio.catalog = [microphone]
    audio.defaults[.input] = microphone.platformID
    audio.muted = ["input:1"]
    let model = AppModel(
        store: PriorityStore(defaults: defaults),
        audio: audio.operations,
        link: LinkOperations(isUsable: { _ in true }, state: { _ in nil })
    )

    model.start()

    #expect(model.isActiveInputMuted)
    #expect(model.micFlashState)
    model.stop()
    #expect(!model.micFlashState)
}

@Test
@MainActor
func headsetControlsShowOnceAndReachTheHeadset() {
    let audio = FakeAudio()
    let headphones = output(1, "link", "Jabra Link 380")
    let microphone = input(2, "link", "Jabra Link 380")
    audio.catalog = [headphones, microphone]
    let controls = JabraGNP.HeadsetControls(
        noiseMode: .hearThrough,
        sidetone: .init(isOn: true, level: 6),
        isInCall: true
    )
    var modes: [JabraGNP.NoiseMode] = []
    var sidetones: [Bool] = []
    var busy: [Bool] = []
    let model = AppModel(
        store: PriorityStore(defaults: isolatedDefaults()),
        audio: audio.operations,
        link: LinkOperations(
            isUsable: { _ in true },
            state: { _ in .up },
            headsetControls: { _ in controls },
            setNoiseMode: { mode, _ in modes.append(mode) },
            setSidetone: { isOn, _ in sidetones.append(isOn) },
            setBusy: { isBusy, _ in busy.append(isBusy) }
        )
    )

    // In a call with sidetone on, nothing of the HearThrough still chosen
    // is heard.
    #expect(model.headsetControls(for: headphones)?.audibleNoiseMode == .off)
    #expect(model.headsetControls(for: microphone) == nil)
    model.setNoiseMode(.cancelling, for: headphones)
    model.setSidetone(true, for: headphones)
    model.setBusy(false, for: headphones)
    #expect(modes == [.cancelling])
    #expect(sidetones == [true])
    #expect(busy == [false])
}

@Test
@MainActor
func theBusylightFollowsAnAppRecordingFromTheHeadsetWhenAsked() {
    let audio = FakeAudio()
    let uid = "AppleUSBAudioEngine:Unknown Manufacturer:Jabra Link 380:50C2754454"
    let headphones = output(1, uid + ":1", "Jabra Link 380")
    let microphone = input(2, uid + ":2", "Jabra Link 380")
    audio.catalog = [headphones, microphone]
    var controls = JabraGNP.HeadsetControls(noiseMode: .cancelling, isInCall: false)
    controls.isBusy = false
    var writes: [Bool] = []
    var recordings: [Bool] = []
    let model = AppModel(
        store: PriorityStore(defaults: isolatedDefaults()),
        audio: audio.operations,
        link: LinkOperations(
            isUsable: { _ in true },
            state: { _ in .up },
            headsetControls: { $0.role == .output ? controls : nil },
            setBusy: { isBusy, _ in writes.append(isBusy) },
            setRecording: { isRecording, _ in
                controls.isRecording = isRecording
                recordings.append(isRecording)
            }
        )
    )
    model.start()
    // Output playback alone never counts as recording.
    audio.running = [1]
    model.refreshMute()
    #expect(model.headsetControls(for: headphones)?.playsCallAudio == false)
    #expect(recordings.last == false)

    // Each step below is what the model sees once the microphone settles.
    audio.running = [2]
    model.refreshMute()
    #expect(model.headsetControls(for: headphones)?.isRecording == true)
    #expect(model.headsetControls(for: headphones)?.playsCallAudio == true)
    #expect(model.headsetControls(for: headphones)?.isCalling == false)
    model.updateAutomaticBusylights()
    #expect(writes.isEmpty)

    // Lit once, then left alone while the headset catches up.
    model.setLightsBusylightWhileRecording(true)
    model.updateAutomaticBusylights()
    #expect(writes == [true])
    controls.isBusy = true
    model.updateAutomaticBusylights()
    audio.running = []
    model.refreshMute()
    #expect(model.headsetControls(for: headphones)?.isRecording == false)
    model.updateAutomaticBusylights()
    #expect(writes == [true, false])
    controls.isBusy = false

    // A light the wearer turned on stays on after the recording.
    controls.isBusy = true
    audio.running = [2]
    model.updateAutomaticBusylights()
    audio.running = []
    model.updateAutomaticBusylights()
    #expect(writes == [true, false])

    // One the wearer clears during the recording stays off until the next.
    controls.isBusy = false
    audio.running = [2]
    model.updateAutomaticBusylights()
    controls.isBusy = true
    model.updateAutomaticBusylights()
    controls.isBusy = false
    model.updateAutomaticBusylights()
    model.updateAutomaticBusylights()
    #expect(writes == [true, false, true])
    audio.running = []
    model.updateAutomaticBusylights()
    audio.running = [2]
    model.updateAutomaticBusylights()
    #expect(writes == [true, false, true, true])

    // Hiding the Jabra microphone keeps recording and busylight detection working.
    model.hide(microphone)
    audio.running = [2]
    model.refreshMute()
    #expect(model.headsetControls(for: headphones)?.isRecording == true)
    model.updateAutomaticBusylights()
    #expect(writes.last == true)
}

@Test
@MainActor
func endHeadsetCallForwardsOnlyWhileAHeadsetCallIsActive() {
    let audio = FakeAudio()
    let uid = "AppleUSBAudioEngine:Unknown Manufacturer:Jabra Link 380:50C2754454"
    let headphones = output(1, uid + ":1", "Jabra Link 380")
    let microphone = input(2, uid + ":2", "Jabra Link 380")
    audio.catalog = [headphones, microphone]
    var controls = JabraGNP.HeadsetControls(noiseMode: .hearThrough, isInCall: false)
    var ended = 0
    let model = AppModel(
        store: PriorityStore(defaults: isolatedDefaults()),
        audio: audio.operations,
        link: LinkOperations(
            isUsable: { _ in true },
            state: { _ in .up },
            headsetControls: { $0.role == .output ? controls : nil },
            endHeadsetCall: { _ in ended += 1 }
        )
    )
    model.start()

    controls.isHeadsetCall = true
    #expect(model.headsetControls(for: headphones)?.isCalling == true)
    model.endHeadsetCall(for: headphones)
    #expect(ended == 1)

    controls.isHeadsetCall = false
    controls.isRecording = true
    #expect(model.headsetControls(for: headphones)?.isCalling == false)
    #expect(model.headsetControls(for: headphones)?.playsCallAudio == true)
    model.endHeadsetCall(for: headphones)
    #expect(ended == 1)
}

// Jabra Link 380 and the MacBook Pro microphone both expose a settable input
// mute on the main element (macOS 26, probed 2026-09-26), which FakeAudio
// models by default. ZoomAudioDevice has none and rests at zero volume.

@Test
@MainActor
func microphoneMuteHoldsEveryMicrophoneThroughSwitchesAndReconnects() {
    let audio = FakeAudio()
    let headset = input(1, "headset", "Jabra Link 380")
    let builtIn = input(2, "builtin", "MacBook Pro Microphone")
    audio.catalog = [headset, builtIn]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    // A call app set to the MacBook microphone hears silence too.
    model.setMicrophoneMuted(true)
    #expect(audio.muted == ["input:1", "input:2"])

    audio.catalog = [builtIn]
    model.handleDevicesChanged()
    #expect(model.currentInputID == 2)
    #expect(model.isMicrophoneMuted)
    #expect(audio.muted.contains("input:2"))

    // A replug comes back unmuted on real hardware.
    audio.muted.remove("input:1")
    audio.catalog = [headset, builtIn]
    model.handleDevicesChanged()
    #expect(model.currentInputID == 1)
    #expect(audio.muted == ["input:1", "input:2"])

    model.selectManually(builtIn)
    model.handleDefaultChanged(.input)
    #expect(audio.muted == ["input:1", "input:2"])
    #expect(model.isActiveInputMuted)

    model.setMicrophoneMuted(false)
    #expect(audio.muted.isEmpty)
}

@Test
@MainActor
func noMicrophoneStaysMutedWhenTheOneInUseCannotBe() {
    let audio = FakeAudio()
    let scarlett = input(1, "scarlett", "Scarlett Solo")
    let builtIn = input(2, "builtin", "MacBook Pro Microphone")
    audio.catalog = [scarlett, builtIn]
    audio.noMuteProperty = [1]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    model.setMicrophoneMuted(true)

    #expect(!model.isMicrophoneMuted)
    #expect(audio.muted.isEmpty)
}

@Test
@MainActor
func aMicrophoneMutedBeforeTheMuteStaysMutedAfterIt() {
    let audio = FakeAudio()
    let headset = input(1, "headset", "Jabra Link 380")
    let builtIn = input(2, "builtin", "MacBook Pro Microphone")
    audio.catalog = [headset, builtIn]
    audio.muted = ["input:2"]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    model.setMicrophoneMuted(true)
    model.setMicrophoneMuted(false)

    #expect(audio.muted == ["input:2"])
}

@Test
@MainActor
func theMuteLeavesVirtualAndOtherBluetoothMicrophonesAndNamesTheAppUsingOne() {
    let audio = FakeAudio()
    let headset = input(1, "headset", "Jabra Link 380")
    var airPods = input(2, "airpods", "AirPods Pro")
    airPods.transportType = kAudioDeviceTransportTypeBluetooth
    let zoom = AudioDevice(platformID: 3, uid: "zoom", name: "ZoomAudioDevice", role: .input, isVirtual: true)
    audio.catalog = [headset, airPods, zoom]
    var operations = audio.operations
    operations.appRecording = { $0 == 2 ? "Google Chrome" : "zoom.us" }
    let model = AppModel(
        store: PriorityStore(defaults: isolatedDefaults()),
        audio: operations,
        link: LinkOperations(isUsable: { _ in true }, state: { _ in nil }),
        isUserPicking: { false }
    )
    model.start()

    model.setMicrophoneMuted(true)
    #expect(audio.muted == ["input:1"])
    #expect(model.uncoveredRecording == nil)

    // Recording from the virtual input reads the muted headset, so only the
    // AirPods are live.
    audio.running = [2, 3]
    model.refreshMute()
    #expect(model.uncoveredRecording == UncoveredRecording(app: "Google Chrome", microphone: "AirPods Pro"))

    model.setMicrophoneMuted(false)
    #expect(model.uncoveredRecording == nil)
}

@Test
@MainActor
func muteFallsBackToZeroVolumeAndRestoresTheLevel() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "zoom", "ZoomAudioDevice")]
    audio.noMuteProperty = [1]
    audio.inputVolumes = [1: 0.627]
    let defaults = isolatedDefaults()
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    model.setMicrophoneMuted(true)
    #expect(audio.inputVolumes[1] == 0)
    #expect(model.isActiveInputMuted)
    #expect(PriorityStore(defaults: defaults).appliedMicrophoneMutes["zoom"] != nil)

    model.setMicrophoneMuted(false)
    #expect(audio.inputVolumes[1] == 0.627)
    #expect(!model.isActiveInputMuted)
    #expect(PriorityStore(defaults: defaults).appliedMicrophoneMutes.isEmpty)
}

@Test
@MainActor
func aVirtualMicrophoneRestingAtZeroVolumeIsNotShownMuted() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "zoom", "ZoomAudioDevice")]
    audio.noMuteProperty = [1]
    audio.inputVolumes = [1: 0]
    let model = testModel(audio: audio, defaults: isolatedDefaults())

    model.start()

    #expect(!model.isMicrophoneMuted)
    #expect(!model.isActiveInputMuted)
}

@Test
@MainActor
func unmutingElsewhereClearsTheMute() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "mic")]
    let defaults = isolatedDefaults()
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    model.setMicrophoneMuted(true)

    audio.muted.remove("input:1")
    model.refreshMute()

    #expect(!model.isMicrophoneMuted)
    #expect(PriorityStore(defaults: defaults).appliedMicrophoneMutes.isEmpty)
}

@Test
@MainActor
func aHeadsetMuteButtonIsFollowed() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "headset")]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    audio.muted.insert("input:1")
    model.refreshMute()

    #expect(model.isMicrophoneMuted)
}

@Test
@MainActor
func aMicrophoneMutedWhileUnpluggedComesBackUnmuted() {
    let audio = FakeAudio()
    let headset = input(1, "headset")
    let builtIn = input(2, "builtin")
    audio.catalog = [headset, builtIn]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    model.setMicrophoneMuted(true)

    audio.catalog = [builtIn]
    model.handleDevicesChanged()
    model.setMicrophoneMuted(false)
    audio.catalog = [headset, builtIn]
    model.handleDevicesChanged()

    #expect(model.currentInputID == 1)
    #expect(audio.muted.isEmpty)
    #expect(!model.isMicrophoneMuted)
}

@Test
@MainActor
func quittingRestoresAppliedMutes() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "mic")]
    let defaults = isolatedDefaults()
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    model.setMicrophoneMuted(true)

    model.stop()

    #expect(audio.muted.isEmpty)
    #expect(PriorityStore(defaults: defaults).appliedMicrophoneMutes.isEmpty)
}

@Test
@MainActor
func recordingIsReportedForTheCurrentMicrophoneOnly() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "mic"), input(2, "other")]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    audio.running = [2]
    model.refreshMute()
    #expect(!model.isInputRecording)

    audio.running = [1]
    model.refreshMute()
    #expect(model.isInputRecording)
}

@Test
@MainActor
func aConnectedHeadsetTriggersOneSwitchNotice() {
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    let headphones = output(2, "headphones", "AirPods Pro")
    audio.catalog = [speaker]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    var notices: [[AudioDevice]] = []
    model.onAutomaticSwitch = { notices.append($0) }

    audio.catalog = [speaker, headphones]
    model.handleDevicesChanged()
    model.handleDefaultChanged(.output)

    #expect(notices.map { $0.map(\.uid) } == [["headphones"]])
}

@Test
@MainActor
func manualSelectionShowsNoSwitchNotice() {
    let audio = FakeAudio()
    let speaker = output(1, "speaker")
    audio.catalog = [speaker, output(2, "headphones", "AirPods Pro")]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    var notices: [[AudioDevice]] = []
    model.onAutomaticSwitch = { notices.append($0) }

    model.selectManually(speaker)
    model.handleDefaultChanged(.output)

    #expect(notices.isEmpty)
}

@Test
@MainActor
func startupShowsNoSwitchNotice() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "mic"), output(2, "speaker")]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    var notices: [[AudioDevice]] = []
    model.onAutomaticSwitch = { notices.append($0) }

    model.start()

    #expect(notices.isEmpty)
}

@Test
@MainActor
func movingTheMicrophoneLevelWhileMutedUnmutes() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "mic")]
    audio.inputVolumes = [1: 0.627]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    model.setMicrophoneMuted(true)

    model.setMicrophoneLevel(0.4)

    #expect(!model.isMicrophoneMuted)
    #expect(audio.muted.isEmpty)
    #expect(audio.inputVolumes[1] == 0.4)
    #expect(model.microphoneLevel == 0.4)
}

@Test
@MainActor
func aZeroVolumeMuteShowsTheLevelItWillRestore() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "zoom", "ZoomAudioDevice")]
    audio.noMuteProperty = [1]
    audio.inputVolumes = [1: 0.627]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    model.setMicrophoneMuted(true)

    #expect(audio.inputVolumes[1] == 0)
    #expect(model.microphoneLevel == 0.627)
}

@Test
@MainActor
func outputMuteTogglesAndRaisingTheVolumeUnmutes() {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    audio.defaults = [.output: 1]
    audio.volume = 0.43
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    #expect(model.isOutputMutable)

    model.setOutputMuted(true)
    #expect(model.isActiveOutputMuted)

    model.setVolume(0.5)
    #expect(!model.isActiveOutputMuted)
    #expect(audio.muted.isEmpty)
}

@Test
@MainActor
func aMicrophoneWithNeitherMuteNorLevelCannotBeMuted() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "scarlett", "Scarlett Solo USB")]
    audio.defaults = [.input: 1]
    audio.noMuteProperty = [1]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    #expect(!model.isMicrophoneLevelControllable)
    #expect(!model.isMicrophoneMutable)
}

@Test
@MainActor
func anOutputWithNeitherVolumeNorMuteCannotBeControlled() {
    let audio = FakeAudio()
    audio.catalog = [output(1, "scarlett", "Scarlett Solo USB")]
    audio.defaults = [.output: 1]
    audio.noMuteProperty = [1]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    #expect(!model.isVolumeControllable)
    #expect(!model.isOutputMutable)
}

@Test
@MainActor
func urlCommandsMuteOnlyAMicrophoneThatCanBeMuted() {
    let audio = FakeAudio()
    audio.catalog = [input(1, "headset", "USB Headset")]
    audio.defaults = [.input: 1]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    model.perform(.toggleMicMute)
    #expect(model.isMicrophoneMuted)
    #expect(audio.muted == ["input:1"])
    model.perform(.muteMic)
    #expect(model.isMicrophoneMuted)
    model.perform(.toggleMicMute)
    #expect(!model.isMicrophoneMuted)
    #expect(audio.muted.isEmpty)
    model.perform(.unmuteMic)
    #expect(!model.isMicrophoneMuted)

    audio.noMuteProperty = [1]
    model.refreshVolume()
    model.perform(.muteMic)
    #expect(!model.isMicrophoneMuted)
    model.perform(.toggleMicMute)
    #expect(!model.isMicrophoneMuted)
}

@Test
@MainActor
func urlCommandsTurnAutomaticSwitchingOffAndBackOntoTheTopDevice() {
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let headphones = output(2, "headphones", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    #expect(model.currentOutputID == headphones.platformID)

    model.perform(.disableAutomatic)
    #expect(model.isManualMode)
    model.selectManually(speaker)
    model.perform(.toggleAutomatic)
    #expect(!model.isManualMode)
    #expect(model.currentOutputID == headphones.platformID)

    model.perform(.toggleAutomatic)
    #expect(model.isManualMode)
    model.selectManually(speaker)
    model.perform(.enableAutomatic)
    #expect(!model.isManualMode)
    #expect(model.currentOutputID == headphones.platformID)
}

@Test
@MainActor
func aShortcutPicksAConnectedDeviceAndRefusesOneThatIsNot() throws {
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let headphones = output(2, "headphones", "AirPods Pro")
    let mic = input(3, "mic", "MacBook Air Microphone")
    let headset = input(4, "headset", "USB Headset")
    let audio = FakeAudio()
    audio.catalog = [speaker, headphones, mic, headset]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.catalog = [speaker, mic, headset]
    model.refreshDevices()
    audio.selections.removeAll()

    #expect(throws: ShortcutError.self) {
        try model.selectManually(uid: "headphones", role: .output)
    }
    #expect(throws: ShortcutError.self) {
        try model.selectManually(uid: "nothing", role: .input)
    }
    #expect(!model.isManualMode)
    #expect(audio.selections.isEmpty)

    try model.selectManually(uid: "headset", role: .input)
    #expect(model.keptPicks[.input] == headset.uid)
    #expect(model.currentInputID == headset.platformID)
}

@Test
@MainActor
func recentSwitchesSayWhyNewestFirstAndKeepTwenty() {
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let headphones = output(2, "headphones", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()

    audio.catalog = [speaker, headphones]
    model.handleDevicesChanged()
    #expect(model.recentSwitches.first?.device == "AirPods Pro")
    #expect(model.recentSwitches.first?.reason == "automatic")

    model.selectManually(speaker)
    #expect(model.recentSwitches.first?.device == "MacBook Air Speakers")
    #expect(model.recentSwitches.first?.reason == "picked")

    for _ in 0..<12 {
        model.selectManually(headphones)
        model.selectManually(speaker)
    }
    #expect(model.recentSwitches.count == 20)
}

@Test
@MainActor
func diagnosticsCarryTheSettingsAndTheRecentSwitches() {
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let headphones = output(2, "headphones", "AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker, headphones]
    let model = testModel(audio: audio, defaults: defaults)
    #expect(model.diagnostics.hasSuffix("recent switches:\nnone"))
    model.start()

    model.selectManually(speaker)

    #expect(model.diagnostics.contains("settings: automatic true"))
    #expect(model.diagnostics.contains("Output: MacBook Air Speakers, picked"))
}

@Test
@MainActor
func diagnosticsTagTheOwnerAndTheBluetoothAddress() {
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Air Speakers")
    let headphones = output(2, "AA-11-22-33-44-01:output", "Alex’s AirPods Pro")
    let audio = FakeAudio()
    audio.catalog = [speaker]
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.catalog = [speaker, headphones]
    model.handleDevicesChanged()

    let diagnostics = model.diagnostics
    #expect(diagnostics.contains("\"owner1’s AirPods Pro\" [bt1:output]"))
    #expect(diagnostics.contains("Output: owner1’s AirPods Pro, automatic"))
    #expect(!diagnostics.contains("Alex"))
    #expect(!diagnostics.contains("AA-11"))
}

@Test
@MainActor
func hiddenSecondaryMicrophonesStayCoveredRegardlessOfPanelVisibility() {
    let audio = FakeAudio()
    let primary = input(1, "main")
    let secondary = input(2, "usb")
    audio.catalog = [primary, secondary]
    audio.defaults[.input] = primary.platformID
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.hide(secondary)
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    model.setMicrophoneMuted(true)
    #expect(model.inputDevices.map(\.uid) == ["main"])
    #expect(audio.muted == ["input:1", "input:2"])

    model.setMicrophoneMuted(false)
    #expect(audio.muted.isEmpty)

    audio.noMuteProperty = [2]
    audio.running = [2]
    model.setMicrophoneMuted(true)
    #expect(model.uncoveredRecording?.microphone == secondary.name)
}

private func airPlayOutput(
    _ id: UInt32,
    _ uid: String,
    _ name: String = "Living Room"
) -> AudioDevice {
    AudioDevice(
        platformID: id,
        uid: uid,
        name: name,
        role: .output,
        transportType: kAudioDeviceTransportTypeAirPlay
    )
}

@Test
@MainActor
func airPlaySelectedInAnAppStaysWithAutomaticOff() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    store.isManualMode = true
    let speaker = output(1, "speaker", "MacBook Pro Speakers")
    let airPods = output(2, "airpods", "AirPods Pro")
    let express = airPlayOutput(3, "airplay-1", "AirPort Express")
    let bedroom = airPlayOutput(4, "airplay-2", "Bedroom Express")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods, bedroom]
    audio.defaults[.output] = speaker.platformID
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { false })
    var clock: TimeInterval = 100
    model.uptime = { clock }
    model.start()

    // AirPlay.driver adds its APHALAudioDevice dynamically; even when the
    // network handshake finishes past the 2 s topology window and from an app
    // rather than Control Center, manual mode leaves the route on AirPlay.
    audio.catalog.append(express)
    model.handleDevicesChanged()
    clock += 3
    audio.defaults[.output] = express.platformID
    model.handleDefaultChanged(.output)

    #expect(model.isManualMode)
    #expect(model.currentOutputID == express.platformID)
    #expect(audio.selections.isEmpty)

    // Moving to an already-listed AirPlay output stays too.
    audio.defaults[.output] = bedroom.platformID
    model.handleDefaultChanged(.output)
    #expect(model.currentOutputID == bedroom.platformID)
    #expect(audio.selections.isEmpty)

    // AirPods taking the output away from AirPlay are still switched back.
    audio.defaults[.output] = airPods.platformID
    model.handleDefaultChanged(.output)
    #expect(model.currentOutputID == bedroom.platformID)
    #expect(audio.selections.map(\.1) == [bedroom.platformID])
}

@Test
@MainActor
func airPlaySelectedInAnAppIsKeptLikeAPickWithAutomaticOn() {
    // Arrival with the default already on AirPlay, including a HomePod whose
    // name contains "pods".
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Pro Speakers")
    let airPods = output(2, "airpods", "AirPods Pro")
    let homePod = airPlayOutput(3, "homepod", "HomePod mini")
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods]
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { false })
    var clock: TimeInterval = 100
    model.uptime = { clock }
    model.start()
    audio.selections.removeAll()
    var notices: [[AudioDevice]] = []
    model.onAutomaticSwitch = { notices.append($0) }

    audio.catalog.append(homePod)
    audio.defaults[.output] = homePod.platformID
    model.handleDevicesChanged()
    model.handleDefaultChanged(.output)

    #expect(!model.isManualMode)
    #expect(model.currentOutputID == homePod.platformID)
    #expect(model.keptPicks[.output] == homePod.uid)
    #expect(audio.selections.isEmpty)
    #expect(notices.isEmpty)
    #expect(model.recentSwitches.first?.device == "HomePod mini")
    #expect(model.recentSwitches.first?.reason == "by macOS, Control Center or another app")

    // Ending AirPlay returns to the ranked headphones and leaves no dead
    // disconnected AirPlay row behind.
    audio.catalog.removeAll { $0.uid == homePod.uid }
    model.showAll = true
    model.handleDevicesChanged()
    #expect(model.currentOutputID == airPods.platformID)
    #expect(!model.speakerDevices.contains { $0.uid == homePod.uid })
    model.showAll = false

    // Device-list callback first, followed by the default change inside the
    // 2 s topology window, inside the 5 s handover window, or later: each
    // keeps AirPlay until a newly connected device outranks it.
    for delay in [0.2, 3.5, 8.0] {
        let express = airPlayOutput(4, "express-\(delay)", "AirPort Express")
        audio.selections.removeAll()
        notices.removeAll()
        audio.catalog.append(express)
        model.handleDevicesChanged()
        #expect(model.currentOutputID == airPods.platformID)

        clock += delay
        audio.defaults[.output] = express.platformID
        model.handleDefaultChanged(.output)
        #expect(model.currentOutputID == express.platformID)
        #expect(model.keptPicks[.output] == express.uid)
        #expect(audio.selections.isEmpty)
        #expect(notices.isEmpty)

        audio.catalog.removeAll { $0.uid == express.uid }
        model.handleDevicesChanged()
        #expect(model.currentOutputID == airPods.platformID)
    }

    let express = airPlayOutput(5, "express", "AirPort Express")
    audio.catalog.append(express)
    audio.defaults[.output] = express.platformID
    // Default-change callback arriving ahead of the device-list callback.
    model.handleDefaultChanged(.output)
    model.handleDevicesChanged()
    #expect(model.currentOutputID == express.platformID)

    let headset = output(6, "usb-headset", "USB Headphones")
    PriorityStore(defaults: defaults).savePriorities([headset, airPods], category: .headphone)
    audio.catalog.append(headset)
    model.handleDevicesChanged()
    #expect(model.currentOutputID == headset.platformID)
}

@Test
@MainActor
func startupKeepsAnActiveAirPlayOutputAndNeverAutoSelectsAnIdleOne() {
    let defaults = isolatedDefaults()
    let store = PriorityStore(defaults: defaults)
    let speaker = output(1, "speaker", "Mac mini Speakers")
    let airPods = output(2, "airpods", "AirPods Pro")
    let activeAirPlay = airPlayOutput(3, "8A40E1D2-1-Audio", "AirPlay")
    let deskMic = input(4, "desk-mic", "Desk Mic")
    let usbMic = input(5, "usb-mic", "USB Mic")
    store.setNeverUse(speaker, true)
    store.savePriorities([deskMic, usbMic], role: .input)

    // Launching or relaunching after an update while AirPlay already plays
    // keeps AirPlay rather than switching to the connected headphones.
    let audio = FakeAudio()
    audio.catalog = [speaker, airPods, activeAirPlay, deskMic, usbMic]
    audio.defaults = [.output: activeAirPlay.platformID, .input: deskMic.platformID]
    let started = testModel(audio: audio, defaults: defaults)
    started.start()

    #expect(started.currentOutputID == activeAirPlay.platformID)
    #expect(started.keptPicks[.output] == activeAirPlay.uid)
    #expect(audio.selections.isEmpty)

    // With no ranked speaker eligible, an AirPlay conduit appearing before the
    // default moves is neither auto-selected prematurely nor treated as a new
    // top output that ends a kept microphone pick.
    audio.catalog = [speaker, deskMic, usbMic]
    audio.defaults = [.output: speaker.platformID, .input: deskMic.platformID]
    let idle = testModel(audio: audio, defaults: defaults)
    idle.start()
    idle.selectManually(usbMic)
    audio.selections.removeAll()

    let pendingAirPlay = airPlayOutput(6, "8A40E1D2-2-Audio", "AirPlay")
    audio.catalog.append(pendingAirPlay)
    idle.handleDevicesChanged()

    #expect(idle.currentOutputID == speaker.platformID)
    #expect(idle.keptPicks[.input] == usbMic.uid)
    #expect(audio.selections.isEmpty)
}

@Test
@MainActor
func airPlayScreenFollowsPriorityListWhileAllowingExplicitPicks() {
    // Reproduces #113 on macOS 26.7.3: "TV" [<MAC>-30876358198375-screen]
    // arrives with transport 'airp' and the default output already on it while
    // Bluetooth headphones are connected.
    let defaults = isolatedDefaults()
    let speaker = output(1, "BuiltInSpeakerDevice", "MacBook Air Speakers")
    var headphones = output(2, "CC-DD-EE-FF-00-11:output", "Bose the 3rd")
    headphones.declaredCategory = .headphone
    let tvSession1 = AudioDevice(
        platformID: 3,
        uid: "AA:BB:CC:DD:EE:FF-30876358198375-screen",
        name: "TV",
        role: .output,
        declaredCategory: .speaker,
        transportType: kAudioDeviceTransportTypeAirPlay
    )
    var isPicking = false
    var clock: TimeInterval = 100
    let audio = FakeAudio()
    audio.catalog = [speaker, headphones]
    audio.defaults[.output] = headphones.platformID
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { isPicking })
    model.uptime = { clock }
    model.start()
    audio.selections.removeAll()

    // Device-list callback first, then default-change callback (#113's log order).
    audio.catalog.append(tvSession1)
    audio.defaults[.output] = tvSession1.platformID
    model.handleDevicesChanged()
    model.handleDefaultChanged(.output)

    #expect(model.currentOutputID == headphones.platformID)
    #expect(model.keptPicks[.output] == nil)
    #expect(model.speakerDevices == [speaker, tvSession1])
    #expect(model.dropDevice(tvSession1.id, into: .speaker, at: 0))
    #expect(model.speakerDevices == [tvSession1, speaker])
    #expect(model.dropDevice(speaker.id, into: .speaker, at: 0))
    #expect(model.speakerDevices == [speaker, tvSession1])

    audio.catalog.removeAll { $0.uid == tvSession1.uid }
    model.handleDevicesChanged()

    // Reverse callback order on a second session with a new session number:
    // merges into the ranked row rather than accumulating a duplicate.
    let tvSession2 = AudioDevice(
        platformID: 4,
        uid: "AA:BB:CC:DD:EE:FF-30876399999999-screen",
        name: "TV",
        role: .output,
        declaredCategory: .speaker,
        transportType: kAudioDeviceTransportTypeAirPlay
    )
    clock += 10
    audio.catalog.append(tvSession2)
    audio.defaults[.output] = tvSession2.platformID
    model.handleDefaultChanged(.output)
    model.handleDevicesChanged()

    #expect(model.currentOutputID == headphones.platformID)
    #expect(model.keptPicks[.output] == nil)
    model.showAll = true
    model.handleDevicesChanged()
    #expect(model.speakerDevices == [speaker, tvSession2])
    model.showAll = false
    model.handleDevicesChanged()

    // With headphones gone, the higher-ranked MacBook speaker wins over the TV.
    audio.catalog.removeAll { $0.uid == headphones.uid }
    model.handleDevicesChanged()
    #expect(model.currentOutputID == speaker.platformID)

    // Clicking the TV in the panel or picking it in Control Center still holds it.
    model.activate(tvSession2)
    #expect(model.currentOutputID == tvSession2.platformID)
    #expect(model.keptPicks[.output] == tvSession2.uid)

    model.activate(speaker)
    #expect(model.keptPicks[.output] == nil)

    clock += 10
    isPicking = true
    audio.defaults[.output] = tvSession2.platformID
    model.handleDefaultChanged(.output)
    #expect(model.currentOutputID == tvSession2.platformID)
    #expect(model.keptPicks[.output] == tvSession2.uid)
}

@Test
@MainActor
func firstMultiOutputPickInControlCenterStaysWhileBackgroundVirtualInstallDoesNot() {
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Pro Speakers")
    let stacked = AudioDevice(
        platformID: 2,
        uid: "~:AMS2_StackedOutput:0",
        name: "Multi-Output Device",
        role: .output,
        isVirtual: true,
        transportType: kAudioDeviceTransportTypeAggregate
    )
    let backgroundVirtual = AudioDevice(
        platformID: 3,
        uid: "app.virtual.speaker",
        name: "Virtual Speaker",
        role: .output,
        isVirtual: true,
        transportType: kAudioDeviceTransportTypeVirtual
    )
    let audio = FakeAudio()
    audio.catalog = [speaker]
    var isPicking = false
    let model = testModel(audio: audio, defaults: defaults, isUserPicking: { isPicking })
    model.start()

    // An app installing a virtual output with Control Center closed returns
    // to the ranked speaker.
    audio.catalog.append(backgroundVirtual)
    audio.defaults[.output] = backgroundVirtual.platformID
    model.handleDevicesChanged()
    model.handleDefaultChanged(.output)
    #expect(model.currentOutputID == speaker.platformID)

    // Ticking multiple outputs in Control Center creates ~:AMS2_StackedOutput:0
    // on the fly while Control Center is open, and keeps it.
    isPicking = true
    audio.catalog.append(stacked)
    audio.defaults[.output] = stacked.platformID
    model.handleDevicesChanged()
    model.handleDefaultChanged(.output)
    #expect(model.currentOutputID == stacked.platformID)
    #expect(model.keptPicks[.output] == stacked.uid)
}

@Test
@MainActor
func displayWithoutHardwareVolumeUsesSoftwareSliderAndClearsTapWhenSwitchingAway() {
    let defaults = isolatedDefaults()
    let hdmi = AudioDevice(
        platformID: 1,
        uid: "hdmi-display",
        name: "Dell U2518D",
        role: .output,
        transportType: kAudioDeviceTransportTypeHDMI
    )
    let headphones = AudioDevice(
        platformID: 2,
        uid: "headphones",
        name: "Studio Headphones",
        role: .output,
        declaredCategory: .headphone
    )
    let audio = FakeAudio()
    audio.catalog = [hdmi]
    audio.defaults[.output] = hdmi.platformID
    audio.volume = nil
    audio.noMuteProperty = [hdmi.platformID]

    var applied: [(TapPlan, String)] = []
    let taps = TapOperations(
        isSupported: true,
        discoverPlayingApps: { ([], 99) },
        apply: { applied.append(($0, $1)) },
        stopAll: {}
    )
    let model = testModel(audio: audio, defaults: defaults, taps: taps)
    model.hideNewDisplayOutputs = false
    model.start()

    #expect(model.usesSoftwareOutputVolume)
    #expect(model.isVolumeControllable)
    #expect(model.isOutputMutable)
    #expect(model.volume == 1)
    #expect(applied.last?.0.isEmpty == true)

    model.setVolume(0.45)
    #expect(model.volume == 0.45)
    #expect(applied.last?.0.globalGain == 0.45)
    #expect(applied.last?.0.globalExcludedProcessObjectIDs == [99])
    #expect(applied.last?.1 == hdmi.uid)

    model.setOutputMuted(true)
    #expect(model.isActiveOutputMuted)
    #expect(applied.last?.0.globalGain == 0)

    model.setVolume(0.6)
    #expect(!model.isActiveOutputMuted)
    #expect(applied.last?.0.globalGain == 0.6)

    // Connecting headphones with hardware volume tears down the display tap.
    audio.catalog.append(headphones)
    audio.volume = 0.8
    model.handleDevicesChanged()
    #expect(model.currentOutputID == headphones.platformID)
    #expect(!model.usesSoftwareOutputVolume)
    #expect(model.volume == 0.8)
    #expect(applied.last?.0.isEmpty == true)
}

@Test
@MainActor
func transientAirPlayWithoutHardwareVolumeDoesNotUseSoftwareTap() {
    let defaults = isolatedDefaults()
    let airplay = AudioDevice(
        platformID: 1,
        uid: "ABCD-1-Audio",
        name: "AirPlay",
        role: .output,
        transportType: kAudioDeviceTransportTypeAirPlay
    )
    let audio = FakeAudio()
    audio.catalog = [airplay]
    audio.defaults[.output] = airplay.platformID
    audio.volume = nil
    audio.noMuteProperty = [airplay.platformID]

    var applied: [TapPlan] = []
    let taps = TapOperations(
        isSupported: true,
        discoverPlayingApps: { ([], 99) },
        apply: { plan, _ in applied.append(plan) },
        stopAll: {}
    )
    let model = testModel(audio: audio, defaults: defaults, taps: taps)
    model.start()

    #expect(!model.usesSoftwareOutputVolume)
    #expect(!model.isVolumeControllable)
    #expect(applied.last?.isEmpty == true)
}

@Test
@MainActor
func perAppVolumeTapsOnlyLoweredAppAndReattachesWhenPlaybackResumes() {
    let defaults = isolatedDefaults()
    let speaker = output(1, "speaker", "MacBook Pro Speakers")
    let audio = FakeAudio()
    audio.catalog = [speaker]
    audio.defaults[.output] = speaker.platformID
    audio.volume = 0.7

    let spotify = PlayingApp(id: "com.spotify.client", name: "Spotify", processObjectIDs: [501, 502])
    let music = PlayingApp(id: "com.apple.Music", name: "Music", processObjectIDs: [503])
    var liveApps = [spotify, music]
    var applied: [TapPlan] = []
    let taps = TapOperations(
        isSupported: true,
        discoverPlayingApps: { (liveApps, 99) },
        apply: { plan, _ in applied.append(plan) },
        stopAll: {}
    )

    let model = testModel(audio: audio, defaults: defaults, taps: taps)
    model.start()

    // Sorted alphabetically and zero taps while everything is at 100%.
    #expect(model.playingApps.map(\.name) == ["Music", "Spotify"])
    #expect(applied.last?.isEmpty == true)

    // Lowering Spotify taps only Spotify; Music remains untouched.
    model.setAppVolume(0.35, for: spotify.id)
    #expect(applied.last?.appTaps == [
        AppTapTarget(appID: spotify.id, processObjectIDs: [501, 502], gain: 0.35),
    ])

    // Muting Spotify sets gain to 0; moving slider above 0 unmutes automatically.
    model.setAppMuted(true, for: spotify.id)
    #expect(model.appAudioLevel(for: spotify.id).isMuted)
    #expect(applied.last?.appTaps.first?.gain == 0)

    model.setAppVolume(0.5, for: spotify.id)
    #expect(!model.appAudioLevel(for: spotify.id).isMuted)
    #expect(applied.last?.appTaps.first?.gain == 0.5)

    // When Spotify stops playing, its tap tears down; when it returns, its saved
    // 50% level reattaches automatically.
    liveApps = [music]
    model.handleProcessesChanged()
    #expect(applied.last?.isEmpty == true)

    liveApps = [music, spotify]
    model.handleProcessesChanged()
    #expect(applied.last?.appTaps == [
        AppTapTarget(appID: spotify.id, processObjectIDs: [501, 502], gain: 0.5),
    ])

    // Returning Spotify to 100% tears down the tap again.
    model.setAppVolume(1, for: spotify.id)
    #expect(applied.last?.isEmpty == true)
}

@Test
@MainActor
func callDuckingLowersOtherAppsWhileRecordingAndRestoresWhenStopped() {
    let defaults = isolatedDefaults()
    let mic = input(1, "mic", "MacBook Pro Microphone")
    let speaker = output(2, "speaker", "MacBook Pro Speakers")
    let audio = FakeAudio()
    audio.catalog = [mic, speaker]
    audio.defaults = [.input: mic.platformID, .output: speaker.platformID]
    audio.volume = 0.7

    let zoom = PlayingApp(id: "us.zoom.xos", name: "Zoom", processObjectIDs: [601], isRecordingInput: true)
    let spotify = PlayingApp(id: "com.spotify.client", name: "Spotify", processObjectIDs: [602], isRecordingInput: false)
    var applied: [TapPlan] = []
    let taps = TapOperations(
        isSupported: true,
        discoverPlayingApps: { ([zoom, spotify], 99) },
        apply: { plan, _ in applied.append(plan) },
        stopAll: {}
    )

    let model = testModel(audio: audio, defaults: defaults, taps: taps)
    model.duckingReleaseDelay = .zero
    model.start()
    model.setCallDucking(CallDuckingConfig(isEnabled: true, level: 0.2, scope: .allOtherApps))
    #expect(applied.last?.isEmpty == true)

    // Recording starts: Zoom (recording) stays untouched, Spotify ducks to 20%.
    audio.running.insert(mic.platformID)
    model.refreshMute()
    #expect(model.isDuckingActive)
    #expect(applied.last?.appTaps == [
        AppTapTarget(appID: spotify.id, processObjectIDs: [602], gain: 0.2),
    ])

    // Recording stops: ducking releases and Spotify returns to untouched (0 taps).
    audio.running.remove(mic.platformID)
    model.refreshMute()
    #expect(!model.isDuckingActive)
    #expect(applied.last?.isEmpty == true)
}

@Test
@MainActor
func callDuckingChosenAppsModeOnlyLowersSelectedApps() {
    let defaults = isolatedDefaults()
    let mic = input(1, "mic", "MacBook Pro Microphone")
    let speaker = output(2, "speaker", "MacBook Pro Speakers")
    let audio = FakeAudio()
    audio.catalog = [mic, speaker]
    audio.defaults = [.input: mic.platformID, .output: speaker.platformID]
    audio.volume = 0.7

    let music = PlayingApp(id: "com.apple.Music", name: "Music", processObjectIDs: [701])
    let safari = PlayingApp(id: "com.apple.Safari", name: "Safari", processObjectIDs: [702])
    var applied: [TapPlan] = []
    let taps = TapOperations(
        isSupported: true,
        discoverPlayingApps: { ([music, safari], 99) },
        apply: { plan, _ in applied.append(plan) },
        stopAll: {}
    )

    let model = testModel(audio: audio, defaults: defaults, taps: taps)
    model.duckingReleaseDelay = .zero
    model.start()
    model.setCallDucking(CallDuckingConfig(
        isEnabled: true,
        level: 0.25,
        scope: .chosenApps,
        chosenAppIDs: [music.id]
    ))

    audio.running.insert(mic.platformID)
    model.refreshMute()
    #expect(applied.last?.appTaps == [
        AppTapTarget(appID: music.id, processObjectIDs: [701], gain: 0.25),
    ])

    // Removing Music from chosen apps clears the ducking tap immediately.
    model.toggleDuckingApp(music.id)
    #expect(applied.last?.isEmpty == true)
}

@Test
@MainActor
func helperProcessPathResolvesToOutermostAppBundle() {
    guard #available(macOS 14.2, *) else { return }
    let helper = URL(
        fileURLWithPath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/159.0/Helpers/Google Chrome Helper.app"
    )
    let resolved = ProcessTapEngine.outermostAppBundleURL(for: helper)
    #expect(resolved?.path == "/Applications/Google Chrome.app")
}

@Test
@MainActor
func webKitXPCNameResolvesToLongestMatchingHostApp() {
    guard #available(macOS 14.2, *) else { return }
    let candidates = [
        ("com.apple.Safari", "Safari"),
        ("com.apple.SafariTechnologyPreview", "Safari Technology Preview"),
        ("com.google.drivefs", "Google Drive"),
        ("com.example.Saf", "Saf"),
    ]
    let safari = ProcessTapEngine.matchHostApp(
        xpcName: "Safari Graphics and Media",
        candidates: candidates
    )
    #expect(safari?.bundleIdentifier == "com.apple.Safari")

    let stp = ProcessTapEngine.matchHostApp(
        xpcName: "Safari Technology Preview Graphics and Media",
        candidates: candidates
    )
    #expect(stp?.bundleIdentifier == "com.apple.SafariTechnologyPreview")

    // Observed live on macOS 27.2 for com.apple.WebKit.GPU.
    let drive = ProcessTapEngine.matchHostApp(
        xpcName: "Google Drive Graphics and Media",
        candidates: candidates
    )
    #expect(drive?.bundleIdentifier == "com.google.drivefs")
}
