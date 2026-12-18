import Foundation
import Testing
@testable import AudioPriorityCore

private func fixtureValues(_ fixture: String) throws -> [String: Any] {
    let url = try #require(Bundle.module.url(
        forResource: fixture,
        withExtension: "plist",
        subdirectory: "Fixtures"
    ))
    let data = try Data(contentsOf: url)
    return try #require(
        PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any]
    )
}

private func withDefaults(
    fixture: String? = nil,
    _ body: (UserDefaults) throws -> Void
) throws {
    let suite = "AudioPriorityCoreTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    if let fixture {
        for (key, value) in try fixtureValues(fixture) {
            defaults.set(value, forKey: key)
        }
    }
    try body(defaults)
}

private func device(
    _ uid: String,
    role: DeviceRole = .output,
    connected: Bool = true,
    name: String? = nil,
    id: UInt32 = 1
) -> AudioDevice {
    AudioDevice(
        platformID: id,
        uid: uid,
        name: name ?? uid,
        role: role,
        isConnected: connected
    )
}

@Test
func v2FixtureLoadsWithoutChangingMeaning() throws {
    try withDefaults(fixture: "v2.0.0-defaults") { defaults in
        let before = defaults.dictionaryRepresentation()
        let store = PriorityStore(defaults: defaults)

        #expect(store.isManualMode)
        #expect(store.knownDevices.count == 3)
        #expect(store.knownDevices[0] == StoredDevice(
            uid: "shared-device",
            name: "Synthetic USB Headset",
            isInput: true,
            lastSeen: Date(timeIntervalSinceReferenceDate: 123_456)
        ))
        #expect(store.category(for: device(
            "shared-device",
            name: "Synthetic USB Headset"
        )) == .headphone)
        #expect(store.isHidden(device("mic-hidden", role: .input)))
        #expect(store.isHidden(device("speaker-hidden"), in: .speaker))
        #expect(store.isNeverUse(device("mic-never", role: .input)))
        #expect(store.isNeverUse(device("speaker-never")))

        let originalData = try #require(defaults.data(forKey: "knownDevices"))
        let roundTripData = try JSONEncoder().encode(store.knownDevices)
        let originalShape = try JSONSerialization.jsonObject(with: originalData)
        let roundTripShape = try JSONSerialization.jsonObject(with: roundTripData)
        #expect(NSDictionary(dictionary: ["value": originalShape]).isEqual(
            to: ["value": roundTripShape]
        ))

        let after = defaults.dictionaryRepresentation()
        #expect(NSDictionary(dictionary: before).isEqual(to: after))
    }
}

@Test
func publicV1SettingsMigrateOnceWithoutOverwritingV2Values() throws {
    try withDefaults { defaults in
        defaults.set(["current-speaker"], forKey: "speakerPriorities")
        let legacy = try fixtureValues("v1.2.1-defaults")
        let store = PriorityStore(
            defaults: defaults,
            legacyDomain: legacy
        )

        #expect(store.isManualMode)
        #expect(defaults.stringArray(forKey: "inputPriorities") == ["v1-mic"])
        #expect(defaults.stringArray(forKey: "speakerPriorities")
            == ["current-speaker"])
        #expect(defaults.stringArray(forKey: "headphonePriorities")
            == ["v1-headset"])
        #expect(store.category(for: device(
            "v1-headset",
            name: "Synthetic V1 Headset"
        )) == .headphone)
        #expect(store.isHidden(device("v1-mic-hidden", role: .input)))
        #expect(store.isHidden(device("v1-speaker-hidden"), in: .speaker))
        #expect(store.isHidden(device("v1-hidden"), in: .headphone))
        #expect(store.knownDevices == [StoredDevice(
            uid: "v1-headset",
            name: "Synthetic V1 Headset",
            isInput: false,
            lastSeen: Date(timeIntervalSinceReferenceDate: 123_456)
        )])
        #expect(store.isNeverUse(device("v1-never", role: .input)))
        #expect(store.isNeverUse(device("v1-never")))
        #expect(defaults.bool(forKey: "legacyBundleMigration_v1"))

        let once = defaults.dictionaryRepresentation()
        _ = PriorityStore(
            defaults: defaults,
            legacyDomain: ["inputPriorities": ["replacement"]]
        )
        #expect(NSDictionary(dictionary: once).isEqual(
            to: defaults.dictionaryRepresentation()
        ))
    }
}

@Test
func v1NeverUseImportsAfterV2RoleMigrationAlreadyRan() throws {
    try withDefaults(fixture: "v2.0.0-defaults") { defaults in
        let store = PriorityStore(
            defaults: defaults,
            legacyDomain: ["neverUseDevices": ["v1-never"]]
        )

        #expect(store.isNeverUse(device("mic-never", role: .input)))
        #expect(store.isNeverUse(device("speaker-never")))
        #expect(store.isNeverUse(device("v1-never", role: .input)))
        #expect(store.isNeverUse(device("v1-never")))
        #expect(defaults.object(forKey: "neverUseDevices") == nil)
    }
}

@Test
func legacyNeverUseMigratesOnceAndPreservesRoleEntries() throws {
    try withDefaults(fixture: "legacy-defaults") { defaults in
        let store = PriorityStore(defaults: defaults)
        #expect(store.isNeverUse(device("shared-device", role: .input)))
        #expect(store.isNeverUse(device("shared-device")))
        #expect(defaults.stringArray(forKey: "neverUseInputs")
            == ["input-existing", "shared-device", "legacy-only"])
        #expect(defaults.stringArray(forKey: "neverUseOutputs")
            == ["output-existing", "shared-device", "legacy-only"])
        #expect(defaults.object(forKey: "neverUseDevices") == nil)
        #expect(defaults.bool(forKey: "roleSpecificNeverUseMigration_v1"))

        let once = defaults.dictionaryRepresentation()
        _ = store.isNeverUse(device("shared-device"))
        let twice = defaults.dictionaryRepresentation()
        #expect(NSDictionary(dictionary: once).isEqual(to: twice))
    }
}

@Test(arguments: [
    (
        ["C", "B", "A"],
        ["A", "hidden-1", "B", "hidden-2", "C"],
        ["C", "hidden-1", "B", "hidden-2", "A"]
    ),
    (
        ["B", "A", "new"],
        ["A", "disconnected", "B"],
        ["B", "disconnected", "A", "new"]
    ),
    (
        ["B", "B", "A"],
        ["A", "missing", "A", "B"],
        ["B", "missing", "A"]
    ),
])
func visibleOrderMergesWithoutDroppingStoredDevices(
    visible: [String],
    stored: [String],
    expected: [String]
) {
    #expect(PriorityStore.mergeVisibleOrder(visible, into: stored) == expected)
}

@Test
func unrankedDevicesKeepDiscoveryOrder() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let devices = [
            device("C", id: 3),
            device("A", id: 1),
            device("B", id: 2),
        ]
        #expect(store.sorted(devices, category: .speaker).map(\.uid)
            == ["C", "A", "B"])
    }
}

@Test
func fullDuplexDeviceKeepsBothRoles() throws {
    try withDefaults { defaults in
        let fixedNow = Date(timeIntervalSinceReferenceDate: 999)
        let store = PriorityStore(defaults: defaults, now: { fixedNow })
        store.remember([
            device("shared", role: .input, name: "USB Headset"),
            device("shared", name: "USB Headset"),
        ])

        #expect(store.knownDevices.count == 2)
        #expect(store.storedDevice(uid: "shared", role: .input)?.isInput == true)
        #expect(store.storedDevice(uid: "shared", role: .output)?.isInput == false)
    }
}

@Test
func usbAudioEngineRolesShareAPairingKey() {
    let base = "AppleUSBAudioEngine:Unknown Manufacturer:Jabra Link 380:50C275445423"
    #expect(device("\(base):1").pairingKey == base)
    #expect(device("\(base):2", role: .input).pairingKey == base)
    let numericSerial = "AppleUSBAudioEngine:Manufacturer:Device:2110000"
    #expect(device(numericSerial).pairingKey == numericSerial)
    #expect(device("\(base):1,2").pairingKey == "\(base):1,2")
    #expect(device("other-device:1").pairingKey == "other-device:1")
}

@Test
func headsetHalvesAreTheSameDeviceButBuiltInMicAndSpeakersAreNot() {
    let jabra = "AppleUSBAudioEngine:Unknown Manufacturer:Jabra Link 380:50C275445423"
    #expect(device("\(jabra):2", role: .input).isSameDevice(as: device("\(jabra):1")))
    #expect(device("70-AE-2A-5E-21-CD:input", role: .input)
        .isSameDevice(as: device("70-AE-2A-5E-21-CD:output")))
    #expect(!device("70-AE-2A-5E-21-CD:input", role: .input)
        .isSameDevice(as: device("20-18-5B-E4-7C-CD:output")))
    #expect(!device("BuiltInMicrophoneDevice", role: .input)
        .isSameDevice(as: device("BuiltInSpeakerDevice")))
}

@Test
func virtualDevicesDefaultOutOfAutomaticSelection() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let krisp = AudioDevice(
            platformID: 1,
            uid: "krisp",
            name: "krisp speaker",
            role: .output,
            isVirtual: true
        )
        let speakers = device("builtin", name: "MacBook Pro Speakers")

        store.remember([krisp, speakers])

        #expect(store.isNeverUse(krisp))
        #expect(!store.isNeverUse(speakers))
    }
}

@Test
func optingAVirtualDeviceBackInSurvivesLaterRefreshes() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let krisp = AudioDevice(
            platformID: 1,
            uid: "krisp",
            name: "krisp speaker",
            role: .output,
            isVirtual: true
        )
        store.remember([krisp])
        store.setNeverUse(krisp, false)

        store.remember([krisp])

        #expect(!store.isNeverUse(krisp))
    }
}

@Test
func virtualDefaultsAlsoSeedDevicesKnownBeforeTheFeature() throws {
    try withDefaults { defaults in
        let krisp = AudioDevice(
            platformID: 1,
            uid: "krisp",
            name: "krisp speaker",
            role: .output,
            isVirtual: true
        )
        let older = PriorityStore(defaults: defaults)
        defaults.removeObject(forKey: "virtualNeverUseDefaults_v1")
        older.remember([krisp])
        older.setNeverUse(krisp, false)
        defaults.removeObject(forKey: "virtualNeverUseDefaults_v1")

        let upgraded = PriorityStore(defaults: defaults)
        upgraded.remember([krisp])

        #expect(upgraded.isNeverUse(krisp))
    }
}

@Test
func emptyRefreshDoesNotConsumeVirtualDeviceMigration() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.remember([])
        #expect(!defaults.bool(forKey: "virtualNeverUseDefaults_v1"))

        let krisp = AudioDevice(
            platformID: 1,
            uid: "krisp",
            name: "krisp speaker",
            role: .output,
            isVirtual: true
        )
        store.remember([krisp])

        #expect(store.isNeverUse(krisp))
    }
}

@Test
func neverUseIsScopedByRole() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let input = device("shared", role: .input)
        let output = device("shared")
        store.setNeverUse(input, true)
        #expect(store.isNeverUse(input))
        #expect(!store.isNeverUse(output))
    }
}

@Test
func selectsPairedDeviceDefaultsOnAndPersistsOff() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        #expect(store.selectsPairedDevice)

        store.selectsPairedDevice = false

        #expect(!PriorityStore(defaults: defaults).selectsPairedDevice)
    }
}

@Test
func selectsPairedDeviceMigratesFromThePreRenameKeyOnce() throws {
    try withDefaults { defaults in
        defaults.set(false, forKey: "linksMicrophone")

        let store = PriorityStore(defaults: defaults)

        #expect(!store.selectsPairedDevice)

        // Migrating once means a later legacy write must not override the
        // now-authoritative value.
        defaults.set(true, forKey: "linksMicrophone")
        #expect(!PriorityStore(defaults: defaults).selectsPairedDevice)
    }
}

@Test
func appliedMicrophoneMutesAndNoticePreferencesPersist() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        #expect(store.appliedMicrophoneMutes.isEmpty)
        #expect(store.showsSwitchNotice)
        #expect(store.remindsWhenMuted)

        // 0.627 is the MacBook Pro microphone level read on macOS 26.
        store.appliedMicrophoneMutes = [
            "mic": 0.627,
            "jabra": PriorityStore.mutedByProperty,
        ]
        store.showsSwitchNotice = false
        store.remindsWhenMuted = false

        let reloaded = PriorityStore(defaults: defaults)
        #expect(reloaded.appliedMicrophoneMutes == [
            "mic": 0.627,
            "jabra": PriorityStore.mutedByProperty,
        ])
        #expect(!reloaded.showsSwitchNotice)
        #expect(!reloaded.remindsWhenMuted)
    }
}

@Test
func aDeviceSetApartStaysApartUntilForgotten() throws {
    try withDefaults { defaults in
        let base = "AppleUSBAudioEngine:HP:USB-C Dock Audio:0001"
        let output = AudioDevice(platformID: 1, uid: "\(base):1", name: "Dock", role: .output)
        let input = AudioDevice(platformID: 2, uid: "\(base):2", name: "Dock", role: .input)
        #expect(PriorityStore(defaults: defaults).selectsHalvesTogether(output))

        PriorityStore(defaults: defaults).setSelectsHalvesTogether(input, false)
        #expect(!PriorityStore(defaults: defaults).selectsHalvesTogether(output))

        PriorityStore(defaults: defaults).forget(uid: output.uid, role: .output)
        #expect(PriorityStore(defaults: defaults).selectsHalvesTogether(input))
    }
}

@Test
func speakersMuteWhenHeadphonesDisconnectUntilTurnedOff() throws {
    try withDefaults { defaults in
        #expect(PriorityStore(defaults: defaults).mutesSpeakersWhenHeadphonesDisconnect)
        PriorityStore(defaults: defaults).mutesSpeakersWhenHeadphonesDisconnect = false
        #expect(!PriorityStore(defaults: defaults).mutesSpeakersWhenHeadphonesDisconnect)
    }
}

@Test
func menuBarOutlineIsOffUntilTurnedOn() throws {
    try withDefaults { defaults in
        #expect(!PriorityStore(defaults: defaults).outlinesMenuBarIcon)
        PriorityStore(defaults: defaults).outlinesMenuBarIcon = true
        #expect(PriorityStore(defaults: defaults).outlinesMenuBarIcon)
    }
}

@Test
func menuBarVolumeIsOffUntilTurnedOn() throws {
    try withDefaults { defaults in
        #expect(!PriorityStore(defaults: defaults).showsMenuBarVolume)
        PriorityStore(defaults: defaults).showsMenuBarVolume = true
        #expect(PriorityStore(defaults: defaults).showsMenuBarVolume)
    }
}

@Test
func mutedMicrophonePulsesUntilTurnedOff() throws {
    try withDefaults { defaults in
        #expect(PriorityStore(defaults: defaults).pulsesMutedMicrophone)
        PriorityStore(defaults: defaults).pulsesMutedMicrophone = false
        #expect(!PriorityStore(defaults: defaults).pulsesMutedMicrophone)
    }
}

@Test
func redIconWhenManualIsOffUntilTurnedOn() throws {
    try withDefaults { defaults in
        #expect(!PriorityStore(defaults: defaults).redIconWhenManual)
        PriorityStore(defaults: defaults).redIconWhenManual = true
        #expect(PriorityStore(defaults: defaults).redIconWhenManual)
    }
}

@Test
func keepsDebugLogIsOffUntilTurnedOn() throws {
    try withDefaults { defaults in
        #expect(!PriorityStore(defaults: defaults).keepsDebugLog)
        PriorityStore(defaults: defaults).keepsDebugLog = true
        #expect(PriorityStore(defaults: defaults).keepsDebugLog)
    }
}

@Test
func menuBarShowsOnlyTheOutputUntilChanged() throws {
    try withDefaults { defaults in
        #expect(PriorityStore(defaults: defaults).menuBarDevices == .outputOnly)
        PriorityStore(defaults: defaults).menuBarDevices = .bothLabeled
        #expect(PriorityStore(defaults: defaults).menuBarDevices == .bothLabeled)
        defaults.set("unknown", forKey: "menuBarDevices")
        #expect(PriorityStore(defaults: defaults).menuBarDevices == .outputOnly)
    }
}

private func monitor(
    _ uid: String = "dell",
    _ name: String = "DELL U2518D"
) -> AudioDevice {
    AudioDevice(
        platformID: 1,
        uid: uid,
        name: name,
        role: .output,
        isDisplayOutput: true
    )
}

@Test
func legacyDisplayAliasesKeepVisibilityAndTheHighestRankInEachProfile() throws {
    try withDefaults { defaults in
        let base = UUID().uuidString
        let old = monitor(base + "_00000000")
        let second = monitor(base + "_00000010")
        let current = monitor(base)
        let other = device("speakers")
        let legacy = [old, second].map {
            StoredDevice(uid: $0.uid, name: $0.name, isInput: false, lastSeen: Date())
        }
        defaults.set(try JSONEncoder().encode(legacy), forKey: "knownDevices")
        defaults.set([old.uid, second.uid], forKey: "displayDefaultsApplied")
        let store = PriorityStore(defaults: defaults)
        store.hide(second, in: .speaker)
        store.hide(second, in: .headphone)
        store.setCategory(.headphone, for: old)
        store.savePriorities([old, other, second], category: .speaker)
        store.savePriorities([other, second, old], category: .headphone)
        let saved = store.addProfile(named: "Desk")
        store.savePriorities([other, old, second], category: .speaker)
        store.remember([current])
        #expect(store.knownDevices.map(\.uid) == [current.uid])
        #expect(!store.isHidden(current, in: .speaker))
        #expect(!store.isHidden(current, in: .headphone))
        #expect(store.category(for: current) == .headphone)
        #expect(store.sorted([current, other], category: .speaker) == [other, current])
        #expect(store.loadProfile(saved.id))
        #expect(store.sorted([other, current], category: .speaker) == [current, other])
        #expect(store.sorted([current, other], category: .headphone) == [other, current])
        #expect(defaults.stringArray(forKey: "displayDefaultsApplied") == [base])

        let reopened = PriorityStore(defaults: defaults)
        reopened.remember([old])
        #expect(reopened.knownDevices.map(\.uid) == [old.uid])
        #expect(reopened.currentUID(for: second.uid, role: .output) == old.uid)
        reopened.hide(old, in: .speaker)
        reopened.remember([current])
        #expect(reopened.isHidden(current, in: .speaker))
        reopened.forget(uid: current.uid, role: .output)
        reopened.remember([second])
        #expect(reopened.isHidden(second, in: .headphone))
        #expect(reopened.currentUID(for: old.uid, role: .output) == old.uid)
    }
}

private func portMic(_ location: String, stream: String = "2", verified: Bool? = true) -> AudioDevice {
    var mic = device("AppleUSBAudioEngine:Vendor:Interface:\(location):\(stream)", role: .input)
    mic.usesUSBLocation = verified
    return mic
}

@Test
func usbPortChangesKeepInputOrdersAndRoleSpecificChoices() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let old = portMic("114000")
        let new = portMic("1114000")
        let extraChannel = portMic("114000", stream: "3")
        let builtin = device("builtin", role: .input)
        store.remember([old, extraChannel])
        store.microphonesFollowOutput = true
        store.savePriorities([old, builtin], microphonesFor: .speaker)
        store.savePriorities([builtin, old], microphonesFor: .headphone)
        store.hide(old)
        store.setNeverUse(old, true)
        store.setSelectsHalvesTogether(old, false)
        store.appliedMicrophoneMutes = [old.uid: 0.65]
        store.remember([new])
        #expect(Set(store.knownDevices.map(\.uid)) == [new.uid, extraChannel.uid])
        #expect(store.isHidden(new))
        #expect(store.isNeverUse(new))
        #expect(!store.selectsHalvesTogether(new))
        #expect(store.appliedMicrophoneMutes == [new.uid: 0.65])
        #expect(store.sorted([builtin, new], microphonesFor: .speaker) == [new, builtin])
        #expect(store.sorted([new, builtin], microphonesFor: .headphone) == [builtin, new])
    }
}

@Test
func identicalWiredDevicesSeenTogetherStaySeparateAcrossRestarts() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let left = portMic("114000")
        let right = portMic("1114000")
        let next = portMic("127000")
        let base = UUID().uuidString
        let monitorA = monitor(base)
        let monitorB = monitor(base + "_00000010")
        store.remember([left, right, monitorA, monitorB])
        store.hide(left)
        store.unhide(monitorA, from: .speaker)
        let reopened = PriorityStore(defaults: defaults)
        reopened.remember([next, monitorB])
        #expect(reopened.knownDevices.count == 5)
        #expect(reopened.isHidden(left))
        #expect(!reopened.isHidden(right))
        #expect(!reopened.isHidden(next))
        #expect(reopened.isHidden(monitorB, in: .speaker))
        #expect(!reopened.isHidden(monitorA, in: .speaker))
    }
}

@Test
func numericUSBSerialsAndUnrelatedDisplaysKeepTheirOwnIdentities() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let serial = portMic("114000", verified: false)
        let portable = portMic("117000")
        let old = monitor(UUID().uuidString)
        let different = monitor(UUID().uuidString)
        let unrelated = device(old.uid + "_00000002")
        store.remember([serial, old, unrelated])
        store.hide(serial)
        store.remember([portable, different])
        store.remember([old])
        #expect(store.knownDevices.count == 5)
        #expect(!store.isHidden(portable))
        #expect(store.currentUID(for: serial.uid, role: .input) == serial.uid)
    }
}

@Test
func aLiveLegacyDeviceWithALocationShapedSerialKeepsItsSettings() throws {
    try withDefaults { defaults in
        let serial = portMic("123400", verified: false)
        let portable = portMic("114000")
        let legacy = StoredDevice(uid: serial.uid, name: serial.name, isInput: true, lastSeen: Date())
        defaults.set(try JSONEncoder().encode([legacy]), forKey: "knownDevices")
        let store = PriorityStore(defaults: defaults)
        store.hide(serial)
        store.remember([portable, serial])
        #expect(store.isHidden(serial))
        #expect(!store.isHidden(portable))
        #expect(store.knownDevices.count == 2)
        // A transient lack of registry information for the same UID must
        // not erase an earlier confirmed match.
        store.remember([portMic("114000", verified: nil)])
        let moved = portMic("1114000")
        store.remember([moved])
        #expect(store.knownDevices.count == 2)
        #expect(store.currentUID(for: portable.uid, role: .input) == moved.uid)
        #expect(store.currentUID(for: serial.uid, role: .input) == serial.uid)
    }
}

@Test
func displayOutputsAreHiddenOnceAndShowingOneSticks() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let dell = monitor()
        store.remember([dell])
        // Hidden in both categories, so a later move between Speakers and
        // Headphones cannot surface a display the user never asked to see.
        #expect(store.isHidden(dell, in: .speaker))
        #expect(store.isHidden(dell, in: .headphone))

        store.unhide(dell, from: .speaker)
        store.unhide(dell, from: .headphone)
        store.remember([dell])

        // Deciding once is the whole point: a later sighting must not undo
        // the user showing it by hand.
        #expect(!store.isHidden(dell, in: .speaker))
        #expect(!store.isHidden(dell, in: .headphone))
    }
}

@Test
func displayDefaultAppliesToNewDevicesRatherThanRetroactively() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.hideNewDisplayOutputs = false
        let seen = monitor()
        store.remember([seen])
        #expect(!store.isHidden(seen, in: .speaker))

        store.hideNewDisplayOutputs = true
        store.remember([seen])
        // Already dealt with, so enabling the preference leaves it alone.
        #expect(!store.isHidden(seen, in: .speaker))

        let arrived = monitor("dell2", "DELL U2720Q")
        store.remember([arrived])
        #expect(store.isHidden(arrived, in: .speaker))
        #expect(store.isHidden(arrived, in: .headphone))
    }
}

@Test
func displayDefaultLeavesOtherOutputsAndMicrophonesAlone() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let speaker = device("speakers", name: "Haut-parleurs MacBook Pro")
        let mic = device("mic", role: .input)
        store.remember([speaker, mic])

        #expect(!store.isHidden(speaker, in: .speaker))
        #expect(!store.isHidden(mic))
    }
}

@Test
func displayPreferenceDefaultsOnAndPersistsOff() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        #expect(store.hideNewDisplayOutputs)

        store.hideNewDisplayOutputs = false

        #expect(!PriorityStore(defaults: defaults).hideNewDisplayOutputs)
    }
}

@Test
func forgettingADisplayLetsItBeTreatedAsNewAgain() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let dell = monitor()
        store.remember([dell])
        store.unhide(dell, from: .speaker)
        store.unhide(dell, from: .headphone)

        store.forget(uid: dell.uid, role: .output)
        store.remember([dell])

        #expect(store.isHidden(dell, in: .speaker))
        #expect(store.isHidden(dell, in: .headphone))
    }
}

@Test
func forgettingOneRolePreservesTheOther() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let input = device("shared", role: .input)
        let output = device("shared")
        store.remember([input, output])
        store.savePriorities([input], role: .input)
        store.savePriorities([output], category: .speaker)
        store.setNeverUse(input, true)
        store.setNeverUse(output, true)
        store.hide(input)
        store.hide(output, in: .speaker)

        store.forget(uid: "shared", role: .input)

        #expect(store.storedDevice(uid: "shared", role: .input) == nil)
        #expect(store.storedDevice(uid: "shared", role: .output) != nil)
        #expect(!store.isNeverUse(input))
        #expect(store.isNeverUse(output))
        #expect(defaults.stringArray(forKey: "inputPriorities") == [])
        #expect(defaults.stringArray(forKey: "speakerPriorities") == ["shared"])
    }
}

@Test
func selectionSkipsUnavailableDevices() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let disconnected = device("disconnected", connected: false)
        let hidden = device("hidden")
        let never = device("never")
        let unlinked = device("unlinked")
        let selected = device("selected")
        store.hide(hidden)
        store.setNeverUse(never, true)

        let result = store.firstSelectable(
            in: [disconnected, hidden, never, unlinked, selected],
            isUsable: { $0.uid != "unlinked" }
        )
        #expect(result == selected)
    }
}

@Test
func headphoneDetectionIsCaseInsensitive() {
    #expect(HeadphoneDetection.isHeadphone("JABRA LINK 390"))
    #expect(HeadphoneDetection.isHeadphone("AirPods Pro"))
    #expect(!HeadphoneDetection.isHeadphone("Studio Display Speakers"))
}

private func declaring(
    _ uid: String,
    _ name: String,
    _ declared: OutputCategory? = nil
) -> AudioDevice {
    AudioDevice(
        platformID: 1,
        uid: uid,
        name: name,
        role: .output,
        declaredCategory: declared
    )
}

@Test
func knownSpeakerProductsOutrankTheirBrandKeyword() throws {
    // The bare "jabra", "poly", "plantronics", and "pods" keywords, or a USB
    // headset terminal, would otherwise claim these.
    #expect(HeadphoneDetection.isKnownSpeaker("Jabra Speak2 75"))
    #expect(HeadphoneDetection.isKnownSpeaker("JABRA SPEAK 750"))
    #expect(HeadphoneDetection.isKnownSpeaker("Poly Sync 20"))
    #expect(HeadphoneDetection.isKnownSpeaker("Plantronics Calisto 5300"))
    #expect(HeadphoneDetection.isKnownSpeaker("HomePod"))
    #expect(HeadphoneDetection.isKnownSpeaker("Living Room HomePod mini"))
    #expect(!HeadphoneDetection.isKnownSpeaker("Jabra Evolve2 85"))
    #expect(!HeadphoneDetection.isKnownSpeaker("Jabra Elite 8 Active"))
    #expect(!HeadphoneDetection.isKnownSpeaker("Jabra Link 380"))
    #expect(!HeadphoneDetection.isKnownSpeaker("Poly BT700"))
    #expect(!HeadphoneDetection.isKnownSpeaker("AirPods Pro"))
    // Brands stay out of the list, so their headphones are unaffected.
    #expect(!HeadphoneDetection.isKnownSpeaker("Marshall Major IV"))

    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        #expect(store.category(for: declaring("homepod", "HomePod mini")) == .speaker)
        #expect(store.category(for: declaring("sync20", "Poly Sync 20", .headphone)) == .speaker)
        #expect(store.category(for: declaring("calisto", "Plantronics Calisto 5300", .headphone)) == .speaker)
    }
}

@Test
func dualCategoryBrandsClassifyHeadphoneLinesWithoutClaimingTheirSpeakers() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        for speaker in [
            "Edifier MR4",
            "Marshall Stanmore III",
            "Soundcore Motion+",
            "Anker PowerConf S3",
            "Beosound A1",
            "Bowers & Wilkins Zeppelin",
            "Razer Nommo V2",
            "Corsair SP2500",
            "FiiO SP3",
        ] {
            #expect(store.category(for: declaring(speaker, speaker)) == .speaker)
        }
        for headphone in [
            "Edifier WH950NB",
            "Edifier Stax Spirit S3",
            "Marshall Major IV",
            "Soundcore Space One",
            "Anker PowerConf H700",
            "Beoplay H95",
            "Px8",
            "Razer BlackShark V2",
            "Corsair HS80",
            "FiiO BTR15",
            "Astro A50",
            "Poly BT700",
        ] {
            #expect(store.category(for: declaring(headphone, headphone)) == .headphone)
        }
    }
}

@Test
func transientAirPlaySessionsDoNotAccumulateInKnownDevicesOrPriorities() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let speakers = device("builtin", name: "MacBook Pro Speakers")
        let monitor = device("monitor", name: "Studio Monitor", id: 2)
        let sessionOne = AudioDevice(
            platformID: 3,
            uid: "8A40E1D2-1-Audio",
            name: "AirPlay",
            role: .output,
            transportType: 0x6169_7270
        )
        let sessionTwo = AudioDevice(
            platformID: 4,
            uid: "8A40E1D2-2-Audio",
            name: "AirPlay",
            role: .output,
            transportType: 0x6169_7270
        )

        store.remember([sessionOne])
        #expect(!defaults.bool(forKey: "virtualNeverUseDefaults_v1"))
        #expect(store.knownDevices.isEmpty)

        store.remember([speakers, monitor, sessionOne])
        store.remember([speakers, monitor, sessionTwo])
        store.savePriorities([monitor, sessionTwo, speakers], category: .speaker)
        store.setCategory(.headphone, for: sessionTwo)
        store.hide(sessionTwo)
        store.hide(sessionTwo, in: .headphone)
        store.setNeverUse(sessionTwo, true)

        #expect(store.knownDevices.map(\.uid) == ["builtin", "monitor"])
        #expect(defaults.stringArray(forKey: "speakerPriorities") == ["monitor", "builtin"])
        #expect(store.profiles[0].speakers == ["monitor", "builtin"])
        #expect(store.sorted([speakers, sessionTwo, monitor], category: .speaker)
            == [sessionTwo, monitor, speakers])
        #expect(defaults.dictionary(forKey: "deviceCategories") == nil)
        #expect(defaults.stringArray(forKey: "hiddenSpeakers") == nil)
        #expect(defaults.stringArray(forKey: "hiddenHeadphones") == nil)
        #expect(defaults.stringArray(forKey: "neverUseOutputs") == nil)

        let brandAirPlay = AudioDevice(
            platformID: 5,
            uid: "8A40E1D2-3-Audio",
            name: "Bang & Olufsen Beosound",
            role: .output,
            declaredCategory: .headphone,
            transportType: 0x6169_7270
        )
        #expect(store.category(for: brandAirPlay) == .speaker)
    }
}

@Test
func airPlayScreenOutputsKeepTheirRankAndCollapseEarlierSessions() throws {
    try withDefaults { defaults in
        // Pre-2.13.2 rows for "TV" [<MAC>-<session>-screen] (macOS 26.7.3)
        // were saved with `followsPortChanges == false` and accumulated across
        // sessions.
        let legacyRows: [[String: Any]] = [
            [
                "uid": "AA:BB:CC:DD:EE:FF-10000000000001-screen",
                "name": "TV",
                "isInput": false,
                "lastSeen": 1_000.0,
                "declaredCategory": "speaker",
                "followsPortChanges": false,
            ],
            [
                "uid": "AA:BB:CC:DD:EE:FF-20000000000002-screen",
                "name": "TV",
                "isInput": false,
                "lastSeen": 2_000.0,
                "declaredCategory": "speaker",
                "followsPortChanges": false,
            ],
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: legacyRows), forKey: "knownDevices")
        defaults.set(
            ["BuiltInSpeakerDevice", "AA:BB:CC:DD:EE:FF-20000000000002-screen"],
            forKey: "speakerPriorities"
        )

        let store = PriorityStore(defaults: defaults)
        let speakers = device("BuiltInSpeakerDevice", name: "MacBook Air Speakers")
        let tvSession3 = AudioDevice(
            platformID: 3,
            uid: "AA:BB:CC:DD:EE:FF-30876358198375-screen",
            name: "TV",
            role: .output,
            declaredCategory: .speaker,
            transportType: 0x6169_7270
        )
        let transientAudio = AudioDevice(
            platformID: 4,
            uid: "8A40E1D2-1-Audio",
            name: "AirPlay",
            role: .output,
            transportType: 0x6169_7270
        )

        #expect(tvSession3.isAirPlay)
        #expect(tvSession3.isAirPlayScreen)
        #expect(!tvSession3.isTransientAirPlay)
        #expect(transientAudio.isTransientAirPlay)

        store.remember([speakers, tvSession3, transientAudio])
        #expect(store.knownDevices.map(\.uid) == [tvSession3.uid, speakers.uid])
        #expect(store.sorted([tvSession3, speakers, transientAudio], category: .speaker)
            == [transientAudio, speakers, tvSession3])
        #expect(store.currentUID(
            for: "AA:BB:CC:DD:EE:FF-10000000000001-screen",
            role: .output
        ) == tvSession3.uid)
        let storedTV = try #require(store.storedDevice(uid: tvSession3.uid, role: .output))
        #expect(storedTV.disconnectedDevice().transportCode == "airp")
        #expect(!storedTV.disconnectedDevice().isTransientAirPlay)

        store.setNeverUse(tvSession3, true)
        store.hide(tvSession3, in: .speaker)
        store.setCategory(.headphone, for: tvSession3)
        #expect(store.isNeverUse(tvSession3))
        #expect(store.isHidden(tvSession3, in: .speaker))
        #expect(store.category(for: tvSession3) == .headphone)

        // An overlapping read during a display-mode handoff waits until the
        // outgoing session leaves rather than marking the MAC ambiguous.
        let tvSession4 = AudioDevice(
            platformID: 5,
            uid: "aa-bb-cc-dd-ee-ff-40000000000004-screen",
            name: "TV",
            role: .output,
            declaredCategory: .speaker,
            transportType: 0x6169_7270
        )
        store.remember([speakers, tvSession3, tvSession4])
        #expect(defaults.stringArray(forKey: "ambiguousPortFamilies") == nil)
        store.remember([speakers, tvSession4])
        #expect(store.knownDevices.map(\.uid).sorted() == [speakers.uid, tvSession4.uid].sorted())
        #expect(store.isNeverUse(tvSession4))
        #expect(store.isHidden(tvSession4, in: .speaker))
        #expect(store.category(for: tvSession4) == .headphone)
        #expect(store.currentUID(for: tvSession3.uid, role: .output) == tvSession4.uid)
        let encoded = String(
            decoding: try #require(defaults.data(forKey: "knownDevices")),
            as: UTF8.self
        )
        #expect(!encoded.contains("previousUIDs"))

        store.forget(uid: tvSession4.uid, role: .output)
        #expect(defaults.stringArray(forKey: "forgottenPairedDevices") ?? [] == [])

        for malformed in [
            "00:00:00:00:00:00-123-screen",
            "AA:BB:CC:DD:EE:FF-+123-screen",
            "AA:BB-CC:DD:EE:FF-123-screen",
        ] {
            let candidate = AudioDevice(
                platformID: 9,
                uid: malformed,
                name: "TV",
                role: .output,
                transportType: 0x6169_7270
            )
            #expect(!candidate.isAirPlayScreen)
            #expect(candidate.isTransientAirPlay)
        }
    }
}

@Test
func categoryPrefersTheDeviceClaimOverNameKeywords() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)

        // A speaker that a brand keyword would misfile as headphones.
        #expect(store.category(
            for: declaring("anker", "Anker PowerConf S3", .speaker)
        ) == .speaker)
        // A localized name no English keyword matches, the headphone jack.
        #expect(store.category(
            for: declaring("jack", "Écouteurs externes", .headphone)
        ) == .headphone)
        // Without a claim the keyword list still decides, both ways.
        #expect(store.category(for: declaring("jack", "Écouteurs externes")) == .speaker)
        #expect(store.category(for: declaring("pods", "AirPods Pro")) == .headphone)
    }
}

@Test
func knownSpeakerWinsEvenWhenTheDeviceClaimsHeadphones() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        // CoreAudio has no speakerphone terminal type, so a Speak may report
        // headphones. The product rule has to sit ahead of the claim to cover
        // tobi/AudioPriorityBar#39.
        let speak = declaring("speak", "Jabra Speak2 75", .headphone)
        #expect(store.category(for: speak) == .speaker)

        // The user still overrides everything, including that rule.
        store.setCategory(.headphone, for: speak)
        #expect(store.category(for: speak) == .headphone)
    }
}

@Test
func rememberedDeviceKeepsWhatTheHardwareDeclared() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.remember([declaring("jack", "Écouteurs externes", .headphone)])

        // Reconstructed while disconnected it must not fall back to the
        // keyword result, or it would change list the moment it is unplugged.
        let remembered = try #require(
            store.storedDevice(uid: "jack", role: .output)
        )
        #expect(remembered.declaredCategory == .headphone)
        #expect(store.category(for: remembered.disconnectedDevice()) == .headphone)
    }
}

@Test
func storedDevicesWrittenBeforeDeclarationsStillDecode() throws {
    let json = Data("""
    [{"uid":"old","name":"Old Speaker","isInput":false,"lastSeen":0}]
    """.utf8)
    let decoded = try JSONDecoder().decode([StoredDevice].self, from: json)
    #expect(decoded.count == 1)
    #expect(decoded.first?.declaredCategory == nil)
}

private let roomMic = device("room-mic", role: .input)
private let boomMic = device("boom-mic", role: .input)

private func microphoneUIDs(
    _ store: PriorityStore,
    with output: OutputCategory
) -> [String] {
    store.sorted([boomMic, roomMic], microphonesFor: output).map(\.uid)
}

@Test
func turningMicrophonesFollowOutputOnCopiesTheOrderOnce() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.savePriorities([roomMic, boomMic], role: .input)

        store.microphonesFollowOutput = true
        #expect(microphoneUIDs(store, with: .headphone) == ["room-mic", "boom-mic"])

        store.savePriorities([boomMic, roomMic], microphonesFor: .headphone)
        store.microphonesFollowOutput = true
        #expect(microphoneUIDs(store, with: .headphone) == ["boom-mic", "room-mic"])
    }
}

@Test
func eachOutputCategoryKeepsItsOwnMicrophoneOrder() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.microphonesFollowOutput = true

        store.savePriorities([roomMic, boomMic], microphonesFor: .speaker)
        store.savePriorities([boomMic, roomMic], microphonesFor: .headphone)

        #expect(microphoneUIDs(store, with: .speaker) == ["room-mic", "boom-mic"])
        #expect(microphoneUIDs(store, with: .headphone) == ["boom-mic", "room-mic"])
        // The speaker order is the one every earlier version kept.
        #expect(store.sorted([boomMic, roomMic], role: .input).map(\.uid)
            == ["room-mic", "boom-mic"])
    }
}

@Test
func turningTheSettingOffKeepsTheHeadphoneOrderForLater() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.savePriorities([roomMic, boomMic], role: .input)
        store.microphonesFollowOutput = true
        store.savePriorities([boomMic, roomMic], microphonesFor: .headphone)

        store.microphonesFollowOutput = false
        #expect(microphoneUIDs(store, with: .headphone) == ["room-mic", "boom-mic"])

        store.microphonesFollowOutput = true
        #expect(microphoneUIDs(store, with: .headphone) == ["boom-mic", "room-mic"])
    }
}

@Test
func forgettingAMicrophoneRemovesItFromBothOrders() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.remember([roomMic, boomMic])
        store.savePriorities([roomMic, boomMic], role: .input)
        store.microphonesFollowOutput = true
        store.savePriorities([boomMic, roomMic], microphonesFor: .headphone)

        store.forget(uid: "boom-mic", role: .input)

        #expect(defaults.stringArray(forKey: "inputPriorities") == ["room-mic"])
        #expect(defaults.stringArray(forKey: "microphonePrioritiesWithHeadphones")
            == ["room-mic"])
    }
}

private let deskSpeaker = device("desk-speaker")
private let laptopSpeaker = device("laptop-speaker")

private func speakerUIDs(_ store: PriorityStore) -> [String] {
    store.sorted([laptopSpeaker, deskSpeaker], category: .speaker).map(\.uid)
}

@Test
func theCurrentSetupBecomesTheDefaultProfile() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.savePriorities([deskSpeaker, laptopSpeaker], category: .speaker)
        store.isManualMode = true

        let profiles = store.profiles

        #expect(profiles.map(\.name) == ["Default"])
        #expect(profiles[0].speakers == ["desk-speaker", "laptop-speaker"])
        #expect(profiles[0].isManual)
        #expect(store.activeProfileID == profiles[0].id)
        #expect(store.profiles == profiles)
    }
}

@Test
func switchingSwapsEveryOrderAndTheAutomaticState() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.savePriorities([deskSpeaker, laptopSpeaker], category: .speaker)
        store.savePriorities([roomMic, boomMic], role: .input)
        let desk = try #require(store.profiles.first)
        let travel = store.addProfile(named: "Travel")

        #expect(store.loadProfile(travel.id))
        store.savePriorities([laptopSpeaker, deskSpeaker], category: .speaker)
        store.savePriorities([boomMic, roomMic], role: .input)
        store.isManualMode = true

        #expect(store.loadProfile(desk.id))
        #expect(speakerUIDs(store) == ["desk-speaker", "laptop-speaker"])
        #expect(microphoneUIDs(store, with: .speaker) == ["room-mic", "boom-mic"])
        #expect(!store.isManualMode)

        #expect(store.loadProfile(travel.id))
        #expect(speakerUIDs(store) == ["laptop-speaker", "desk-speaker"])
        #expect(microphoneUIDs(store, with: .speaker) == ["boom-mic", "room-mic"])
        #expect(store.isManualMode)
        #expect(!store.loadProfile(travel.id))
    }
}

@Test
func editsStayWithTheActiveProfile() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.savePriorities([deskSpeaker, laptopSpeaker], category: .speaker)
        let desk = try #require(store.profiles.first)
        let travel = store.addProfile(named: "Travel")

        store.savePriorities([laptopSpeaker, deskSpeaker], category: .speaker)
        #expect(store.profiles.first { $0.id == desk.id }?.speakers
            == ["laptop-speaker", "desk-speaker"])
        #expect(store.profiles.first { $0.id == travel.id }?.speakers
            == ["desk-speaker", "laptop-speaker"])

        store.loadProfile(travel.id)
        store.loadProfile(desk.id)
        #expect(speakerUIDs(store) == ["laptop-speaker", "desk-speaker"])
    }
}

@Test
func deletingTheActiveProfileNeverSavesIntoIt() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.savePriorities([deskSpeaker, laptopSpeaker], category: .speaker)
        let desk = try #require(store.profiles.first)
        let travel = store.addProfile(named: "Travel")
        store.loadProfile(travel.id)
        store.savePriorities([laptopSpeaker, deskSpeaker], category: .speaker)

        #expect(store.deleteProfile(travel.id))

        #expect(store.profiles.map(\.id) == [desk.id])
        #expect(store.activeProfileID == desk.id)
        #expect(speakerUIDs(store) == ["desk-speaker", "laptop-speaker"])
    }
}

@Test
func theLastProfileCannotBeDeleted() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let only = try #require(store.profiles.first)
        let other = store.addProfile(named: "Other")

        #expect(!store.deleteProfile(other.id))
        #expect(!store.deleteProfile(only.id))
        #expect(store.profiles.map(\.id) == [only.id])
    }
}

@Test
func forgettingADeviceRemovesItFromEveryProfile() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.remember([deskSpeaker, laptopSpeaker])
        store.savePriorities([deskSpeaker, laptopSpeaker], category: .speaker)
        let desk = try #require(store.profiles.first)
        let travel = store.addProfile(named: "Travel")

        store.forget(uid: "desk-speaker", role: .output)

        for id in [desk.id, travel.id] {
            #expect(store.profiles.first { $0.id == id }?.speakers == ["laptop-speaker"])
        }
    }
}

@Test
func profileNamesStayUnique() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        _ = store.profiles
        let first = store.addProfile(named: " Desk ")
        let second = store.addProfile(named: "desk")
        let blank = store.addProfile(named: "  ")

        #expect(first.name == "Desk")
        #expect(second.name == "desk 2")
        #expect(blank.name == "Profile")

        store.renameProfile(blank.id, to: "Default")
        #expect(store.profiles.first { $0.id == blank.id }?.name == "Default 2")
        // Clearing the field while renaming keeps the name it had.
        store.renameProfile(first.id, to: "   ")
        #expect(store.profiles.first { $0.id == first.id }?.name == "Desk")
    }
}

@Test
func aFocusRestoresTheProfileFromBeforeIt() {
    let desk = UUID()
    let meeting = UUID()
    let travel = UUID()
    let all = [desk, meeting, travel]

    let on = PriorityStore.focusChange(requested: meeting, active: desk, before: nil, existing: all)
    #expect(on.apply == meeting)
    #expect(on.before == desk)

    // A second Focus on top still returns to the profile from before both.
    let second = PriorityStore.focusChange(requested: travel, active: meeting, before: desk, existing: all)
    #expect(second.apply == travel)
    #expect(second.before == desk)

    let off = PriorityStore.focusChange(requested: nil, active: travel, before: desk, existing: all)
    #expect(off.apply == desk)
    #expect(off.before == nil)

    let repeated = PriorityStore.focusChange(requested: meeting, active: meeting, before: desk, existing: all)
    #expect(repeated.apply == nil)

    let deleted = PriorityStore.focusChange(requested: nil, active: meeting, before: UUID(), existing: all)
    #expect(deleted.apply == nil)
    #expect(deleted.before == nil)
}

@Test
func aLateUSBDescriptorDoesNotStrandSettingsAtTheOldPort() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let old = portMic("114000")
        let new = portMic("1114000")
        store.remember([old])
        store.hide(old)
        store.remember([portMic("1114000", verified: nil)])
        #expect(store.knownDevices.count == 2)
        store.remember([new])
        #expect(store.knownDevices.map(\.uid) == [new.uid])
        #expect(store.isHidden(new))
        #expect(store.currentUID(for: old.uid, role: .input) == new.uid)
    }
}

@Test
func anUnverifiedOfflineUSBSerialCannotDonateItsPreferences() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let unknown = portMic("114000", verified: nil)
        let moved = portMic("1114000")
        store.remember([unknown])
        store.hide(unknown)
        store.remember([moved])
        #expect(store.knownDevices.count == 2)
        #expect(!store.isHidden(moved))
        #expect(store.currentUID(for: unknown.uid, role: .input) == unknown.uid)
    }
}

@Test
func simultaneousCopiesRetireAliasesAndKeepCurrentChoices() throws {
    try withDefaults { defaults in
        let original = portMic("114000"), moved = portMic("1114000"), third = portMic("127000")
        let store = PriorityStore(defaults: defaults)
        store.remember([original])
        store.hide(original)
        store.remember([moved])
        store.setNeverUse(moved, true)
        #expect(store.currentUID(for: original.uid, role: .input) == moved.uid)

        // The old port need not be occupied when two copies are first seen.
        let reopened = PriorityStore(defaults: defaults)
        reopened.remember([moved, third])
        #expect(reopened.currentUID(for: original.uid, role: .input) == original.uid)
        #expect(reopened.isHidden(moved))
        #expect(reopened.isNeverUse(moved))
        #expect(!reopened.isHidden(third))
        #expect(!reopened.isNeverUse(third))
        let again = PriorityStore(defaults: defaults)
        again.remember([original])
        #expect(again.knownDevices.count == 3)
        #expect(!again.isHidden(original))
    }
}

@Test
func genericHDMIOutputsWithAZeroUUIDKeepTheirExactUIDs() throws {
    try withDefaults { defaults in
        let zero = "00000000-0000-0000-0000-000000000000"
        let first = monitor(zero, "HDMI Audio")
        let second = monitor(zero + "_00000010", "HDMI Audio")
        let third = monitor(zero + "_00000012", "HDMI Audio")
        let store = PriorityStore(defaults: defaults)
        store.remember([first])
        store.unhide(first, from: .speaker)
        store.remember([second])
        store.remember([third])
        #expect(Set(store.knownDevices.map(\.uid)) == [first.uid, second.uid, third.uid])
        #expect(store.isHidden(second, in: .speaker))
        #expect(store.isHidden(third, in: .speaker))
        #expect(store.currentUID(for: first.uid, role: .output) == first.uid)
    }
}

@Test
func anEarlierForksZeroUUIDAliasAndPortHistoryCannotRedirectAShortcut() throws {
    try withDefaults { defaults in
        let base = "00000000-0000-0000-0000-000000000000"
        let generic = monitor(base + "_00000010", "HDMI Audio")
        var stored = StoredDevice(device: generic, lastSeen: Date())
        stored.previousUIDs = [base]
        let encoded = try JSONEncoder().encode(stored)
        var row = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        row["portHistory"] = ["ports": [:], "inherited": ["positions": [:]]]
        defaults.set(try JSONSerialization.data(withJSONObject: [row]), forKey: "knownDevices")
        let store = PriorityStore(defaults: defaults)
        #expect(store.knownDevices.map(\.uid) == [generic.uid])
        #expect(store.currentUID(for: base, role: .output) == base)
    }
}

@Test
func updateVersionSkipsFreshInstallsAndHoldsUpgradesUntilDismissed() throws {
    try withDefaults { defaults in
        let fresh = PriorityStore(defaults: defaults)
        fresh.recordLaunchVersion("2.13.1")
        #expect(fresh.unacknowledgedUpdateVersion(for: "2.13.1") == nil)

        // Patch and minor updates both surface, and numeric comparison orders 2.13.10 after 2.13.2.
        fresh.recordLaunchVersion("2.13.2")
        #expect(fresh.unacknowledgedUpdateVersion(for: "2.13.2") == "2.13.2")
        // Survives a restart before the user opens the panel or dismisses the row.
        let restarted = PriorityStore(defaults: defaults)
        restarted.recordLaunchVersion("2.13.2")
        #expect(restarted.unacknowledgedUpdateVersion(for: "2.13.2") == "2.13.2")

        restarted.acknowledgeVersion("2.13.2")
        #expect(restarted.unacknowledgedUpdateVersion(for: "2.13.2") == nil)
        #expect(restarted.unacknowledgedUpdateVersion(for: "2.13.1") == nil)
        #expect(restarted.unacknowledgedUpdateVersion(for: "2.13.10") == "2.13.10")
    }

    // An existing install upgrading from a build before `acknowledgedVersion` existed shows the row.
    try withDefaults { defaults in
        let existing = PriorityStore(defaults: defaults)
        existing.remember([device("builtin", name: "MacBook Pro Speakers")])
        let upgraded = PriorityStore(defaults: defaults)
        upgraded.recordLaunchVersion("2.13.2")
        #expect(upgraded.unacknowledgedUpdateVersion(for: "2.13.2") == "2.13.2")
    }
}

@Test
func freshInstallSeedsOnlyActiveDevicesAndNeverOverwritesUpgrades() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.recordInstallFreshnessIfNeeded()
        #expect(store.needsInitialPrioritySeed)

        let first = device("speaker-1", name: "First Speaker")
        let second = device("speaker-2", name: "Second Speaker")
        let third = device("speaker-3", name: "Third Speaker")
        let micA = device("mic-a", role: .input, name: "Mic A")
        let micB = device("mic-b", role: .input, name: "Mic B")

        #expect(store.seedInitialPriorities(activeOutput: second, activeInput: micB))
        #expect(!store.needsInitialPrioritySeed)
        // Active device is ranked first; unranked devices keep discovery order.
        #expect(store.sorted([first, second, third], category: .speaker).map(\.uid) == [
            second.uid, first.uid, third.uid,
        ])
        #expect(store.sorted([micA, micB], role: .input).map(\.uid) == [micB.uid, micA.uid])
        // Second call is a no-op.
        #expect(!store.seedInitialPriorities(activeOutput: first, activeInput: micA))
        #expect(store.sorted([first, second, third], category: .speaker).map(\.uid) == [
            second.uid, first.uid, third.uid,
        ])
    }

    // Existing install upgrading with empty priority arrays is never mistaken for fresh.
    try withDefaults { defaults in
        let prior = PriorityStore(defaults: defaults)
        prior.remember([device("speaker-1", name: "First Speaker")])
        let upgraded = PriorityStore(defaults: defaults)
        upgraded.recordInstallFreshnessIfNeeded()
        #expect(!upgraded.needsInitialPrioritySeed)
        #expect(!upgraded.seedInitialPriorities(
            activeOutput: device("speaker-2", name: "Second Speaker"),
            activeInput: nil
        ))
    }

    // Transient AirPlay output is never persisted during initial seeding.
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        store.recordInstallFreshnessIfNeeded()
        var airplay = device("airplay-1-Audio", name: "AirPlay")
        airplay.transportType = 0x6169_7270
        #expect(store.seedInitialPriorities(activeOutput: airplay, activeInput: nil))
        #expect(defaults.stringArray(forKey: "speakerPriorities") == nil)
    }
}

@Test
func deviceAliasesAreRoleScopedSurvivePortChangesAndRejectTransientAirPlay() throws {
    try withDefaults { defaults in
        let store = PriorityStore(defaults: defaults)
        let sharedOut = device("shared-uid", role: .output, name: "USB Interface")
        let sharedIn = device("shared-uid", role: .input, name: "USB Interface")
        store.remember([sharedOut, sharedIn])

        store.setAlias("  Studio\nMonitors  ", for: sharedOut)
        store.setAlias("Voice Mic", for: sharedIn)
        #expect(store.displayName(for: sharedOut) == "Studio Monitors")
        #expect(store.displayName(for: sharedIn) == "Voice Mic")

        // Forgetting one role preserves the other role's alias.
        store.forget(uid: "shared-uid", role: .input)
        #expect(store.alias(for: sharedIn) == nil)
        #expect(store.alias(for: sharedOut) == "Studio Monitors")

        // Blank clears back to the hardware name.
        store.setAlias("   ", for: sharedOut)
        #expect(store.alias(for: sharedOut) == nil)
        #expect(store.displayName(for: sharedOut) == "USB Interface")

        // Verified USB port change migrates the alias; existing destination alias wins.
        var oldMic = device("AppleUSBAudioEngine:Vendor:Mic:114000:2", role: .input, name: "USB Mic")
        oldMic.usesUSBLocation = true
        store.remember([oldMic])
        store.setAlias("Desk Mic", for: oldMic)

        var movedMic = device("AppleUSBAudioEngine:Vendor:Mic:1114000:2", role: .input, name: "USB Mic")
        movedMic.usesUSBLocation = true
        store.remember([movedMic])
        #expect(store.displayName(for: movedMic) == "Desk Mic")
        #expect(store.alias(for: oldMic) == nil)

        // Transient AirPlay never persists an alias.
        var airplay = device("airplay-2-Audio", name: "AirPlay")
        airplay.transportType = 0x6169_7270
        store.setAlias("Living Room", for: airplay)
        #expect(store.alias(for: airplay) == nil)
    }
}
