import BackgroundTasks
import UIKit

/// A little time from iOS when the app is left, always handed back when it runs out: not handing it back
/// in time is one of the reasons iOS kills an app (and it did, right after "grace expired" lines).
@MainActor
final class Grace {
    private var id: UIBackgroundTaskIdentifier = .invalid

    /// `onExpire` runs when the time is up, just before it's handed back.
    init(_ name: String, onExpire: (() -> Void)? = nil) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [self] in
            onExpire?()
            end()
        }
    }

    func end() {
        if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid }
    }
}

/// Lets a long clean-up job (sorting or reading screenshots) carry on after the app is left,
/// with progress on the Lock Screen and Dynamic Island, the same way the clutter check does.
/// iOS ends a run whose progress stops moving, so it moves a little every few seconds.
@MainActor
final class BackgroundJob {
    private let title: String
    private let onEnd: () -> Void
    private var continued: AnyObject?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private var heartbeat: Task<Void, Never>?
    private var subtitle = "Getting ready…"
    private var units: Int64 = 0
    private var target: Int64 = 0
    private static let total: Int64 = 10_000
    private(set) var ended = false

    /// Out of the app, while a send runs, clean-up jobs wait: iOS kills a background app that uses too much
    /// processor time (an "iOS report: cpu limit" line), and that stopped the send too. In the app, all run together.
    static func giveWayToSending() async {
        while Uploader.shared.running, UIApplication.shared.applicationState != .active, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    /// `onEnd` runs if iOS ends the run early; the job should then stop and keep its place.
    init(title: String, onEnd: @escaping () -> Void) {
        self.title = title
        self.onEnd = onEnd
        Diag.busy(title, true)
        begin()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                self?.report()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    func update(_ done: Int, of count: Int, _ text: String) {
        subtitle = text
        target = Self.total * Int64(min(done, count)) / Int64(max(count, 1))
        report()
    }

    func finish() {
        Diag.busy(title, false)
        heartbeat?.cancel()
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: true)
        }
        #endif
        continued = nil
        if grace != .invalid { UIApplication.shared.endBackgroundTask(grace); grace = .invalid }
    }

    private func begin() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // Under the send prefix, which project.yml already permits; registered per run because iOS throws if an ID has no handler.
            let id = "\(Uploader.sendTaskId).job-\(UUID().uuidString)"
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { [weak self] task in
                Task { @MainActor in self?.attach(task as! BGContinuedProcessingTask) ?? task.setTaskCompleted(success: true) }
            }
            if registered {
                let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle)
                request.strategy = .fail
                do { try BGTaskScheduler.shared.submit(request) } catch { Diag.note("job: background refused \(error)") }
            }
        }
        #endif
        // Before iOS 26, about 30 seconds after leaving the app; the job then pauses and carries on next time.
        grace = UIApplication.shared.beginBackgroundTask { [weak self] in
            guard let self else { return }
            // Handed back at once: handing it back later, from a task, can miss iOS's deadline, and iOS then kills the app.
            if self.grace != .invalid { UIApplication.shared.endBackgroundTask(self.grace); self.grace = .invalid }
            if self.continued == nil { self.end("time ran out") }
        }
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        guard heartbeat?.isCancelled == false else { task.setTaskCompleted(success: true); return }
        continued = task
        task.expirationHandler = { [weak self] in
            Task { @MainActor in self?.end("iOS ended the background run") }
        }
        report()
    }
    #endif

    private func end(_ why: String) {
        guard !ended else { return }
        ended = true
        Diag.busy(title, false)
        Diag.note("\(title): \(why)")
        onEnd()
    }

    /// Never goes backwards, and always moves a little, short of the end.
    private func report() {
        units = min(max(target, units + 1), Self.total - 1)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.totalUnitCount = Self.total
            task.progress.completedUnitCount = units
            task.updateTitle(title, subtitle: subtitle)
        }
        #endif
    }
}
