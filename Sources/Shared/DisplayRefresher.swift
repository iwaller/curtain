import AppKit
import QuartzCore

/// Requests a short burst of frames after gamma writes. On the tested ProMotion panel,
/// some successful writes took seconds to reach the display. A change in swap mode
/// often preceded the drop in panel power. Physical blackout can still be delayed.
@MainActor
final class DisplayRefresher: NSObject {
    /// Preferred rate in Hz and number of frames to request at each step.
    private static let plan: [(rate: Float, frames: Int)] =
        Array(repeating: [(120, 12), (48, 6), (120, 12), (24, 4)], count: 3).flatMap { $0 } + [(120, 12)]
    /// Upper bound in case a display link stops ticking (sleeping or detached display).
    private static let deadline: TimeInterval = 4
    private static let size: CGFloat = 2

    @MainActor
    private final class Lane: NSObject {
        let window: NSWindow
        let layer: CALayer
        var link: CADisplayLink?
        var step = 0, left = 0, ticks = 0
        weak var owner: DisplayRefresher?

        init(screen: NSScreen, owner: DisplayRefresher) {
            window = DisplayRefresher.makeWindow(on: screen.frame)
            layer = window.contentView!.layer!
            self.owner = owner
            super.init()
            link = screen.displayLink(target: self, selector: #selector(tick))
        }

        func start() {
            step = 0
            left = DisplayRefresher.plan[0].frames
            applyRate()
            link?.add(to: .main, forMode: .common)
        }

        func restart() {
            if done, let screen = window.screen { // Finished early; give it a fresh link.
                window.orderFrontRegardless()
                link = screen.displayLink(target: self, selector: #selector(tick))
                start()
            } else {
                step = 0; left = DisplayRefresher.plan[0].frames; applyRate()
            }
        }

        func stop() {
            link?.invalidate()
            link = nil
            window.orderOut(nil)
        }

        var done: Bool { link == nil }

        private func applyRate() {
            let rate = DisplayRefresher.plan[step].rate
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        }

        @objc func tick(_ link: CADisplayLink) { // Added to the main run loop.
            ticks += 1
            layer.backgroundColor = (ticks.isMultiple(of: 2) ? NSColor.black : NSColor.gray).cgColor
            left -= 1
            guard left <= 0 else { return }
            step += 1
            if step < DisplayRefresher.plan.count {
                left = DisplayRefresher.plan[step].frames
                applyRate()
            } else {
                stop()
                owner?.laneFinished()
            }
        }
    }

    private var lanes: [Lane] = []
    private var screenFrames: [NSRect] = []
    private var timeout: Timer?

    /// Starts a burst, or restarts the running one from its first step on the current screens.
    func run() {
        let screens = NSScreen.screens
        if lanes.isEmpty || screens.map(\.frame) != screenFrames {
            finish(reason: "restart")
            startLanes(screens)
        } else {
            lanes.forEach { $0.restart() }
        }
        armTimeout()
    }

    func cancel() { finish(reason: "cancelled") }

    private func startLanes(_ screens: [NSScreen]) {
        screenFrames = screens.map(\.frame)
        lanes = screens.map { Lane(screen: $0, owner: self) }
        lanes.forEach { $0.start() }
        log("display-refresh begin windows=\(lanes.count) mode=rate-cycle")
    }

    private func armTimeout() {
        timeout?.invalidate()
        let timer = Timer(timeInterval: Self.deadline, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(reason: "deadline") }
        }
        RunLoop.main.add(timer, forMode: .common)
        timeout = timer
    }

    fileprivate func laneFinished() {
        if lanes.allSatisfy(\.done) { finish(reason: "done") }
    }

    private func finish(reason: String) {
        timeout?.invalidate()
        timeout = nil
        guard !lanes.isEmpty else { return }
        let frames = lanes.map(\.ticks)
        lanes.forEach { $0.stop() }
        lanes.removeAll()
        screenFrames.removeAll()
        log("display-refresh end reason=\(reason) frames=\(frames)")
    }

    fileprivate static func makeWindow(on frame: NSRect) -> NSWindow {
        let rect = NSRect(x: frame.minX, y: frame.minY, width: size, height: size)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.canHide = false // Returning to black calls NSApp.hide while a burst is running.
        window.animationBehavior = .none
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.contentView!.wantsLayer = true
        window.orderFrontRegardless() // Never activates the app or becomes key.
        return window
    }
}
