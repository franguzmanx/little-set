// Replay-only colour/exposure check. The six backgrounds share the same camera,
// presenter mask and sensor samples. Each sequence starts with a new stage.
import Foundation
import CoreImage
import Vision

func runPhotometryCheck() throws {
    let dir=URL(fileURLWithPath:args[4],isDirectory:true)
    guard let repo = ClipPaths.repo(),
          ClipPaths.real(dir.path).hasPrefix(repo.appendingPathComponent(ClipPaths.directory).appendingPathComponent("out").path + "/")
    else { throw CocoaError(.fileWriteNoPermission) }
    if FileManager.default.fileExists(atPath:dir.appendingPathComponent("fixture.json").path) {
        try checkFixture(dir)
    } else {
        let sets = try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).sorted{$0.path<$1.path}
        guard !sets.isEmpty else {throw CocoaError(.fileReadCorruptFile)}
        for fixture in sets {
            let path=ClipPaths.real(fixture.path)
            guard path.hasPrefix(ClipPaths.real(dir.path)+"/") else {throw CocoaError(.fileReadNoPermission)}
            let clock=try JSONDecoder().decode(FixtureClock.self,from:Data(contentsOf:fixture.appendingPathComponent("clock.json")))
            setenv("DATE",clock.date,1);setenv("HOUR",String(clock.hour),1)
            try checkFixture(fixture)
        }
    }
}
private struct FixtureClock: Decodable { let date:String; let hour:Double }

private func checkFixture(_ dir:URL) throws {
    let file=dir.appendingPathComponent("fixture.json")
    let fixture=try JSONDecoder().decode(PhotometryFixture.self,from:Data(contentsOf:file))
    let ext=CGRect(x:0,y:0,width:W,height:H)
    let space=CGColorSpace(name:CGColorSpace.sRGB)!
    let supported = Set(["original","blue","red","green","black","white","blue-light"])
    guard Set(fixture.names) == supported else { throw CocoaError(.fileReadCorruptFile) }
    for name in fixture.names {
        try autoreleasepool {
            guard let stage=Stage(dir:platesDir) else { throw CocoaError(.fileReadCorruptFile) }
            var rows=[[String:Any]]()
            for mark in fixture.frames {
                guard let camera=CIImage(contentsOf:dir.appendingPathComponent("\(name)-\(mark.index).png")),
                      let matte=CIImage(contentsOf:dir.appendingPathComponent("matte-\(mark.index).png"),options:[.colorSpace:NSNull()])
                else { throw CocoaError(.fileReadCorruptFile) }
                let time = Double(mark.index) / 30
                stage.captureInterval = max(0, time - (stage.lastCaptureTime ?? time))
                stage.lastCaptureTime = time // Fixture indices use the 30 fps test timeline.
                stage.tiltNow=CGFloat(mark.tilt);stage.tilt=stage.tiltNow
                stage.rollNow=CGFloat(mark.roll);stage.roll=stage.rollNow
                let ev = mark.roomEV ?? 0
                stage.roomExposure.restoreEV(ev, applied: ev)
                stage.sx.feed(lux:mark.useAmbient == false ? nil : mark.lux,kelvin:mark.useAmbient == false ? nil : mark.kelvin)
                let request = VNDetectFaceLandmarksRequest()
                try VNImageRequestHandler(ciImage: camera).perform([request])
                let face = request.results?.max { $0.boundingBox.width < $1.boundingBox.width }
                // The fixture can contain sparse stills. Use their actual timing:
                // a gap cannot qualify as a continuous camera opening.
                let size = CGRect(x:0,y:0,width:32,height:18)
                func byteGrid(_ image: CIImage, color: CGColorSpace?) -> [UInt8] {
                    var values = [UInt8](repeating:0,count:32*18)
                    let scaled = RoomTone.Range.thumbnail(image, grid:size)
                    ciContext.render(scaled,toBitmap:&values,rowBytes:32,bounds:size,format:.L8,colorSpace:color)
                    return values
                }
                let signal = CaptureLuma.Sample(codes:byteGrid(camera,color:CGColorSpace(name:CGColorSpace.genericGrayGamma2_2)),
                                                matte:byteGrid(matte,color:nil),sRGB:false,knownTransfer:false)
                stage.observeToneOpening(signal,metadata:[:],at:time)
                stage.lensFace=face?.boundingBox
                if stage.toneOpening.validFrame, request.results?.count == 1, let face, abs(face.yaw?.doubleValue ?? 0) < .pi / 6 {
                    stage.cameraLight.observe(CameraLight.measure(camera, face: face))
                }
                if stage.toneOpening.validFrame {
                    stage.roomMatch.observe(face.flatMap { RoomMatch.sample(camera, mask: matte, face: $0.boundingBox, yaw: $0.yaw?.doubleValue) }, at: time)
                }
                var room:CIImage?
                stage.replayProbe={key,image in if key=="finished-room" {room=image}}
                _=stage.compose(frame:camera,mask:matte,people:matte)
                guard let room else { throw CocoaError(.fileReadCorruptFile) }
                try ciContext.writePNGRepresentation(of:room.cropped(to:ext),to:dir.appendingPathComponent("room-\(name)-\(mark.index).png"),format:.RGBA8,colorSpace:space,options:[:])
                let gain = stage.roomBalance
                rows.append(["index":mark.index,"cameraFrame":stage.toneOpening.reason,"tintEnabled":true,"tint":[gain.x/gain.y,1,gain.z/gain.y],
                             "gain":Float(stage.setGain) * simd_dot(gain, SIMD3(0.2126,0.7152,0.0722)),"face":stage.roomMatch.face?.luminance ?? -1,
                             "side":stage.roomMatch.face?.side ?? 0,"state":stage.sx.applied])
            }
            try JSONSerialization.data(withJSONObject:rows,options:[.sortedKeys]).write(to:dir.appendingPathComponent("light-\(name).json"))
        }
    }
}

private struct PhotometryFixture: Decodable {
    struct Frame: Decodable {
        var roomEV: Double?
        var index:Int
        var tilt,roll:Double
        var lux,kelvin:Double?
        var useAmbient:Bool?
    }
    var frames:[Frame]
    var names:[String]
}
