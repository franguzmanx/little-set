// Preview and virtual readers receive the same immutable surface on one host clock.
import AVFoundation
import QuartzCore
import IOSurface

extension AVSampleBufferVideoRenderer {
    /// Playout already paced this image. Keep timing and attachments private to the call stream.
    @discardableResult
    func enqueuePreview(_ buffer: CMSampleBuffer) -> Bool {
        if status == .failed || requiresFlushToResumeDecoding { flush() }
        guard isReadyForMoreMediaData, let sample = try? CMSampleBuffer(copying: buffer),
              !sample.sampleAttachments.isEmpty else { return false }
        sample.sampleAttachments[0][.displayImmediately] = true
        enqueue(sample)
        return true
    }
}

// Owned by the playout queue. Retain only the most recent enqueued composites
// until the renderer confirms one of them or the first display attempt expires.
final class PreviewCompositeWatch {
    private let queue: DispatchQueue
    private let renderer: AVSampleBufferVideoRenderer
    private let report: @MainActor (Double) -> Bool
    private let stop: () -> Void
    private var candidates: [CVPixelBuffer] = []
    private var deadline: Double?
    private var visible = false
    private var checking = false
    private var confirming = false
    private var waitForVisibility = false

    init(queue: DispatchQueue, renderer: AVSampleBufferVideoRenderer,
         report: @escaping @MainActor (Double) -> Bool, stop: @escaping () -> Void) {
        self.queue = queue
        self.renderer = renderer
        self.report = report
        self.stop = stop
    }

    func setVisible(_ visible: Bool) {
        guard self.visible != visible else { return }
        self.visible = visible
        waitForVisibility = false
        if !visible {
            deadline = nil
            candidates.removeAll()
        }
    }

    func enqueued(_ pixel: CVPixelBuffer) {
        guard visible, !confirming, !waitForVisibility else { return }
        if deadline == nil { deadline = CACurrentMediaTime() + 1 }
        candidates.append(pixel)
        if candidates.count > 4 { candidates.removeFirst() }
        scheduleCheck()
    }

    private func scheduleCheck() {
        guard !checking else { return }
        checking = true
        queue.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in self?.check() }
    }

    private func check() {
        checking = false
        guard let deadline else { return }
        let now = CACurrentMediaTime()
        guard now < deadline else {
            candidates.removeAll()
            stop()
            return
        }
        let surface = renderer.displayedPixelBuffer().flatMap(Self.surfaceID)
        guard let surface, candidates.contains(where: { Self.surfaceID($0) == surface }) else {
            scheduleCheck()
            return
        }
        self.deadline = nil
        candidates.removeAll()
        confirming = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let reported = self.report(now)
            self.queue.async { [weak self] in
                guard let self else { return }
                self.confirming = false
                if reported { self.stop() }
                else { self.waitForVisibility = self.visible }
            }
        }
    }

    private static func surfaceID(_ pixel: CVPixelBuffer) -> IOSurfaceID? {
        CVPixelBufferGetIOSurface(pixel).map { IOSurfaceGetID($0.takeUnretainedValue()) }
    }
}

final class FramePlayout {
    let queue = DispatchQueue(label: "video playout", qos: .userInteractive)
    private static let maxFPS = 30.0
    private static let period = 1.0 / maxFPS // maximum presentation rate, independent of exposure
    private let safety = 0.0005 // leave time to retime and enqueue before the surface expires
    private let deliver: (CMSampleBuffer, Bool, Bool) -> (previewEnqueued: Bool, readerAccepted: Bool)
    private let metered: Bool

    struct Diagnostics: Equatable {
        let paceFPS: Double
        let delivered: Int
        let repeats: Int
        let missed: Int
        let overwritten: Int
        let repeatThenJump: Int
    }

    // Only completed output buffers enter this FIFO. There is space for the frame
    // due at the tick and one successor. Capture surfaces never enter this queue.
    private struct Frame {
        let sample: CMSampleBuffer
        let composited: Bool
        let ready, pts, nextFit, fitCost: Double
    }
    private var pending = [Frame]()
    private var displayed: Frame?
    private var preview = false, reader = false
    private var previewWindowVisible = false
    private var previewCompositeWatch: PreviewCompositeWatch?
    private let lock = NSLock()
    private var enabled = false, armed = false, wakeQueued = false
    private var targetFPS = maxFPS
    private var deadline = Double.infinity
    private var nominalTick = Double.infinity
    private var lastTick: Double?, graceUntil: Double?
    private var timer: DispatchSourceTimer?
    private var overwritten = 0

    // Raw timestamps include frames that never reach the compositor. This keeps
    // inference stalls out of the estimate of the sensor's own frame period.
    private var lastInput: Double?, inputGaps = [Double](), inputPeriod = period
    private var sensorCredit = 0.0, gapCredit = 0.0
    private var lastFreshHost: CMTime?
    private var lastDelivery: Double?, intervals = [Double](), delays = [Double]()
    private var lastShownPTS: Double?, repeatRun = 0, longestRun = 0, repeatThenJump = 0
    private var deliveredCount = 0, repeats = 0, missed = 0, refused = 0

    private var activePeriod: Double { 1.0 / targetFPS }
    private var activeSlew: Double { activePeriod / 20 }
    private var isPaced: Bool { targetFPS < Self.maxFPS - 1e-6 }
    private var effectiveInputPeriod: Double { isPaced ? max(inputPeriod, activePeriod) : inputPeriod }

    init(metered: Bool, deliver: @escaping (CMSampleBuffer, Bool, Bool) -> (previewEnqueued: Bool, readerAccepted: Bool)) {
        self.metered = metered
        self.deliver = deliver
        pending.reserveCapacity(2)
    }

    var paceFPS: Double { lock.withLock { targetFPS } }

    func setTargetFPS(_ fps: Double) {
        let normalized: Double
        if !fps.isFinite || fps <= 0 || fps >= Self.maxFPS {
            normalized = Self.maxFPS
        } else {
            normalized = max(1, fps)
        }
        lock.withLock {
            guard abs(normalized - targetFPS) > 1e-6 else { return }
            targetFPS = normalized
            if armed, !wakeQueued {
                wakeQueued = true
                queue.async { self.reconsider() }
            }
        }
    }

    func diagnosticsSnapshot() -> Diagnostics {
        queue.sync {
            let (fps, over) = lock.withLock { (targetFPS, overwritten) }
            return Diagnostics(paceFPS: fps, delivered: deliveredCount, repeats: repeats,
                               missed: missed, overwritten: over, repeatThenJump: repeatThenJump)
        }
    }

    func consumers(preview: Bool, reader: Bool) {
        queue.sync {
            self.preview = preview
            self.reader = reader
            previewCompositeWatch?.setVisible(preview && previewWindowVisible)
            lock.withLock {
                enabled = preview || reader
                if !enabled { clearLocked() }
            }
        }
    }

    func setPreviewWindowVisible(_ visible: Bool) {
        queue.async {
            self.previewWindowVisible = visible
            self.previewCompositeWatch?.setVisible(self.preview && visible)
        }
    }

    func watchFirstComposite(renderer: AVSampleBufferVideoRenderer, report: @escaping @MainActor (Double) -> Bool) {
        queue.async {
            let watch = PreviewCompositeWatch(queue: self.queue, renderer: renderer, report: report) { [weak playout = self] in
                playout?.previewCompositeWatch = nil
            }
            watch.setVisible(self.preview && self.previewWindowVisible)
            self.previewCompositeWatch = watch
        }
    }

    func reset() { queue.sync { lock.withLock { clearLocked() } } }

    func capture(_ pts: CMTime) {
        let time = pts.seconds
        guard time.isFinite else { return }
        lock.withLock {
            guard enabled else { return }
            defer { lastInput = time }
            guard let lastInput else { return }
            let gap = time - lastInput
            guard gap > 0, gap < 0.5 else { return }
            if inputGaps.count == 9 { inputGaps.removeFirst() }
            inputGaps.append(gap)
            inputPeriod = inputGaps.sorted()[inputGaps.count / 2]
            guard metered else { return }
            let period = activePeriod, slew = activeSlew
            if inputPeriod > period + slew {
                sensorCredit += max(0, min(gap, inputPeriod) / period - 1)
            }
            if gap > inputPeriod * 1.5 {
                gapCredit += (gap / inputPeriod).rounded() - 1
            }
        }
    }

    func offer(_ sample: CMSampleBuffer, composited: Bool = false, nextFit: Double = .infinity, fitCost: Double = 0) {
        let now = CACurrentMediaTime()
        lock.withLock {
            guard enabled else { return }
            if pending.count == 2 {
                pending.removeFirst()
                overwritten += 1
            }
            pending.append(Frame(sample:sample, composited:composited, ready:now, pts:sample.presentationTimeStamp.seconds,
                                 nextFit:nextFit, fitCost:fitCost))
            if !armed {
                armed = true
                deadline = now + activePeriod / 2
                nominalTick = deadline
                queue.async { self.start() }
            } else if !wakeQueued, revisedDeadline() != deadline {
                wakeQueued = true
                queue.async { self.reconsider() }
            }
        }
    }

    private func start() {
        lock.withLock {
            guard armed, timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(flags:.strict, queue:queue)
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            scheduleLocked(deadline)
            timer.resume()
        }
    }

    private func scheduleLocked(_ time: Double) {
        deadline = time
        timer?.schedule(deadline:.now() + max(0,time-CACurrentMediaTime()), leeway:.microseconds(100))
    }

    // If two completed frames are waiting, split the available time between both
    // presentations. Waiting a full period for the first would force a burst for the second.
    private func feasibleDeadline(_ desired: Double) -> Double {
        let period = activePeriod, slew = activeSlew
        // A faster camera is deliberately sampled at the negotiated output rate.
        // Accelerating the clock to accommodate 60 input frames would violate that format.
        guard effectiveInputPeriod >= period - slew, let first = pending.first else { return desired }
        var limit = first.ready + period - safety
        if pending.count == 2, let lastTick {
            let secondLimit = pending[1].ready + period - safety
            limit = min(limit,(lastTick + secondLimit)/2)
        }
        return min(desired,limit)
    }

    // Late phase cannot accumulate when the producer is slower than the paced rate.
    // Early phase must remain free to shed the initial Vision warm-up latency.
    private func boundedPhase(_ target: Double) -> Double {
        let half = activePeriod / 2
        return min(nominalTick + half, target)
    }

    // A frame that barely beats its tick is early evidence of phase drift.
    // Buy slack on this tick, within the same slew limit, before the next frame misses.
    // When a successor is waiting its latency deadline takes priority.
    private func revisedDeadline() -> Double {
        if graceUntil != nil { return min(deadline,CACurrentMediaTime()) }
        let period = activePeriod, slew = activeSlew
        var target = deadline
        if pending.count == 1, let frame = pending.first, let lastTick,
           abs(effectiveInputPeriod - period) <= slew {
            let slack = target - frame.ready
            if slack > 0 && slack < period / 4 {
                target = max(target,min(lastTick + period + slew,target + slew))
            }
        }
        return feasibleDeadline(boundedPhase(target))
    }

    private func reconsider() {
        lock.withLock {
            wakeQueued = false
            guard timer != nil, !pending.isEmpty else { return }
            scheduleLocked(revisedDeadline())
        }
    }

    private func clearLocked() {
        armed = false
        wakeQueued = false
        timer?.cancel()
        timer = nil
        pending.removeAll(keepingCapacity:true)
        displayed = nil
        lastTick = nil
        graceUntil = nil
        deadline = .infinity
        nominalTick = .infinity
        lastInput = nil
        inputGaps.removeAll(keepingCapacity:true)
        inputPeriod = Self.period
        sensorCredit = 0
        gapCredit = 0
        lastShownPTS = nil; repeatRun = 0; longestRun = 0; repeatThenJump = 0
        lastFreshHost = nil
        lastDelivery = nil
        intervals.removeAll(keepingCapacity:true)
        delays.removeAll(keepingCapacity:true)
        deliveredCount = 0; repeats = 0; overwritten = 0; missed = 0; refused = 0
    }

    private func tick() {
        lock.lock()
        let now = CACurrentMediaTime(), period = activePeriod, slew = activeSlew
        let currentFPS = targetFPS, paced = isPaced
        let producerPeriod = effectiveInputPeriod
        guard armed, now >= deadline - 0.00005 else {
            if armed { scheduleLocked(deadline) }
            lock.unlock()
            return
        }
        while let oldest = pending.first, now-oldest.ready >= period {
            pending.removeFirst()
            overwritten += 1
        }
        let matched = abs(producerPeriod - period) <= slew
        if pending.isEmpty, let lastTick, matched, graceUntil == nil {
            let end = min(lastTick + period + slew, nominalTick + period/2)
            if now + 0.0001 < end {
                graceUntil = end
                scheduleLocked(end)
                lock.unlock()
                return
            }
        }
        if producerPeriod < period - slew, pending.count == 2 {
            pending.removeFirst()
            overwritten += 1
        }
        let fresh = !pending.isEmpty
        if fresh { displayed = pending.removeFirst() }
        let staleLimit = max(0.5, period * 6)
        guard let frame = displayed, now-frame.ready < staleLimit else {
            clearLocked()
            lock.unlock()
            return
        }
        let age = now-frame.ready
        var adjust = 0.0
        if matched && fresh {
            // Phase detector: half a period of slack absorbs ordinary variation.
            // A scheduled optical measurement may need more. Borrow that margin
            // gradually, using the last measured cost and the actual next due PTS.
            let margin = period / 2
            let reserve = min(period - 2*slew, margin + frame.fitCost)
            let lead = period * (ceil((reserve-margin)/slew) + 3)
            let untilFit = frame.nextFit - frame.pts
            let preparing = untilFit > 0 && untilFit <= lead
            let error = (preparing ? reserve : margin) - age
            adjust = max(-slew, min(slew, error / (preparing ? 3 : 12)))
        }
        if let lastTick { missed += max(0,Int(((now-lastTick)/period).rounded())-1) }
        lastTick = now
        graceUntil = nil
        var next = deadline + period + adjust
        if next < now + period/2 { next = now + period }
        nominalTick = min(nominalTick, deadline + period/2) + period
        if nominalTick + period/2 < now {
            nominalTick += ceil((now - period/2 - nominalTick)/period)*period
        }
        scheduleLocked(feasibleDeadline(boundedPhase(next)))
        lock.unlock()

        // Both consumers hold the last image. Re-enqueuing it on an empty tick
        // would replace the same surface with a new timestamp.
        if fresh {
            let host = CMClockGetTime(CMClockGetHostTimeClock())
            let duration = lastFreshHost.map { host - $0 } ?? CMTime(seconds: period, preferredTimescale: 600)
            lastFreshHost = host
            var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: host, decodeTimeStamp: .invalid)
            var output: CMSampleBuffer?
            guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: frame.sample,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &output) == noErr,
                let output else { return }
            deliveredCount += 1
            let result = deliver(output, preview, reader)
            if let watch = previewCompositeWatch, frame.composited, result.previewEnqueued, let pixel = output.imageBuffer {
                watch.enqueued(pixel)
            }
            if reader && metered && !result.readerAccepted { refused += 1 }
        }
        guard metered else { return }
        let sent = CACurrentMediaTime()
        if fresh {
            let jumpThreshold = paced ? max(1.5 * period, period + Self.period) : 1.5 * period
            if matched, repeatRun > 0, let lastShownPTS, frame.pts-lastShownPTS > jumpThreshold { repeatThenJump += 1 }
            lastShownPTS = frame.pts
            repeatRun = 0
            delays.append(1000*(sent-frame.ready))
        } else {
            repeats += 1
            repeatRun += 1
            longestRun = max(longestRun, repeatRun)
        }
        if let lastDelivery { intervals.append(1000*(sent-lastDelivery)) }
        lastDelivery = sent
        let reportWindow = max(1, Int(currentFPS.rounded()))
        if intervals.count >= reportWindow { report(periodMS: period * 1000, paceFPS: currentFPS, paced: paced) }
    }

    private func report(periodMS: Double, paceFPS: Double, paced: Bool) {
        let counts = lock.withLock { () -> (Int,Int,Int) in
            let camera = min(repeats,max(0,Int(sensorCredit.rounded())))
            let gaps = min(repeats-camera,max(0,Int(gapCredit.rounded())))
            sensorCredit = min(1,sensorCredit-Double(camera))
            gapCredit = min(1,gapCredit-Double(gaps))
            defer { overwritten = 0 }
            return (camera,gaps,overwritten)
        }
        func quantile(_ samples:[Double], _ p:Double) -> Double {
            samples.isEmpty ? 0 : samples.sorted()[Int(ceil(p*Double(samples.count)))-1]
        }
        let overLimit = paced ? periodMS + 3.0 : 36.0
        logLine(String(format:"playout: %d intervals, p95 %.2f ms, over36 %d, new %d, repeat %d, overwritten %d, missed ticks %d, ready-to-send p50 %.2f p95 %.2f ms, virtual unsent %d, repeats by sensor cadence/input gap/processing %d/%d/%d, max wait %.2f ms, paceFps %.1f",
            intervals.count,quantile(intervals,0.95),intervals.filter{$0>overLimit}.count,delays.count,repeats,counts.2,missed,
            quantile(delays,0.5),quantile(delays,0.95),refused,counts.0,counts.1,repeats-counts.0-counts.1,delays.max() ?? 0,paceFPS))
        logLine(String(format:"playout motion: repeat then source jump at %.0f fps %d, longest repeat run %d, %d intervals in %.6f s",
                       paceFPS, repeatThenJump, longestRun, intervals.count, intervals.reduce(0,+)/1000))
        repeatThenJump = 0; longestRun = 0
        intervals.removeAll(keepingCapacity:true)
        delays.removeAll(keepingCapacity:true)
        repeats = 0; missed = 0; refused = 0
    }
}
