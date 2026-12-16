import AppKit
import PetCore

/// Runs the Codex listener and owns the floating icon's edge behavior.
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let pipe = EventPipe()
    private let store = StateStore(errorHistoryURL: PetPaths.standard.errorHistory)
    private let renderer: PetRenderer = RendererFactory.make()
    private let contextMenu = StatusMenu()
    private let expandedSize = Canvas.size

    private var isTerminating = false
    private var terminationTask: Task<Void, Never>?
    private var panel: PetPanel!
    private var petView: PetView!
    private var clock: DisplayClock!
    private var latestSnapshot = PetSnapshot.initial
    private var edgeHiding = PetEdgeHidingState()
    private var edgeHideTask: Task<Void, Never>?
    private var completionPresentation = CompletionPresentation()
    private var pointerInsidePanel = false

    private lazy var errorHistoryPopover = ErrorHistoryPopoverController { [weak self] ids in
        guard let self else { return }
        Task { [store] in await store.deleteErrorRecords(ids: ids) }
    }

    private lazy var eventListening = EventListeningCoordinator(
        dependencies: .live(paths: .standard, pipe: pipe, store: store)
    ) { [weak self] status in
        self?.contextMenu.setListenerStatus(status.text)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildPanel()
        contextMenu.onQuit = { NSApp.terminate(nil) }
        Task { [store, pipe] in await store.consume(pipe) }
        Task { [weak self, store] in
            for await snapshot in store.snapshots { self?.didReceive(snapshot) }
        }
        eventListening.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        let shutdown = prepareForTermination()
        Task {
            await shutdown.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { _ = prepareForTermination() }

    private func prepareForTermination() -> Task<Void, Never> {
        if let terminationTask { return terminationTask }
        isTerminating = true
        edgeHideTask?.cancel()
        errorHistoryPopover.close()
        clock?.stop()
        let listening = eventListening
        let shutdown = Task { await listening.shutdown() }
        terminationTask = shutdown
        return shutdown
    }

    private func buildPanel() {
        panel = PetPanel(size: expandedSize)
        petView = PetView(renderer: renderer)
        petView.frame = CGRect(origin: .zero, size: expandedSize)
        panel.contentView = petView
        panel.setFrameOrigin(PanelPlacement.restore(size: expandedSize, scale: 1))
        petView.contextMenu = contextMenu.build()
        petView.onClick = { [weak self] target in self?.handleClick(target) }
        petView.onDragStart = { [weak self] in self?.beginDrag() }
        petView.onDragEnd = { [weak self] origin in self?.finishDrag(origin) }
        petView.onRevealFromEdge = { [weak self] animated in self?.revealFromEdge(animated: animated) }
        petView.onPointerEnter = { [weak self] in self?.pointerEntered() }
        petView.onPointerExit = { [weak self] in self?.scheduleEdgeHide() }
        errorHistoryPopover.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            if visible { self.edgeHideTask?.cancel() } else { self.scheduleEdgeHide() }
        }

        if let dock = PetEdgeGeometry.restoredDock(for: panel.frame, scale: 1, among: edgeScreens) {
            edgeHiding.finishDrag(at: dock)
            applyEdgePlacement(animated: false)
        }
        panel.orderFrontRegardless()
        petView.updateMousePassThrough(mouse: petView.canvasPoint(fromScreen: NSEvent.mouseLocation))

        clock = DisplayClock(view: petView) { [weak self] time in self?.tick(time) }
        clock.setPreferredFPS(renderer.preferredFPS)
        clock.start()
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private var edgeScreens: [PetEdgeScreen] {
        NSScreen.screens.enumerated().map { index, screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return PetEdgeScreen(id: number?.stringValue ?? "screen-\(index)", visibleFrame: screen.visibleFrame)
        }
    }

    private func tick(_ time: CFTimeInterval) {
        guard panel.isVisible else { return }
        updateEdgeHover()
        if edgeHiding.isCollapsed {
            petView.updateMousePassThrough(mouse: petView.canvasPoint(fromScreen: NSEvent.mouseLocation))
            clock.setPreferredFPS(10)
            return
        }
        renderer.update(time: time, mouse: nil, screenCenter: nil)
        petView.updateMousePassThrough(mouse: petView.canvasPoint(fromScreen: NSEvent.mouseLocation))
        clock.setPreferredFPS(renderer.preferredFPS)
    }

    @objc private func occlusionChanged() {
        if panel.occlusionState.contains(.visible) {
            clock.start()
        } else {
            clock.stop()
            renderer.suspend()
        }
    }

    private func beginDrag() {
        errorHistoryPopover.close()
        edgeHideTask?.cancel()
        edgeHiding.beginDrag()
    }

    private func finishDrag(_ origin: CGPoint) {
        let frame = CGRect(origin: origin, size: expandedSize)
        guard let screen = PetEdgeGeometry.screen(for: frame, among: edgeScreens) else {
            edgeHiding.finishDrag(at: nil)
            return
        }

        let dock = PetEdgeGeometry.dock(for: frame, scale: 1, in: screen)
        edgeHiding.finishDrag(at: dock)
        if let dock {
            PanelPlacement.save(dock.expandedFrame.origin)
            applyEdgePlacement(animated: true)
        } else {
            let target = PetEdgeGeometry.clamped(origin, size: expandedSize, scale: 1,
                                                 in: screen.visibleFrame)
            setPanelFrame(CGRect(origin: target, size: expandedSize), animated: true)
            PanelPlacement.save(target)
        }
    }

    private func pointerEntered() {
        // Hover and context menus keep the docked avatar in place. Only dragging
        // or a pending error needs the larger canvas.
        edgeHideTask?.cancel()
    }

    private func updateEdgeHover() {
        let inside = panel.frame.contains(NSEvent.mouseLocation)
        guard inside != pointerInsidePanel else { return }
        pointerInsidePanel = inside
        if inside { pointerEntered() } else { scheduleEdgeHide() }
    }

    private func revealFromEdge(animated: Bool) {
        guard edgeHiding.dock != nil else { return }
        edgeHideTask?.cancel()
        edgeHiding.reveal()
        applyEdgePlacement(animated: animated)
    }

    private func scheduleEdgeHide() {
        edgeHideTask?.cancel()
        guard !isTerminating, edgeHiding.dock != nil, !edgeHiding.isCollapsed,
              !edgeHiding.isDragging, !edgeHiding.isPinnedOpen,
              !errorHistoryPopover.isVisible else { return }
        edgeHideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
            guard let self, !self.isTerminating,
                  !self.edgeHiding.isPinnedOpen,
                  !self.panel.frame.contains(NSEvent.mouseLocation), !self.petView.isDragging,
                  !self.petView.isContextMenuOpen, !self.errorHistoryPopover.isVisible else { return }
            self.edgeHiding.pointerLeft()
            self.applyEdgePlacement(animated: true)
        }
    }

    private func applyEdgePlacement(animated: Bool) {
        guard let dock = edgeHiding.dock,
              let screen = edgeScreens.first(where: { $0.id == dock.screenID }) else { return }
        let collapsed = edgeHiding.isCollapsed
        let edge = collapsed ? dock.edge : nil
        if petView.collapsedEdge != edge { petView.collapsedEdge = edge }
        let target = collapsed ? PetEdgeGeometry.handleFrame(for: dock, in: screen)
            : PetEdgeGeometry.revealedFrame(for: dock, in: screen)
        if collapsed { renderer.suspend() }
        setPanelFrame(target, animated: animated)
        petView.updateMousePassThrough(mouse: petView.canvasPoint(fromScreen: NSEvent.mouseLocation))
    }

    private func setPanelFrame(_ target: CGRect, animated: Bool) {
        guard panel.frame != target else {
            synchronizePetViewToPanelContent()
            return
        }
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.18
                panel.animator().setFrame(target, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in self?.synchronizePetViewToPanelContent() }
            })
        } else {
            panel.setFrame(target, display: true)
            synchronizePetViewToPanelContent()
        }
    }

    private func synchronizePetViewToPanelContent() {
        let size = panel.contentRect(forFrameRect: panel.frame).size
        let contentRect = CGRect(origin: .zero, size: size)
        if petView.frame != contentRect { petView.frame = contentRect }
        if petView.bounds != contentRect { petView.bounds = contentRect }
        petView.setNeedsDisplay(contentRect)
    }

    @objc private func screensChanged() {
        guard !petView.isDragging else { return }
        if let dock = edgeHiding.dock,
           let relocated = PetEdgeGeometry.relocated(dock, size: expandedSize, scale: 1, among: edgeScreens) {
            edgeHiding.relocate(to: relocated)
            PanelPlacement.save(relocated.expandedFrame.origin)
            applyEdgePlacement(animated: false)
        } else if let screen = PetEdgeGeometry.screen(for: panel.frame, among: edgeScreens) {
            let origin = PetEdgeGeometry.clamped(panel.frame.origin, size: expandedSize, scale: 1,
                                                 in: screen.visibleFrame)
            setPanelFrame(CGRect(origin: origin, size: expandedSize), animated: false)
            PanelPlacement.save(origin)
        }
    }

    private func didReceive(_ snapshot: PetSnapshot) {
        guard !isTerminating else { return }
        latestSnapshot = snapshot
        completionPresentation.observe(snapshot, now: Date())
        updatePresentation()
        errorHistoryPopover.update(records: snapshot.errorRecords)

        petView.updateMousePassThrough(mouse: petView.canvasPoint(fromScreen: NSEvent.mouseLocation))
    }

    private func updatePresentation() {
        let snapshot = latestSnapshot
        let hadPendingError = edgeHiding.hasPendingError
        let hadCompletionNotice = edgeHiding.hasCompletionNotice
        let hasPendingError = snapshot.sessions.contains(where: \.hasPendingError)
        let hasCompletionNotice = completionPresentation.visibleNotice(in: snapshot) != nil
        edgeHiding.setPendingError(hasPendingError)
        edgeHiding.setCompletionNotice(hasCompletionNotice)
        if hadPendingError != hasPendingError || hadCompletionNotice != hasCompletionNotice {
            edgeHideTask?.cancel()
            if hasPendingError || hasCompletionNotice {
                edgeHiding.reveal()
            } else if (hadPendingError && !hasPendingError)
                        || (hadCompletionNotice && !hasCompletionNotice) {
                // Keep the icon steady during the click; the normal pointer
                // leave rule retracts it after the user has viewed the notice.
                edgeHiding.reveal()
            }
            applyEdgePlacement(animated: true)
            if !edgeHiding.isPinnedOpen { scheduleEdgeHide() }
        }

        renderer.apply(completionPresentation.renderingSnapshot(from: snapshot))
        if completionPresentation.takeWindowRevealRequest(in: snapshot), !panel.isVisible {
            panel.orderFrontRegardless()
        }
        petView.updateMousePassThrough(mouse: petView.canvasPoint(fromScreen: NSEvent.mouseLocation))
    }

    private func handleClick(_ target: HitTarget) {
        switch target {
        case .pet:
            viewErrorHistory()
        case .bubble:
            let completionID = completionPresentation.visibleNotice(in: latestSnapshot)?.id
            switch Self.bubbleAcknowledgement(in: latestSnapshot, displayedCompletionID: completionID) {
            case .completion(let id):
                if completionPresentation.acknowledge(id, in: latestSnapshot) { updatePresentation() }
            case .error:
                viewErrorHistory()
            case nil:
                break
            }
        }
    }

    private func viewErrorHistory() {
        let wasVisible = errorHistoryPopover.isVisible
        let anchorRect = petView.collapsedEdge != nil ? petView.bounds : Canvas.avatarFrame
        errorHistoryPopover.toggle(anchor: petView, anchorRect: anchorRect)
        if !wasVisible {
            // Viewing the history acknowledges the displayed reminder. Its
            // persistent record remains available in the panel.
            acknowledgeFocusedError()
        }
    }

    private func acknowledgeFocusedError() {
        guard let session = Self.focusedPendingError(in: latestSnapshot),
              let errorID = session.pendingErrorID else { return }
        Task { [store] in await store.acknowledgeError(sessionID: session.id, errorID: errorID) }
    }

    static func focusedPendingError(in snapshot: PetSnapshot) -> SessionInfo? {
        if let primary = snapshot.primary, primary.hasPendingError { return primary }
        return snapshot.sessions.last(where: \.hasPendingError)
    }

    static func errorToAcknowledge(for target: HitTarget, in snapshot: PetSnapshot) -> SessionInfo? {
        switch target {
        case .pet, .bubble: return focusedPendingError(in: snapshot)
        }
    }

    enum BubbleAcknowledgement: Equatable {
        case completion(CompletionPresentation.Notice.ID)
        case error(SessionInfo)
    }

    static func bubbleAcknowledgement(in snapshot: PetSnapshot,
                                      displayedCompletionID: CompletionPresentation.Notice.ID?) -> BubbleAcknowledgement? {
        if let displayedCompletionID { return .completion(displayedCompletionID) }
        return errorToAcknowledge(for: .bubble, in: snapshot).map(BubbleAcknowledgement.error)
    }
}
