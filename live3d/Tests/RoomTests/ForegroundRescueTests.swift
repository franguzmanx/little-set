import XCTest
@testable import LiveSplat

final class ForegroundRescueTests: XCTestCase {
    private func fillRect(_ buf: inout [UInt8], width: Int, height: Int,
                          x0: Int, y0: Int, x1: Int, y1: Int, value: UInt8) {
        for y in max(0, y0)...min(height - 1, y1) {
            let row = y * width
            for x in max(0, x0)...min(width - 1, x1) {
                buf[row + x] = value
            }
        }
    }

    func testLegacyEmptyPersonSupportUsesTheSelectorThreshold() {
        let w = 64, h = 64
        var labels = [UInt8](repeating: 0, count: w * h)
        fillRect(&labels, width: w, height: h, x0: 20, y0: 12, x1: 31, y1: 23, value: 1)
        fillRect(&labels, width: w, height: h, x0: 32, y0: 12, x1: 39, y1: 23, value: 2)

        for alpha: UInt8 in [0, 127] {
            let person = [UInt8](repeating: alpha, count: labels.count)
            XCTAssertFalse(ForegroundRescue.hasLegacyPersonSupport(person))
            let selected = ForegroundRescue.selectInstances(labels: labels, personMask: person,
                                                            width: w, height: h, faceBox: nil, rejectedFaces: [])
            XCTAssertTrue(selected.allKept.isEmpty)
        }

        let face = CGRect(x: 20.0 / 64, y: 1.0 - 24.0 / 64, width: 12.0 / 64, height: 12.0 / 64)
        let empty = [UInt8](repeating: 0, count: labels.count)
        let selectedByFace = ForegroundRescue.selectInstances(labels: labels, personMask: empty,
                                                              width: w, height: h, faceBox: face, rejectedFaces: [])
        XCTAssertEqual(selectedByFace.primary, [1])

        let visible = labels.map { $0 == 1 ? UInt8(128) : 0 }
        XCTAssertTrue(ForegroundRescue.hasLegacyPersonSupport(visible))
        let selectedByMatte = ForegroundRescue.selectInstances(labels: labels, personMask: visible,
                                                               width: w, height: h, faceBox: nil, rejectedFaces: [])
        XCTAssertEqual(selectedByMatte.primary, [1])
        XCTAssertEqual(selectedByMatte.attachedObjects, [2])
    }

    func testInvalidatedLegacyTriggerDoesNotWakeDepth() {
        let rescue = ForegroundRescue(mode: .gated)
        rescue.reset()

        XCTAssertFalse(rescue.noteGateTrigger(.fgDeficit, at: 1, expectedGeneration: 0))
        XCTAssertEqual(rescue.depthGateTriggerCount, 0)
        XCTAssertEqual(rescue.depthGateWakeCount, 0)
        XCTAssertFalse(rescue.isDepthGateActive(at: 1))

        XCTAssertTrue(rescue.noteGateTrigger(.fgDeficit, at: 1, expectedGeneration: 1))
        XCTAssertEqual(rescue.depthGateWakeCount, 1)
    }

    func testRescuesOverEarHeadphonesAndTranslucentPhoneWhileBlockingChairAndSecondPerson() {
        let w = 256, h = 256
        var person = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)

        // Face box in normalized bottom-up Vision coordinates: centered x=[0.40..0.60], y=[0.50..0.72]
        // In top-down 256x256: x=[102..154], y=[72..128]
        let faceBox = CGRect(x: 0.40, y: 0.50, width: 0.20, height: 0.22)

        // Person silhouette: head (102..154, 72..128) + torso/shoulders (72..184, 128..255)
        fillRect(&person, width: w, height: h, x0: 102, y0: 72, x1: 154, y1: 128, value: 255)
        fillRect(&person, width: w, height: h, x0: 72, y0: 128, x1: 184, y1: 255, value: 255)

        // Phone held in front of chest (110..146, 150..210): Vision person-seg left it translucent (alpha 80)!
        fillRect(&person, width: w, height: h, x0: 110, y0: 150, x1: 146, y1: 210, value: 80)

        // Foreground instance #1: presenter + headband (96..160, 52..71) + ear cups (84..101 & 155..172, 85..118) + solid phone
        fillRect(&fgLabels, width: w, height: h, x0: 102, y0: 72, x1: 154, y1: 128, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 72, y0: 128, x1: 184, y1: 255, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 96, y0: 52, x1: 160, y1: 71, value: 1)   // headband above head
        fillRect(&fgLabels, width: w, height: h, x0: 84, y0: 85, x1: 101, y1: 118, value: 1)  // left ear cup
        fillRect(&fgLabels, width: w, height: h, x0: 155, y0: 85, x1: 172, y1: 118, value: 1) // right ear cup

        // Foreground instance #2: compact phone/mug held beside right hand touching shoulder (185..204, 155..195)
        fillRect(&fgLabels, width: w, height: h, x0: 185, y0: 155, x1: 204, y1: 195, value: 2)

        // Foreground instance #3: large office chair backrest behind shoulders extending to bottom (25..71, 130..255)
        fillRect(&fgLabels, width: w, height: h, x0: 25, y0: 130, x1: 71, y1: 255, value: 3)

        // Foreground instance #4: distant background floor lamp not touching person (10..22, 40..200)
        fillRect(&fgLabels, width: w, height: h, x0: 10, y0: 40, x1: 22, y1: 200, value: 4)

        // Foreground instance #5: second person behind on the right (215..250, 70..255)
        fillRect(&fgLabels, width: w, height: h, x0: 215, y0: 70, x1: 250, y1: 255, value: 5)
        let secondFace = CGRect(x: 0.86, y: 0.55, width: 0.10, height: 0.14)

        let sel = ForegroundRescue.selectInstances(labels: fgLabels, personMask: person,
                                                   width: w, height: h,
                                                   faceBox: faceBox, rejectedFaces: [secondFace])
        XCTAssertTrue(sel.primary.contains(1), "Primary presenter instance must be kept")
        XCTAssertTrue(sel.attachedObjects.contains(2), "Compact held object touching hand must be kept")
        XCTAssertFalse(sel.allKept.contains(3), "Large office chair backrest touching bottom must be rejected")
        XCTAssertFalse(sel.allKept.contains(4), "Distant lamp not touching person must be rejected")
        XCTAssertFalse(sel.allKept.contains(5), "Second person containing rejected face must be rejected")

        // Generate soft foreground alpha only for kept instances (simulating obs.generateMask).
        for i in fgLabels.indices where sel.allKept.contains(Int(fgLabels[i])) {
            fgAlpha[i] = 255
        }

        let rescue = ForegroundRescue.composeRescueMask(fgAlpha: fgAlpha, labels: fgLabels,
                                                        personMask: person, width: w, height: h,
                                                        faceBox: faceBox, attachedInstances: sel.attachedObjects)

        // 1. Headband over crown rescued to 255
        XCTAssertEqual(rescue[60 * w + 128], 255, "Headband above bald head must be rescued")
        // 2. Left & right over-ear headphone cups rescued to 255
        XCTAssertEqual(rescue[100 * w + 92], 255, "Left headphone ear cup must be rescued")
        XCTAssertEqual(rescue[100 * w + 164], 255, "Right headphone ear cup must be rescued")
        // 3. Translucent phone held in front of chest promoted to solid 255
        XCTAssertEqual(rescue[180 * w + 128], 255, "Translucent phone over chest must be promoted to solid 255")
        // 4. Compact side-held object touching shoulder/hand rescued to 255
        XCTAssertEqual(rescue[175 * w + 194], 255, "Compact held object beside hand must be rescued")
        // 5. Chair, distant lamp, and second person strictly stay at 0
        XCTAssertEqual(rescue[200 * w + 45], 0, "Office chair backrest must stay 0")
        XCTAssertEqual(rescue[100 * w + 16], 0, "Distant lamp must stay 0")
        XCTAssertEqual(rescue[120 * w + 232], 0, "Second person must stay 0")
    }

    func testWavingHandRimAndSpreadFingerGapsProduceZeroRescueHalo() {
        let w = 256, h = 256
        var person = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)
        let faceBox = CGRect(x: 0.25, y: 0.55, width: 0.18, height: 0.22)

        // Head + torso on left-center
        fillRect(&person, width: w, height: h, x0: 64, y0: 58, x1: 110, y1: 114, value: 255)
        fillRect(&person, width: w, height: h, x0: 40, y0: 114, x1: 140, y1: 255, value: 255)

        // Raised open hand with 4 spread fingers (each 10 px wide, 5 px air gaps between fingers)
        fillRect(&person, width: w, height: h, x0: 148, y0: 155, x1: 210, y1: 215, value: 255) // palm
        for f in 0..<4 {
            let fx = 148 + f * 16
            fillRect(&person, width: w, height: h, x0: fx, y0: 115, x1: fx + 9, y1: 155, value: 255)
        }

        // Simulate low-res/lagging 512x512 fgAlpha: expanded 2 px outward around EVERY finger
        // AND bridging the narrow 5 px gaps between spread fingers!
        fillRect(&fgLabels, width: w, height: h, x0: 62, y0: 56, x1: 112, y1: 114, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 38, y0: 114, x1: 142, y1: 255, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 145, y0: 112, x1: 213, y1: 218, value: 1)
        // Put realistic partial anti-aliased person alpha (40) along the outer 2 px finger rim
        fillRect(&person, width: w, height: h, x0: 146, y0: 113, x1: 147, y1: 216, value: 40)
        for i in fgLabels.indices where fgLabels[i] == 1 { fgAlpha[i] = 255 }

        let rescue = ForegroundRescue.composeRescueMask(fgAlpha: fgAlpha, labels: fgLabels,
                                                        personMask: person, width: w, height: h,
                                                        faceBox: faceBox, attachedInstances: [])

        // Every single pixel along the hand rim and in the finger gaps MUST be 0 (zero white halo!)
        let fingerGapPixel = rescue[135 * w + 160]
        let handRimPixel = rescue[170 * w + 146]
        let totalNonZero = rescue.filter { $0 > 0 }.count
        XCTAssertEqual(fingerGapPixel, 0, "Air gap between spread fingers must never be filled")
        XCTAssertEqual(handRimPixel, 0, "Anti-aliased finger edge rim must never be overwritten")
        XCTAssertEqual(totalNonZero, 0, "Normal person + open waving hand with no headphones/phone must produce zero rescue pixels")
    }

    func testNativeHairAndSpreadFingersKeepEveryMattePixel() {
        let width = 2016, height = 1512, side = 512
        var native = [UInt8](repeating:0, count:width * height)
        func patch(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
            for row in y..<y+h {
                for col in x..<x+w {
                    let rim = row == y || row == y+h-1 || col == x || col == x+w-1
                    let i = row*width+col
                    native[i] = max(native[i], rim ? 96 : 255)
                }
            }
        }
        patch(500, 380, 300, 360)
        patch(360, 735, 610, 770)
        for x in stride(from: 515, to: 785, by: 9) { patch(x, 356 + x%7, 3, 36) }
        patch(1140, 700, 290, 250)
        for finger in 0..<5 { patch(1140+finger*58, 540+finger*8, 35, 200) }
        var person = [UInt8](repeating:0, count:side*side)
        for y in 0..<side {
            for x in 0..<side { person[y*side+x] = native[(y*height/side)*width + x*width/side] }
        }
        var coarse = person
        for y in 1..<side-1 {
            for x in 1..<side-1 {
                let i = y*side+x
                coarse[i] = max(person[i], person[i-1], person[i+1], person[i-side], person[i+side])
            }
        }
        let rescue = ForegroundRescue.composeRescueMask(fgAlpha:coarse, labels:coarse.map { $0 > 0 ? 1 : 0 },
            personMask:person, width:side, height:side,
            faceBox:CGRect(x:500.0/2016, y:1-740.0/1512, width:300.0/2016, height:360.0/1512), attachedInstances:[])
        // An all-zero additive plane is also zero after interpolation onto the native matte.
        XCTAssertEqual(rescue.filter { $0 != 0 }.count, 0)
    }

    func testBlocksHighBackChairHeadrestFloatingWingsAndArmpitGap() {
        let w = 256, h = 256
        var person = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)

        // Centered presenter: face x=[102..154], y=[72..128] (fw=52, fh=56)
        let faceBox = CGRect(x: 0.40, y: 0.50, width: 0.20, height: 0.22)
        fillRect(&person, width: w, height: h, x0: 102, y0: 72, x1: 154, y1: 128, value: 255)  // head
        fillRect(&person, width: w, height: h, x0: 72, y0: 128, x1: 184, y1: 255, value: 255)  // torso
        // Outstretched right elbow/arm creating an armpit gap at x=[185..204], y=[155..220]
        fillRect(&person, width: w, height: h, x0: 205, y0: 155, x1: 222, y1: 225, value: 255)

        // Scenario A: High-back office/gaming chair merged into primary instance #1:
        // rises behind head/neck (x=76..180, y=48..255) AND fills the armpit gap (x=185..204, y=155..220)
        fillRect(&fgLabels, width: w, height: h, x0: 76, y0: 48, x1: 180, y1: 255, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 54, y0: 140, x1: 204, y1: 255, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 205, y0: 155, x1: 222, y1: 225, value: 1)

        // Scenario B: Separate tall chair wing peeking behind left shoulder (not touching bottom)
        fillRect(&fgLabels, width: w, height: h, x0: 36, y0: 132, x1: 53, y1: 230, value: 2)

        // Scenario C: Separate floating wide chair headrest behind head/neck (occluded by head #1 in front)
        fillRect(&fgLabels, width: w, height: h, x0: 80, y0: 46, x1: 176, y1: 112, value: 3)
        fillRect(&fgLabels, width: w, height: h, x0: 102, y0: 72, x1: 154, y1: 128, value: 1)

        let sel = ForegroundRescue.selectInstances(labels: fgLabels, personMask: person,
                                                   width: w, height: h,
                                                   faceBox: faceBox, rejectedFaces: [])
        XCTAssertTrue(sel.primary.contains(1), "Primary presenter instance must be kept")
        XCTAssertFalse(sel.allKept.contains(2), "Tall chair wing behind shoulder must be rejected")
        XCTAssertFalse(sel.allKept.contains(3), "Wide floating chair headrest must be rejected")

        for i in fgLabels.indices where sel.allKept.contains(Int(fgLabels[i])) {
            fgAlpha[i] = 255
        }
        let rescue = ForegroundRescue.composeRescueMask(fgAlpha: fgAlpha, labels: fgLabels,
                                                        personMask: person, width: w, height: h,
                                                        faceBox: faceBox, attachedInstances: sel.attachedObjects)

        XCTAssertEqual(rescue[60 * w + 128], 0, "High-back chair headrest above head must stay 0")
        XCTAssertEqual(rescue[100 * w + 88], 0, "High-back chair bolster beside ear must stay 0")
        XCTAssertEqual(rescue[185 * w + 195], 0, "Chair backrest visible in armpit gap must stay 0")
        XCTAssertEqual(rescue[180 * w + 45], 0, "Floating chair wing beside shoulder must stay 0")
    }

    func testBlocksBackgroundChairBesideHandSuitcaseAtBottomAndFillsInteriorFaceHole() {
        let w = 256, h = 256
        var person = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)

        let faceBox = CGRect(x: 0.40, y: 0.50, width: 0.20, height: 0.22)
        // Head + torso + outstretched left hand & right elbow
        fillRect(&person, width: w, height: h, x0: 102, y0: 72, x1: 154, y1: 128, value: 255)
        fillRect(&person, width: w, height: h, x0: 72, y0: 128, x1: 184, y1: 255, value: 255)
        fillRect(&person, width: w, height: h, x0: 25, y0: 145, x1: 72, y1: 185, value: 255)
        // Small interior eye-gap hole inside faceBox (hands covering face): alpha dips to 60
        fillRect(&person, width: w, height: h, x0: 122, y0: 94, x1: 130, y1: 102, value: 60)

        // Primary presenter instance #1
        fillRect(&fgLabels, width: w, height: h, x0: 102, y0: 72, x1: 154, y1: 128, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 72, y0: 128, x1: 184, y1: 255, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 25, y0: 145, x1: 72, y1: 185, value: 1)

        // Instance #2: distant red office chair sitting beside outstretched hand (taller than 1.5*fh)
        fillRect(&fgLabels, width: w, height: h, x0: 4, y0: 110, x1: 24, y1: 215, value: 2)

        // Instance #3: suitcase sitting at bottom-right touching lower edge
        fillRect(&fgLabels, width: w, height: h, x0: 185, y0: 205, x1: 230, y1: 254, value: 3)

        let sel = ForegroundRescue.selectInstances(labels: fgLabels, personMask: person,
                                                   width: w, height: h,
                                                   faceBox: faceBox, rejectedFaces: [])
        XCTAssertTrue(sel.primary.contains(1))
        XCTAssertFalse(sel.allKept.contains(2), "Background chair beside hand must be rejected")
        XCTAssertFalse(sel.allKept.contains(3), "Suitcase touching bottom edge must be rejected")

        for i in fgLabels.indices where sel.allKept.contains(Int(fgLabels[i])) {
            fgAlpha[i] = 255
        }
        let rescue = ForegroundRescue.composeRescueMask(fgAlpha: fgAlpha, labels: fgLabels,
                                                        personMask: person, width: w, height: h,
                                                        faceBox: faceBox, attachedInstances: sel.attachedObjects)
        XCTAssertEqual(rescue[98 * w + 126], 255, "Strictly enclosed interior eye hole inside faceBox must be filled")
        XCTAssertEqual(rescue[160 * w + 14], 0, "Background chair beside hand must stay 0")
        XCTAssertEqual(rescue[230 * w + 205], 0, "Suitcase touching bottom edge must stay 0")
    }

    func testLoweredHeadDoesNotRescueThePreviousCrown() {
        let w = 256, h = 256
        var current = [UInt8](repeating: 0, count: w * h)
        fillRect(&current, width: w, height: h, x0: 100, y0: 64, x1: 156, y1: 128, value: 255)
        fillRect(&current, width: w, height: h, x0: 76, y0: 128, x1: 180, y1: 255, value: 255)
        var previous = current
        fillRect(&previous, width: w, height: h, x0: 106, y0: 40, x1: 150, y1: 63, value: 255)
        var objects = previous
        // Headphone outside the person matte stays eligible.
        fillRect(&objects, width: w, height: h, x0: 88, y0: 79, x1: 99, y1: 104, value: 255)
        let labels = objects.map { UInt8($0 > 0 ? 1 : 0) }
        // Ambiguous depth at the newly revealed wall beside the hair.
        let depth = objects.map { Float($0 > 0 ? 0.52 : 0.12) }
        let unfiltered = ForegroundRescue.composeDepthAnchoredRescueMask(
            fgAlpha: objects, labels: labels, personMask: current, depth: depth,
            width: w, height: h, faceBox: CGRect(x: 0.4, y: 0.5, width: 0.2, height: 0.25))
        XCTAssertGreaterThan(unfiltered.prefix(64 * w).filter { $0 > 0 }.count, 0)
        var scratch = ForegroundRescue.ComposeScratch()
        let face = CGRect(x: 0.4, y: 0.5, width: 0.2, height: 0.25)
        for box in [face, nil] {
            ForegroundRescue.composeDepthAnchoredRescueMask(
                fgAlpha: objects, personMask: current, depth: depth,
                width: w, height: h, faceBox: box, sourcePerson: previous, scratch: &scratch)
            XCTAssertEqual(scratch.out.prefix(64 * w).filter { $0 > 0 }.count, 0)
            XCTAssertGreaterThan(scratch.out[90 * w + 94], 200)
        }
    }

    func testDepthAnchoredRescueKeepsHeldObjectsTouchingBottomAndBlocksFurnitureDeskWallAndFingers() {
        let w = 256, h = 256
        var person = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)
        var depth = [Float](repeating: 0.12, count: w * h)

        let faceBox = CGRect(x: 0.40, y: 0.56, width: 0.20, height: 0.22)
        // Head + torso at depth 0.50..0.55
        fillRect(&person, width: w, height: h, x0: 102, y0: 56, x1: 154, y1: 112, value: 255)
        fillRect(&person, width: w, height: h, x0: 76, y0: 112, x1: 180, y1: 255, value: 255)
        for y in 56...255 {
            for x in 76...180 where person[y * w + x] > 0 { depth[y * w + x] = 0.52 }
        }

        // Large held object (lowered mug / open book / newspaper) touching bottom edge of frame:
        // x=96..170, y=170..255, depth=0.92 (in front of torso), Vision personMask dropped to 0.
        fillRect(&person, width: w, height: h, x0: 96, y0: 170, x1: 170, y1: 255, value: 0)
        for y in 170...255 {
            for x in 96...170 {
                depth[y * w + x] = 0.92
                fgLabels[y * w + x] = 2
                fgAlpha[y * w + x] = 255
            }
        }
        // Mug handle sticking out on right (x=171..190, y=195..220) where fgAlpha dropped out, depth=0.90
        for y in 195...220 {
            for x in 171...190 { depth[y * w + x] = 0.90 }
        }

        // Chair behind left shoulder: fgAlpha=255, touches torso, but depth=0.38 < dNearFloor (~0.50)
        for y in 120...245 {
            for x in 32...75 {
                depth[y * w + x] = 0.38
                fgLabels[y * w + x] = 1
                fgAlpha[y * w + x] = 255
            }
        }

        // Foreground desk / parapet wall on far right: high depth (0.60), fgAlpha=0 (not foreground instance)
        for y in 190...255 {
            for x in 200...255 { depth[y * w + x] = 0.60 }
        }

        let rescue = ForegroundRescue.composeDepthAnchoredRescueMask(
            fgAlpha: fgAlpha, labels: fgLabels, personMask: person, depth: depth,
            width: w, height: h, faceBox: faceBox
        )

        // Held object center AND bottom-edge row AND handle rescued solidly
        XCTAssertGreaterThanOrEqual(rescue[210 * w + 130], 240, "Held object core must be solidly rescued")
        XCTAssertGreaterThanOrEqual(rescue[255 * w + 130], 240, "Held object touching bottom edge must not be eroded away")
        XCTAssertGreaterThanOrEqual(rescue[208 * w + 180], 240, "Close mug handle must be rescued even if fgAlpha drops")
        // Zero-moat seam overlap inside person boundary at y=169
        XCTAssertEqual(rescue[169 * w + 130], 255, "Interior seam pixel inside personMask must overlap at 255 to prevent moat")
        // Chair behind shoulder and foreground desk/wall strictly stay at 0
        XCTAssertEqual(rescue[180 * w + 50], 0, "Chair behind shoulder must be rejected by near-field depth")
        XCTAssertEqual(rescue[220 * w + 225], 0, "Foreground desk/parapet with fgAlpha=0 must stay 0")
    }

    private func bottomEdgeRescue(width: Int, height: Int, object: CGRect,
                                  bridgeRows: Int, supportedRows: Int, mirrored: Bool = false,
                                  tableLip: CGRect = .zero) -> [UInt8] {
        var person = [UInt8](repeating: 0, count: width * height)
        var alpha = person
        var depth = [Float](repeating: 0.12, count: person.count)
        for y in (height / 3)..<height {
            for x in (width / 4)..<width {
                let i = y * width + (mirrored ? width - 1 - x : x)
                if x < width * 3 / 4 {
                    person[i] = 255
                    depth[i] = 0.52
                }
                let point = CGPoint(x: x, y: y)
                let inside = object.contains(point)
                if inside || tableLip.contains(point) || (y >= height - bridgeRows && x >= width / 2) {
                    person[i] = 0
                    depth[i] = 0.80
                    if inside && y < Int(object.minY) + supportedRows { alpha[i] = 255 }
                }
            }
        }
        return ForegroundRescue.composeDepthAnchoredRescueMask(
            fgAlpha: alpha, labels: alpha.map { $0 > 0 ? 2 : 0 }, personMask: person,
            depth: depth, width: width, height: height, faceBox: nil
        )
    }

    func testSideFurnitureConnectedOnlyByThinTabletopIsRejected() {
        for (width, height, rows) in [(256, 256, 2), (320, 180, 4), (512, 512, 12)] {
            let chair = CGRect(x: width * 7 / 8, y: height * 3 / 4, width: width / 8, height: height / 4)
            for mirrored in [false, true] {
                let rescue = bottomEdgeRescue(width: width, height: height, object: chair,
                                              bridgeRows: rows, supportedRows: mirrored ? 5 : 0, mirrored: mirrored)
                let left = mirrored ? 0 : Int(chair.minX)
                var rescued = 0
                for y in Int(chair.minY)..<height {
                    let start = y * width + left
                    rescued += rescue[start..<(start + Int(chair.width))].filter { $0 != 0 }.count
                }
                XCTAssertEqual(rescued, 0, "Furniture at \(width)x\(height), mirrored: \(mirrored)")
            }
        }
    }

    func testShorterTabletopReconstructionCannotRestorePartOfRejectedChair() {
        // The thicker lip survives erosion. It can grow into the chair but
        // cannot reach the frame edge within the reconstruction budget.
        let rescue = bottomEdgeRescue(
            width: 256, height: 256, object: CGRect(x: 224, y: 192, width: 32, height: 64),
            bridgeRows: 2, supportedRows: 0, tableLip: CGRect(x: 128, y: 249, width: 76, height: 7)
        )
        let chair = (192..<256).flatMap { y in rescue[(y * 256 + 224)..<((y + 1) * 256)] }
        XCTAssertEqual(chair.filter { $0 != 0 }.count, 0)
    }

    func testLowHeldObjectsAndCroppedHandStayConnected() {
        let cases: [(String, CGRect, Int, Int)] = [
            ("low phone", CGRect(x: 168, y: 202, width: 24, height: 54), 0, 0),
            ("low mug", CGRect(x: 160, y: 218, width: 52, height: 38), 0, 38),
            ("bottle", CGRect(x: 175, y: 136, width: 26, height: 120), 0, 0),
            ("wide book", CGRect(x: 92, y: 192, width: 164, height: 64), 0, 0),
            ("cropped hand", CGRect(x: 164, y: 218, width: 92, height: 38), 0, 0),
            ("supported object at edge", CGRect(x: 224, y: 192, width: 32, height: 64), 2, 64)
        ]
        for (name, object, bridgeRows, supportedRows) in cases {
            let rescue = bottomEdgeRescue(width: 256, height: 256, object: object,
                                          bridgeRows: bridgeRows, supportedRows: supportedRows)
            // Exclude the one-pixel feather, but include the unfiltered frame boundary.
            let right = object.maxX == 256 ? 256 : Int(object.maxX) - 1
            for y in (Int(object.minY) + 1)..<256 {
                let row = rescue[(y * 256 + Int(object.minX) + 1)..<(y * 256 + right)]
                XCTAssertEqual(row.min(), 255, "\(name) at row \(y)")
            }
        }
    }

    func testDepthAnchoredNativeHairAndSpreadFingersKeepEveryMattePixel() {
        let width = 2016, height = 1512, side = 512
        var native = [UInt8](repeating: 0, count: width * height)
        func patch(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
            for row in y..<(y + h) {
                for col in x..<(x + w) {
                    let rim = row == y || row == y + h - 1 || col == x || col == x + w - 1
                    let i = row * width + col
                    native[i] = max(native[i], rim ? 96 : 255)
                }
            }
        }
        patch(500, 380, 300, 360)
        patch(360, 735, 610, 770)
        for x in stride(from: 515, to: 785, by: 9) { patch(x, 356 + x % 7, 3, 36) }
        patch(1140, 700, 290, 250)
        for finger in 0..<5 { patch(1140 + finger * 58, 540 + finger * 8, 35, 200) }
        var person = [UInt8](repeating: 0, count: side * side)
        for y in 0..<side {
            for x in 0..<side { person[y * side + x] = native[(y * height / side) * width + x * width / side] }
        }
        var coarse = person
        var depth = [Float](repeating: 0.15, count: side * side)
        for y in 1..<(side - 1) {
            for x in 1..<(side - 1) {
                let i = y * side + x
                coarse[i] = max(person[i], person[i - 1], person[i + 1], person[i - side], person[i + side])
                if coarse[i] > 0 { depth[i] = 0.62 }
            }
        }
        let rescue = ForegroundRescue.composeDepthAnchoredRescueMask(
            fgAlpha: coarse, labels: coarse.map { $0 > 0 ? 1 : 0 },
            personMask: person, depth: depth, width: side, height: side,
            faceBox: CGRect(x: 500.0 / 2016, y: 1 - 740.0 / 1512, width: 300.0 / 2016, height: 360.0 / 1512)
        )
        XCTAssertEqual(rescue.filter { $0 != 0 }.count, 0, "Rule 4: open hand, spread fingers, and hair must produce 0 rescue pixels")
        var changed = 0
        for y in 0..<height {
            for x in 0..<width {
                let original = native[y * width + x]
                let addition = rescue[(y * side / height) * side + x * side / width]
                if max(original, addition) != original { changed += 1 }
            }
        }
        XCTAssertEqual(changed, 0, "Every native alpha sample must survive auxiliary rescue")
    }

    func testRescuesProtrudingThinBombillaStrawAndNearFieldDetachedGourdWithoutTouchingRearBystanders() {
        let w = 256, h = 256
        var person = [UInt8](repeating: 0, count: w * h)
        let fgLabels = [UInt8](repeating: 0, count: w * h)
        let fgAlpha = [UInt8](repeating: 0, count: w * h)
        var depth = [Float](repeating: 0.02, count: w * h)

        let faceBox = CGRect(x: 0.38, y: 0.50, width: 0.20, height: 0.25)
        // Presenter head + torso at depth 0.14
        fillRect(&person, width: w, height: h, x0: 96, y0: 64, x1: 148, y1: 128, value: 255)
        fillRect(&person, width: w, height: h, x0: 70, y0: 128, x1: 185, y1: 255, value: 255)
        for y in 64...255 {
            for x in 70...185 where person[y * w + x] > 0 { depth[y * w + x] = 0.14 }
        }

        // Ultra-near mate gourd held on the right (x=196..244, y=165..235), segmented by Apple Vision at 255
        fillRect(&person, width: w, height: h, x0: 196, y0: 165, x1: 244, y1: 235, value: 255)
        for y in 165...235 {
            for x in 196...244 { depth[y * w + x] = 0.88 }
        }
        // Thin protruding metallic bombilla straw (4 px wide, 38 px tall) above gourd rim where
        // both Apple Vision personMask == 0 and Vision fgAlpha == 0, while depth == 0.68.
        for y in 127..<165 {
            for x in 208...211 { depth[y * w + x] = 0.68 }
        }

        let rescue = ForegroundRescue.composeDepthAnchoredRescueMask(
            fgAlpha: fgAlpha, labels: fgLabels, personMask: person, depth: depth,
            width: w, height: h, faceBox: faceBox
        )
        XCTAssertGreaterThanOrEqual(rescue[140 * w + 210], 220, "Protruding thin near-field bombilla straw must be rescued")
        XCTAssertGreaterThanOrEqual(rescue[162 * w + 210], 220, "Straw base connecting to gourd rim must be rescued")
        // Presenter's shoulder/head rims stay strictly 0
        XCTAssertEqual(rescue[90 * w + 95], 0, "Head rim must stay 0")
        XCTAssertEqual(rescue[180 * w + 69], 0, "Torso rim must stay 0")

        // PresenterMatte near-field detached component check:
        // Detached right-edge gourd (id 2, depth 0.88) -> kept; rear bystander (id 3, depth 0.05) -> rejected.
        let cols = 128, rows = 72
        var labels = [Int](repeating: 0, count: cols * rows)
        for y in 18..<rows {
            for x in 35..<92 { labels[y * cols + x] = 1 }
        }
        for y in 46..<66 {
            for x in 98..<122 { labels[y * cols + x] = 2 }
        }
        for y in 20..<55 {
            for x in 5..<20 { labels[y * cols + x] = 3 }
        }
        XCTAssertTrue(
            PresenterMatte.isNearFieldDetachedForeground(
                componentID: 2, primaryID: 1, labels: labels, columns: cols, rows: rows,
                depth: depth, depthWidth: w, depthHeight: h
            ),
            "Detached near-field held gourd strictly in front of presenter must be kept"
        )
        XCTAssertFalse(
            PresenterMatte.isNearFieldDetachedForeground(
                componentID: 3, primaryID: 1, labels: labels, columns: cols, rows: rows,
                depth: depth, depthWidth: w, depthHeight: h
            ),
            "Distant rear bystander behind presenter must remain rejected"
        )
    }
}
