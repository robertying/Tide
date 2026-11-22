import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import os

/// Dims external displays when there is no mouse/keyboard input, and restores them on activity.
/// After `dim.after` seconds idle it fades each display to `dim.factor` of its current brightness.
/// It does not dim while an app holds the display awake (video, calls), and does not restore
/// over a brightness change the user made while dimmed.
final class Dimmer {
    private let lock = NSLock()
    private var stopped = false
    /// Set on quit, outside `lock`: a fade in progress jumps to its end so `stop()` doesn't wait for it.
    private let quitting = OSAllocatedUnfairLock(initialState: false)

    typealias Levels = [CGDirectDisplayID: Float]

    // State below is only touched with `lock` held.
    private var dimmed = false
    private var held = false            // user changed brightness; don't dim again until next activity
    private var saved = Levels()        // per display: level to restore to
    private var expected = Levels()     // per display: last level this module set
    private var dimLevel = Levels()     // per display: level of the last dim
    private var verifyUntil: TimeInterval = 0  // after a restore, watch until then for the display falling back
    private var recovering = false
    private var blockedAt: TimeInterval?  // last poll that saw an app keeping the display awake

    /// Copy of the loop state for the menu, behind its own lock so reading it never waits on a fade.
    private struct Snapshot { var dimmed = false, held = false, recovering = false, saved: [Float] = [] }
    private let snapLock = NSLock()
    private var snap = Snapshot()

    /// Brightness to return to, kept while dimmed so a run that dies dimmed can be undone by the next one.
    /// One "display-id level" line per display (an older version wrote a single level for all displays).
    static let stateFile: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Tide")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("dim.state")
    }()

    /// One-line state for the menu. Settings are read live, so a pause or toggle shows immediately.
    var status: String {
        snapLock.lock(); let s = snap; snapLock.unlock()
        if s.recovering { return "Restoring brightness…" }
        if s.dimmed { return "Dimmed, restores to \(s.saved.map(pct).joined(separator: ", "))" }
        if !Settings.dimEnabled { return "Off" }
        if let paused = Settings.pausedUntil {
            return "Paused until \(paused.formatted(date: Calendar.current.isDateInToday(paused) ? .omitted : .abbreviated, time: .shortened))"
        }
        if !Brightness.available { return "Brightness control unavailable" }
        if Brightness.externals().isEmpty { return "No external display" }
        if s.held { return "Keeping your brightness change" }
        return "Dims after \(Dimmer.duration(Settings.dimAfter)) idle"
    }

    private func publish() {
        snapLock.lock()
        snap = Snapshot(dimmed: dimmed, held: held, recovering: recovering,
                        saved: saved.sorted { $0.key < $1.key }.map(\.value))
        snapLock.unlock()
    }

    func start() {
        recovering = FileManager.default.fileExists(atPath: Dimmer.stateFile.path)
        let t = Thread { [weak self] in self?.run() }
        t.name = "Tide dimmer"
        t.qualityOfService = .userInteractive
        t.start()
        log("started (dim after \(Settings.dimAfter)s to \(Settings.dimFactor)x)")
    }

    /// Called on quit/logout: restores the display if it is dimmed, since nothing else will.
    func stop() {
        quitting.withLock { $0 = true }
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if dimmed, fade(saved, Settings.dimFadeIn) {
            dimmed = false
            removeState()
            log("stopped, restored \(fmt(saved))")
        }
    }

    /// Shows the current dim settings: fades down, holds briefly, fades back. Runs in the background.
    func preview(completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.dimmed else { return DispatchQueue.main.async { completion("Already dimmed") } }
            let cur = Brightness.levels()
            guard !cur.isEmpty else { return DispatchQueue.main.async { completion("No controllable external display") } }
            let factor = Settings.dimFactor
            guard case .success = Brightness.fade(to: cur.mapValues { $0 * factor }, seconds: Settings.dimFadeOut,
                                                  hurry: self.isQuitting) else {
                _ = Brightness.fade(to: cur, seconds: 0)
                return DispatchQueue.main.async { completion("Could not set brightness") }
            }
            for _ in 0..<15 where !self.isQuitting() { Thread.sleep(forTimeInterval: 0.1) }
            _ = Brightness.fade(to: cur, seconds: Settings.dimFadeIn, hurry: self.isQuitting)
            DispatchQueue.main.async { completion(nil) }
        }
    }

    // MARK: Loop

    private func run() {
        while true {
            lock.lock()
            if stopped { lock.unlock(); return }
            let interval = tick()
            publish()
            lock.unlock()
            Thread.sleep(forTimeInterval: interval)
        }
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    private func isQuitting() -> Bool { quitting.withLock { $0 } }

    /// One poll. Returns how long to sleep before the next one.
    private func tick() -> TimeInterval {
        if recovering {
            if recover() { recovering = false }
            return 2
        }

        let enabled = Settings.dimEnabled
        let paused = Settings.pausedUntil
        let limit = Settings.dimAfter

        // Waking from display sleep, the set can be accepted and then overwritten with the old dimmed value.
        // For a short while after a restore, put the brightness back if it falls back to the dim level.
        if !dimmed, now() < verifyUntil {
            let fell = Brightness.levels().filter { id, cur in
                guard let dim = dimLevel[id], let back = saved[id] else { return false }
                return abs(cur - dim) < 0.02 && back - cur > 0.02
            }
            if !fell.isEmpty {
                log("display fell back to \(fmt(fell)), restoring \(fmt(saved)) again")
                _ = fade(saved.filter { fell[$0.key] != nil }, Settings.dimFadeIn)
            }
        }

        let idle = Dimmer.idleSeconds()
        if idle < limit { held = false }

        // An app keeping the display awake counts as activity: when it lets go (a video ends, an app
        // quits), the countdown starts from then rather than from the last input.
        let blocked = Dimmer.displaySleepBlocked()
        if blocked { blockedAt = now() }
        let sinceBlocked = blockedAt.map { now() - $0 } ?? .infinity
        let quiet = Double(idle) >= Double(limit) && sinceBlocked >= Double(limit)

        if dimmed {
            let cur = Brightness.levels()
            let changed = cur.filter { id, v in expected[id].map { abs(v - $0) > 0.02 } ?? false }
            if !changed.isEmpty {
                // Keep the user's change on that display; put any other dimmed display back.
                let others = saved.filter { cur[$0.key] != nil && changed[$0.key] == nil }
                if !others.isEmpty { _ = fade(others, Settings.dimFadeIn) }
                dimmed = false
                held = true
                removeState()
                log("brightness changed manually (\(fmt(changed))), not restoring it")
            } else if idle < limit || blocked || !enabled || paused != nil {
                restore()
            }
        } else if enabled, paused == nil, !held, quiet {
            let cur = Brightness.levels()
            if !cur.isEmpty {
                saved = cur
                let factor = Settings.dimFactor
                let warn = saved.mapValues { $0 * factor }
                expected = saved
                dimLevel = warn
                writeState(saved)
                if fade(warn, Settings.dimFadeOut) {
                    dimmed = true
                    log("dimmed to \(fmt(warn)) (saved \(fmt(saved)))")
                } else {
                    removeState()
                }
            }
        }

        // Poll faster while dimmed so the restore feels immediate.
        return dimmed || now() < verifyUntil ? 0.25 : 2
    }

    // MARK: Actions (lock held)

    @discardableResult
    private func fade(_ levels: Levels, _ seconds: Double) -> Bool {
        let target = levels.mapValues { ($0 * 1000).rounded() / 1000 }
        guard case .success = Brightness.fade(to: target, seconds: seconds, hurry: isQuitting) else { return false }
        expected.merge(target) { $1 }
        return true
    }

    private func restore() {
        // The display can be missing (asleep, unplugged); stay dimmed and retry on the next poll.
        guard fade(saved, Settings.dimFadeIn) else { return }
        dimmed = false
        removeState()
        verifyUntil = now() + 20
        log("restored \(fmt(saved))")
    }

    /// A previous run died while dimmed: put the display back. Returns false while the display is unavailable.
    private func recover() -> Bool {
        let cur = Brightness.levels()
        guard !cur.isEmpty else { return false }
        let prev = readState(displays: Array(cur.keys)).filter { id, v in cur[id].map { v - $0 > 0.02 } ?? false }
        if !prev.isEmpty, fade(prev, Settings.dimFadeIn) {
            log("recovered \(fmt(prev)) left dimmed by a previous run")
        }
        removeState()
        return true
    }

    private func writeState(_ v: Levels) {
        let text = v.sorted { $0.key < $1.key }.map { "\($0.key) \(fmt($0.value))" }.joined(separator: "\n")
        try? text.write(to: Dimmer.stateFile, atomically: true, encoding: .utf8)
    }

    /// Saved levels by display. A file from before per-display levels holds one number, applied to `displays`.
    private func readState(displays: [CGDirectDisplayID]) -> Levels {
        guard let text = try? String(contentsOf: Dimmer.stateFile, encoding: .utf8) else { return [:] }
        let lines = text.split(whereSeparator: \.isNewline)
        if lines.count == 1, let v = Float(lines[0].trimmingCharacters(in: .whitespaces)) {
            return Dictionary(uniqueKeysWithValues: displays.map { ($0, v) })
        }
        var out = Levels()
        for line in lines {
            let parts = line.split(separator: " ")
            if parts.count == 2, let id = CGDirectDisplayID(parts[0]), let v = Float(parts[1]) { out[id] = v }
        }
        return out
    }
    private func removeState() { try? FileManager.default.removeItem(at: Dimmer.stateFile) }

    // MARK: System queries

    /// Seconds since the last mouse/keyboard input (IOHIDSystem HIDIdleTime).
    static func idleSeconds() -> Int {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard svc != 0 else { return 0 }
        defer { IOObjectRelease(svc) }
        guard let v = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber else { return 0 }
        return Int(v.uint64Value / 1_000_000_000)
    }

    /// True while an app holds a PreventUserIdleDisplaySleep assertion (video, calls).
    static func displaySleepBlocked() -> Bool {
        var dict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&dict) == kIOReturnSuccess,
              let d = dict?.takeRetainedValue() as? [String: Any] else { return false }
        return ((d["PreventUserIdleDisplaySleep"] as? NSNumber)?.intValue ?? 0) > 0
    }

    // MARK: Helpers

    static func duration(_ seconds: Int) -> String {
        seconds % 60 == 0 ? "\(seconds / 60) min" : seconds > 60 ? "\(seconds / 60) min \(seconds % 60) s" : "\(seconds) s"
    }
    private func fmt(_ v: Float) -> String { String(format: "%.3f", v) }
    private func fmt(_ v: Levels) -> String {
        v.count == 1 ? fmt(v.first!.value) : v.sorted { $0.key < $1.key }.map { "\($0.key): \(fmt($0.value))" }.joined(separator: ", ")
    }
    private func pct(_ v: Float) -> String { "\(Int((v * 100).rounded()))%" }
    private func log(_ s: String) { Log.write("dim", s) }
}
