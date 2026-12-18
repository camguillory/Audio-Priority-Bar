import AudioPriorityCore
import AppKit
import SwiftUI

struct DeviceRow: View {
    private struct Status {
        let icon: String, text: String
        /// Carried with the value so restyling never depends on matching copy.
        var tint: Color = .secondary
        /// Read aloud and shown on hover instead of `text` when the glyph
        /// carries meaning the text alone does not.
        var spokenText: String?
        /// Drawn as the glyph alone where room is short; the text stays in
        /// the tooltip and the spoken value.
        var isIconOnly = false
        var description: String { spokenText ?? text }
    }

    @Bindable var model: AppModel
    let device: AudioDevice
    let section: DeviceSection
    let index: Int
    let count: Int
    var pinnedCount = 0
    let layout: PanelLayout
    let isSelected: Bool
    let category: OutputCategory?
    let isLifted: Bool
    var isDragging = false
    let select: () -> Void
    let move: (Int) -> Void
    @Binding var hoveredDeviceID: String?
    /// Set to a device's `id` while the selection override on its paired
    /// device's row is hovered, so this row can mirror that highlight.
    @Binding var highlightedPairedDeviceID: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var isHoveringSelectionOverride = false
    @State private var highlightedPartnerID: String?
    @State private var controlsWidth: CGFloat = 0
    @State private var isHoveringBluetoothPill = false
    @State private var frameInWindow: CGRect = .zero
    @State private var isExplainingCall = false
    @FocusState private var isOverrideFocused: Bool
    @FocusState private var isActionsFocused: Bool

    private var linkState: LinkState? { model.linkState(for: device) }
    private var isUnavailable: Bool { linkState == .down }
    private var isHidden: Bool { model.isHidden(device) }
    private var isNeverUse: Bool { model.isNeverUse(device) }
    private var pairedDevice: AudioDevice? { model.pairedDevice(for: device) }
    private var selectsHalvesTogether: Bool { model.selectsHalvesTogether(device) }

    /// Whether this device and its pair are both currently selected, so
    /// selecting them together has nothing left to do.
    private var areBothDevicesSelected: Bool {
        guard let pairedDevice else { return false }
        let pairedIsCurrent = pairedDevice.role == .input
            ? model.currentInputID == pairedDevice.platformID
            : model.currentOutputID == pairedDevice.platformID
        return isSelected && pairedIsCurrent
    }

    /// Whether the paired device is connected and not link-down, so
    /// selecting it could actually take effect.
    private var isPairedDeviceUsable: Bool {
        guard let pairedDevice else { return false }
        return device.isConnected
            && !isUnavailable
            && model.linkState(for: pairedDevice) != .down
    }

    private var canSelectBothDevices: Bool {
        isPairedDeviceUsable && !areBothDevicesSelected
    }

    private var displayName: String { model.displayName(for: device) }

    private var nameTooltip: String {
        let base = model.alias(for: device) != nil
            ? "\(displayName) (\(device.name))"
            : displayName
        return isNeverUse
            ? AppLocalization.text("\(base) · Never auto-select", language: model.appLanguage)
            : base
    }

    private var selectionOverrideHelp: String {
        let language = model.appLanguage
        if selectsHalvesTogether {
            return device.role == .input
                ? AppLocalization.text("Select only this microphone, not its output", language: language)
                : AppLocalization.text("Select only this output, not its microphone", language: language)
        }
        return AppLocalization.text("Use \(displayName) for input and output", language: language)
    }

    /// Whether this row should show a highlight because the selection
    /// override on its paired device's row is currently hovered.
    private var isHighlightedPairedDevice: Bool {
        highlightedPairedDeviceID == device.id
    }
    private var statuses: [Status] {
        let language = model.appLanguage
        var result: [Status] = []
        if isSelected && isUnavailable {
            result.append(Status(
                icon: "exclamationmark.circle",
                text: AppLocalization.text("Current", language: language),
                tint: .orange
            ))
        }
        if model.isConnecting(device) {
            result.append(Status(
                icon: "dot.radiowaves.left.and.right",
                text: AppLocalization.text("Connecting…", language: language)
            ))
        } else if !device.isConnected {
            let seen = model.store.storedDevice(
                uid: device.uid,
                role: device.role
            ).map { AppLocalization.relativeDate($0.lastSeen, language: language) }
            // The dimmed row and the glyph already say disconnected, so the
            // text keeps to when, which fits beside a long name.
            result.append(Status(
                icon: "wifi.slash",
                text: seen.map {
                    AppLocalization.text("Last seen \($0)", language: language)
                } ?? AppLocalization.text("Disconnected", language: language),
                spokenText: seen.map {
                    AppLocalization.text("Disconnected, last seen \($0)", language: language)
                }
            ))
        } else if device.isBluetooth, !model.isInUse(device) {
            result.append(Status(
                icon: "dot.radiowaves.left.and.right",
                text: AppLocalization.text("Connected", language: language)
            ))
        }
        // The antenna-slash glyph means a proven verdict, so it belongs to
        // `.down` alone: that state dims the row and blocks selection, while
        // the states below leave the device selectable. `.checking` shows
        // nothing at all because it settles in tens of milliseconds and would
        // only flicker; automatic selection still waits for it internally.
        if linkState == .down {
            result.append(Status(
                icon: "antenna.radiowaves.left.and.right.slash",
                text: AppLocalization.text("Headset off", language: language),
                tint: .orange
            ))
        } else if linkState == .unknown {
            result.append(Status(
                icon: "questionmark.circle",
                text: AppLocalization.text("Link unknown", language: language)
            ))
        } else if linkState == .monitoringUnavailable {
            result.append(Status(
                icon: "questionmark.circle",
                text: AppLocalization.text("Link status unavailable", language: language)
            ))
        }
        if isHidden {
            result.append(Status(
                icon: "eye.slash",
                text: AppLocalization.text("Hidden", language: language)
            ))
        }
        if model.isMuted(device) {
            result.append(Status(
                icon: device.role == .input ? "mic.slash" : "speaker.slash",
                text: AppLocalization.text("Muted", language: language),
                tint: .red
            ))
        }
        // Glyphs alone, since the headset's buttons share this one line.
        if let controls = model.headsetControls(for: device) {
            if controls.isMicMuted {
                result.append(Status(
                    icon: "mic.slash",
                    text: AppLocalization.text("Muted", language: language),
                    tint: .red,
                    spokenText: controls.isCalling
                        ? AppLocalization.text("In call, microphone muted on the headset", language: language)
                        : controls.isRecording
                            ? AppLocalization.text("Microphone in use, muted on the headset", language: language)
                            : AppLocalization.text("Busy, microphone muted on the headset", language: language),
                    isIconOnly: true
                ))
            }
        }
        result.append(contentsOf: batteryStatuses)
        return result
    }

    private var batteryStatuses: [Status] {
        (model.batteryLevels(for: device)?.badges ?? []).map {
            Status(
                icon: $0.icon,
                text: $0.text,
                tint: $0.isLow ? .orange : .secondary,
                spokenText: $0.spokenText
            )
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            ZStack(alignment: .leading) {
                // The priority number gives way to the drag handle while the
                // row is hovered or dragged; a temporary AirPlay session has
                // neither a saved rank nor a handle.
                Text(device.isTransientAirPlay ? "•" : "\(index - pinnedCount + 1)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .opacity(showsDragHandle ? 0 : 1)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .opacity(showsDragHandle ? 1 : 0)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: showsDragHandle)
            .frame(width: 14, height: DeviceRowMetrics.height, alignment: .leading)
            .padding(.leading, 4)
            .contentShape(Rectangle())
            .accessibilityHidden(true)

            HStack(spacing: 8) {
                Image(systemName: device.hardwareIcon(category: category))
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        isSelected ? selectionTint : Color.primary.opacity(0.1),
                        in: Circle()
                    )
                    .accessibilityHidden(true)
                Text(displayName)
                    .lineLimit(1)
                    .strikethrough(isNeverUse, color: .secondary)
                    .help(nameTooltip)
                    .foregroundStyle(nameColor)
                    .layoutPriority(1)
                if !statuses.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(statuses, id: \.description) { status in
                            Group {
                                if status.isIconOnly {
                                    Image(systemName: status.icon)
                                } else {
                                    Label(status.text, systemImage: status.icon)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(status.tint)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // A headset row's statuses are glyphs and a percentage,
                    // short enough to outrank a long name.
                    .layoutPriority(model.headsetControls(for: device) == nil ? 0 : 2)
                    .help(statuses.map(\.description).joined(separator: " · "))
                    .accessibilityHidden(true)
                }
            }
            .padding(.trailing, controlsRoom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .overlay(alignment: .trailing) { rowControls.allowsHitTesting(!isDragging) }
        .padding(.horizontal, 8)
        .frame(height: DeviceRowMetrics.height)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(isLifted ? 0.16 : 0), lineWidth: 1)
        }
        .scaleEffect(isLifted && !reduceMotion ? 1.02 : 1)
        .onContinuousHover(coordinateSpace: .named(PanelLayout.space)) { phase in
            switch phase {
            case .active(let point):
                guard !isDragging,
                      layout.containsRow(at: index, in: section, point: point) else { return }
                if hoveredDeviceID != device.id {
                    hoveredDeviceID = device.id
                }
            case .ended:
                if hoveredDeviceID == device.id {
                    hoveredDeviceID = nil
                }
            }
        }
        .onChange(of: isRowHovered) { _, hovered in
            applyHover(hovered)
        }
        .onDisappear {
            if hoveredDeviceID == device.id {
                hoveredDeviceID = nil
            }
            applyHover(false)
        }
        .contentShape(Rectangle())
        .onTapGesture { activate() }
        .contextMenu { if !device.isTransientAirPlay { actionItems } }
        // Undo the content inset for layout, so the row's text lines up with
        // the section heading while its highlight and hover area overhang it.
        .padding(.horizontal, -8)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            frameInWindow = $0
        }
        .onChange(of: model.actionsMenuDeviceID) { _, id in
            guard id == device.id else { return }
            model.actionsMenuDeviceID = nil
            if !device.isTransientAirPlay { openActionsMenu() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(displayName)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(accessibilityHint)
        .accessibilityAction { activate() }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Move Up") {
            if !device.isTransientAirPlay, index > pinnedCount { move(index - 1) }
        }
        .accessibilityAction(named: "Move Down") {
            if !device.isTransientAirPlay, index < count - 1 { move(index + 1) }
        }
    }

    /// SwiftUI has no way to open a context menu, so the keyboard asks the
    /// panel for the one a right-click on the row's name would show. It opens
    /// a turn later, since a menu opened during a view update never draws.
    private func openActionsMenu() {
        guard let window = NSApp.keyWindow, let content = window.contentView else { return }
        let location = NSPoint(
            x: frameInWindow.minX + 48,
            y: content.bounds.height - frameInWindow.midY
        )
        guard let click = NSEvent.mouseEvent(
                  with: .rightMouseDown,
                  location: location,
                  modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime,
                  windowNumber: window.windowNumber,
                  context: nil,
                  eventNumber: 0,
                  clickCount: 1,
                  pressure: 1
              ),
              let menu = content.menu(for: click) else { return }
        DispatchQueue.main.async {
            menu.popUp(positioning: nil, at: content.convert(location, from: nil), in: content)
        }
    }

    private func renameDevice() {
        guard let window = NSApp.keyWindow else { return }
        let language = model.appLanguage
        let alert = NSAlert()
        alert.messageText = AppLocalization.text("Rename \(device.name)", language: language)
        alert.informativeText = AppLocalization.text(
            "Leave blank to restore the original hardware name.",
            language: language
        )
        alert.addButton(withTitle: AppLocalization.text("Save", language: language))
        alert.addButton(withTitle: AppLocalization.text("Cancel", language: language))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = device.name
        field.stringValue = model.alias(for: device) ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [model, device] response in
            if response == .alertFirstButtonReturn {
                model.setAlias(field.stringValue, for: device)
            }
        }
    }

    /// An AppKit sheet on the panel: SwiftUI's dialog takes key status from
    /// the panel before attaching to it, so the panel closes and takes the
    /// dialog with it. Return forgets and Escape cancels.
    private func confirmForget() {
        guard let window = NSApp.keyWindow else { return }
        let language = model.appLanguage
        let alert = NSAlert()
        alert.messageText = AppLocalization.text("Forget \(displayName)?", language: language)
        alert.informativeText = AppLocalization.text(
            "Its saved priority, category, and visibility will be removed.",
            language: language
        )
        alert.addButton(withTitle: AppLocalization.text("Forget Device", language: language))
        alert.addButton(withTitle: AppLocalization.text("Cancel", language: language))
        DebugLog.shared.write("clicked Forget on \(device.logName)")
        alert.beginSheetModal(for: window) { [model, device] response in
            if response == .alertFirstButtonReturn {
                model.forget(device)
            } else {
                DebugLog.shared.write("cancelled forgetting \(device.logName)")
            }
        }
    }

    private var accessibilityHint: String {
        if !device.isConnected {
            return model.canConnect(device)
                ? "Activate to connect and use this device"
                : "Use the actions menu to manage this device"
        }
        if isUnavailable { return "This device is unavailable" }
        if isSelected { return "Current device" }
        return "Activate to make this device active"
    }

    private func activate() { model.activate(device) }

    /// Orange rather than the accent while the current device is unavailable,
    /// matching its "Current" status.
    private var selectionTint: Color {
        isUnavailable ? .orange : .accentColor
    }

    private func applyHover(_ hovering: Bool) {
        if !hovering {
            if highlightedPairedDeviceID == highlightedPartnerID {
                highlightedPairedDeviceID = nil
            }
            highlightedPartnerID = nil
            // The override cannot still be hovered once the pointer has
            // left the row, and it reports nothing when selecting a
            // device stops it being rendered at all.
            isHoveringSelectionOverride = false
            isHoveringBluetoothPill = false
            return
        }
        guard selectsHalvesTogether, isPairedDeviceUsable, !isSelected,
              !isHoveringSelectionOverride, let pairedDevice else { return }
        highlightedPartnerID = pairedDevice.id
        highlightedPairedDeviceID = pairedDevice.id
    }

    private var isRowHovered: Bool { hoveredDeviceID == device.id && !isDragging }

    private var showsDragHandle: Bool { !device.isTransientAirPlay && (isRowHovered || isLifted) }

    /// The selection override and actions menu appear only on hover, like
    /// the system's own lists, but stay visible to VoiceOver, which has no
    /// pointer to hover with, and while one has keyboard focus.
    private var showsRowControls: Bool {
        isRowHovered || voiceOverEnabled || isOverrideFocused || isActionsFocused
    }

    private var nameColor: Color {
        !device.isConnected || isUnavailable || isNeverUse ? .secondary : .primary
    }

    private var rowBackground: Color {
        if isLifted { return Color.primary.opacity(0.12) }
        return isRowHovered || (!isDragging && isHighlightedPairedDevice) || model.keyboardItem == .device(device.id)
            ? Color.primary.opacity(0.06) : .clear
    }

    /// The override for the current default: offers to select only this
    /// device while both are normally selected together, or to select both
    /// while only one is. Shown only while it would change something, so a
    /// row whose pair is already in the target state, unavailable, or absent
    /// keeps the layout it had before.
    @ViewBuilder
    private var selectionOverride: some View {
        if let option = selectionOverrideOption, let pairedDevice {
            selectionOverridePill(partner: pairedDevice, label: option.pill, action: option.action)
        }
    }

    /// The override while it would change something, with the pill's label
    /// and the actions menu's title, so the keyboard reaches it too.
    private var selectionOverrideOption: (pill: LocalizedStringKey, title: LocalizedStringKey, action: () -> Void)? {
        guard isPairedDeviceUsable else { return nil }
        if selectsHalvesTogether {
            guard !isSelected else { return nil }
            return device.role == .input
                ? ("Mic only", "Use Microphone Only", { model.selectOnly(device) })
                : ("Output only", "Use Output Only", { model.selectOnly(device) })
        }
        guard canSelectBothDevices else { return nil }
        return ("Use both", "Use for Input and Output", { model.selectWithPairedDevice(device) })
    }

    /// Drawn over the end of the row and room made for them only while they
    /// show, so statuses keep the full width until the row is hovered. The
    /// name has layout priority, so it holds still as the pointer crosses rows.
    /// A headset row always shows its buttons and always keeps room for the
    /// actions menu at the far right, so hovering moves and covers nothing;
    /// its selection override waits in the actions menu instead.
    private var rowControls: some View {
        let headset = model.headsetControls(for: device)
        return HStack(spacing: 6) {
            if headset == nil {
                Group {
                    connectControl
                    selectionOverride
                }
                .opacity(showsRowControls ? 1 : 0)
                .allowsHitTesting(showsRowControls)
            }
            if let headset { headsetButtons(headset) }
            if !device.isTransientAirPlay {
                actions
                    .opacity(showsRowControls ? 1 : 0)
                    .allowsHitTesting(showsRowControls)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: showsRowControls)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { controlsWidth = $0 }
    }

    private var controlsRoom: CGFloat {
        showsRowControls || model.headsetControls(for: device) != nil ? controlsWidth + 6 : 0
    }

    @ViewBuilder
    private var connectControl: some View {
        if model.canConnect(device) {
            if !model.isConnecting(device) {
                bluetoothPill("Connect", tint: .accentColor) { model.connect(device) }
            }
        } else if model.canDisconnect(device), !model.isInUse(device) {
            bluetoothPill("Disconnect") { model.disconnect(device) }
        }
    }

    /// Connect, the one thing a dimmed row offers, is filled with the accent
    /// colour like a default button: a translucent tint takes the colour of
    /// whatever the glass shows behind it, and accent text on it can vanish.
    /// It darkens under the pointer, which keeps the white label legible.
    /// Disconnect stays as quiet as the other row controls and only brightens,
    /// like the selection override.
    private func bluetoothPill(
        _ title: LocalizedStringResource,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let hovering = isHoveringBluetoothPill
        let localizedTitle = AppLocalization.text(title, language: model.appLanguage)
        return Button(action: action) {
            Text(localizedTitle)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint == nil ? Color.secondary : .white)
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background(Capsule().fill(
                    tint ?? .primary.opacity(hovering ? 0.12 : 0.06)
                ).brightness(tint != nil && hovering ? -0.12 : 0))
        }
        .onHover { isHoveringBluetoothPill = $0 }
        .buttonStyle(.plain)
        .help("\(localizedTitle) \(displayName) over Bluetooth")
        .accessibilityLabel("\(localizedTitle) \(displayName)")
        .focused($isOverrideFocused)
    }

    private func selectionOverridePill(
        partner: AudioDevice,
        label: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background(
                    Capsule().fill(
                        Color.primary.opacity(isHoveringSelectionOverride ? 0.12 : 0.06)
                    )
                )
        }
        .buttonStyle(.plain)
        .help(selectionOverrideHelp)
        .accessibilityLabel(selectionOverrideHelp)
        .focused($isOverrideFocused)
        .onHover { hovering in
            let hovering = hovering && !isDragging
            isHoveringSelectionOverride = hovering
            if selectsHalvesTogether {
                // This override selects only the hovered device, so
                // suppress the partner highlight while hovering it, and
                // restore it when returning to the row, which still selects
                // both.
                if hovering {
                    if highlightedPairedDeviceID == partner.id {
                        highlightedPairedDeviceID = nil
                    }
                } else if isRowHovered, !isSelected {
                    highlightedPartnerID = partner.id
                    highlightedPairedDeviceID = partner.id
                }
            } else if hovering {
                // "Use both" is the only control that selects the partner
                // while selecting one device at a time is the default.
                highlightedPairedDeviceID = partner.id
            } else if highlightedPairedDeviceID == partner.id {
                highlightedPairedDeviceID = nil
            }
        }
    }

    /// Settings the headset keeps itself: noise control, sidetone and the
    /// busylight, each a round button of its own.
    private func headsetButtons(_ controls: JabraGNP.HeadsetControls) -> some View {
        HStack(spacing: 4) {
            if controls.noiseMode != nil {
                noiseControlMenu(controls)
            }
            if let sidetone = controls.sidetone {
                Button { model.setSidetone(!sidetone.isOn, for: device) } label: {
                    HeadsetGlyph(
                        symbol: "person.wave.2",
                        isOn: sidetone.isOn,
                        tint: .accentColor,
                        isDimmed: controls.isSidetoneSilenced
                    )
                }
                .buttonStyle(.plain)
                .help(controls.isSidetoneSilenced
                    ? "Sidetone, silent while the microphone is muted"
                    : "Sidetone: hear your own voice during calls")
                .accessibilityLabel("Sidetone")
                .accessibilityValue(sidetone.isOn ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
            }
            if controls.isHeadsetCall {
                // A call the call button started ends from here, light and
                // all. Clearing only the light would see the button's next
                // press switch it on again.
                Button { model.endHeadsetCall(for: device) } label: {
                    HeadsetGlyph(symbol: "phone.down.fill", isOn: true, tint: .red)
                }
                .buttonStyle(.plain)
                .help("End the call started with the headset's call button")
                .accessibilityLabel("End call")
            } else if controls.isInCall == true {
                // An app's call holds the busylight until it ends, and only
                // that app can end it.
                Button { isExplainingCall.toggle() } label: {
                    HeadsetGlyph(symbol: "phone.fill", isOn: true, tint: .red)
                }
                .buttonStyle(.plain)
                .help("In a call")
                .popover(isPresented: $isExplainingCall, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("In a call").font(.headline)
                        Text("The headset keeps the busylight on until the call ends, so it can't be turned off from here.")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .frame(width: 220, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                }
                .onDisappear { isExplainingCall = false }
                .accessibilityLabel("In call")
                .accessibilityValue("Busylight on until the call ends")
            } else if let isBusy = controls.isBusy {
                let isDark = controls.isBusylightDark
                Button { model.setBusy(!isBusy, for: device) } label: {
                    HeadsetGlyph(symbol: "light.beacon.max", isOn: isBusy, tint: .red, isDimmed: isDark)
                }
                .buttonStyle(.plain)
                .help(isDark
                    ? "Busylight on. On-ear detection keeps it dark until you put the headset on."
                    : "Busylight: show you're busy")
                .accessibilityLabel("Busylight")
                .accessibilityValue(isDark ? "On, dark until you put the headset on" : isBusy ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
            }
        }
    }

    /// The menu shows and changes what is heard now: the check follows the
    /// noise control playing, and a mode the call stops is greyed out, so a
    /// greyed-out mode is never the checked one.
    private func noiseControlMenu(_ controls: JabraGNP.HeadsetControls) -> some View {
        Menu {
            if controls.playsCallAudio {
                let reason = controls.isCalling ? "during calls" : "while an app uses the microphone"
                Text(controls.sidetone?.isOn == true
                    ? "Sidetone replaces noise control \(reason)"
                    : "HearThrough isn't available \(reason)")
                if controls.isHeadsetCall {
                    Text("End this call with the red button or the headset's call button")
                }
                if controls.isSidetoneSilenced {
                    Text("Sidetone is silent while the microphone is muted")
                }
                if let before = controls.modeBeforeCall, before != controls.audibleNoiseMode {
                    Text("\(before.title) returns after the call")
                }
            }
            if let audible = controls.audibleNoiseMode {
                Section("Noise control") {
                    ForEach(JabraGNP.NoiseMode.allCases, id: \.self) { mode in
                        Toggle(isOn: Binding(
                            get: { mode == audible },
                            set: { if $0 { model.setNoiseMode(mode, for: device) } }
                        )) {
                            Label(mode.title, systemImage: mode.symbol)
                        }
                        .disabled(!controls.isAvailable(mode))
                    }
                }
            }
        } label: {
            HeadsetGlyph(symbol: (controls.audibleNoiseMode ?? .off).symbol)
        }
        // A borderless menu draws its label its own way, ignoring the glyph's
        // round background.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(controls.audibleNoiseMode.map {
            let reason = controls.isCalling ? " during the call" : " while an app uses the microphone"
            return "Noise control: \($0.title)" + ($0 != controls.noiseMode ? reason : "")
        } ?? "Noise control")
        .accessibilityLabel("Noise control")
        .accessibilityValue(controls.audibleNoiseMode?.title ?? "")
    }

    private var actions: some View {
        Menu {
            actionItems
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 28)
        .accessibilityLabel("Actions for \(displayName)")
        .focused($isActionsFocused)
    }

    @ViewBuilder
    private var actionItems: some View {
        if device.isConnected {
            Button(action: select) {
                Label(
                    activationTitle,
                    systemImage: "checkmark.circle"
                )
            }
                .disabled(isSelected || isUnavailable)
            if let option = selectionOverrideOption {
                Button(action: option.action) {
                    Label(option.title, systemImage: "rectangle.2.swap")
                }
            }
            if model.selectsPairedDevice, pairedDevice != nil {
                Toggle(
                    device.role == .output ? "Use Its Microphone Too" : "Use With Its Output",
                    isOn: Binding(
                        get: { selectsHalvesTogether },
                        set: { model.setSelectsHalvesTogether(device, $0) }
                    )
                )
            }
            Divider()
        } else if model.canConnect(device) {
            Button { model.connect(device) } label: {
                Label("Connect", systemImage: "link")
            }
            .disabled(model.isConnecting(device))
            Divider()
        }

        Button {
            move(index - 1)
        } label: {
            Label("Move Up", systemImage: "arrow.up")
        }
        .disabled(index <= pinnedCount)
        Button {
            move(index + 1)
        } label: {
            Label("Move Down", systemImage: "arrow.down")
        }
        .disabled(index == count - 1)

        if device.role == .output, let category {
            Divider()
            Button {
                let target: OutputCategory = category == .speaker
                    ? .headphone
                    : .speaker
                model.setCategory(target, for: device)
            } label: {
                Label(
                    category == .speaker
                        ? "Move to Headphones"
                        : "Move to Speakers",
                    systemImage: category == .speaker
                        ? "headphones"
                        : "speaker.wave.2.fill"
                )
            }
        }

        Divider()
        Button(action: renameDevice) {
            Label("Rename…", systemImage: "pencil")
        }
        if isHidden {
            Button {
                model.unhide(device)
            } label: {
                Label("Unhide Device", systemImage: "eye")
            }
        } else {
            Button {
                model.hide(device)
            } label: {
                Label("Hide Device", systemImage: "eye.slash")
            }
            .disabled(isSelected)
        }

        if device.isConnected {
            Divider()
            Button {
                model.setNeverUse(device, !isNeverUse)
            } label: {
                Label(
                    isNeverUse
                        ? "Allow Auto-Selection"
                        : "Never Auto-Select",
                    systemImage: isNeverUse ? "checkmark.circle" : "nosign"
                )
            }
            if model.canDisconnect(device) {
                Button { model.disconnect(device) } label: {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
            }
        }

        if !device.isConnected {
            Divider()
            Button(role: .destructive, action: confirmForget) {
                Label("Forget Device", systemImage: "trash")
            }
        }
    }

    private var activationTitle: LocalizedStringKey {
        if isSelected {
            if device.role == .input {
                return isUnavailable ? "Current Microphone, Unavailable" : "Current Microphone"
            }
            return isUnavailable ? "Current Output, Unavailable" : "Current Output"
        }
        return device.role == .input ? "Use as Microphone" : "Use for Sound Output"
    }

    private var accessibilityValue: String {
        var values = device.isTransientAirPlay
            ? []
            : ["Priority \(index - pinnedCount + 1) of \(max(0, count - pinnedCount))"]
        if isSelected, !isUnavailable { values.append("Active") }
        values.append(contentsOf: statuses.map(\.description))
        // Shown only as strikethrough, so it needs saying here.
        if isNeverUse { values.append("Never auto-select") }
        return values.joined(separator: ", ")
    }
}

/// A round headset control, sized like the device badge beside the name.
/// Off, it is the neutral badge; on, an opaque fill under a white glyph that
/// darkens a little under the pointer, so its contrast never depends on what
/// the glass shows behind the panel.
private struct HeadsetGlyph: View {
    let symbol: String
    var isOn = false
    var tint: Color = .accentColor
    var isDimmed = false
    @State private var isHovering = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isOn ? Color.white : Color.secondary)
            .frame(width: 24, height: 24)
            .background(
                Circle()
                    .fill(isOn ? tint : Color.primary.opacity(isHovering ? 0.16 : 0.1))
                    .brightness(isOn && isHovering ? -0.12 : 0)
            )
            .opacity(isDimmed ? 0.5 : 1)
            .contentShape(Circle())
            .onHover { isHovering = $0 }
    }
}

private extension JabraGNP.NoiseMode {
    var title: String {
        switch self {
        case .off: "Off"
        case .cancelling: "Noise Cancellation"
        case .hearThrough: "HearThrough"
        }
    }

    var symbol: String {
        switch self {
        case .off: "headphones"
        case .cancelling: "person.and.background.dotted"
        case .hearThrough: "ear.and.waveform"
        }
    }
}
