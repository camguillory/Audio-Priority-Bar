import AudioPriorityCore
import AppKit
import Combine
import SwiftUI

struct PanelView: View {
    @Bindable var model: AppModel
    let showSettings: () -> Void
    var showProfiles: () -> Void = {}
    var openReleaseNotes: () -> Void = {}
    /// Reports the size the content needs, which the panel takes on.
    var fit: (CGSize) -> Void = { _ in }

    /// The AirPods page, which holds their Connect to This Mac setting.
    static let headphoneSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.HeadphoneSettings"
    )!

    static func releaseNotesURL(for version: String) -> URL? {
        guard !version.isEmpty else { return nil }
        return URL(string: "https://github.com/camguillory/Audio-Priority-Bar/releases/tag/v\(version)")
    }

    /// Held here rather than per section so a row can be dragged between lists.
    @State private var drag: DeviceDrag?
    /// Held once for the whole panel so at most one row can be hovered at a time.
    @State private var hoveredDeviceID: String?
    @State private var listFrame: CGRect = .zero
    /// The id of the device whose row should show a highlight because the
    /// selection override on its paired device's row is hovered, held here
    /// since the two rows can be in different sections.
    @State private var highlightedPairedDeviceID: String?

    private var layout: PanelLayout {
        PanelLayout(sections: [
            (.speaker, model.speakerDevices.count),
            (.headphone, model.headphoneDevices.count),
            (.input, model.inputDevices.count),
        ])
    }

    private var renderedDeviceIDs: [String] {
        model.listedDevices.map(\.id)
    }

    /// Only ever grows for a drag, so a preview that adds a row cannot clip the
    /// bottom of the list, and one that removes a row cannot resize the panel
    /// out from under the cursor.
    private var listHeight: CGFloat {
        let growth = max(0, drag.map { layout.heightDelta(for: $0) } ?? 0)
        return min(layout.contentHeight + growth, maximumListHeight)
    }

    private var maximumListHeight: CGFloat {
        let screen = NSScreen.screens.first {
            $0.frame.contains(NSEvent.mouseLocation)
        } ?? NSScreen.main
        return min(500, max(240, (screen?.visibleFrame.height ?? 900) / 2))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Automatic switching")
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityHidden(true)
                    Spacer()
                    if model.profiles.count > 1 {
                        profileMenu
                    }
                    Toggle(
                        "Automatic switching",
                        isOn: Binding(
                            get: { !model.isManualMode },
                            set: { model.setManualMode(!$0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                .keyboardHighlight(model.keyboardItem == .automatic)
                .help("Use device priorities as availability changes")
                if let takeover = model.takeoverDevice {
                    HStack(spacing: 6) {
                        Text(takeover.role == .input
                            ? "\(takeover.name) keeps taking the microphone, trying again shortly"
                            : "macOS keeps switching to \(takeover.name)")
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if takeover.isBluetooth {
                            Button("Fix in Settings…") {
                                DebugLog.shared.write("clicked Fix in Settings for \(takeover.logName)")
                                NSWorkspace.shared.open(Self.headphoneSettingsURL)
                            }
                            .buttonStyle(.link)
                            .keyboardHighlight(model.keyboardItem == .takeoverFix)
                            .help("Under Connect to This Mac, choose When Last Connected to This Mac")
                        }
                    }
                    .font(.caption)
                } else if let automationNote {
                    Text(automationNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            VStack(spacing: 8) {
                LevelControl(
                    name: "Output",
                    deviceName: model.currentOutputDevice?.name,
                    icon: model.isActiveOutputMuted ? "speaker.slash.fill" : outputIcon,
                    toggledIcon: model.isActiveOutputMuted ? outputIcon : "speaker.slash.fill",
                    isMuted: model.isActiveOutputMuted,
                    level: model.volume,
                    isControllable: model.isVolumeControllable,
                    uncontrollableNote: "This device does not allow volume control",
                    canToggleMute: model.isOutputMutable,
                    toggleMute: { model.setOutputMuted(!model.isActiveOutputMuted) },
                    setLevel: model.setVolume
                )
                .keyboardHighlight(model.keyboardItem == .outputLevel)
                if model.currentInputID != nil {
                    LevelControl(
                        name: "Microphone",
                        deviceName: model.currentInputDevice?.name,
                        icon: model.isMicrophoneMuted ? "mic.slash.fill" : "mic.fill",
                        toggledIcon: model.isMicrophoneMuted ? "mic.fill" : "mic.slash.fill",
                        isMuted: model.isMicrophoneMuted,
                        level: model.microphoneLevel,
                        isControllable: model.isMicrophoneLevelControllable,
                        uncontrollableNote: "This mic does not allow volume control",
                        canToggleMute: model.isMicrophoneMutable,
                        toggleMute: { model.setMicrophoneMuted(!model.isMicrophoneMuted) },
                        setLevel: model.setMicrophoneLevel
                    )
                    .keyboardHighlight(model.keyboardItem == .microphoneLevel)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 10)

            Divider().padding(.horizontal, 12)

            ScrollViewReader { proxy in
                ScrollView(
                    .vertical,
                    showsIndicators: listHeight >= maximumListHeight
                ) {
                    VStack(spacing: PanelLayout.sectionGap) {
                        DeviceSectionView(
                            model: model,
                            section: .speaker,
                            title: "Speakers",
                            emptyText: "No speakers shown",
                            devices: model.speakerDevices,
                            currentID: model.currentOutputID,
                            layout: layout,
                            drag: $drag,
                            hoveredDeviceID: $hoveredDeviceID,
                            highlightedPairedDeviceID: $highlightedPairedDeviceID,
                            onDropFinished: finishDrag
                        )
                        .zIndex(drag?.section == .speaker ? 1 : 0)
                        DeviceSectionView(
                            model: model,
                            section: .headphone,
                            title: "Headphones",
                            emptyText: "No headphones shown",
                            showsSeparator: true,
                            devices: model.headphoneDevices,
                            currentID: model.currentOutputID,
                            layout: layout,
                            drag: $drag,
                            hoveredDeviceID: $hoveredDeviceID,
                            highlightedPairedDeviceID: $highlightedPairedDeviceID,
                            onDropFinished: finishDrag
                        )
                        .zIndex(drag?.section == .headphone ? 1 : 0)
                        DeviceSectionView(
                            model: model,
                            section: .input,
                            title: "Microphones",
                            emptyText: "No microphones shown",
                            showsSeparator: true,
                            devices: model.inputDevices,
                            currentID: model.currentInputID,
                            layout: layout,
                            drag: $drag,
                            hoveredDeviceID: $hoveredDeviceID,
                            highlightedPairedDeviceID: $highlightedPairedDeviceID,
                            onDropFinished: finishDrag
                        )
                        .zIndex(drag?.section == .input ? 1 : 0)
                    }
                    .padding(.horizontal, PanelLayout.horizontalPadding)
                    .padding(.top, PanelLayout.topPadding)
                    .padding(.bottom, PanelLayout.bottomPadding)
                    .coordinateSpace(name: PanelLayout.space)
                }
                .frame(height: listHeight)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    listFrame = $0
                }
                .onChange(of: model.keyboardItem) { _, item in
                    if case .device(let id)? = item { proxy.scrollTo(id) }
                }
            }

            if model.taps.isSupported, !model.playingApps.isEmpty {
                Divider().padding(.horizontal, 12)
                PlayingAppsSection(model: model)
            }

            Divider().padding(.horizontal, 12)
            Footer(
                model: model,
                showSettings: showSettings,
                openReleaseNotes: openReleaseNotes
            )
        }
        .frame(width: PanelLayout.panelWidth)
        .onChange(of: renderedDeviceIDs) { _, ids in
            if let drag, !ids.contains(drag.device.id) {
                self.drag = nil
            }
            if let hoveredDeviceID, !ids.contains(hoveredDeviceID) {
                self.hoveredDeviceID = nil
            }
            // A row removed while hovered never reports the pointer leaving, so
            // its partner's highlight would outlive both rows.
            if let highlightedPairedDeviceID,
               !ids.contains(highlightedPairedDeviceID) {
                self.highlightedPairedDeviceID = nil
            }
            if case .device(let id)? = model.keyboardItem, !ids.contains(id) {
                model.keyboardItem = nil
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSWindow.didResignKeyNotification
            )
        ) { notification in
            guard let window = notification.object as? NSWindow,
                  window.styleMask.contains(.nonactivatingPanel) else {
                return
            }
            drag = nil
            hoveredDeviceID = nil
        }
        .modifier(PanelBackground())
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { fit($0) }
        // Holds the content to the top while the window catches up with a new
        // height, rather than centering it for a frame.
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// The profile in use, and the others to switch to. Shown only once there
    /// is a second profile.
    private var profileMenu: some View {
        let active = model.profiles.first { $0.id == model.activeProfileID }
        return HeadingMenu(
            label: active?.name ?? "Profile",
            accessibilityLabel: "Profile"
        ) {
            Picker("Profile", selection: Binding(
                get: { model.activeProfileID },
                set: { id in if let id { model.applyProfile(id: id) } }
            )) {
                ForEach(model.profiles) { profile in
                    Text(profile.name).tag(Optional(profile.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("Edit Profiles…", action: showProfiles)
        }
        .frame(maxWidth: 140, alignment: .trailing)
        .fixedSize(horizontal: false, vertical: true)
        .keyboardHighlight(model.keyboardItem == .profile)
        .help("Switch to another profile")
    }

    /// The current output's hardware icon, so it is clear which device the
    /// slider controls. A generic speaker shows the volume level instead, or
    /// full waves when the device has no volume to show.
    private var outputIcon: String {
        let hardware = model.currentOutputDevice.map {
            $0.hardwareIcon(category: model.activeOutputCategory)
        } ?? (model.activeOutputCategory == .headphone
            ? "headphones"
            : AudioDevice.genericSpeakerIcon)
        guard hardware == AudioDevice.genericSpeakerIcon else { return hardware }
        if !model.isVolumeControllable { return "speaker.wave.3.fill" }
        return switch model.volume {
        case ...0: "speaker.fill"
        case ..<0.33: "speaker.wave.1.fill"
        case ..<0.66: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }

    /// Why automatic switching chose what it did, shown only when there is
    /// something the lists and the toggle do not already say.
    private var automationNote: String? {
        guard let current = model.currentOutputDevice else {
            return "No output selected"
        }
        if model.isManualMode {
            return "Your choice stays until you turn this on"
        }
        if model.keptPicks[.output] == current.uid
            || model.currentInputDevice.map({ model.keptPicks[.input] == $0.uid }) == true {
            return "Your choice stays until a device your list would pick connects"
        }
        guard let skipped = model.automaticOutputDecision.skipped,
              skipped.device.id != current.id else {
            return nil
        }
        let reason = switch skipped.reason {
        case .off: "headset off"
        case .neverAutoSelect: "never auto-selected"
        }
        return "Skipping \(skipped.device.name): \(reason)"
    }

    private func finishDrag(at point: CGPoint) {
        guard let window = NSApp.keyWindow,
              let content = window.contentView else {
            hoveredDeviceID = nil
            return
        }
        let raw = content.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let inPanel = CGPoint(
            x: raw.x,
            y: content.isFlipped ? raw.y : content.bounds.height - raw.y
        )
        guard listFrame.contains(inPanel),
              let hit = layout.row(at: point) else {
            hoveredDeviceID = nil
            return
        }
        let devices = switch hit.section {
        case .speaker: model.speakerDevices
        case .headphone: model.headphoneDevices
        case .input: model.inputDevices
        }
        hoveredDeviceID = devices.indices.contains(hit.index)
            ? devices[hit.index].id
            : nil
    }
}

/// One row for the current output or microphone: the icon mutes, the slider
/// sets the level. Both rows share it so they look and behave alike.
private struct LevelControl: View {
    private static let buttonSize: CGFloat = 26
    private static let spacing: CGFloat = 10

    let name: String
    /// The device the row controls, named in the tooltip and for VoiceOver
    /// rather than taking a line of its own.
    let deviceName: String?
    let icon: String
    /// Shown while hovering, so the button previews what a click will do.
    let toggledIcon: String
    let isMuted: Bool
    let level: Float
    let isControllable: Bool
    /// Shown in place of the slider when the level cannot be set, so a
    /// disabled slider is not mistaken for a broken one.
    var uncontrollableNote: String?
    /// False when muting cannot work, so the button shows as disabled rather
    /// than pressing and doing nothing.
    var canToggleMute = true
    let toggleMute: () -> Void
    let setLevel: (Float) -> Void

    @State private var isHoveringMute = false
    /// Set by a click so the result shows until the pointer leaves, instead
    /// of the preview flipping straight back to the previous state.
    @State private var isPreviewSuppressed = false

    var body: some View {
        HStack(spacing: Self.spacing) {
            Button {
                isPreviewSuppressed = true
                toggleMute()
            } label: {
                Image(systemName: isHoveringMute && canToggleMute && !isPreviewSuppressed ? toggledIcon : icon)
                    .foregroundStyle(isMuted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .frame(width: Self.buttonSize, height: Self.buttonSize)
                    .background(Circle().fill(muteBackground).brightness(isMuted && isHoveringMute ? -0.12 : 0))
                    .contentShape(Circle())
                    .animation(.easeInOut(duration: 0.15), value: icon)
                    .animation(.easeInOut(duration: 0.15), value: isHoveringMute)
            }
            .buttonStyle(.plain)
            .onHover {
                isHoveringMute = $0
                if !$0 { isPreviewSuppressed = false }
            }
            .animation(.easeInOut(duration: 0.12), value: isHoveringMute)
            .help(muteTitle)
            .accessibilityLabel(muteTitle)
            .disabled(!canToggleMute)
            if !isControllable, let uncontrollableNote {
                Text(uncontrollableNote)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(deviceName ?? name)
            } else {
                slider
            }
        }
        .background(ScrollWheelReceiver { delta in
            guard isControllable else { return }
            setLevel(max(0, min(1, level + Float(delta * 0.02))))
        })
    }

    @ViewBuilder
    private var slider: some View {
        Slider(
            value: Binding(
                get: { Double(level) },
                set: { setLevel(Float($0)) }
            ),
            in: 0...1
        )
        .controlSize(.small)
        .disabled(!isControllable)
        .opacity(isMuted ? 0.5 : 1)
        .help(deviceName ?? name)
        .accessibilityLabel("\(name) volume")
        .accessibilityValue(valueDescription)
        // Sized to the widest value, so it sits close to the slider
        // without the slider resizing as the digits change.
        ZStack(alignment: .leading) {
            Text("100%").hidden()
            Text(isControllable ? "\(Int(level * 100))%" : "—")
        }
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
        .fixedSize()
        .padding(.leading, 6 - Self.spacing)
        .accessibilityHidden(true)
    }

    private var muteTitle: String {
        "\(isMuted ? "Unmute" : "Mute") \(deviceName ?? name)"
    }

    /// Always filled so the icon reads as a button, and solid red under a
    /// white glyph while muted: a red glyph on a translucent red tint takes
    /// its contrast from whatever the glass shows behind it.
    private var muteBackground: AnyShapeStyle {
        isMuted
            ? AnyShapeStyle(Color.red)
            : AnyShapeStyle(Color.primary.opacity(isHoveringMute ? 0.24 : 0.16))
    }

    private var valueDescription: String {
        var values = [isControllable ? "\(Int(level * 100)) percent" : "Unavailable"]
        if isMuted { values.insert("Muted", at: 0) }
        if let deviceName { values.append(deviceName) }
        return values.joined(separator: ", ")
    }
}

/// Compact section listing apps currently outputting sound, with per-app
/// mute and volume sliders backed by `ProcessTapEngine`.
private struct PlayingAppsSection: View {
    @Bindable var model: AppModel

    private static let rowHeight: CGFloat = 34
    private static let maxVisibleRows = 3

    private var listHeight: CGFloat {
        CGFloat(min(model.playingApps.count, Self.maxVisibleRows)) * Self.rowHeight
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Apps")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            ScrollView(
                .vertical,
                showsIndicators: model.playingApps.count > Self.maxVisibleRows
            ) {
                VStack(spacing: 2) {
                    ForEach(model.playingApps) { app in
                        let level = model.appAudioLevel(for: app.id)
                        PlayingAppRow(
                            app: app,
                            level: level,
                            toggleMute: { model.setAppMuted(!level.isMuted, for: app.id) },
                            setLevel: { model.setAppVolume($0, for: app.id) }
                        )
                    }
                }
                .padding(.horizontal, 12)
            }
            .frame(height: listHeight)
            .padding(.bottom, 8)
        }
    }
}

private struct PlayingAppRow: View {
    let app: PlayingApp
    let level: AppAudioLevel
    let toggleMute: () -> Void
    let setLevel: (Float) -> Void

    @State private var isHoveringMute = false

    private var appIcon: NSImage? {
        if let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: app.id
        ).first, let icon = running.icon {
            return icon
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return nil
    }

    private var muteIcon: String {
        if level.isMuted { return "speaker.slash.fill" }
        switch level.volume {
        case 0: return "speaker.fill"
        case ..<0.33: return "speaker.wave.1.fill"
        case ..<0.66: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    private var muteBackground: AnyShapeStyle {
        level.isMuted
            ? AnyShapeStyle(Color.red)
            : AnyShapeStyle(Color.primary.opacity(isHoveringMute ? 0.24 : 0.16))
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon = appIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                } else {
                    Image(systemName: "app.fill")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)

            Text(app.name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 96, alignment: .leading)
                .help(app.name)

            Button(action: toggleMute) {
                Image(systemName: muteIcon)
                    .font(.system(size: 10))
                    .foregroundStyle(level.isMuted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(muteBackground)
                            .brightness(level.isMuted && isHoveringMute ? -0.12 : 0)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringMute = $0 }
            .help(level.isMuted ? "Unmute \(app.name)" : "Mute \(app.name)")
            .accessibilityLabel(level.isMuted ? "Unmute \(app.name)" : "Mute \(app.name)")

            Slider(
                value: Binding(
                    get: { Double(level.volume) },
                    set: { setLevel(Float($0)) }
                ),
                in: 0...1
            )
            .controlSize(.small)
            .opacity(level.isMuted ? 0.5 : 1)
            .accessibilityLabel("\(app.name) volume")
            .accessibilityValue(
                level.isMuted ? "Muted" : "\(Int((level.volume * 100).rounded())) percent"
            )
        }
        .frame(height: 32)
        .background(ScrollWheelReceiver { delta in
            setLevel(max(0, min(1, level.volume + Float(delta * 0.02))))
        })
    }
}

private struct Footer: View {
    @Bindable var model: AppModel
    let showSettings: () -> Void
    let openReleaseNotes: () -> Void

    @State private var isHoveringSettings = false
    @State private var isHoveringShowAll = false
    @State private var isHoveringUpdate = false
    @State private var isHoveringDismissUpdate = false

    var body: some View {
        VStack(spacing: 0) {
            Toggle(
                "Show hidden and disconnected devices",
                isOn: Binding(
                    get: { model.showAll },
                    set: {
                        DebugLog.shared.write("clicked show hidden and disconnected devices \($0 ? "on" : "off")")
                        model.showAll = $0
                        model.refreshDevices()
                    }
                )
            )
            .toggleStyle(.checkbox)
            .font(.system(size: 13))
            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
            .padding(.horizontal, 8)
            .background(
                Color.primary.opacity(isHoveringShowAll || model.keyboardItem == .showAll ? 0.1 : 0),
                in: RoundedRectangle(cornerRadius: 6)
            )
            // The highlight covers the whole row, so the whole row toggles.
            .contentShape(Rectangle())
            .onTapGesture {
                model.showAll.toggle()
                DebugLog.shared.write("clicked show hidden and disconnected devices \(model.showAll ? "on" : "off")")
                model.refreshDevices()
            }
            .onHover { isHoveringShowAll = $0 }
            .animation(.easeInOut(duration: 0.12), value: isHoveringShowAll)
            .padding(.horizontal, 4)
            // Matches the system Wifi menu, which keeps equal space around its
            // show-hidden toggle. Both values sit outside the highlight box.
            .padding(.top, 6)
            .padding(.bottom, 6)

            Divider().padding(.horizontal, 12)

            Button(action: showSettings) {
                // A plain button only hits its visible pixels, so give the
                // label the whole row to click.
                HStack(spacing: 0) {
                    // Fills the gap that lined the text up with the checkbox
                    // title above, which starts 22 points past the box's
                    // leading edge.
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .frame(width: 30, alignment: .center)
                        .accessibilityHidden(true)
                    Text("Audio Priority Bar Settings…")
                        .font(.system(size: 13))
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                .padding(.trailing, 8)
                .background(
                    Color.primary.opacity(isHoveringSettings || model.keyboardItem == .settings ? 0.1 : 0),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringSettings = $0 }
            .animation(.easeInOut(duration: 0.12), value: isHoveringSettings)
            .padding(.horizontal, 4)
            .padding(.top, 6)
            .padding(.bottom, 6)

            if let version = model.updatedToVersion {
                Divider().padding(.horizontal, 12)

                HStack(spacing: 2) {
                    Button(action: openReleaseNotes) {
                        HStack(spacing: 0) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 13))
                                .frame(width: 30, alignment: .center)
                                .accessibilityHidden(true)
                            Text("Updated to \(version)")
                                .font(.system(size: 13))
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text("Release Notes")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                        .padding(.trailing, 8)
                        .background(
                            Color.primary.opacity(isHoveringUpdate || model.keyboardItem == .updateNotice ? 0.1 : 0),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringUpdate = $0 }
                    .animation(.easeInOut(duration: 0.12), value: isHoveringUpdate)
                    .help("Open release notes for \(version)")

                    Button {
                        model.dismissUpdateNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .background(
                                Color.primary.opacity(isHoveringDismissUpdate ? 0.1 : 0),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringDismissUpdate = $0 }
                    .animation(.easeInOut(duration: 0.12), value: isHoveringDismissUpdate)
                    .padding(.trailing, 4)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss update notice")
                }
                .padding(.leading, 4)
                .padding(.top, 6)
                .padding(.bottom, 6)
            }
        }
    }
}

private struct ScrollWheelReceiver: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> ScrollView {
        ScrollView(onScroll: onScroll)
    }

    func updateNSView(_ view: ScrollView, context: Context) {
        view.onScroll = onScroll
    }

    final class ScrollView: NSView {
        var onScroll: (CGFloat) -> Void

        init(onScroll: @escaping (CGFloat) -> Void) {
            self.onScroll = onScroll
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError()
        }

        override func scrollWheel(with event: NSEvent) {
            onScroll(event.deltaY)
        }
    }
}

extension View {
    /// The row tint the arrow keys leave on a header or level row, reaching
    /// past it like a device row's highlight without moving anything.
    func keyboardHighlight(_ isOn: Bool) -> some View {
        padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Color.primary.opacity(isOn ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .padding(.horizontal, -8)
            .padding(.vertical, -3)
    }
}

/// Matches the menu bar's own menus: Liquid Glass on macOS 26 and later, and
/// the menu material blurred over whatever is behind the panel before that.
struct PanelBackground: ViewModifier {
    private let cornerRadius: CGFloat = 12

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
                .clipShape(shape)
                .glassEffect(.regular, in: shape)
        } else {
            content
                .background(MenuMaterial(cornerRadius: cornerRadius))
                .overlay {
                    shape.stroke(Color.primary.opacity(0.12), lineWidth: 1)
                }
                .clipShape(shape)
        }
    }
}

private struct MenuMaterial: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .menu
        view.blendingMode = .behindWindow
        // The app remains inactive when this nonactivating panel becomes key,
        // so following the window state would render the material as inactive.
        view.state = .active
        view.maskImage = maskImage
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}

    /// A clip shape alone leaves the behind-window blur square at the corners.
    private var maskImage: NSImage {
        let edge = cornerRadius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(
                roundedRect: rect,
                xRadius: cornerRadius,
                yRadius: cornerRadius
            ).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: cornerRadius,
            left: cornerRadius,
            bottom: cornerRadius,
            right: cornerRadius
        )
        image.resizingMode = .stretch
        return image
    }
}
