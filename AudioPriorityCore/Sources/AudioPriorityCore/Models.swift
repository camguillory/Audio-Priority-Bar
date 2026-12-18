import Foundation

public enum DeviceRole: String, Codable, CaseIterable, Sendable {
    case input
    case output
}

public enum OutputCategory: String, Codable, CaseIterable, Sendable {
    case speaker
    case headphone
}

/// Which devices the menu bar icon shows.
public enum MenuBarDevices: String, CaseIterable, Sendable {
    case outputOnly
    /// The microphone, then the output.
    case both
    case bothLabeled
}

public enum AppLanguage: String, CaseIterable, Equatable, Sendable {
    case system
    case en
    case fr
    case zhHans = "zh-Hans"
}

public enum LinkState: Equatable, Sendable {
    case up
    case down
    case unknown
    case monitoringUnavailable
    /// The dongle is being asked and has not answered yet. Bounded by the
    /// query timeout, so it never persists.
    case checking
}

public struct AudioDevice: Identifiable, Equatable, Hashable, Sendable {
    public let platformID: UInt32
    public let uid: String
    public let name: String
    public let role: DeviceRole
    public var isConnected: Bool
    /// Software routing device (Krisp, Zoom, a Multi-Output Device) rather than
    /// a physical endpoint.
    public var isVirtual: Bool
    /// What the device says it is, from its audio terminal type. `nil` when it
    /// declares nothing usable, as aggregate and HDMI devices do.
    public var declaredCategory: OutputCategory?
    /// A monitor or TV reached over a video cable, from its transport type.
    public var isDisplayOutput = false
    /// CoreAudio's `kAudioDeviceTransportType*` value, used to pick an icon.
    /// Zero when unknown, as it is for a disconnected device.
    public var transportType: UInt32 = 0
    public var isAirPlay: Bool { transportType == 0x6169_7270 } // 'airp'
    public var isAirPlayScreen: Bool { PortIdentity(uid)?.isAirPlayScreen == true }
    public var isTransientAirPlay: Bool { isAirPlay && !isAirPlayScreen }
    /// True for a confirmed serial-less USB port identity, nil when its
    /// hardware descriptor is still unavailable, false for a stable UID.
    public var usesUSBLocation: Bool? = false

    public var hasUnresolvedUSBIdentity: Bool { usesUSBLocation == nil }

    public var possibleUSBLocation: UInt32? { PortIdentity(uid)?.usbLocation }

    public var id: String { roleIdentifier }
    public var roleIdentifier: String { "\(role.rawValue):\(uid)" }
    public var pairingKey: String { Self.pairingKey(of: uid) }

    public static func pairingKey(of uid: String) -> String {
        guard uid.hasPrefix("AppleUSBAudioEngine:"),
              uid.split(
                  separator: ":",
                  omittingEmptySubsequences: false
              ).count >= 5,
              let separator = uid.lastIndex(of: ":") else {
            return uid
        }
        let suffix = uid[uid.index(after: separator)...]
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
            ? String(uid[..<separator])
            : uid
    }

    /// Whether `other` is the other half of the same physical device: a USB
    /// headset's numbered UIDs, or a Bluetooth headset's `:input` and
    /// `:output`, which `pairingKey` keeps apart so selecting AirPods never
    /// pulls in their microphone.
    public func isSameDevice(as other: AudioDevice) -> Bool {
        func hardwareKey(_ device: AudioDevice) -> String {
            for suffix in [":input", ":output"] where device.uid.hasSuffix(suffix) {
                return String(device.uid.dropLast(suffix.count))
            }
            return device.pairingKey
        }
        return hardwareKey(self) == hardwareKey(other)
    }

    public init(
        platformID: UInt32,
        uid: String,
        name: String,
        role: DeviceRole,
        isConnected: Bool = true,
        isVirtual: Bool = false,
        declaredCategory: OutputCategory? = nil,
        isDisplayOutput: Bool = false,
        transportType: UInt32 = 0
    ) {
        self.platformID = platformID
        self.uid = uid
        self.name = name
        self.role = role
        self.isConnected = isConnected
        self.isVirtual = isVirtual
        self.declaredCategory = declaredCategory
        self.isDisplayOutput = isDisplayOutput
        self.transportType = transportType
    }

}

public struct StoredDevice: Codable, Equatable, Sendable {
    public let uid: String
    public let name: String
    public let isInput: Bool
    public var lastSeen: Date
    /// Remembered so a disconnected row keeps the category the hardware
    /// declared. Optional, so settings written before this shipped still
    /// decode.
    public var declaredCategory: OutputCategory?

    /// Nil in preferences written before port-dependent UIDs were recognized.
    var followsPortChanges: Bool?
    /// Previous UIDs still used by saved Shortcuts.
    var previousUIDs: [String]?

    public var role: DeviceRole { isInput ? .input : .output }

    public init(
        uid: String,
        name: String,
        isInput: Bool,
        lastSeen: Date,
        declaredCategory: OutputCategory? = nil
    ) {
        self.uid = uid
        self.name = name
        self.isInput = isInput
        self.lastSeen = lastSeen
        self.declaredCategory = declaredCategory
    }

    public init(device: AudioDevice, lastSeen: Date) {
        self.init(
            uid: device.uid,
            name: device.name,
            isInput: device.role == .input,
            lastSeen: lastSeen,
            declaredCategory: device.declaredCategory
        )
        followsPortChanges = device.isDisplayOutput || device.isAirPlayScreen ? true : device.usesUSBLocation
    }

    public func disconnectedDevice() -> AudioDevice {
        AudioDevice(
            platformID: 0,
            uid: uid,
            name: name,
            role: role,
            isConnected: false,
            declaredCategory: declaredCategory,
            transportType: PortIdentity(uid)?.isAirPlayScreen == true ? 0x6169_7270 : 0
        )
    }

    public func relativeLastSeen(to now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince(lastSeen)
        return switch seconds {
        case ..<60: "now"
        case ..<3_600: "\(Int(seconds / 60))m ago"
        case ..<86_400: "\(Int(seconds / 3_600))h ago"
        case ..<604_800: "\(Int(seconds / 86_400))d ago"
        case ..<2_592_000: "\(Int(seconds / 604_800))w ago"
        default: "\(Int(seconds / 2_592_000))mo ago"
        }
    }
}
