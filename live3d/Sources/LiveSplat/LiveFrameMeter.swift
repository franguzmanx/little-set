import CoreMediaIO.CMIOSampleBuffer
import Darwin
import Foundation
import QuartzCore

/// Samples process counters on the presentation queue. An idle pipeline has no timer.
final class LiveFrameMeter {
    private struct Reading {
        let usage: rusage_info_v6
        let gpu: UInt64?
        let threads: [UInt64: ThreadCPU]
    }

    let conditions = VisionConditions()
    var lastMatteMS = 0.0
    private let paceLock = NSLock()
    private var _paceFPS = 30.0
    var paceFPS: Double {
        get { paceLock.withLock { _paceFPS } }
        set {
            let normalized = (!newValue.isFinite || newValue <= 0 || newValue >= 30) ? 30.0 : max(1, newValue)
            paceLock.withLock { _paceFPS = normalized }
        }
    }
    private var previous: Reading?
    private var lastFrame: Double?
    private var started = 0.0
    private var intervals = [Double]()
    private let millisecondsPerTick: Double

    init() {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        millisecondsPerTick = Double(scale.numer) / Double(scale.denom) / 1e6
        intervals.reserveCapacity(120)
    }

    private struct ThreadCPU {
        let systemNS: UInt64
        let name: String
    }

    // libproc returns nanoseconds for threads, mach ticks for the process.
    // Sample on the existing one-second window only when logging is enabled.
    private func threads() -> [UInt64:ThreadCPU] {
        let pid = getpid()
        var ids = [UInt64](repeating:0,count:64)
        var count: Int
        while true {
            let capacity = Int32(ids.count * MemoryLayout<UInt64>.stride)
            count = Int(proc_pidinfo(pid,PROC_PIDLISTTHREADS,0,&ids,capacity))/8
            if count < ids.count { break }
            ids += Array(repeating:0,count:ids.count)
        }
        var result: [UInt64:ThreadCPU] = [:]
        let bytes = Int32(MemoryLayout<proc_threadinfo>.size)
        for id in ids.prefix(max(count,0)) where id != 0 {
            var info = proc_threadinfo()
            guard proc_pidinfo(pid,PROC_PIDTHREADINFO,id,&info,bytes) == bytes else { continue }
            let name = withUnsafeBytes(of:&info.pth_name) { String(decoding:$0.prefix(while:{$0 != 0}),as:UTF8.self) }
            result[id] = ThreadCPU(systemNS:info.pth_system_time,name:name)
        }
        return result
    }

    private func reading() -> Reading? {
        var usage = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        guard status == 0 else { return nil }
        var power = task_power_info_v2_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: power) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &power) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), $0, &count)
            }
        }
        return Reading(usage: usage, gpu: result == KERN_SUCCESS ? power.gpu_energy.task_gpu_utilisation : nil, threads:threads())
    }

    // Same-thread system CPU. Driver threads, capture delivery before our
    // delegate and asynchronous encoder work remain in the process residual.
    private let stagesLock = NSLock()
    private var threadHandles = [UInt:UInt64]()
    private var roles = [UInt64:Set<String>]()
    private var systemMicros = [String: Double]()
    func threadSystemTime() -> Double {
        var info = thread_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue:info)/MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to:&info) { p in
            p.withMemoryRebound(to:integer_t.self,capacity:capacity) {
                thread_info(pthread_mach_thread_np(pthread_self()),thread_flavor_t(THREAD_BASIC_INFO),$0,&count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.system_time.seconds)*1e6+Double(info.system_time.microseconds) : .nan
    }
    func finish(_ name: String, since start: Double?) {
        guard let start else { return }
        let delta = threadSystemTime()-start
        guard delta.isFinite, delta>=0 else { return }
        let role: String
        switch name {
        case "capture normalize", "Vision caller", "record enqueue": role = "capture"
        case "hand worker", "face worker", "light worker": role = "photometry"
        case "edge history worker": role = "edge history"
        default: role = "compose"
        }
        let thread = UInt(bitPattern:pthread_self())
        stagesLock.lock()
        var id = threadHandles[thread]
        if id == nil {
            var info = thread_identifier_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue:info)/MemoryLayout<integer_t>.size)
            let capacity = Int(count)
            let status = withUnsafeMutablePointer(to:&info) { ptr in
                ptr.withMemoryRebound(to:integer_t.self,capacity:capacity) {
                    thread_info(pthread_mach_thread_np(pthread_self()),thread_flavor_t(THREAD_IDENTIFIER_INFO),$0,&count)
                }
            }
            if status == KERN_SUCCESS {
                id = info.thread_handle
                threadHandles[thread] = id
            }
        }
        if let id { roles[id,default:[]].insert(role) }
        systemMicros[name,default:0] += delta
        stagesLock.unlock()
    }

    // Record the delegate boundary separately from the composed-frame trace.
    // Device sequence and discontinuity attachments are optional on macOS.
    private struct InputEvent {
        let pts, arrived, duration, callback, displaced: Int64
        let reason: String
        let sequence: UInt64
        let flags: UInt32
    }
    private let inputLock = NSLock()
    private var inputs = [InputEvent]()
    private var omittedInputs = 0
    func captureEvent(_ sample: CMSampleBuffer, arrival: Double, displaced: CMTime? = nil, reason: String = "ok") {
        let d = sample.duration.seconds
        let seq = CMIOSampleBufferGetSequenceNumber(sample)
        let flags = CMIOSampleBufferGetDiscontinuityFlags(sample)
        let pts = sample.presentationTimeStamp.seconds
        guard pts.isFinite else { return }
        let event = InputEvent(pts: Int64((pts*1e6).rounded()), arrived: Int64((arrival*1e6).rounded()),
                               duration: d.isFinite ? Int64((d*1e6).rounded()) : 0,
                               callback: Int64(((CACurrentMediaTime()-arrival)*1e6).rounded()),
                               displaced: displaced.map { Int64(($0.seconds*1e6).rounded()) } ?? -1,
                               reason: reason, sequence: seq, flags: flags)
        inputLock.withLock {
            if inputs.count < 240 { inputs.append(event) } else { omittedInputs += 1 }
        }
    }

    private func reportInput() {
        let (events, omitted) = inputLock.withLock {
            defer { inputs.removeAll(keepingCapacity:true); omittedInputs = 0 }
            return (inputs, omittedInputs)
        }
        guard let first = events.first else { return }
        let text = events.map { event in
            let seq = event.sequence == UInt64.max ? "-" : String(event.sequence)
            return "\(event.pts-first.pts)/\(event.arrived-first.arrived)/\(event.duration)/\(event.callback)/\(event.displaced == -1 ? "-" : String(event.displaced-first.pts))/\(event.reason)/\(seq)/\(event.flags)"
        }.joined(separator:",")
        logLine("capture events us: \(first.pts)/\(first.arrived) omitted \(omitted) + \(text)")
    }

    // These marks all belong to the frames queue, including ordered Metal completions.
    // Keep clocks, never a sample buffer or IOSurface. A failed output can leave one orphan.
    private struct Timeline {
        let pts, arrival, visionStart, visionEnd, dequeue, request: Double
        var stabilize = 0.0
        var output = 0.0
        var ready = 0.0
        var delivered = 0.0
    }
    private var pending: [Double:Timeline] = [:]
    private var playoutTrace = [(pts: Int64, ready: Int64)]()
    private var visionTimes = [Double](), requestTimes = [Double]()
    private var sceneTimes = [Double](), latency = [Double]()
    private var prior: Timeline?

    // A hidden preview can remain idle for minutes. Start a fresh process
    // energy and frame interval sample on the first frame after resuming.
    func pause() {
        previous = nil
        lastFrame = nil
        prior = nil
        intervals.removeAll(keepingCapacity: true)
        pending.removeAll()
        playoutTrace.removeAll(keepingCapacity: true)
        visionTimes.removeAll(keepingCapacity: true)
        requestTimes.removeAll(keepingCapacity: true)
        sceneTimes.removeAll(keepingCapacity: true)
        latency.removeAll(keepingCapacity: true)
        inputLock.withLock {
            inputs.removeAll(keepingCapacity: true)
            omittedInputs = 0
        }
        stagesLock.withLock {
            roles.removeAll(keepingCapacity: true)
            systemMicros.removeAll(keepingCapacity: true)
        }
    }

    func begin(pts: Double, arrival: Double, visionStart: Double, visionEnd: Double, dequeue: Double, request: Double) {
        guard pts.isFinite else { return }
        if pending.count >= 4, let oldest = pending.min(by: { $0.value.arrival < $1.value.arrival }) {
            pending.removeValue(forKey: oldest.key)
        }
        pending[pts] = Timeline(pts:pts, arrival:arrival, visionStart:visionStart, visionEnd:visionEnd, dequeue:dequeue, request:request)
    }
    func matteFinished(pts: Double, since start: Double) { pending[pts]?.stabilize = CACurrentMediaTime()-start }
    func outputBegins(pts: Double) { pending[pts]?.output = CACurrentMediaTime() }
    func surfaceReady(pts: Double) { pending[pts]?.ready = CACurrentMediaTime() }

    private func trace(pts: Double, now: Double) {
        guard var frame = pending.removeValue(forKey:pts) else { return }
        frame.delivered = now
        playoutTrace.append((Int64((pts*1e6).rounded()),Int64((now*1e6).rounded())))
        if frame.visionEnd-frame.visionStart > 0.001, frame.output >= frame.dequeue {
            if frame.request > 0 { requestTimes.append(1000*frame.request) }
            visionTimes.append(1000*(frame.visionEnd-frame.visionStart))
            sceneTimes.append(1000*(frame.output-frame.dequeue-frame.stabilize))
            latency.append(1000*(frame.delivered-frame.arrival))
        }
        defer { prior = frame }
        let currentPace = paceFPS
        let slowLimit = currentPace < 29.9 ? (1.0 / max(currentPace, 1) + 0.006) : 0.036
        guard let last = prior, frame.pts > last.pts, frame.delivered-last.delivered > slowLimit,
              frame.output >= frame.dequeue, last.output >= last.dequeue else { return }
        let ms = 1000.0
        // The interval equals the arrival gap plus the change in service time.
        // A 30-ms request on two successive frames contributes zero jitter by itself.
        let sensor = (frame.pts-last.pts)*ms, arrival = (frame.arrival-last.arrival)*ms
        func stages(_ t: Timeline) -> [Double] {
            [t.visionStart-t.arrival, t.visionEnd-t.visionStart, t.dequeue-t.visionEnd, t.stabilize,
             t.output-t.dequeue-t.stabilize, t.ready-t.output, t.delivered-t.ready]
        }
        let current = stages(frame), old = stages(last)
        let amounts = current.map { String(format:"%.2f",$0*ms) }.joined(separator:"/")
        let deltas = zip(current,old).map { String(format:"%+.2f",($0-$1)*ms) }.joined(separator:"/")
        logLine(String(format:"slow frame: pts %.6f interval %.2f ms, source gap %.2f, callback gap %.2f, service ms [capture/vision/queue/selection+stabilize/scene/output/delivery] %@, change vs prior %@",
                       pts,(frame.delivered-last.delivered)*ms,sensor,arrival,amounts,deltas))
    }
    func presented(pts: Double) {
        let now = CACurrentMediaTime()
        trace(pts:pts, now:now)
        defer { lastFrame = now }
        guard let lastFrame, let previous else {
            self.previous = reading()
            started = now
            return
        }
        intervals.append((now - lastFrame) * 1000)
        let seconds = now - started
        guard seconds >= 1 else { return }
        let next = reading()
        defer {
            self.previous = next
            started = now
            intervals.removeAll(keepingCapacity: true)
        }
        guard let next else { return }
        let n = Double(intervals.count)
        let scale = millisecondsPerTick / n
        let a = previous.usage, b = next.usage
        let gpu: String
        if let x = previous.gpu, let y = next.gpu, y > x {
            gpu = String(format: "%.3f", Double(y - x) * scale)
        } else {
            gpu = "n/a"
        }
        let energy = b.ri_energy_nj > a.ri_energy_nj
            ? String(format: "%.2f", Double(b.ri_energy_nj - a.ri_energy_nj) / (1e6 * n)) : "n/a"
        reportInput()
        if !sceneTimes.isEmpty {
            func percentile(_ sorted: [Double], _ p:Double) -> Double { sorted[Int(ceil(p*Double(sorted.count)))-1] }
            let times = sceneTimes.sorted(), elapsed = latency.sorted()
            logLine(String(format:"scene window: %d room frames, scene median %.2f p95 %.2f ms, callback to delivery median %.2f p95 %.2f ms",
                           times.count,percentile(times,0.5),percentile(times,0.95),percentile(elapsed,0.5),percentile(elapsed,0.95)))
            let sortedVision = visionTimes.sorted()
            logLine(String(format:"Vision window: %d requests, mean %.2f p50 %.2f p95 %.2f ms, thermal %ld, low power %d", sortedVision.count, sortedVision.reduce(0,+)/Double(sortedVision.count),percentile(sortedVision,0.5),percentile(sortedVision,0.95), ProcessInfo.processInfo.thermalState.rawValue, ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
            if !requestTimes.isEmpty {
                let calls = requestTimes.sorted()
                logLine(String(format: "Vision perform: %d frames, mean %.2f p50 %.2f p95 %.2f ms",
                               calls.count, calls.reduce(0,+)/Double(calls.count), percentile(calls,0.5), percentile(calls,0.95)))
                requestTimes.removeAll(keepingCapacity: true)
            }
            visionTimes.removeAll(keepingCapacity:true)
            sceneTimes.removeAll(keepingCapacity:true)
            latency.removeAll(keepingCapacity:true)
        }
        if let first = playoutTrace.first {
            let relative = playoutTrace.map { "\($0.pts-first.pts)/\($0.ready-first.ready)" }.joined(separator:",")
            logLine("source/ready us: \(first.pts)/\(first.ready) + \(relative)")
            playoutTrace.removeAll(keepingCapacity:true)
        }
        let p95 = intervals.sorted()[Int(ceil(0.95 * n)) - 1]
        stagesLock.lock()
        let measured = systemMicros, names = roles
        systemMicros.removeAll(keepingCapacity:true)
        roles.removeAll(keepingCapacity:true)
        stagesLock.unlock()
        let stageText = measured.keys.sorted().map { String(format:"%@ %.2f",$0,measured[$0]!/1000/n) }.joined(separator:", ")
        let systemMS=Double(b.ri_system_time-a.ri_system_time)*scale
        var byThread = [String:Double]()
        for (id,t) in next.threads {
            guard let old = previous.threads[id], t.systemNS >= old.systemNS else { continue }
            let label = names[id]?.sorted().joined(separator:"+") ?? (t.name.isEmpty ? "other unnamed" : t.name)
            byThread[label,default:0] += Double(t.systemNS-old.systemNS) / (1e6*n)
        }
        let totals = byThread.filter{$0.value >= 0.01}.sorted{$0.value > $1.value}
        logLine("frame system threads ms/frame: " + totals.map{String(format:"%@ %.2f",$0.key,$0.value)}.joined(separator:", ")
                + String(format:", unobserved %.2f",systemMS-byThread.values.reduce(0,+)))
        logLine(String(format:"frame system CPU ms/frame: %@, unattributed %.2f",stageText,systemMS-measured.values.reduce(0,+)/1000/n))
        logLine(String(format: "frame cost: frames %d, window %.2f s, %.2f fps, p95 %.2f ms, CPU user %.3f system %.3f ms/frame, GPU %@ ms/frame, energy %@ mJ/frame, matte %.2f ms, paceFps %.1f",
                       intervals.count, seconds, n / seconds, p95, Double(b.ri_user_time - a.ri_user_time) * scale,
                       Double(b.ri_system_time - a.ri_system_time) * scale, gpu, energy, lastMatteMS, paceFPS))
    }
}
