// AVCapture's delegate must return before the next exposure. Vision may take longer.
import CoreMedia
import Foundation

final class CameraInbox {
    struct Frame {
        let sample: CMSampleBuffer
        let arrival: Double
        fileprivate let ticket: UInt64
        let generation: UInt64
    }

    private let lock = NSLock()
    private let worker = DispatchQueue(label: "camera matte", qos: .userInitiated)
    private let waitForSpace: () -> Void
    private let consume: (Frame) -> Void
    private var waiting: Frame?
    private var active = false
    private var running = false
    private var generation: UInt64 = 0
    private var ticket: UInt64 = 0
    private var completed: UInt64 = 0
    private var fences = [(ticket: UInt64, done: () -> Void)]()

    init(waitForSpace: @escaping () -> Void, consume: @escaping (Frame) -> Void) {
        self.waitForSpace = waitForSpace
        self.consume = consume
    }

    func setActive(_ active: Bool) {
        lock.withLock {
            generation &+= 1
            self.active = active
            waiting = nil
        }
    }

    func isCurrent(_ value: UInt64) -> Bool {
        lock.withLock { active && value == generation }
    }

    // Only the waiting frame can be replaced. Neither the in-flight camera frame
    // nor its Vision mask can be detached from the other.
    @discardableResult
    func offer(_ sample: CMSampleBuffer, at arrival: Double) -> CMTime? {
        lock.lock()
        guard active else { lock.unlock(); return nil }
        let displaced = waiting?.sample.presentationTimeStamp
        ticket &+= 1
        waiting = Frame(sample: sample, arrival: arrival, ticket: ticket, generation: generation)
        let wake = !running
        running = true
        lock.unlock()
        if wake { worker.async { self.drain() } }
        return displaced
    }

    // A recorder stops at the last offer it observed. Later camera frames may
    // keep arriving, so a dispatch barrier behind the drain loop could starve.
    func afterPending(_ done: @escaping () -> Void) {
        let immediate = lock.withLock {
            if completed >= ticket { return true }
            fences.append((ticket, done))
            return false
        }
        if immediate { done() }
    }

    func flush() {
        let sealed = DispatchSemaphore(value: 0)
        afterPending { sealed.signal() }
        sealed.wait()
    }

    /// Run cleanup on the matte worker queue once drained and only while capture stays inactive.
    func performWhenInactive(_ work: @escaping () -> Void) {
        worker.async {
            let inactive = self.lock.withLock { !self.active && self.waiting == nil }
            if inactive { work() }
        }
    }

    private func complete(through id: UInt64) {
        let ready: [() -> Void] = lock.withLock {
            completed = max(completed, id)
            guard let first = fences.first, first.ticket <= completed else { return [] }
            let count = fences.prefix { $0.ticket <= completed }.count
            let actions = fences.prefix(count).map(\.done)
            fences.removeFirst(count)
            return actions
        }
        for action in ready { action() }
    }

    private func drain() {
        while true {
            let idleTicket: UInt64? = lock.withLock {
                guard waiting == nil else { return nil }
                running = false
                return ticket
            }
            if let idleTicket { complete(through: idleTicket); return }
            // Keep the slot replaceable until both Vision and composition have room.
            waitForSpace()
            autoreleasepool {
                let frame = lock.withLock {
                    defer { waiting = nil }
                    return waiting
                }
                if let frame { consume(frame); complete(through: frame.ticket) }
            }
        }
    }
}
