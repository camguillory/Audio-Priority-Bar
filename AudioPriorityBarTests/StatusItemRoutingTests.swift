import AppKit
import AudioPriorityCore
import KeyboardShortcuts
import SwiftUI
import Testing
@testable import AudioPriorityBar

@Test
@MainActor
func theDefaultMuteShortcutReadsOptionShiftMOnTheCurrentLayout() {
    #expect(KeyboardShortcuts.Shortcut.optionShiftM?.description == "⌥⇧M")
}

@Test
func statusItemRoutesMouseAndAccessibilityEvents() {
    #expect(ClickRouting.action(for: .leftMouseUp) == .togglePanel)
    #expect(ClickRouting.action(for: .rightMouseUp) == .showMenu)
    #expect(ClickRouting.action(
        for: .leftMouseUp,
        modifiers: .control
    ) == .showMenu)
    #expect(ClickRouting.action(for: .leftMouseDown) == .togglePanel)
}

@Test
func optionClickTogglesMute() {
    #expect(ClickRouting.action(for: .leftMouseUp, modifiers: .option) == .toggleMute)
    #expect(ClickRouting.action(
        for: .leftMouseUp,
        modifiers: [.option, .control]
    ) == .showMenu)
    #expect(ClickRouting.action(for: .rightMouseUp, modifiers: .option) == .showMenu)
}

@Test
func arrowKeysWalkThePanelRowsAndStopAtTheEnds() {
    let rows = ["speakers", "headset", "mic"]
    #expect(PanelKeyboard.step(from: nil, in: rows, down: true) == "speakers")
    #expect(PanelKeyboard.step(from: nil, in: rows, down: false) == "mic")
    #expect(PanelKeyboard.step(from: "speakers", in: rows, down: true) == "headset")
    #expect(PanelKeyboard.step(from: "headset", in: rows, down: false) == "speakers")
    #expect(PanelKeyboard.step(from: "mic", in: rows, down: true) == "mic")
    #expect(PanelKeyboard.step(from: "speakers", in: rows, down: false) == "speakers")
    // A row that disconnected starts the walk over.
    #expect(PanelKeyboard.step(from: "gone", in: rows, down: true) == "speakers")
    #expect(PanelKeyboard.step(from: nil, in: [String](), down: true) == nil)
}

@Test
func statusItemSuppressionIsConsumeOnceAndExpires() {
    #expect(ClickRouting.shouldSuppressOpen(suppressedAt: 10, now: 10.5))
    #expect(!ClickRouting.shouldSuppressOpen(suppressedAt: 10, now: 12))
    #expect(!ClickRouting.shouldSuppressOpen(suppressedAt: nil, now: 10))
}

@Test
func noticesAndThePanelSitCenteredUnderTheStatusItemInsideTheScreen() {
    let visible = NSRect(x: 0, y: 0, width: 1000, height: 800)
    let size = NSSize(width: 200, height: 40)
    #expect(PanelPlacement.origin(
        buttonRect: NSRect(x: 500, y: 800, width: 20, height: 24),
        size: size,
        visibleFrame: visible
    ) == NSPoint(x: 410, y: 756))
    // Near the right edge the window stays 4 points inside the screen.
    #expect(PanelPlacement.origin(
        buttonRect: NSRect(x: 980, y: 800, width: 20, height: 24),
        size: size,
        visibleFrame: visible
    ).x == 796)
}

@Test
func aProfileNoticeNamesTheProfileFirst() {
    let speakers = output(1, "speakers", "Desk Speakers")
    let notice = NoticeContent.applied(profile: "Desk", devices: [speakers]) { _ in "hifispeaker" }
    #expect(notice == NoticeContent(
        lines: [
            .init(id: "profile:Desk", icon: "rectangle.stack", text: "Desk"),
            .init(id: speakers.roleIdentifier, icon: "hifispeaker", text: "Desk Speakers"),
        ],
        announcement: "Profile: Desk, Output: Desk Speakers"
    ))
    // Devices already in place still show which profile is now in use.
    #expect(NoticeContent.applied(profile: "Desk", devices: []) { _ in "" }.lines
        == [.init(id: "profile:Desk", icon: "rectangle.stack", text: "Desk")])
}

@Test
func aHeadsetSwitchingBothHalvesReadsAsOneDevice() {
    let jabraOut = output(1, "AppleUSBAudioEngine:Jabra:Link 380:SER01:1", "Jabra Link 380")
    let jabraIn = input(2, "AppleUSBAudioEngine:Jabra:Link 380:SER01:2", "Jabra Link 380")
    let mic = input(3, "builtin", "MacBook Pro Microphone")
    func notice(_ devices: [AudioDevice]) -> NoticeContent {
        NoticeContent.switched(to: devices) { $0.role == .input ? "mic" : "headphones" }
    }
    #expect(notice([jabraOut]) == NoticeContent(
        lines: [.init(id: jabraOut.roleIdentifier, icon: "headphones", text: "Jabra Link 380")],
        announcement: "Output: Jabra Link 380"
    ))
    #expect(notice([jabraOut, jabraIn]) == NoticeContent(
        lines: [.init(id: jabraOut.pairingKey, icon: "headphones", text: "Jabra Link 380")],
        announcement: "Output and microphone: Jabra Link 380"
    ))
    // The icons carry the role on screen; VoiceOver still hears it spoken.
    #expect(notice([jabraOut, mic]) == NoticeContent(
        lines: [
            .init(id: jabraOut.roleIdentifier, icon: "headphones", text: "Jabra Link 380"),
            .init(id: mic.roleIdentifier, icon: "mic", text: "MacBook Pro Microphone"),
        ],
        announcement: "Output: Jabra Link 380, Microphone: MacBook Pro Microphone"
    ))
}

@Test
func noticeGroupsByDeviceIdentityEvenWhenUnrelatedDevicesShareAnAlias() {
    let speakers = output(1, "speaker-uid", "Desk Speakers")
    let mic = input(2, "mic-uid", "USB Mic")
    let sameAlias = NoticeContent.switched(
        to: [speakers, mic],
        displayName: { _ in "Desk" },
        icon: { $0.role == .input ? "mic" : "hifispeaker" }
    )
    #expect(sameAlias.lines.count == 2)
    #expect(sameAlias.lines[0].id != sameAlias.lines[1].id)
    #expect(sameAlias.announcement == "Output: Desk, Microphone: Desk")

    // A profile and a device sharing the same name also keep distinct row IDs.
    let profileNotice = NoticeContent.applied(
        profile: "Desk",
        devices: [speakers],
        displayName: { _ in "Desk" },
        icon: { _ in "hifispeaker" }
    )
    #expect(profileNotice.lines.count == 2)
    #expect(profileNotice.lines[0].id != profileNotice.lines[1].id)

    // Two halves of the same headset with different aliases stay separate.
    let jabraOut = output(3, "AppleUSBAudioEngine:Jabra:Link 380:SER02:1", "Jabra Link 380")
    let jabraIn = input(4, "AppleUSBAudioEngine:Jabra:Link 380:SER02:2", "Jabra Link 380")
    let splitAliases = NoticeContent.switched(
        to: [jabraOut, jabraIn],
        displayName: { $0.role == .input ? "Work Mic" : "Work Headset" },
        icon: { $0.role == .input ? "mic" : "headphones" }
    )
    #expect(splitAliases.lines.count == 2)
    #expect(splitAliases.announcement == "Output: Work Headset, Microphone: Work Mic")
}

@Test
func aDeviceIsBeingPickedOnlyWhileControlCenterOrSystemSettingsIsInUse() {
    func window(pid: pid_t, layer: Int) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer]
    }
    // Observed on macOS 26: Control Center's menu bar items sit at the status
    // layer, 25, and the open Sound menu adds a 458x1067 window at layer 23.
    // An app using the microphone, even in full screen, adds nothing.
    let menuBar = [window(pid: 400, layer: 25), window(pid: 400, layer: 25)]
    let soundMenu = window(pid: 400, layer: 23)
    let otherApp = window(pid: 900, layer: 23)
    func picking(_ windows: [[String: Any]], frontmost: String? = "com.todesktop.cursor") -> Bool {
        SystemSoundPicker.isInUse(
            windows: windows,
            controlCenterPIDs: [400],
            frontmostBundleID: frontmost
        )
    }
    #expect(!picking(menuBar + [otherApp]))
    #expect(picking(menuBar + [soundMenu]))
    #expect(picking(menuBar, frontmost: "com.apple.systempreferences"))
}

@Test
func aDismissedMutedReminderStaysHiddenUntilItStopsApplying() {
    var reminder = MutedReminderState()
    var shows: [Bool] = []
    shows.append(reminder.update(applies: true))
    reminder.dismiss()
    shows.append(reminder.update(applies: true))
    // Unmuting or the recording ending clears the dismissal.
    shows.append(reminder.update(applies: false))
    shows.append(reminder.update(applies: true))
    #expect(shows == [true, false, false, true])
}

@Test
func aSwitchNoticeOutranksTheMutedReminderButNeverCoversThePanel() {
    let notice = NoticeContent(
        lines: [.init(icon: "airpodspro", text: "AirPods Pro")],
        announcement: "Output: AirPods Pro"
    )
    #expect(NoticeContent.current(
        switchNotice: notice, mutedReminder: .mutedWhileRecording, isSuppressed: false
    ) == notice)
    #expect(NoticeContent.current(
        switchNotice: nil, mutedReminder: .mutedWhileRecording, isSuppressed: false
    ) == .mutedWhileRecording)
    #expect(NoticeContent.current(
        switchNotice: notice, mutedReminder: .mutedWhileRecording, isSuppressed: true
    ) == nil)
}

@Test
func theMutedIconFollowsTheMenuBarAppearanceAndKeepsTheMicrophoneRed() throws {
    let size = NSSize(width: 2, height: 1)
    let glyphs = NSImage(size: size, flipped: false) { _ in
        NSColor.black.set()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        return true
    }
    let microphone = NSImage(size: size, flipped: false) { _ in
        NSColor.red.set()
        NSRect(x: 1, y: 0, width: 1, height: 1).fill()
        return true
    }
    let muted = StatusItemController.colored(glyphs, background: nil, microphone: microphone)

    func pixels(in appearance: NSAppearance.Name) throws -> (NSColor, NSColor) {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            muted.draw(in: NSRect(origin: .zero, size: size))
        }
        NSGraphicsContext.restoreGraphicsState()
        return try (#require(rep.colorAt(x: 0, y: 0)), #require(rep.colorAt(x: 1, y: 0)))
    }

    let (darkGlyph, darkMicrophone) = try pixels(in: .darkAqua)
    #expect(darkGlyph.brightnessComponent > 0.5)
    #expect(darkMicrophone.redComponent > 0.9 && darkMicrophone.greenComponent < 0.3)
    let (lightGlyph, _) = try pixels(in: .aqua)
    #expect(lightGlyph.brightnessComponent < 0.5)
}

@Test
func theRedBackgroundDrawsTheGlyphsWhiteAndStaysInsideTheOutline() throws {
    let size = NSSize(width: 20, height: 10)
    let glyphs = NSImage(size: size, flipped: false) { _ in
        NSColor.black.set()
        NSRect(x: 9, y: 4, width: 2, height: 2).fill()
        return true
    }
    let icon = StatusItemController.colored(glyphs, background: .systemRed, microphone: nil)
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 10,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
        icon.draw(in: NSRect(origin: .zero, size: size))
    }
    NSGraphicsContext.restoreGraphicsState()
    let glyph = try #require(rep.colorAt(x: 10, y: 5))
    let background = try #require(rep.colorAt(x: 5, y: 5))
    // The outline is drawn a point in from each side, so the column
    // outside it stays clear.
    let outside = try #require(rep.colorAt(x: 0, y: 5))
    #expect(glyph.brightnessComponent > 0.5 && glyph.greenComponent > 0.5)
    #expect(background.redComponent > 0.8 && background.greenComponent < 0.4)
    #expect(outside.alphaComponent < 0.1)
}

@Test
@MainActor
func theRedReminderKeepsTheIconWidthWhenSwitchingTurnsOff() throws {
    let audio = FakeAudio()
    audio.catalog = [output(1, "speaker")]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    model.setRedIconWhenManual(true)

    func width() throws -> CGFloat {
        try #require(ImageRenderer(content: StatusLabel(model: model)).nsImage).size.width
    }
    let automatic = try width()
    model.setManualMode(true)

    #expect(try width() == automatic)
}

@Test
@MainActor
func volumeWavesDoNotWidenAnOutputWithoutVolumeControl() throws {
    let audio = FakeAudio()
    audio.catalog = [AudioDevice(
        platformID: 1,
        uid: "display",
        name: "HDMI",
        role: .output,
        isDisplayOutput: true
    )]
    audio.defaults = [.output: 1]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    #expect(!model.isVolumeControllable)

    func width() throws -> CGFloat {
        try #require(ImageRenderer(content: StatusLabel(model: model)).nsImage).size.width
    }
    let withoutVolume = try width()
    model.setShowsMenuBarVolume(true)

    #expect(try width() == withoutVolume)
}

@Test
@MainActor
func volumeWavesKeepTheirWidthWhileAControllableOutputIsMuted() throws {
    let audio = FakeAudio()
    audio.catalog = [output(1, "airpods", "AirPods Pro")]
    audio.defaults = [.output: 1]
    audio.volume = 0.5
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()
    #expect(model.isVolumeControllable)

    func width() throws -> CGFloat {
        try #require(ImageRenderer(content: StatusLabel(model: model)).nsImage).size.width
    }
    let withoutVolume = try width()
    model.setShowsMenuBarVolume(true)
    let withVolume = try width()
    #expect(withVolume > withoutVolume)

    model.setOutputMuted(true)

    #expect(model.isActiveOutputMuted)
    #expect(try width() == withVolume)
}

@Test
@MainActor
func menuBarDeviceNamesAreOffByDefaultBoundedInPointsAndAlignMutedLayers() throws {
    let audio = FakeAudio()
    let speakers = output(1, "speaker-1", "Haut-parleurs du MacBook Pro de Camille")
    let mic = input(2, "mic-1", "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWW")
    audio.catalog = [speakers, mic]
    audio.defaults = [.output: speakers.platformID, .input: mic.platformID]
    let model = testModel(audio: audio, defaults: isolatedDefaults())
    model.start()

    #expect(!model.showsMenuBarDeviceNames)
    let iconOnlyWidth = try #require(
        ImageRenderer(content: StatusLabel(model: model, mode: .glyphs)).nsImage
    ).size.width

    model.setShowsMenuBarDeviceNames(true)
    model.setRedIconWhenManual(true)
    model.setManualMode(true)
    model.setMicrophoneMuted(true)

    for layout in [MenuBarDevices.outputOnly, .both, .bothLabeled] {
        model.setMenuBarDevices(layout)
        let glyphs = try #require(
            ImageRenderer(content: StatusLabel(model: model, mode: .glyphs)).nsImage
        )
        let micRed = try #require(
            ImageRenderer(content: StatusLabel(model: model, mode: .micRed)).nsImage
        )
        #expect(glyphs.size == micRed.size)
        #expect(glyphs.size.width > iconOnlyWidth)
        #expect(glyphs.size.width <= StatusLabel.maxRenderedWidth)
    }

    // Renaming to a CJK alias stays bounded and keeps both layers aligned.
    model.setMenuBarDevices(.both)
    model.setAlias("会议室桌面外接无线麦克风接收器测试名称", for: mic)
    model.setAlias("索尼降噪头戴式蓝牙耳机测试名称", for: speakers)
    let cjkGlyphs = try #require(
        ImageRenderer(content: StatusLabel(model: model, mode: .glyphs)).nsImage
    )
    let cjkMicRed = try #require(
        ImageRenderer(content: StatusLabel(model: model, mode: .micRed)).nsImage
    )
    #expect(cjkGlyphs.size == cjkMicRed.size)
    #expect(cjkGlyphs.size.width <= StatusLabel.maxRenderedWidth)
}

@Test
@MainActor
func appLanguageResolvesCompiledCatalogsFallsBackCleanlyAndNeverWritesAppleLanguages() throws {
    // Regional and unsupported fallback resolution.
    #expect(AppLocalization.resolvedCode(for: .system, preferredLocalizations: ["fr-CA"]) == "fr")
    #expect(AppLocalization.resolvedCode(for: .system, preferredLocalizations: ["zh-Hans-CN"]) == "zh-Hans")
    #expect(AppLocalization.resolvedCode(for: .system, preferredLocalizations: ["ja"]) == "en")
    #expect(AppLocalization.resolvedCode(for: .fr, preferredLocalizations: ["en"]) == "fr")
    #expect(AppLocalization.resolvedCode(for: .zhHans, preferredLocalizations: ["en"]) == "zh-Hans")

    // Compiled String Catalog tables live inside the app's own bundle.
    let appBundle = Bundle(for: StatusItemController.self)
    #expect(AppLocalization.text("Microphone muted", language: .en, in: appBundle) == "Microphone muted")
    #expect(AppLocalization.text("Microphone muted", language: .fr, in: appBundle) == "Micro coupé")
    #expect(AppLocalization.text("Microphone muted", language: .zhHans, in: appBundle) == "麦克风已静音")
    #expect(AppLocalization.text("Settings…", language: .fr, in: appBundle) == "Réglages…")
    #expect(AppLocalization.text("Settings…", language: .zhHans, in: appBundle) == "设置…")

    // Localized InfoPlist usage description is packaged for French and Simplified Chinese.
    let frInfo = try #require(appBundle.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
    let zhInfo = try #require(appBundle.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
    #expect(frInfo.localizedString(forKey: "NSBluetoothAlwaysUsageDescription", value: "", table: "InfoPlist").contains("Bluetooth"))
    #expect(zhInfo.localizedString(forKey: "NSBluetoothAlwaysUsageDescription", value: "", table: "InfoPlist").contains("蓝牙"))

    // Every compiled translation table stays in exact key parity across languages.
    let frPath = try #require(frInfo.path(forResource: "Localizable", ofType: "strings"))
    let zhPath = try #require(zhInfo.path(forResource: "Localizable", ofType: "strings"))
    let frStrings = try #require(NSDictionary(contentsOfFile: frPath) as? [String: String])
    let zhStrings = try #require(NSDictionary(contentsOfFile: zhPath) as? [String: String])
    #expect(Set(frStrings.keys) == Set(zhStrings.keys))
    #expect(frStrings["Toggle microphone mute"] == "Inverser la coupure du micro")
    #expect(zhStrings["Toggle microphone mute"] == "切换麦克风静音")

    // Relative last-seen dates localize natively via RelativeDateTimeFormatter.
    let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
    let threeDaysAgo = now.addingTimeInterval(-3 * 86_400)
    #expect(AppLocalization.relativeDate(threeDaysAgo, to: now, language: .en, in: appBundle).contains("ago"))
    #expect(AppLocalization.relativeDate(threeDaysAgo, to: now, language: .fr, in: appBundle).contains("il y a"))
    #expect(AppLocalization.relativeDate(threeDaysAgo, to: now, language: .zhHans, in: appBundle).contains("前"))

    // Live language switching persists in PriorityStore, touches zero audio defaults,
    // and never writes AppleLanguages.
    let defaults = isolatedDefaults()
    let audio = FakeAudio()
    let speaker = output(1, "speaker-1", "MacBook Pro Speakers")
    audio.catalog = [speaker]
    audio.defaults[.output] = speaker.platformID
    let model = testModel(audio: audio, defaults: defaults)
    model.start()
    audio.selections.removeAll()

    let appleLanguagesBefore = defaults.stringArray(forKey: "AppleLanguages")
    model.setAppLanguage(.fr)
    #expect(model.appLanguage == .fr)
    #expect(PriorityStore(defaults: defaults).appLanguage == .fr)
    #expect(defaults.stringArray(forKey: "AppleLanguages") == appleLanguagesBefore)
    #expect(audio.selections.isEmpty)

    model.setAppLanguage(.zhHans)
    #expect(model.appLanguage == .zhHans)
    model.setAppLanguage(.system)
    #expect(model.appLanguage == .system)
    #expect(defaults.stringArray(forKey: "AppleLanguages") == appleLanguagesBefore)
    #expect(audio.selections.isEmpty)
}
