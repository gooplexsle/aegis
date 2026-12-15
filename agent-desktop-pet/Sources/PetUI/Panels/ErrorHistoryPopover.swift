import AppKit
import PetCore
import SwiftUI

/// Non-activating history panel anchored to the clickable avatar region.
@MainActor
final class ErrorHistoryPopoverController {
    private enum Metrics {
        static let width: CGFloat = 360
        static let maximumHeight: CGFloat = 480
        static let headerHeight: CGFloat = 52
        static let emptyHeight: CGFloat = 154
        static let rowHeight: CGFloat = 104
        static let outerInset: CGFloat = 12
    }

    private let panel: ErrorHistoryPanel
    private let model = ErrorHistoryPopoverModel()
    private var hostingView: NSHostingView<ErrorHistoryPopoverView>?
    private weak var anchorView: NSView?
    private var anchorRect = CGRect.zero
    private var records: [PetErrorRecord] = []
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?

    var onVisibilityChange: ((Bool) -> Void)?
    var isVisible: Bool { panel.isVisible }

    init(onDelete: @escaping (Set<UUID>) -> Void) {
        let panel = ErrorHistoryPanel(
            contentRect: CGRect(x: 0, y: 0, width: Metrics.width, height: Metrics.emptyHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel = panel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true

        model.onDelete = { [weak self] ids in
            guard let self, !ids.isEmpty else { return }
            self.records.removeAll { ids.contains($0.id) }
            self.model.records = self.records
            self.applyPlacement()
            onDelete(ids)
        }

        let hostingView = NSHostingView(rootView: ErrorHistoryPopoverView(model: model, onClose: { [weak self] in
            self?.close()
        }))
        hostingView.frame = CGRect(x: 0, y: 0, width: Metrics.width, height: Metrics.emptyHeight)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
        self.hostingView = hostingView
    }

    /// `anchorRect` is expressed in the supplied view's local coordinates.
    func toggle(anchor: NSView, anchorRect: CGRect) {
        guard anchor.window != nil else { return }
        if panel.isVisible {
            close()
            return
        }

        anchorView = anchor
        self.anchorRect = anchorRect
        model.records = records
        applyPlacement()
        panel.orderFrontRegardless()
        installOutsideClickMonitoring()
        notifyVisibilityChange(from: false)
    }

    func update(records: [PetErrorRecord]) {
        let newestFirst = records.sorted { $0.occurredAt > $1.occurredAt }
        self.records = newestFirst
        model.records = newestFirst
        guard panel.isVisible else { return }
        applyPlacement()
    }

    func close() {
        let wasVisible = panel.isVisible
        removeOutsideClickMonitoring()
        panel.orderOut(nil)
        notifyVisibilityChange(from: wasVisible)
    }

    private func applyPlacement() {
        guard let anchorView, let anchorWindow = anchorView.window,
              let anchorScreenRect = screenRect(for: anchorView, window: anchorWindow) else { return }
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorScreenRect) })
                ?? NSScreen.main else { return }

        let visible = screen.visibleFrame
        let width = min(Metrics.width, visible.width)
        let desiredHeight = min(naturalHeight(for: records.count), min(Metrics.maximumHeight, visible.height))
        let gap: CGFloat = 8
        let above = max(0, visible.maxY - anchorScreenRect.maxY - gap)
        let below = max(0, anchorScreenRect.minY - visible.minY - gap)
        let opensAbove = desiredHeight <= above || (desiredHeight > below && above >= below)
        let available = opensAbove ? above : below
        // Prefer a shorter scrolling list over covering the icon near a screen edge.
        let height = min(desiredHeight, available)
        let rawY = opensAbove
            ? anchorScreenRect.maxY + gap
            : anchorScreenRect.minY - height - gap
        let rawX = anchorScreenRect.midX - width / 2
        let x = min(max(rawX, visible.minX), visible.maxX - width)
        let y = min(max(rawY, visible.minY), visible.maxY - height)
        let scale = screen.backingScaleFactor
        let frame = CGRect(x: (x * scale).rounded() / scale,
                           y: (y * scale).rounded() / scale,
                           width: width,
                           height: height)

        model.width = width
        hostingView?.frame = CGRect(origin: .zero, size: frame.size)
        panel.setFrame(frame, display: true)
    }

    private func screenRect(for view: NSView, window: NSWindow) -> CGRect? {
        guard view.window === window else { return nil }
        let windowRect = view.convert(anchorRect, to: nil)
        return window.convertToScreen(windowRect)
    }

    private func naturalHeight(for count: Int) -> CGFloat {
        guard count > 0 else { return Metrics.emptyHeight }
        let rowCount = CGFloat(count)
        return min(Metrics.maximumHeight,
                   Metrics.headerHeight + Metrics.outerInset * 2 + rowCount * Metrics.rowHeight)
    }

    private func installOutsideClickMonitoring() {
        removeOutsideClickMonitoring()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let point = NSEvent.mouseLocation
            Task { @MainActor [weak self] in self?.closeIfClickOutside(at: point) }
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            let point = NSEvent.mouseLocation
            Task { @MainActor [weak self] in self?.closeIfClickOutside(at: point) }
        }
    }

    private func closeIfClickOutside(at screenPoint: CGPoint) {
        guard panel.isVisible else { return }
        if panel.frame.contains(screenPoint) { return }
        if let anchorView, let window = anchorView.window,
           let anchorScreenRect = screenRect(for: anchorView, window: window),
           anchorScreenRect.contains(screenPoint) { return }
        close()
    }

    private func removeOutsideClickMonitoring() {
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        localMouseMonitor = nil
        globalMouseMonitor = nil
    }

    private func notifyVisibilityChange(from previous: Bool) {
        let current = panel.isVisible
        if current != previous { onVisibilityChange?(current) }
    }
}

private final class ErrorHistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ErrorHistoryPopoverModel: ObservableObject {
    @Published var records: [PetErrorRecord] = []
    @Published var width: CGFloat = 360
    var onDelete: (Set<UUID>) -> Void = { _ in }
}

@MainActor
private struct ErrorHistoryPopoverView: View {
    @ObservedObject var model: ErrorHistoryPopoverModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text("错误历史")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if !model.records.isEmpty {
                    Button(role: .destructive) {
                        model.onDelete(Set(model.records.map(\.id)))
                    } label: {
                        Label("清空全部", systemImage: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .fixedSize()
                    .help("清空所有会话的错误记录和对应提醒")
                    .accessibilityLabel("清空全部错误记录")
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("关闭")
                .accessibilityLabel("关闭错误历史")
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            Divider()

            if model.records.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 25, weight: .regular))
                        .foregroundStyle(.secondary)
                    Text("暂无错误记录")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.records) { record in
                            ErrorHistoryRow(record: record) {
                                model.onDelete([record.id])
                            }
                            if record.id != model.records.last?.id { Divider().padding(.leading, 16) }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.visible)
            }
        }
        .frame(width: model.width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.25), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

@MainActor
private struct ErrorHistoryRow: View {
    let record: PetErrorRecord
    let onDelete: () -> Void

    private var agentColor: Color {
        switch record.source {
        case .mainAgent: return Color.accentColor
        case .subagent: return .purple
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(record.project)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    Spacer(minLength: 2)
                    Text(record.agentLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(agentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(agentColor.opacity(0.1), in: Capsule())
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(record.agentLabel)
                }

                Text(record.occurredAt.formatted(date: .numeric, time: .shortened))
                    .font(.system(size: 10, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Text(record.messagePreview)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.82))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .help(record.message)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onDelete) {
                Label("删除", systemImage: "trash")
                    .font(.system(size: 11, weight: .medium))
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .fixedSize()
            .accessibilityLabel("删除错误记录：\(record.project)")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 11)
        .frame(minHeight: 94, alignment: .center)
        .contentShape(Rectangle())
    }
}
