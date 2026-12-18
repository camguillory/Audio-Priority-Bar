import AudioPriorityCore
import AppKit
import Combine
import Observation
import SwiftUI

enum StatusItemClickAction: Equatable { case togglePanel, showMenu, toggleMute }

enum ClickRouting {
    private static let suppressionLifetime: TimeInterval = 2

    static func action(
        for eventType: NSEvent.EventType,
        modifiers: NSEvent.ModifierFlags = []
    ) -> StatusItemClickAction {
        if eventType == .rightMouseUp
            || (eventType == .leftMouseUp && modifiers.contains(.control)) {
            return .showMenu
        }
        if eventType == .leftMouseUp && modifiers.contains(.option) {
            return .toggleMute
        }
        return .togglePanel
    }

    static func shouldSuppressOpen(
        suppressedAt: TimeInterval?,
        now: TimeInterval
    ) -> Bool {
        guard let suppressedAt else { return false }
        return now - suppressedAt < suppressionLifetime
    }
}

enum PanelKeyboard {
    /// The row after or before `current`, stopping at the ends. With nothing
    /// highlighted, Down starts at the top and Up at the bottom, as in a menu.
    static func step<Item: Equatable>(from current: Item?, in ids: [Item], down: Bool) -> Item? {
        guard let index = current.flatMap(ids.firstIndex(of:)) else {
            return down ? ids.first : ids.last
        }
        return ids[down ? min(index + 1, ids.count - 1) : max(index - 1, 0)]
    }
}

enum PanelPlacement {
    /// Centers a window under the status item, kept 4 points inside the
    /// visible part of the screen.
    static func origin(
        buttonRect: NSRect,
        size: NSSize,
        visibleFrame visible: NSRect
    ) -> NSPoint {
        let maxX = max(visible.maxX - size.width - 4, visible.minX + 4)
        let x = min(
            max(buttonRect.midX - size.width / 2, visible.minX + 4),
            maxX
        )
        let y = max(buttonRect.minY - size.height - 4, visible.minY + 4)
        return NSPoint(x: x, y: y)
    }
}

private final class PanelWindow: NSPanel {
    enum ListKey { case up, down, left, right, use }

    var onCancel: (() -> Void)?
    /// Returns whether the panel used the key.
    var onListKey: ((ListKey) -> Bool)?
    /// Only real pointer movement, so a row that scrolling to the highlight
    /// moves under a resting pointer does not take over from the keys.
    var onPointerMoved: (() -> Void)?
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func sendEvent(_ event: NSEvent) {
        // Closing a menu sends a move of zero, which is not the pointer.
        if event.type == .mouseMoved, event.deltaX != 0 || event.deltaY != 0 {
            onPointerMoved?()
        }
        super.sendEvent(event)
    }

    /// Reached only by keys no control in the panel handled.
    override func keyDown(with event: NSEvent) {
        let key: ListKey? = switch event.specialKey {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow: .left
        case .rightArrow: .right
        case .carriageReturn, .enter: .use
        default: event.charactersIgnoringModifiers == " " ? .use : nil
        }
        if let key, event.modifierFlags.isDisjoint(with: [.command, .option, .control]),
           onListKey?(key) == true {
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class StatusItemController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let settings: SettingsWindowController
    private let updates: UpdateChecker
    private let statusItem: NSStatusItem
    private let panel = PanelWindow(
        contentRect: .zero,
        styleMask: [.nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    private let menu = NSMenu()
    private let updatesItem = NSMenuItem(
        title: "Check for Updates…",
        action: nil,
        keyEquivalent: ""
    )
    private let muteItem = NSMenuItem(
        title: "Mute Microphone",
        action: nil,
        keyEquivalent: ""
    )
    private let deviceNamesItem = NSMenuItem(
        title: "Show Device Names",
        action: nil,
        keyEquivalent: ""
    )
    private let settingsItem = NSMenuItem(
        title: "Settings…",
        action: nil,
        keyEquivalent: ","
    )
    private let quitItem = NSMenuItem(
        title: "Quit Audio Priority Bar",
        action: nil,
        keyEquivalent: "q"
    )
    /// Drawn into the button's template image rather than layered over it, so
    /// the system dims it on an inactive display and tints it when highlighted.
    /// While muted it is drawn by `muted(_:microphone:)` instead.
    private let labelRenderer: ImageRenderer<StatusLabel>
    private var labelChange: AnyCancellable?
    private var suppressNextClickAt: TimeInterval?
    /// The status item's center when the panel opened. The item widens and
    /// narrows with its glyphs, like the muted microphone, and re-centering on
    /// it would slide the open panel sideways.
    private var panelAnchorX: CGFloat?
    /// The panel content's size as SwiftUI last measured it, which the panel
    /// opens at and follows.
    private var contentSize: CGSize = .zero
    /// Rereads AirPods battery levels while the panel stays open.
    private var batteryTimer: Timer?
    private lazy var notice = NoticePanel { [weak self] size in
        guard let self, let button = statusItem.button else { return nil }
        return origin(under: button, size: size)
    }
    private lazy var hoverPreview = HoverPreviewPanel(model: model) { [weak self] size in
        guard let self, let button = statusItem.button else { return nil }
        return origin(under: button, size: size)
    }
    /// Set by a click so the preview stays away until the pointer leaves.
    private var isHoverDismissed = false
    private var hoverTask: Task<Void, Never>?
    private var mutedReminder = MutedReminderState()

    init(
        model: AppModel,
        settings: SettingsWindowController,
        updates: UpdateChecker,
        statusBar: NSStatusBar = .system
    ) {
        self.model = model
        self.settings = settings
        self.updates = updates
        statusItem = statusBar.statusItem(withLength: NSStatusItem.variableLength)
        labelRenderer = ImageRenderer(content: StatusLabel(model: model, mode: .glyphs))
        super.init()
        configureStatusItem()
        configurePanel()
        configureMenu()
        observeStatus()
        observeNotice()
        observePointer()
        notice.onDismissMutedReminder = { [weak self] in
            DebugLog.shared.write("clicked the muted reminder away")
            self?.mutedReminder.dismiss()
            self?.refreshMutedReminder()
        }
        model.onAutomaticSwitch = { [weak self] in self?.showSwitchNotice($0) }
        model.onProfileApplied = { [weak self] in self?.showProfileNotice($0, $1) }
        // Launch with `--args -previewNotices YES` to see both notices without
        // changing any hardware.
        if UserDefaults.standard.bool(forKey: "previewNotices") { previewNotices() }
    }

    private func previewNotices() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            showSwitchNotice(
                [model.currentOutputDevice, model.currentInputDevice].compactMap { $0 }
            )
            try? await Task.sleep(for: .seconds(2.5))
            notice.mutedReminder = .mutedWhileRecording
            try? await Task.sleep(for: .seconds(3))
            refreshMutedReminder()
        }
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleClick)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.imagePosition = .imageOnly
        // Fires before the change lands, so the redraw waits a turn.
        labelChange = labelRenderer.objectWillChange.sink { [weak self] in
            Task { @MainActor [weak self] in self?.updateStatus() }
        }
        button.setAccessibilityLabel(appDisplayName)
        button.setAccessibilityHelp(
            "Activate to show audio devices; open the context menu to mute the microphone, or for Settings and Quit"
        )
    }

    private func configurePanel() {
        let model = self.model
        let hostingController = NSHostingController(
            rootView: LocalizedRoot(model: model) { [weak self] in
                PanelView(
                    model: model,
                    showSettings: { [weak self] in
                        self?.hidePanel()
                        self?.showSettings()
                    },
                    showProfiles: { [weak self] in
                        guard let self else { return }
                        hidePanel()
                        settings.showSettings(on: statusItem.button?.window?.screen, pane: .profiles)
                    },
                    openReleaseNotes: { [weak self] in self?.openReleaseNotes() },
                    fit: { [weak self] in self?.fitPanel(to: $0) }
                )
            }
        )
        // The panel sizes itself in `fitPanel`. Left to the hosting
        // controller, AppKit resizes it around its bottom edge and the rows
        // slide under the pointer until it is placed again.
        hostingController.sizingOptions = []
        panel.contentViewController = hostingController
        // Liquid Glass leaves the window square to the shadow, which draws a
        // rectangle around the rounded panel. Matches `PanelBackground`.
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.cornerRadius = 12
        hostingController.view.layer?.cornerCurve = .continuous
        hostingController.view.layer?.masksToBounds = true
        panel.setAccessibilityLabel(appDisplayName)
        panel.initialFirstResponder = hostingController.view
        panel.level = .popUpMenu
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.hidePanel() }
        panel.onListKey = { [weak self] in self?.useListKey($0) ?? false }
        panel.acceptsMouseMovedEvents = true
        panel.onPointerMoved = { [weak self] in
            if self?.model.keyboardItem != nil { self?.model.keyboardItem = nil }
        }
    }

    /// Up and Down move a highlight through the panel, and Return or Space
    /// does what a click on the highlighted item would. Left and Right step
    /// a level, profile or microphone order, and Right opens a device's
    /// actions, as it opens a submenu.
    private func useListKey(_ key: PanelWindow.ListKey) -> Bool {
        let items = model.panelItems
        switch key {
        case .up, .down:
            guard let item = PanelKeyboard.step(
                from: model.keyboardItem,
                in: items,
                down: key == .down
            ) else { return false }
            DebugLog.shared.write("keyboard: highlighted \(item)")
            model.keyboardItem = item
        case .left, .right:
            guard let item = model.keyboardItem, items.contains(item) else { return false }
            if case .device(let id) = item {
                guard key == .right,
                      model.listedDevices.first(where: { $0.id == id })?.isTransientAirPlay != true else {
                    return false
                }
                DebugLog.shared.write("keyboard: opened the actions menu of \(item)")
                model.actionsMenuDeviceID = id
                return true
            }
            guard model.adjust(item, up: key == .right) else { return false }
        case .use:
            guard let item = model.keyboardItem, items.contains(item) else { return false }
            switch item {
            case .settings:
                DebugLog.shared.write("keyboard: used settings")
                hidePanel()
                showSettings()
                return true
            case .takeoverFix:
                DebugLog.shared.write("keyboard: used Fix in Settings")
                hidePanel()
                NSWorkspace.shared.open(PanelView.headphoneSettingsURL)
                return true
            case .updateNotice:
                DebugLog.shared.write("keyboard: used update notice")
                openReleaseNotes()
                return true
            default: break
            }
            model.use(item)
            if case .device = item { return true }
        }
        if let item = model.keyboardItem { announce(item) }
        return true
    }

    /// VoiceOver has no element to follow the highlight, so it hears each
    /// item, and each change, read out.
    private func announce(_ item: PanelItem) {
        func level(_ name: String, _ value: Float, controllable: Bool, muted: Bool) -> String {
            [name, controllable ? "\(Int(value * 100)) percent" : nil, muted ? "muted" : nil]
                .compactMap { $0 }.joined(separator: ", ")
        }
        let text = switch item {
        case .automatic: "Automatic switching, \(model.isManualMode ? "off" : "on")"
        case .profile: "Profile, \(model.profiles.first { $0.id == model.activeProfileID }?.name ?? "")"
        case .takeoverFix: "Fix in Settings"
        case .microphoneOrder:
            "Microphone order, with \(model.microphoneOrderCategory == .headphone ? "headphones" : "speakers")"
        case .outputLevel: level(
            "Output volume", model.volume,
            controllable: model.isVolumeControllable, muted: model.isActiveOutputMuted
        )
        case .microphoneLevel: level(
            "Microphone volume", model.microphoneLevel,
            controllable: model.isMicrophoneLevelControllable, muted: model.isMicrophoneMuted
        )
        case .showAll: "Show hidden and disconnected devices, \(model.showAll ? "on" : "off")"
        case .settings: "\(appDisplayName) Settings"
        case .updateNotice: "Updated to \(model.updatedToVersion ?? ""), Release Notes"
        case .device(let id):
            model.listedDevices.first { $0.id == id }.map(model.displayName(for:)) ?? ""
        }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    private func configureMenu() {
        menu.autoenablesItems = false
        muteItem.target = self
        muteItem.action = #selector(toggleMute)
        menu.addItem(muteItem)
        deviceNamesItem.target = self
        deviceNamesItem.action = #selector(toggleDeviceNames)
        menu.addItem(deviceNamesItem)
        menu.addItem(.separator())
        updatesItem.target = self
        updatesItem.action = #selector(handleUpdatesItem)
        menu.addItem(updatesItem)
        menu.addItem(.separator())
        settingsItem.target = self
        settingsItem.action = #selector(showSettings)
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        quitItem.target = NSApp
        quitItem.action = #selector(NSApplication.terminate(_:))
        menu.addItem(quitItem)
    }

    private func observeStatus() {
        withObservationTracking {
            _ = statusDescription
            _ = model.outlinesMenuBarIcon
            _ = model.redIconWhenManual
            _ = model.menuBarDevices
            _ = model.showsMenuBarVolume
            _ = model.showsMenuBarDeviceNames
            _ = model.appLanguage
            // Only the microphone layer reads the pulse, and it has no
            // renderer of its own to watch.
            _ = model.micFlashState
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateStatus()
                self?.observeStatus()
            }
        }
        updateStatus()
    }

    private func updateStatus() {
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        labelRenderer.scale = scale
        let image = labelRenderer.nsImage
        // Fresh each time: a renderer kept between updates can hand back the
        // previous pulse frame, which left the microphone dim.
        let microphoneRenderer = ImageRenderer(content: StatusLabel(model: model, mode: .micRed))
        microphoneRenderer.scale = scale
        let microphone = model.isActiveInputMuted ? microphoneRenderer.nsImage : nil
        if let image, model.showsRedIconBackground || microphone != nil {
            statusItem.button?.image = Self.colored(
                image,
                background: model.showsRedIconBackground ? Self.manualBackground : nil,
                microphone: microphone
            )
        } else {
            image?.isTemplate = true
            statusItem.button?.image = image
        }
        statusItem.length = ceil(image?.size.width ?? 0)
        // Sighted users get the hover preview instead, which names the
        // devices behind the glyphs.
        statusItem.button?.setAccessibilityValue(statusDescription)
        if panel.isVisible, let button = statusItem.button {
            positionPanel(relativeTo: button)
        }
    }

    /// Solid, like the system's own recording indicator, so it reads the
    /// same over any wallpaper.
    static let manualBackground = NSColor.systemRed

    /// The glyphs over `background` when automatic switching is off and
    /// flagged, white so they stand out from it, or else in the menu bar's
    /// text color with any red microphone on top. A template image would
    /// tint these too, so this one is drawn on demand and follows a light or
    /// dark menu bar at draw time.
    // ponytail: not a template, so the system no longer dims the icon on an
    // inactive display while colored; draw the dimming here if that matters.
    nonisolated static func colored(
        _ glyphs: NSImage,
        background: NSColor?,
        microphone: NSImage?
    ) -> NSImage {
        NSImage(size: glyphs.size, flipped: false) { rect in
            if let background, let context = NSGraphicsContext.current?.cgContext {
                context.addPath(ManualBackgroundShape().path(in: rect).cgPath)
                context.setFillColor(background.cgColor)
                context.fillPath()
            }
            let color: NSColor = background == nil ? .labelColor : .white
            recolored(glyphs, color).draw(in: rect)
            // A red microphone would vanish into the red background.
            microphone.map { background == nil ? $0 : recolored($0, color) }?.draw(in: rect)
            return true
        }
    }

    /// Recolors only the image's own pixels, leaving whatever is under it.
    nonisolated private static func recolored(_ image: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    @objc private func handleClick() {
        isHoverDismissed = true
        hideHoverPreview()
        let action: StatusItemClickAction
        if let event = NSApp.currentEvent,
           ProcessInfo.processInfo.systemUptime - event.timestamp < 1,
           isPointInStatusItem(NSEvent.mouseLocation) {
            action = ClickRouting.action(
                for: event.type,
                modifiers: event.modifierFlags
            )
        } else {
            action = .togglePanel
        }
        DebugLog.shared.write("clicked the menu bar icon: \(action)")
        switch action {
        case .togglePanel: togglePanel()
        case .showMenu: showMenu()
        case .toggleMute: toggleMute()
        }
    }

    @objc private func toggleMute() {
        DebugLog.shared.write("menu bar icon: microphone mute")
        model.setMicrophoneMuted(!model.isMicrophoneMuted)
    }

    @objc private func toggleDeviceNames() {
        model.setShowsMenuBarDeviceNames(!model.showsMenuBarDeviceNames)
    }

    private func togglePanel() {
        guard let button = statusItem.button else { return }
        if panel.isVisible {
            hidePanel()
            return
        }
        if let suppressedAt = suppressNextClickAt {
            suppressNextClickAt = nil
            if ClickRouting.shouldSuppressOpen(
                suppressedAt: suppressedAt,
                now: ProcessInfo.processInfo.systemUptime
            ) {
                return
            }
        }
        panel.contentViewController?.view.layoutSubtreeIfNeeded()
        panel.setContentSize(contentSize)
        panelAnchorX = button.window.map {
            $0.convertToScreen(button.convert(button.bounds, to: nil)).midX
        }
        positionPanel(relativeTo: button)
        model.battery.refresh()
        model.refreshHeadsetControls()
        batteryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.battery.refresh() }
        }
        DebugLog.shared.write("panel opened")
        panel.orderFrontRegardless()
        panel.makeKey()
        button.highlight(true)
        notice.isSuppressed = true
    }

    private func showMenu() {
        hidePanel()
        let language = model.appLanguage
        // The items are read fresh here rather than kept in sync continuously,
        // since they are only ever visible for the moment the menu is open.
        updatesItem.title = AppLocalization.text("Check for Updates…", language: language)
        updatesItem.isEnabled = updates.isAvailable
        muteItem.title = AppLocalization.text(
            model.isMicrophoneMuted ? "Unmute Microphone" : "Mute Microphone",
            language: language
        )
        muteItem.isEnabled = model.isMicrophoneMutable
        deviceNamesItem.title = AppLocalization.text("Show Device Names", language: language)
        deviceNamesItem.state = model.showsMenuBarDeviceNames ? .on : .off
        settingsItem.title = AppLocalization.text("Settings…", language: language)
        quitItem.title = AppLocalization.text("Quit \(appDisplayName)", language: language)
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func showSettings() {
        // The status item lives in the menu bar of the screen being used, which
        // is the same screen the panel is positioned against.
        settings.showSettings(on: statusItem.button?.window?.screen)
    }

    private func openReleaseNotes() {
        guard let version = model.updatedToVersion else { return }
        DebugLog.shared.write("opened release notes for \(version)")
        model.dismissUpdateNotice()
        hidePanel()
        if let url = PanelView.releaseNotesURL(for: version) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func handleUpdatesItem() {
        DebugLog.shared.write("menu: Check for Updates")
        updates.checkForUpdates()
    }

    private func hidePanel(suppressNextClick: Bool = false) {
        statusItem.button?.highlight(false)
        guard panel.isVisible else { return }
        if suppressNextClick {
            suppressNextClickAt = ProcessInfo.processInfo.systemUptime
        }
        DebugLog.shared.write("panel closed")
        panel.orderOut(nil)
        model.showMicrophoneOrderInUse()
        model.keyboardItem = nil
        panelAnchorX = nil
        batteryTimer?.invalidate()
        batteryTimer = nil
        notice.isSuppressed = false
    }

    /// Applies a new content size in one step, keeping the top edge under the
    /// status item so the panel grows and shrinks only at the bottom.
    private func fitPanel(to size: CGSize) {
        contentSize = size
        guard panel.isVisible, size != panel.frame.size,
              let button = statusItem.button,
              let origin = origin(under: button, size: size, centeredAt: panelAnchorX) else { return }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func positionPanel(relativeTo button: NSStatusBarButton) {
        if let origin = origin(under: button, size: panel.frame.size, centeredAt: panelAnchorX) {
            panel.setFrameOrigin(origin)
        }
    }

    private func origin(
        under button: NSStatusBarButton,
        size: NSSize,
        centeredAt anchorX: CGFloat? = nil
    ) -> NSPoint? {
        guard let window = button.window, let screen = window.screen else { return nil }
        var buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        if let anchorX { buttonRect.origin.x = anchorX - buttonRect.width / 2 }
        return PanelPlacement.origin(
            buttonRect: buttonRect,
            size: size,
            visibleFrame: screen.visibleFrame
        )
    }

    /// Follows the pointer across the whole screen rather than through a
    /// tracking area, which macOS 27 never delivers to the status item
    /// button. Moves over other apps arrive through the global
    /// monitor and moves over this app's own windows through the local one.
    private func observePointer() {
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHoverPreview() }
        }
        NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.updateHoverPreview()
            return event
        }
    }

    private func updateHoverPreview() {
        guard isPointOnStatusItem(NSEvent.mouseLocation) else {
            isHoverDismissed = false
            hideHoverPreview()
            return
        }
        guard !isHoverDismissed, !panel.isVisible, !hoverPreview.isVisible,
              hoverTask == nil else { return }
        // Waits like a tooltip, so sweeping across the menu bar does not
        // flash the preview.
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, await isIconUnderPointer(),
                  !Task.isCancelled else { return }
            hoverTask = nil
            guard !isHoverDismissed, !panel.isVisible else { return }
            notice.isSuppressed = true
            hoverPreview.show()
        }
    }

    /// The status item's window, which macOS leaves parked under its hidden
    /// items arrow while the icon is tucked behind it.
    private func isPointOnStatusItem(_ point: NSPoint) -> Bool {
        statusItem.button?.window?.frame.contains(point) ?? false
    }

    /// Whether the icon itself is under the pointer rather than the hidden
    /// items arrow drawn over a tucked icon's window. Only Accessibility can
    /// tell, so without it the window alone decides.
    private func isIconUnderPointer() async -> Bool {
        guard AXIsProcessTrusted(),
              let top = NSScreen.screens.first?.frame.maxY else { return true }
        let point = NSEvent.mouseLocation
        // Off the main thread, which has to answer the request when the
        // element under the pointer is this app's own icon.
        return await Task.detached {
            var element: AXUIElement?
            var pid: pid_t = 0
            guard AXUIElementCopyElementAtPosition(
                AXUIElementCreateSystemWide(),
                Float(point.x),
                Float(top - point.y),
                &element
            ) == .success, let element,
                AXUIElementGetPid(element, &pid) == .success else { return true }
            return pid == getpid()
        }.value
    }

    private func hideHoverPreview() {
        hoverTask?.cancel()
        hoverTask = nil
        guard hoverPreview.isVisible else { return }
        hoverPreview.hide()
        notice.isSuppressed = panel.isVisible
    }

    private func observeNotice() {
        withObservationTracking {
            refreshMutedReminder()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeNotice() }
        }
    }

    private func refreshMutedReminder() {
        let language = model.appLanguage
        // A microphone left live outside the mute matters more than talking
        // into a muted one.
        let content = model.uncoveredRecording.map { NoticeContent.unmuted($0, language: language) }
            ?? (model.isMicrophoneMuted && model.isInputRecording
                ? NoticeContent.mutedWhileRecording(language: language)
                : nil)
        let shown = mutedReminder.update(applies: model.remindsWhenMuted && content != nil)
            ? content : nil
        if shown != notice.mutedReminder {
            DebugLog.shared.write("muted reminder \(shown.map { "shown: \($0.announcement)" } ?? "hidden")")
        }
        notice.mutedReminder = shown
    }

    private func showSwitchNotice(_ devices: [AudioDevice]) {
        guard model.showsSwitchNotice, !devices.isEmpty else { return }
        DebugLog.shared.write("switch notice shown for \(devices.map(\.name))")
        notice.showSwitch(NoticeContent.switched(
            to: devices,
            displayName: model.displayName(for:),
            language: model.appLanguage,
            icon: noticeIcon
        ))
    }

    private func showProfileNotice(_ profile: String, _ devices: [AudioDevice]) {
        guard model.showsSwitchNotice else { return }
        DebugLog.shared.write("profile notice shown for \"\(profile)\" with \(devices.map(\.name))")
        notice.showSwitch(NoticeContent.applied(
            profile: profile,
            devices: devices,
            displayName: model.displayName(for:),
            language: model.appLanguage,
            icon: noticeIcon
        ))
    }

    private func noticeIcon(_ device: AudioDevice) -> String {
        device.hardwareIcon(
            category: device.role == .output ? model.store.category(for: device) : nil
        )
    }

    func windowDidResize(_ notification: Notification) {
        panel.invalidateShadow()
        if panel.isVisible, let button = statusItem.button {
            positionPanel(relativeTo: button)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  panel.isVisible,
                  panel.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  !isRelatedToPanel(NSApp.keyWindow) else {
                return
            }
            hidePanel(suppressNextClick: isPointInStatusItem(NSEvent.mouseLocation))
        }
    }

    private func isRelatedToPanel(_ window: NSWindow?) -> Bool {
        var candidate = window
        while let current = candidate {
            if current === panel { return true }
            candidate = current.parent ?? current.sheetParent
        }
        return false
    }

    private func isPointInStatusItem(_ point: NSPoint) -> Bool {
        guard let button = statusItem.button, let window = button.window else {
            return false
        }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
            .contains(point)
    }

    private var statusDescription: String {
        var values = [model.isManualMode ? "Manual" : "Automatic"]
        if let output = model.currentOutputDevice {
            values.append("output \(model.displayName(for: output))")
        } else if let category = model.activeOutputCategory {
            values.append(category == .speaker ? "speakers" : "headphones")
        }
        if let input = model.currentInputDevice {
            values.append("microphone \(model.displayName(for: input))")
        }
        if model.isActiveOutputLinkDown { values.append("headset off") }
        if model.isActiveOutputMuted { values.append("output muted") }
        if model.isActiveInputMuted { values.append("microphone muted") }
        if model.isVolumeControllable {
            values.append("volume \(Int(model.volume * 100)) percent")
        }
        return values.joined(separator: ", ")
    }
}

/// The red reminder's shape: the outline's own shape, half a point inside
/// it, so the outline's stroke covers the red edge and no red shows beyond
/// it. The insets follow the label's 1-point outer padding and the outline's
/// 1-point stroke, so change them together.
struct ManualBackgroundShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            .path(in: rect.insetBy(dx: 1.5, dy: 0.5))
    }
}

struct StatusLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: AppModel
    /// The menu bar draws `.glyphs` and `.micRed` as two layers so only the
    /// microphone is red; both keep the full layout so they line up.
    var mode: RenderMode = .full

    enum RenderMode { case full, glyphs, micRed }

    var body: some View {
        HStack(spacing: 2) {
            if showsInput {
                if isLabeled {
                    Text("in:")
                        .padding(.leading, 4)
                        .opacity(isolateMic ? 0 : 1)
                }
                // Every possible glyph sits hidden underneath, so the item
                // keeps the widest one's width instead of resizing as the
                // device changes.
                ZStack {
                    ForEach(Self.reservedInputIcons, id: \.self) {
                        Image(systemName: $0).hidden()
                    }
                    if model.isActiveInputMuted {
                        mutedMicrophone
                    } else {
                        Image(systemName: Self.filled(inputIcon))
                    }
                }
                if let inputName = inputDisplayName {
                    shortNameLabel(inputName, maxWidth: inputNameMaxWidth)
                    if !isLabeled {
                        Text("·")
                            .font(.system(size: 12))
                            .padding(.horizontal, 2)
                            .opacity(isolateMic ? 0 : 1)
                    }
                }
                if isLabeled {
                    Text("out:")
                        .padding(.leading, 4)
                        .opacity(isolateMic ? 0 : 1)
                }
            } else if model.isActiveInputMuted {
                mutedMicrophone
            }

            ZStack {
                ForEach(Self.reservedOutputIcons, id: \.self) {
                    Image(systemName: $0).hidden()
                }
                if model.isActiveOutputMuted {
                    Image(systemName: "speaker.slash.fill")
                } else if let hardwareIcon {
                    Image(systemName: Self.filled(hardwareIcon))
                } else if !model.isVolumeControllable {
                    Image(systemName: "speaker.wave.3.fill")
                } else {
                    Image(
                        systemName: "speaker.wave.3.fill",
                        variableValue: Double(model.volume)
                    )
                }
            }
            .opacity(isolateMic ? 0 : 1)

            // Only beside hardware glyphs with a controllable volume. Kept
            // while muted so muting does not change the width.
            if model.showsMenuBarVolume, hardwareIcon != nil, model.isVolumeControllable {
                ZStack {
                    Image(systemName: "wave.3.right").hidden()
                    if !model.isActiveOutputMuted {
                        Image(
                            systemName: "wave.3.right",
                            variableValue: Double(model.volume)
                        )
                    }
                }
                .opacity(isolateMic ? 0 : 1)
            }

            if let outputName = outputDisplayName {
                shortNameLabel(outputName, maxWidth: outputNameMaxWidth)
            }

            // Beside the audio glyph rather than replacing it: that glyph
            // still identifies the app and the active category, while this
            // one flags the exceptional state. Monochrome like the rest, since
            // colored menu bar icons fight light and dark contrast.
            if model.isActiveOutputLinkDown {
                Image(systemName: "exclamationmark.triangle.fill")
                    .opacity(isolateMic ? 0 : 1)
            }
        }
        // The 13-point menu bar font draws glyphs smaller than the system's
        // own menu extras, such as Sound and Wi-Fi.
        .font(.system(size: 14))
        .padding(.horizontal, isFramed ? 4 : 0)
        .padding(.vertical, isFramed ? 2 : 0)
        .overlay {
            // Whole points only: a fractional width lands on half pixels and
            // draws some edges softer than others.
            if model.outlinesMenuBarIcon && !isolateMic {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(.primary, lineWidth: 1)
            }
        }
        .padding(.horizontal, 1)
        .environment(\.locale, model.effectiveLocale)
        .accessibilityHidden(true)
    }

    static let singleNameMaxWidth: CGFloat = 104
    static let dualNameMaxWidth: CGFloat = 68
    static let labeledDualNameMaxWidth: CGFloat = 52
    /// Upper bound on the entire rendered status item when device names are
    /// enabled, so notched MacBook menu bars stay usable even with wide text.
    static let maxRenderedWidth: CGFloat = 240

    private var inputNameMaxWidth: CGFloat {
        isLabeled ? Self.labeledDualNameMaxWidth : Self.dualNameMaxWidth
    }

    private var outputNameMaxWidth: CGFloat {
        showsInput ? inputNameMaxWidth : Self.singleNameMaxWidth
    }

    private var inputDisplayName: String? {
        guard model.showsMenuBarDeviceNames, let input = model.currentInputDevice else { return nil }
        return model.displayName(for: input)
    }

    private var outputDisplayName: String? {
        guard model.showsMenuBarDeviceNames, let output = model.currentOutputDevice else { return nil }
        return model.displayName(for: output)
    }

    private func shortNameLabel(_ name: String, maxWidth: CGFloat) -> some View {
        let measured = ceil(
            (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
        )
        return Text(name)
            .font(.system(size: 12))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: min(measured, maxWidth), alignment: .leading)
            .opacity(isolateMic ? 0 : 1)
    }

    /// Room inside the outline or the red background, kept while switching is
    /// on too so turning it off never changes the icon's width.
    private var isFramed: Bool { model.outlinesMenuBarIcon || model.redIconWhenManual }

    private var isLabeled: Bool { model.menuBarDevices == .bothLabeled }

    private var isolateMic: Bool { mode == .micRed }

    /// Whether the microphone gets its own glyph. Unlabeled, a mic that is
    /// the output's own half, as on AirPods, would only repeat its glyph.
    private var showsInput: Bool {
        switch model.menuBarDevices {
        case .outputOnly: false
        case .bothLabeled: true
        case .both:
            model.currentInputDevice.map { input in
                model.currentOutputDevice.map { !input.isSameDevice(as: $0) } ?? true
            } ?? true
        }
    }

    private var mutedMicrophone: some View {
        // The glyphs layer must not read the pulse, or its renderer would
        // redraw the item a second time on every tick.
        Image(systemName: "mic.slash.fill")
            .foregroundStyle(model.showsRedIconBackground ? Color.white : Color.red)
            .opacity(mode == .glyphs ? 0 : reduceMotion || model.micFlashState ? 1 : 0.45)
    }

    /// The current output's hardware icon, or nil for a generic speaker,
    /// which shows the volume level instead. Falls back to the category
    /// while no output is known.
    private var hardwareIcon: String? {
        let icon = model.currentOutputDevice.map {
            $0.menuBarIcon(category: model.activeOutputCategory)
        } ?? (model.activeOutputCategory == .headphone ? "headphones" : nil)
        return icon == AudioDevice.genericSpeakerIcon ? nil : icon
    }

    /// The current input's hardware icon, or a plain microphone while no
    /// input is known.
    private var inputIcon: String {
        model.currentInputDevice?.menuBarIcon(category: nil) ?? "mic"
    }

    private static let reservedInputIcons = (
        AudioDevice.hardwareIcons + ["mic.slash"]
    ).map(filled)

    private static let reservedOutputIcons = (
        AudioDevice.hardwareIcons + ["speaker.wave.3", "speaker.slash"]
    ).map(filled)

    /// The menu bar uses filled glyphs; not every hardware symbol has one.
    nonisolated private static func filled(_ name: String) -> String {
        let fill = name + ".fill"
        return NSImage(systemSymbolName: fill, accessibilityDescription: nil) == nil
            ? name
            : fill
    }
}
