enum MetalEdgeShader {
    static let source = """


#include <metal_stdlib>
using namespace metal;
typedef texture2d<float, access::sample> Tex;
constexpr sampler px(coord::pixel, address::clamp_to_zero, filter::linear);
constexpr sampler border(coord::pixel, address::clamp_to_edge, filter::linear);
float4 at(Tex t, float2 p) { return t.sample(px, p); }
float3 rgbAt(Tex t, float2 p) { return at(t, p).rgb; }
float high(float3 v) { return max(v.r, max(v.g, v.b)); }
float2 ridgeAt(Tex t, float2 p) { return at(t, p).rg; }

struct SampledTex {
    Tex tex;
    float2 photoSize;
    float2 scale;
    float2 offset;
    float2 lo;
    float2 hi;
    bool clampEdge;
    bool flipY;
};
inline float4 at(SampledTex s, float2 p) {
    float2 c = p * s.scale + s.offset;
    if (s.flipY) c.y = float(s.tex.get_height()) - c.y;
    if (s.clampEdge) {
        float2 edge = clamp(min(p, s.photoSize - p) + 0.5f, 0.0f, 1.0f);
        float inside = edge.x * edge.y;
        if (inside <= 0.0f) return float4(0.0f);
        return s.tex.sample(border, clamp(c, s.lo, s.hi)) * inside;
    }
    return s.tex.sample(px, c);
}
inline float4 sampleMaskBorder(SampledTex s, float2 p) {
    float2 c = p * s.scale + s.offset;
    if (s.flipY) c.y = float(s.tex.get_height()) - c.y;
    if (s.clampEdge) c = clamp(c, s.lo, s.hi);
    return s.tex.sample(border, c);
}
inline float3 rgbAt(SampledTex s, float2 p) { return at(s, p).rgb; }
inline SampledTex makePhoto(Tex photo) {
    float2 ps = float2(photo.get_width(), photo.get_height());
    return { photo, ps, float2(1.0f), float2(0.0f), float2(0.0f), float2(0.0f), false, false };
}
inline SampledTex makeMaskSize(Tex alpha, float2 ps, float4 mp) {
    float2 ms = float2(alpha.get_width(), alpha.get_height());
    bool cl = mp.z > 0.5f;
    float2 lo = cl ? float2(mp.x, mp.y) : float2(0.0f);
    float2 hi = cl ? (ms - float2(mp.x, mp.y)) : ms;
    // Direct masks come from CaptureLens.normalized's centered aspect-fill crop.
    // Fallback masks have already been mapped back to the whole camera frame.
    float2 scale = ms / ps;
    float2 offset = float2(0);
    if (cl && ms.x * ps.y != ms.y * ps.x) {
        scale = float2(max(scale.x, scale.y));
        offset = (ms - ps * scale) * 0.5f;
    }
    return { alpha, ps, scale, offset, lo, hi, cl, mp.w > 0.5f };
}
inline SampledTex makeMask(Tex alpha, Tex photo, float4 mp) {
    return makeMaskSize(alpha, float2(photo.get_width(), photo.get_height()), mp);
}

float follow(Tex lines, float2 start, float2 direction, float strength) {
    float2 p = start;
    float2 side = float2(direction.y, -direction.x) * 1.6;
    float previousMask = 1.0;
    for (int i = 0; i < 9; i++) {
        p += direction * 4.0;
        float2 center = ridgeAt(lines, p);
        float2 left = ridgeAt(lines, p - side);
        float2 right = ridgeAt(lines, p + side);
        if (left.r >= center.r && left.r >= right.r) {
            center = left;
            p -= side;
        } else if (right.r > center.r) {
            center = right;
            p += side;
        }
        strength = min(strength, center.r);
        if (strength < 0.21 || center.g >= 0.80) {
            return 0.0;
        }
        if (i >= 3 && max(previousMask, center.g) < 0.08) {
            return strength;
        }
        previousMask = center.g;
    }
    return 0.0;
}
typedef float2 vec2;
typedef float3 vec3;
typedef float4 vec4;
\(SubjectEdge.backlitRim)
\(SubjectEdge.residualRim)
// Estimate only the coverage lost during background removal. The native
// presenter mask still bounds the sum, even on a high-contrast strand.
float4 strandDetail(SampledTex photo, SampledTex alpha, float2 pos,
                  float3 camera, float a, float coverage, float history, float veto) {
    float3 w = float3(0.2126, 0.7152, 0.0722);
    float y = dot(camera, w);
    float2 size = photo.photoSize;
    float radius = clamp(size.x / 640.0, 2.0, 6.0);
    float2 margin = min(pos, size - pos) - float2(0.5);
    if (min(margin.x, margin.y) < 3.0 * radius) { return float4(0.0); }

    // Use the closer flank in luminance. A single step edge gives
    // zero contrast, even with a very bright window on one side.
    float ridge = 0.0;
    float3 flank = camera;
    for (int k = 0; k < 4; k++) {
        float angle = float(k) * 0.78539816;
        float2 d = float2(cos(angle), sin(angle)) * radius;
        float3 left = rgbAt(photo, pos + d), right = rgbAt(photo, pos - d);
        float u = dot(left, w) - y, v = dot(right, w) - y;
        float peak = a - 0.5 * (rgbAt(alpha, pos + d).r + rgbAt(alpha, pos - d).r);
        float contrast = max(min(u, v), min(-u, -v)) * smoothstep(-0.025, 0.025, peak);
        if (contrast > ridge) {
            ridge = contrast;
            flank = abs(u) < abs(v) ? left : right;
        }
    }
    if (ridge <= 0.006) { return float4(0.0); }

    // A straight join in the original room can also peak in the
    // matte. Look for its continuation along either image axis.
    float line = 0.0;
    for (int k = 0; k < 4; k++) {
        float angle = float(k) * 1.57079633;
        float2 d = float2(cos(angle), sin(angle)) * radius;
        float2 n = float2(-d.y, d.x);
        float2 q = pos + 3.0 * d;
        float center = dot(rgbAt(photo, q), w);
        float l = dot(rgbAt(photo, q + 0.6 * n), w), r = dot(rgbAt(photo, q - 0.6 * n), w);
        float u = dot(rgbAt(photo, q + 1.5 * n), w), v = dot(rgbAt(photo, q - 1.5 * n), w);
        float dark = min(u, v) - min(center, min(l, r));
        float bright = max(center, max(l, r)) - max(u, v);
        line = max(line, smoothstep(0.14, 0.24, max(dark, bright)));
    }

    // Infer a conservative strand colour by removing the photographed
    // flank. Add only the missing portion of native coverage.
    float bg = dot(flank, w);
    float span = bg > y ? bg : 1.0 - bg;
    float fit = min(1.0, 1.4 * ridge / max(span, 0.08));
    float3 pigment = clamp(flank + (camera - flank) / max(fit, 0.01), float3(0.0), float3(1.0));
    float confidence = smoothstep(0.006, 0.032, ridge) * smoothstep(0.005, 0.055, a)
        * (1.0 - smoothstep(0.75, 0.94, a)) * (1.0 - smoothstep(0.28, 0.51, history))
        * (1.0 - veto) * (1.0 - line);
    return float4(pigment, 1.0) * (confidence * max(0.0, min(a, fit) - coverage));
}
\(SubjectEdge.photographicRim(samplerType: "SampledTex"))
float coloredBackdropShadow(float3 p, float3 bg, float a, float solidInterior) {
    float3 w = float3(0.2126, 0.7152, 0.0722);
    float bgLum = dot(bg, w);
    float bgSat = (max(bg.r, max(bg.g, bg.b)) - min(bg.r, min(bg.g, bg.b))) / max(bgLum, 0.08);
    float isColBg = smoothstep(0.18, 0.38, bgSat);
    if (isColBg <= 0.001) { return 0.0; }
    float bgMean = (bg.r + bg.g + bg.b) / 3.0;
    float pMean = (p.r + p.g + p.b) / 3.0;
    float3 bgChr = bg - float3(bgMean);
    float3 pChr = p - float3(pMean);
    float bgChr2 = dot(bgChr, bgChr);
    float sLum = pMean / max(bgMean, 0.02);
    float chrRatio = dot(pChr, bgChr) / max(sLum * bgChr2, 0.00001);
    float sVec = dot(p, bg) / max(dot(bg, bg), 0.00001);
    float3 dpBg = (p + 0.025) / (dot(p, w) + 0.025) - (bg + 0.025) / (bgLum + 0.025);
    float dp2Bg = dot(dpBg, dpBg);
    return isColBg
        * smoothstep(0.90, 0.99, chrRatio)
        * (1.0 - smoothstep(0.05, 0.14, dp2Bg))
        * smoothstep(0.42, 0.56, sVec)
        * (1.0 - smoothstep(1.04, 1.18, sVec))
        * (1.0 - solidInterior)
        * (1.0 - smoothstep(0.90, 0.96, a));
}
float4 boundary(float4 room, SampledTex photo, SampledTex alpha, float4 inner, float4 outer,
                float4 wideOuter, float4 history, float4 traced, float2 pos) {
    float4 native = at(alpha, pos), p = at(photo, pos);
    float a = clamp(native.r, 0.0, 1.0);
    // Extend coverage across the sensor limit so the last two rows do not
    // acquire a synthetic silhouette normal pointing into the image.
    // Pixels well inside Vision's opaque mask (>=3 px from the silhouette) must never
    // be turned semi-transparent when backlit specular highlights resemble the bright window.
    float coreAlpha = min(min(sampleMaskBorder(alpha, pos + float2(2.5, 0)).r, sampleMaskBorder(alpha, pos - float2(2.5, 0)).r),
                          min(sampleMaskBorder(alpha, pos + float2(0, 2.5)).r, sampleMaskBorder(alpha, pos - float2(0, 2.5)).r));
    float solidInterior = smoothstep(0.85, 0.97, a) * smoothstep(0.80, 0.95, coreAlpha);
    float3 rimNear = float3(0), rimFar = float3(0);
    float rimSupport = 0;
    // A clean photographic edge gives the original background and foreground
    // directly along its normal, including motion blur and lens defocus.
    if (a > 0.01 && min(inner.a, outer.a) > 0.006 && traced.r < 0.15) {
        float2 grad = float2(sampleMaskBorder(alpha, pos + float2(2, 0)).r - sampleMaskBorder(alpha, pos - float2(2, 0)).r,
                             sampleMaskBorder(alpha, pos + float2(0, 2)).r - sampleMaskBorder(alpha, pos - float2(0, 2)).r);
        float strength = length(grad);
        if (strength > 0.08) {
            float2 n = grad / strength;
            float3 f1 = rgbAt(photo, pos + 4.0 * n), f2 = rgbAt(photo, pos + 7.0 * n),
                   f3 = rgbAt(photo, pos + 11.0 * n);
            float3 b1 = rgbAt(photo, pos - 4.0 * n), b2 = rgbAt(photo, pos - 7.0 * n),
                   b3 = rgbAt(photo, pos - 11.0 * n);
            rimNear = f1;
            rimFar = f2;
            rimSupport = smoothstep(0.08, 0.4, strength)
                * smoothstep(0.80, 0.98, rgbAt(alpha, pos + 4.0 * n).r)
                * (1.0-smoothstep(0.02, 0.18, rgbAt(alpha, pos - 4.0 * n).r));
            float3 realBackground = (b1 + b2 + b3) / 3.0, direction = (f1 + f2 + f3) / 3.0 - realBackground;
            float energy = dot(direction, direction);
            float cover = clamp(dot(p.rgb - realBackground, direction) / max(energy, 0.0001), 0.0, 1.0);
            float3 wFast = float3(0.2126, 0.7152, 0.0722);
            float3 dpFast = (p.rgb + 0.025) / (dot(p.rgb, wFast) + 0.025) - (realBackground + 0.025) / (dot(realBackground, wFast) + 0.025);
            float backlitSkin = smoothstep(0.92, 0.99, a)
                * smoothstep(0.65, 0.90, coreAlpha)
                * smoothstep(0.45, 0.80, dot(realBackground, wFast))
                * smoothstep(0.018, 0.09, dot(dpFast, dpFast));
            cover = max(cover, max(solidInterior, backlitSkin) * a);
            float3 frange = sqrt(max(f1, max(f2, f3))) - sqrt(min(f1, min(f2, f3)));
            float3 brange = sqrt(max(b1, max(b2, b3))) - sqrt(min(b1, min(b2, b3)));
            float stable = 1.0 - smoothstep(0.07, 0.13, max(high(frange), high(brange)));
            float reliable =
                stable * smoothstep(0.018, 0.032, energy) *
                (1.0 - smoothstep(0.015, 0.036, high(abs(p.rgb - realBackground - cover * direction)))) *
                smoothstep(0.80, 0.96, rgbAt(alpha, pos + 7.0 * n).r) *
                (1.0 - smoothstep(0.02, 0.12, rgbAt(alpha, pos - 7.0 * n).r));
            if (reliable > 0.80) {
                float3 fastOwn = (f1 + f2 + f3) / 3.0;
                float3 fastPremul = clamp(p.rgb - (1.0 - cover) * realBackground, float3(0), float3(cover));
                float fastBacklit = smoothstep(0.02, 0.12, dot(realBackground - fastOwn, wFast))
                    * smoothstep(0.08, 0.25, inner.a)
                    * smoothstep(-0.02, 0.02, dot(p.rgb - fastOwn, wFast));
                fastPremul = mix(fastPremul, max(fastPremul, min(min(p.rgb, fastOwn), float3(1.0)) * cover), fastBacklit);
                float4 subject = float4(fastPremul, cover);
                return photographicRim(subject, room.rgb, p.rgb, photo, alpha, pos, float2(photo.tex.get_width(), photo.tex.get_height()), min(inner.a, outer.a), traced.r);
            }
        }
    }
    float tightMin = min(inner.a, outer.a);
    float wideZone = (1.0 - smoothstep(0.015, 0.065, tightMin)) * (1.0 - solidInterior) * smoothstep(0.02, 0.10, a);
    float4 effOuter = mix(outer, wideOuter, max(1.0 - smoothstep(0.015, 0.065, outer.a), wideZone) * (1.0 - solidInterior));
    float3 old = effOuter.rgb / max(effOuter.a, 0.001), own = inner.rgb / max(inner.a, 0.001);
    float3 w = float3(0.2126, 0.7152, 0.0722);
    float3 dp = (p.rgb + 0.025) / (dot(p.rgb, w) + 0.025) - (old + 0.025) / (dot(old, w) + 0.025);
    float chroma = smoothstep(0.012, 0.10, dot(dp, dp));
    float3 axis = own - old;
    float contrast = dot(axis, axis);
    float projection = dot(p.rgb - old, axis) / max(contrast, 0.0001);
    float fit = clamp(projection, 0.0, 1.0);
    float3 residual = p.rgb - mix(old, own, fit);
    float resSq = dot(residual, residual);
    float confidence =
        smoothstep(0.002, 0.026, contrast) * (1.0 - smoothstep(0.002, 0.025, resSq));
    // Hair can be darker than the local inner average. On the foreground
    // side of the colour line, let the native coverage protect that strand
    // even when erosion has pulled the compositing matte past it.
    float strand = smoothstep(0.88, 1.08, projection) * smoothstep(0.007, 0.035, contrast) *
                   smoothstep(0.45, 0.87, native.r);
    float backlitWarmRim = smoothstep(0.92, 0.99, a) * smoothstep(0.65, 0.90, coreAlpha)
                         * smoothstep(0.45, 0.80, dot(old, w)) * chroma;
    float backlitWarmEdge = smoothstep(0.30, 0.78, a)
                          * smoothstep(0.08, 0.25, inner.a)
                          * smoothstep(0.35, 0.65, dot(old, w))
                          * smoothstep(-0.02, 0.03, dot(p.rgb - own, w))
                          * smoothstep(0.30, 0.70, chroma)
                          * (1.0 - strand);
    float protectOpaque = max(solidInterior, max(backlitWarmRim, backlitWarmEdge));
    float3 normal = mix(room.rgb, p.rgb, a);
    float inferred = max(max(strand * native.r, protectOpaque * a), mix(a, fit, confidence));
    // A camera pixel can only mix the old wall with an RGB colour in [0,1].
    // This lower bound also works on thin fingers with no opaque inner sample.
    // Suppress it on achromatic dark window frames flanking a blown-out window
    // so mullions outside the head never get pinned onto the rim as opaque slivers.
    float3 lo = (old - p.rgb - 0.012) / max(old, float3(0.06));
    float3 hi = (p.rgb - old - 0.012) / max(1.0 - old, float3(0.06));
    float3 bounds = max(lo, hi);
    float darkMullion = smoothstep(0.45, 0.75, dot(old, w))
        * (1.0 - smoothstep(0.05, 0.15, dot(p.rgb, w)))
        * smoothstep(0.06, 0.16, dot(own, w) - dot(p.rgb, w))
        * (1.0 - chroma)
        * (1.0 - smoothstep(0.45, 0.70, a));
    float minimum = clamp(max(max(bounds.r, bounds.g), bounds.b), 0.0, 1.0)
        * (1.0 - max(darkMullion, traced.r));
    float exterior = smoothstep(0.008, 0.045, outer.a)
        * smoothstep(0.02, 0.12, inner.a)
        * smoothstep(0.14, 0.38, native.r);
    inferred = max(inferred, minimum * exterior);
    // In wide fast-motion semi-alpha zones where tight seeds decay to zero,
    // use wide-reach backdrop samples to cap inflated coverage without ghost
    // foreground stencils or over-subtracting solid high-chroma fingertips.
    // Verified pixel-exact temporal history takes priority over spatial widening.
    float hasHist = smoothstep(0.51, 0.72, history.a);
    float wideTrust = wideZone * smoothstep(0.008, 0.040, effOuter.a) * (1.0 - hasHist);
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
    float strictConf = smoothstep(0.004, 0.028, contrast)
        * (1.0 - smoothstep(0.001, 0.015, resSq))
        * smoothstep(0.02, 0.10, inner.a);
    float solidChroma = smoothstep(0.05, 0.18, dp2);
    float ownMatch = (1.0 - smoothstep(0.002, 0.007, dot(p.rgb - own, p.rgb - own)))
        * smoothstep(0.02, 0.08, inner.a)
        * smoothstep(0.55, 0.85, a);
    float chromaBoost = 0.65 * smoothstep(0.03, 0.14, effMin) * smoothstep(0.004, 0.020, dp2);
    float softMin = min(a, max(clamp(effMin * (1.0 + chromaBoost), 0.0, 1.0),
                               max(solidChroma, ownMatch) * a * (1.0 - effShad)));
    float wideCov = min(a, max(softMin, mix(softMin, fit, strictConf * (1.0 - effShad))));
    float colShadEdge = wideShad * smoothstep(0.008, 0.040, effOuter.a) * (1.0 - hasHist);
    float wideOverest = max(wideTrust * smoothstep(0.06, 0.18, a - wideCov), colShadEdge);
    float wideUnmix = wideZone * smoothstep(0.008, 0.040, effOuter.a)
        * (1.0 - max(solidChroma, ownMatch))
        * (1.0 - solidInterior)
        * (1.0 - smoothstep(0.86, 0.96, a));
    inferred = mix(inferred, max(wideCov * (1.0 - colShadEdge), protectOpaque * a), wideOverest);
    float3 premul = clamp(p.rgb - old * (1.0 - inferred), float3(0.0), float3(inferred));
    float backlitFloor = smoothstep(0.02, 0.12, dot(old - own, w))
        * smoothstep(0.08, 0.25, inner.a)
        * smoothstep(-0.02, 0.02, dot(p.rgb - own, w))
        * (1.0 - strand);
    premul = mix(premul, max(premul, min(min(p.rgb, own), float3(1.0)) * inferred), backlitFloor);
    float3 replaced = room.rgb * (1.0 - inferred) + premul;
    // The native mask can label a strip of the old wall as fully opaque.
    // Both neighbours are still present there. Protect interiors by spatial
    // support, and keep the zero-alpha veto for an excluded bystander.
    float band = smoothstep(0.005, 0.10, native.r) * smoothstep(0.008, 0.065, min(inner.a, outer.a));
    band *= 1.0 - smoothstep(0.80, 0.98, native.r) * smoothstep(0.55, 0.92, fit);
    band *= (1.0 - solidInterior);
    band = max(band, exterior * smoothstep(0.05, 0.30, minimum - a));
    band = max(band, max(wideOverest, wideUnmix));
    // The old wall can have a dark stripe next to a pale stripe. A change
    // in brightness alone is weak foreground evidence in a low-confidence matte.
    float support = max(smoothstep(0.15, 0.70, a), chroma);
    float wideAct = max(wideOverest, wideUnmix);
    float weight = mix(1.0, support, smoothstep(0.008, 0.055, max(outer.a, wideAct)));
    float opacity = weight * mix(a, inferred, band);
    float3 c = mix(room.rgb, mix(normal, replaced, band), weight);
    // Replacing a brighter wall by a darker one cannot make a mixed
    // edge brighter. The raw pixel bounds its luminance in that case.
    float roomChange = dot(old - room.rgb, w);
    // A dark line in the old wall also satisfies this bound. Require
    // foreground colour or enough native coverage before applying it.
    float trust = smoothstep(0.035, 0.12, roomChange) * max(chroma, smoothstep(0.12, 0.45, a)) *
                  smoothstep(0.012, 0.055, max(outer.a, wideAct));
    // The camera can bound a mixed hair pixel only where the presenter mask has coverage.
    trust *= smoothstep(0.0, 0.10, a);
    float3 bound = p.rgb + max(room.rgb - old, float3(0.0)) * (1.0 - minimum);
    c = mix(c, min(c, bound), trust);
    // A camera pixel C already includes motion blur against its photographed
    // background B. On a verified observation replace just that contribution.
    if (history.a > 0.51 && a > 0.0 && a < 0.995) {
        float3 b = history.rgb / history.a;
        float3 hBound =
            max((b - p.rgb - 0.008) / max(b, float3(0.05)), (p.rgb - b - 0.008) / max(1.0 - b, float3(0.05)));
        float lower = clamp(max(max(hBound.r, hBound.g), hBound.b), 0.0, 1.0);
        // Smooth camera sample slightly before comparing to recorded empty background so low-light
        // sensor noise never creates salt-and-pepper speckles on static background leaks.
        float3 pSmooth = (p.rgb * 2.0
            + rgbAt(photo, pos + float2(1.5, 0.0)) + rgbAt(photo, pos - float2(1.5, 0.0))
            + rgbAt(photo, pos + float2(0.0, 1.5)) + rgbAt(photo, pos - float2(0.0, 1.5))) / 6.0;
        float3 camCode = mix(12.92 * pSmooth, 1.055 * pow(max(pSmooth, float3(0.0)), float3(0.416667)) - 0.055,
                             step(float3(0.0031308), pSmooth));
        float3 oldCode = mix(12.92 * b, 1.055 * pow(max(b, float3(0.0)), float3(0.416667)) - 0.055,
                             step(float3(0.0031308), b));
        float3 delta = 255.0 * abs(camCode - oldCode);
        float delta_max = max(max(delta.r, delta.g), delta.b);
        float hWeight = smoothstep(0.51, 0.72, history.a);
        float3 hAxis = own - b;
        float hContrast = dot(hAxis, hAxis);
        float hFit = clamp(dot(p.rgb - b, hAxis) / max(hContrast, 0.0001), 0.0, 1.0);
        float3 hRes = p.rgb - mix(b, own, hFit);
        float hConf = smoothstep(0.004, 0.028, hContrast)
            * (1.0 - smoothstep(0.001, 0.015, dot(hRes, hRes)))
            * smoothstep(0.02, 0.10, inner.a);
        float hShad = coloredBackdropShadow(pSmooth, b, a, solidInterior);
        float3 dpH = (p.rgb + 0.025) / (dot(p.rgb, w) + 0.025) - (b + 0.025) / (dot(b, w) + 0.025);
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
        float3 hPremul = clamp(p.rgb - b * (1.0 - hCov), float3(0.0), float3(hCov));
        hPremul = mix(hPremul, max(hPremul, min(min(p.rgb, own), float3(1.0)) * hCov), hBacklitFloor);
        float3 hTarget = room.rgb * (1.0 - hCov) + hPremul;
        float occCov = max(lower, a);
        float3 occFg = p.rgb - b * (1.0 - occCov);
        occFg = mix(occFg, max(occFg, min(min(p.rgb, own), float3(1.0)) * occCov), hBacklitFloor);
        float3 occTarget = room.rgb * (1.0 - occCov) + occFg;
        float empty = max((1.0 - smoothstep(6.0, 14.0, delta_max)) * (1.0 - solidInterior) * (1.0 - smoothstep(0.92, 0.97, a)),
                          hEffShad);
        float bLum = dot(b, w);
        float bSat = (max(b.r, max(b.g, b.b)) - min(b.r, min(b.g, b.b))) / max(bLum, 0.08);
        float backlitWarmContour = smoothstep(0.45, 0.60, bLum)
            * (1.0 - smoothstep(0.18, 0.35, bSat))
            * smoothstep(0.015, 0.040, dpH2)
            * smoothstep(0.35, 0.55, a)
            * (1.0 - hConf * smoothstep(0.10, 0.25, a - hFit) * (1.0 - smoothstep(0.01, 0.06, dot(p.rgb - own, w))));
        float overest = smoothstep(0.08, 0.20, a - hCov) * (1.0 - solidInterior) * (1.0 - backlitWarmContour);
        float occupied = smoothstep(32.0, 64.0, delta_max) * smoothstep(0.18, 0.50, a) * smoothstep(0.02, 0.12, inner.a);
        float hUnmix = max(overest, wideZone * smoothstep(6.0, 16.0, delta_max) * (1.0 - max(hSolidChroma, ownMatch)) * (1.0 - solidInterior) * (1.0 - smoothstep(0.86, 0.96, a))) * (1.0 - smoothstep(0.02, 0.10, hCov - opacity));
        float mixed = hWeight * smoothstep(0.0, 0.055, a) * (1.0 - smoothstep(0.94, 0.995, a));
        float occMix = mixed * occupied * (1.0 - overest);
        opacity = mix(opacity, max(lower, a), occMix);
        c = mix(c, occTarget, occMix);
        opacity = mix(opacity, hCov, mixed * hUnmix);
        c = mix(c, hTarget, mixed * hUnmix);
        opacity *= 1.0 - mixed * empty;
        c = mix(c, room.rgb, mixed * empty);
    }
    // A weak residual is already fading with the native matte. Erasing
    // it outright can put a one-frame step at the end of that fade.
    float visible = abs(sqrt(max(0.0, dot(c, w))) - sqrt(max(0.0, dot(room.rgb, w))));
    // A line inferred from its neighbours still carries native foreground uncertainty.
    float remove = traced.r * (1.0 - a * a) * smoothstep(0.10, 0.19, visible);
    // In the outer, low-coverage band the same verified window line remains
    // background even when the replacement wall happens to have a similar tone.
    remove += (1.0 - remove) * 0.45 * traced.r * (1.0 - smoothstep(0.12, 0.35, a));
    c = replaceRimLight(c, p.rgb, room.rgb, a, own, old, min(inner.a, outer.a));
    c = removeWallSpill(c, p.rgb, room.rgb, opacity, rimNear, rimFar, old, rimSupport);
    float4 subject = float4(max(c - room.rgb * (1.0 - opacity), float3(0)), opacity) * (1.0 - remove);
    if (a > 0.005 && a < 0.94 && opacity < a && history.a < 0.51 && traced.r < 0.2) {
        float4 detail = strandDetail(photo, alpha, pos, p.rgb, a, opacity, history.a,
                                    max(darkMullion, smoothstep(0.0, 0.2, traced.r)));
        subject += detail * (1.0 - remove);
    }
    return photographicRim(subject, room.rgb, p.rgb, photo, alpha, pos, float2(photo.tex.get_width(), photo.tex.get_height()), min(inner.a, outer.a), traced.r);
}
// Each threadgroup owns a 16×16 tile. The count also forms the indirect argument.
struct Work {
    atomic_uint x;
    uint y, z;
};
kernel void clearCount(device Work &work [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    atomic_store_explicit(&work.x, 0, memory_order_relaxed);
    work.y = 1;
    work.z = 1;
}
float4 encodeOutput(float3 rgb) {
    float3 c = max(rgb, 0.0f);
    return float4(select(12.92f * c, 1.055f * pow(c, float3(1.0f / 2.4f)) - .055f, c > .0031308f), 1.0f);
}
// Apple CoreVideo ITU-R BT.709 (1-1-1) display-referred transfer curve matches
// the HDTV ICC gamma (502/256 = 1.9609375) used by VTPixelTransferSession,
// AVSampleBufferDisplayLayer, and CoreMediaIO.
inline float3 encodeOutputRec709(float3 rgb) {
    float3 c = clamp(rgb, 0.0f, 1.0f);
    return select(float3(0.0f), pow(max(c, float3(1e-12f)), float3(256.0f / 502.0f)), c > 0.0f);
}

float3 sensorNoise(Tex atlas, float2 p, float y) {
    float band = clamp((1.055 * pow(max(y, 0.0), 1.0 / 2.4) - .055 - .28) / .22, 0.0, 2.0), f = fract(band);
    float3 a = at(atlas, p + float2(0, 128 * floor(band))).rgb - .5;
    float3 b = at(atlas, p + float2(0, 128 * min(2., floor(band) + 1))).rgb - .5;
    return mix(a, b, f) * rsqrt(f * f + (1 - f) * (1 - f));
}
\(RoomTone.shader)
float3 preserveShadows(float3 light, float3 view) {
    float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    float x = dot(light, weights), y = dot(view, weights);
    float k = 0.0051815167f;
    float floorY = x <= k ? x : k * (2.0f - k / x);
    if (y >= floorY) return view;
    if (x <= k) return light;
    return mix(view, light, (floorY - y) / (x - y));
}
kernel void gradeRoom(Tex base [[texture(0)]], texture3d<float> viewCube [[texture(1)]],
                      texture2d<float, access::write> dst [[texture(2)]], Tex shadow [[texture(3)]], Tex depth [[texture(4)]],
                      constant float4 *u [[buffer(9)]], uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;
    float2 q = float2(p) + 0.5f;
    float4 b = at(base, q);
    if (u[6].z > 0.0f && high(b.rgb) < 1.0f) {
        float z = at(depth, q).r, subject = u[6].w;
        if (z > subject && z < 6.0f) {
            float gate = smoothstep(0.02f, 0.35f, z - subject) * (1.0f - smoothstep(3.5f, 6.0f, z));
            b.rgb *= 1.0f - gate * shadow.sample(border, q * 0.125f).r;
        }
    }
    float2 center = 0.5f * float2(base.get_width(), base.get_height()), d = (q - center) / center.x;
    float3 incident = max(b.rgb * u[3].rgb * u[1].x / max(b.a, 0.0005f) * (1.0f - u[0].w * dot(d, d)), 0.0f);
    float3 x;
    int mode = int(u[6].x + 0.5f);
    if (mode == 0) {
        x = incident;
        float m = max(max(x.r, x.g), x.b);
        x = mix(x, float3(m), step(0.0001f, u[0].z) * smoothstep(u[0].x, max(u[0].z, u[0].x + 0.001f), m));
        float k = u[0].x, tw = (u[0].y - k) / (1.0f - k);
        float3 t = max(x - k, 0.0f) / (1.0f - k);
        float3 shoulder = k + (1.0f - k) * t * (1.0f + t / (tw * tw)) / (1.0f + t);
        x = mix(x, min(shoulder, 1.0f), step(k, x));
    } else if (mode == 1) {
        float3 rgb = incident;
        float low = min(rgb.r, min(rgb.g, rgb.b));
        rgb -= (low < 0.08f) ? (low - 6.25f * low * low) : 0.04f;
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        if (peak >= 0.76f) {
            float compressed = 1.0f - 0.0576f / (peak - 0.52f);
            float chroma = 1.0f / (1.0f + 0.15f * (peak - compressed));
            rgb = mix(float3(compressed), rgb * (compressed / peak), chroma);
        }
        x = preserveShadows(incident, rgb);
    } else {
        constexpr sampler lutSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float3 stops = log2(max(incident / 0.18f, float3(0.000244140625f)));
        float3 coord = clamp((stops + 12.0f) / 22.0f, 0.0f, 1.0f);
        float n = float(viewCube.get_width());
        float3 e = viewCube.sample(lutSampler, (coord * (n - 1.0f) + 0.5f) / n).rgb;
        float3 rgb = select(e / 12.92f, pow((e + 0.055f) / 1.055f, float3(2.4f)), e >= 0.04045f);
        x = preserveShadows(incident, rgb);
    }
    x = roomToneRGB(x, u[4].xyz, u[5].xyz, float2(u[1].y, u[2].w), u[3].w, u[7], u[8], u[9], u[11].y) * b.a;
    float3 o = max(x * (1.0f - u[2].y * dot(d, d)), 0.0f);
    dst.write(float4(o, b.a), p);
}
float4 roomPixel(Tex base, Tex old, Tex grain, float2 q, constant float4 *u) {
    float4 b = at(base, q);
    if (u[2].z == 0)
        return b;
    float3 o = max(b.rgb, 0.0f);
    float y = dot(o, float3(.2126, .7152, .0722));
    float2 p = fmod(floor(q) + u[1].zw, 128.) + .5;
    float f = u[2].x;
    float level = roomEncode(y);
    float supported = smoothstep(16.0/255.0, 32.0/255.0, level);
    float3 n = sensorNoise(grain, p, y) * mix(u[5].w, 1.0f, supported);
    if (f < 1)
        n = mix(sensorNoise(old, p, y) * mix(u[4].w, 1.0f, supported), n, f);
    float3 slope = max(float3(1. / 12.92), (2.4 / 1.055) * pow(o, float3(1. - 1. / 2.4)));
    float lumaNoise = dot(n, float3(.2126, .7152, .0722));
    float scale = mix(u[10].x, u[10].y, smoothstep(80.0/255.0, 112.0/255.0, level));
    scale = mix(scale, u[10].z, smoothstep(128.0/255.0, 160.0/255.0, level));
    scale = min(scale, mix(max(1.0f, scale), u[10].w, smoothstep((u[11].x - 32.0f)/255.0f, u[11].x/255.0f, level)));
    float3 scaledNoise = u[6].y * scale * lumaNoise + min(1.0f,u[6].y) * (n-lumaNoise);
    return float4(o + scaledNoise * (32. / 255.) * slope, b.a);
}
struct HairSample {
    uint frame;
    uchar4 camera; // Square-root RGB and coverage before temporal filtering.
    uchar4 subject;
};

kernel void mark(Tex alpha [[texture(2)]],
                 device uint *flags [[buffer(3)]], constant float4 &maskParams [[buffer(11)]],
                 constant uint2 &photoDims [[buffer(12)]],
                 uint tid [[thread_index_in_threadgroup]],
                 uint2 group [[threadgroup_position_in_grid]], uint2 p [[thread_position_in_grid]]) {
    threadgroup atomic_uint covered, open;
    if (tid == 0) {
        atomic_store_explicit(&covered, 0, memory_order_relaxed);
        atomic_store_explicit(&open, 0, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (p.x < photoDims.x && p.y < photoDims.y) {
        SampledTex alphaS = makeMaskSize(alpha, float2(photoDims), maskParams);
        float2 q = float2(p) + .5;
        float a = at(alphaS, q).r;
        if (a > 0)
            atomic_store_explicit(&covered, 1, memory_order_relaxed);
        // Only an open sample inside the sensor warrants edge reconstruction.
        if (a < 1 || sampleMaskBorder(alphaS, q + float2(1, 0)).r < 1 ||
            sampleMaskBorder(alphaS, q - float2(1, 0)).r < 1 ||
            sampleMaskBorder(alphaS, q + float2(0, 1)).r < 1 || sampleMaskBorder(alphaS, q - float2(0, 1)).r < 1)
            atomic_store_explicit(&open, 1, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        uint cov = atomic_load_explicit(&covered, memory_order_relaxed);
        uint opn = atomic_load_explicit(&open, memory_order_relaxed);
        flags[group.y * ((photoDims.x + 15) / 16) + group.x] = (cov && opn) | (cov << 1);
    }
}
kernel void neighbours(device const uint *flags [[buffer(3)]], device uint *tileFlags [[buffer(13)]],
                       constant float4 &face [[buffer(14)]], constant uint2 &photoDims [[buffer(12)]],
                       device Work &count [[buffer(4)]],
                       device uint2 *tiles [[buffer(5)]], constant uint2 &dims [[buffer(6)]],
                       device Work &edgeCount [[buffer(0)]], device uint2 *edgeTiles [[buffer(1)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (any(p >= dims))
        return;
    int rad = 8, near = 100;
    int2 lo = max(int2(p) - rad, int2(0)), hi = min(int2(p) + rad, int2(dims) - 1);
    for (int y = lo.y; y <= hi.y; y++)
        for (int x = lo.x; x <= hi.x; x++)
            if (flags[y * dims.x + x] & 1)
                near = min(near, max(abs(x - int(p.x)), abs(y - int(p.y))));
    uint idx = p.y * dims.x + p.x;
    uint f = flags[idx];
    // Keep the same search distance in the displayed image at 4K. Only
    // expand near the head, with one guard tile for bilinear sampling.
    float2 delta = float2(p) * 16.0 + 8.0 - face.xy;
    float margin = max(abs(delta.x) - 1.35 * face.z, max(-delta.y - .46 * face.w, delta.y - 1.7 * face.w));
    int radius = clamp(int(round(float(photoDims.x) / 960.0)), 2, 4);
    bool head = face.z > 0 && margin <= 8;
    uint tf = (f & 3u)
            | (near <= (head ? radius : 2) ? 4u : 0u)
            | (near <= 8 ? 8u : 0u)
            | ((f & 3u) == 2u ? 16u : 0u);
    tileFlags[idx] = tf;
    if (near <= 7)
        tiles[atomic_fetch_add_explicit(&count.x, 1, memory_order_relaxed)] = p;
    if (near <= 3 || (face.z > 0 && margin <= 24 && near <= radius + 1))
        edgeTiles[atomic_fetch_add_explicit(&edgeCount.x, 1, memory_order_relaxed)] = p;
}
kernel void seedNeighbours(device const uint *flags [[buffer(3)]], device Work &seedCount [[buffer(0)]],
                           device uint2 *seedTiles [[buffer(1)]], constant uint4 &dims [[buffer(6)]],
                           uint2 sp [[thread_position_in_grid]]) {
    if (any(sp >= dims.zw))
        return;
    float2 scale = float2(dims.xy) / float2(dims.zw);
    int2 rad = int2(ceil(5.0f * scale)) + 5;
    int2 center = int2((float2(sp) + 0.5f) * scale);
    int2 lo = max(center - rad, int2(0)), hi = min(center + rad, int2(dims.xy) - 1);
    for (int y = lo.y; y <= hi.y; y++)
        for (int x = lo.x; x <= hi.x; x++)
            if (flags[y * dims.x + x] & 1) {
                seedTiles[atomic_fetch_add_explicit(&seedCount.x, 1, memory_order_relaxed)] = sp;
                return;
            }
}
float L(Tex im, float2 q) { return sqrt(max(0.0, dot(rgbAt(im, q), float3(.2126, .7152, .0722)))); }
float flank(Tex im, float2 q, float2 d) { return min(L(im, q + d), L(im, q - d)); }
kernel void ridge(Tex im [[texture(1)]], Tex matte [[texture(2)]],
                  texture2d<float, access::write> lines [[texture(8)]],
                  device const uint2 *tiles [[buffer(5)]], constant float4 &maskParams [[buffer(11)]],
                  uint2 group [[threadgroup_position_in_grid]],
                  uint2 local [[thread_position_in_threadgroup]]) {
    uint2 i = tiles[group.x] * 16 + local;
    if (i.x >= lines.get_width() || i.y >= lines.get_height())
        return;
    SampledTex alphaS = makeMask(matte, im, maskParams);
    float2 q = float2(i) + .5;
    float k = max(max(flank(im, q, float2(6, 0)), flank(im, q, float2(0, 6))),
                  max(flank(im, q, float2(4.24, 4.24)), flank(im, q, float2(4.24, -4.24))));
    lines.write(float4(max(0.0, k - L(im, q)), at(alphaS, q).r, 0, 1), i);
}
kernel void support(Tex cam [[texture(1)]], Tex matte [[texture(2)]],
                    texture2d<float, access::write> inside [[texture(9)]],
                    texture2d<float, access::write> outside [[texture(10)]],
                    device const uint2 *tiles [[buffer(5)]], constant float4 &maskParams [[buffer(11)]],
                    uint2 group [[threadgroup_position_in_grid]],
                    uint2 local [[thread_position_in_threadgroup]]) {
    uint2 h = tiles[group.x] * 8 + local;
    if (h.x >= inside.get_width() || h.y >= inside.get_height())
        return;
    float2 invScale = float2(cam.get_width(), cam.get_height()) / float2(inside.get_width(), inside.get_height());
    float2 q = (float2(h) + 0.5f) * invScale;
    float4 c = float4(cam.sample(border, q).rgb, 1.0f);
    SampledTex alphaS = makeMask(matte, cam, maskParams);
    float lo = 1, hi = 0;
    for (int y = -2; y <= 2; y++)
        for (int x = -2; x <= 2; x++)
            if (x * x + y * y <= 4) {
                float a = sampleMaskBorder(alphaS, q + float2(x, y) * invScale).r;
                lo = min(lo, a);
                hi = max(hi, a);
            }
    inside.write(c * smoothstep(.82, .98, lo), h);
    outside.write(c * (1 - smoothstep(.02, .18, hi)), h);
}
kernel void blurSeed(Tex a [[texture(9)]], Tex b [[texture(10)]],
                     texture2d<float, access::write> oa [[texture(11)]],
                     texture2d<float, access::write> ob [[texture(12)]],
                     device const uint2 *tiles [[buffer(5)]], constant float *w [[buffer(7)]],
                     constant uint &axis [[buffer(8)]], uint2 group [[threadgroup_position_in_grid]],
                     uint2 local [[thread_position_in_threadgroup]]) {
    uint2 h = tiles[group.x] * 8 + local;
    if (h.x >= oa.get_width() || h.y >= oa.get_height())
        return;
    float2 q = float2(h) + .5, v = axis ? float2(0, 1) : float2(1, 0);
    float4 i = a.sample(border, q) * w[0], o = b.sample(border, q) * w[0];
    for (int j = 1; j <= 17; j += 2) {
        float weight = w[j] + w[j + 1];
        float2 d = v * (float(j) + w[j + 1] / max(weight, 1e-12));
        i += (a.sample(border, q - d) + a.sample(border, q + d)) * weight;
        o += (b.sample(border, q - d) + b.sample(border, q + d)) * weight;
    }
    oa.write(i, h);
    ob.write(o, h);
}
float4 widenSeed(Tex seed, float2 coord, float4 base, float3 targetRgb) {
    float3 accRgb = float3(0.0f);
    float accW = 0.0f;
    float accA = base.a;
    if (base.a > 0.005f) {
        float3 bRgb = base.rgb / base.a;
        float3 db = bRgb - targetRgb;
        float bPurity = smoothstep(0.20f, 0.65f, base.a);
        float bw = base.a * mix(0.001f, exp(-dot(db, db) / 0.0030f) + 0.001f, bPurity);
        accRgb += bRgb * bw;
        accW += bw;
    }
    const float2 dirs[8] = {
        float2(1.0f, 0.0f), float2(-1.0f, 0.0f), float2(0.0f, 1.0f), float2(0.0f, -1.0f),
        float2(0.70710678f, 0.70710678f), float2(-0.70710678f, 0.70710678f),
        float2(0.70710678f, -0.70710678f), float2(-0.70710678f, -0.70710678f)
    };
    const float radii[4] = { 6.0f, 14.0f, 26.0f, 40.0f };
    for (int ri = 0; ri < 4; ri++) {
        float r = radii[ri];
        float distW = 1.0f / (1.0f + 0.06f * r);
        float ringA = 0.0f;
        for (int di = 0; di < 8; di++) {
            float4 s = seed.sample(border, coord + dirs[di] * r);
            if (s.a > 0.005f) {
                float3 sRgb = s.rgb / s.a;
                float3 ds = sRgb - targetRgb;
                float purity = smoothstep(0.20f, 0.65f, s.a);
                float colorW = mix(0.001f, exp(-dot(ds, ds) / 0.0030f) + 0.001f, purity);
                float sw = distW * (s.a * 0.125f) * colorW;
                accRgb += sRgb * sw;
                accW += sw;
                ringA += s.a;
            }
        }
        accA += distW * (ringA * 0.125f);
    }
    if (accW <= 1e-9f) return base;
    float outA = clamp(accA, 0.0f, 1.0f);
    return float4((accRgb / accW) * outA, outA);
}
// The matte can find a lock of hair without resolving its individual strands.
// Estimate a shared backdrop for the lock, then solve opacity per sensor pixel.
// Up to four tiles from the boundary, the ridge pass has a three-tile
// margin. The farthest tap below is (6.25 + 1.3) * 6 pixels away.
kernel void sampleHairBackdrop(Tex photo [[texture(1)]], Tex lines [[texture(8)]],
                               Tex previous [[texture(9)]],
                               texture2d<float, access::write> support [[texture(16)]],
                               texture2d<float, access::write> backdrop [[texture(13)]],
                               constant float4 &face [[buffer(14)]],
                               device const uint *flags [[buffer(13)]], constant uint4 &dims [[buffer(6)]],
                               uint2 p [[thread_position_in_grid]]) {
    float2 center = (float2(p) + 0.5) * 8.0;
    // Vision bounds the face, excluding the crown. Fade before the shoulders.
    float2 offset = (center - face.xy) / max(face.zw, float2(1));
    float head = (1.0 - smoothstep(1.0, 1.35, abs(offset.x)))
        * smoothstep(-.46, -.21, offset.y) * (1.0 - smoothstep(1.35, 1.7, offset.y));
    if (face.z <= 0 || head == 0 || !(flags[(p.y / 2) * dims.x + p.x / 2] & 4u)) {
        support.write(float4(1, 0, 0, 0), p);
        backdrop.write(float4(0), p);
        return;
    }
    float spacing = clamp(float(photo.get_width()) / 320.0, 3.0, 6.0);
    float3 luma = float3(.2126, .7152, .0722);
    float4 wall = float4(0);
    float core = 0, soft = 0, curls = 0, texture = 0, ridges = 0;
    float2 d = float2(spacing * 1.3, 0);
    float weightedLuma = 0, structure = 0, body = 0, filaments = 0;
    for (int y = -6; y <= 6; y++) {
        for (int x = -6; x <= 6; x++) {
            // Stagger the grid so a narrow curl cannot fall between every tap.
            float2 jitter = float2(y & 1, x & 1) - 0.5;
            float2 q = center + float2(x, y) * spacing + jitter * 0.5 * spacing;
            float2 line = lines.sample(border, q).rg;
            float3 c = photo.sample(border, q).rgb;
            float value = sqrt(max(0.0, dot(c, luma)));
            // A spur in the matte may be opaque along its entire length.
            // Count the interior that survives sampling across both axes.
            float h = min(lines.sample(border, q + d).g, lines.sample(border, q - d).g);
            float v = min(lines.sample(border, q + d.yx).g, lines.sample(border, q - d.yx).g);
            float interior = min(line.y, min(h, v));
            core += smoothstep(.70, .98, interior);
            soft += smoothstep(.23, .64, interior);
            ridges += smoothstep(.025, .08, line.x);
            texture += smoothstep(.015, .05, line.x) * (1.0 - smoothstep(.06, .13, line.x));
            curls += smoothstep(.035, .12, line.x) * smoothstep(.003, .07, line.y)
                * (1.0 - smoothstep(.48, .93, line.y));
            float falloff = exp2(-0.027 * float(x*x + y*y));
            // Require a cluster of fine structure inside the presenter.
            // Smooth fingers and single silhouette steps have no such ridges.
            float detail = falloff * smoothstep(.025, .11, line.x);
            structure += detail * smoothstep(.01, .24, line.y);
            // Fine curls may have only fractional coverage throughout the
            // patch. Count repeated ridges coincident with weak matte signal.
            filaments += detail * smoothstep(.002, .045, line.y);
            body += falloff * falloff * falloff * smoothstep(.32, .8, line.y) * (1.0 - smoothstep(.31, .64, value));
            // Downweight dark strands that the matte marked as background.
            float w = falloff * (1.0 - smoothstep(.04, .65, line.y))
                * (1.0 - smoothstep(.015, .09, line.x)) * exp2(13.0 * (value - .63));
            wall += float4(c, 1.0) * w;
            weightedLuma += w * value;
        }
    }
    float3 color = wall.rgb / max(wall.a, .001);
    float mean = weightedLuma / max(wall.a, .001);
    float variance = max(0.0, dot(color, luma) - mean * mean);
    // Anchor the solve to textured hair inside the matte. Thin lines
    // entirely on a shelf or a utensil cannot establish their own support.
    float lock = smoothstep(.04, .65, structure) * smoothstep(.12, 1.3, body);
    float wisps = smoothstep(1.0, 3.5, filaments) * smoothstep(.045, .48, structure);
    float confidence = head * max(lock, wisps)
        * smoothstep(.25, 2.0, wall.a) * smoothstep(.37, .58, mean)
        * (1.0 - smoothstep(.0018, .006, variance));
    // Filter the wall estimate, never the foreground. A strand can move
    // across the sensor or disappear without leaving its old pixels behind.
    float4 prior = previous.sample(border, float2(p) + .5);
    float3 old = prior.rgb / max(prior.a, .001);
    float3 delta = color - old;
    float agreement = 1.0 - smoothstep(.006, .055, dot(delta, delta));
    float keep = agreement * smoothstep(.05, .45, prior.a);
    color = mix(color, old, .82 * keep);
    // Once the matte loses the whole lock, only individual matching
    // strands may persist. A wall match alone cannot identify new hair.
    float anchor = smoothstep(.0, .12, structure);
    confidence = max(confidence, min(head, .96 * prior.a * agreement * anchor));
    // A different surface can enter the patch while the old wall is
    // still visible. Reject broad, uncovered areas that disagree with
    // the wall, even if history would otherwise keep it alive.
    if (confidence > .001) {
        float blocked = 0, nearby = 0;
        float3 reference = sqrt(max(color, float3(0)));
        for (int j = -5; j <= 5; j++) {
            for (int i = -5; i <= 5; i++) {
                float2 q = center + float2(i, j) * spacing;
                float2 line = lines.sample(border, q).rg;
                float3 camera = sqrt(max(photo.sample(border, q).rgb, float3(0)));
                float exposed = 1.0 - smoothstep(.005, .12, line.g);
                // A crossing can defeat the wide ridge detector on both
                // axes. Only flat, dark surfaces should veto the entire tile.
                float narrow = max(flank(photo, q, float2(2, 0)), flank(photo, q, float2(0, 2)));
                float flat = 1.0 - smoothstep(.01, .06, max(line.r, narrow - L(photo, q)));
                float obstruction = exposed * flat * smoothstep(.09, .19, high(abs(camera - reference)));
                if (max(abs(i), abs(j)) <= 3) blocked += obstruction;
                nearby += obstruction;
            }
        }
        // The edge of a large object can graze an otherwise clear patch.
        // Check the wider field before accepting fractional matte support.
        confidence *= (1.0 - smoothstep(.6, 3.0, blocked)) * (1.0 - smoothstep(4.0, 9.0, nearby));
    }
    // A moving head can have only soft coverage. Fine curls can have
    // almost no coverage but many distinct ridges in the camera image.
    float broad = smoothstep(40.0, 64.0, soft) * (1.0 - smoothstep(4.0, 12.0, curls));
    float dense = max(smoothstep(21.0, 46.0, core), broad);
    float fine = max(smoothstep(11.0, 22.0, curls), smoothstep(19.0, 32.0, texture));
    // Count camera ridges independently of the matte. A single
    // window joint can look like a strong strand against a bright wall.
    // An isolated curl can also have few ridges. Accept it when the
    // ridges that touch the matte have strong coverage on average.
    float coverage = structure / max(filaments, 1.0);
    float strandGroup = max(smoothstep(12.0, 26.0, ridges), smoothstep(.60, .93, coverage));
    float localSupport = mix(1.0, max(dense, fine * strandGroup), head);
    confidence *= strandGroup;
    support.write(float4(localSupport, smoothstep(24.0, 40.0, ridges) * head, 0, 0), p);
    backdrop.write(float4(color, 1.0) * confidence, p);
}

// A straight joint has a narrow trough at the same coordinate along
// its length. Counting peaks on adjacent strands also erases curved tips.
// Measure continuous runs in either direction, including ends of a seam.
float straightSeam(Tex lines, Tex photo, float2 q) {
    float best = 0;
    // Span the same visible length at 1080p and 4K. A short arc can be
    // perfectly vertical for twenty sensor pixels at the higher resolution.
    float stride = clamp(float(photo.get_width()) / 960.0, 2.0, 4.0);
    for (int k = 0; k < 2; k++) {
        float2 axis = k == 0 ? float2(0, 1) : float2(1, 0);
        float2 side = axis.yx;
        float bestRun = 0, run = 0, wideRun = 0;
        for (int i = -11; i <= 11; i++) {
            float2 p = q + axis * (stride * float(i));
            float center = L(photo, p);
            float flanks = flank(photo, p, 3.0 * side);
            float adjacent = min(flank(photo, p, side), flank(photo, p, 2.0 * side));
            float sideAlpha = max(ridgeAt(lines, p - 4 * side).g, ridgeAt(lines, p + 4 * side).g);
            float exposed = 1.0 - smoothstep(.17, .48, min(sideAlpha, ridgeAt(lines, p).g));
            run = (run + 1.0) * exposed * smoothstep(.012, .032, flanks - center);
            // Suppress both edges of a wider joint only when the trough
            // continues farther than a locally straight section of a curl.
            wideRun = (wideRun + 1.0) * exposed * smoothstep(.035, .075, flank(photo, p, 5.0 * side) - adjacent);
            bestRun = max(bestRun, max(run, wideRun - 3.0));
        }
        best = max(best, smoothstep(7.0, 9.0, bestRun));
    }
    return best;
}

float4 resolveHair(float4 subject, Tex photo, Tex lines, float2 q, float2 line, float4 backdrop) {
    float3 luma = float3(.2126, .7152, .0722);
    float3 c = rgbAt(photo, q);
    float3 wall = backdrop.rgb / backdrop.a;
    float y = dot(c, luma), bg = dot(wall, luma);
    // Keep the observed detail in dense strands. In transparent strands
    // estimate the transmitted wall light instead of multiplying by alpha again.
    float transmission = clamp((y - .018) / max(bg - .018, .04), 0.0, 1.0);
    float coverage = 1.0 - transmission;
    float3 pigment = clamp(c - wall * transmission, float3(0), float3(coverage));
    // At crossings both flanks can be hair. Estimate absorption against
    // the local wall even as the matte drops to zero between strands.
    float absorption = smoothstep(.012, .055, sqrt(bg) - sqrt(max(y, 0.0)));
    // A solid object beside a curl also absorbs light. Require nearby
    // fine texture before extending the solve past an isolated ridge.
    float texture = 0;
    for (int j = -1; j <= 1; j++)
        for (int i = -1; i <= 1; i++)
            texture += min(.14, ridgeAt(lines, q + float2(i, j) * 3.5).r);
    float cluster = smoothstep(.015, .105, texture);
    float ridge = smoothstep(.004, .023, line.r);
    float support = max(absorption, smoothstep(.0, .12, line.g));
    float patch = smoothstep(.01, .20, backdrop.a);
    float confidence = patch * max(ridge, cluster * support) * (1.0 - smoothstep(.87, .995, line.g));
    return mix(subject, float4(pigment, coverage), confidence);
}

// Fit premultiplied foreground and opacity to camera brightness, with
// the current camera sample at delta zero. A plain average would mix a
// dark strand with its lighter neighbors on every pass through history.
struct HairFit {
    float4 sum;
    float4 product;
    float2 moments;
    float mass;
};

void addHairSample(thread HairFit &fit, float4 value, float delta, float weight) {
    fit.sum += weight * value;
    fit.product += weight * delta * value;
    fit.moments += weight * float2(delta, delta * delta);
    fit.mass += weight;
}

float4 fitHair(HairFit fit, float noise, float gain) {
    float mass = max(fit.mass, .001);
    float4 mean = fit.sum / mass;
    float2 moments = fit.moments / mass;
    float4 covariance = fit.product / mass - mean * moments.x;
    float variance = max(0.0, moments.y - moments.x * moments.x);
    float4 value = saturate(mean - covariance * (gain * moments.x / (noise + variance)));
    value.rgb = min(value.rgb, value.a);
    return value;
}

inline bool loadHairSample(device const HairSample *buf, int4 rect, int2 p, uint expectFrame, thread HairSample &out) {
    int2 rel = p - rect.xy;
    if (rel.x < 0 || rel.y < 0 || rel.x >= rect.z || rel.y >= rect.w) return false;
    HairSample s = buf[uint(rel.y) * uint(rect.z) + uint(rel.x)];
    if (s.frame != expectFrame) return false;
    out = s;
    return true;
}

// Match observed strands before compositing the new room. Marginalize over
// small displacements: a single winning sample can jump between two curls.
// Hair reconstruction and temporal blending follow boundary's optical solve.
// Remove remaining old-wall light only when a smooth head edge
// supplies clear foreground and background samples on its normal.
float4 removeScalpRim(float4 subject, Tex photo, SampledTex alpha, float2 q, float3 room,
                      float2 offset, float ridge, float rim, float seam) {
    if (offset.y < .18 || offset.y > 1.35 || abs(offset.x) > .94 ||
        ridge > .065 || rim > 0 || seam > .05 || subject.a <= 0) return subject;
    float a = at(alpha, q).r;
    if (a <= .42 || a >= .97) return subject;
    float2 dx = float2(5, 0), dy = float2(0, 5);
    float2 gradient = float2(at(alpha, q+dx).r - at(alpha, q-dx).r,
                            at(alpha, q+dy).r - at(alpha, q-dy).r);
    float strength = length(gradient);
    if (strength < .35) return subject;
    float2 n = gradient / strength;
    if (dot(n, normalize(-offset)) < .4) return subject;
    float2 margin = min(q, alpha.photoSize-q) - 22.0 * abs(n);
    if (min(margin.x, margin.y) < .5 ||
        at(alpha, q-7*n).r > .04 || at(alpha, q+7*n).r < .97 ||
        at(alpha, q+22*n).r < .97) return subject;

    float3 near = rgbAt(photo, q+5*n), inner = rgbAt(photo, q+7*n), core = rgbAt(photo, q+22*n);
    float3 own = (near + inner) * .5;
    if (high(abs(near-inner)) > .026) return subject;
    // The contour and deeper scalp may have very different exposure.
    // Compare chromaticity so shading alone does not veto the contour.
    float ownPeak = high(own), corePeak = high(core);
    float continuity = smoothstep(.012, .026, min(ownPeak, corePeak)) *
        (1.0 - smoothstep(.13, .28, high(abs(own / max(ownPeak, .001) - core / max(corePeak, .001)))));
    if (continuity <= 0) return subject;

    const float3 w = float3(.2126, .7152, .0722);
    float3 oldNear = rgbAt(photo, q-7*n), oldFar = rgbAt(photo, q-10*n);
    if (high(abs(oldNear-oldFar)) > .04) return subject;
    float3 photographedWall = (oldNear+oldFar) * .5;
    float wallY = dot(photographedWall, w);
    float ownY = max(dot(near, w), dot(inner, w)), roomY = dot(room, w);
    float3 camera = rgbAt(photo, q);
    float3 axis = photographedWall-own;
    float mixFraction = clamp(dot(camera-own, axis) / max(dot(axis, axis), .0001), 0.0, 1.0);
    float error = high(abs(camera-mix(own, photographedWall, mixFraction)));
    float trust = smoothstep(.035, .11, wallY-max(ownY, roomY))
        * smoothstep(.08, .28, mixFraction) * (1.0 - smoothstep(.91, .97, a))
        * (1.0 - smoothstep(.035, .09, error)) * continuity;
    float foreground = dot(subject.rgb, w);
    float excess = max(foreground + (1.0-subject.a) * roomY - max(ownY, roomY) - .002, 0.0);
    subject.rgb *= 1.0 - min(1.0, trust * excess / max(foreground, .0001));
    return subject;
}

void writeEdge(texture2d<float, access::write> output, device HairSample *samples,
               device const HairSample *previous,
               uint frame, int4 currRect, int4 prevRect,
               uint2 p, float4 subject, float3 room, Tex photo, SampledTex alpha, float2 line, float4 face,
               float support, float backdropConfidence, float textureSupport, float seam, float rim) {
    float2 q = float2(p) + .5;
    float2 offset = (q - face.xy) / max(face.zw, float2(1));
    if (face.z > 0 && abs(offset.x) < 1.35 && offset.y > -.65 && offset.y < 1.7) {
        float head = smoothstep(-.46, -.21, offset.y) * (1.0 - smoothstep(1.0, 1.35, abs(offset.x)))
            * (1.0 - smoothstep(1.35, 1.7, offset.y));
        // Trust an optical solve at a missing tip or beside the cheek.
        // An opaque spur above the temples still needs local support.
        float solved = smoothstep(.01, .2, backdropConfidence);
        float spur = smoothstep(.10, .38, offset.y) * smoothstep(.02, .25, line.g);
        float anchor = max(support, solved * (1.0 - spur));
        if (head > 0 && subject.a > 0) {
            float ridge = smoothstep(.015, .09, line.r) * smoothstep(.12, .56, line.g)
                * (1.0 - solved);
            float a = saturate(line.r / max(.06, L(photo, q) + line.r));
            float gain = head * ridge * max(0.0, a * (2.0 - a) - subject.a);
            subject += float4(.012, .012, .012, 1) * gain;
            subject *= anchor;
        }
        // Do not let coverage inherited from history count as a fresh detection.
        float4 observed = float4(sqrt(saturate(rgbAt(photo, q))), saturate(subject.a));
        // Save opaque and empty neighbors too, so the next frame can
        // match either side of a moving contour across a matte dropout.
        if ((line.g > 0 || line.r > .001 || subject.a > 0) && (line.g < .995 || anchor < 1.0)) {
            int2 size = int2(output.get_width(), output.get_height());
            int radius = clamp(int(round(size.x / 320.0)), 3, 7);
            // Fade the color tolerance continuously. A tiny amount of
            // coverage should behave like a missing matte sample.
            float strict = 1.0 - smoothstep(0.0, .035, subject.a);
            float tolerance = clamp(.11 * high(observed.rgb), .028, .065);
            HairFit fit = {};
            for (int y = -radius; y <= radius; y++) {
                for (int x = -radius; x <= radius; x++) {
                    // Keep consecutive taps near the strand. Space the
                    // outer taps farther apart for faster movement.
                    int2 shift = int2(x, y);
                    int2 displacement = 2 * shift - clamp(shift, int2(-3), int2(3));
                    int2 atPixel = int2(p) + displacement;
                    if (any(atPixel < 0) || any(atPixel >= size)) continue;
                    HairSample old;
                    if (!loadHairSample(previous, prevRect, atPixel, frame - 1, old)) continue;
                    float4 camera = float4(old.camera) / 255.0;
                    float3 delta = observed.rgb - camera.rgb;
                    float distance = float(x*x + y*y) / float(radius * radius);
                    float weight = exp2(-112.0 * dot(delta, delta) - 1.8 * distance);
                    // Accept exposure drift on the first missing frame.
                    // Subsequent dropouts require a closer camera match.
                    float limit = mix(.015, tolerance, smoothstep(.0, .08, camera.a));
                    weight *= 1.0 - strict * smoothstep(.5 * limit, limit, high(abs(delta)));
                    float4 prior = float4(old.subject) / 255.0;
                    float brightness = dot(delta, float3(.25, .5, .25));
                    addHairSample(fit, float4(prior.rgb * prior.rgb, prior.a), brightness, weight);
                }
            }
            float confidence = smoothstep(.001, .11, fit.mass);
            float4 prior = fitHair(fit, .00012, 1.0);
            float detail = smoothstep(.01, .07, line.r);
            float recovery = smoothstep(.01, .25, subject.a - prior.a) * detail;
            float keep = confidence * mix(.986, .95, recovery);
            // Keep a visible strand through a dropout. Release history
            // when the camera clears or an isolated spur loses support.
            float visible = max(smoothstep(0.0, .006, line.r), smoothstep(0.0, .04, line.g));
            float supported = mix(.94 * (1.0 - smoothstep(.25, .8, line.g)), 1.0, anchor);
            keep *= mix(1.0, visible * supported, smoothstep(0.0, .08, prior.a - subject.a));
            // An isolated background line may still match its own color
            // after the head moves away. Require neighboring texture to
            // carry unsupported strands across a prolonged dropout.
            float evidence = max(textureSupport, smoothstep(.0, .12, subject.a));
            keep *= mix(.88, 1.0, evidence);
            // Fade straight wall features that survive the camera match.
            keep *= 1.0 - .32 * seam * (1.0 - textureSupport);
            // Recover opaque coverage without feeding the photographed wall
            // back into history. At unit alpha the current optical composite
            // is the upper bound on the light a mixed camera pixel can supply.
            float3 recovered = min(rgbAt(photo, q), subject.rgb + (1.0 - subject.a) * room);
            subject = mix(subject, prior, keep);
            float opaque = smoothstep(.70, .995, line.g) * anchor;
            subject = mix(subject, float4(recovered, 1), opaque * .22);
        }
        // A matte flash can fill a stationary gap. Compare the camera
        // patch too: a moving lock can cross a pixel of the same color.
        // Save the unfiltered observation so a second frame confirms it.
        HairSample centerOld;
        if (subject.a > .35 && loadHairSample(previous, prevRect, int2(p), frame - 1, centerOld)) {
            float4 camera = float4(centerOld.camera) / 255.0;
            float4 prior = float4(centerOld.subject) / 255.0;
            float increase = subject.a - max(camera.a, prior.a);
            float change = high(abs(observed.rgb - camera.rgb));
            if (increase > .35 && change < .06) {
                int2 size = int2(output.get_width(), output.get_height());
                const int2 taps[] = {int2(-3, 0), int2(3, 0), int2(0, -3), int2(0, 3)};
                for (int i = 0; i < 4; i++) {
                    int2 atPixel = clamp(int2(p) + taps[i], int2(0), size - 1);
                    HairSample old;
                    if (!loadHairSample(previous, prevRect, atPixel, frame - 1, old)) continue;
                    float3 now = sqrt(saturate(rgbAt(photo, float2(atPixel) + .5)));
                    change = max(change, high(abs(now - float3(old.camera.rgb) / 255.0)));
                }
                float hold = smoothstep(.35, .75, increase) * (1.0 - smoothstep(.022, .06, change));
                subject = mix(subject, float4(prior.rgb * prior.rgb, prior.a), hold * head);
            }
        }
        float4 encoded = float4(sqrt(saturate(subject.rgb)), saturate(subject.a));
        int2 rel = int2(p) - currRect.xy;
        if (rel.x >= 0 && rel.y >= 0 && rel.x < currRect.z && rel.y < currRect.w) {
            samples[uint(rel.y) * uint(currRect.z) + uint(rel.x)] = HairSample{frame, uchar4(round(observed * 255.0)), uchar4(round(encoded * 255.0))};
        }
        // Restore small-scale contrast once, outside the history loop.
        float narrow = max(max(flank(photo, q, float2(3, 0)), flank(photo, q, float2(0, 3))),
                           max(flank(photo, q, float2(2, 2)), flank(photo, q, float2(2, -2)))) - L(photo, q);
        float relief = smoothstep(.003, .044, narrow) * smoothstep(.22, .76, subject.a)
            * head * (1.0 - smoothstep(.90, 1.0, line.g));
        float y = sqrt(max(0.0, dot(subject.rgb, float3(.2126, .7152, .0722))));
        float ratio = 1.0 - relief * min(.05, .63 * max(narrow, 0.0)) / max(.05, y);
        subject.rgb *= ratio * ratio;
        // Recover opacity only on narrow ridges still visible in the
        // filtered subject. Never feed the extra absorption into history.
        float boost = head * smoothstep(.02, .19, subject.a) * min(.25, max(narrow, 0.0) * 1.9);
        subject.a += (1.0 - subject.a) * boost;
    }
    // Keep only the missing coverage. A faint rim should neither bypass
    // the edge solve nor leave an opaque trail when the wearer turns.
    if (rim > subject.a) subject += float4(rgbAt(photo, q), 1) * (rim - subject.a);
    if (face.z > 0 && any(room > float3(0.0f)))
        subject = removeScalpRim(subject, photo, alpha, q, room, offset, line.r, rim, seam);
    output.write(subject, p);
}

// A thin glasses arm can look like a wall joint. Follow a dark ridge
// toward the temple, requiring contrast even inside the opaque face.
// Sample just the stroke, so the clear lens still shows the new room.
float templeRim(Tex photo, SampledTex matte, float2 q, float4 face) {
    float stepX = -sign(q.x - face.x) * clamp(face.z / 36.0, 2.0, 5.0);
    float2 across = float2(0, clamp(face.w / 42.0, 3.0, 7.0));
    float contrast = flank(photo, q, across) - L(photo, q);
    if (contrast < .10) return 0;
    float2 probe = q;
    for (int i = 0; i < 6; i++) {
        probe.x += stepX;
        float center = L(photo, probe);
        float above = L(photo, probe + float2(0, 1));
        float below = L(photo, probe - float2(0, 1));
        if (min(above, below) < center - .015) probe.y += above < below ? 1 : -1;
        float ridge = flank(photo, probe, across) - min(center, min(above, below));
        if (ridge < .065) return 0;
        if (at(matte, probe).r > .90 && i >= 1)
            return smoothstep(.10, .26, contrast) * smoothstep(.065, .16, ridge);
    }
    return 0;
}

// Compare a gain change and a neutral reflection on the same surface.
// The latter adds approximately the same offset to every channel.
float surfaceError(float3 current, float3 reference, float gainError) {
    float3 delta = current - reference;
    return min(gainError, .5 * (high(delta) + high(-delta)));
}

kernel void edges(Tex room [[texture(0)]], Tex photo [[texture(1)]], Tex alpha [[texture(2)]],
                  Tex hairBackdrop [[texture(13)]], Tex hairSupport [[texture(16)]],
                  Tex inner [[texture(3)]], Tex prior [[texture(14)]], Tex grain [[texture(15)]],
                  constant float4 *params [[buffer(9)]], Tex outer [[texture(4)]],
                  constant float4 &placement [[buffer(10)]], Tex history [[texture(6)]],
                  texture2d<float, access::write> output [[texture(7)]], Tex lines [[texture(8)]],
                  constant float4 &face [[buffer(14)]], device HairSample *samples [[buffer(15)]],
                  device const HairSample *previous [[buffer(17)]],
                  constant uint &frame [[buffer(16)]],
                  constant int4 &currHairRect [[buffer(18)]], constant int4 &prevHairRect [[buffer(19)]],
                  device const uint2 *tiles [[buffer(1)]], constant float4 &maskParams [[buffer(11)]],
                  uint2 tile [[threadgroup_position_in_grid]],
                  uint2 local [[thread_position_in_threadgroup]]) {
    uint2 p = tiles[tile.x] * 16 + local;
    if (p.x >= output.get_width() || p.y >= output.get_height())
        return;
    SampledTex photoS = makePhoto(photo);
    SampledTex alphaS = makeMask(alpha, photo, maskParams);
    float2 q = float2(p) + 0.5;
    float nativeA = at(alphaS, q).r;
    // A moving silhouette may temporarily include stationary room texture.
    // Verify the actual camera samples against the recorded empty room before
    // either edge reconstruction or the hair solver can promote those lines.
    float4 clear = at(history, q);
    float roomMatch = 0;
    float interiorChange = 0;
    float patchChange = 1;
    if (clear.a > .40 && (nativeA < .995 || clear.a > .55)) {
        float3 current = sqrt(max(rgbAt(photo, q), float3(0)));
        float3 empty = sqrt(max(clear.rgb / clear.a, float3(0)));
        float error = high(abs(current - empty));
        // A moving highlight can have nearly the wall's brightness. A change
        // in chromaticity inside a dense matte contradicts a stationary wall.
        // Project out brightness so a shadow alone cannot restore a gap.
        // A saturated wall can have one bright channel even in a blurred
        // gap. Require at least two bright channels before trusting the matte.
        float middle = max(min(empty.r, empty.g), min(max(empty.r, empty.g), empty.b));
        if (nativeA > .50 && nativeA < .995 && clear.a > .51 && error > .015 && high(empty) > .70 &&
            middle > .56 && high(current) > .58) {
            float gain = dot(current, empty) / max(.0001, dot(empty, empty));
            float chroma = high(abs(current - gain * empty));
            float around = min(min(at(alphaS, q + float2(4,0)).r, at(alphaS, q - float2(4,0)).r),
                               min(at(alphaS, q + float2(0,4)).r, at(alphaS, q - float2(0,4)).r));
            interiorChange = smoothstep(.50, .70, nativeA) * smoothstep(.36, .56, around)
                * smoothstep(.56, .68, middle) * smoothstep(.015, .030, error)
                * smoothstep(.012, .030, chroma) * smoothstep(.51, .72, clear.a)
                * smoothstep(.70, .80, high(empty)) * smoothstep(.58, .72, high(current));
        }
        // On coloured material, a small change in illumination can exceed
        // the absolute threshold even when the observed surface is the same.
        // Keep the existing neighbourhood check and require a verified sample.
        float colour = min(high(current) + high(-current), high(empty) + high(-empty));
        bool dense = nativeA >= .995;
        // A translucent finger can pick up the colour of the wall. Only
        // extend the reflection test into high-coverage regions.
        float coverage = smoothstep(.80, .90, nativeA);
        bool verifiedColour = clear.a > .55 && colour > .40 && error < mix(.18, .22, coverage);
        float colourMatch = 0;
        if (verifiedColour) {
            float gain = clamp(dot(current, empty) / max(.001, dot(empty, empty)), .8, 1.2);
            float residual = high(abs(current - gain * empty));
            float confidence = smoothstep(.40, .50, colour);
            float chromaError = mix(residual, surfaceError(current, empty, residual), coverage);
            colourMatch = coverage * confidence * (1.0 - smoothstep(.05, .10, chromaError));
            error = mix(error, min(error, chromaError), confidence);
        }
        if (error < .1 && (!dense || verifiedColour)) {
            float agreement = 0, texture = 0, changed = 0, surface = 0;
            const float2 offsets[4] = {float2(4, 0), float2(-4, 0), float2(0, 4), float2(0, -4)};
            for (int k = 0; k < 4; k++) {
                float2 pos = q + offsets[k];
                float4 old = at(history, pos);
                float3 now = sqrt(max(rgbAt(photo, pos), float3(0)));
                float3 ref = sqrt(max(old.rgb / max(old.a, .001), float3(0)));
                float difference = high(abs(now - ref));
                if (colourMatch > 0 && old.a > .51) {
                    float gain = clamp(dot(now, ref) / max(.001, dot(ref, ref)), .8, 1.2);
                    float residual = surfaceError(now, ref, high(abs(now - gain * ref)));
                    surface += 1.0 - smoothstep(.04, .10, max(residual, .4 * difference));
                }
                float match = step(.40, old.a) * (1.0 - smoothstep(.055, .11, difference));
                changed += step(.40, old.a) * smoothstep(.010, .020, difference);
                agreement += match;
                texture = max(texture, match * high(abs(ref - empty)));
            }
            // A flat surface with a small color change can be a blurred
            // finger. Trust weaker matches only for a shared texture.
            float soft = 1.0 - smoothstep(.50, .75, nativeA);
            float detail = smoothstep(.015, .065, texture);
            float tolerance = mix(.038, .10, max(detail, soft));
            float confidence = max(soft, smoothstep(.1, 1.75, agreement));
            roomMatch = (1.0 - smoothstep(tolerance * .68, tolerance, error)) * confidence;
            // A dense matte can still follow a moving background. Only
            // contradict it where the recorded patch agrees on several sides.
            float verified = colourMatch * smoothstep(1.5, 3.0, surface);
            roomMatch = dense ? verified : max(roomMatch, verified);
            patchChange = max(smoothstep(.01, .025, error), smoothstep(.5, 1.5, changed));
        }
    }
    // Low contrast makes foreground/background color separation unstable.
    // Keep the camera sample inside dense dark patches, unless the recorded
    // room still matches. Leave mixed edges and strand history to their solvers.
    float2 delta = q - face.xy;
    bool head = face.z > 0 && abs(delta.x) < 1.35 * face.z &&
                delta.y > -.65 * face.w && delta.y < 1.7 * face.w;
    float opaqueCore = 0;
    if (!head && nativeA > .70 && nativeA < .995 && patchChange > 0) {
        float3 camera = rgbAt(photo, q);
        float peak = high(camera);
        if (peak < .0625) {
            float core = min(min(at(alphaS, q + float2(4,0)).r, at(alphaS, q - float2(4,0)).r),
                             min(at(alphaS, q + float2(0,4)).r, at(alphaS, q - float2(0,4)).r));
            opaqueCore = smoothstep(.70, .86, min(core, nativeA)) * patchChange
                * (1.0 - smoothstep(.0324, .0625, peak));
            if (opaqueCore >= 1) {
                output.write(float4(camera, 1), p);
                return;
            }
        }
    }
    // A gap beside a moving silhouette can open where there was no
    // clear view at the center. Demand several consistent room samples
    // before discarding a partial pixel, with a tighter chroma test to
    // distinguish motion-blurred foreground from a similar background.
    bool weak = nativeA < .14;
    bool uncovered = nativeA < .95 && clear.a < .75;
    if ((weak || uncovered) && roomMatch < .25) {
        float3 current = sqrt(max(rgbAt(photo, q), float3(0)));
        float nearby = 0;
        int rings = uncovered ? 3 : 1;
        for (int r = 1; r <= rings; r++) {
            for (int y = -1; y <= 1; y++) {
                for (int x = -1; x <= 1; x++) {
                    if (x == 0 && y == 0) continue;
                    float4 old = at(history, q + float2(x, y) * (12.0 * r - 4.0));
                    if (old.a < .25) continue;
                    float3 delta = current - sqrt(max(old.rgb / old.a, float3(0)));
                    float chroma = high(delta) + high(-delta);
                    float error = max(high(abs(delta)), weak ? 0.0 : 1.45 * chroma);
                    nearby += 1.0 - smoothstep(.055, .115, error);
                }
            }
        }
        float weight = weak ? smoothstep(.5, 2.0, nearby) : smoothstep(.25, 1.6, nearby);
        roomMatch = max(roomMatch, weight * (1.0 - smoothstep(.80, .95, nativeA)));
    }
    // A loose strand is mostly wall, so it matches the empty room too. Fade
    // the match below instead of clearing the pixel here: the hair history
    // still has to see it, or the outline breaks into single-pixel steps.
    float2 here = ridgeAt(lines, q);
    float rim = 0;
    if (face.z > 0 && nativeA < .92 && abs(q.y - face.y) < .19 * face.w &&
        abs(q.x - face.x) > .34 * face.z && abs(q.x - face.x) < .73 * face.z &&
        (nativeA > .04 || clear.a > .51) && roomMatch < .1) {
        rim = templeRim(photo, alphaS, q, face);
    }
    // Pool nearby observations of the wall, not nearby foreground.
    // A gap between locks should not cut a moving strand into pieces.
    float2 cell = q / 8.0;
    float4 backdrop = hairBackdrop.sample(border, cell);
    float2 localSupport = hairSupport.sample(border, cell).rg;
    float support = localSupport.r;
    if (support < 1.0) {
        // Let a curl borrow support from neighboring textured patches.
        // An isolated object against a flat wall lacks that context.
        float spread = 0;
        float extent = clamp(float(photo.get_width()) / 384.0, 2.5, 8.0);
        for (int i = -1; i <= 1; i++) {
            for (int j = -1; j <= 1; j++) {
                spread += hairSupport.sample(border, cell + float2(i, j) * extent).g;
            }
        }
        support = max(support, smoothstep(.25, 1.2, spread));
    }
    if (nativeA < .995 && backdrop.a < .2 && here.r > .004) {
        float radius = clamp(float(photo.get_width()) / 960.0, 1.5, 4.0);
        float4 around = 0;
        for (int i = -1; i <= 1; i++) {
            for (int j = -1; j <= 1; j++) {
                if (i == 0 && j == 0) continue;
                around += hairBackdrop.sample(border, cell + float2(i, j) * radius);
            }
        }
        // Require the same wall to be visible across the strand before
        // borrowing coverage. Otherwise an adjacent object could leak in.
        if (around.a > .01) {
            float3 wall = sqrt(max(around.rgb / around.a, float3(0)));
            float mismatch = 1, blocked = 0;
            const float2 offsets[4] = {float2(5, 0), float2(0, 5), float2(4, 4), float2(4, -4)};
            for (int k = 0; k < 4; k++) {
                float2 d = offsets[k];
                float3 a = sqrt(max(rgbAt(photo, q + d), float3(0)));
                float3 b = sqrt(max(rgbAt(photo, q - d), float3(0)));
                float pairError = max(high(abs(a - wall)), high(abs(b - wall)));
                mismatch = min(mismatch, pairError);
                blocked += smoothstep(.12, .23, pairError);
            }
            float borrow = (1.0 - smoothstep(.035, .085, mismatch)) * (1.0 - smoothstep(.02, .2, backdrop.a));
            backdrop += around * (.16 * borrow * (1.0 - smoothstep(1.0, 3.0, blocked)));
        }
    }
    float seam = 0;
    if (backdrop.a > .001 && nativeA < .94) {
        float narrow = max(flank(photo, q, float2(2, 0)), flank(photo, q, float2(0, 2))) - L(photo, q);
        float contrast = max(here.r, narrow);
        if (contrast > .008)
            seam = straightSeam(lines, photo, q) * (1.0 - smoothstep(.78, .94, nativeA))
                * smoothstep(.008, .035, contrast);
    }
    if (nativeA == 0) {
        float4 hair = float4(0);
        if (backdrop.a > .001)
            hair = resolveHair(hair, photo, lines, q, here, backdrop);
        writeEdge(output, samples, previous, frame, currHairRect, prevHairRect, p, hair * (1.0 - seam) * (1.0 - roomMatch), float3(0), photo, alphaS, here, face,
                  support, backdrop.a, localSupport.g, seam, rim);
        return;
    }
    float v = 0;
    if (here.g > 0.01 && here.g < 0.80 && here.r > 0.21) {
        for (int k = 0; k < 8; k++) {
            float ang = float(k) * 0.78539816;
            v = max(v, follow(lines, q, float2(cos(ang), -sin(ang)), here.r));
        }
    }
    float4 traced = float4(float3(smoothstep(.21, .27, v) * (1 - smoothstep(.7, .8, here.g))), 1);
    // The generic line tracer also follows curved locks across small
    // gaps in the matte. Use the straight seam test on confirmed hair.
    traced.rgb *= 1.0 - smoothstep(.03, .45, backdrop.a);
    float2 placed = clamp(q * placement.xy + placement.zw, float2(.5),
                          float2(room.get_width(),room.get_height()) - .5);
    float2 seedCoord = q * float2(inner.get_width(), inner.get_height()) / float2(photo.get_width(), photo.get_height());
    float4 inSample = inner.sample(border, seedCoord);
    float4 outSample = outer.sample(border, seedCoord);
    float4 wideOut = (nativeA > 0.01f && nativeA < 0.985f && min(inSample.a, outSample.a) < 0.065f)
        ? widenSeed(outer, seedCoord, outSample, at(photoS, q).rgb)
        : outSample;
    float4 background = roomPixel(room, prior, grain, placed, params);
    float4 subject = boundary(background, photoS, alphaS,
                              inSample, outSample, wideOut, clear, traced, q);
    if (nativeA < .995 && backdrop.a > .001)
        subject = resolveHair(subject, photo, lines, q, here, backdrop);
    seam *= smoothstep(.001, .12, backdrop.a);
    subject *= (1.0 - seam) * (1.0 - roomMatch);
    if (interiorChange > 0 && subject.a < nativeA) {
        float3 premul = rgbAt(photo, q) - (1.0 - nativeA) * clear.rgb / clear.a;
        float4 restored = float4(clamp(premul, float3(0), float3(nativeA)), nativeA);
        subject = mix(subject, restored * (1.0 - seam), interiorChange);
    }
    if (opaqueCore > 0)
        subject = mix(subject, float4(rgbAt(photo, q), 1), opaqueCore);
    writeEdge(output, samples, previous, frame, currHairRect, prevHairRect, p, subject, background.rgb, photo, alphaS, here, face,
              support, backdrop.a, localSupport.g, seam, rim);
}

// When reducing the sensor image, integrate the fractional edge before
// compositing. Use the camera to preserve subpixel detail without pulling
// the room into the subject. The edge dispatch includes a full guard tile.
float4 sampleHairEdge(Tex subject, Tex photo, float2 c, float4 face, float scale) {
    float4 fg = subject.sample(border, c);
    if (face.z <= 0 || scale >= 1.0) return fg;
    float2 offset = (c - face.xy) / max(face.zw, float2(1));
    float head = smoothstep(-.46, -.21, offset.y) * (1.0 - smoothstep(1.0, 1.35, abs(offset.x)))
        * (1.0 - smoothstep(1.35, 1.7, offset.y));
    // The sensor pass has already resolved thin strokes around the temples.
    // A second broad hair fit here averages the rim with the clear lens.
    float temple = smoothstep(.26, .34, abs(offset.x))
        * (1.0 - smoothstep(.73, .81, abs(offset.x)))
        * (1.0 - smoothstep(.19, .25, abs(offset.y)));
    head *= 1.0 - temple;

    if (head <= 0) return fg;

    // Span the same patch with fewer bilinear taps. Leave one pixel
    // for interpolation inside the 16-pixel tile margin.
    float radius = min(2.5, sqrt(1.0 / scale - 1.0) * 2.6);
    float2 limit = float2(photo.get_width(), photo.get_height()) - .5;
    float center = L(photo, clamp(c, float2(.5), limit));
    HairFit fit = {};
    for (int j = -6; j <= 6; j++) {
        for (int i = -6; i <= 6; i++) {
            float2 tap = clamp(c + float2(i, j) * radius, float2(.5), limit);
            // Keep the broad footprint along a strand. Across a high
            // contrast boundary, prefer the side with similar brightness.
            float delta = L(photo, tap) - center;
            float weight = exp2(-.061 * float(i*i + j*j) - 14.0 * delta * delta);
            addHairSample(fit, subject.sample(border, tap), delta, weight);
        }
    }
    // A transient opaque pixel can still belong to a soft edge.
    // Use the neighborhood coverage to decide when to bypass the fit.
    float coverage = fit.sum.a / fit.mass;
    float blend = head * (1.0 - smoothstep(.60, .93, coverage));
    // Outside a lock, the backdrop dominates the fit. Regularize
    // sparse patches more strongly to suppress stray wall texture.
    float support = smoothstep(.08, .45, coverage);
    float4 edge = fitHair(fit, mix(.004, .0014, support), 1.03);
    // Restore strand contrast relative to local camera brightness.
    // A dark tip should transmit less of the new room as well.
    float contrast = fit.moments.x / fit.mass;
    float shade = clamp(contrast / max(.18, center + contrast), -.26, .48);
    // Require coverage both in the patch and at the fitted center
    // so an exposed wall joint gets little or no enhancement.
    float detail = smoothstep(.02, .32, coverage) * smoothstep(.025, .25, edge.a) * shade;
    edge.rgb *= 1.0 - detail;
    edge.a += (1.0 - edge.a) * max(0.0, detail);
    edge.rgb = min(edge.rgb, edge.a);
    // A dark sample can lie far outside the observed brightness range
    // in a mostly empty patch. Limit extrapolation there to avoid
    // copying isolated lines from the old wall into the new room.
    float ceiling = mix(1.3, 2.0, support) * coverage;
    edge *= min(1.0, ceiling / max(edge.a, .001));
    return mix(fg, edge, blend);
}

inline float3 placePixelRGB(Tex room, Tex subject, Tex photo, float4 face,
                            Tex front, Tex prior, Tex grain,
                            device const uint *tileFlags, uint4 placeDims,
                            constant float4 *params, float4 placement, uint2 p) {
    float2 q = float2(p) + 0.5f;
    float2 c = (q - placement.zw) / placement.xy;
    float2 camSize = float2(photo.get_width(), photo.get_height());
    uint2 tile = uint2(clamp(floor(c), float2(0.0f), camSize - 1.0f)) / 16u;
    uint tf = tileFlags[tile.y * placeDims.x + tile.x];
    float3 rgb;
    if (tf & 4u) {
        float4 fg = sampleHairEdge(subject, photo, c, face, abs(placement.x));
        rgb = fg.a >= 1.0f ? fg.rgb : (fg.rgb + (1.0f - fg.a) * roomPixel(room, prior, grain, q, params).rgb);
        // Strictly bright-gated optical light-wrap on solid silhouette edges (zero whenever surrounding room <= 0.72).
        float wrapMask = smoothstep(0.40f, 0.90f, fg.a);
        if (wrapMask > 0.0f) {
            const float2 wrapDirs[8] = {
                float2( 3.0f,  0.0f), float2(-3.0f,  0.0f), float2( 0.0f,  3.0f), float2( 0.0f, -3.0f),
                float2( 4.0f,  4.0f), float2(-4.0f,  4.0f), float2( 4.0f, -4.0f), float2(-4.0f, -4.0f)
            };
            const float wrapWeights[8] = {
                0.15f, 0.15f, 0.15f, 0.15f,
                0.10f, 0.10f, 0.10f, 0.10f
            };
            float2 invPlacement = float2(1.0f) / placement.xy;
            float3 wrapSum = float3(0.0f);
            for (int k = 0; k < 8; k++) {
                float3 rSample = room.sample(border, q + wrapDirs[k]).rgb;
                float3 bright = max(rSample - float3(0.72f), float3(0.0f));
                if (high(bright) > 0.0f) {
                    float2 subjOff = clamp(wrapDirs[k] * invPlacement, float2(-14.0f), float2(14.0f));
                    float openBg = clamp(1.0f - subject.sample(border, c + subjOff).a, 0.0f, 1.0f);
                    wrapSum += bright * (openBg * wrapWeights[k]);
                }
            }
            rgb += min(wrapSum * (0.26f * wrapMask), float3(0.08f));
        }
    } else if (tf & 2u) {
        rgb = photo.sample(border, c).rgb;
    } else {
        rgb = roomPixel(room, prior, grain, q, params).rgb;
    }
    if (placeDims.z == 0u) {
        float4 f = at(front, q);
        rgb = f.rgb + (1.0f - f.a) * rgb;
    }
    return rgb;
}

kernel void placeSubject(Tex room [[texture(0)]], Tex subject [[texture(1)]], Tex photo [[texture(2)]],
                         constant float4 &face [[buffer(14)]],
                         Tex front [[texture(5)]], Tex prior [[texture(14)]], Tex grain [[texture(15)]],
                         device const uint *tileFlags [[buffer(13)]], constant uint4 &placeDims [[buffer(6)]],
                         constant float4 *params [[buffer(9)]], constant float4 &placement [[buffer(10)]],
                         texture2d<float,access::write> output [[texture(7)]], uint2 p [[thread_position_in_grid]]) {
    if (p.x >= output.get_width() || p.y >= output.get_height()) return;
    float3 rgb = placePixelRGB(room, subject, photo, face, front, prior, grain,
                               tileFlags, placeDims, params, placement, p);
    output.write(encodeOutput(rgb), uint2(p.x, output.get_height() - 1 - p.y));
}

kernel void placeSubjectNV12(Tex room [[texture(0)]], Tex subject [[texture(1)]], Tex photo [[texture(2)]],
                             constant float4 &face [[buffer(14)]],
                             Tex front [[texture(5)]], Tex prior [[texture(14)]], Tex grain [[texture(15)]],
                             device const uint *tileFlags [[buffer(13)]], constant uint4 &placeDims [[buffer(6)]],
                             constant float4 *params [[buffer(9)]], constant float4 &placement [[buffer(10)]],
                             texture2d<float,access::write> outY [[texture(7)]],
                             texture2d<float,access::write> outCbCr [[texture(8)]],
                             uint2 p [[thread_position_in_grid]],
                             uint2 tid [[thread_position_in_threadgroup]]) {
    threadgroup float2 tgCbCr[16][16];
    uint w = outY.get_width(), h = outY.get_height();
    bool inBounds = p.x < w && p.y < h;
    if (inBounds) {
        float3 rgb = placePixelRGB(room, subject, photo, face, front, prior, grain,
                                   tileFlags, placeDims, params, placement, p);
        float3 c = encodeOutputRec709(rgb);
        float yPrime = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
        float yCode = clamp((16.0f + 219.0f * yPrime) / 255.0f, 16.0f / 255.0f, 235.0f / 255.0f);
        float cbCode = clamp((128.0f + 224.0f * ((c.b - yPrime) / 1.8556f)) / 255.0f, 16.0f / 255.0f, 240.0f / 255.0f);
        float crCode = clamp((128.0f + 224.0f * ((c.r - yPrime) / 1.5748f)) / 255.0f, 16.0f / 255.0f, 240.0f / 255.0f);
        outY.write(float4(yCode, 0.0f, 0.0f, 1.0f), uint2(p.x, h - 1u - p.y));
        tgCbCr[tid.y][tid.x] = float2(cbCode, crCode);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (inBounds && ((tid.x & 1u) == 0u) && ((tid.y & 1u) == 0u)) {
        float2 avg = 0.25f * (tgCbCr[tid.y][tid.x] + tgCbCr[tid.y][tid.x + 1u]
                            + tgCbCr[tid.y + 1u][tid.x] + tgCbCr[tid.y + 1u][tid.x + 1u]);
        outCbCr.write(float4(avg.x, avg.y, 0.0f, 1.0f), uint2(p.x >> 1u, (h - 1u - p.y) >> 1u));
    }
}
kernel void recordBackground(Tex photo [[texture(1)]], Tex alpha [[texture(2)]],
                             Tex past [[texture(6)]], texture2d<float, access::write> dst [[texture(7)]],
                             device const uint *flags [[buffer(3)]], device const uint *tileFlags [[buffer(13)]],
                             constant uint2 &dims [[buffer(6)]],
                             constant float4 &maskParams [[buffer(11)]],
                             uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;
    float2 q = float2(p) + 0.5f;
    float4 prev = at(past, q);
    float3 old = prev.rgb / max(prev.a, 0.001f);
    float age = max(0.0f, prev.a - 0.012f);
    int2 tile = int2(p / 16);
    uint tf = tileFlags[tile.y * dims.x + tile.x];
    bool covered = (tf & 16u) != 0u;
    if (!covered) {
        bool anyNear = false;
        int2 lo = max(tile - 1, int2(0)), hi = min(tile + 1, int2(dims) - 1);
        for (int ty = lo.y; ty <= hi.y && !anyNear; ty++)
            for (int tx = lo.x; tx <= hi.x; tx++)
                if (flags[ty * dims.x + tx] & 2u) { anyNear = true; break; }
        if (anyNear) {
            SampledTex alphaS = makeMask(alpha, photo, maskParams);
            // Over several clear observations, allow a newly revealed gap to
            // build its own reference before it is covered by a moving hand.
            if (prev.a <= .51f) {
                covered = sampleMaskBorder(alphaS, q).r >= .035f;
            } else if (sampleMaskBorder(alphaS, q).r >= 0.015f) {
                covered = true;
            } else {
                for (int dy = -4; dy <= 4 && !covered; dy++)
                    for (int dx = -4; dx <= 4; dx++)
                        if (dx * dx + dy * dy <= 16 && sampleMaskBorder(alphaS, q + float2(dx, dy)).r >= 0.015f) {
                            covered = true;
                            break;
                        }
            }
        }
    }
    if (!covered) {
        float3 cam = at(photo, q).rgb;
        float3 delta = abs(sqrt(max(cam, float3(0.0f))) - sqrt(max(old, float3(0.0f))));
        float agrees = step(max(max(delta.r, delta.g), delta.b), 0.06f) * step(0.49f, prev.a);
        // One missed moving finger must not replace a verified reference.
        if (prev.a <= .51f || agrees > 0.0f) {
            age = mix(0.5f, 1.0f, agrees);
            old = cam;
        }
    }
    dst.write(float4(old * age, age), p);
}
kernel void cameraSurface(Tex src [[texture(0)]], texture3d<float> cube [[texture(1)]],
    texture2d<float,access::write> dest [[texture(2)]],
    uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dest.get_width() || p.y >= dest.get_height()) return;
    constexpr sampler sampleCamera(coord::normalized,address::clamp_to_edge,filter::linear);
    float3 code = src.read(uint2(p.x,src.get_height()-1-p.y)).rgb;
    float n = cube.get_width();
    float3 v = cube.sample(sampleCamera,(code*(n-1)+0.5)/n).rgb;
    dest.write(float4(v,1),p);
}
kernel void cameraSurfaceSparse(Tex src [[texture(0)]], texture3d<float> cube [[texture(1)]],
    texture2d<float,access::write> dest [[texture(2)]],
    device const uint *tileFlags [[buffer(13)]], constant uint2 &dims [[buffer(6)]],
    uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dest.get_width() || p.y >= dest.get_height()) return;
    uint2 tile = p / 16u;
    if ((tileFlags[tile.y * dims.x + tile.x] & 0xAu) == 0u) return;
    constexpr sampler sampleCamera(coord::normalized,address::clamp_to_edge,filter::linear);
    float3 code = src.read(uint2(p.x,src.get_height()-1-p.y)).rgb;
    float n = cube.get_width();
    float3 v = cube.sample(sampleCamera,(code*(n-1)+0.5)/n).rgb;
    dest.write(float4(v,1),p);
}
// Pure-Metal matte stabilization (replaces 2 CIContext renders in MetalMatteHistory).
kernel void guideDown(Tex src [[texture(0)]], texture3d<float> cube [[texture(1)]],
                      texture2d<float, access::write> dst [[texture(2)]],
                      uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;
    constexpr sampler sampleCamera(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 dstSize = float2(dst.get_width(), dst.get_height());
    float2 srcSize = float2(src.get_width(), src.get_height());
    float2 scale = srcSize / dstSize;
    // y-up destination -> y-down source; 4-tap bilinear covers 3x downscale (1080p -> 360p) without aliasing.
    float2 center = float2(float(p.x) + 0.5f, dstSize.y - (float(p.y) + 0.5f)) * scale;
    float n = float(cube.get_width());
    float3 v;
    if (scale.x > 2.05f || scale.y > 2.05f) {
        float2 off = 0.25f * scale;
        float3 sum = float3(0.0f);
        for (int dy = -1; dy <= 1; dy += 2) {
            for (int dx = -1; dx <= 1; dx += 2) {
                float3 code = src.sample(border, center + float2(float(dx) * off.x, float(dy) * off.y)).rgb;
                sum += cube.sample(sampleCamera, (code * (n - 1.0f) + 0.5f) / n).rgb;
            }
        }
        v = sum * 0.25f;
    } else {
        float3 code = src.sample(border, center).rgb;
        v = cube.sample(sampleCamera, (code * (n - 1.0f) + 0.5f) / n).rgb;
    }
    dst.write(float4(v, 1.0f), p);
}
kernel void guideBlur(Tex src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                      constant uint &axis [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;
    // Separable Gaussian sigma=1.0 at 640x360 (= sigma=2.0 at 1280x720), 5 bilinear-folded taps.
    constexpr float w0 = 0.39894228f, w1 = 0.24197072f, w2 = 0.05399097f, w3 = 0.00443185f;
    constexpr float w12 = w1 + w2;
    constexpr float off12 = (w1 + 2.0f * w2) / w12;
    constexpr float invSum = 1.0f / (w0 + 2.0f * (w12 + w3));
    float2 q = float2(p) + 0.5f;
    float2 d = axis ? float2(0.0f, 1.0f) : float2(1.0f, 0.0f);
    d *= max(1.0f, float(dst.get_height()) / 360.0f);
    float4 c = src.sample(border, q) * w0
             + (src.sample(border, q - off12 * d) + src.sample(border, q + off12 * d)) * w12
             + (src.sample(border, q - 3.0f * d) + src.sample(border, q + 3.0f * d)) * w3;
    dst.write(float4(c.rgb * invSum, 1.0f), p);
}
inline float flowLuma(Tex t, float2 q) {
    float3 rgb = max(t.sample(border, q).rgb, float3(0.0f));
    return sqrt(max(0.0f, dot(rgb, float3(0.2126f, 0.7152f, 0.0722f))));
}
// Regularized 2-iteration Lucas-Kanade optical flow at 160x90 over the 640x360 motion guides.
// Outputs normalized y-up UV displacement v such that prevGuide(uv - v) ~= nowGuide(uv).
kernel void estimateFlowKernel(Tex nowGuide [[texture(0)]], Tex prevGuide [[texture(1)]],
                               texture2d<float, access::write> flowOut [[texture(2)]],
                               uint2 p [[thread_position_in_grid]]) {
    if (p.x >= flowOut.get_width() || p.y >= flowOut.get_height()) return;
    float2 gSize = float2(nowGuide.get_width(), nowGuide.get_height());
    float scale = max(1.0f, gSize.y / 360.0f);
    float2 fSize = float2(flowOut.get_width(), flowOut.get_height());
    float2 center = (float2(p) + 0.5f) * (gSize / fSize);

    // Early out on static regions to guarantee zero drift when subject is still.
    float diffSum = 0.0f;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float2 q = center + float2(float(dx), float(dy)) * (2.0f * scale);
            diffSum += abs(flowLuma(nowGuide, q) - flowLuma(prevGuide, q));
        }
    }
    if (diffSum < 0.055f) {
        flowOut.write(float4(0.0f), p);
        return;
    }

    float2 v = float2(0.0f);
    for (int iter = 0; iter < 2; iter++) {
        float sxx = 0.0f, syy = 0.0f, sxy = 0.0f, sxt = 0.0f, syt = 0.0f;
        for (int dy = -2; dy <= 2; dy++) {
            for (int dx = -2; dx <= 2; dx++) {
                float2 q = center + float2(float(dx), float(dy)) * (2.0f * scale);
                float2 qp = q - v;
                float iNow = flowLuma(nowGuide, q);
                float iPrev = flowLuma(prevGuide, qp);
                float ix = (flowLuma(prevGuide, qp + float2(1.5f, 0.0f)) - flowLuma(prevGuide, qp - float2(1.5f, 0.0f))) / 3.0f;
                float iy = (flowLuma(prevGuide, qp + float2(0.0f, 1.5f)) - flowLuma(prevGuide, qp - float2(0.0f, 1.5f))) / 3.0f;
                float it = iNow - iPrev;
                sxx += ix * ix;
                syy += iy * iy;
                sxy += ix * iy;
                sxt += ix * (-it);
                syt += iy * (-it);
            }
        }
        float reg = 0.0045f;
        float a = sxx + reg, b = sxy, c = syy + reg;
        float det = a * c - b * b;
        if (det > 1e-6f) {
            float2 dv = float2(c * sxt - b * syt, a * syt - b * sxt) / det;
            float mag = length(dv);
            if (mag > 8.0f * scale) dv *= (8.0f * scale / mag);
            v = clamp(v + dv, float2(-20.0f * scale), float2(20.0f * scale));
        }
    }
    flowOut.write(float4(v / gSize, 0.0f, 0.0f), p);
}
// Warp or orient the 512x512 rescue mask into y-up space using the 160x90 flow field.
// flags bit 0: flip source Y (fresh y-down CPU rescue mask); bit 1: apply backward flow warp.
kernel void warpRescueKernel(Tex srcRescue [[texture(0)]], Tex flowTex [[texture(1)]],
                             texture2d<float, access::write> dstRescue [[texture(2)]],
                             constant uint &flags [[buffer(0)]],
                             uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dstRescue.get_width() || p.y >= dstRescue.get_height()) return;
    float2 dstSize = float2(dstRescue.get_width(), dstRescue.get_height());
    float2 uv = (float2(p) + 0.5f) / dstSize;
    float2 srcUV = uv;
    if ((flags & 2u) != 0u) {
        float2 flowUV = flowTex.sample(border, uv * float2(flowTex.get_width(), flowTex.get_height())).rg;
        srcUV = clamp(uv - flowUV, float2(0.0f), float2(1.0f));
    }
    if ((flags & 1u) != 0u) {
        srcUV.y = 1.0f - srcUV.y;
    }
    float r = srcRescue.sample(border, srcUV * float2(srcRescue.get_width(), srcRescue.get_height())).r;
    dstRescue.write(float4(r, 0.0f, 0.0f, 1.0f), p);
}
kernel void steadyMatteKernel(Tex rawMask [[texture(0)]], Tex prevMatte [[texture(1)]],
                              Tex nowGuide [[texture(2)]], Tex prevGuide [[texture(3)]],
                              texture2d<float, access::write> dst [[texture(4)]],
                              Tex rescueMask [[texture(5)]],
                              Tex camTex [[texture(6)]],
                              constant uint &flags [[buffer(0)]],
                              uint2 p [[thread_position_in_grid]]) {
    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;
    float2 dstSize = float2(dst.get_width(), dst.get_height());
    float2 q = float2(p) + 0.5f;
    // Vision OneComponent8 rawMask is y-down; destination is y-up.
    float2 mq = float2(q.x, dstSize.y - q.y) * float2(rawMask.get_width(), rawMask.get_height()) / dstSize;
    float rawM = rawMask.sample(border, mq).r;
    float m = rawM;
    bool hasRescue = (flags & 4u) != 0u;
    if (hasRescue) {
        bool rescueYUp = (flags & 2u) != 0u;
        float2 rSize = float2(rescueMask.get_width(), rescueMask.get_height());
        float2 rq = float2(q.x, rescueYUp ? q.y : (dstSize.y - q.y)) * rSize / dstSize;
        float r = rescueMask.sample(border, rq).r;
        // Strict Rule 4 guarantee: when rescue == 0, never touch rawM (0 pixels changed on hands/hair).
        if (r >= 0.995f) {
            m = max(rawM, 1.0f);
        } else if (r > 0.004f) {
            if (rawM >= 0.95f) {
                m = max(rawM, r);
            } else {
                // Full-res 5x5 joint-bilateral RGB edge snap strictly on the narrow rescue boundary.
                float2 camSize = float2(camTex.get_width(), camTex.get_height());
                float2 cq = float2(q.x, dstSize.y - q.y) * camSize / dstSize;
                float3 c0 = camTex.sample(border, cq).rgb;
                float stepPx = 2.0f * max(1.0f, dstSize.y / 720.0f);
                float2 stepC = stepPx * camSize / dstSize;
                float2 stepR = stepPx * rSize / dstSize;
                float ySign = rescueYUp ? -1.0f : 1.0f;
                float sumR = 0.0f, sumW = 0.0f;
                for (int dy = -2; dy <= 2; dy++) {
                    for (int dx = -2; dx <= 2; dx++) {
                        float2 off = float2(float(dx), float(dy));
                        float3 ci = camTex.sample(border, cq + off * stepC).rgb;
                        float ri = rescueMask.sample(border, rq + float2(off.x, off.y * ySign) * stepR).r;
                        float dc = dot(ci - c0, ci - c0);
                        float w = exp(-dc * 118.0f - float(dx * dx + dy * dy) * 0.125f);
                        sumR += w * ri;
                        sumW += w;
                    }
                }
                float rSnap = smoothstep(0.30f, 0.70f, sumR / max(sumW, 1e-5f));
                m = max(rawM, rSnap);
            }
        }
    }
    float v = m;
    if ((flags & 1u) != 0u) {
        float prev = prevMatte.sample(border, q).r;
        float2 gq = q * 0.5f;
        float3 f = nowGuide.sample(border, gq).rgb;
        float3 g = prevGuide.sample(border, gq).rgb;
        float d = length(f - g);
        float clear = (m < prev) ? (1.0f - smoothstep(0.005f, 0.03f, m)) : 0.0f;
        float k = max(max(smoothstep(0.012f, 0.05f, d), smoothstep(0.12f, 0.35f, abs(m - prev))), clear);
        v = mix(mix(prev, m, 0.3f), m, k);
    }
    dst.write(float4(v, v, v, 1.0f), p);
}
"""
}
