import AppKit
import PetCore

/// App entry point: composes event listening, session presentation and AppKit UI.
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let pipe = EventPipe()
    private let store = StateStore()
    private var isTerminating = false
    private var terminationTask: Task<Void, Never>?
    private let renderer: PetRenderer = RendererFactory.make()
    private let settingsModel = SettingsModel()
    private lazy var eventListening = EventListeningCoordinator(
        dependencies: .live(paths: .standard, pipe: pipe, store: store)
    ) { [weak self] status in
        self?.settingsModel.setAgentStatus(status.text, isError: status.isError)
    }
    private lazy var settingsWindow = SettingsWindowController(model: settingsModel)
    private lazy var sessionPopover = SessionPopoverController(model: settingsModel) { [weak self] sessionID, errorID in
        guard let self else { return }
        Task { [store] in await store.acknowledgeError(sessionID: sessionID, errorID: errorID) }
    }
    private var panel: PetPanel!
    private var petView: PetView!
    private var clock: DisplayClock!
    private let perf = PerfMeter()
    private var statusItem: NSStatusItem!
    private let menuBuilder = StatusMenu()
    private var tourTask: Task<Void, Never>?
    private var clickThrough = false
    private var scale: CGFloat = 1
    private var latestSnapshot = PetSnapshot.initial
    private var edgeHiding = PetEdgeHidingState()
    private var edgeHideTask: Task<Void, Never>?
    private var completionPresentation = CompletionPresentation()
    private var pointerInsidePanel = false
    private var suppressEdgeHoverUntilExit = false

    private var expandedSize: CGSize {
        CGSize(width: Canvas.size.width * scale, height: Canvas.size.height * scale)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        scale = CGFloat(UserDefaults.standard.object(forKey: "ClaudePet.scale") as? Double ?? 1)
        buildPanel()
        buildStatusItem()
        settingsModel.perform = { [weak self] action in self?.perform(action) }
        settingsModel.scale = Double(scale)

        Task { [store, pipe] in await store.consume(pipe) }
        Task { [weak self, store] in
            for await snapshot in store.snapshots {
                self?.didReceive(snapshot)
            }
        }
        eventListening.start()
        let args = CommandLine.arguments
        if args.contains("--tour") { startTour() }
        if args.contains("--hud") { perform(.toggleHUD) }
        perfLog = args.contains("--perf")
        if let index = args.firstIndex(of: "--state"), args.indices.contains(index + 1),
           let state = PetState.allCases.first(where: { "\($0)" == args[index + 1] }) {
            send(MockScript.events(for: state))
        }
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

    func applicationWillTerminate(_ notification: Notification) {
        _ = prepareForTermination()
    }

    private func prepareForTermination() -> Task<Void, Never> {
        if let terminationTask { return terminationTask }
        isTerminating = true
        edgeHideTask?.cancel()
        let listening = eventListening
        let shutdown = Task { await listening.shutdown() }
        terminationTask = shutdown
        return shutdown
    }

    private var perfLog = false
    private var lastPerfLog: CFTimeInterval = 0

    // MARK: - 窗口

    private func buildPanel() {
        let size = CGSize(width: Canvas.size.width * scale, height: Canvas.size.height * scale)
        panel = PetPanel(size: size)
        petView = PetView(renderer: renderer)
        petView.frame = CGRect(origin: .zero, size: size)
        petView.scale = scale
        panel.contentView = petView
        let origin = PanelPlacement.restore(size: size, scale: scale)
        panel.setFrameOrigin(origin)
        petView.onClick = { [weak self] target in self?.handleClick(target) }
        petView.onDragStart = { [weak self] in self?.beginDrag() }
        petView.onDragEnd = { [weak self] origin in self?.finishDrag(origin) }
        petView.onRevealFromEdge = { [weak self] animated in self?.revealFromEdge(animated: animated) }
        petView.onPointerEnter = { [weak self] in self?.pointerEntered() }
        petView.onPointerExit = { [weak self] in self?.scheduleEdgeHide() }
        if let dock = PetEdgeGeometry.restoredDock(
            for: CGRect(origin: origin, size: size), scale: scale, among: edgeScreens) {
            edgeHiding.finishDrag(at: dock)
            applyEdgePlacement(animated: false)
        }
        panel.orderFrontRegardless()

        clock = DisplayClock(view: petView) { [weak self] time in self?.tick(time) }
        clock.start()
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func tick(_ time: CFTimeInterval) {
        updateEdgeHover()
        if edgeHiding.isCollapsed {
            petView.updateMousePassThrough(mouse: nil, forceThrough: clickThrough)
            clock.setPreferredFPS(10)
            return
        }
        let mouse = petView.canvasPoint(fromScreen: NSEvent.mouseLocation)
        let screenCenter = (panel.screen ?? NSScreen.main).flatMap { screen in
            petView.canvasPoint(fromScreen: CGPoint(x: screen.frame.midX, y: screen.frame.midY))
        }
        renderer.update(time: time, mouse: mouse, screenCenter: screenCenter)
        petView.updateMousePassThrough(mouse: mouse, forceThrough: clickThrough)
        clock.setPreferredFPS(renderer.preferredFPS)

        perf.frame(at: time)
        if perfLog, time - lastPerfLog >= 5 {
            lastPerfLog = time
            _ = perf.sampleIfNeeded(now: time)
            FileHandle.standardError.write(Data(String(format: "[perf] state=%@ fps1=%d fps30=%.1f cpu=%.1f%% mem=%.1fMB queue=%d\n",
                renderer.debugName, perf.fps, perf.fps30, perf.cpuPercent, perf.memoryMB, pipe.queueLength).utf8))
        }
        if petView.hudVisible, perf.sampleIfNeeded(now: time) {
            petView.setHUD(String(format: "%3dfps avg30 %.1f  cpu %.1f%%  %.0fMB\nq %d  %@  emit %d",
                                  perf.fps, perf.fps30, perf.cpuPercent, perf.memoryMB,
                                  pipe.queueLength, renderer.debugName, renderer.liveParticles))
        }
    }

    @objc private func occlusionChanged() {
        // 完全不可见（被遮挡 / 锁屏 / 隐藏）时停时钟、释放粒子。
        if panel.occlusionState.contains(.visible) {
            perf.reset()
            clock.start()
        } else {
            clock.stop()
            renderer.suspend()
        }
    }

    private var edgeScreens: [PetEdgeScreen] {
        NSScreen.screens.enumerated().map { index, screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return PetEdgeScreen(id: number?.stringValue ?? "screen-\(index)", visibleFrame: screen.visibleFrame)
        }
    }

    private func beginDrag() {
        edgeHideTask?.cancel()
        edgeHiding.beginDrag()
        suppressEdgeHoverUntilExit = false
    }

    private func finishDrag(_ origin: CGPoint) {
        let frame = CGRect(origin: origin, size: expandedSize)
        guard let screen = PetEdgeGeometry.screen(for: frame, among: edgeScreens) else {
            edgeHiding.finishDrag(at: nil)
            return
        }
        let dock = PetEdgeGeometry.dock(for: frame, scale: scale, in: screen)
        edgeHiding.finishDrag(at: dock)
        // A release over the newly created tab must not immediately hover-open it.
        suppressEdgeHoverUntilExit = edgeHiding.isCollapsed
        if let dock {
            PanelPlacement.save(dock.expandedFrame.origin)
            applyEdgePlacement(animated: true)
        } else {
            let target = PetEdgeGeometry.clamped(origin, size: expandedSize, scale: scale, in: screen.visibleFrame)
            setPanelFrame(CGRect(origin: target, size: expandedSize), animated: true)
            PanelPlacement.save(target)
        }
    }

    private func pointerEntered() {
        edgeHideTask?.cancel()
        if edgeHiding.isCollapsed, !suppressEdgeHoverUntilExit { revealFromEdge(animated: true) }
    }

    private func updateEdgeHover() {
        let inside = panel.frame.contains(NSEvent.mouseLocation)
        if !inside { suppressEdgeHoverUntilExit = false }
        if inside != pointerInsidePanel {
            pointerInsidePanel = inside
            if inside { pointerEntered() } else { scheduleEdgeHide() }
        }
    }

    private func revealFromEdge(animated: Bool) {
        guard edgeHiding.dock != nil else { return }
        edgeHideTask?.cancel()
        edgeHiding.reveal()
        applyEdgePlacement(animated: animated)
    }

    private func scheduleEdgeHide() {
        edgeHideTask?.cancel()
        guard edgeHiding.dock != nil, !edgeHiding.isCollapsed,
              !edgeHiding.isDragging, !edgeHiding.isPinnedOpen else { return }
        edgeHideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
            guard let self, !self.isTerminating,
                  !self.edgeHiding.isPinnedOpen,
                  !self.panel.frame.contains(NSEvent.mouseLocation), !self.petView.isDragging else { return }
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
        petView.updateMousePassThrough(mouse: petView.canvasPoint(fromScreen: NSEvent.mouseLocation),
                                      forceThrough: clickThrough)
        if !collapsed { sessionPopover.update(sessionCount: latestSnapshot.sessions.count) }
    }

    private func setPanelFrame(_ target: CGRect, animated: Bool) {
        guard panel.frame != target else {
            synchronizePetViewToPanelContent()
            return
        }
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.18
                context.timingFunction = CubicBezier.transition.timingFunction
                panel.animator().setFrame(target, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.synchronizePetViewToPanelContent()
                }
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
           let relocated = PetEdgeGeometry.relocated(dock, size: expandedSize, scale: scale, among: edgeScreens) {
            edgeHiding.relocate(to: relocated)
            PanelPlacement.save(relocated.expandedFrame.origin)
            applyEdgePlacement(animated: false)
        } else if let screen = PetEdgeGeometry.screen(for: panel.frame, among: edgeScreens) {
            let origin = PetEdgeGeometry.clamped(panel.frame.origin, size: expandedSize, scale: scale,
                                                in: screen.visibleFrame)
            setPanelFrame(CGRect(origin: origin, size: expandedSize), animated: false)
            PanelPlacement.save(origin)
        }
    }

    private func handleClick(_ target: HitTarget) {
        switch target {
        case .pet:
            let focusedError = Self.errorToAcknowledge(for: target, in: latestSnapshot)
            acknowledge(focusedError)
            renderer.poke()
            sessionPopover.toggle(anchor: petView, scale: scale, focusedError: focusedError)
        case .bubble:
            let completionID = completionPresentation.visibleNotice(in: latestSnapshot)?.id
            switch Self.bubbleAcknowledgement(in: latestSnapshot, displayedCompletionID: completionID) {
            case .completion(let id):
                if completionPresentation.acknowledge(id, in: latestSnapshot) { updatePresentation() }
            case .error(let session):
                // Capture the error identity so delayed acknowledgement cannot
                // clear a newer error. A completion click never enters this path.
                acknowledge(session)
            case nil:
                break
            }
            renderer.poke()
        }
    }

    private func acknowledge(_ session: SessionInfo?) {
        guard let session, let errorID = session.pendingErrorID else { return }
        let sessionID = session.id
        Task { [store] in await store.acknowledgeError(sessionID: sessionID, errorID: errorID) }
    }

    static func errorToAcknowledge(for target: HitTarget, in snapshot: PetSnapshot) -> SessionInfo? {
        switch target {
        case .pet, .bubble:
            return focusedPendingError(in: snapshot)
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

    static func focusedPendingError(in snapshot: PetSnapshot) -> SessionInfo? {
        if let primary = snapshot.primary,
           primary.hasPendingError, primary.pendingErrorID != nil {
            return primary
        }
        return snapshot.sessions.last { $0.hasPendingError && $0.pendingErrorID != nil }
    }

    func setScale(_ value: CGFloat) {
        scale = value
        UserDefaults.standard.set(Double(value), forKey: "ClaudePet.scale")
        petView.scale = value
        if let dock = edgeHiding.dock,
           let resized = PetEdgeGeometry.relocated(dock, size: expandedSize, scale: scale, among: edgeScreens) {
            edgeHiding.relocate(to: resized)
            PanelPlacement.save(resized.expandedFrame.origin)
            applyEdgePlacement(animated: false)
            return
        }
        let old = panel.frame
        let size = expandedSize
        // 以底边中点为锚缩放，宠物脚下位置不变。
        var origin = CGPoint(x: old.midX - size.width / 2, y: old.minY)
        if let screen = PetEdgeGeometry.screen(for: old, among: edgeScreens) {
            origin = PetEdgeGeometry.clamped(origin, size: size, scale: scale, in: screen.visibleFrame)
        }
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        petView.frame = CGRect(origin: .zero, size: size)
        PanelPlacement.save(origin)
    }

    // MARK: - 快照

    private func didReceive(_ snapshot: PetSnapshot) {
        guard !isTerminating else { return }
        latestSnapshot = snapshot
        completionPresentation.observe(snapshot, now: Date())
        updatePresentation()
        settingsModel.record(snapshot)
        sessionPopover.update(sessionCount: snapshot.sessions.count)
        statusItem.button?.toolTip = "PetX · \(snapshot.state.label)"
        menuBuilder.update(state: snapshot.state, sessions: snapshot.sessions.count)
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
            // Acknowledgement may open the session list. Keep the pet in place
            // until the pointer leaves instead of moving it during that click.
            if (hadPendingError && !hasPendingError) || (hadCompletionNotice && !hasCompletionNotice) {
                edgeHiding.reveal()
            }
            applyEdgePlacement(animated: true)
            if !edgeHiding.isPinnedOpen { scheduleEdgeHide() }
        }
        if !snapshot.state.isWaiting { renderer.waitingBias = 0 }
        renderer.apply(completionPresentation.renderingSnapshot(from: snapshot))
        if completionPresentation.takeWindowRevealRequest(in: snapshot), !panel.isVisible {
            panel.orderFrontRegardless()
        }
        settingsModel.visual = renderer.debugName
    }

    // MARK: - 菜单栏

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let iconURL = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
           let image = NSImage(contentsOf: iconURL) {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            statusItem.button?.image = image
        } else {
            let fallback = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "PetX")
            fallback?.isTemplate = true
            statusItem.button?.image = fallback
        }
        menuBuilder.handler = { [weak self] action in self?.perform(action) }
        let menu = menuBuilder.build(scale: scale)
        statusItem.menu = menu
        petView.contextMenu = menu
    }

    private func perform(_ action: StatusMenu.Action) {
        switch action {
        case .mock(let state):
            stopTour()
            send(MockScript.events(for: state))
        case .toggleTour:
            if tourTask == nil { startTour() } else { stopTour() }
        case .toolTap:
            send(MockScript.toolTap())
        case .backdate(let seconds):
            renderer.waitingBias = seconds
            // 让新的偏移立刻生效（不等下一个事件）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                self.settingsModel.visual = self.renderer.debugName
            }
        case .secondSessionWaiting:
            send(MockScript.events(for: .waitingApproval, session: "mock-b", cwd: MockScript.cwdB))
        case .secondSessionEnd:
            send(MockScript.events(for: .offline, session: "mock-b", cwd: MockScript.cwdB))
        case .toggleHUD:
            petView.hudVisible.toggle()
            menuBuilder.setChecked(.toggleHUD, petView.hudVisible)
            settingsModel.hud = petView.hudVisible
        case .toggleClickThrough:
            clickThrough.toggle()
            menuBuilder.setChecked(.toggleClickThrough, clickThrough)
            settingsModel.clickThrough = clickThrough
        case .scale(let value):
            setScale(value)
            menuBuilder.setScale(value)
            settingsModel.scale = Double(value)
        case .openSettings:
            settingsWindow.show()
        case .togglePet:
            if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        case .quit:
            NSApp.terminate(nil)
        }
    }

    private func send(_ events: [PetEvent]) {
        for event in events { pipe.send(event) }
    }

    private func startTour() {
        menuBuilder.setChecked(.toggleTour, true)
        settingsModel.touring = true
        tourTask = Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                let state = MockScript.tour[index % MockScript.tour.count]
                self?.send(MockScript.events(for: state))
                if state == .toolRunning {
                    // 工具态里来几次工具事件，演示"敲键盘由事件驱动"。
                    for _ in 0..<3 {
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        self?.send(MockScript.toolTap())
                    }
                }
                index += 1
                try? await Task.sleep(nanoseconds: 3_200_000_000)
            }
        }
    }

    private func stopTour() {
        tourTask?.cancel()
        tourTask = nil
        menuBuilder.setChecked(.toggleTour, false)
        settingsModel.touring = false
    }
}
