import Foundation

/// The parts of a wired device UID that can be compared across reconnects.
/// Parsing alone doesn't prove that a USB UID contains a location rather than
/// a hexadecimal serial number. The live device must confirm that separately.
struct PortIdentity {
    let family: String
    let port: String
    let endpoint: String
    var usbLocation: UInt32?
    var isAirPlayScreen = false

    init?(_ uid: String) {
        let parts = uid.components(separatedBy: ":")
        if parts.count == 5, parts[0] == "AppleUSBAudioEngine" {
            let location = parts[3]
            let streams = parts[4].components(separatedBy: ",")
            guard !parts[1].isEmpty, !parts[2].isEmpty,
                  (1...8).contains(location.count), location.allSatisfy(\.isHexDigit),
                  let address = UInt32(location, radix: 16), address != 0,
                  streams.allSatisfy({ UInt32($0) != nil }) else { return nil }
            family = parts.prefix(3).joined(separator: ":")
            port = location
            endpoint = parts[4]
            usbLocation = address
        } else if uid.hasSuffix("-screen") {
            let withoutScreen = uid.dropLast("-screen".count)
            guard let split = withoutScreen.lastIndex(of: "-") else { return nil }
            let rawMAC = withoutScreen[..<split]
            let session = withoutScreen[withoutScreen.index(after: split)...]
            guard !session.isEmpty,
                  session.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  UInt64(session) != nil,
                  let mac = Self.canonicalMAC(rawMAC) else { return nil }
            family = "\(mac)-screen"
            port = uid
            endpoint = ""
            isAirPlayScreen = true
        } else {
            let parts = uid.components(separatedBy: "_")
            guard (1...2).contains(parts.count), parts[0].count == 36,
                  parts[0] != "00000000-0000-0000-0000-000000000000",
                  let uuid = UUID(uuidString: parts[0]) else { return nil }
            if parts.count == 2 {
                guard parts[1].count == 8, parts[1].allSatisfy(\.isHexDigit) else { return nil }
            }
            family = uuid.uuidString
            port = uid
            endpoint = ""
        }
    }

    private static func canonicalMAC(_ text: Substring) -> String? {
        let separator: Character = text.contains(":") ? ":" : "-"
        let parts = text.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == 6,
              parts.allSatisfy({ $0.count == 2 && $0.utf8.allSatisfy(Self.isASCIIHex) }) else {
            return nil
        }
        let joined = parts.joined().uppercased()
        return joined == "000000000000" ? nil : joined
    }

    private static func isASCIIHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }
}
