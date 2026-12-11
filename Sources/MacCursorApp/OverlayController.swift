import AppKit
import MacCursorCore
import MacCursorRender
import QuartzCore

/// One transparent, click-through window covering one display.
@MainActor
final class Overlay {
    let window: NSPanel
    let frame: CGRect
    let rig: PointerRig
    let backingScale: CGFloat
    private let effectsLayer = CALayer()
    /// Drawn lines: above the click effects, below the pointer.
    let inkLayer = CALayer()
    private var effects: [ClickEffect] = []
    private var displayLink: CADisplayLink?
    private var lastPose: (mouse: CGPoint, active: Bool, scale: CGFloat, squash: CGFloat)?
    private var idleFrames = 0
    private(set) var isPaused = false

    /// `onFrame` runs once per refresh of this overlay's display (up to 120 Hz on ProMotion).
    init(screen: NSScreen, onFrame: @escaping (Overlay) -> Void) {
        frame = screen.frame
        backingScale = screen.backingScaleFactor
        window = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = OverlayLevel.pointer
        window.collectionBehavior = [
            .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
        ]
        window.isReleasedWhenClosed = false
        window.sharingType = .readOnly  // must show up in screen shares & recordings
        window.setFrame(frame, display: false)

        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        window.contentView = view
        rig = PointerRig(contentsScale: backingScale)
        rig.root.isHidden = true  // until the first frame positions it
        effectsLayer.frame = view.bounds
        view.layer!.addSublayer(effectsLayer)
        inkLayer.frame = view.bounds
        view.layer!.addSublayer(inkLayer)
        view.layer!.addSublayer(rig.root)
        window.orderFrontRegardless()

        let target = FrameTarget()
        let link = screen.displayLink(target: target, selector: #selector(FrameTarget.frame))
        target.onFrame = { [weak self] in
            guard let self else { return }
            onFrame(self)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func local(_ p: CGPoint) -> CGPoint { DisplayLayout.local(p, in: frame) }

    func angle(at local: CGPoint) -> CGFloat {
        DisplayLayout.leanAngle(localX: local.x, width: frame.width)
    }

    /// `active`: this display shows the pointer (exactly one display does).
    /// Returns true if this overlay just paused its display link.
    @discardableResult
    func update(
        mouse: CGPoint, active: Bool, now: CFTimeInterval, scale: CGFloat, squash: CGFloat,
        keepAwake: Bool, hasDirtyInk: Bool, flushInk: () -> Void
    ) -> Bool {
        let poseChanged: Bool
        if let last = lastPose {
            poseChanged =
                last.active != active
                || (active && (last.mouse != mouse || last.scale != scale || last.squash != squash))
        } else {
            poseChanged = true
        }

        // Nothing moved and nothing is animating: skip the frame (keeps idle CPU near zero).
        // Inactive displays with no effects pause immediately once hidden.
        if !poseChanged && effects.isEmpty && !hasDirtyInk {
            if keepAwake && active { return false }
            if !active {
                pause()
                return true
            }
            // Still for a quarter second: stop the display link until `wake()`.
            idleFrames += 1
            if idleFrames > 20 {
                pause()
                return true
            }
            return false
        }
        idleFrames = 0
        lastPose = (mouse, active, scale, squash)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if poseChanged {
            rig.root.isHidden = !active
            if active {
                let p = local(mouse)
                rig.setPose(position: p, angle: angle(at: p), scale: scale, squash: squash)
            }
        }
        if hasDirtyInk { flushInk() }
        if !effects.isEmpty {
            effects.removeAll { !$0.update(now: now) }
        }
        return false
    }

    func addEffect(
        at mouse: CGPoint, pack: StylePack, palette: Palette, intensity: CGFloat, scale: CGFloat,
        now: CFTimeInterval
    ) {
        let p = local(mouse)
        let fx = ClickEffect(
            tip: p, angle: angle(at: p), pack: pack, palette: palette,
            intensity: intensity, scale: scale, contentsScale: backingScale, start: now)
        effectsLayer.addSublayer(fx.layer)
        effects.append(fx)
        wake()
    }

    /// Forces the next frame to redraw (after a style change).
    func invalidatePose() {
        lastPose = nil
        wake()
    }

    /// Resumes per-frame updates after the pointer moves or something starts animating.
    func wake() {
        idleFrames = 0
        if isPaused {
            isPaused = false
            displayLink?.isPaused = false
        }
    }

    func pause() {
        if !isPaused {
            isPaused = true
            displayLink?.isPaused = true
        }
    }

    func close() {
        displayLink?.invalidate()
        displayLink = nil
        isPaused = true
        window.orderOut(nil)
        window.close()
    }
}

/// CADisplayLink needs an Objective-C target.
@MainActor
private final class FrameTarget: NSObject {
    var onFrame: (() -> Void)?
    @objc func frame() { onFrame?() }
}

@MainActor
final class OverlayController {
    private var overlays: [Overlay] = []
    private var layout = DisplayLayout(frames: [])
    private var activeOverlayIndex: Int?
    private var pendingRebuild: DispatchWorkItem?
    private var appearanceObservation: NSKeyValueObservation?
    private var monitors: [Any] = []
    private var clickTimes: [CFTimeInterval] = []
    /// Plays the click sound; the menu uses it for previews.
    let clickSound = ClickSoundPlayer()
    private var lastClick: CFTimeInterval = -10
    private var squashEndTime: CFTimeInterval = -10
    private var squashAmplitude: CGFloat = 0
    private var pack = StyleStore.shared.pack(for: Settings.shared.pointer.styleID)
    private var activePalette = Palette.forLightScreens
    private var mouseWatch: Timer?
    private var mouseWatchSuspended = true
    private var lastWatchedMouse = CGPoint(x: -1, y: -1)
    private var menuIsOpen = false
    /// Cached scale (`settings.pointer.size`) so the 120 Hz frame loop does zero preference lookups.
    var cachedScale: CGFloat = CGFloat(Settings.shared.pointer.size)
    /// Why the pointer is off screen right now: locked, screen saver, another user's session.
    private var inactiveReasons: Set<String> = []
    /// True while the screen is locked, the screen saver runs or another user's session is
    /// active.
    private var sessionInactive: Bool { !inactiveReasons.isEmpty }
    private var lastSystemDark = false
    let settings = Settings.shared
    let presentation = PresentationMode()
    let ink = InkController(settings: Settings.shared.draw)
    private(set) var isEnabled = false

    init() {
        updatePrimaryScreenMaxY()
        presentation.onClick = { [weak self] in self?.handleClick() }
        presentation.passThrough = { [weak self] type, event in
            self?.ink.wants(type, event) ?? false
        }
        ink.overlayAt = { [weak self] p in
            guard let self, !self.sessionInactive else { return nil }
            return self.activeOverlay(for: p)
        }
        ink.onDraw = { [weak self] in self?.wakeForMotion() }
        ink.onClear = { [weak self] in self?.clearInk() }
        observeSession()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // Delivered on the main queue.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePrimaryScreenMaxY()
                if self.isEnabled { self.scheduleRebuild() }
            }
        }
    }

    func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        isEnabled = on
        if on {
            rebuild()
            // Auto color: follow system light/dark switches as they happen.
            appearanceObservation = NSApp.observe(\.effectiveAppearance) {
                @Sendable [weak self] _, _ in
                Task { @MainActor in self?.checkAppearance() }
            }
            // Low-rate coalesced backstop for programmatic cursor warps when all display links
            // have paused. Suspended (`distantFuture`) whenever any display link is running or
            // the session is inactive, so active motion and lock screen incur zero timer wakeups.
            let watch = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.watchMouse() }
            }
            watch.tolerance = 0.1
            watch.fireDate = .distantFuture
            RunLoop.main.add(watch, forMode: .common)
            mouseWatch = watch
            mouseWatchSuspended = true
            let moves: NSEvent.EventTypeMask = [
                .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            ]
            if let g = NSEvent.addGlobalMonitorForEvents(
                matching: moves, handler: { [weak self] _ in self?.wakeForMotion() })
            {
                monitors.append(g)
            }
            if let l = NSEvent.addLocalMonitorForEvents(
                matching: moves,
                handler: { [weak self] e in
                    self?.wakeForMotion()
                    return e
                })
            {
                monitors.append(l)
            }
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            if let g = NSEvent.addGlobalMonitorForEvents(
                matching: mask, handler: { [weak self] _ in self?.handleClick() })
            {
                monitors.append(g)
            }
            if let l = NSEvent.addLocalMonitorForEvents(
                matching: mask,
                handler: { [weak self] e in
                    self?.handleClick()
                    return e
                })
            {
                monitors.append(l)
            }
        } else {
            appearanceObservation = nil
            mouseWatch?.invalidate()
            mouseWatch = nil
            mouseWatchSuspended = true
            monitors.forEach(NSEvent.removeMonitor)
            monitors.removeAll()
            clearInk()
            for overlay in overlays { overlay.close() }
            overlays.removeAll()
            activeOverlayIndex = nil
            layout = DisplayLayout(frames: [])
            presentation.disable()
        }
        updateInk()
        updateCursorVisibility()
        log("pointer \(on ? "enabled" : "disabled")")
    }

    /// Keeps the active display link awake during menu tracking (where local mouse monitors don't
    /// fire), giving smooth native-refresh tracking inside the menu without polling when closed.
    func setMenuOpen(_ open: Bool) {
        menuIsOpen = open
        if open { wakeForMotion() }
    }

    /// Re-read skin / color settings.
    func refreshStyle() {
        pack = StyleStore.shared.pack(for: settings.pointer.styleID)
        activePalette = settings.resolvedPalette()
        lastSystemDark = Settings.systemIsDark()
        applyRig()
        updateCursorVisibility()
    }

    /// Redraws every overlay's pointer with the current art, palette and tail length.
    /// Cheap enough to run on every tick of the Tail slider; `refreshStyle` rebuilds the art.
    func applyRig() {
        for overlay in overlays {
            overlay.rig.apply(
                pack: pack, palette: activePalette,
                tailLength: CGFloat(settings.pointer.tailLength),
                animates: settings.pointer.animatesStyle)
            overlay.invalidatePose()
        }
        suspendMouseWatch()
    }

    func updateCursorVisibility() {
        cursorHider.setHidden(
            CursorPolicy.hidesSystemCursor(
                pointerOn: isEnabled && !sessionInactive,
                settingOn: settings.pointer.hidesSystemCursor,
                styleIsOverlay: pack.overlay))
    }

    private func updatePrimaryScreenMaxY() {
        let maxY = NSScreen.screens.first?.frame.maxY ?? 0
        ink.primaryScreenMaxY = maxY
        presentation.primaryScreenMaxY = maxY
    }

    /// Display changes arrive in bursts (one per display and property); rebuild once after.
    private func scheduleRebuild() {
        pendingRebuild?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isEnabled else { return }
            self.rebuild()
        }
        pendingRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func displayIndex(for mouse: CGPoint) -> Int? { layout.index(containing: mouse) }

    private func activeOverlay(for mouse: CGPoint) -> Overlay? {
        displayIndex(for: mouse).map { overlays[$0] }
    }

    private func rebuild() {
        updatePrimaryScreenMaxY()
        for overlay in overlays { overlay.close() }
        overlays = NSScreen.screens.map { screen in
            Overlay(screen: screen) { [weak self] overlay in self?.frame(for: overlay) }
        }
        activeOverlayIndex = nil
        layout = DisplayLayout(frames: overlays.map(\.frame))
        showOverlays()
        refreshStyle()
        log("overlays: \(overlays.count) display(s)")
    }

    /// The mouse position the pointer follows (AppKit global coordinates).
    var mouseLocation: CGPoint { ink.drawingPosition ?? NSEvent.mouseLocation }

    private func watchMouse() {
        guard !sessionInactive else {
            suspendMouseWatch()
            return
        }
        let mouse = mouseLocation
        guard mouse != lastWatchedMouse else { return }
        lastWatchedMouse = mouse
        wakeForMotion()
    }

    private func suspendMouseWatch() {
        guard !mouseWatchSuspended, let mouseWatch else { return }
        mouseWatch.fireDate = .distantFuture
        mouseWatchSuspended = true
    }

    private func resumeMouseWatchIfAllPaused() {
        guard mouseWatchSuspended, !sessionInactive, let mouseWatch,
            overlays.allSatisfy(\.isPaused)
        else { return }
        lastWatchedMouse = mouseLocation
        mouseWatch.fireDate = Date(timeIntervalSinceNow: 0.25)
        mouseWatchSuspended = false
    }

    /// Removes every drawn line.
    func clearInk() { ink.clear(overlays: overlays) }

    /// Starts or stops drawing after the pointer or the Draw setting changed.
    func updateInk() {
        ink.setActive(isEnabled && settings.draw.isOn)
        if !settings.draw.isOn { clearInk() }
    }

    /// The overlay floats above nearly everything, including the lock screen and the screen
    /// saver, so it leaves the screen while they show, and the real arrow comes back.
    private func observeSession() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        // (center, start, end, reason)
        let watches: [(NotificationCenter, String, String, String)] = [
            (
                workspace, NSWorkspace.sessionDidResignActiveNotification.rawValue,
                NSWorkspace.sessionDidBecomeActiveNotification.rawValue, "session"
            ),
            (distributed, "com.apple.screenIsLocked", "com.apple.screenIsUnlocked", "locked"),
            (
                distributed, "com.apple.screensaver.didstart", "com.apple.screensaver.didstop",
                "screen saver"
            ),
        ]
        for (center, start, end, reason) in watches {
            for (name, inactive) in [(start, true), (end, false)] {
                center.addObserver(
                    forName: Notification.Name(name), object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if inactive {
                            self.inactiveReasons.insert(reason)
                        } else {
                            self.inactiveReasons.remove(reason)
                        }
                        self.showOverlays()
                        self.updateCursorVisibility()
                        log("\(reason) \(inactive ? "began: pointer hidden" : "ended")")
                    }
                }
            }
        }
    }

    /// Puts the overlays on screen, or takes them off while the session is inactive.
    private func showOverlays() {
        if sessionInactive {
            suspendMouseWatch()
            for overlay in overlays {
                overlay.pause()
                overlay.window.orderOut(nil)
            }
        } else {
            for overlay in overlays {
                overlay.window.orderFrontRegardless()
                overlay.invalidatePose()
            }
            suspendMouseWatch()
        }
    }

    /// Wakes only the display(s) affected by pointer movement, avoiding spinning inactive
    /// monitors' `CADisplayLink`s on multi-display setups and avoiding `NSEvent.mouseLocation`
    /// IPC on high-rate mouse events while the active display link is already running.
    private func wakeForMotion() {
        guard !sessionInactive, !overlays.isEmpty else { return }
        suspendMouseWatch()
        if overlays.count == 1 {
            overlays[0].wake()
            activeOverlayIndex = 0
            return
        }
        if let active = activeOverlayIndex, active < overlays.count, !overlays[active].isPaused {
            overlays[active].wake()
            return
        }
        let mouse = mouseLocation
        let idx = displayIndex(for: mouse)
        if let idx { overlays[idx].wake() }
        if let prev = activeOverlayIndex, prev != idx, prev < overlays.count {
            overlays[prev].wake()
        }
        activeOverlayIndex = idx
    }

    /// Redraws on the next frame, e.g. after the size changed.
    func wakeOverlays() {
        guard !sessionInactive else { return }
        suspendMouseWatch()
        for overlay in overlays { overlay.wake() }
    }

    private func checkAppearance() {
        if settings.pointer.colorMode == .auto, Settings.systemIsDark() != lastSystemDark {
            refreshStyle()
        }
    }

    /// One display refresh for one overlay.
    private func frame(for overlay: Overlay) {
        let now = CACurrentMediaTime()
        let squash: CGFloat =
            (!pack.overlay && now < squashEndTime)
            ? CGFloat(sin(.pi * (now - lastClick) * 5.0)) * squashAmplitude
            : 0
        let mouse = mouseLocation
        let idx = displayIndex(for: mouse)
        let isActive = idx.map { overlays[$0] === overlay } ?? false
        if let idx, !isActive, overlays[idx].isPaused {
            overlays[idx].wake()
        }
        activeOverlayIndex = idx
        let dirtyInk = ink.hasDirtyPath(for: overlay)
        let paused = overlay.update(
            mouse: mouse, active: isActive, now: now,
            scale: cachedScale, squash: squash,
            keepAwake: menuIsOpen, hasDirtyInk: dirtyInk
        ) {
            ink.flushDirtyPath(for: overlay)
        }
        if paused {
            resumeMouseWatchIfAllPaused()
        }
    }

    private func handleClick() {
        guard isEnabled else { return }
        // A press that draws gets no click effect or sound.
        if ink.isReady || ink.isDrawing {
            let keys = HeldKeys(CGEventSource.flagsState(.combinedSessionState))
            if ink.claimsClick(keys: keys) { return }
        }
        let now = CACurrentMediaTime()
        clickTimes.removeAll { now - $0 >= 1.2 }
        clickTimes.append(now)
        lastClick = now
        let mood = settings.mood
        // Faster clicking → bigger reaction.
        let intensity =
            min(1 + CGFloat(clickTimes.count - 1) * 0.55, 3.2) * CGFloat(mood.intensity)
        squashAmplitude = min(1, 0.6 + 0.2 * intensity)
        squashEndTime = now + 0.2
        let mouse = mouseLocation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let overlay = activeOverlay(for: mouse) {
            suspendMouseWatch()
            overlay.addEffect(
                at: mouse, pack: pack, palette: activePalette, intensity: intensity,
                scale: cachedScale, now: now)
        }
        CATransaction.commit()
        clickSound.click(recentClicks: clickTimes.count)
    }
}
