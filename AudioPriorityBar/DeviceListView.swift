import AudioPriorityCore
import SwiftUI

/// A menu drawn as secondary text and a chevron, so it reads as part of the
/// heading it sits in.
struct HeadingMenu<Items: View>: View {
    let label: String
    let accessibilityLabel: String
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            // The borderless menu style ignores the secondary color, and its
            // primary label would outshine the heading.
            HStack(spacing: 3) {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(label)
    }
}

enum DeviceRowMetrics {
    static let height: CGFloat = 30
    static let spacing: CGFloat = 3
    static let pitch = height + spacing
    static let sectionHeader: CGFloat = 18
}

struct DeviceSectionView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: AppModel
    let section: DeviceSection
    let title: LocalizedStringKey
    let emptyText: LocalizedStringKey
    /// Draws a separator in the gap above this section.
    var showsSeparator = false
    let devices: [AudioDevice]
    let currentID: UInt32?
    let layout: PanelLayout
    @Binding var drag: DeviceDrag?
    @Binding var hoveredDeviceID: String?
    @Binding var highlightedPairedDeviceID: String?
    var onDropFinished: (CGPoint) -> Void = { _ in }

    private var category: OutputCategory? { section.category }

    private var isTargeted: Bool {
        drag?.target?.section == section
    }

    /// Which output's microphone order the list shows and a drag edits.
    private var microphoneOrderMenu: some View {
        let shown = model.microphoneOrderCategory
        let language = model.appLanguage
        return HeadingMenu(
            label: AppLocalization.text(
                shown == .headphone ? "With headphones" : "With speakers",
                language: language
            ),
            accessibilityLabel: AppLocalization.text("Microphone order", language: language)
        ) {
            Picker("Microphone order", selection: Binding(
                get: { shown },
                set: { model.viewMicrophoneOrder(for: $0) }
            )) {
                Text("With speakers").tag(OutputCategory.speaker)
                Text("With headphones").tag(OutputCategory.headphone)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .fixedSize()
        .keyboardHighlight(model.keyboardItem == .microphoneOrder)
        .help("Show the microphone order used with speakers or with headphones")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DeviceRowMetrics.spacing) {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if section == .input, model.microphonesFollowOutput {
                    microphoneOrderMenu
                }
            }
            .frame(height: DeviceRowMetrics.sectionHeader)

            if devices.isEmpty {
                Text(emptyText)
                    .font(.callout)
                    .italic()
                    .foregroundStyle(.tertiary)
                    .frame(height: DeviceRowMetrics.height, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Overhangs the text like a row's highlight does.
                    .padding(.horizontal, 8)
                    .background(
                        Color.accentColor.opacity(isTargeted ? 0.12 : 0),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .padding(.horizontal, -8)
            } else {
                let pinnedCount = devices.prefix(while: \.isTransientAirPlay).count
                ForEach(Array(devices.enumerated()), id: \.element.id) {
                    index, device in
                    let lifted = drag?.device.id == device.id
                    DeviceRow(
                        model: model,
                        device: device,
                        section: section,
                        index: index,
                        count: devices.count,
                        pinnedCount: pinnedCount,
                        layout: layout,
                        isSelected: device.isConnected
                            && currentID == device.platformID,
                        category: category,
                        isLifted: lifted,
                        isDragging: drag != nil,
                        select: { select(device) },
                        move: { target in move(index, target) },
                        hoveredDeviceID: $hoveredDeviceID,
                        highlightedPairedDeviceID: $highlightedPairedDeviceID
                    )
                    .overlay(alignment: .topTrailing) {
                        if lifted, drag?.isForbidden == true {
                            Image(systemName: "nosign")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(.red, in: Circle())
                                .offset(x: 5, y: -5)
                                .accessibilityHidden(true)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .offset(offset(index: index, lifted: lifted))
                    .zIndex(lifted ? 1 : 0)
                    .gesture(dragGesture(device: device, index: index))
                    .id(device.id)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Applied before the offset below, so the separator moves with the
        // section when a drag opens or closes a row above it.
        .overlay(alignment: .top) {
            if showsSeparator {
                Divider()
                    .offset(y: PanelLayout.separatorInset - PanelLayout.sectionGap)
                    .accessibilityHidden(true)
            }
        }
        .offset(y: drag.map {
            layout.sectionOffset(for: section, drag: $0)
        } ?? 0)
        .animation(
            reduceMotion
                ? nil
                : .spring(response: 0.25, dampingFraction: 0.8),
            value: drag?.target
        )
        .animation(
            reduceMotion
                ? nil
                : .spring(response: 0.25, dampingFraction: 0.8),
            value: drag?.device.id
        )
    }

    /// The lifted row snaps into the target gap; the rest close the source gap
    /// and open the destination gap.
    private func offset(index: Int, lifted: Bool) -> CGSize {
        guard let drag else { return .zero }
        if lifted { return layout.liftedOffset(for: drag) }
        return CGSize(
            width: 0,
            height: layout.rowOffset(at: index, in: section, drag: drag)
        )
    }

    private func dragGesture(device: AudioDevice, index: Int) -> some Gesture {
        DragGesture(
            minimumDistance: 8,
            coordinateSpace: .named(PanelLayout.space)
        )
        .onChanged { value in
            guard !device.isTransientAirPlay else { return }
            if drag == nil { hoveredDeviceID = nil }
            var session = drag ?? DeviceDrag(
                device: device,
                section: section,
                index: index
            )
            let hovered = layout.target(at: value.location)
            let minimum = hovered?.section == .speaker
                ? model.speakerDevices.prefix(while: \.isTransientAirPlay).count
                : 0
            session.update(
                hovered: hovered,
                minimumIndex: minimum,
                translation: value.translation
            )
            drag = session
        }
        .onEnded { value in
            if let session = drag, let target = session.target {
                DebugLog.shared.write("dropped \(session.device.logName) at position \(target.index + 1) in \(target.section)")
                _ = model.dropDevice(
                    session.device.id,
                    into: target.section.category,
                    at: target.index
                )
            } else if let session = drag {
                DebugLog.shared.write("dragged \(session.device.logName) with no drop\(session.isForbidden ? ", over a list it cannot join" : "")")
            }
            drag = nil
            onDropFinished(value.location)
        }
    }

    private func select(_ device: AudioDevice) {
        model.selectManually(device)
    }

    private func move(_ source: Int, _ target: Int) {
        guard source != target else { return }
        let destination = target > source ? target + 1 : target
        let offsets = IndexSet(integer: source)
        if let category {
            model.moveOutput(
                in: category,
                from: offsets,
                to: destination
            )
        } else {
            model.moveInput(from: offsets, to: destination)
        }
    }
}
