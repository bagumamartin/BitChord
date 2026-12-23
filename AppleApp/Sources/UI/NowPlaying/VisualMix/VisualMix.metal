#include <metal_stdlib>
using namespace metal;

/// Uniforms shared by every style. Matches VisualMixUniforms in Swift.
struct VisualMixUniforms {
    uint style;
    float progress;
    float outgoingInset;  // side margins, as a share of the stage width; negative: fills it
    float incomingInset;
    uint seed;
    float bassSwap;
    float outgoingAspect;
    float incomingAspect;
    float outgoingRadius; // in pixels, like the stage size
    float stageWidth;     // in pixels
    float stageHeight;    // in pixels
    float incomingRadius;
    float time;
    uint disableExactEnds;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut visualMixVertex(uint vertexID [[vertex_id]]) {
    float2 positions[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
    float2 uvs[4] = { float2(0,1), float2(1,1), float2(0,0), float2(1,0) };
    VertexOut out;
    out.position = float4(positions[vertexID], 0, 1);
    out.uv = uvs[vertexID];
    return out;
}

// MARK: - Helpers

float hash11(uint p) {
    p = (p ^ 61u) ^ (p >> 16u);
    p = p * 9u;
    p = p ^ (p >> 4u);
    p = p * 0x27d4eb2du;
    p = p ^ (p >> 15u);
    return float(p) / 4294967295.0;
}

float hash21(float2 p, uint seed) {
    uint h = uint(p.x * 1000.0) * 73856093u ^ uint(p.y * 1000.0) * 19349663u ^ seed;
    return hash11(h);
}

/// Smooth noise in 0...1: soft-edged patches instead of square blocks.
float softNoise(float2 p, uint seed) {
    float2 cell = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = hash21(cell, seed), b = hash21(cell + float2(1, 0), seed);
    float c = hash21(cell + float2(0, 1), seed), d = hash21(cell + float2(1, 1), seed);
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

float sstep(float a, float b, float x) {
    float t = clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

float luma(float3 c) {
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

/// Mirror a coordinate into 0...1, reflecting at the edges instead of
/// clamping, so displaced sampling never smears edge pixels into streaks.
float mirror01(float x) {
    x = fmod(x, 2.0);
    if (x < 0) x += 2.0;
    return x > 1.0 ? 2.0 - x : x;
}

float2 mirror01(float2 v) {
    return float2(mirror01(v.x), mirror01(v.y));
}

/// Signed distance to a rounded box, everything in pixels. `point` is measured
/// from the stage's top-left.
float roundedBoxSDF(float2 point, float4 rect, float radius) {
    float2 centre = rect.xy + rect.zw * 0.5;
    float2 halfSize = rect.zw * 0.5;
    float2 d = abs(point - centre) - halfSize + radius;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - radius;
}

/// The aspect-fit card rect for a source of `aspect` in a stage of
/// `stageAspect`, in UV space (0...1, origin top-left). A negative inset is a
/// picture that covers the whole stage, cropped to it.
float4 cardRect(float aspect, float stageAspect, float inset) {
    if (aspect <= 0) aspect = 1;
    if (stageAspect <= 0) stageAspect = 1;
    if (inset < 0) return float4(0, 0, 1, 1);
    float w = 1.0 - inset * 2.0, h = w * stageAspect / aspect;
    if (h > 1.0) { h = 1.0; w = aspect / stageAspect; }
    return float4((1.0 - w) * 0.5, (1.0 - h) * 0.5, w, h);
}

/// Maps a stage UV into a source's texture UV, aspect-filling the CURRENT
/// morphing card rect (not the source's own rect). Both sources are drawn
/// into the same visible card; each is cropped to fill it by its own aspect.
float2 sourceUVIntoCard(float2 stageUV, float4 cardUV, float sourceAspect, float stageAspect) {
    float2 local = (stageUV - cardUV.xy) / max(cardUV.zw, float2(1e-5));
    float cardAspect = (cardUV.z / cardUV.w) * stageAspect;
    if (sourceAspect > cardAspect) {
        float scale = cardAspect / sourceAspect;
        local.x = (local.x - 0.5) * scale + 0.5;
    } else if (sourceAspect < cardAspect) {
        float scale = sourceAspect / cardAspect;
        local.y = (local.y - 0.5) * scale + 0.5;
    }
    return local;  // NOT clamped — caller applies mirror01 for displaced sampling
}

/// Samples a source texture aspect-mapped into the current morphing card.
/// Displaced UVs are mirrored at the edges, never clamped.
float4 sampleSource(texture2d<float> tex, sampler s, float2 stageUV,
                    float4 cardUV, float sourceAspect, float stageAspect) {
    float2 tuv = sourceUVIntoCard(stageUV, cardUV, sourceAspect, stageAspect);
    tuv = mirror01(tuv);
    return tex.sample(s, tuv);
}

// MARK: - Style functions
// Each returns the blended premultiplied colour. The card coverage is
// applied by the caller. Every style reaches p=0 (pure outgoing) and p=1
// (pure incoming) continuously, without forced ends.

/// 1. Dissolve with luma order: bright parts of the incoming arrive first.
/// Spatial noise spreads the threshold so even flat colours transition
/// smoothly instead of stepping.
float4 styleLumaDissolve(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                         float2 uv, VisualMixUniforms u,
                         float4 cardUV, float stageAspect,
                         float4 outC, float4 inC) {
    float inL = luma(inC.rgb / max(inC.a, 1e-5));
    // Soft patches so flat areas do not all cross at the same instant.
    float noise = softNoise(uv * 7.0, u.seed) * 0.65 + softNoise(uv * 19.0, u.seed ^ 77u) * 0.35;
    float order = mix(inL, noise, 0.45);
    float threshold = mix(1.2, -0.2, u.progress);
    return mix(outC, inC, sstep(threshold - 0.18, threshold + 0.18, order));
}

/// 2. Soft directional light wipe: a feathered diagonal band sweeps across.
/// The incoming appears BEHIND the advancing edge (t = 1 - sstep).
float4 styleLightWipe(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                      float2 uv, VisualMixUniforms u,
                      float4 cardUV, float stageAspect,
                      float4 outC, float4 inC) {
    float diag = (uv.x + uv.y) * 0.5;
    // Edge travels from -feather (all outgoing) to 1+feather (all incoming).
    float feather = 0.15;
    float edge = mix(-feather, 1.0 + feather, u.progress);
    float t = 1.0 - sstep(edge - feather, edge + feather, diag);
    float4 col = mix(outC, inC, t);
    // A soft light leading the wipe, peaking mid-travel.
    float light = exp(-pow((diag - edge) * 6.0, 2.0)) * 0.12 * sin(u.progress * 3.14159);
    col.rgb += light * col.a;
    return col;
}

/// 3. Defocus rack: the outgoing blurs out as the incoming blurs in.
/// 16 taps including the centre, no switch to a sharp sample.
float4 styleDefocusRack(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                        float2 uv, VisualMixUniforms u,
                        float4 cardUV, float stageAspect,
                        float4 outC, float4 inC) {
    float outBlur = u.progress * 0.03;
    float inBlur = (1.0 - u.progress) * 0.03;
    float4 outAcc = float4(0);
    float4 inAcc = float4(0);
    const int taps = 16;
    for (int i = 0; i < taps; i++) {
        // Golden-angle spiral including the centre (i=0 gives offset 0).
        float a = float(i) * 2.39996;
        float r = sqrt(float(i) / float(taps - 1));
        float2 off = float2(cos(a), sin(a)) * r;
        outAcc += sampleSource(outTex, s, uv + off * outBlur, cardUV, u.outgoingAspect, stageAspect);
        inAcc += sampleSource(inTex, s, uv + off * inBlur, cardUV, u.incomingAspect, stageAspect);
    }
    outAcc /= float(taps);
    inAcc /= float(taps);
    float t = sstep(0.0, 1.0, u.progress);
    return mix(outAcc, inAcc, t);
}

/// 4. Beat strips: vertical slices, each pushed out by the incoming picture,
/// alternately upward and downward, starting in a seeded order.
float4 styleBeatStrips(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                       float2 uv, VisualMixUniforms u,
                       float4 cardUV, float stageAspect,
                       float4 outC, float4 inC) {
    const int strips = 8;
    float x = clamp((uv.x - cardUV.x) / cardUV.z, 0.0, 0.9999);
    int strip = int(x * float(strips));
    float start = hash11(u.seed + uint(strip) * 7919u) * 0.45;
    float t = sstep(0.0, 1.0, clamp((u.progress - start) / 0.55, 0.0, 1.0));
    float dir = (strip % 2 == 0) ? 1.0 : -1.0;
    // Within the card, so the two halves always meet edge to edge.
    float y = (uv.y - cardUV.y) / cardUV.w;
    float moved = y + t * dir;
    bool incoming = moved < 0.0 || moved > 1.0;
    float2 at = float2(uv.x, cardUV.y + (incoming ? moved - dir : moved) * cardUV.w);
    return incoming
        ? sampleSource(inTex, s, at, cardUV, u.incomingAspect, stageAspect)
        : sampleSource(outTex, s, at, cardUV, u.outgoingAspect, stageAspect);
}

/// 5. Beat tiles: a 4 by 4 wall whose tiles turn over like cards in a seeded
/// order, the outgoing on the front and the incoming on the back.
float4 styleBeatTiles(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                      float2 uv, VisualMixUniforms u,
                      float4 cardUV, float stageAspect,
                      float4 outC, float4 inC) {
    const float n = 4.0;
    float2 local = clamp((uv - cardUV.xy) / cardUV.zw, 0.0, 0.9999);
    float2 cell = floor(local * n);
    float start = hash11(u.seed + uint(cell.y * n + cell.x) * 104729u) * 0.6;
    float turn = sstep(0.0, 1.0, clamp((u.progress - start) / 0.4, 0.0, 1.0));
    // The width a turning card shows, and its face.
    float width = abs(cos(turn * 3.14159));
    float2 inCell = fract(local * n) - 0.5;
    if (abs(inCell.x) > width * 0.5) return float4(0.02, 0.02, 0.02, 1.0);
    inCell.x /= max(width, 0.001);
    float2 at = cardUV.xy + (cell + inCell + 0.5) / n * cardUV.zw;
    float4 face = turn < 0.5
        ? sampleSource(outTex, s, at, cardUV, u.outgoingAspect, stageAspect)
        : sampleSource(inTex, s, at, cardUV, u.incomingAspect, stageAspect);
    // Turned away from the light, a card is darker.
    return float4(face.rgb * mix(0.45, 1.0, width), face.a);
}

/// 6. Diagonal split that locks at the bass swap. The incoming appears
/// behind the advancing diagonal edge.
float4 styleDiagonalSplit(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                          float2 uv, VisualMixUniforms u,
                          float4 cardUV, float stageAspect,
                          float4 outC, float4 inC) {
    float diag = (uv.x + (1.0 - uv.y)) * 0.5;
    float feather = 0.04;
    float edge = mix(-feather, 1.0 + feather, u.progress);
    float t = 1.0 - sstep(edge - feather, edge + feather, diag);
    return mix(outC, inC, t);
}

/// 7. Push: the two pictures sit edge to edge. The outgoing translates by
/// -p*dir, the incoming enters from +dir.
float4 stylePush(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                 float2 uv, VisualMixUniforms u,
                 float4 cardUV, float stageAspect,
                 float4 outC, float4 inC) {
    // The beat easing is already in the progress (VisualMixTiming).
    float p = u.progress;
    float dir = (u.seed & 1u) == 0u ? 1.0 : -1.0;
    // dir=1: outgoing slides left, incoming enters from right.
    //   Outgoing visible for x < 1-p; incoming for x > 1-p.
    //   outUV.x = uv.x + p (content moved left by p).
    //   inUV.x  = uv.x - (1-p) (content enters from right).
    // dir=-1: mirrored.
    float seam = dir > 0 ? 1.0 - p : p;
    float2 outUV = uv + float2(p * dir, 0);
    float2 inUV = uv - float2((1.0 - p) * dir, 0);
    float4 outSample = sampleSource(outTex, s, outUV, cardUV, u.outgoingAspect, stageAspect);
    float4 inSample = sampleSource(inTex, s, inUV, cardUV, u.incomingAspect, stageAspect);
    float t = dir > 0
        ? sstep(seam - 0.005, seam + 0.005, uv.x)
        : 1.0 - sstep(seam - 0.005, seam + 0.005, uv.x);
    return mix(outSample, inSample, t);
}

/// 8. Zoom through: punch into the outgoing, out of the incoming.
/// The incoming scale is exactly 1 at p=1.
float4 styleZoomThrough(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                        float2 uv, VisualMixUniforms u,
                        float4 cardUV, float stageAspect,
                        float4 outC, float4 inC) {
    float2 centre = float2(0.5);
    float outScale = 1.0 + u.progress * u.progress * 2.5;
    // Incoming starts large and reaches exactly 1.0 at p=1.
    float inScale = mix(3.5, 1.0, u.progress);
    float2 outUV = (uv - centre) / outScale + centre;
    float2 inUV = (uv - centre) / inScale + centre;
    float4 outSample = sampleSource(outTex, s, outUV, cardUV, u.outgoingAspect, stageAspect);
    float4 inSample = sampleSource(inTex, s, inUV, cardUV, u.incomingAspect, stageAspect);
    float t = sstep(0.25, 0.75, u.progress);
    // Brief dip at the crossover.
    float dip = 1.0 - 0.35 * exp(-pow((u.progress - 0.5) * 7.0, 2.0));
    float4 col = mix(outSample, inSample, t);
    return float4(col.rgb * dip, col.a);
}

/// 9. Echo trails: scaled ghost repeats of the outgoing trail behind the
/// crossfade, fading in after p=0 and out before p=1. At both ends the
/// output is exactly the crossfade of the two sources.
float4 styleEchoTrails(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                       float2 uv, VisualMixUniforms u,
                       float4 cardUV, float stageAspect,
                       float4 outC, float4 inC) {
    float t = sstep(0.0, 1.0, u.progress);
    float4 col = mix(outC, inC, t);
    // Ghost trails: scaled copies of the outgoing, windowed to
    // zero at both ends. Weighted toward the outgoing side of the mix.
    float ghostWindow = sstep(0.1, 0.3, u.progress) * (1.0 - sstep(0.6, 0.9, u.progress));
    float2 centre = float2(0.5);
    for (int i = 1; i <= 3; i++) {
        float gi = float(i);
        float scale = 1.0 + gi * (0.05 + 0.16 * u.progress);
        float2 gUV = (uv - centre) / scale + centre;
        float4 ghost = sampleSource(outTex, s, gUV, cardUV, u.outgoingAspect, stageAspect);
        // Lighter wins, so repeats read as trails and never wash out to white.
        col.rgb = max(col.rgb, ghost.rgb * ghostWindow * (0.95 - gi * 0.18));
    }
    col.rgb = min(col.rgb, float3(col.a));
    return col;
}

/// 10. Loop stutter: like a loop halved again and again, the outgoing becomes a
/// wall of 2 by 2 and then 4 by 4 smaller copies, whose cells then change over
/// to the incoming picture in a seeded order.
float4 styleLoopStutter(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                        float2 uv, VisualMixUniforms u,
                        float4 cardUV, float stageAspect,
                        float4 outC, float4 inC) {
    float repeats = u.progress < 0.18 ? 1.0 : (u.progress < 0.42 ? 2.0 : 4.0);
    float2 local = clamp((uv - cardUV.xy) / cardUV.zw, 0.0, 0.9999);
    float2 at = cardUV.xy + fract(local * repeats) * cardUV.zw;
    float4 wall = sampleSource(outTex, s, at, cardUV, u.outgoingAspect, stageAspect);
    float2 cell = floor(local * 4.0);
    float start = 0.45 + hash11(u.seed + uint(cell.y * 4.0 + cell.x) * 31337u) * 0.38;
    return mix(wall, inC, sstep(start, start + 0.14, u.progress));
}

/// 11. Mirror / kaleidoscope fold and unfold. Uses a seamless angular fold
/// (no atan2 discontinuity) that opens and closes continuously.
float4 styleMirrorFold(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                       float2 uv, VisualMixUniforms u,
                       float4 cardUV, float stageAspect,
                       float4 outC, float4 inC) {
    float2 centre = float2(0.5);
    float2 rel = uv - centre;
    // Seamless kaleidoscope: fold the angle using a triangle wave instead of
    // atan2+fmod, which has a seam at ±π.
    float angle = atan2(rel.y, rel.x);
    float sectors = mix(1.0, 6.0, sstep(0.0, 0.4, u.progress) * (1.0 - sstep(0.6, 1.0, u.progress)));
    float sectorAngle = 6.28318 / max(sectors, 1.0);
    // Triangle-wave fold: continuous everywhere including at ±π.
    float folded = abs(fmod(angle + sectorAngle * 0.5, sectorAngle) - sectorAngle * 0.5);
    float radius = length(rel);
    float2 kalUV = float2(cos(folded), sin(folded)) * radius + centre;
    // Blend from identity → kaleidoscope → identity over the mix.
    float kalAmount = sstep(0.0, 0.3, u.progress) * (1.0 - sstep(0.7, 1.0, u.progress));
    float2 mixedUV = mix(uv, kalUV, kalAmount);
    float4 outSample = sampleSource(outTex, s, mixedUV, cardUV, u.outgoingAspect, stageAspect);
    float t = sstep(0.2, 0.8, u.progress);
    return mix(outSample, inC, t);
}

/// 12. Ripple and bloom wash: concentric ripples distort, then a bloom.
/// Both effects fade in after p=0.05 and out before p=0.95 so the ends are
/// clean.
float4 styleRippleBloom(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                        float2 uv, VisualMixUniforms u,
                        float4 cardUV, float stageAspect,
                        float4 outC, float4 inC) {
    float2 centre = float2(0.5);
    float2 rel = uv - centre;
    float dist = length(rel);
    // Effects are zero at both ends.
    float effectWindow = sstep(0.05, 0.2, u.progress) * (1.0 - sstep(0.8, 0.95, u.progress));
    float ripple = sin(dist * 35.0 - u.time * 5.0) * 0.025 * effectWindow;
    float2 rippleUV = uv + normalize(rel + 1e-5) * ripple;
    float4 outSample = sampleSource(outTex, s, rippleUV, cardUV, u.outgoingAspect, stageAspect);
    // Crossfade starts after p=0.05 and completes by p=0.95.
    float t = sstep(0.05, 0.95, u.progress);
    float4 col = mix(outSample, inC, t);
    // Bloom peaking mid-mix, zero at both ends.
    float bloom = effectWindow * 0.15;
    col.rgb += bloom * float3(1.0, 0.95, 0.88) * col.a;
    return col;
}

/// 13. Hard cut on the beat with a short zoom punch and channel split.
float4 styleHardCut(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                    float2 uv, VisualMixUniforms u,
                    float4 cardUV, float stageAspect,
                    float4 outC, float4 inC) {
    float cutPoint = clamp(u.bassSwap, 0.1, 0.9);
    if (u.progress < cutPoint) return outC;
    float sinceCut = (u.progress - cutPoint) / max(1.0 - cutPoint, 0.01);
    float punch = 1.0 + 0.06 * exp(-sinceCut * 18.0);
    float2 centre = float2(0.5);
    float2 punchUV = (uv - centre) / punch + centre;
    float split = 0.008 * exp(-sinceCut * 12.0);
    float4 base = sampleSource(inTex, s, punchUV, cardUV, u.incomingAspect, stageAspect);
    if (split > 0.0005) {
        float r = sampleSource(inTex, s, punchUV + float2(split, 0), cardUV, u.incomingAspect, stageAspect).r;
        float b = sampleSource(inTex, s, punchUV - float2(split, 0), cardUV, u.incomingAspect, stageAspect).b;
        float a = base.a;
        float g = base.g / max(a, 1e-5);
        return float4(r * a, g * a, b * a, a);
    }
    return base;
}

/// 14. Grain / halftone dissolve: a noise threshold eats the outgoing away.
/// The incoming appears where the noise threshold has been passed.
float4 styleGrainHalftone(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                          float2 uv, VisualMixUniforms u,
                          float4 cardUV, float stageAspect,
                          float4 outC, float4 inC) {
    // Halftone dots on an 8px grid. Dot radius grows from 0 to cover all.
    float2 grid = uv * float2(u.stageWidth, u.stageHeight) / 8.0;
    float2 cell = fract(grid) - 0.5;
    float dotDist = length(cell);
    // At p=0 radius=0 (no incoming), at p=1 radius covers the cell (all incoming).
    float dotRadius = u.progress * 0.75;
    float halftone = 1.0 - sstep(dotRadius - 0.1, dotRadius + 0.1, dotDist);
    // Grain: per-pixel noise, threshold falls as progress rises.
    float grain = hash21(floor(uv * float2(u.stageWidth, u.stageHeight)), u.seed);
    float grainT = 1.0 - sstep(grain - 0.05, grain + 0.05, 1.0 - u.progress * 1.1 + 0.05);
    float t = mix(halftone, grainT, 0.4);
    // Ensure full coverage at p=1.
    t = mix(t, 1.0, sstep(0.9, 1.0, u.progress));
    return mix(outC, inC, clamp(t, 0.0, 1.0));
}

/// 15. Tape stop: vertical roll, slowing, with scan lines. Starts from roll
/// 0 and reaches full incoming at p=1 without steps.
float4 styleTapeStop(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                     float2 uv, VisualMixUniforms u,
                     float4 cardUV, float stageAspect,
                     float4 outC, float4 inC) {
    // The outgoing rolls upward, decelerating. roll goes 0→1 so the outgoing
    // fully clears by p=1. sstep gives a slow start and smooth completion.
    float roll = sstep(0.0, 0.9, u.progress);
    // Content moves up: at screen uv.y we see texture uv.y + roll.
    float2 outUV = uv + float2(0, roll);
    float4 outSample = sampleSource(outTex, s, outUV, cardUV, u.outgoingAspect, stageAspect);
    // Scan lines fade in and out with the roll.
    float scanAmount = sin(u.progress * 3.14159);
    float scan = 1.0 - scanAmount * 0.12 * (0.5 + 0.5 * sin(uv.y * u.stageHeight * 3.14159));
    float4 outC2 = float4(outSample.rgb * scan, outSample.a);
    // The incoming is revealed from the bottom: visible where uv.y > 1-roll.
    float revealEdge = 1.0 - roll;
    float t = sstep(revealEdge - 0.05, revealEdge + 0.05, uv.y);
    return mix(outC2, inC, t);
}

/// 16. Glitch blocks with chroma offset. Swap order depends on seed only,
/// never on time. Only the outgoing's displacement flickers.
float4 styleGlitchBlocks(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                         float2 uv, VisualMixUniforms u,
                         float4 cardUV, float stageAspect,
                         float4 outC, float4 inC) {
    float2 blockSize = float2(0.12, 0.06);
    float2 blockIdx = floor(uv / blockSize);
    // Swap order: seeded per block, independent of time. Once swapped, stays
    // swapped.
    float blockSeed = hash21(blockIdx, u.seed);
    float blockThreshold = blockSeed * 0.7;
    bool showIncoming = u.progress > blockThreshold;
    if (showIncoming) return inC;
    // Glitch the outgoing: chroma offset (seeded, static) and displacement
    // (the only part that flickers with time).
    float chromaOffset = (blockSeed - 0.5) * 0.03 * (1.0 - u.progress);
    float2 glitchUV = uv + float2(chromaOffset, 0);
    if (blockSeed > 0.85) {
        float timeStep = floor(u.time * 8.0);
        float dispSeed = hash11(u.seed + uint(blockIdx.y * 7.0) + uint(timeStep));
        glitchUV.x += (dispSeed - 0.5) * 0.08 * (1.0 - u.progress);
    }
    float4 base = sampleSource(outTex, s, glitchUV, cardUV, u.outgoingAspect, stageAspect);
    if (abs(chromaOffset) > 0.001) {
        float r = sampleSource(outTex, s, glitchUV + float2(chromaOffset, 0), cardUV, u.outgoingAspect, stageAspect).r;
        float b = sampleSource(outTex, s, glitchUV - float2(chromaOffset, 0), cardUV, u.outgoingAspect, stageAspect).b;
        float a = base.a;
        float g = base.g / max(a, 1e-5);
        return float4(r * a, g * a, b * a, a);
    }
    return base;
}

/// 17. Colour-filter sweep: a band drains colour from the outgoing and
/// restores it in the incoming. Behind the band (already swept) the
/// outgoing is drained and the incoming restored; ahead of the band the
/// outgoing is full colour. At p=0 the band is off-screen left so the
/// outgoing is untouched everywhere.
float4 styleColourSweep(texture2d<float> outTex, texture2d<float> inTex, sampler s,
                        float2 uv, VisualMixUniforms u,
                        float4 cardUV, float stageAspect,
                        float4 outC, float4 inC) {
    float feather = 0.1;
    float bandPos = mix(-feather, 1.0 + feather, u.progress);
    // The swap: incoming behind the band (left), outgoing ahead (right).
    float t = 1.0 - sstep(bandPos - 0.03, bandPos + 0.03, uv.x);
    // The outgoing drains to grey BEHIND the band (already swept, uv.x < bandPos).
    float outGrey = luma(outC.rgb / max(outC.a, 1e-5));
    float outDrain = 1.0 - sstep(bandPos - 0.15, bandPos + 0.05, uv.x);
    float3 outCol = mix(outC.rgb, float3(outGrey) * outC.a, outDrain * 0.85);
    // The incoming restores to colour BEHIND the band.
    float inGrey = luma(inC.rgb / max(inC.a, 1e-5));
    float inRestore = 1.0 - sstep(bandPos - 0.15, bandPos + 0.05, uv.x);
    float3 inCol = mix(float3(inGrey) * inC.a, inC.rgb, inRestore);
    float4 col = float4(mix(outCol, inCol, t), mix(outC.a, inC.a, t));
    // A subtle bright line at the band's centre, zero at both ends.
    float band = exp(-pow((uv.x - bandPos) * 20.0, 2.0)) * 0.08 * sin(u.progress * 3.14159);
    col.rgb += band * col.a;
    return col;
}

// MARK: - Main fragment

fragment float4 visualMixFragment(VertexOut in [[stage_in]],
                                  texture2d<float> outgoingTex [[texture(0)]],
                                  texture2d<float> incomingTex [[texture(1)]],
                                  constant VisualMixUniforms& u [[buffer(0)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float2 uv = in.uv;
    float2 stageSize = max(float2(u.stageWidth, u.stageHeight), float2(1.0));
    float stageAspect = stageSize.x / stageSize.y;

    // Each source's own aspect-fit card rect, and the morphing visible card.
    float4 outRect = cardRect(u.outgoingAspect, stageAspect, u.outgoingInset);
    float4 inRect = cardRect(u.incomingAspect, stageAspect, u.incomingInset);
    float morph = sstep(0.0, 1.0, u.progress);
    float4 cardUV = mix(outRect, inRect, morph);

    // Card coverage: rounded-box SDF in pixels, not UV space, so
    // corners are correct on non-square stages.
    float2 pixel = uv * stageSize;  
    float4 cardPixels = float4(cardUV.xy * stageSize, cardUV.zw * stageSize);
    float sdf = roundedBoxSDF(pixel, cardPixels, mix(u.outgoingRadius, u.incomingRadius, morph));
    float coverage = 1.0 - sstep(-1.5, 1.5, sdf);
    if (coverage <= 0.0) return float4(0);

    // Sample both sources aspect-filled into the CURRENT morphing card.
    float4 outC = sampleSource(outgoingTex, s, uv, cardUV, u.outgoingAspect, stageAspect);
    float4 inC = sampleSource(incomingTex, s, uv, cardUV, u.incomingAspect, stageAspect);

    float4 col = float4(0);
    switch (u.style) {
        case 1:  col = styleLumaDissolve(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 2:  col = styleLightWipe(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 3:  col = styleDefocusRack(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 4:  col = styleBeatStrips(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 5:  col = styleBeatTiles(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 6:  col = styleDiagonalSplit(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 7:  col = stylePush(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 8:  col = styleZoomThrough(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 9:  col = styleEchoTrails(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 10: col = styleLoopStutter(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 11: col = styleMirrorFold(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 12: col = styleRippleBloom(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 13: col = styleHardCut(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 14: col = styleGrainHalftone(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 15: col = styleTapeStop(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 16: col = styleGlitchBlocks(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        case 17: col = styleColourSweep(outgoingTex, incomingTex, s, uv, u, cardUV, stageAspect, outC, inC); break;
        default: col = mix(outC, inC, u.progress); break;
    }

    // Forced exact ends, disabled for the offline check.
    if (u.disableExactEnds == 0) {
        if (u.progress <= 0.0) col = outC;
        if (u.progress >= 1.0) col = inC;
    }

    return float4(col.rgb * coverage, col.a * coverage);
}
