import Foundation

public final class PriorityStore {
    private enum Key {
        static let inputPriorities = "inputPriorities"
        static let headphoneMicrophonePriorities = "microphonePrioritiesWithHeadphones"
        static let microphonesFollowOutput = "microphonesFollowOutput"
        static let speakerPriorities = "speakerPriorities"
        static let headphonePriorities = "headphonePriorities"
        static let categories = "deviceCategories"
        static let manualMode = "customMode"
        static let linksMicrophone = "linksMicrophone"
        static let selectsPairedDevice = "selectsPairedDevice"
        static let separatelySelectedDevices = "separatelySelectedDevices"
        static let hideNewDisplayOutputs = "hideNewDisplayOutputs"
        static let displayDefaultsApplied = "displayDefaultsApplied"
        static let knownDevices = "knownDevices"
        static let ambiguousPortFamilies = "ambiguousPortFamilies"
        static let forgottenPairedDevices = "forgottenPairedDevices"
        static let legacyNeverUse = "neverUseDevices"
        static let neverUseInputs = "neverUseInputs"
        static let neverUseOutputs = "neverUseOutputs"
        static let neverUseMigration = "roleSpecificNeverUseMigration_v1"
        static let bundleMigration = "legacyBundleMigration_v1"
        static let virtualDefaults = "virtualNeverUseDefaults_v1"
        static let hiddenInputs = "hiddenMics"
        static let hiddenSpeakers = "hiddenSpeakers"
        static let hiddenHeadphones = "hiddenHeadphones"
        static let appliedMicrophoneMutes = "appliedMicrophoneMutes"
        static let showsSwitchNotice = "showsSwitchNotice"
        static let remindsWhenMuted = "remindsWhenMuted"
        static let mutesSpeakersWhenHeadphonesDisconnect = "mutesSpeakersWhenHeadphonesDisconnect"
        static let lightsBusylightWhileRecording = "lightsBusylightWhileRecording"
        static let outlinesMenuBarIcon = "outlinesMenuBarIcon"
        static let menuBarDevices = "menuBarDevices"
        static let showsMenuBarVolume = "showsMenuBarVolume"
        static let showsMenuBarDeviceNames = "showsMenuBarDeviceNames"
        static let pulsesMutedMicrophone = "pulsesMutedMicrophone"
        static let redIconWhenManual = "redIconWhenManual"
        static let keepsDebugLog = "keepsDebugLog"
        static let priorityProfiles = "priorityProfiles"
        static let activePriorityProfile = "activePriorityProfile"
        static let profileBeforeFocus = "profileBeforeFocus"
        static let acknowledgedVersion = "acknowledgedVersion"
        static let initialPrioritiesSeeded = "initialPrioritiesSeeded_v1"
        static let deviceAliases = "deviceAliases"
        static let appLanguage = "appLanguage"
    }

    /// Marks a microphone muted through its mute property rather than by
    /// zeroing its input volume.
    public static let mutedByProperty: Double = -1

    private static let legacyBundleID = "com.example.AudioPriorityBar"
    private static let legacyBundleKeys = [
        Key.inputPriorities,
        Key.speakerPriorities,
        Key.headphonePriorities,
        Key.categories,
        Key.manualMode,
        Key.knownDevices,
        Key.legacyNeverUse,
        Key.hiddenInputs,
        Key.hiddenSpeakers,
        Key.hiddenHeadphones,
    ]

    private let defaults: UserDefaults
    private let now: () -> Date

    public init(
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        legacyDomain: [String: Any]? = nil
    ) {
        self.defaults = defaults
        self.now = now
        // One-time migration from the pre-rename key: the new key's presence
        // makes this idempotent, so no marker key is needed.
        if defaults.object(forKey: Key.selectsPairedDevice) == nil,
           let legacyValue = defaults.object(forKey: Key.linksMicrophone) as? Bool {
            defaults.set(legacyValue, forKey: Key.selectsPairedDevice)
        }
        if legacyDomain != nil || defaults === UserDefaults.standard {
            migrateLegacyBundleIfNeeded(
                from: legacyDomain ?? defaults.persistentDomain(
                    forName: Self.legacyBundleID
                )
            )
            migrateLegacyNeverUseIfNeeded()
        }
    }

    /// True until a genuinely fresh installation has observed a non-empty
    /// hardware snapshot (or the user has saved an explicit priority order).
    public var needsInitialPrioritySeed: Bool {
        if let seeded = defaults.object(forKey: Key.initialPrioritiesSeeded) as? Bool {
            return !seeded
        }
        return !hasExistingInstallState
    }

    /// Captures whether this store belongs to a fresh installation before
    /// startup writes `acknowledgedVersion`, profiles, or `knownDevices`.
    public func recordInstallFreshnessIfNeeded() {
        guard defaults.object(forKey: Key.initialPrioritiesSeeded) == nil else { return }
        defaults.set(hasExistingInstallState, forKey: Key.initialPrioritiesSeeded)
    }

    /// Seeds only the currently active output and input at the head of their
    /// own empty priority lists on a fresh install, leaving all other devices
    /// in discovery order. Never overwrites existing rankings.
    @discardableResult
    public func seedInitialPriorities(
        activeOutput: AudioDevice?,
        activeInput: AudioDevice?
    ) -> Bool {
        guard needsInitialPrioritySeed else { return false }
        if let output = activeOutput, !output.isTransientAirPlay {
            let key = priorityKey(role: .output, category: category(for: output))
            if (defaults.stringArray(forKey: key) ?? []).isEmpty {
                defaults.set([output.uid], forKey: key)
            }
        }
        if let input = activeInput {
            let key = priorityKey(role: .input, category: nil)
            if (defaults.stringArray(forKey: key) ?? []).isEmpty {
                defaults.set([input.uid], forKey: key)
            }
        }
        defaults.set(true, forKey: Key.initialPrioritiesSeeded)
        return true
    }

    private var hasExistingInstallState: Bool {
        !knownDevices.isEmpty
            || defaults.bool(forKey: Key.virtualDefaults)
            || defaults.string(forKey: Key.acknowledgedVersion) != nil
            || defaults.data(forKey: Key.priorityProfiles) != nil
            || defaults.object(forKey: Key.inputPriorities) != nil
            || defaults.object(forKey: Key.headphoneMicrophonePriorities) != nil
            || defaults.object(forKey: Key.speakerPriorities) != nil
            || defaults.object(forKey: Key.headphonePriorities) != nil
    }

    public var knownDevices: [StoredDevice] {
        guard let data = defaults.data(forKey: Key.knownDevices),
              let devices = try? JSONDecoder().decode(
                [StoredDevice].self,
                from: data
              ) else {
            return []
        }
        return devices
    }

    public func remember(_ devices: [AudioDevice]) {
        var known = knownDevices
        reconcilePortChanges(devices, known: &known)
        // Devices present before this shipped never passed through the
        // first-sight branch, so seed them once too. Audio-only AirPlay
        // sessions mint a fresh UID on every pick and vanish on disconnect, so
        // storing them would only accumulate dead rows.
        let persistent = devices.filter { !$0.isTransientAirPlay }
        let seedsExisting = !defaults.bool(forKey: Key.virtualDefaults)
        for device in persistent {
            let existing = known.firstIndex {
                $0.uid == device.uid && $0.role == device.role
            }
            var stored = StoredDevice(device: device, lastSeen: now())
            if let existing {
                stored.previousUIDs = known[existing].previousUIDs
                if stored.followsPortChanges == nil {
                    stored.followsPortChanges = known[existing].followsPortChanges
                }
                known[existing] = stored
            } else {
                known.append(stored)
            }
            // A routing helper is a poor automatic choice, but stays selectable
            // by hand, and the user can opt it back in permanently.
            if device.isVirtual, existing == nil || seedsExisting {
                setNeverUse(device, true)
            }
            applyDisplayDefaultIfNeeded(device)
        }
        if seedsExisting, !persistent.isEmpty {
            defaults.set(true, forKey: Key.virtualDefaults)
        }
        saveKnownDevices(known)
        // ponytail: matched by UID only, so a Bluetooth device whose CoreAudio
        // UID is not built from its address stays forgotten; clear by name too
        // if one turns up.
        let seen = Set(devices.map(\.uid))
        let forgotten = defaults.stringArray(forKey: Key.forgottenPairedDevices) ?? []
        defaults.set(forgotten.filter { !seen.contains($0) }, forKey: Key.forgottenPairedDevices)
    }

    /// Old Shortcuts may refer to the port where a device was first selected.
    public func currentUID(for uid: String, role: DeviceRole) -> String {
        guard let identity = PortIdentity(uid) else { return uid }
        let known = knownDevices.filter { $0.role == role }
        if known.contains(where: { $0.uid == uid }) { return uid }
        if identity.isAirPlayScreen {
            return known.first { PortIdentity($0.uid)?.family == identity.family }?.uid ?? uid
        }
        return known.first { $0.previousUIDs?.contains(uid) == true }?.uid ?? uid
    }

    private func reconcilePortChanges(_ devices: [AudioDevice], known: inout [StoredDevice]) {
        let candidates = devices.compactMap { device -> (AudioDevice, PortIdentity)? in
            guard device.isConnected,
                  device.isDisplayOutput || device.isAirPlayScreen || device.usesUSBLocation == true,
                  let identity = PortIdentity(device.uid),
                  (identity.usbLocation != nil) == (device.usesUSBLocation == true) else { return nil }
            return (device, identity)
        }
        guard !candidates.isEmpty else { return }
        let connected = Set(devices.filter(\.isConnected).map(\.uid))
        var ambiguous = Set(defaults.stringArray(forKey: Key.ambiguousPortFamilies) ?? [])
        for (family, group) in Dictionary(grouping: candidates, by: { $0.1.family }) {
            if Set(group.map { $0.1.port }).count > 1 {
                if group[0].1.isAirPlayScreen { continue }
                if ambiguous.insert(family).inserted {
                    // Once two copies have appeared together, a future lone copy
                    // cannot prove which one moved. Keep using their exact UIDs.
                    defaults.set(ambiguous.sorted(), forKey: Key.ambiguousPortFamilies)
                    for i in known.indices where PortIdentity(known[i].uid)?.family == family {
                        known[i].previousUIDs = nil
                    }
                }
            }
            guard !ambiguous.contains(family) else { continue }
            for (device, identity) in group {
                let matches = known.filter { stored in
                    guard stored.role == device.role, !connected.contains(stored.uid),
                          let old = PortIdentity(stored.uid), old.family == family,
                          old.endpoint == identity.endpoint else { return false }
                    if old.isAirPlayScreen { return true }
                    if let verified = stored.followsPortChanges { return verified }
                    // Legacy displays have a separate record of their transport.
                    // USB serials can look exactly like port locations.
                    guard old.usbLocation == nil else { return false }
                    return defaults.stringArray(forKey: Key.displayDefaultsApplied)?
                        .contains(stored.uid) == true
                }
                guard !matches.isEmpty else { continue }
                let previous = matches.sorted { $0.lastSeen > $1.lastSeen }
                let existing = known.first { $0.uid == device.uid && $0.role == device.role }
                let records = [existing].compactMap { $0 } + previous
                mergePreferences(of: records, into: device)
                let aliases = Set(records.flatMap { [$0.uid] + ($0.previousUIDs ?? []) })
                let mergedUIDs = Set(records.map(\.uid))
                known.removeAll { $0.role == device.role && mergedUIDs.contains($0.uid) }
                var merged = StoredDevice(device: device, lastSeen: now())
                merged.previousUIDs = device.isAirPlayScreen
                    ? nil
                    : aliases.subtracting([device.uid]).sorted()
                known.append(merged)
            }
        }
    }

    private func mergePreferences(of records: [StoredDevice], into device: AudioDevice) {
        migrateLegacyNeverUseIfNeeded()
        let ids = records.map(\.uid)
        let aliases = Set(ids)
        let uid = device.uid
        let isInput = device.role == .input
        let pairKeys = Set(ids.map(AudioDevice.pairingKey(of:)))
        func remap(_ values: [String]) -> [String] {
            values.map { aliases.contains($0) ? uid : $0 }.uniqued()
        }

        // Inactive profiles have their own orders. The active orders also live
        // in defaults so that changes made since the last profile switch survive.
        let saved = storedProfiles
        var profiles = saved
        for i in profiles.indices {
            if isInput {
                profiles[i].microphones = remap(profiles[i].microphones)
                profiles[i].microphonesWithHeadphones = profiles[i].microphonesWithHeadphones.map(remap)
            } else {
                profiles[i].speakers = remap(profiles[i].speakers)
                profiles[i].headphones = remap(profiles[i].headphones)
            }
        }
        if profiles != saved { saveProfiles(profiles, active: activeProfileID) }
        let lists = isInput
            ? [Key.inputPriorities, Key.headphoneMicrophonePriorities, Key.hiddenInputs]
            : [Key.speakerPriorities, Key.headphonePriorities, Key.hiddenSpeakers,
               Key.hiddenHeadphones, Key.displayDefaultsApplied]
        for key in lists + [neverUseKey(for: device.role), Key.separatelySelectedDevices] {
            guard let values = defaults.stringArray(forKey: key) else { continue }
            let updated: [String]
            if key == Key.separatelySelectedDevices {
                updated = values.map { pairKeys.contains($0) ? device.pairingKey : $0 }.uniqued()
            } else if device.isDisplayOutput, key == Key.hiddenSpeakers || key == Key.hiddenHeadphones,
                      !aliases.isSubset(of: values) {
                // An explicitly visible display should stay visible after a port change.
                updated = values.filter { !aliases.contains($0) && $0 != uid }
            } else {
                updated = remap(values)
            }
            if updated != values { defaults.set(updated, forKey: key) }
        }
        let key = isInput ? Key.appliedMicrophoneMutes : Key.categories
        if var values = defaults.dictionary(forKey: key),
           let chosen = ([uid] + ids).compactMap({ values[$0] }).first {
            for old in ids { values.removeValue(forKey: old) }
            values[uid] = chosen
            defaults.set(values, forKey: key)
        }
        var aliasesByRole = deviceAliases
        let rolePrefix = "\(device.role.rawValue):"
        if let chosen = ([uid] + ids).compactMap({ aliasesByRole[rolePrefix + $0] }).first {
            for old in ids { aliasesByRole.removeValue(forKey: rolePrefix + old) }
            aliasesByRole[device.roleIdentifier] = chosen
            defaults.set(aliasesByRole, forKey: Key.deviceAliases)
        }
    }

    /// A Bluetooth device forgotten while off stays out of the panel, though
    /// macOS still pairs it, until it is seen connected again.
    public func isForgotten(uid: String) -> Bool {
        defaults.stringArray(forKey: Key.forgottenPairedDevices)?.contains(uid) == true
    }

    public func storedDevice(
        uid: String,
        role: DeviceRole? = nil
    ) -> StoredDevice? {
        knownDevices.first {
            $0.uid == uid && (role == nil || $0.role == role)
        }
    }

    public func forget(uid: String, role: DeviceRole) {
        migrateLegacyNeverUseIfNeeded()
        saveKnownDevices(knownDevices.filter {
            !($0.uid == uid && $0.role == role)
        })

        let priorityKeys = role == .input
            ? [Key.inputPriorities, Key.headphoneMicrophonePriorities]
            : [Key.speakerPriorities, Key.headphonePriorities]
        let hiddenKeys = role == .input
            ? [Key.hiddenInputs]
            : [Key.hiddenSpeakers, Key.hiddenHeadphones]
        for key in priorityKeys + hiddenKeys + [neverUseKey(for: role)] {
            remove(uid, from: key)
        }
        removeFromProfiles(uid, role: role)

        if role == .output {
            var categories = defaults.dictionary(forKey: Key.categories) ?? [:]
            categories.removeValue(forKey: uid)
            defaults.set(categories, forKey: Key.categories)
            // Forgetting clears every saved choice, so a display seen again
            // afterwards is genuinely new and gets the default once more.
            remove(uid, from: Key.displayDefaultsApplied)
            if PortIdentity(uid) == nil {
                add(uid, to: Key.forgottenPairedDevices)
            }
        }
        remove(AudioDevice.pairingKey(of: uid), from: Key.separatelySelectedDevices)
        var aliasesByRole = deviceAliases
        if aliasesByRole.removeValue(forKey: "\(role.rawValue):\(uid)") != nil {
            defaults.set(aliasesByRole, forKey: Key.deviceAliases)
        }
    }

    /// Role-scoped custom display names (`"\(role.rawValue):\(uid)"`), shared
    /// across profiles. Hardware matching and diagnostics always keep `device.name`.
    public var deviceAliases: [String: String] {
        defaults.dictionary(forKey: Key.deviceAliases) as? [String: String] ?? [:]
    }

    public func alias(for uid: String, role: DeviceRole) -> String? {
        deviceAliases["\(role.rawValue):\(uid)"]
    }

    public func alias(for device: AudioDevice) -> String? {
        alias(for: device.uid, role: device.role)
    }

    public func displayName(for device: AudioDevice) -> String {
        alias(for: device) ?? device.name
    }

    public func setAlias(_ alias: String?, for device: AudioDevice) {
        guard !device.isTransientAirPlay else { return }
        let normalized = alias?
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var values = deviceAliases
        if let normalized, !normalized.isEmpty {
            values[device.roleIdentifier] = normalized
        } else {
            values.removeValue(forKey: device.roleIdentifier)
        }
        defaults.set(values, forKey: Key.deviceAliases)
    }

    public var isManualMode: Bool {
        get { defaults.bool(forKey: Key.manualMode) }
        set { defaults.set(newValue, forKey: Key.manualMode) }
    }

    /// Whether choosing one device of a paired pair, a headset's microphone
    /// or output, selects the other too.
    public var selectsPairedDevice: Bool {
        get { defaults.object(forKey: Key.selectsPairedDevice) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.selectsPairedDevice) }
    }

    /// Whether `selectsPairedDevice` applies to this physical device. A dock
    /// or an audio interface can be set apart, so its output is used without
    /// its microphone overriding the microphone order. Both halves share
    /// the answer.
    public func selectsHalvesTogether(_ device: AudioDevice) -> Bool {
        defaults.stringArray(forKey: Key.separatelySelectedDevices)?
            .contains(device.pairingKey) != true
    }

    public func setSelectsHalvesTogether(_ device: AudioDevice, _ value: Bool) {
        if value {
            remove(device.pairingKey, from: Key.separatelySelectedDevices)
        } else {
            add(device.pairingKey, to: Key.separatelySelectedDevices)
        }
    }

    /// Whether headphones keep a microphone order of their own, while speakers
    /// keep the original one. The first time it is turned on, the headphone
    /// order starts as a copy, so nothing changes until the user reorders it;
    /// turning it off keeps that order for next time.
    public var microphonesFollowOutput: Bool {
        get { defaults.bool(forKey: Key.microphonesFollowOutput) }
        set {
            if newValue, defaults.object(forKey: Key.headphoneMicrophonePriorities) == nil {
                defaults.set(
                    defaults.stringArray(forKey: Key.inputPriorities) ?? [],
                    forKey: Key.headphoneMicrophonePriorities
                )
            }
            defaults.set(newValue, forKey: Key.microphonesFollowOutput)
        }
    }

    public var hideNewDisplayOutputs: Bool {
        get {
            defaults.object(forKey: Key.hideNewDisplayOutputs) as? Bool ?? true
        }
        set { defaults.set(newValue, forKey: Key.hideNewDisplayOutputs) }
    }

    public var showsSwitchNotice: Bool {
        get { defaults.object(forKey: Key.showsSwitchNotice) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.showsSwitchNotice) }
    }

    public var remindsWhenMuted: Bool {
        get { defaults.object(forKey: Key.remindsWhenMuted) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.remindsWhenMuted) }
    }

    public var mutesSpeakersWhenHeadphonesDisconnect: Bool {
        get { defaults.object(forKey: Key.mutesSpeakersWhenHeadphonesDisconnect) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.mutesSpeakersWhenHeadphonesDisconnect) }
    }

    public var lightsBusylightWhileRecording: Bool {
        get { defaults.bool(forKey: Key.lightsBusylightWhileRecording) }
        set { defaults.set(newValue, forKey: Key.lightsBusylightWhileRecording) }
    }

    public var outlinesMenuBarIcon: Bool {
        get { defaults.bool(forKey: Key.outlinesMenuBarIcon) }
        set { defaults.set(newValue, forKey: Key.outlinesMenuBarIcon) }
    }

    public var menuBarDevices: MenuBarDevices {
        get {
            defaults.string(forKey: Key.menuBarDevices).flatMap(MenuBarDevices.init)
                ?? .outputOnly
        }
        set { defaults.set(newValue.rawValue, forKey: Key.menuBarDevices) }
    }

    public var showsMenuBarVolume: Bool {
        get { defaults.bool(forKey: Key.showsMenuBarVolume) }
        set { defaults.set(newValue, forKey: Key.showsMenuBarVolume) }
    }

    public var showsMenuBarDeviceNames: Bool {
        get { defaults.bool(forKey: Key.showsMenuBarDeviceNames) }
        set { defaults.set(newValue, forKey: Key.showsMenuBarDeviceNames) }
    }

    public var appLanguage: AppLanguage {
        get {
            defaults.string(forKey: Key.appLanguage).flatMap(AppLanguage.init(rawValue:)) ?? .system
        }
        set { defaults.set(newValue.rawValue, forKey: Key.appLanguage) }
    }

    /// Whether the menu bar icon pulses while the active microphone is muted.
    public var pulsesMutedMicrophone: Bool {
        get { defaults.object(forKey: Key.pulsesMutedMicrophone) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.pulsesMutedMicrophone) }
    }

    /// Whether the menu bar icon turns red while automatic switching is off.
    public var redIconWhenManual: Bool {
        get { defaults.bool(forKey: Key.redIconWhenManual) }
        set { defaults.set(newValue, forKey: Key.redIconWhenManual) }
    }

    /// Whether the app writes what it sees and does to a local log file.
    public var keepsDebugLog: Bool {
        get { defaults.bool(forKey: Key.keepsDebugLog) }
        set { defaults.set(newValue, forKey: Key.keepsDebugLog) }
    }

    /// Seeds the current version on a fresh install before `remember` runs, so
    /// only upgrades show the panel's update row.
    public func recordLaunchVersion(_ version: String) {
        guard !version.isEmpty,
              defaults.string(forKey: Key.acknowledgedVersion) == nil,
              knownDevices.isEmpty,
              !defaults.bool(forKey: Key.virtualDefaults) else { return }
        defaults.set(version, forKey: Key.acknowledgedVersion)
    }

    /// Returns `currentVersion` when the user upgraded from an earlier build
    /// and has not yet opened the release notes or dismissed the row.
    public func unacknowledgedUpdateVersion(for currentVersion: String) -> String? {
        guard !currentVersion.isEmpty else { return nil }
        guard let acknowledged = defaults.string(forKey: Key.acknowledgedVersion) else {
            return currentVersion
        }
        return currentVersion.compare(acknowledged, options: .numeric) == .orderedDescending
            ? currentVersion
            : nil
    }

    public func acknowledgeVersion(_ version: String) {
        guard !version.isEmpty else { return }
        defaults.set(version, forKey: Key.acknowledgedVersion)
    }

    /// Microphones this app muted and has not restored yet, by UID: the input
    /// volume to restore, or `mutedByProperty`. Persisted so a crash or an
    /// unplugged microphone never leaves one silently muted.
    public var appliedMicrophoneMutes: [String: Double] {
        get {
            defaults.dictionary(forKey: Key.appliedMicrophoneMutes)
                as? [String: Double] ?? [:]
        }
        set { defaults.set(newValue, forKey: Key.appliedMicrophoneMutes) }
    }

    public func category(for device: AudioDevice) -> OutputCategory {
        if device.isTransientAirPlay { return .speaker }
        let categories = defaults.dictionary(forKey: Key.categories)
            as? [String: String] ?? [:]
        if let raw = categories[device.uid],
           let category = OutputCategory(rawValue: raw) {
            return category
        }
        // Ahead of the device's own claim, because a speakerphone has no
        // terminal type of its own and may describe itself as headphones.
        if HeadphoneDetection.isKnownSpeaker(device.name) {
            return .speaker
        }
        if let declared = device.declaredCategory {
            return declared
        }
        return HeadphoneDetection.isHeadphone(device.name)
            ? .headphone
            : .speaker
    }

    public func setCategory(
        _ category: OutputCategory,
        for device: AudioDevice
    ) {
        guard !device.isTransientAirPlay else { return }
        var categories = defaults.dictionary(forKey: Key.categories)
            as? [String: String] ?? [:]
        categories[device.uid] = category.rawValue
        defaults.set(categories, forKey: Key.categories)
    }

    public func isNeverUse(_ device: AudioDevice) -> Bool {
        migrateLegacyNeverUseIfNeeded()
        return defaults.stringArray(forKey: neverUseKey(for: device.role))?
            .contains(device.uid) == true
    }

    public func setNeverUse(_ device: AudioDevice, _ value: Bool) {
        guard !device.isTransientAirPlay else { return }
        migrateLegacyNeverUseIfNeeded()
        let key = neverUseKey(for: device.role)
        var uids = defaults.stringArray(forKey: key) ?? []
        if value {
            if !uids.contains(device.uid) { uids.append(device.uid) }
        } else {
            uids.removeAll { $0 == device.uid }
        }
        defaults.set(uids, forKey: key)
    }

    public func isHidden(_ device: AudioDevice) -> Bool {
        defaults.stringArray(forKey: hiddenKey(for: device))?
            .contains(device.uid) == true
    }

    public func isHidden(_ device: AudioDevice, in category: OutputCategory) -> Bool {
        defaults.stringArray(forKey: hiddenKey(for: category))?
            .contains(device.uid) == true
    }

    public func hide(_ device: AudioDevice) {
        guard !device.isTransientAirPlay else { return }
        add(device.uid, to: hiddenKey(for: device))
    }

    public func hide(_ device: AudioDevice, in category: OutputCategory) {
        guard !device.isTransientAirPlay else { return }
        add(device.uid, to: hiddenKey(for: category))
    }

    public func unhide(_ device: AudioDevice) {
        remove(device.uid, from: hiddenKey(for: device))
    }

    public func unhide(_ device: AudioDevice, from category: OutputCategory) {
        remove(device.uid, from: hiddenKey(for: category))
    }

    public func sorted(_ devices: [AudioDevice], role: DeviceRole) -> [AudioDevice] {
        sorted(devices, key: priorityKey(role: role, category: nil))
    }

    public func sorted(_ devices: [AudioDevice], category: OutputCategory) -> [AudioDevice] {
        sorted(devices, key: priorityKey(role: .output, category: category))
    }

    /// Microphones in the order kept for `output`, the category of the device
    /// playing. A nil category, or the setting off, means the original order.
    public func sorted(
        _ devices: [AudioDevice],
        microphonesFor output: OutputCategory?
    ) -> [AudioDevice] {
        sorted(devices, key: priorityKey(role: .input, category: output))
    }

    public func savePriorities(
        _ devices: [AudioDevice],
        microphonesFor output: OutputCategory?
    ) {
        savePriorities(devices, key: priorityKey(role: .input, category: output))
    }

    public func savePriorities(
        _ devices: [AudioDevice],
        role: DeviceRole
    ) {
        savePriorities(devices, key: priorityKey(role: role, category: nil))
    }

    public func savePriorities(
        _ devices: [AudioDevice],
        category: OutputCategory
    ) {
        savePriorities(devices, key: priorityKey(role: .output, category: category))
    }

    public func firstSelectable(
        in devices: [AudioDevice],
        isUsable: (AudioDevice) -> Bool
    ) -> AudioDevice? {
        devices.first { device in
            return device.isConnected
                && !isHidden(device)
                && !isNeverUse(device)
                && isUsable(device)
        }
    }

    public static func mergeVisibleOrder(
        _ visible: [String],
        into stored: [String]
    ) -> [String] {
        let visible = visible.uniqued()
        let visibleSet = Set(visible)
        var remaining = visible.makeIterator()
        var merged = stored.compactMap { uid in
            visibleSet.contains(uid) ? remaining.next() : uid
        }
        merged.append(contentsOf: IteratorSequence(remaining))
        return merged.uniqued()
    }

    /// Hides a monitor or TV the first time it is seen, and records that it
    /// has been dealt with. Deciding once is what makes showing one by hand
    /// permanent: a later sighting must never hide it again. The record is kept
    /// even when the preference is off, so turning the preference on applies to
    /// genuinely new devices rather than retroactively.
    ///
    /// Hidden in both output categories, matching the app's single Hide
    /// command: a later category move must not surface a device the user
    /// never asked to see.
    private func applyDisplayDefaultIfNeeded(_ device: AudioDevice) {
        guard device.isDisplayOutput else { return }
        var applied = defaults.stringArray(forKey: Key.displayDefaultsApplied) ?? []
        guard !applied.contains(device.uid) else { return }
        applied.append(device.uid)
        defaults.set(applied, forKey: Key.displayDefaultsApplied)
        if hideNewDisplayOutputs {
            hide(device, in: .speaker)
            hide(device, in: .headphone)
        }
    }

    private func saveKnownDevices(_ devices: [StoredDevice]) {
        if let data = try? JSONEncoder().encode(devices) {
            defaults.set(data, forKey: Key.knownDevices)
        }
    }

    private func migrateLegacyBundleIfNeeded(from legacy: [String: Any]?) {
        guard let legacy,
              !defaults.bool(forKey: Key.bundleMigration) else {
            return
        }
        for key in Self.legacyBundleKeys
        where defaults.object(forKey: key) == nil {
            if let value = legacy[key] {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: Key.bundleMigration)
    }

    private func migrateLegacyNeverUseIfNeeded() {
        let hasLegacyValues = defaults.object(forKey: Key.legacyNeverUse) != nil
        guard hasLegacyValues
                || !defaults.bool(forKey: Key.neverUseMigration) else {
            return
        }
        let legacy = defaults.stringArray(forKey: Key.legacyNeverUse) ?? []
        for key in [Key.neverUseInputs, Key.neverUseOutputs] {
            let existing = defaults.stringArray(forKey: key) ?? []
            defaults.set((existing + legacy).uniqued(), forKey: key)
        }
        defaults.removeObject(forKey: Key.legacyNeverUse)
        defaults.set(true, forKey: Key.neverUseMigration)
    }

    private func neverUseKey(for role: DeviceRole) -> String {
        role == .input ? Key.neverUseInputs : Key.neverUseOutputs
    }

    private func hiddenKey(for device: AudioDevice) -> String {
        if device.role == .input { return Key.hiddenInputs }
        return hiddenKey(for: category(for: device))
    }

    private func hiddenKey(for category: OutputCategory) -> String {
        category == .speaker ? Key.hiddenSpeakers : Key.hiddenHeadphones
    }

    private func priorityKey(
        role: DeviceRole,
        category: OutputCategory?
    ) -> String {
        if role == .input {
            return category == .headphone && microphonesFollowOutput
                ? Key.headphoneMicrophonePriorities
                : Key.inputPriorities
        }
        return category == .headphone
            ? Key.headphonePriorities
            : Key.speakerPriorities
    }

    private func sorted(
        _ devices: [AudioDevice],
        key: String
    ) -> [AudioDevice] {
        let priorities = defaults.stringArray(forKey: key) ?? []
        // ponytail: device lists are tiny; index scans keep ordering obvious.
        return devices.enumerated()
            .sorted { left, right in
                if left.element.isTransientAirPlay != right.element.isTransientAirPlay {
                    return left.element.isTransientAirPlay
                }
                let lhs = priorities.firstIndex(of: left.element.uid) ?? .max
                let rhs = priorities.firstIndex(of: right.element.uid) ?? .max
                return lhs == rhs ? left.offset < right.offset : lhs < rhs
            }
            .map(\.element)
    }

    private func savePriorities(_ devices: [AudioDevice], key: String) {
        let visible = devices.filter { !$0.isTransientAirPlay }.map(\.uid)
        let stored = defaults.stringArray(forKey: key) ?? []
        defaults.set(
            Self.mergeVisibleOrder(visible, into: stored),
            forKey: key
        )
        if needsInitialPrioritySeed {
            defaults.set(true, forKey: Key.initialPrioritiesSeeded)
        }
    }

    private func add(_ uid: String, to key: String) {
        var values = defaults.stringArray(forKey: key) ?? []
        if !values.contains(uid) {
            values.append(uid)
            defaults.set(values, forKey: key)
        }
    }

    private func remove(_ uid: String, from key: String) {
        var values = defaults.stringArray(forKey: key) ?? []
        values.removeAll { $0 == uid }
        defaults.set(values, forKey: key)
    }
}

/// A named set of the priority orders and whether automatic switching is on.
/// Everything else, like hiding, Never Auto-Select and categories, is shared.
public struct PriorityProfile: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var speakers: [String]
    public var headphones: [String]
    public var microphones: [String]
    /// Nil until microphones following the output has been turned on.
    public var microphonesWithHeadphones: [String]?
    public var isManual: Bool
}

extension PriorityStore {
    /// Every profile, the active one holding the lists in use right now. The
    /// setup from before profiles existed becomes the first one, Default.
    public var profiles: [PriorityProfile] {
        var stored = storedProfiles
        if stored.isEmpty {
            stored = [currentLists(id: UUID(), name: "Default")]
            saveProfiles(stored, active: stored[0].id)
        }
        let active = activeProfileID
        return stored.map { $0.id == active ? currentLists(id: $0.id, name: $0.name) : $0 }
    }

    public var activeProfileID: UUID? {
        if let raw = defaults.string(forKey: Key.activePriorityProfile),
           let id = UUID(uuidString: raw),
           storedProfiles.contains(where: { $0.id == id }) {
            return id
        }
        return storedProfiles.first?.id
    }

    /// The profile active when a Focus applied another, to return to when it
    /// ends.
    public var profileBeforeFocus: UUID? {
        get { defaults.string(forKey: Key.profileBeforeFocus).flatMap(UUID.init) }
        set { defaults.set(newValue?.uuidString, forKey: Key.profileBeforeFocus) }
    }

    /// Adds a copy of the lists in use under a name no other profile has.
    @discardableResult
    public func addProfile(named name: String) -> PriorityProfile {
        let all = profiles
        let added = currentLists(id: UUID(), name: Self.uniqueName(name, among: all))
        saveProfiles(all + [added], active: activeProfileID)
        return added
    }

    /// A blank name keeps the current one.
    public func renameProfile(_ id: UUID, to name: String) {
        var all = profiles
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let index = all.firstIndex(where: { $0.id == id }) else { return }
        all[index].name = Self.uniqueName(name, among: all.filter { $0.id != id })
        saveProfiles(all, active: activeProfileID)
    }

    /// Makes `id` the active profile, keeping the outgoing one's lists, and
    /// returns whether anything changed.
    @discardableResult
    public func loadProfile(_ id: UUID) -> Bool {
        let all = profiles
        guard id != activeProfileID,
              let target = all.first(where: { $0.id == id }) else { return false }
        saveProfiles(all, active: id)
        useLists(of: target)
        return true
    }

    /// Removes a profile, never the last one. Deleting the active profile
    /// moves to the first remaining one without saving into the deleted one.
    /// Returns whether the lists in use changed.
    @discardableResult
    public func deleteProfile(_ id: UUID) -> Bool {
        let all = profiles
        guard all.count > 1, all.contains(where: { $0.id == id }) else { return false }
        let remaining = all.filter { $0.id != id }
        guard id == activeProfileID else {
            saveProfiles(remaining, active: activeProfileID)
            return false
        }
        saveProfiles(remaining, active: remaining[0].id)
        useLists(of: remaining[0])
        return true
    }

    /// What a Focus filter should apply when its Focus turns on, with
    /// `requested` set, or off, with it nil, and which profile to come back
    /// to afterwards. A second Focus keeps the profile from before the first.
    public static func focusChange(
        requested: UUID?,
        active: UUID?,
        before: UUID?,
        existing: [UUID]
    ) -> (apply: UUID?, before: UUID?) {
        guard let requested else {
            let back = before.flatMap { existing.contains($0) ? $0 : nil }
            return (back == active ? nil : back, nil)
        }
        guard existing.contains(requested) else { return (nil, before) }
        return (requested == active ? nil : requested, before ?? active)
    }

    private var storedProfiles: [PriorityProfile] {
        defaults.data(forKey: Key.priorityProfiles).flatMap {
            try? JSONDecoder().decode([PriorityProfile].self, from: $0)
        } ?? []
    }

    private func saveProfiles(_ profiles: [PriorityProfile], active: UUID?) {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Key.priorityProfiles)
        }
        defaults.set(active?.uuidString, forKey: Key.activePriorityProfile)
    }

    private func currentLists(id: UUID, name: String) -> PriorityProfile {
        PriorityProfile(
            id: id,
            name: name,
            speakers: defaults.stringArray(forKey: Key.speakerPriorities) ?? [],
            headphones: defaults.stringArray(forKey: Key.headphonePriorities) ?? [],
            microphones: defaults.stringArray(forKey: Key.inputPriorities) ?? [],
            microphonesWithHeadphones: defaults.stringArray(
                forKey: Key.headphoneMicrophonePriorities
            ),
            isManual: isManualMode
        )
    }

    private func useLists(of profile: PriorityProfile) {
        defaults.set(profile.speakers, forKey: Key.speakerPriorities)
        defaults.set(profile.headphones, forKey: Key.headphonePriorities)
        defaults.set(profile.microphones, forKey: Key.inputPriorities)
        // A profile made before the headphone order existed starts from its
        // own microphone order, as turning the setting on does.
        defaults.set(
            profile.microphonesWithHeadphones ?? profile.microphones,
            forKey: Key.headphoneMicrophonePriorities
        )
        isManualMode = profile.isManual
    }

    /// Forgetting a device removes it from every profile, not only the lists in
    /// use. Profiles never drop a device on their own.
    private func removeFromProfiles(_ uid: String, role: DeviceRole) {
        let stored = storedProfiles
        guard !stored.isEmpty else { return }
        let stripped = stored.map { profile in
            var profile = profile
            if role == .input {
                profile.microphones.removeAll { $0 == uid }
                profile.microphonesWithHeadphones?.removeAll { $0 == uid }
            } else {
                profile.speakers.removeAll { $0 == uid }
                profile.headphones.removeAll { $0 == uid }
            }
            return profile
        }
        saveProfiles(stripped, active: activeProfileID)
    }

    /// `name` trimmed, or "Profile" when empty, with a number added when
    /// another profile already uses it.
    static func uniqueName(_ name: String, among others: [PriorityProfile]) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Profile" : trimmed
        let taken = Set(others.map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)".lowercased()) { number += 1 }
        return "\(base) \(number)"
    }
}

private extension Sequence where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
