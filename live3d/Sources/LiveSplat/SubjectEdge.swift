import CoreImage
import Foundation
import Metal

// The soft edge in the camera already contains some of the original room.
// Estimate both local colours and replace only the background contribution.
final class SubjectEdge {
    private var generation=0
    private var historyFrame = -1
    var metalInputs: BoundaryInputs?
    private var pool: BufPool?
    private var poolSize = CGSize.zero
    private var historySize = CGSize(width: W, height: H)
    private var history: CIImage?
    private var completedWall: (image: CIImage, pose: CGPoint)?
    private var lastCameraHalf: CGFloat?
    private lazy var historyQueue = DispatchQueue(label:"camera background history")
    var hasAllocatedPool: Bool { pool != nil }
    private func historyPool(for size: CGSize) -> BufPool {
        if let pool, poolSize == size { return pool }
        let created = BufPool(Int(size.width), Int(size.height))
        pool = created
        poolSize = size
        return created
    }
    private final class HistoryRead {
        let ready = DispatchGroup()
        var image: CIImage?
    }
    private var historyRead: HistoryRead?
    private var nextObservation: CIImage?

    // This frame composites against the previous observation. The new one is
    // first needed by the next frame, after today's output has been submitted.
    func submitHistory(meter: LiveFrameMeter?) {
        guard let sample = nextObservation else { return }
        nextObservation = nil
        let targetPool = historyPool(for: sample.extent.size)
        let read = HistoryRead()
        historyRead = read
        historyQueue.async(group:read.ready) {
            let started = meter?.threadSystemTime()
            read.image = targetPool.keep(sample,sample.extent,linearSpace)
            meter?.finish("edge history worker",since:started)
        }
    }

    func releaseBuffers() {
        historyRead = nil
        nextObservation = nil
        pendingObservation = nil
        history = nil
        completedWall = nil
        observationsNeededForHold = 0
        lastCameraHalf = nil
        heldBackground = nil
        metalInputs = nil
        pool?.flush()
        pool = nil
        poolSize = .zero
    }

    private func consumeHistory() {
        guard let read = historyRead else { return }
        read.ready.wait()
        history = read.image
        historyRead = nil
    }
    private var heldBackground: CIImage?
    private var observationsNeededForHold = 0
    private var pendingObservation: (() -> CIImage?)?
    private var lastHold = -1000
    private var lastPose = CGPoint.zero
    private var lastCameraToMatte = CGAffineTransform.identity

    // Alpha encodes confidence and age. A cleared position needs two agreeing
    // camera samples. A covered position expires after 2.5 s at 30 fps.
    private static let record = CIColorKernel(source: """
    kernel vec4 record(__sample camera, __sample mask, __sample past) {
        vec3 old = past.rgb/max(past.a,0.001);
        float age = max(0.0,past.a-0.02);
        if (mask.r < 0.015) {
            vec3 delta = abs(sqrt(max(camera.rgb,vec3(0.0)))-sqrt(max(old,vec3(0.0))));
            float agrees = step(max(max(delta.r,delta.g),delta.b),0.06)*step(0.49,past.a);
            age = mix(0.5,1.0,agrees);
            old = camera.rgb;
        }
        return vec4(old*age,age);
    }
    """)
    // Only an independently tracked part can reclaim photographed pixels here.
    // A visible change must agree with a previously observed empty background.
    private static let held = CIColorKernel(source:"""
    kernel vec4 held(__sample matte, __sample frame, __sample past, __sample tracked) {
        vec3 empty = past.rgb/max(0.001,past.a);
        vec3 delta = abs(sqrt(max(frame.rgb,0.0))-sqrt(max(empty,0.0)));
        float occupied=smoothstep(0.115,0.24,max(delta.r,max(delta.g,delta.b)));
        float a=max(matte.r,tracked.r*occupied*smoothstep(0.50,0.64,past.a));
        return vec4(vec3(a),1.0);
    }
    """)

    func referenceForHold(pose: CGPoint, cameraToMatte: CGAffineTransform, frame: Int) -> CIImage? {
        guard abs(pose.x-lastPose.x)<=0.1, abs(pose.y-lastPose.y)<=0.1, cameraToMatte==lastCameraToMatte else {
            heldBackground=nil
            return nil
        }
        // A shifted wall can corroborate matching pixels, but parallax alone
        // can look like a new object. Require two fresh observations first.
        if frame-lastHold>1 && observationsNeededForHold == 0 {
            consumeHistory()
            heldBackground = pendingObservation?() ?? history
        }
        lastHold=frame
        return heldBackground
    }

    func heldMatte(_ matte: CIImage, camera: CIImage, support: CIImage, pose: CGPoint,
                   cameraToMatte: CGAffineTransform, frame: Int, probe: ((String, CIImage) -> Void)?) -> CIImage {
        guard let heldBackground = referenceForHold(pose: pose, cameraToMatte: cameraToMatte, frame: frame),
              let region=HeldPieces.connected(camera,heldBackground,support,matte) else { return matte }
        probe?("held-support",support.cropped(to:matte.extent))
        probe?("held-background",heldBackground.cropped(to:matte.extent))
        return Self.held?.apply(extent:matte.extent,arguments:[matte,camera,heldBackground,region]) ?? matte
    }

    private static let seed = CIColorKernel(source: """
    kernel vec4 seed(__sample p, __sample m, float outside) {
        float a = mix(smoothstep(0.82,0.98,m.r), 1.0-smoothstep(0.02,0.18,m.r),outside);
        return vec4(p.rgb*a,a);
    }
    """)
    // An exposed window mullion can continue into the uncertain matte against
    // the temple. Trace only thin dark lines with a bright surface on both sides.
    private static let ridge = CIKernel(source: """
    float light(sampler cam, vec2 d) {
        return sqrt(max(0.0,dot(sample(cam,samplerTransform(cam,d)).rgb,vec3(0.2126,0.7152,0.0722))));
    }
    float flanks(sampler cam, vec2 d, vec2 v) {
        return min(light(cam,d+v),light(cam,d-v));
    }
    kernel vec4 ridge(sampler cam, __sample matte) {
        vec2 d = destCoord();
        float l = light(cam,d);
        float peak = max(max(flanks(cam,d,vec2(6.0,0.0)),flanks(cam,d,vec2(0.0,6.0))),
                         max(flanks(cam,d,vec2(4.24,4.24)),flanks(cam,d,vec2(4.24,-4.24))));
        return vec4(max(0.0,peak-l),matte.r,0.0,1.0);
    }
    """)
    private static let trace = CIKernel(source: """
    vec2 ridgeAt(sampler lines, vec2 d) { return sample(lines,samplerTransform(lines,d)).rg; }
    float follow(sampler lines, vec2 start, vec2 direction, float strength) {
        vec2 p = start;
        vec2 side = vec2(-direction.y,direction.x)*1.6;
        float previousMask = 1.0;
        for (int i=0; i<9; i++) {
            p += direction*4.0;
            vec2 center = ridgeAt(lines,p);
            vec2 left = ridgeAt(lines,p-side);
            vec2 right = ridgeAt(lines,p+side);
            if (left.r >= center.r && left.r >= right.r) { center=left; p-=side; }
            else if (right.r > center.r) { center=right; p+=side; }
            strength=min(strength,center.r);
            if (strength<0.21 || center.g>=0.80) { return 0.0; }
            if (i>=3 && max(previousMask,center.g)<0.08) { return strength; }
            previousMask=center.g;
        }
        return 0.0;
    }
    kernel vec4 trace(sampler lines) {
        vec2 d=destCoord();
        vec2 here=ridgeAt(lines,d);
        float v=0.0;
        if (here.g>0.01 && here.g<0.80 && here.r>0.21) {
            for (int k=0; k<8; k++) {
                float angle=float(k)*0.78539816;
                v=max(v,follow(lines,d,vec2(cos(angle),sin(angle)),here.r));
            }
        }
        return vec4(vec3(smoothstep(0.21,0.27,v)*(1.0-smoothstep(0.7,0.8,here.g))),1.0);
    }
    """)
    // Shared by the reference and sparse Metal compositors. A linear mixture
    // cannot be brighter than both of its endpoints. A photographed backlit
    // rim can be, even on the opaque side of Vision's silhouette.
    static let backlitRim = """
    vec3 replaceRimLight(vec3 composite, vec3 camera, vec3 room, float a,
                         vec3 own, vec3 old, float support) {
        vec3 w = vec3(0.2126, 0.7152, 0.0722);
        old = max(old, vec3(0.0));
        own = max(own, vec3(0.0));
        float wall = dot(old, w), subject = dot(own, w);
        float peak = smoothstep(0.0, 0.025, sqrt(max(0.0, dot(camera, w))) - sqrt(wall));
        float backlit = smoothstep(0.02, 0.08, sqrt(wall) - sqrt(subject))
                      * smoothstep(0.28, 0.48, wall);
        // Retain as much of the old light as the new surrounding colour can
        // supply in every channel. Ignore channels without a resolved contrast.
        vec3 loss = clamp((old - max(room, own)) / max(old - own, vec3(0.001)), 0.0, 1.0);
        loss *= smoothstep(vec3(0.02), vec3(0.08), sqrt(old) - sqrt(own));
        float amount = peak * backlit * max(loss.r, max(loss.g, loss.b))
                     * smoothstep(0.008, 0.065, support) * smoothstep(0.08, 0.5, a);
        vec3 base = mix(room, own, a);
        float excess = max(dot(composite - base, w), 0.0);
        vec3 removed = min(max(composite - base, vec3(0.0)), old * (excess / max(wall, 0.001)));
        return composite - amount * removed;
    }
    """

    // An edge estimate can still contain light from the old wall. Measure only
    // the component beyond both nearby interior samples along the wall colour
    // direction. Keep alpha, strand geometry and orthogonal colour detail.
    static let residualRim = """
    vec3 removeWallSpill(vec3 c, vec3 camera, vec3 room, float coverage,
                         vec3 own1, vec3 own2, vec3 wall, float support) {
        vec3 axis = wall - (own1 + own2) * 0.5;
        float energy = dot(axis, axis);
        vec3 interior = dot(own1 - own2, axis) > 0.0 ? own1 : own2;
        vec3 base = mix(room, interior, coverage);
        float visible = max(dot(c - base, axis), 0.0);
        float captured = max(dot(camera - interior, axis), 0.0);
        float loss = clamp(dot(wall - room, axis) / max(energy, 0.0001), 0.0, 1.0);
        float amount = min(visible, coverage * captured) / max(energy, 0.0001);
        return c - axis * (amount * loss * support * smoothstep(0.002, 0.026, energy));
    }
    """

    // The camera can record a bright ridge even when Vision's foreground is
    // opaque. Estimate local radiance on both sides of the matte normal.
    // Preserve coverage, foreground hue, and any highlight the room supports.
    static func photographicRim(samplerType: String) -> String {
        """
        // Average along the contour. One woven thread or noisy pixel must not
        // switch the rim correction on for its neighbour and off for itself.
        vec3 alongEdge(\(samplerType) photo, vec2 at, vec2 t) {
            return (2.0 * rgbAt(photo, at) + rgbAt(photo, at + t) + rgbAt(photo, at - t)
                  + rgbAt(photo, at + 2.0 * t) + rgbAt(photo, at - 2.0 * t)) / 6.0;
        }
        vec4 photographicRim(vec4 subject, vec3 room, vec3 camera, \(samplerType) photo,
                             \(samplerType) alpha, vec2 pos, vec2 size, float support, float traced) {
            if (subject.a <= 0.0 || support < 0.006 || traced >= 0.15) { return subject; }
            float pxScale = clamp(size.x / 1280.0, 1.0, 1.5);
            // Outside the sensor there is no evidence of wall or foreground.
            vec2 margin = min(pos, size - pos) - vec2(0.5);
            if (min(margin.x, margin.y) < 5.0 * pxScale) { return subject; }
            vec2 dx = vec2(5.0 * pxScale, 0.0), dy = vec2(0.0, 5.0 * pxScale);
            vec2 grad = vec2(rgbAt(alpha, pos + dx).r - rgbAt(alpha, pos - dx).r,
                             rgbAt(alpha, pos + dy).r - rgbAt(alpha, pos - dy).r);
            float strength = length(grad);
            if (strength < 0.08) { return subject; }
            vec2 n = grad / strength;
            vec2 marginLeft = margin - 10.0 * pxScale * abs(n);
            if (min(marginLeft.x, marginLeft.y) < 0.0) { return subject; }
            float outNear = rgbAt(alpha, pos - 3.5 * pxScale * n).r;
            float outMid = rgbAt(alpha, pos - 6.0 * pxScale * n).r;
            float edgeFade = 1.0 - smoothstep(0.05, 0.90, 0.5 * outNear + 0.5 * outMid);
            float confidence = smoothstep(0.08, 0.25, strength)
                * smoothstep(0.75, 0.97, rgbAt(alpha, pos + 7.0 * pxScale * n).r)
                * (1.0 - smoothstep(0.03, 0.28, rgbAt(alpha, pos - 8.0 * pxScale * n).r))
                * edgeFade;
            if (confidence <= 0.0) { return subject; }

            vec3 w = vec3(0.2126, 0.7152, 0.0722);
            vec2 along = 1.5 * pxScale * vec2(n.y, -n.x);
            vec3 f1Rgb = alongEdge(photo, pos + 5.0 * pxScale * n, along),
                 f2Rgb = alongEdge(photo, pos + 7.0 * pxScale * n, along),
                 f3Rgb = alongEdge(photo, pos + 10.0 * pxScale * n, along);
            vec3 b1Rgb = alongEdge(photo, pos - 5.0 * pxScale * n, along),
                 b2Rgb = alongEdge(photo, pos - 7.0 * pxScale * n, along),
                 b3Rgb = alongEdge(photo, pos - 10.0 * pxScale * n, along);
            float f1 = dot(f1Rgb, w), f2 = dot(f2Rgb, w), f3 = dot(f3Rgb, w);
            float b1 = dot(b1Rgb, w), b2 = dot(b2Rgb, w), b3 = dot(b3Rgb, w);
            // The median rejects a single crossing hair or noisy endpoint.
            float own = max(min(f1, f2), min(max(f1, f2), f3));
            float wall = max(min(b1, b2), min(max(b1, b2), b3));
            float raw = dot(camera, w), next = dot(room, w);
            // A crisp bright collar or flat edge feature stays constant just inside the edge
            // before dropping abruptly to a darker garment; a backlit rim falls off smoothly.
            // Check the whole run: the two sides of a narrow peak are equally bright too.
            float fNear = dot(rgbAt(photo, pos + 2.0 * pxScale * n), w);
            float uneven = 0.0;
            for (int i = 1; i <= 4; i++) {
                uneven = max(uneven, abs(raw - dot(rgbAt(photo, pos + float(i) * pxScale * n), w)));
            }
            float flatCollar = (1.0 - smoothstep(0.008, 0.025, uneven))
                * smoothstep(0.06, 0.18, fNear - own);
            confidence *= (1.0 - flatCollar);
            if (confidence <= 0.0) { return subject; }

            // The immediate interior can still contain the tail of a bright
            // ridge. Extend the estimate only while that tail keeps falling
            // inside the subject with consistent material chromaticity.
            // A flat, rising, or different-material profile keeps its own light.
            float peakEvidence = max(raw - max(own, wall), 0.0);
            float rimExcess = max(raw - own, 0.0);
            vec2 deep = pos + 22.0 * pxScale * n;
            vec2 deepMargin = min(deep, size - deep);
            float deepTail = 0.0;
            if (rimExcess > 0.0 && (f1 > f3 || raw > f3) && min(deepMargin.x, deepMargin.y) >= 0.5) {
                float f4 = dot(alongEdge(photo, pos + 15.0 * pxScale * n, along), w);
                vec3 f5Rgb = alongEdge(photo, deep, along);
                float f5 = dot(f5Rgb, w);
                vec3 cRim = (camera + vec3(0.025)) / (raw + 0.025);
                vec3 cNear = (f1Rgb + vec3(0.025)) / (f1 + 0.025);
                vec3 cDeep = (f5Rgb + vec3(0.025)) / (f5 + 0.025);
                vec3 dRimDeep = cRim - cDeep;
                vec3 dNearDeep = cNear - cDeep;
                float chromaDist2 = max(dot(dRimDeep, dRimDeep), dot(dNearDeep, dNearDeep));
                float deepChroma = 1.0 - smoothstep(0.06, 0.14, chromaDist2);
                float deepFall = smoothstep(0.004, 0.025, f3 - f4)
                    * max(smoothstep(0.004, 0.025, f1 - f3),
                          smoothstep(0.010, 0.040, raw - f3) * smoothstep(0.002, 0.015, f2 - f3));
                float midFall = smoothstep(0.004, 0.025, f1 - f2)
                    * smoothstep(0.004, 0.025, f2 - f3)
                    * (1.0 - smoothstep(0.003, 0.012, max(f4, f5) - f3));
                float monoFall = max(deepFall, midFall);
                float tailEvidence = max(smoothstep(0.0, 0.025, peakEvidence),
                                         smoothstep(0.015, 0.055, rimExcess));
                deepTail = tailEvidence
                    * monoFall
                    * smoothstep(0.97, 0.995, rgbAt(alpha, deep).r)
                    * deepChroma;
                float core = mix(max(f4, f5), f5, smoothstep(0.004, 0.025, f4 - f5));
                own = mix(own, min(own, core), deepTail);
            }
            // Preserve recorded texture along the contour. Only neighbours
            // of comparable coverage can say how bright this detail is.
            if (raw > own && subject.a > 0.1) {
                vec2 tangent = 3.0 * pxScale * vec2(n.y, -n.x);
                float a = rgbAt(alpha, pos).r;
                float delta = max(abs(rgbAt(alpha, pos + tangent).r - a), abs(rgbAt(alpha, pos - tangent).r - a));
                float side = dot((rgbAt(photo, pos + tangent) + rgbAt(photo, pos - tangent)) * 0.5, w);
                float detail = max(raw - side, 0.0) * (1.0 - smoothstep(0.06, 0.25, delta)) * subject.a;
                own += detail * clamp(max(own, next) / max(raw, 0.00001), 0.0, 1.0);
            }
            float change = sqrt(max(wall, 0.0)) - sqrt(max(next, 0.0));
            float peak = max(raw - max(wall, own), 0.0) * smoothstep(0.005, 0.075, abs(change));
            float mixed = max(raw - own, 0.0) * smoothstep(0.005, 0.075, change)
                * smoothstep(0.01, 0.08, sqrt(max(wall, 0.0)) - sqrt(max(own, 0.0)));
            float shadedRoomRim = max(raw - own, 0.0)
                * deepTail
                * smoothstep(0.01, 0.08, sqrt(max(own, 0.0)) - sqrt(max(next, 0.0)));
            float foreground = dot(subject.rgb, w);
            float outputY = foreground + (1.0 - subject.a) * next;
            float excess = max(outputY - max(own, next), 0.0);
            float removed = min(excess, max(max(peak, mixed), shadedRoomRim)) * confidence;
            // Dimming alone leaves the pale hue of the old wall, a grey line on skin.
            // The more light is removed, the more the rim takes the colour just inside.
            float lost = clamp(removed / max(foreground, 0.00001), 0.0, 1.0);
            vec3 kept = subject.rgb * (1.0 - lost);
            vec3 ownRgb = max(min(f1Rgb, f2Rgb), min(max(f1Rgb, f2Rgb), f3Rgb));
            vec3 tinted = ownRgb * (dot(kept, w) / max(dot(ownRgb, w), 0.0001));
            return vec4(mix(kept, tinted, 0.7 * smoothstep(0.0, 0.35, lost)), subject.a);
        }
        """
    }

    private static let extractSubject = CIKernel(source: """
    vec3 rgbAt(sampler img, vec2 at) {
        return sample(img,samplerTransform(img,at)).rgb;
    }
    float high(vec3 x) { return max(x.r,max(x.g,x.b)); }
    \(backlitRim)
    \(residualRim)
    \(photographicRim(samplerType: "sampler"))
    float coloredBackdropShadow(vec3 p, vec3 bg, float a, float solidInterior) {
        vec3 w = vec3(0.2126, 0.7152, 0.0722);
        float bgLum = dot(bg, w);
        float bgSat = (max(bg.r, max(bg.g, bg.b)) - min(bg.r, min(bg.g, bg.b))) / max(bgLum, 0.08);
        float isColBg = smoothstep(0.18, 0.38, bgSat);
        if (isColBg <= 0.001) { return 0.0; }
        float bgMean = (bg.r + bg.g + bg.b) / 3.0;
        float pMean = (p.r + p.g + p.b) / 3.0;
        vec3 bgChr = bg - vec3(bgMean);
        vec3 pChr = p - vec3(pMean);
        float bgChr2 = dot(bgChr, bgChr);
        float sLum = pMean / max(bgMean, 0.02);
        float chrRatio = dot(pChr, bgChr) / max(sLum * bgChr2, 0.00001);
        float sVec = dot(p, bg) / max(dot(bg, bg), 0.00001);
        vec3 dpBg = (p + vec3(0.025)) / (dot(p, w) + 0.025) - (bg + vec3(0.025)) / (bgLum + 0.025);
        float dp2Bg = dot(dpBg, dpBg);
        return isColBg
            * smoothstep(0.90, 0.99, chrRatio)
            * (1.0 - smoothstep(0.05, 0.14, dp2Bg))
            * smoothstep(0.42, 0.56, sVec)
            * (1.0 - smoothstep(1.04, 1.18, sVec))
            * (1.0 - solidInterior)
            * (1.0 - smoothstep(0.90, 0.96, a));
    }
    vec4 widenSeed(sampler img, vec2 pos, vec2 stepPx, vec4 base, vec3 targetRgb) {
        vec3 accRgb = vec3(0.0);
        float accW = 0.0;
        float accA = base.a;
        if (base.a > 0.005) {
            vec3 bRgb = base.rgb / base.a;
            vec3 db = bRgb - targetRgb;
            float bPurity = smoothstep(0.20, 0.65, base.a);
            float bw = base.a * mix(0.001, exp(-dot(db, db) / 0.0030) + 0.001, bPurity);
            accRgb += bRgb * bw;
            accW += bw;
        }
        for (int ring = 0; ring < 4; ring++) {
            float r = (ring == 0) ? 6.0 : ((ring == 1) ? 14.0 : ((ring == 2) ? 26.0 : 40.0));
            float distW = 1.0 / (1.0 + 0.06 * r);
            vec2 d = stepPx * r;
            float ringA = 0.0;
            for (int k = 0; k < 8; k++) {
                float angle = float(k) * 0.78539816;
                vec2 off = vec2(cos(angle) * d.x, sin(angle) * d.y);
                vec4 s = sample(img, samplerTransform(img, pos + off));
                if (s.a > 0.005) {
                    vec3 c = s.rgb / s.a;
                    vec3 df = c - targetRgb;
                    float purity = smoothstep(0.20, 0.65, s.a);
                    float colorW = mix(0.001, exp(-dot(df, df) / 0.0030) + 0.001, purity);
                    float w = distW * (s.a * 0.125) * colorW;
                    accRgb += c * w;
                    accW += w;
                    ringA += s.a;
                }
            }
            accA += distW * (ringA * 0.125);
        }
        if (accW <= 0.000000001) { return base; }
        float outA = clamp(accA, 0.0, 1.0);
        return vec4((accRgb / accW) * outA, outA);
    }
    kernel vec4 boundary(__sample room, sampler photo, sampler alpha, sampler innerTex, sampler outerTex, __sample history, __sample traced, vec2 size, vec2 seedStep) {
        vec2 pos=destCoord();
        vec4 native=sample(alpha,samplerCoord(alpha));
        vec4 p=sample(photo,samplerCoord(photo));
        vec4 inner=sample(innerTex,samplerCoord(innerTex));
        vec4 outer=sample(outerTex,samplerCoord(outerTex));
        float a = clamp(native.r,0.0,1.0);
        // Pixels well inside Vision's opaque mask (>=3 px from the silhouette) must never
        // be turned semi-transparent when backlit specular highlights resemble the bright window.
        float coreAlpha = min(min(rgbAt(alpha,pos+vec2(2.5,0.0)).r,rgbAt(alpha,pos-vec2(2.5,0.0)).r),
                              min(rgbAt(alpha,pos+vec2(0.0,2.5)).r,rgbAt(alpha,pos-vec2(0.0,2.5)).r));
        float solidInterior = smoothstep(0.85,0.97,a)*smoothstep(0.80,0.95,coreAlpha);
        vec3 rimNear = vec3(0.0), rimFar = vec3(0.0);
        float rimSupport = 0.0;
        // A clean photographic edge gives the original background and foreground
        // directly along its normal, including motion blur and lens defocus.
        if (a>0.01 && min(inner.a,outer.a)>0.006 && traced.r<0.15) {
            vec2 grad=vec2(rgbAt(alpha,pos+vec2(2,0)).r-rgbAt(alpha,pos-vec2(2,0)).r,
                           rgbAt(alpha,pos+vec2(0,2)).r-rgbAt(alpha,pos-vec2(0,2)).r);
            float strength=length(grad);
            if (strength>0.08) {
                vec2 n=grad/strength;
                vec3 f1=rgbAt(photo,pos+4.0*n),f2=rgbAt(photo,pos+7.0*n),f3=rgbAt(photo,pos+11.0*n);
                vec3 b1=rgbAt(photo,pos-4.0*n),b2=rgbAt(photo,pos-7.0*n),b3=rgbAt(photo,pos-11.0*n);
                rimNear = f1;
                rimFar = f2;
                rimSupport = smoothstep(0.08, 0.4, strength)
                    * smoothstep(0.80, 0.98, rgbAt(alpha,pos+4.0*n).r)
                    * (1.0-smoothstep(0.02, 0.18, rgbAt(alpha,pos-4.0*n).r));
                vec3 realBackground=(b1+b2+b3)/3.0, direction=(f1+f2+f3)/3.0-realBackground;
                float energy=dot(direction,direction);
                float cover=clamp(dot(p.rgb-realBackground,direction)/max(energy,0.0001),0.0,1.0);
                vec3 wFast = vec3(0.2126,0.7152,0.0722);
                vec3 dpFast = (p.rgb + vec3(0.025)) / (dot(p.rgb,wFast) + 0.025) - (realBackground + vec3(0.025)) / (dot(realBackground,wFast) + 0.025);
                float backlitSkin = smoothstep(0.92,0.99,a)
                    * smoothstep(0.65,0.90,coreAlpha)
                    * smoothstep(0.45,0.80,dot(realBackground,wFast))
                    * smoothstep(0.018,0.09,dot(dpFast,dpFast));
                cover = max(cover, max(solidInterior, backlitSkin) * a);
                vec3 frange=sqrt(max(f1,max(f2,f3)))-sqrt(min(f1,min(f2,f3)));
                vec3 brange=sqrt(max(b1,max(b2,b3)))-sqrt(min(b1,min(b2,b3)));
                float stable=1.0-smoothstep(0.07,0.13,max(high(frange),high(brange)));
                float reliable=stable*smoothstep(0.018,0.032,energy)
                    *(1.0-smoothstep(0.015,0.036,high(abs(p.rgb-realBackground-cover*direction))))
                    *smoothstep(0.80,0.96,rgbAt(alpha,pos+7.0*n).r)
                    *(1.0-smoothstep(0.02,0.12,rgbAt(alpha,pos-7.0*n).r));
                if (reliable>0.80) {
                    vec3 fastOwn = (f1+f2+f3)/3.0;
                    vec3 fastPremul = clamp(p.rgb-(1.0-cover)*realBackground,vec3(0.0),vec3(cover));
                    float fastBacklit = smoothstep(0.02, 0.12, dot(realBackground - fastOwn, wFast))
                        * smoothstep(0.08, 0.25, inner.a)
                        * smoothstep(-0.02, 0.02, dot(p.rgb - fastOwn, wFast));
                    fastPremul = mix(fastPremul, max(fastPremul, min(min(p.rgb, fastOwn), vec3(1.0)) * cover), fastBacklit);
                    vec4 subject = vec4(fastPremul, cover);
                    return photographicRim(subject, room.rgb, p.rgb, photo, alpha, pos, size, min(inner.a, outer.a), traced.r);
                }
            }
        }
        float tightMin = min(inner.a, outer.a);
        float wideZone = (1.0 - smoothstep(0.015, 0.065, tightMin)) * (1.0 - solidInterior) * smoothstep(0.02, 0.10, a);
        vec4 wideOuter = (a > 0.01 && a < 0.985 && tightMin < 0.065) ? widenSeed(outerTex, pos, seedStep, outer, p.rgb) : outer;
        vec4 effOuter = mix(outer, wideOuter, max(1.0 - smoothstep(0.015, 0.065, outer.a), wideZone) * (1.0 - solidInterior));
        vec3 old = effOuter.rgb/max(effOuter.a,0.001), own = inner.rgb/max(inner.a,0.001);
        vec3 w = vec3(0.2126,0.7152,0.0722);
        vec3 dp = (p.rgb + vec3(0.025)) / (dot(p.rgb,w) + 0.025) - (old + vec3(0.025)) / (dot(old,w) + 0.025);
        float chroma = smoothstep(0.012,0.10,dot(dp,dp));
        vec3 axis = own-old;
        float contrast = dot(axis,axis);
        float projection = dot(p.rgb-old,axis)/max(contrast,0.0001);
        float fit = clamp(projection,0.0,1.0);
        vec3 residual = p.rgb-mix(old,own,fit);
        float resSq = dot(residual,residual);
        float confidence = smoothstep(0.002,0.026,contrast) * (1.0-smoothstep(0.002,0.025,resSq));
        // Hair can be darker than the local inner average. On the foreground
        // side of the colour line, let the native coverage protect that strand
        // even when erosion has pulled the compositing matte past it.
        float strand = smoothstep(0.88,1.08,projection)*smoothstep(0.007,0.035,contrast)
                     *smoothstep(0.45,0.87,native.r);
        float backlitWarmRim = smoothstep(0.92,0.99,a)*smoothstep(0.65,0.90,coreAlpha)*smoothstep(0.45,0.80,dot(old,w))*chroma;
        float backlitWarmEdge = smoothstep(0.30,0.78,a)*smoothstep(0.08,0.25,inner.a)*smoothstep(0.35,0.65,dot(old,w))*smoothstep(-0.02,0.03,dot(p.rgb-own,w))*smoothstep(0.30,0.70,chroma)*(1.0-strand);
        float protectOpaque = max(solidInterior, max(backlitWarmRim, backlitWarmEdge));
        vec3 normal = mix(room.rgb,p.rgb,a);
        float inferred = max(max(strand*native.r, protectOpaque*a), mix(a,fit,confidence));
        // A camera pixel can only mix the old wall with an RGB colour in [0,1].
        // This lower bound also works on thin fingers with no opaque inner sample.
        // Suppress it on achromatic dark window frames flanking a blown-out window
        // so mullions outside the head never get pinned onto the rim as opaque slivers.
        vec3 lo = (old-p.rgb-0.012)/max(old,vec3(0.06));
        vec3 hi = (p.rgb-old-0.012)/max(1.0-old,vec3(0.06));
        vec3 bounds = max(lo,hi);
        float darkMullion = smoothstep(0.45,0.75,dot(old,w))
            * (1.0-smoothstep(0.05,0.15,dot(p.rgb,w)))
            * smoothstep(0.06,0.16,dot(own,w)-dot(p.rgb,w))
            * (1.0-chroma)
            * (1.0-smoothstep(0.45,0.70,a));
        float minimum = clamp(max(max(bounds.r,bounds.g),bounds.b),0.0,1.0)
            * (1.0-max(darkMullion,traced.r));
        float exterior = smoothstep(0.008,0.045,outer.a)*smoothstep(0.02,0.12,inner.a)*smoothstep(0.14,0.38,native.r);
        inferred = max(inferred,minimum*exterior);
        // In wide fast-motion semi-alpha zones where tight seeds decay to zero,
        // use wide-reach backdrop samples to cap inflated coverage without ghost
        // foreground stencils or over-subtracting solid high-chroma fingertips.
        // Verified pixel-exact temporal history takes priority over spatial widening.
        float hasHist = smoothstep(0.51, 0.72, history.a);
        float wideTrust = wideZone * smoothstep(0.008,0.040,effOuter.a) * (1.0 - hasHist);
        float dp2 = dot(dp, dp);
        float wideShad = coloredBackdropShadow(p.rgb, old, a, solidInterior);
        float sVecOld = dot(p.rgb, old) / max(dot(old, old), 0.00001);
        float farFromOwn = mix(1.0, smoothstep(0.004, 0.016, dot(p.rgb - own, p.rgb - own)), smoothstep(0.02, 0.10, inner.a));
        float neutralShad = (1.0 - smoothstep(0.001, 0.006, dp2))
            * smoothstep(0.45, 0.60, sVecOld)
            * (1.0 - smoothstep(1.04, 1.18, sVecOld))
            * farFromOwn
            * (1.0 - solidInterior)
            * (1.0 - smoothstep(0.90, 0.97, a));
        float effShad = max(wideShad, neutralShad);
        float effMin = minimum * (1.0 - effShad);
        float strictConf = smoothstep(0.004,0.028,contrast)
            * (1.0-smoothstep(0.001,0.015,resSq))
            * smoothstep(0.02,0.10,inner.a);
        float solidChroma = smoothstep(0.05,0.18,dp2);
        float ownMatch = (1.0 - smoothstep(0.002, 0.007, dot(p.rgb - own, p.rgb - own)))
            * smoothstep(0.02, 0.08, inner.a)
            * smoothstep(0.55, 0.85, a);
        float chromaBoost = 0.65 * smoothstep(0.03,0.14,effMin) * smoothstep(0.004,0.020,dp2);
        float softMin = min(a, max(clamp(effMin * (1.0 + chromaBoost), 0.0, 1.0),
                                   max(solidChroma, ownMatch) * a * (1.0 - effShad)));
        float wideCov = min(a, max(softMin, mix(softMin, fit, strictConf * (1.0 - effShad))));
        float colShadEdge = wideShad * smoothstep(0.008, 0.040, effOuter.a) * (1.0 - hasHist);
        float wideOverest = max(wideTrust * smoothstep(0.06, 0.18, a - wideCov), colShadEdge);
        float wideUnmix = wideZone * smoothstep(0.008, 0.040, effOuter.a)
            * (1.0 - max(solidChroma, ownMatch))
            * (1.0 - solidInterior)
            * (1.0 - smoothstep(0.86, 0.96, a));
        inferred = mix(inferred, max(wideCov * (1.0 - colShadEdge), protectOpaque*a), wideOverest);
        vec3 premul = clamp(p.rgb-old*(1.0-inferred),vec3(0.0),vec3(inferred));
        float backlitFloor = smoothstep(0.02, 0.12, dot(old - own, w))
            * smoothstep(0.08, 0.25, inner.a)
            * smoothstep(-0.02, 0.02, dot(p.rgb - own, w))
            * (1.0 - strand);
        premul = mix(premul, max(premul, min(min(p.rgb, own), vec3(1.0)) * inferred), backlitFloor);
        vec3 replaced = room.rgb*(1.0-inferred)+premul;
        // The native mask can label a strip of the old wall as fully opaque.
        // Both neighbours are still present there. Protect interiors by spatial
        // support, and keep the zero-alpha veto for an excluded bystander.
        float band = smoothstep(0.005,0.10,native.r)*smoothstep(0.008,0.065,min(inner.a,outer.a));
        band *= 1.0-smoothstep(0.80,0.98,native.r)*smoothstep(0.55,0.92,fit);
        band *= (1.0-solidInterior);
        band = max(band,exterior*smoothstep(0.05,0.30,minimum-a));
        band = max(band,max(wideOverest,wideUnmix));
        // The old wall can have a dark stripe next to a pale stripe. A change
        // in brightness alone is weak foreground evidence in a low-confidence matte.
        float support = max(smoothstep(0.15,0.70,a),chroma);
        float wideAct = max(wideOverest,wideUnmix);
        float weight = mix(1.0,support,smoothstep(0.008,0.055,max(outer.a,wideAct)));
        float coverage = weight * mix(a,inferred,band);
        vec3 c = mix(room.rgb,mix(normal,replaced,band),weight);
        // Replacing a brighter wall by a darker one cannot make a mixed
        // edge brighter. The raw pixel bounds its luminance in that case.
        float roomChange = dot(old-room.rgb,w);
        // A dark line in the old wall also satisfies this bound. Require
        // foreground colour or enough native coverage before applying it.
        float trust = smoothstep(0.035,0.12,roomChange) * max(chroma,smoothstep(0.12,0.45,a)) * smoothstep(0.012,0.055,max(outer.a,wideAct));
        // The camera can bound a mixed hair pixel only where the presenter mask has coverage.
        trust *= smoothstep(0.0,0.10,a);
        vec3 bound = p.rgb + max(room.rgb-old,vec3(0.0))*(1.0-minimum);
        c = mix(c,min(c,bound),trust);
        // A camera pixel C already includes motion blur against its photographed
        // background B. On a verified observation replace just that contribution.
        if (history.a > 0.51 && a > 0.0 && a < 0.995) {
            vec3 b = history.rgb/history.a;
            vec3 hBound = max((b-p.rgb-0.008)/max(b,vec3(0.05)),(p.rgb-b-0.008)/max(1.0-b,vec3(0.05)));
            float lower = clamp(max(max(hBound.r,hBound.g),hBound.b),0.0,1.0);
            vec3 pSmooth = (p.rgb*2.0
                + rgbAt(photo,pos+vec2(1.5,0.0)) + rgbAt(photo,pos-vec2(1.5,0.0))
                + rgbAt(photo,pos+vec2(0.0,1.5)) + rgbAt(photo,pos-vec2(0.0,1.5)))/6.0;
            vec3 camCode = mix(12.92*pSmooth,1.055*pow(max(pSmooth,vec3(0.0)),vec3(0.416667))-0.055,step(vec3(0.0031308),pSmooth));
            vec3 oldCode = mix(12.92*b,1.055*pow(max(b,vec3(0.0)),vec3(0.416667))-0.055,step(vec3(0.0031308),b));
            vec3 delta = 255.0*abs(camCode-oldCode);
            float error = max(max(delta.r,delta.g),delta.b);
            float hWeight = smoothstep(0.51, 0.72, history.a);
            vec3 hAxis = own - b;
            float hContrast = dot(hAxis, hAxis);
            float hFit = clamp(dot(p.rgb - b, hAxis) / max(hContrast, 0.0001), 0.0, 1.0);
            vec3 hRes = p.rgb - mix(b, own, hFit);
            float hConf = smoothstep(0.004, 0.028, hContrast)
                * (1.0 - smoothstep(0.001, 0.015, dot(hRes, hRes)))
                * smoothstep(0.02, 0.10, inner.a);
            float hShad = coloredBackdropShadow(pSmooth, b, a, solidInterior);
            vec3 dpH = (p.rgb + vec3(0.025)) / (dot(p.rgb, w) + 0.025) - (b + vec3(0.025)) / (dot(b, w) + 0.025);
            float dpH2 = dot(dpH, dpH);
            float sVecH = dot(pSmooth, b) / max(dot(b, b), 0.00001);
            float hNeutralShad = (1.0 - smoothstep(0.001, 0.006, dpH2))
                * smoothstep(0.45, 0.60, sVecH)
                * (1.0 - smoothstep(1.04, 1.18, sVecH))
                * farFromOwn
                * (1.0 - solidInterior)
                * (1.0 - smoothstep(0.90, 0.97, a));
            float hEffShad = max(hShad, hNeutralShad);
            float effLower = lower * (1.0 - hEffShad);
            float hSolidChroma = smoothstep(0.05, 0.18, dpH2);
            float hChromaBoost = 0.65 * smoothstep(0.03, 0.14, effLower) * smoothstep(0.004, 0.020, dpH2);
            float hSoftMin = min(a, max(clamp(effLower * (1.0 + hChromaBoost), 0.0, 1.0),
                                        hSolidChroma * a * (1.0 - hEffShad)));
            float hCov = min(a, max(hSoftMin, mix(hSoftMin, hFit, hConf * (1.0 - hEffShad))));
            float hBacklitFloor = smoothstep(0.02, 0.12, dot(b - own, w))
                * smoothstep(0.08, 0.25, inner.a)
                * smoothstep(-0.02, 0.02, dot(p.rgb - own, w))
                * (1.0 - strand);
            vec3 hPremul = clamp(p.rgb - b * (1.0 - hCov), vec3(0.0), vec3(hCov));
            hPremul = mix(hPremul, max(hPremul, min(min(p.rgb, own), vec3(1.0)) * hCov), hBacklitFloor);
            vec3 hTarget = room.rgb * (1.0 - hCov) + hPremul;
            float occCov = max(lower, a);
            vec3 occFg = p.rgb - b * (1.0 - occCov);
            occFg = mix(occFg, max(occFg, min(min(p.rgb, own), vec3(1.0)) * occCov), hBacklitFloor);
            vec3 occTarget = room.rgb * (1.0 - occCov) + occFg;
            float empty = max((1.0-smoothstep(6.0,14.0,error))*(1.0-solidInterior)*(1.0-smoothstep(0.92,0.97,a)),
                              hEffShad);
            float bLum = dot(b, w);
            float bSat = (max(b.r, max(b.g, b.b)) - min(b.r, min(b.g, b.b))) / max(bLum, 0.08);
            float backlitWarmContour = smoothstep(0.45, 0.60, bLum)
                * (1.0 - smoothstep(0.18, 0.35, bSat))
                * smoothstep(0.015, 0.040, dpH2)
                * smoothstep(0.35, 0.55, a)
                * (1.0 - hConf * smoothstep(0.10, 0.25, a - hFit) * (1.0 - smoothstep(0.01, 0.06, dot(p.rgb - own, w))));
            float overest = smoothstep(0.08,0.20,a-hCov)*(1.0-solidInterior)*(1.0-backlitWarmContour);
            float occupied = smoothstep(32.0,64.0,error)*smoothstep(0.18,0.50,a)*smoothstep(0.02,0.12,inner.a);
            float hUnmix = max(overest, wideZone*smoothstep(6.0,16.0,error)*(1.0-max(hSolidChroma,ownMatch))*(1.0-solidInterior)*(1.0-smoothstep(0.86,0.96,a))) * (1.0 - smoothstep(0.02, 0.10, hCov - coverage));
            float mixed = hWeight*smoothstep(0.0,0.055,a)*(1.0-smoothstep(0.94,0.995,a));
            float occMix = mixed * occupied * (1.0 - overest);
            coverage = mix(coverage, max(lower, a), occMix);
            c = mix(c, occTarget, occMix);
            coverage = mix(coverage, hCov, mixed * hUnmix);
            c = mix(c, hTarget, mixed * hUnmix);
            coverage *= 1.0 - mixed * empty;
            c = mix(c, room.rgb, mixed * empty);
        }
        // A weak residual is already fading with the native matte. Erasing
        // it outright can put a one-frame step at the end of that fade.
        float visible = abs(sqrt(max(0.0,dot(c,w)))-sqrt(max(0.0,dot(room.rgb,w))));
        // A line inferred from its neighbours still carries native foreground uncertainty.
        float remove = traced.r*(1.0-a*a)*smoothstep(0.10,0.19,visible);
        // In the outer, low-coverage band the same verified window line remains
        // background even when the replacement wall happens to have a similar tone.
        remove += (1.0-remove)*0.45*traced.r*(1.0-smoothstep(0.12,0.35,a));
        c = replaceRimLight(c, p.rgb, room.rgb, a, own, old, min(inner.a, outer.a));
        c = removeWallSpill(c, p.rgb, room.rgb, coverage, rimNear, rimFar, old, rimSupport);
        // A boundary is filtered as premultiplied foreground. The projected plate
        // stays at display resolution, including behind partially covered pixels.
        vec4 subject = vec4(max(c - room.rgb*(1.0-coverage),vec3(0.0)),coverage)*(1.0-remove);
        return photographicRim(subject, room.rgb, p.rgb, photo, alpha, pos, size, min(inner.a, outer.a), traced.r);
    }
    """)

    private final class FallbackBox: NSObject {
        private let build: () -> CIImage?
        private var cached: CIImage?
        private var built = false
        private let lock = NSLock()
        init(_ build: @escaping () -> CIImage?) { self.build = build }
        func image() -> CIImage? {
            lock.lock()
            defer { lock.unlock() }
            if !built {
                cached = build()
                built = true
            }
            return cached
        }
    }

    private final class LazyReferenceComposite: CIImageProcessorKernel {
        override class var outputFormat: CIFormat { .RGBAf }
        override class var outputIsOpaque: Bool { false }
        override class var synchronizeInputs: Bool { false }

        override class func process(
            with inputs: [CIImageProcessorInput]?,
            arguments: [String: Any]?,
            output: CIImageProcessorOutput
        ) throws {
            guard let box = arguments?["box"] as? FallbackBox,
                  let image = box.image() else { return }
            let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: output.region.minY + output.region.maxY)
            if let texture = output.metalTexture,
               texture.usage.contains(.shaderWrite),
               let cb = output.metalCommandBuffer {
                let ctx = CIContext(mtlCommandQueue: cb.commandQueue,
                                    options: [.workingColorSpace: linearSpace, .cacheIntermediates: false])
                ctx.render(image.transformed(by: flip), to: texture, commandBuffer: cb, bounds: output.region, colorSpace: linearSpace)
            } else {
                let ctx = CIContext(options: [.workingColorSpace: linearSpace, .cacheIntermediates: false])
                ctx.render(image.transformed(by: flip), toBitmap: output.baseAddress, rowBytes: output.bytesPerRow,
                           bounds: output.region, format: .RGBAf, colorSpace: linearSpace)
            }
        }
    }

    private let fallbackCountLock = NSLock()
    private var _builtFallbackGraphCount = 0
    var builtFallbackGraphCount: Int {
        fallbackCountLock.lock()
        defer { fallbackCountLock.unlock() }
        return _builtFallbackGraphCount
    }
    private func recordFallbackBuild() {
        fallbackCountLock.lock()
        _builtFallbackGraphCount += 1
        fallbackCountLock.unlock()
    }

    private static func buildReferenceComposite(
        room: CIImage,
        person: CIImage,
        native: CIImage,
        foreground: CIImage,
        past: CIImage,
        ext: CGRect,
        cameraToMatte: CGAffineTransform,
        placement: CGAffineTransform
    ) -> (image: CIImage, seeds: (CIImage, CIImage))? {
        let down = CGAffineTransform(scaleX:0.5*cameraToMatte.a,y:0.5*cameraToMatte.d)
        let up = down.inverted()
        let area = ext.applying(down)
        let nativeDown = native.transformed(by:down).clampedToExtent()
        let personDown = person.transformed(by:down)
        func neighbourhood(_ outside: CGFloat) -> CIImage? {
            // The matte often extends a few pixels into the old wall. Take both
            // colour samples beyond that uncertainty before solving coverage.
            // Seeds estimate the two sides of the stabilized coverage field. Its
            // pixel grid is independent of both the sensor format and digital framing.
            let support = nativeDown.applyingFilter(
                outside > 0 ? "CIMorphologyMaximum" : "CIMorphologyMinimum", parameters:["inputRadius":2])
            guard let pixels = Self.seed?.apply(extent:area,arguments:[personDown,support,outside]) else { return nil }
            return pixels.clampedToExtent().applyingGaussianBlur(sigma:4.5).transformed(by:up).cropped(to:ext)
        }
        guard let inside = neighbourhood(0), let outside = neighbourhood(1),
              let lines = Self.ridge?.apply(extent:ext,roiCallback:{ _, r in r.insetBy(dx:-7,dy:-7) },arguments:[person,native]),
              let traced = Self.trace?.apply(extent:ext,roiCallback:{ _, r in r.insetBy(dx:-52,dy:-52) },arguments:[lines]) else { return nil }
        let behind = room.clampedToExtent().transformed(by: placement.inverted())
        let seedStepX = 2.0 / max(abs(cameraToMatte.a), 0.01)
        let seedStepY = 2.0 / max(abs(cameraToMatte.d), 0.01)
        let seedPad = max(40.0 * max(seedStepX, seedStepY), 84.0)
        let rimPad = ceil(22.0 * min(max(ext.width / 1280.0, 1.0), 1.5)) + 2.0
        guard let subject = Self.extractSubject?.apply(
            extent: ext,
            roiCallback: { i, r in
                if i == 1 || i == 2 { return r.insetBy(dx: -rimPad, dy: -rimPad) }
                if i == 4 { return r.insetBy(dx: -seedPad, dy: -seedPad) }
                return r
            },
            arguments: [
                behind, person, native,
                inside.clampedToExtent(), outside.clampedToExtent(),
                past, traced,
                CIVector(x: ext.width, y: ext.height),
                CIVector(x: seedStepX, y: seedStepY)
            ]
        ) else { return nil }
        let placed = subject.clampedToExtent().transformed(by:placement).cropped(to:room.extent)
        let composited = foreground.composited(over:placed.composited(over:room)).cropped(to:room.extent)
        return (composited, (inside, outside))
    }

    func compose(room: CIImage, person: CIImage, native: CIImage, foreground: CIImage, frame: Int, pose: CGPoint, cameraToMatte: CGAffineTransform, hasOwnership:Bool, useMetal:Bool, placement: CGAffineTransform = .identity, cameraHalf: CGFloat? = nil) -> CIImage? {
        let ext = person.extent
        let sizeChanged = historySize != ext.size
        if sizeChanged {
            historySize = ext.size
            pool?.flush()
            pool = nil
            poolSize = .zero
        }
        let lensChanged = cameraHalf != lastCameraHalf
        if abs(pose.x-lastPose.x) > 0.1 || abs(pose.y-lastPose.y) > 0.1 || cameraToMatte != lastCameraToMatte || sizeChanged || lensChanged {
            historyRead = nil
            nextObservation = nil
            generation += 1
            if useMetal, let wall = completedWall, let cameraHalf, !lensChanged,
               cameraHalf > 0, cameraHalf < 90, !sizeChanged, cameraToMatte == lastCameraToMatte,
               abs(pose.x - wall.pose.x) <= 4, abs(pose.y - wall.pose.y) <= 0.1 {
                // Reproject once from the last completed observation. Chaining rounded
                // shifts while the GPU is busy would accumulate error on a slow tilt.
                let pitch = pose.x - wall.pose.x
                let focal = ext.width / (2 * tan(cameraHalf * .pi / 180))
                let dy = (-focal * tan(pitch * .pi / 180)).rounded()
                let shifted = wall.image.transformed(by: CGAffineTransform(translationX: 0, y: dy))
                history = shifted.composited(over: CIImage(color: .clear)).cropped(to: ext)
                observationsNeededForHold = 2
            } else {
                history = nil
                completedWall = nil
                observationsNeededForHold = 0
            }
            pendingObservation = nil
            lastCameraHalf = cameraHalf
            heldBackground = nil
            lastPose = pose
            lastCameraToMatte = cameraToMatte
        }
        consumeHistory()
        let historyEmpty = (history == nil)
        let past = history ?? CIImage(color:.clear).cropped(to:ext)
        var observation: CIImage?
        if frame % 3 == 1 {
            let guardMask = native.clampedToExtent().applyingFilter("CIMorphologyMaximum",parameters:["inputRadius":4])
            if let sample = Self.record?.apply(extent:ext,arguments:[person,guardMask,past]) {
                // Selection may need this observation before the GPU completion is delivered.
                // The lazy reference graph supplies the same frame immediately; it is rendered only on demand.
                pendingObservation = nil
                observation = sample
                historyFrame = frame
                if useMetal { history = sample } else { nextObservation = sample }
            }
        }
        if useMetal {
            var inputs = BoundaryInputs(placement: placement, room: room, person: person, mask: native, foreground: foreground, history: past)
            inputs.historyEmpty = historyEmpty
            inputs.seedScale = SIMD2(Float(0.5 * cameraToMatte.a), Float(0.5 * cameraToMatte.d))
            let generation = self.generation
            inputs.record = BackgroundRecord(owner:ObjectIdentifier(self), generation:generation, sample:observation, submitted: { [weak self] observation in
                guard let self, self.generation == generation, self.historyFrame == frame else { return }
                self.pendingObservation = observation
            }) { [weak self] image in
                guard let self, self.generation == generation, self.historyFrame == frame else { return }
                self.pendingObservation = nil
                self.history = image
                self.completedWall = (image, pose)
                if self.observationsNeededForHold > 0 { self.observationsNeededForHold -= 1 }
            }
            metalInputs = inputs
        } else {
            metalInputs = nil
        }
        if useMetal && !hasOwnership {
            // Skip eager CoreImage filter graph construction on the hot Metal path; build only if actually rendered.
            let box = FallbackBox { [weak self] in
                self?.recordFallbackBuild()
                return Self.buildReferenceComposite(
                    room: room, person: person, native: native, foreground: foreground,
                    past: past, ext: ext, cameraToMatte: cameraToMatte, placement: placement
                )?.image
            }
            return (try? LazyReferenceComposite.apply(withExtent: room.extent, inputs: nil, arguments: ["box": box])) ?? room
        }
        recordFallbackBuild()
        guard let built = Self.buildReferenceComposite(
            room: room, person: person, native: native, foreground: foreground,
            past: past, ext: ext, cameraToMatte: cameraToMatte, placement: placement
        ) else { return nil }
        if useMetal && hasOwnership { metalInputs?.preparedSeeds = built.seeds }
        return built.image
    }
}
