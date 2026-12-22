import AppKit
import PetCore
import SwiftUI

/// Non-activating history panel anchored to its menu-bar entry point.
@MainActor
final class MessageHistoryPopoverController {
    private enum Metrics {
        static let width: CGFloat = 412
        static let maximumHeight: CGFloat = 520
        static let headerHeight: CGFloat = 66
        static let emptyHeight: CGFloat = 190
        static let errorRowHeight: CGFloat = 130
        static let completionRowHeight: CGFloat = 88
        static let rowSpacing: CGFloat = 8
        static let outerInset: CGFloat = 12
    }

    private let panel: NSPanel
    private let onDelete: (Set<UUID>, Set<UUID>) -> Void
    private var model: MessageHistoryPopoverModel?
    private var hostingView: NSHostingView<MessageHistoryPopoverView>?
    private var contentContainer: NSView?
    private weak var anchorView: NSView?
    private var anchorRect = CGRect.zero
    /// Keep the source records intact while the panel is hidden. Do not build
    /// view models or sort them until the user opens the history.
    private var errorRecords: [PetErrorRecord] = []
    private var completionRecords: [CompletionHistoryRecord] = []
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var anchorObservers: [NSObjectProtocol] = []

    var onVisibilityChange: ((Bool) -> Void)?
    var isVisible: Bool { panel.isVisible }

    convenience init(onDelete: @escaping (Set<UUID>, Set<UUID>) -> Void) {
        let panel = MessageHistoryPanel(
            contentRect: CGRect(x: 0, y: 0, width: Metrics.width, height: Metrics.emptyHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.init(panel: panel, onDelete: onDelete)
    }

    /// Allows lifecycle checks to use an isolated panel instance.
    init(panel: NSPanel, onDelete: @escaping (Set<UUID>, Set<UUID>) -> Void) {
        self.panel = panel
        self.onDelete = onDelete
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
    }

    /// Builds an isolated view for visual checks without opening or mutating
    /// the live history panel.
    static func snapshotView(errors: [PetErrorRecord], completions: [CompletionHistoryRecord] = [],
                             size: CGSize) -> NSView {
        let model = MessageHistoryPopoverModel(size: size)
        model.replace(errors: errors, completions: completions)
        let host = NSHostingView(rootView: MessageHistoryPopoverView(model: model, onClose: {}))
        host.frame = CGRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        return host
    }

    /// `anchorRect` is expressed in the supplied view's local coordinates.
    func toggle(anchor: NSView, anchorRect: CGRect) {
        guard anchor.window != nil else { return }
        if panel.isVisible {
            close()
            return
        }

        show(anchor: anchor, anchorRect: anchorRect)
    }

    /// Presents the history if needed and moves it to the current menu-bar anchor.
    func show(anchor: NSView, anchorRect: CGRect) {
        guard anchor.window != nil else { return }
        let wasVisible = panel.isVisible

        installContentIfNeeded()
        anchorView = anchor
        self.anchorRect = anchorRect
        model?.replace(errors: errorRecords, completions: completionRecords)
        applyPlacement()
        panel.orderFrontRegardless()
        installAnchorMonitoring()
        if !wasVisible { installOutsideClickMonitoring() }
        notifyVisibilityChange(from: wasVisible)
    }

    /// Hidden updates are retained as source data only. A visible list rebuilds
    /// its small display cache only when the actual records changed.
    func update(errors: [PetErrorRecord], completions: [CompletionHistoryRecord]) {
        guard errors != errorRecords || completions != completionRecords else { return }
        let needsPlacement = errors.count != errorRecords.count || completions.count != completionRecords.count
        errorRecords = errors
        completionRecords = completions
        guard panel.isVisible, let model else { return }
        model.replace(errors: errors, completions: completions)
        if needsPlacement { applyPlacement() }
    }

    func close() {
        let wasVisible = panel.isVisible
        removeOutsideClickMonitoring()
        removeAnchorMonitoring()
        panel.orderOut(nil)
        panel.contentView = nil
        hostingView = nil
        contentContainer = nil
        model = nil
        anchorView = nil
        anchorRect = .zero
        notifyVisibilityChange(from: wasVisible)
    }

    private func installContentIfNeeded() {
        guard hostingView == nil else { return }
        let model = MessageHistoryPopoverModel(size: CGSize(width: Metrics.width, height: Metrics.emptyHeight))
        model.onDelete = { [weak self] errorIDs, completionIDs in
            guard let self else { return }
            self.errorRecords.removeAll { errorIDs.contains($0.id) }
            self.completionRecords.removeAll { completionIDs.contains($0.id) }
            self.applyPlacement()
            self.onDelete(errorIDs, completionIDs)
        }

        let host = NSHostingView(rootView: MessageHistoryPopoverView(model: model, onClose: { [weak self] in
            self?.close()
        }))
        let container = NSView(frame: CGRect(origin: .zero, size: model.size))
        container.translatesAutoresizingMaskIntoConstraints = false
        host.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        panel.contentView = container
        self.model = model
        hostingView = host
        contentContainer = container
    }

    private func applyPlacement() {
        guard let model, let hostingView, let contentContainer,
              let anchorView, let anchorWindow = anchorView.window,
              let anchorScreenRect = screenRect(for: anchorView, window: anchorWindow) else { return }
        guard let screen = anchorWindow.screen
                ?? NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchorScreenRect.midX,
                                                                           y: anchorScreenRect.midY)) })
                ?? NSScreen.main else { return }

        let frame = Self.placementFrame(anchor: anchorScreenRect, visibleFrame: screen.visibleFrame,
                                        backingScaleFactor: screen.backingScaleFactor,
                                        errorCount: errorRecords.count, completionCount: completionRecords.count)

        if model.size != frame.size { model.size = frame.size }
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        // Keep a fixed AppKit container at the panel's content origin. The
        // hosting view is constrained to all four edges, avoiding frame and
        // bounds drift when the panel is closed and presented again.
        let contentFrame = CGRect(origin: .zero, size: frame.size)
        contentContainer.frame = contentFrame
        contentContainer.bounds = contentFrame
        contentContainer.needsLayout = true
        contentContainer.layoutSubtreeIfNeeded()
        hostingView.needsLayout = true
        hostingView.layoutSubtreeIfNeeded()
    }

    static func placementFrame(anchor: CGRect, visibleFrame: CGRect, backingScaleFactor: CGFloat,
                               errorCount: Int, completionCount: Int) -> CGRect {
        let visible = visibleFrame
        let width = min(Metrics.width, visible.width)
        let count = errorCount + completionCount
        let naturalHeight = count == 0 ? Metrics.emptyHeight
            : Metrics.headerHeight + Metrics.outerInset * 2
                + CGFloat(errorCount) * Metrics.errorRowHeight
                + CGFloat(completionCount) * Metrics.completionRowHeight
                + CGFloat(count - 1) * Metrics.rowSpacing
        let desiredHeight = min(naturalHeight, Metrics.maximumHeight, visible.height)
        let gap: CGFloat = 8
        let above = max(0, visible.maxY - anchor.maxY - gap)
        let below = max(0, anchor.minY - visible.minY - gap)
        let opensAbove = desiredHeight <= above || (desiredHeight > below && above >= below)
        let available = opensAbove ? above : below
        let height = min(desiredHeight, available)
        let rawY = opensAbove
            ? anchor.maxY + gap
            : anchor.minY - height - gap
        let rawX = anchor.midX - width / 2
        let x = min(max(rawX, visible.minX), visible.maxX - width)
        let y = min(max(rawY, visible.minY), visible.maxY - height)
        let scale = max(1, backingScaleFactor)
        return CGRect(x: min(max((x * scale).rounded() / scale, visible.minX), visible.maxX - width),
                      y: min(max((y * scale).rounded() / scale, visible.minY), visible.maxY - height),
                      width: width, height: height)
    }

    private func screenRect(for view: NSView, window: NSWindow) -> CGRect? {
        guard view.window === window else { return nil }
        return window.convertToScreen(view.convert(anchorRect, to: nil))
    }

    private func installAnchorMonitoring() {
        removeAnchorMonitoring()
        guard let window = anchorView?.window else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeScreenNotification] {
            anchorObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyPlacement() }
            })
        }
        anchorObservers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPlacement() }
        })
        anchorObservers.append(center.addObserver(forName: NSWindow.willCloseNotification,
                                                  object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
    }

    private func removeAnchorMonitoring() {
        for observer in anchorObservers { NotificationCenter.default.removeObserver(observer) }
        anchorObservers.removeAll()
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

private final class MessageHistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct MessageHistoryRecord: Identifiable, Equatable {
    enum ID: Hashable {
        case error(UUID)
        case completion(UUID)
    }

    enum Content: Equatable {
        case error(PetErrorRecord)
        case completion(CompletionHistoryRecord)
    }

    let content: Content
    let project: String
    let title: String?
    let occurredAt: Date
    let dateLabel: String
    let messagePreview: String?

    var id: ID {
        switch content {
        case .error(let record): return .error(record.id)
        case .completion(let record): return .completion(record.id)
        }
    }

    init(error record: PetErrorRecord) {
        content = .error(record)
        project = record.project
        title = nil
        occurredAt = record.occurredAt
        dateLabel = record.occurredAt.formatted(date: .numeric, time: .standard)
        messagePreview = record.messagePreview
    }

    init(completion record: CompletionHistoryRecord) {
        content = .completion(record)
        project = record.project
        let normalizedTitle = record.title?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        title = normalizedTitle?.isEmpty == false ? normalizedTitle : nil
        occurredAt = record.completedAt
        dateLabel = record.completedAt.formatted(date: .numeric, time: .standard)
        messagePreview = nil
    }

    var displayTitle: String { title ?? project }
    var projectSubtitle: String? { title == nil ? nil : project }

    var errorRecord: PetErrorRecord? {
        guard case .error(let record) = content else { return nil }
        return record
    }
}

@MainActor
final class MessageHistoryPopoverModel: ObservableObject {
    @Published private(set) var records: [MessageHistoryRecord] = []
    @Published var size: CGSize
    var onDelete: (Set<UUID>, Set<UUID>) -> Void = { _, _ in }

    init(size: CGSize) { self.size = size }

    func replace(errors: [PetErrorRecord], completions: [CompletionHistoryRecord]) {
        let previous = Dictionary(uniqueKeysWithValues: self.records.map { ($0.id, $0) })
        var messages = errors.map { error in
            if let cached = previous[.error(error.id)], cached.content == .error(error) { return cached }
            return MessageHistoryRecord(error: error)
        }
        for completion in completions {
            if let cached = previous[.completion(completion.id)], cached.content == .completion(completion) {
                messages.append(cached)
            } else {
                messages.append(MessageHistoryRecord(completion: completion))
            }
        }
        messages.sort { $0.occurredAt > $1.occurredAt }
        if messages != records { records = messages }
    }

    func delete(_ ids: Set<MessageHistoryRecord.ID>) {
        guard !ids.isEmpty else { return }
        var errorIDs: Set<UUID> = []
        var completionIDs: Set<UUID> = []
        for id in ids {
            switch id {
            case .error(let errorID): errorIDs.insert(errorID)
            case .completion(let completionID): completionIDs.insert(completionID)
            }
        }
        records.removeAll { ids.contains($0.id) }
        onDelete(errorIDs, completionIDs)
    }
}

@MainActor
private struct MessageHistoryPopoverView: View {
    @ObservedObject var model: MessageHistoryPopoverModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header

            if model.records.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.records) { item in
                            MessageHistoryRow(item: item) {
                                model.delete([item.id])
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                }
                .scrollIndicators(.visible)
            }
        }
        .frame(width: model.size.width, height: model.size.height, alignment: .top)
        .background(ErrorHistoryPalette.background,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ErrorHistoryPalette.line, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(ErrorHistoryPalette.accent)
                .frame(width: 32, height: 32)
                .background(ErrorHistoryPalette.iconPlate,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("AEGIS")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .tracking(1.1)
                        .foregroundStyle(ErrorHistoryPalette.secondary)
                    Text("消息记录")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ErrorHistoryPalette.text)
                    Text("\(model.records.count)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(ErrorHistoryPalette.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ErrorHistoryPalette.countPlate, in: Capsule())
                }
                Text("按时间排列")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(ErrorHistoryPalette.secondary)
            }

            Spacer(minLength: 4)

            Button {
                model.delete(Set(model.records.map(\.id)))
            } label: {
                Label("清空全部", systemImage: "trash")
                    .font(.system(size: 10.5, weight: .medium))
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(model.records.isEmpty
                                     ? ErrorHistoryPalette.secondary.opacity(0.55)
                                     : ErrorHistoryPalette.destructive)
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(model.records.isEmpty)
            .background(ErrorHistoryPalette.controlBackground,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .help("清空全部错误与任务完成记录")
            .accessibilityLabel("清空全部消息记录")

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ErrorHistoryPalette.secondary)
                    .frame(width: 28, height: 28)
                    .background(ErrorHistoryPalette.controlBackground, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("关闭")
            .accessibilityLabel("关闭消息记录")

        }
        .padding(.horizontal, 14)
        .frame(height: 66)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 23, weight: .regular))
                .foregroundStyle(ErrorHistoryPalette.accent.opacity(0.75))
            Text("暂无消息记录")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ErrorHistoryPalette.text)
            Text("Codex 任务完成或出错后，记录会显示在这里。")
                .font(.system(size: 11))
                .foregroundStyle(ErrorHistoryPalette.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 8)
    }
}

@MainActor
private struct MessageHistoryRow: View {
    let item: MessageHistoryRecord
    let onDelete: () -> Void
    @State private var isExpanded = false
    @State private var isDeleteHovered = false
    @State private var didCopy = false

    private var errorRecord: PetErrorRecord? { item.errorRecord }
    private var hasFullText: Bool {
        guard let errorRecord else { return false }
        return errorRecord.message != item.messagePreview || errorRecord.message.count > 72
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 8) {
                Text(item.displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ErrorHistoryPalette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .help(item.displayTitle)

                Spacer(minLength: 4)

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isDeleteHovered
                                         ? ErrorHistoryPalette.destructive
                                         : ErrorHistoryPalette.secondary)
                        .frame(width: 26, height: 26)
                        .background(isDeleteHovered
                                    ? ErrorHistoryPalette.destructive.opacity(0.10)
                                    : .clear,
                                    in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { isDeleteHovered = $0 }
                .help("删除消息记录：\(item.project)")
                .accessibilityLabel("删除消息记录：\(item.project)")
            }

            if let projectSubtitle = item.projectSubtitle {
                Text("项目：\(projectSubtitle)")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(ErrorHistoryPalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("项目：\(projectSubtitle)")
            }

            HStack(spacing: 7) {
                if let errorRecord {
                    Label("错误", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(ErrorHistoryPalette.destructive)
                    Text(errorRecord.agentLabel)
                        .foregroundStyle(ErrorHistoryPalette.secondary)
                        .truncationMode(.tail)
                        .help(errorRecord.agentLabel)
                } else {
                    Label("任务完成", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(ErrorHistoryPalette.completion)
                }
                Text("·")
                    .foregroundStyle(ErrorHistoryPalette.tertiary)
                Text(item.dateLabel)
                    .font(.system(size: 10, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(ErrorHistoryPalette.secondary)
                    .layoutPriority(1)
            }
            .font(.system(size: 10.5, weight: .medium))
            .labelStyle(.titleAndIcon)
            .lineLimit(1)

            if let errorRecord, let preview = item.messagePreview {
                Text(isExpanded ? errorRecord.message : preview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(ErrorHistoryPalette.text.opacity(0.88))
                    .lineSpacing(2)
                    .lineLimit(isExpanded ? nil : 3)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if hasFullText {
                HStack(spacing: 8) {
                    Button(isExpanded ? "收起" : "查看完整错误") {
                        isExpanded.toggle()
                        didCopy = false
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ErrorHistoryPalette.accent)
                    .accessibilityHint(isExpanded ? "收起完整错误内容" : "展开并阅读完整错误内容")

                    Spacer()

                    if isExpanded {
                        Button(didCopy ? "已复制" : "复制详情", action: copyDetails)
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(ErrorHistoryPalette.secondary)
                            .help("复制项目、代理信息、时间和完整错误")
                            .accessibilityLabel(didCopy ? "错误详情已复制" : "复制完整错误详情")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: errorRecord == nil ? 72 : 108, alignment: .topLeading)
        .background(ErrorHistoryPalette.card,
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onChange(of: item.id) { _ in
            isExpanded = false
            didCopy = false
        }
        .accessibilityElement(children: .contain)
    }

    private func copyDetails() {
        guard let errorRecord else { return }
        let details = "项目：\(errorRecord.project)\n代理：\(errorRecord.agentLabel)\n时间：\(item.dateLabel)\n\n\(errorRecord.message)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(details, forType: .string)
        didCopy = true
    }
}

private enum ErrorHistoryPalette {
    static let background = adaptive(light: 0xFAFBFD, dark: 0x202329)
    static let text = adaptive(light: 0x20232B, dark: 0xEFF1F5)
    static let secondary = adaptive(light: 0x747B88, dark: 0xA1A8B4)
    static let tertiary = adaptive(light: 0x9AA1AC, dark: 0x777F8B)
    static let line = adaptive(light: 0xE1E5EC, dark: 0x353A43)
    static let card = adaptive(light: 0xF1F3F6, dark: 0x292D35)
    static let controlBackground = adaptive(light: 0xF0F2F5, dark: 0x2A2E36)
    static let countPlate = adaptive(light: 0xE9EDF3, dark: 0x333A45)
    static let iconPlate = adaptive(light: 0xEDF1F8, dark: 0x2B3340)
    static let accent = adaptive(light: 0x506A9C, dark: 0xA5B8E2)
    static let destructive = adaptive(light: 0xA34848, dark: 0xD99797)
    static let completion = adaptive(light: 0x49836B, dark: 0x89C5A5)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let value = isDark ? dark : light
            return NSColor(srgbRed: Double((value >> 16) & 0xFF) / 255,
                           green: Double((value >> 8) & 0xFF) / 255,
                           blue: Double(value & 0xFF) / 255,
                           alpha: 1)
        })
    }
}
