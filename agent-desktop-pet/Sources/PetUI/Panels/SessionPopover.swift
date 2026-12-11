import AppKit
import PetCore
import SwiftUI

/// 桌宠左键弹出的像素风会话面板。
@MainActor
final class SessionPopoverController {
    private static let autoDismissDelay: UInt64 = 12_000_000_000
    private let model: SettingsModel
    private let acknowledgeError: (String, UUID) -> Void
    private let panel: SessionPopoverPanel
    private var hostingView: NSHostingView<SessionListView>?
    private weak var anchorView: NSView?
    private var anchorScale: CGFloat = 1
    private var tailAtTop = false
    private var tailX = SessionPopoverMetrics.width / 2
    // 点击时保存错误快照，确认错误后的实时状态更新不会清掉正在阅读的详情。
    private var focusedError: SessionInfo?
    private var dismissalTask: Task<Void, Never>?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?

    init(model: SettingsModel, acknowledgeError: @escaping (String, UUID) -> Void) {
        self.model = model
        self.acknowledgeError = acknowledgeError
        panel = SessionPopoverPanel(
            contentRect: CGRect(x: 0, y: 0, width: SessionPopoverMetrics.width, height: 160),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true

        let hostingView = NSHostingView(rootView: SessionListView(
            model: model,
            focusedError: nil,
            tailAtTop: false,
            tailX: SessionPopoverMetrics.width / 2,
            onClose: {}
        ))
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
        self.hostingView = hostingView
        tailX = SessionPopoverMetrics.width / 2
        update(sessionCount: model.sessionDetails.count)
    }

    func toggle(anchor view: NSView, scale: CGFloat, focusedError: SessionInfo? = nil) {
        guard view.window != nil else { return }
        if panel.isVisible && focusedError == nil {
            close()
            return
        }

        anchorView = view
        anchorScale = scale
        self.focusedError = focusedError
        applyPlacement(sessionCount: model.sessionDetails.count)
        panel.orderFrontRegardless()
        installOutsideClickMonitoring()
        dismissalTask?.cancel()
        dismissalTask = nil
        if focusedError == nil { dismissAfterDelay() }
    }

    func update(sessionCount: Int) {
        guard panel.isVisible else { return }
        applyPlacement(sessionCount: sessionCount)
    }

    private func applyPlacement(sessionCount: Int) {
        guard let anchorView, let anchorWindow = anchorView.window,
              let placement = placement(for: anchorView, window: anchorWindow, sessionCount: sessionCount) else {
            return
        }

        tailAtTop = placement.tailAtTop
        tailX = placement.tailX
        hostingView?.rootView = SessionListView(
            model: model,
            focusedError: focusedError,
            tailAtTop: tailAtTop,
            tailX: tailX,
            onClose: { [weak self] in self?.closeAndAcknowledgeFocusedError() }
        )

        panel.setFrame(placement.frame, display: true)
    }

    private func placement(for view: NSView, window: NSWindow,
                           sessionCount: Int) -> SessionPopoverPlacement? {
        let localAnchor = CGPoint(x: BubbleLayer.anchor.x * anchorScale,
                                  y: BubbleLayer.anchor.y * anchorScale)
        let screenAnchor = window.convertPoint(toScreen: view.convert(localAnchor, to: nil))
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(screenAnchor) }) ?? NSScreen.main else {
            return nil
        }

        let visible = screen.visibleFrame
        let size = CGSize(width: SessionPopoverMetrics.width,
                          height: SessionPopoverMetrics.panelHeight(
                            sessionCount: sessionCount, showsError: focusedError != nil))
        let canShowAbove = screenAnchor.y + size.height <= visible.maxY
        let canShowBelow = screenAnchor.y - size.height >= visible.minY
        let showsAbove = canShowAbove || !canShowBelow
        let y = showsAbove
            ? min(screenAnchor.y, visible.maxY - size.height)
            : max(screenAnchor.y - size.height, visible.minY)
        let rawX = min(max(screenAnchor.x - size.width / 2, visible.minX), visible.maxX - size.width)
        let backingScale = screen.backingScaleFactor
        let x = (rawX * backingScale).rounded() / backingScale
        let alignedY = (y * backingScale).rounded() / backingScale
        let tailInset = SessionPopoverMetrics.corner + SessionPopoverMetrics.tailWidth / 2
        let localTailX = min(max(screenAnchor.x - x, tailInset), size.width - tailInset)

        return SessionPopoverPlacement(
            frame: CGRect(origin: CGPoint(x: x, y: alignedY), size: size),
            tailAtTop: !showsAbove,
            tailX: localTailX
        )
    }

    private func dismissAfterDelay() {
        dismissalTask?.cancel()
        dismissalTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.autoDismissDelay)
            } catch {
                return
            }
            self?.close()
        }
    }

    private func installOutsideClickMonitoring() {
        removeOutsideClickMonitoring()
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            Task { @MainActor [weak self] in self?.dismissIfClickOutside() }
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in
            Task { @MainActor [weak self] in self?.dismissIfClickOutside() }
        }
    }

    private func dismissIfClickOutside() {
        guard panel.isVisible else { return }
        let point = NSEvent.mouseLocation
        if panel.frame.contains(point) || anchorView?.window?.frame.contains(point) == true { return }
        close()
    }

    private func close() {
        dismissalTask?.cancel()
        dismissalTask = nil
        removeOutsideClickMonitoring()
        panel.orderOut(nil)
        focusedError = nil
    }

    /// 显式关闭错误详情时确认面板打开时展示的错误快照。
    /// outside click、自动收起和普通面板关闭仍只调用 `close()`。
    private func closeAndAcknowledgeFocusedError() {
        if let acknowledgement = Self.acknowledgement(for: focusedError) {
            // 同步读取 sessionID/errorID，再异步进入 StateStore；若期间出现新错误，
            // StateStore 会因 ID 不同而保留新错误。
            acknowledgeError(acknowledgement.sessionID, acknowledgement.errorID)
        }
        close()
    }

    static func acknowledgement(for session: SessionInfo?) -> PendingErrorAcknowledgement? {
        guard let session, session.hasPendingError, let errorID = session.pendingErrorID else { return nil }
        return PendingErrorAcknowledgement(sessionID: session.id, errorID: errorID)
    }

    private func removeOutsideClickMonitoring() {
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        localMouseMonitor = nil
        globalMouseMonitor = nil
    }
}

struct PendingErrorAcknowledgement: Equatable {
    let sessionID: String
    let errorID: UUID
}

private struct SessionPopoverPlacement {
    let frame: CGRect
    let tailAtTop: Bool
    let tailX: CGFloat
}

private enum SessionPopoverMetrics {
    static let width: CGFloat = 336
    static let tailHeight: CGFloat = 12
    static let tailWidth: CGFloat = 24
    static let corner: CGFloat = 12
    static let rowHeight: CGFloat = 46
    static let errorDetailHeight: CGFloat = 232

    static func listHeight(sessionCount: Int, showsError: Bool) -> CGFloat {
        sessionCount == 0 ? 58 : min(CGFloat(sessionCount) * rowHeight, showsError ? 138 : 276)
    }

    static func panelHeight(sessionCount: Int, showsError: Bool = false) -> CGFloat {
        68 + listHeight(sessionCount: sessionCount, showsError: showsError)
            + (showsError ? errorDetailHeight + 16 : 0)
    }
}

private final class SessionPopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private struct SessionListView: View {
    @ObservedObject var model: SettingsModel
    let focusedError: SessionInfo?
    let tailAtTop: Bool
    let tailX: CGFloat
    let onClose: () -> Void

    private var listHeight: CGFloat {
        SessionPopoverMetrics.listHeight(sessionCount: model.sessionDetails.count,
                                        showsError: focusedError != nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PixelPawMark()
                    .frame(width: 14, height: 14)

                PixelText(text: "会话", size: 14, weight: .bold, color: SessionPopoverPalette.primaryText,
                          tracking: 0.6)

                Spacer(minLength: 8)

                PixelText(text: String(format: "%02d", model.sessionDetails.count), size: 11, weight: .bold,
                          color: SessionPopoverPalette.accent)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(SessionPopoverPalette.countPlate)
                    .overlay(Rectangle().stroke(SessionPopoverPalette.accent, lineWidth: 2))

                Button(action: onClose) {
                    PixelCloseMark()
                        .frame(width: 10, height: 10)
                        .frame(width: 22, height: 22)
                        .background(SessionPopoverPalette.inset)
                        .overlay(Rectangle().stroke(SessionPopoverPalette.secondaryOutline, lineWidth: 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭会话列表")
            }
            .frame(height: 24)

            PixelRule(accented: true)
                .frame(height: 2)
                .padding(.vertical, 7)

            if let focusedError {
                SessionErrorDetail(session: focusedError)
                    .frame(height: SessionPopoverMetrics.errorDetailHeight)

                PixelRule(accented: false)
                    .frame(height: 2)
                    .padding(.vertical, 7)
            }

            if model.sessionDetails.isEmpty {
                PixelText(text: "暂无活跃会话", size: 11, weight: .medium,
                          color: SessionPopoverPalette.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(height: listHeight)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(model.sessionDetails) { session in
                                SessionRow(session: session, isFocused: session.id == focusedError?.id)
                                    .id(session.id)
                            }
                        }
                    }
                    .scrollIndicators(.visible)
                    .onAppear { scrollToError(using: proxy) }
                    .onChange(of: focusedError?.pendingErrorID ?? focusedError?.errorID) { _ in
                        scrollToError(using: proxy)
                    }
                    .onChange(of: model.sessionDetails.map(\.id)) { _ in scrollToError(using: proxy) }
                }
                .frame(height: listHeight)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, tailAtTop ? SessionPopoverMetrics.tailHeight + 8 : 8)
        .padding(.bottom, tailAtTop ? 8 : SessionPopoverMetrics.tailHeight + 8)
        .frame(width: SessionPopoverMetrics.width,
               height: SessionPopoverMetrics.panelHeight(sessionCount: model.sessionDetails.count,
                                                         showsError: focusedError != nil),
               alignment: .top)
        .background {
            let shape = PixelPanelShape(tailAtTop: tailAtTop, tailX: tailX)
            shape
                .fill(SessionPopoverPalette.panel, style: FillStyle(antialiased: false))
                .shadow(color: SessionPopoverPalette.shadow, radius: 0, x: 5, y: 5)
                .overlay(shape.inset(by: 1).stroke(SessionPopoverPalette.outline, lineWidth: 4))
                .overlay(shape.inset(by: 7).stroke(SessionPopoverPalette.accent, lineWidth: 2))
        }
        .preferredColorScheme(.dark)
    }

    private func scrollToError(using proxy: ScrollViewProxy) {
        if let id = focusedError?.id { proxy.scrollTo(id, anchor: .center) }
    }
}

private struct SessionErrorDetail: View {
    let session: SessionInfo
    @State private var copied = false

    private var sessionID: String {
        if session.id.hasPrefix("codex:") { return String(session.id.dropFirst("codex:".count)) }
        if session.id.hasPrefix("magpie:") { return String(session.id.dropFirst("magpie:".count)) }
        return session.id
    }

    private var message: String {
        let rawText: String?
        if session.pendingErrorID != nil || session.hasPendingError {
            // A waiting prompt is not the error body; never show it as a fallback.
            rawText = session.pendingErrorMessage
        } else {
            rawText = session.pendingErrorMessage ?? session.waitingText
        }
        let text = rawText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Codex 会话执行失败，未提供详细错误。" : text
    }

    private var projectPath: String {
        guard let cwd = session.cwd, !cwd.isEmpty else { return "未记录项目路径" }
        return cwd
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PixelText(text: "报错会话", size: 11, weight: .bold, color: SessionPopoverPalette.error)
                Spacer()
                Button(action: copyDetails) {
                    Text(copied ? "已复制" : "复制详情")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SessionPopoverPalette.primaryText)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(SessionPopoverPalette.inset)
                        .overlay(Rectangle().stroke(SessionPopoverPalette.secondaryOutline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("复制项目路径、完整会话 ID 和错误原文")
            }

            PixelText(text: session.project, size: 13, weight: .bold,
                      color: SessionPopoverPalette.primaryText)
                .help(session.project)

            Text(projectPath)
                .font(.system(size: 11))
                .foregroundStyle(SessionPopoverPalette.secondaryText)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(projectPath)
                .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 3) {
                Text("会话 ID")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(SessionPopoverPalette.secondaryText)
                Text(sessionID)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SessionPopoverPalette.primaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(SessionPopoverPalette.primaryText)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SessionPopoverPalette.inset)
            .overlay(Rectangle().stroke(SessionPopoverPalette.error.opacity(0.65), lineWidth: 1))
        }
        .onChange(of: session.pendingErrorID ?? session.errorID) { _ in copied = false }
    }

    private func copyDetails() {
        let details = "项目：\(session.project)\n路径：\(session.cwd ?? "未记录")\n会话 ID：\(sessionID)\n\n\(message)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(details, forType: .string)
        copied = true
    }
}

private struct SessionRow: View {
    let session: SessionInfo
    var isFocused = false

    private var stateColor: Color {
        switch session.state {
        case .offline, .idle: return SessionPopoverPalette.idle
        case .done: return SessionPopoverPalette.done
        case .thinking: return SessionPopoverPalette.thinking
        case .streaming: return SessionPopoverPalette.streaming
        case .toolRunning, .retrying, .waitingApproval: return SessionPopoverPalette.accent
        case .error: return SessionPopoverPalette.error
        case .waitingInput: return SessionPopoverPalette.waitingInput
        }
    }

    private var identity: String {
        session.shortIdentity
    }

    var body: some View {
        HStack(spacing: 9) {
            Rectangle()
                .fill(stateColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 3) {
                PixelText(text: session.project, size: 12, weight: .bold,
                          color: SessionPopoverPalette.primaryText, tracking: 0.1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                PixelText(text: identity, size: 9, weight: .medium,
                          color: SessionPopoverPalette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Rectangle()
                    .fill(stateColor)
                    .frame(width: 4, height: 4)
                PixelText(text: session.state.label, size: 10, weight: .bold, color: stateColor)
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(SessionPopoverPalette.inset)
            .overlay(Rectangle().stroke(stateColor.opacity(0.65), lineWidth: 1))
            .fixedSize()
        }
        .padding(.leading, 4)
        .frame(height: SessionPopoverMetrics.rowHeight)
        .background(isFocused ? SessionPopoverPalette.error.opacity(0.14) : .clear)
        .overlay(Rectangle().stroke(isFocused ? SessionPopoverPalette.error : .clear, lineWidth: 1))
        .overlay(alignment: .bottom) {
            PixelRule(accented: false)
                .frame(height: 1)
                .padding(.leading, 18)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct PixelRule: View {
    let accented: Bool

    var body: some View {
        GeometryReader { geometry in
            SwiftUI.Canvas { context, size in
                let blockWidth: CGFloat = 5
                let gap: CGFloat = 3
                let blockHeight: CGFloat = accented ? 2 : 1
                let y = ((size.height - blockHeight) / 2).rounded(.down)
                var x: CGFloat = 0
                var block = 0
                while x < size.width {
                    let width = min(blockWidth, size.width - x)
                    let rect = CGRect(x: x, y: y, width: width, height: blockHeight)
                    let color = accented && block == 0
                        ? SessionPopoverPalette.accent
                        : SessionPopoverPalette.outline
                    context.fill(Path(rect), with: .color(color))
                    x += blockWidth + gap
                    block += 1
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
}

private struct PixelPanelShape: InsettableShape {
    let tailAtTop: Bool
    let tailX: CGFloat
    var insetAmount: CGFloat = 0

    func path(in originalRect: CGRect) -> Path {
        let rect = originalRect.insetBy(dx: insetAmount, dy: insetAmount)
        let step: CGFloat = 4
        let corner: CGFloat = step * 3
        let tailWidth = SessionPopoverMetrics.tailWidth
        let tailHeight = SessionPopoverMetrics.tailHeight
        let center = tailX
        let bodyTop = tailAtTop ? rect.minY + tailHeight : rect.minY
        let bodyBottom = tailAtTop ? rect.maxY : rect.maxY - tailHeight
        var path = Path()

        path.move(to: CGPoint(x: rect.minX + corner, y: bodyTop))
        if tailAtTop {
            path.addLine(to: CGPoint(x: center - tailWidth / 2, y: bodyTop))
            path.addLine(to: CGPoint(x: center - tailWidth / 3, y: bodyTop - step))
            path.addLine(to: CGPoint(x: center - tailWidth / 3, y: bodyTop - step * 2))
            path.addLine(to: CGPoint(x: center - step, y: bodyTop - step * 2))
            path.addLine(to: CGPoint(x: center - step, y: rect.minY))
            path.addLine(to: CGPoint(x: center + step, y: rect.minY))
            path.addLine(to: CGPoint(x: center + step, y: bodyTop - step * 2))
            path.addLine(to: CGPoint(x: center + tailWidth / 3, y: bodyTop - step * 2))
            path.addLine(to: CGPoint(x: center + tailWidth / 3, y: bodyTop - step))
            path.addLine(to: CGPoint(x: center + tailWidth / 2, y: bodyTop))
        }

        path.addLine(to: CGPoint(x: rect.maxX - corner, y: bodyTop))
        path.addLine(to: CGPoint(x: rect.maxX - corner + step, y: bodyTop + step))
        path.addLine(to: CGPoint(x: rect.maxX - step, y: bodyTop + step))
        path.addLine(to: CGPoint(x: rect.maxX - step, y: bodyTop + step * 2))
        path.addLine(to: CGPoint(x: rect.maxX, y: bodyTop + step * 2))
        path.addLine(to: CGPoint(x: rect.maxX, y: bodyBottom - step * 2))
        path.addLine(to: CGPoint(x: rect.maxX - step, y: bodyBottom - step * 2))
        path.addLine(to: CGPoint(x: rect.maxX - step, y: bodyBottom - step))
        path.addLine(to: CGPoint(x: rect.maxX - corner + step, y: bodyBottom - step))
        path.addLine(to: CGPoint(x: rect.maxX - corner, y: bodyBottom))

        if !tailAtTop {
            path.addLine(to: CGPoint(x: center + tailWidth / 2, y: bodyBottom))
            path.addLine(to: CGPoint(x: center + tailWidth / 3, y: bodyBottom + step))
            path.addLine(to: CGPoint(x: center + tailWidth / 3, y: bodyBottom + step * 2))
            path.addLine(to: CGPoint(x: center + step, y: bodyBottom + step * 2))
            path.addLine(to: CGPoint(x: center + step, y: rect.maxY))
            path.addLine(to: CGPoint(x: center - step, y: rect.maxY))
            path.addLine(to: CGPoint(x: center - step, y: bodyBottom + step * 2))
            path.addLine(to: CGPoint(x: center - tailWidth / 3, y: bodyBottom + step * 2))
            path.addLine(to: CGPoint(x: center - tailWidth / 3, y: bodyBottom + step))
            path.addLine(to: CGPoint(x: center - tailWidth / 2, y: bodyBottom))
        }

        path.addLine(to: CGPoint(x: rect.minX + corner, y: bodyBottom))
        path.addLine(to: CGPoint(x: rect.minX + corner - step, y: bodyBottom - step))
        path.addLine(to: CGPoint(x: rect.minX + step, y: bodyBottom - step))
        path.addLine(to: CGPoint(x: rect.minX + step, y: bodyBottom - step * 2))
        path.addLine(to: CGPoint(x: rect.minX, y: bodyBottom - step * 2))
        path.addLine(to: CGPoint(x: rect.minX, y: bodyTop + step * 2))
        path.addLine(to: CGPoint(x: rect.minX + step, y: bodyTop + step * 2))
        path.addLine(to: CGPoint(x: rect.minX + step, y: bodyTop + step))
        path.addLine(to: CGPoint(x: rect.minX + corner - step, y: bodyTop + step))
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> some InsettableShape {
        var shape = self
        shape.insetAmount += amount
        return shape
    }
}

private struct PixelPawMark: View {
    private let rows = ["#.#.#", "#####", ".###.", "..#.."]

    var body: some View {
        SwiftUI.Canvas { context, size in
            let cell = min(size.width / 5, size.height / CGFloat(rows.count))
            let originX = ((size.width - cell * 5) / 2).rounded(.down)
            let originY = ((size.height - cell * CGFloat(rows.count)) / 2).rounded(.down)
            for (rowIndex, row) in rows.enumerated() {
                for (columnIndex, pixel) in row.enumerated() where pixel == "#" {
                    let rect = CGRect(x: originX + CGFloat(columnIndex) * cell,
                                      y: originY + CGFloat(rowIndex) * cell,
                                      width: cell, height: cell)
                    context.fill(Path(rect), with: .color(SessionPopoverPalette.accent))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct PixelCloseMark: View {
    var body: some View {
        SwiftUI.Canvas { context, size in
            let cell = min(size.width, size.height) / 5
            for index in 0..<5 {
                for column in [index, 4 - index] {
                    let rect = CGRect(x: CGFloat(column) * cell,
                                      y: CGFloat(index) * cell,
                                      width: cell, height: cell)
                    context.fill(Path(rect), with: .color(SessionPopoverPalette.primaryText))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct PixelText: View {
    let text: String
    let size: CGFloat
    let weight: Font.Weight
    let color: Color
    var tracking: CGFloat = 0

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: weight, design: .monospaced))
            .tracking(tracking)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

private enum SessionPopoverPalette {
    static let panel = Color(hex: 0x18111F)
    static let inset = Color(hex: 0x241B2C)
    static let countPlate = Color(hex: 0x331212)
    static let outline = Color(hex: 0x01000A)
    static let secondaryOutline = Color(hex: 0x4A5062)
    static let shadow = Color(hex: 0x09080D)
    static let primaryText = Color(hex: 0xF6F7F7)
    static let secondaryText = Color(hex: 0xAFBFCE)
    static let accent = Color(hex: 0xF66E17)
    static let idle = Color(hex: 0x818793)
    static let done = Color(hex: 0x8AC896)
    static let thinking = Color(hex: 0x60A6D2)
    static let streaming = Color(hex: 0x54CBB7)
    static let error = Color(hex: 0xEF755C)
    static let waitingInput = Color(hex: 0xC79BE8)
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}
