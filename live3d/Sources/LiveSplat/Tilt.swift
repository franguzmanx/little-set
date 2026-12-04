// How the Mac itself is tilted, from its own accelerometer (Apple silicon MacBooks; read without administrator rights: checked).
//
// Why: the lid sensor only says the angle between keyboard and screen. On a desk that is the camera's angle. On a lap, a sofa arm or a
// laptop stand the keyboard is tilted too, and "lid - 90" then put the camera far too high (a 118 degree lid on a stand tilted 26 degrees
// looks up 2 degrees, not 28: the room showed ceiling and the person seemed to float).
// The sensor is not public API. Without it (older Macs, or macOS refusing) basePitch is nil and the app behaves as before.
import Foundation
import IOKit
import IOKit.hid

final class TiltSensor {
    private let m = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    private var device: IOHIDDevice?
    private var scheduled = false
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private let lock = NSLock()
    private var g: (x: Double, y: Double, z: Double)?, reports = 0

    /// Degrees the keyboard is tilted towards you (hinge higher than the trackpad = +). nil until the sensor has answered.
    var basePitch: Double? { if let r = clipReplay { return r.v("basePitch") }; lock.lock(); defer { lock.unlock() }; return g.map { -atan2($0.y, -$0.z) * 180 / Double.pi } }
    /// Degrees the Mac leans to one side.
    var roll: Double? { if let r = clipReplay { return r.v("roll") }; lock.lock(); defer { lock.unlock() }; return g.map { atan2($0.x, -$0.z) * 180 / Double.pi } }

    init() {
        // Archived tilt comes from the recording. A replay never needs the physical accelerometer.
        guard mode != "clip", !flags.contains("--headless") else { return }
        // the sensor sleeps until its driver is told to report
        var it: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it)
        while case let s = IOIteratorNext(it), s != 0 {
            let usage = (IORegistryEntrySearchCFProperty(s, kIOServicePlane, "PrimaryUsage" as CFString, kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively)) as? NSNumber)?.intValue
            if usage == nil || usage == 3 {
                for (k, v) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 50000)] { IORegistryEntrySetCFProperty(s, k as CFString, v as NSNumber) }
            }
            IOObjectRelease(s)
        }
        IOHIDManagerSetDeviceMatching(m, ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 3] as CFDictionary)
        IOHIDManagerOpen(m, 0)

        for d in (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>) ?? [] where (IOHIDDeviceGetProperty(d, "Product" as CFString) as? String) == "accel" {
            guard IOHIDDeviceOpen(d, 0) == kIOReturnSuccess else { continue }
            IOHIDDeviceRegisterInputReportCallback(d, buf, 64, { ctx, _, _, _, _, rep, len in
                guard let ctx, len >= 18 else { return }
                let me = Unmanaged<TiltSensor>.fromOpaque(ctx).takeUnretainedValue()
                let v = (0..<3).map { i -> Double in var x: Int32 = 0; memcpy(&x, rep + 6 + i * 4, 4); return Double(x) / 65536 }
                let n = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).squareRoot()
                guard n > 0.85, n < 1.15 else { return }                  // being moved or bumped: that is not gravity
                me.lock.lock()
                if let o = me.g { let a = 0.08; me.g = (o.x + (v[0] - o.x) * a, o.y + (v[1] - o.y) * a, o.z + (v[2] - o.z) * a) } else { me.g = (v[0], v[1], v[2]) }
                me.reports += 1; me.lock.unlock()
            }, Unmanaged.passUnretained(self).toOpaque())
            device = d
            setActive(true)
            break
        }
        logLine(device != nil ? "tilt sensor: found" : "tilt sensor: none (camera angle = lid - 90, as before)")
    }

    func setActive(_ active: Bool) {
        guard let device, active != scheduled else { return }
        scheduled = active
        if active {
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        } else {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            // The last reading stays while stopped. One raw sample after a restart is several degrees off,
            // and the room drew tilted until the filter caught up. A Mac moved meanwhile eases to its new tilt.
        }
    }

    deinit {
        setActive(false)
        if let device { IOHIDDeviceClose(device, 0) }
        buf.deallocate()
    }
}
