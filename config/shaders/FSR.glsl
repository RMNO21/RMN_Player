// Copyright (c) 2021-2024 Advanced Micro Devices, Inc. All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.

// FidelityFX FSR v1.1 by AMD (FidelityFX-SDK-1.1.4)
// ported to mpv by agyild

// Changelog
// 2022 - Initial release
// - Made it compatible with pre-OpenGL 4.0 renderers
// - Made it directly operate on LUMA plane, since the original shader was operating on LUMA by deriving it from RGB. This should cause a major increase in performance, especially on OpenGL 4.0+ renderers (4+2 texture lookups vs. 12+5)
// - Removed transparency preservation mechanism since the alpha channel is a separate source plane than LUMA
// - Added optional performance-saving lossy optimizations to EASU (Credit: atyuwen, https://atyuwen.github.io/posts/optimizing-fsr/)
//
// 2026-12-01 - Major rewrite
// - Rewrote with AI assistance based on AMD FidelityFX SDK 1.1.4 using 64-thread compute shaders (16x16 tiles, 4 pixels/thread with 2x2 quad-swizzled thread remapping for cache locality)
// - Unified RGB (MAIN) and LUMA-only (LUMA, COMPONENTS 1) pipelines into a single shader via UpscaleMode (0 = RGB, 1 = LUMA with automatic RGB fallback on RGB sources, 2 = strict LUMA only)
// - Added tunable parameter support (PARAM directives) including runtime-adjustable DYNAMIC Sharpness, plus rcasEnable, rcasDenoise, rcasAntiRinging, easuMaxScale, easuFastFlat, HdrMode, PassthroughAlpha, FastLuma, and FastMath
// - Added HDR support (HdrMode, default auto) using AMD's Simple Reversible Tone Mapper (SRTM) + Gamma 2.0 Prepare pass with automatic SDR/HDR detection and exact inverse restoration
// - Optimized RCAS with a bank-conflict-padded 18x19 shared-memory tile cooperatively loaded by 64 threads (~1.27 global fetches/pixel vs. 5) and precomputed luma in .a when applicable
// - Optimized EASU with hoisted workgroup-uniform coordinate steps/offsets, vec2-narrowed top/bottom gathers, incremental rotated-offset stepping (removing per-tap 2D rotations), and upgraded easuFastFlat to true deferred gather (5 bilinear taps + 1-call analysis skipping all gathers/filter taps on flat areas; credit: atyuwen)
// - Added rcasAntiRinging (5-tap neighborhood clamp) to prevent edge halos and HDR highlight overshoots that triggered libplacebo peak-detection dimming
// - Fixed WHEN upscaling lockstep so RCAS only runs when EASU actually upscaled, added SDR negative-value clamping, and restored optional PassthroughAlpha in RGB mode
// - Added configurable easuMaxScale (1.0..8.0, default 2.0 per AMD guidelines) to control maximum per-dimension EASU upscaling
// - Optimized RCAS cooperative tile loading with division-free multiply-shift indexing and unrolled loads
// - Optimized easuFastFlat in LUMA mode to use 4 upfront gathers instead of 5+4 deferred fetches
//
// 2026-12-02
// - Fixed RCAS - LUMA running independently without EASU - LUMA when zooming/scaling (e.g. --video-zoom or --video-scale-x/y) at 1:1 window size by strictly gating RCAS - LUMA via a 1x1 FSR1_LUMA_EASU marker pass
// - Fixed RGB/MAIN pipeline lockstep by strictly gating RCAS - RGB via a 1x1 FSR1_RGB_EASU marker pass, requiring easuMaxScale > 1.0 on all EASU/HDR passes (preventing un-inverted HDR when easuMaxScale=1.0)
// - Added HOOK XYZ to the UpscaleMode=1 fallback marker so XYZ-format sources also fall back to MAIN
//
// Notes
// By default (easuMaxScale=2.0), per AMD's guidelines, FSR upscales content up to 4x area (2x per dimension: 1080p -> 2160p, 720p -> 1440p, etc.) and everything in between;
// any further scaling beyond easuMaxScale is processed by mpv's scalers. You can adjust easuMaxScale (1.0 to 8.0) if desired.
// Inactive passes are skipped by libplacebo with zero GPU cost. Override any option in mpv.conf, e.g.:
//   glsl-shader-opts=FSR/UpscaleMode=1,FSR/Sharpness=0.2

//!PARAM UpscaleMode
//!DESC Processing pipeline mode (0 = RGB MAIN, 1 = LUMA with automatic RGB fallback on RGB sources, 2 = strict LUMA only). Default 0 gives best HDR accuracy and full AMD FSR1 fidelity; 1 and 2 are ~3x faster on YCbCr video by scaling brightness only (chroma uses mpv's cscale) and operate directly on perceptual Y' without HdrMode.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 2
0

//!PARAM Sharpness
//!DESC RCAS sharpening strength in stops (0.0 = sharpest, 2.0 = softest, default 0.2). Visual preference only with zero GPU cost; values near 0.0 can emphasize grain or compression noise. Only applies when rcasEnable=1.
//!TYPE DYNAMIC float
//!MINIMUM 0.0
//!MAXIMUM 2.0
0.2

//!PARAM rcasEnable
//!DESC Enable the RCAS sharpening pass after EASU upscaling (1 = on, 0 = off). Disabling (0) is a lossy speed optimization that skips an entire pass for faster playback, but produces a noticeably softer image and disables all RCAS options.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
1

//!PARAM rcasDenoise
//!DESC Suppress film grain and compression noise amplification in RCAS (1 = on, 0 = off). Tiny GPU cost; cleaner on compressed video, though lossy on intentional fine grain (disable for ultra-clean CGI/pixel art). Requires rcasEnable=1.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
1

//!PARAM rcasAntiRinging
//!DESC Clamp RCAS output to local 5-pixel bounds to prevent halos and HDR highlight overshoots (1 = on, 0 = off/exact AMD RCAS). Negligible GPU cost; keep on (1) with mpv's default --hdr-compute-peak=yes to avoid peak-detector dimming, or set to 0 with --hdr-compute-peak=no for exact AMD output.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
1

//!PARAM easuMaxScale
//!DESC Maximum EASU upscaling factor per dimension (1.0 to 8.0, default 2.0 = 4x area per AMD guidelines). Any further scaling beyond this cap is handled by mpv's scalers; raising above 2.0 stretches EASU further and may introduce blocky/stair-stepped artifacts.
//!TYPE CONSTANT float
//!MINIMUM 1.0
//!MAXIMUM 8.0
2.0

//!PARAM easuFastFlat
//!DESC Fast EASU mode using a 5-tap edge check to skip full Lanczos filtering on flat areas (1 = on, 0 = off). Mildly lossy optimization: much faster on smooth/animated scenes, with slightly softer faint gradients and simplified edge detection.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
0

//!PARAM HdrMode
//!DESC HDR reversible tone-mapper (0 = off, 1 = always on, 2 = auto). RGB/MAIN mode only. Auto (2) is lossless/accurate on HDR and skips work on SDR; Off (0) is fastest for SDR-only viewing but lossy on HDR (can clip highlights or shift brightness).
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 2
2

//!PARAM PassthroughAlpha
//!DESC Preserve source transparency/alpha instead of forcing opaque output (1 = on, 0 = off). RGB/MAIN mode only. Lossless to leave off (0) for normal opaque videos for better speed and lower memory use; enable only for transparent overlays/videos.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
0

//!PARAM FastLuma
//!DESC Use the green channel instead of weighted RGB luma in EASU and RCAS (1 = on, 0 = off). RGB/MAIN mode only. Lossy speed optimization: faster math and smaller RCAS tiles, barely noticeable on natural video, but weakens edge detection on pure red/blue text or UI.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
0

//!PARAM FastMath
//!DESC Use AMD's fast 1-cycle bit-hack reciprocal/rsqrt approximations in EASU and RCAS (1 = on, 0 = exact IEEE math). Default 1 noticeably improves GPU speed with virtually identical visuals (keeps RGB RCAS rcpL exact for HDR accuracy, uses approxRcpMed in LUMA RCAS matching FSR.glsl); set to 0 for strict IEEE precision everywhere.
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
1
//!DESC FidelityFX Super Resolution v1.1 (LUMA EASU Marker)
//!HOOK LUMA
//!SAVE FSR1_LUMA_EASU
//!WIDTH 1
//!HEIGHT 1
//!COMPONENTS 1
//!WHEN UpscaleMode 0 > rcasEnable 0 > * easuMaxScale 1.0 > * OUTPUT.w LUMA.w < ! * OUTPUT.h LUMA.h < ! * OUTPUT.w LUMA.w > OUTPUT.h LUMA.h > + * OUTPUT.w NATIVE_CROPPED.w < ! * OUTPUT.h NATIVE_CROPPED.h < ! * OUTPUT.w NATIVE_CROPPED.w > OUTPUT.h NATIVE_CROPPED.h > + *

// 1x1 marker created only when EASU - LUMA and RCAS - LUMA should both run,
// keeping RCAS - LUMA strictly locked to EASU - LUMA (including under zoom/crop
// or when a prior LUMA upscaler already reached OUTPUT).
vec4 hook() {
    return vec4(1.0, 0.0, 0.0, 1.0);
}

//!DESC FidelityFX Super Resolution v1.1 (EASU - LUMA)
//!HOOK LUMA
//!BIND HOOKED
//!WIDTH OUTPUT.w OUTPUT.w LUMA.w easuMaxScale * < * LUMA.w easuMaxScale * OUTPUT.w LUMA.w easuMaxScale * < ! * +
//!HEIGHT OUTPUT.h OUTPUT.h LUMA.h easuMaxScale * < * LUMA.h easuMaxScale * OUTPUT.h LUMA.h easuMaxScale * < ! * +
//!COMPONENTS 1
//!WHEN UpscaleMode 0 > easuMaxScale 1.0 > * OUTPUT.w LUMA.w < ! * OUTPUT.h LUMA.h < ! * OUTPUT.w LUMA.w > OUTPUT.h LUMA.h > + * OUTPUT.w NATIVE_CROPPED.w < ! * OUTPUT.h NATIVE_CROPPED.h < ! * OUTPUT.w NATIVE_CROPPED.w > OUTPUT.h NATIVE_CROPPED.h > + *

// =============================================================================
// Pass 1: EASU (LUMA Edge-Adaptive Spatial Upsampling)
// =============================================================================
// Fragment pass outputting single-channel luma (leverages ROP framebuffer
// compression and high occupancy). Active only on YCbCr video when scaling up
// (>=1x in both axes and strictly >1x in at least one axis) in lockstep with
// NATIVE_CROPPED.

#if FastMath
// AMD FidelityFX SDK fast 1-cycle reciprocal and inverse square root approximations.
float approxRcp(float a) {
    return uintBitsToFloat(0x7ef07ebbu - floatBitsToUint(a));
}

float approxRsq(float a) {
    return uintBitsToFloat(0x5f347d74u - (floatBitsToUint(a) >> 1u));
}
#endif

// Evaluates one tap of AMD's fast Lanczos2 polynomial approximation and accumulates
// weighted luma (aC) and total weight (aW).
//   v   : rotated/stretched offset from output sample to source texel
//   lob : negative-lobe sharpness in [0.21, 0.5] (stronger near high-anisotropy edges)
//   clp : squared distance cutoff (1 / lob), zeroing taps beyond the negative lobe
void fsrEasuTap(
    inout float aC,
    inout float aW,
    vec2 v,
    float lob,
    float clp,
    float c
) {
    float d2 = min(dot(v, v), clp);

    // Rational-free Lanczos2 fit:
    //   wB = 25/16 * (2/5 * d^2 - 1)^2 - 9/16  (windowed base curve)
    //   wA = (lob * d^2 - 1)^2                 (controls negative-lobe zero crossing)
    float wB = (2.0 / 5.0) * d2 - 1.0;
    float wA = lob * d2 - 1.0;
    wB *= wB;
    wA *= wA;
    wB = (25.0 / 16.0) * wB - (25.0 / 16.0 - 1.0);
    float w = wB * wA;

    aC += c * w;
    aW += w;
}

// Computes local edge gradient vector (dir) and linearity/feature strength (len)
// across a 5-tap '+' cross and accumulates them with bilinear weight w:
//     A
//   B C D
//     E
void fsrEasuSet(
    inout vec2 dir,
    inout float len,
    float w,
    float lA,
    float lB,
    float lC,
    float lD,
    float lE
) {
    // Horizontal central difference and local monotonicity ratio |D-B| / max(|D-C|, |C-B|).
    float dc = lD - lC;
    float cb = lC - lB;
    float lenX = max(abs(dc), abs(cb));
    float dirX = dc + cb;
    dir.x += dirX * w;
#if FastMath
    lenX = clamp(abs(dirX) * approxRcp(lenX), 0.0, 1.0);
#else
    lenX = clamp(abs(dirX) / max(lenX, 1e-7), 0.0, 1.0);
#endif

    // Vertical central difference and monotonicity ratio.
    float ec = lE - lC;
    float ca = lC - lA;
    float lenY = max(abs(ec), abs(ca));
    float dirY = ec + ca;
    dir.y += dirY * w;
#if FastMath
    lenY = clamp(abs(dirY) * approxRcp(lenY), 0.0, 1.0);
#else
    lenY = clamp(abs(dirY) / max(lenY, 1e-7), 0.0, 1.0);
#endif
    len += (lenX * lenX + lenY * lenY) * w;
}

// Fetches the 12-tap rounded-plus EASU neighborhood around source texel `fp`
// using 4 hardware 2x2 textureGather calls on channel 0 (or 12 texel fetches
// as a fallback when HOOKED_gather is unavailable):
//     b c
//   e f g h    (where [f, g; j, k] is the nearest 2x2 quad around the sample point)
//   i j k l
//     n o
void fsrEasuFetch12(
    vec2 fp,
    vec2 texPt,
    vec2 offP1,
    vec2 offP2,
    vec2 offP3,
    out vec2 bc,
    out vec4 ijfe,
    out vec4 klhg,
    out vec2 on
) {
#ifdef HOOKED_gather
    // Gather quads: p0=(b,c,_,_), p1=(i,j,f,e), p2=(k,l,h,g), p3=(_,_,o,n).
    vec2 p0 = (fp + vec2(1.0, -1.0)) * texPt;
    vec2 p1 = p0 + offP1;
    vec2 p2 = p0 + offP2;
    vec2 p3 = p0 + offP3;

    bc   = HOOKED_gather(p0, 0).xy;
    ijfe = HOOKED_gather(p1, 0);
    klhg = HOOKED_gather(p2, 0);
    on   = HOOKED_gather(p3, 0).zw;
#else
    vec2 base = fp + vec2(0.5);
    float tapB = HOOKED_tex((base + vec2( 0.0, -1.0)) * texPt).r;
    float tapC = HOOKED_tex((base + vec2( 1.0, -1.0)) * texPt).r;
    float tapE = HOOKED_tex((base + vec2(-1.0,  0.0)) * texPt).r;
    float tapF = HOOKED_tex((base + vec2( 0.0,  0.0)) * texPt).r;
    float tapG = HOOKED_tex((base + vec2( 1.0,  0.0)) * texPt).r;
    float tapH = HOOKED_tex((base + vec2( 2.0,  0.0)) * texPt).r;
    float tapI = HOOKED_tex((base + vec2(-1.0,  1.0)) * texPt).r;
    float tapJ = HOOKED_tex((base + vec2( 0.0,  1.0)) * texPt).r;
    float tapK = HOOKED_tex((base + vec2( 1.0,  1.0)) * texPt).r;
    float tapL = HOOKED_tex((base + vec2( 2.0,  1.0)) * texPt).r;
    float tapN = HOOKED_tex((base + vec2( 0.0,  2.0)) * texPt).r;
    float tapO = HOOKED_tex((base + vec2( 1.0,  2.0)) * texPt).r;

    bc   = vec2(tapB, tapC);
    ijfe = vec4(tapI, tapJ, tapF, tapE);
    klhg = vec4(tapK, tapL, tapH, tapG);
    on   = vec2(tapO, tapN);
#endif

    // Clamp negative values (e.g. from prior ringing or filtering).
    bc   = max(bc, vec2(0.0));
    ijfe = max(ijfe, vec4(0.0));
    klhg = max(klhg, vec4(0.0));
    on   = max(on, vec2(0.0));
}

// Shapes the elliptical Lanczos2 kernel from normalized gradient `dir` and edge
// strength `len`, convolves the 12 luma taps, and clamps to nearest 2x2 quad bounds.
float fsrEasuFilter(
    vec2 pp,
    vec2 dir,
    float len,
    vec2 bc,
    vec4 ijfe,
    vec4 klhg,
    vec2 on
) {
    float f = ijfe.z;
    float g = klhg.w;
    float j = ijfe.y;
    float k = klhg.x;

    // Map accumulated len in [0, 2] -> [0, 1] and square for smooth edge ramp-in.
    len *= 0.5;
    len *= len;

    // Stretch along the edge normal (major axis) while narrowing across the edge;
    // tighten negative-lobe sharpness `lob` as edge confidence increases.
#if FastMath
    float stretch = dot(dir, dir) * approxRcp(max(abs(dir.x), abs(dir.y)));
#else
    float stretch = 1.0 / max(abs(dir.x), abs(dir.y));
#endif
    vec2 len2 = vec2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
    float lob = 0.5 + ((1.0 / 4.0 - 0.04) - 0.5) * len;
#if FastMath
    float clp = approxRcp(lob);
#else
    float clp = 1.0 / lob;
#endif

    // Incremental rotated/scaled offset stepping from tap `f` saves per-tap transforms.
    vec2 dirX = dir * len2.x;
    vec2 dirY = vec2(-dir.y, dir.x) * len2.y;
    vec2 vF = vec2(-dot(pp, dirX), -dot(pp, dirY));
    vec2 stepX = vec2(dirX.x, dirY.x);
    vec2 stepY = vec2(dirX.y, dirY.y);
    vec2 step2X = stepX + stepX;
    vec2 vRowM1 = vF - stepY;
    vec2 vRow1  = vF + stepY;
    vec2 vRow2  = vRow1 + stepY;

    // Nearest 2x2 quad bounds suppress Lanczos ringing halos.
    float min4 = min(min(f, g), min(j, k));
    float max4 = max(max(f, g), max(j, k));

    float aC = 0.0;
    float aW = 0.0;
    fsrEasuTap(aC, aW, vRowM1,          lob, clp, bc.x);   // b
    fsrEasuTap(aC, aW, vRowM1 + stepX,  lob, clp, bc.y);   // c
    fsrEasuTap(aC, aW, vRow1  - stepX,  lob, clp, ijfe.x); // i
    fsrEasuTap(aC, aW, vRow1,           lob, clp, j);      // j
    fsrEasuTap(aC, aW, vF,              lob, clp, f);      // f
    fsrEasuTap(aC, aW, vF     - stepX,  lob, clp, ijfe.w); // e
    fsrEasuTap(aC, aW, vRow1  + stepX,  lob, clp, k);      // k
    fsrEasuTap(aC, aW, vRow1  + step2X, lob, clp, klhg.y); // l
    fsrEasuTap(aC, aW, vF     + step2X, lob, clp, klhg.z); // h
    fsrEasuTap(aC, aW, vF     + stepX,  lob, clp, g);      // g
    fsrEasuTap(aC, aW, vRow2  + stepX,  lob, clp, on.x);   // o
    fsrEasuTap(aC, aW, vRow2,           lob, clp, on.y);   // n

    return clamp(aC / aW, min4, max4);
}

vec4 hook() {
    vec2 pp = HOOKED_pos * HOOKED_size - vec2(0.5);
    vec2 fp = floor(pp);
    pp -= fp;

    vec2 texPt = HOOKED_pt;
#ifdef HOOKED_gather
    vec2 offP1 = vec2(-1.0, 2.0) * texPt;
    vec2 offP2 = vec2( 1.0, 2.0) * texPt;
    vec2 offP3 = vec2( 0.0, 4.0) * texPt;
#else
    vec2 offP1 = vec2(0.0);
    vec2 offP2 = vec2(0.0);
    vec2 offP3 = vec2(0.0);
#endif

    vec2 bc, on;
    vec4 ijfe, klhg;
    fsrEasuFetch12(fp, texPt, offP1, offP2, offP3, bc, ijfe, klhg, on);

    vec2 invPP = 1.0 - pp;
    float pix;
#if easuFastFlat
    // Fast-flat LUMA path: uses the 4 upfront gathers (avoiding 5+4=9 texture ops),
    // evaluates 1-call fsrEasuSet on bilinearly-blended lumas, and returns bilinear lC
    // on flat areas to skip all 12 Lanczos taps.
    const float EASU_FLAT_DIR_THRESH = 1.0 / 256.0;
    vec4 bw = vec4(invPP.x * invPP.y, pp.x * invPP.y, invPP.x * pp.y, pp.x * pp.y);
    float lA = dot(bw, vec4(bc.x,   bc.y,   ijfe.z, klhg.w));
    float lB = dot(bw, vec4(ijfe.w, ijfe.z, ijfe.x, ijfe.y));
    float lC = dot(bw, vec4(ijfe.z, klhg.w, ijfe.y, klhg.x));
    float lD = dot(bw, vec4(klhg.w, klhg.z, klhg.x, klhg.y));
    float lE = dot(bw, vec4(ijfe.y, klhg.x, on.y,   on.x));

    vec2 dir = vec2(0.0);
    float len = 0.0;
    fsrEasuSet(dir, len, 1.0, lA, lB, lC, lD, lE);

    float dirR = dot(dir, dir);
    if (dirR < EASU_FLAT_DIR_THRESH) {
        return vec4(lC, 0.0, 0.0, 1.0);
    }
#if FastMath
    dir *= approxRsq(dirR);
#else
    dir *= inversesqrt(dirR);
#endif
    pix = fsrEasuFilter(pp, dir, len, bc, ijfe, klhg, on);
#else
    // Standard AMD EASU path: bilinearly blend 4 gradient analyses centered at
    // f, g, j, k. 1/131072 scales the degenerate-gradient guard for 1x [0, 1] luma.
    const float EASU_ZERO_THRESH = 1.0 / 131072.0;
    vec2 dir = vec2(0.0);
    float len = 0.0;
    fsrEasuSet(dir, len, invPP.x * invPP.y, bc.x,   ijfe.w, ijfe.z, klhg.w, ijfe.y);
    fsrEasuSet(dir, len,    pp.x * invPP.y, bc.y,   ijfe.z, klhg.w, klhg.z, klhg.x);
    fsrEasuSet(dir, len, invPP.x *    pp.y, ijfe.z, ijfe.x, ijfe.y, klhg.x, on.y);
    fsrEasuSet(dir, len,    pp.x *    pp.y, klhg.w, ijfe.y, klhg.x, klhg.y, on.x);

    float dirR = dot(dir, dir);
    bool zro = dirR < EASU_ZERO_THRESH;
#if FastMath
    dir = zro ? vec2(1.0, 0.0) : dir * approxRsq(dirR);
#else
    dir = zro ? vec2(1.0, 0.0) : dir * inversesqrt(dirR);
#endif

    pix = fsrEasuFilter(pp, dir, len, bc, ijfe, klhg, on);
#endif

    return vec4(pix, 0.0, 0.0, 1.0);
}

//!DESC FidelityFX Super Resolution v1.1 (RCAS - LUMA)
//!HOOK LUMA
//!BIND HOOKED
//!BIND FSR1_LUMA_EASU
//!COMPONENTS 1
//!WHEN UpscaleMode 0 > rcasEnable 0 > *

// =============================================================================
// Pass 2: RCAS (LUMA Robust Contrast-Adaptive Sharpening)
// =============================================================================
// Fragment pass using 2 hardware textureGather calls (zero barriers/LDS, ROP
// compressed writes). Strictly gated by FSR1_LUMA_EASU so it only runs when
// rcasEnable > 0 and EASU - LUMA actually upscaled LUMA.

// Maximum negative filter lobe weight (-3/16) guarantees filter stability.
#define FSR_RCAS_LIMIT (0.25 - (1.0 / 16.0))

#if FastMath
// AMD FidelityFX SDK medium-precision reciprocal approximation (1 Newton-Raphson step).
float approxRcpMed(float a) {
    float b = uintBitsToFloat(0x7ef19fffu - floatBitsToUint(a));
    return b * (-b * a + 2.0);
}
#endif

vec4 hook() {
    // Fetch 5-tap '+' cross:
    //     b
    //   d e f
    //     h
#ifdef HOOKED_gather
    vec3 bde = clamp(HOOKED_gather(HOOKED_pos + HOOKED_pt * vec2(-0.5), 0).xyz, vec3(0.0), vec3(1.0));
    float b = bde.z;
    float d = bde.x;
    float e = bde.y;

    vec2 fh = clamp(HOOKED_gather(HOOKED_pos + HOOKED_pt * vec2(0.5), 0).zx, vec2(0.0), vec2(1.0));
    float f = fh.x;
    float h = fh.y;
#else
    float b = clamp(HOOKED_texOff(vec2( 0.0, -1.0)).r, 0.0, 1.0);
    float d = clamp(HOOKED_texOff(vec2(-1.0,  0.0)).r, 0.0, 1.0);
    float e = clamp(HOOKED_tex(HOOKED_pos).r,          0.0, 1.0);
    float f = clamp(HOOKED_texOff(vec2( 1.0,  0.0)).r, 0.0, 1.0);
    float h = clamp(HOOKED_texOff(vec2( 0.0,  1.0)).r, 0.0, 1.0);
#endif

    float mn4 = min(min(b, d), min(f, h));
    float mx4 = max(max(b, d), max(f, h));
    float mn5 = min(mn4, e);
    float mx5 = max(mx4, e);
    float sum4 = b + d + f + h;

#if rcasDenoise
    // Estimate local noise/impulse ratio around center e, attenuating lobe up to 50%.
    float nz = 0.25 * sum4 - e;
#if FastMath
    nz = clamp(abs(nz) * approxRcpMed(mx5 - mn5), 0.0, 1.0);
#else
    nz = clamp(abs(nz) / max(mx5 - mn5, 1e-7), 0.0, 1.0);
#endif
    nz = -0.5 * nz + 1.0;
#endif

    // Exact AMD RCAS clipping-free lobe limit (mn5 / mx4 and (1 - mx5) / (1 - mn4)).
    float limit = min(mn5 / max(mx4, 1e-7), (1.0 - mx5) / max(1.0 - mn4, 1e-7));
    float lobe = -min(FSR_RCAS_LIMIT, 0.25 * limit) * exp2(-Sharpness);

#if rcasDenoise
    lobe *= nz;
#endif

#if FastMath
    float rcpL = approxRcpMed(4.0 * lobe + 1.0);
#else
    // Exact division avoids unity-gain rounding loss near peak brightness.
    float rcpL = 1.0 / (4.0 * lobe + 1.0);
#endif
#if rcasAntiRinging
    float pix = clamp((lobe * sum4 + e) * rcpL, mn5, mx5);
#else
    float pix = clamp((lobe * sum4 + e) * rcpL, 0.0, 1.0);
#endif

    return vec4(pix, 0.0, 0.0, 1.0);
}

//!DESC FidelityFX Super Resolution v1.1 (RGB Mode Marker - RGB/XYZ Input)
//!HOOK RGB
//!HOOK XYZ
//!SAVE FSR1_USE_MAIN
//!WIDTH 1
//!HEIGHT 1
//!COMPONENTS 1
//!WHEN UpscaleMode 1 = easuMaxScale 1.0 > * OUTPUT.w NATIVE_CROPPED.w < ! * OUTPUT.h NATIVE_CROPPED.h < ! * OUTPUT.w NATIVE_CROPPED.w > OUTPUT.h NATIVE_CROPPED.h > + *

// 1x1 marker created only on native RGB/XYZ sources when UpscaleMode=1 (auto fallback),
// enabling the MAIN (RGB) passes while guaranteeing they never run on YCbCr sources.
vec4 hook() {
    return vec4(1.0, 0.0, 0.0, 1.0);
}

//!DESC FidelityFX Super Resolution v1.1 (RGB Mode Marker - MAIN)
//!HOOK MAIN
//!SAVE FSR1_USE_MAIN
//!WIDTH 1
//!HEIGHT 1
//!COMPONENTS 1
//!WHEN UpscaleMode 0 = easuMaxScale 1.0 > * OUTPUT.w MAIN.w < ! * OUTPUT.h MAIN.h < ! * OUTPUT.w MAIN.w > OUTPUT.h MAIN.h > + * OUTPUT.w NATIVE_CROPPED.w < ! * OUTPUT.h NATIVE_CROPPED.h < ! * OUTPUT.w NATIVE_CROPPED.w > OUTPUT.h NATIVE_CROPPED.h > + *

// 1x1 marker created when UpscaleMode=0 (explicit RGB mode) so MAIN passes execute.
vec4 hook() {
    return vec4(1.0, 0.0, 0.0, 1.0);
}

//!DESC FidelityFX Super Resolution v1.1 (HDR Prepare)
//!HOOK MAIN
//!BIND HOOKED
//!BIND FSR1_USE_MAIN
//!WHEN HdrMode 0 > easuMaxScale 1.0 > * OUTPUT.w MAIN.w < ! * OUTPUT.h MAIN.h < ! * OUTPUT.w MAIN.w > OUTPUT.h MAIN.h > + * OUTPUT.w NATIVE_CROPPED.w < ! * OUTPUT.h NATIVE_CROPPED.h < ! * OUTPUT.w NATIVE_CROPPED.w > OUTPUT.h NATIVE_CROPPED.h > + *

// =============================================================================
// Pass 0: HDR Prepare (SRTM + Gamma 2.0)
// =============================================================================
// When condition: active only if HdrMode > 0 and scaling up (width or height
// increases, without shrinking either dimension), matching both MAIN and
// NATIVE_CROPPED so EASU runs in lockstep.
//
// Why this exists: FSR1 assumes [0, 1] perceptual values. Linear HDR (PQ/HLG)
// exceeds 1.0, which breaks EASU's edge weights and RCAS's [0, 1] limiter.
// Applying AMD's Simple Reversible Tone Mapper c/(max3(c)+2) followed by Gamma 2.0
// (sqrt) packs all [0, inf) HDR light losslessly into [0, 1) perceptual space.
vec4 hook() {
    vec4 raw = HOOKED_tex(HOOKED_pos);
#if HdrMode == 2
    // Auto-detect HDR: SDR transfer curves (BT.1886/sRGB) map white 1.0 to 1.0,
    // whereas HLG (~4.93) and PQ (~49.26) linearize well above 1.5.
    if (linearize(vec4(1.0)).r <= 1.5) {
        return raw;
    }
#endif
    vec4 c = linearize(raw);
    c.rgb = max(c.rgb, vec3(0.0));
    // SRTM forward: compresses [0, inf) -> [0, 1) monotonically per channel max.
    c.rgb /= max(c.r, max(c.g, c.b)) + 2.0;
    // Perceptual Gamma 2.0 encoding matches FSR1's filter response better than linear.
    c.rgb = sqrt(c.rgb);
    return c;
}

//!DESC FidelityFX Super Resolution v1.1 (RGB EASU Marker)
//!HOOK MAIN
//!BIND FSR1_USE_MAIN
//!SAVE FSR1_RGB_EASU
//!WIDTH 1
//!HEIGHT 1
//!COMPONENTS 1
//!WHEN rcasEnable 0 > easuMaxScale 1.0 > * OUTPUT.w MAIN.w < ! * OUTPUT.h MAIN.h < ! * OUTPUT.w MAIN.w > OUTPUT.h MAIN.h > + * OUTPUT.w NATIVE_CROPPED.w < ! * OUTPUT.h NATIVE_CROPPED.h < ! * OUTPUT.w NATIVE_CROPPED.w > OUTPUT.h NATIVE_CROPPED.h > + *

// 1x1 marker created only when EASU - RGB and RCAS - RGB should both run,
// keeping RCAS - RGB strictly locked to EASU - RGB (and HDR Prepare).
vec4 hook() {
    return vec4(1.0, 0.0, 0.0, 1.0);
}

//!DESC FidelityFX Super Resolution v1.1 (EASU - RGB)
//!HOOK MAIN
//!BIND HOOKED
//!BIND FSR1_USE_MAIN
//!WIDTH OUTPUT.w OUTPUT.w MAIN.w easuMaxScale * < * MAIN.w easuMaxScale * OUTPUT.w MAIN.w easuMaxScale * < ! * +
//!HEIGHT OUTPUT.h OUTPUT.h MAIN.h easuMaxScale * < * MAIN.h easuMaxScale * OUTPUT.h MAIN.h easuMaxScale * < ! * +
//!COMPUTE 16 16 64 1
//!WHEN easuMaxScale 1.0 > OUTPUT.w MAIN.w < ! * OUTPUT.h MAIN.h < ! * OUTPUT.w MAIN.w > OUTPUT.h MAIN.h > + * OUTPUT.w NATIVE_CROPPED.w < ! * OUTPUT.h NATIVE_CROPPED.h < ! * OUTPUT.w NATIVE_CROPPED.w > OUTPUT.h NATIVE_CROPPED.h > + *

// =============================================================================
// Pass 1: EASU (Edge-Adaptive Spatial Upsampling)
// =============================================================================
// Runs as a 64-thread compute shader producing a 16x16 output tile (4 pixels
// per thread in an 8x8-strided pattern). Active when upscaling (>=1x in both
// axes and strictly >1x in at least one axis) in lockstep with NATIVE_CROPPED.

#if FastMath
// AMD FidelityFX SDK fast 1-cycle reciprocal and inverse square root approximations.
float approxRcp(float a) {
    return uintBitsToFloat(0x7ef07ebbu - floatBitsToUint(a));
}

float approxRsq(float a) {
    return uintBitsToFloat(0x5f347d74u - (floatBitsToUint(a) >> 1u));
}
#endif

// Swizzles linear thread ID 0..63 into an 8x8 block arranged as 2x2 quads
// (AMD ffxRemapForQuad), improving texture-cache locality across neighboring threads.
uvec2 remap8x8(uint a) {
    return uvec2((a >> 1u) & 7u, ((a >> 3u) & 6u) | (a & 1u));
}

// Evaluates one tap of AMD's fast Lanczos2 polynomial approximation and accumulates
// weighted color (aC) and total weight (aW).
//   v   : rotated/stretched offset from output sample to source texel
//   lob : negative-lobe sharpness in [0.21, 0.5] (stronger near high-anisotropy edges)
//   clp : squared distance cutoff (1 / lob), zeroing taps beyond the negative lobe
void fsrEasuTap(
    inout vec3 aC,
    inout float aW,
    vec2 v,
    float lob,
    float clp,
    vec3 c
) {
    float d2 = min(dot(v, v), clp);

    // Rational-free Lanczos2 fit:
    //   wB = 25/16 * (2/5 * d^2 - 1)^2 - 9/16  (windowed base curve)
    //   wA = (lob * d^2 - 1)^2                 (controls negative-lobe zero crossing)
    float wB = (2.0 / 5.0) * d2 - 1.0;
    float wA = lob * d2 - 1.0;
    wB *= wB;
    wA *= wA;
    wB = (25.0 / 16.0) * wB - (25.0 / 16.0 - 1.0);
    float w = wB * wA;

    aC += c * w;
    aW += w;
}

// Computes local edge gradient vector (dir) and linearity/feature strength (len)
// across a 5-tap '+' cross and accumulates them with bilinear weight w:
//     A
//   B C D
//     E
void fsrEasuSet(
    inout vec2 dir,
    inout float len,
    float w,
    float lA,
    float lB,
    float lC,
    float lD,
    float lE
) {
    // Horizontal central difference and local monotonicity ratio |D-B| / max(|D-C|, |C-B|).
    float dc = lD - lC;
    float cb = lC - lB;
    float lenX = max(abs(dc), abs(cb));
    float dirX = dc + cb;
    dir.x += dirX * w;
#if FastMath
    lenX = clamp(abs(dirX) * approxRcp(lenX), 0.0, 1.0);
#else
    lenX = clamp(abs(dirX) / max(lenX, 1e-7), 0.0, 1.0);
#endif

    // Vertical central difference and monotonicity ratio.
    float ec = lE - lC;
    float ca = lC - lA;
    float lenY = max(abs(ec), abs(ca));
    float dirY = ec + ca;
    dir.y += dirY * w;
#if FastMath
    lenY = clamp(abs(dirY) * approxRcp(lenY), 0.0, 1.0);
#else
    lenY = clamp(abs(dirY) / max(lenY, 1e-7), 0.0, 1.0);
#endif
    len += (lenX * lenX + lenY * lenY) * w;
}

// Fetches the 12-tap rounded-plus EASU neighborhood around source texel `fp`
// using 4 hardware 2x2 textureGather calls per channel (or 12 bilinear/texel fetches
// as a fallback when HOOKED_gather is unavailable):
//     b c
//   e f g h    (where [f, g; j, k] is the nearest 2x2 quad around the sample point)
//   i j k l
//     n o
void fsrEasuFetch12(
    vec2 fp,
    vec2 texPt,
    vec2 offP1,
    vec2 offP2,
    vec2 offP3,
    bool isHDR,
    out vec2 bcR,
    out vec2 bcG,
    out vec2 bcB,
    out vec4 ijfeR,
    out vec4 ijfeG,
    out vec4 ijfeB,
    out vec4 klhgR,
    out vec4 klhgG,
    out vec4 klhgB,
    out vec2 onR,
    out vec2 onG,
    out vec2 onB
) {
#ifdef HOOKED_gather
    // Gather quads: p0=(b,c,_,_), p1=(i,j,f,e), p2=(k,l,h,g), p3=(_,_,o,n).
    vec2 p0 = (fp + vec2(1.0, -1.0)) * texPt;
    vec2 p1 = p0 + offP1;
    vec2 p2 = p0 + offP2;
    vec2 p3 = p0 + offP3;

    bcR = HOOKED_gather(p0, 0).xy;
    bcG = HOOKED_gather(p0, 1).xy;
    bcB = HOOKED_gather(p0, 2).xy;

    ijfeR = HOOKED_gather(p1, 0);
    ijfeG = HOOKED_gather(p1, 1);
    ijfeB = HOOKED_gather(p1, 2);

    klhgR = HOOKED_gather(p2, 0);
    klhgG = HOOKED_gather(p2, 1);
    klhgB = HOOKED_gather(p2, 2);

    onR = HOOKED_gather(p3, 0).zw;
    onG = HOOKED_gather(p3, 1).zw;
    onB = HOOKED_gather(p3, 2).zw;
#else
    vec2 base = fp + vec2(0.5);
    vec3 tapB = HOOKED_tex((base + vec2( 0.0, -1.0)) * texPt).rgb;
    vec3 tapC = HOOKED_tex((base + vec2( 1.0, -1.0)) * texPt).rgb;
    vec3 tapE = HOOKED_tex((base + vec2(-1.0,  0.0)) * texPt).rgb;
    vec3 tapF = HOOKED_tex((base + vec2( 0.0,  0.0)) * texPt).rgb;
    vec3 tapG = HOOKED_tex((base + vec2( 1.0,  0.0)) * texPt).rgb;
    vec3 tapH = HOOKED_tex((base + vec2( 2.0,  0.0)) * texPt).rgb;
    vec3 tapI = HOOKED_tex((base + vec2(-1.0,  1.0)) * texPt).rgb;
    vec3 tapJ = HOOKED_tex((base + vec2( 0.0,  1.0)) * texPt).rgb;
    vec3 tapK = HOOKED_tex((base + vec2( 1.0,  1.0)) * texPt).rgb;
    vec3 tapL = HOOKED_tex((base + vec2( 2.0,  1.0)) * texPt).rgb;
    vec3 tapN = HOOKED_tex((base + vec2( 0.0,  2.0)) * texPt).rgb;
    vec3 tapO = HOOKED_tex((base + vec2( 1.0,  2.0)) * texPt).rgb;

    bcR = vec2(tapB.r, tapC.r);
    bcG = vec2(tapB.g, tapC.g);
    bcB = vec2(tapB.b, tapC.b);

    ijfeR = vec4(tapI.r, tapJ.r, tapF.r, tapE.r);
    ijfeG = vec4(tapI.g, tapJ.g, tapF.g, tapE.g);
    ijfeB = vec4(tapI.b, tapJ.b, tapF.b, tapE.b);

    klhgR = vec4(tapK.r, tapL.r, tapH.r, tapG.r);
    klhgG = vec4(tapK.g, tapL.g, tapH.g, tapG.g);
    klhgB = vec4(tapK.b, tapL.b, tapH.b, tapG.b);

    onR = vec2(tapO.r, tapN.r);
    onG = vec2(tapO.g, tapN.g);
    onB = vec2(tapO.b, tapN.b);
#endif

#if HdrMode != 1
#if HdrMode == 2
    if (!isHDR)
#endif
    {
        // Clamp negative values (e.g. from prior chroma/color conversions).
        bcR = max(bcR, vec2(0.0));
        bcG = max(bcG, vec2(0.0));
        bcB = max(bcB, vec2(0.0));
        ijfeR = max(ijfeR, vec4(0.0));
        ijfeG = max(ijfeG, vec4(0.0));
        ijfeB = max(ijfeB, vec4(0.0));
        klhgR = max(klhgR, vec4(0.0));
        klhgG = max(klhgG, vec4(0.0));
        klhgB = max(klhgB, vec4(0.0));
        onR = max(onR, vec2(0.0));
        onG = max(onG, vec2(0.0));
        onB = max(onB, vec2(0.0));
    }
#endif
}

// Shapes the elliptical Lanczos2 kernel from normalized gradient `dir` and edge
// strength `len`, convolves the 12 taps, and clamps to the nearest 2x2 quad bounds.
vec3 fsrEasuFilter(
    vec2 pp,
    vec2 dir,
    float len,
    vec2 bcR,
    vec2 bcG,
    vec2 bcB,
    vec4 ijfeR,
    vec4 ijfeG,
    vec4 ijfeB,
    vec4 klhgR,
    vec4 klhgG,
    vec4 klhgB,
    vec2 onR,
    vec2 onG,
    vec2 onB
) {
    vec3 colF = vec3(ijfeR.z, ijfeG.z, ijfeB.z);
    vec3 colG = vec3(klhgR.w, klhgG.w, klhgB.w);
    vec3 colJ = vec3(ijfeR.y, ijfeG.y, ijfeB.y);
    vec3 colK = vec3(klhgR.x, klhgG.x, klhgB.x);

    // Map accumulated len in [0, 2] -> [0, 1] and square for smooth edge ramp-in.
    len *= 0.5;
    len *= len;

    // Stretch along the edge normal (major axis) while narrowing across the edge;
    // tighten negative-lobe sharpness `lob` as edge confidence increases.
#if FastMath
    float stretch = dot(dir, dir) * approxRcp(max(abs(dir.x), abs(dir.y)));
#else
    float stretch = 1.0 / max(abs(dir.x), abs(dir.y));
#endif
    vec2 len2 = vec2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
    float lob = 0.5 + ((1.0 / 4.0 - 0.04) - 0.5) * len;
#if FastMath
    float clp = approxRcp(lob);
#else
    float clp = 1.0 / lob;
#endif

    // Incremental rotated/scaled offset stepping from tap `f` saves per-tap transforms.
    vec2 dirX = dir * len2.x;
    vec2 dirY = vec2(-dir.y, dir.x) * len2.y;
    vec2 vF = vec2(-dot(pp, dirX), -dot(pp, dirY));
    vec2 stepX = vec2(dirX.x, dirY.x);
    vec2 stepY = vec2(dirX.y, dirY.y);
    vec2 step2X = stepX + stepX;
    vec2 vRowM1 = vF - stepY;
    vec2 vRow1  = vF + stepY;
    vec2 vRow2  = vRow1 + stepY;

    // Nearest 2x2 quad bounds prevent Lanczos ringing halos and HDR highlight spikes
    // (which would otherwise trigger libplacebo peak-detection dimming).
    vec3 min4 = min(min(colF, colG), min(colJ, colK));
    vec3 max4 = max(max(colF, colG), max(colJ, colK));

    vec3 aC = vec3(0.0);
    float aW = 0.0;
    fsrEasuTap(aC, aW, vRowM1,          lob, clp, vec3(bcR.x, bcG.x, bcB.x));       // b
    fsrEasuTap(aC, aW, vRowM1 + stepX,  lob, clp, vec3(bcR.y, bcG.y, bcB.y));       // c
    fsrEasuTap(aC, aW, vRow1  - stepX,  lob, clp, vec3(ijfeR.x, ijfeG.x, ijfeB.x)); // i
    fsrEasuTap(aC, aW, vRow1,           lob, clp, colJ);                            // j
    fsrEasuTap(aC, aW, vF,              lob, clp, colF);                            // f
    fsrEasuTap(aC, aW, vF     - stepX,  lob, clp, vec3(ijfeR.w, ijfeG.w, ijfeB.w)); // e
    fsrEasuTap(aC, aW, vRow1  + stepX,  lob, clp, colK);                            // k
    fsrEasuTap(aC, aW, vRow1  + step2X, lob, clp, vec3(klhgR.y, klhgG.y, klhgB.y)); // l
    fsrEasuTap(aC, aW, vF     + step2X, lob, clp, vec3(klhgR.z, klhgG.z, klhgB.z)); // h
    fsrEasuTap(aC, aW, vF     + stepX,  lob, clp, colG);                            // g
    fsrEasuTap(aC, aW, vRow2  + stepX,  lob, clp, vec3(onR.x, onG.x, onB.x));       // o
    fsrEasuTap(aC, aW, vRow2,           lob, clp, vec3(onR.y, onG.y, onB.y));       // n

    return clamp(aC / aW, min4, max4);
}

void fsrEasuPixel(
    ivec2 pos,
    ivec2 outSize,
    vec2 ppInit,
    vec2 texPt,
    vec2 offP1,
    vec2 offP2,
    vec2 offP3,
    vec3 easuLumaW,
    bool isHDR
) {
    if (pos.x >= outSize.x || pos.y >= outSize.y) {
        return;
    }

    vec3 pix;
#if PassthroughAlpha
    float outAlpha;
#endif

#if easuFastFlat
    // Deferred-gather path: probe 5 hardware-bilinear taps at 1-texel cross spacing
    // and evaluate fsrEasuSet once. Flat regions return center sample sC directly,
    // bypassing all 12 textureGathers and all 12 Lanczos filter taps.
    vec2 tc = (ppInit + vec2(0.5)) * texPt;
    vec4 sC4 = HOOKED_tex(tc);
    vec3 sC = sC4.rgb;
#if PassthroughAlpha
    outAlpha = sC4.a;
#endif
    vec3 sA = HOOKED_tex(tc - vec2(0.0, texPt.y)).rgb;
    vec3 sB = HOOKED_tex(tc - vec2(texPt.x, 0.0)).rgb;
    vec3 sD = HOOKED_tex(tc + vec2(texPt.x, 0.0)).rgb;
    vec3 sE = HOOKED_tex(tc + vec2(0.0, texPt.y)).rgb;

#if HdrMode != 1
#if HdrMode == 2
    if (!isHDR)
#endif
    {
        // Clamp negative values (e.g. from prior chroma/color conversions).
        sA = max(sA, vec3(0.0));
        sB = max(sB, vec3(0.0));
        sC = max(sC, vec3(0.0));
        sD = max(sD, vec3(0.0));
        sE = max(sE, vec3(0.0));
    }
#endif

    // Threshold scales with squared luma amplitude: FastLuma is [0, 1] (1/256) vs
    // weighted 2x luma in [0, 2] (1/64, matching 4x larger dir^2).
#if FastLuma
    const float EASU_FLAT_DIR_THRESH = 1.0 / 256.0;
    float lA = sA.g;
    float lB = sB.g;
    float lC = sC.g;
    float lD = sD.g;
    float lE = sE.g;
#else
    const float EASU_FLAT_DIR_THRESH = 1.0 / 64.0;
    float lA = dot(sA, easuLumaW);
    float lB = dot(sB, easuLumaW);
    float lC = dot(sC, easuLumaW);
    float lD = dot(sD, easuLumaW);
    float lE = dot(sE, easuLumaW);
#endif

    vec2 dir = vec2(0.0);
    float len = 0.0;
    fsrEasuSet(dir, len, 1.0, lA, lB, lC, lD, lE);

    float dirR = dot(dir, dir);
    if (dirR < EASU_FLAT_DIR_THRESH) {
        pix = sC;
    } else {
    #if FastMath
    dir *= approxRsq(dirR);
#else
    dir *= inversesqrt(dirR);
#endif

        vec2 fp = floor(ppInit);
        vec2 pp = ppInit - fp;
        vec2 bcR, bcG, bcB;
        vec4 ijfeR, ijfeG, ijfeB;
        vec4 klhgR, klhgG, klhgB;
        vec2 onR, onG, onB;
        fsrEasuFetch12(
            fp, texPt, offP1, offP2, offP3, isHDR,
            bcR, bcG, bcB, ijfeR, ijfeG, ijfeB, klhgR, klhgG, klhgB, onR, onG, onB
        );
        pix = fsrEasuFilter(
            pp, dir, len,
            bcR, bcG, bcB, ijfeR, ijfeG, ijfeB, klhgR, klhgG, klhgB, onR, onG, onB
        );
    }
#else
    // Standard AMD EASU path: fetch all 12 taps first, then bilinearly blend 4
    // gradient analyses centered at texels f, g, j, k of the nearest 2x2 quad.
    vec2 fp = floor(ppInit);
    vec2 pp = ppInit - fp;

    vec2 bcR, bcG, bcB;
    vec4 ijfeR, ijfeG, ijfeB;
    vec4 klhgR, klhgG, klhgB;
    vec2 onR, onG, onB;
    fsrEasuFetch12(
        fp, texPt, offP1, offP2, offP3, isHDR,
        bcR, bcG, bcB, ijfeR, ijfeG, ijfeB, klhgR, klhgG, klhgB, onR, onG, onB
    );

#if FastLuma
    const float EASU_ZERO_THRESH = 1.0 / 131072.0;
    vec2 bcL   = bcG;
    vec4 ijfeL = ijfeG;
    vec4 klhgL = klhgG;
    vec2 onL   = onG;
#else
    const float EASU_ZERO_THRESH = 1.0 / 32768.0;
    vec2 bcL   = easuLumaW.x * bcR   + easuLumaW.y * bcG   + easuLumaW.z * bcB;
    vec4 ijfeL = easuLumaW.x * ijfeR + easuLumaW.y * ijfeG + easuLumaW.z * ijfeB;
    vec4 klhgL = easuLumaW.x * klhgR + easuLumaW.y * klhgG + easuLumaW.z * klhgB;
    vec2 onL   = easuLumaW.x * onR   + easuLumaW.y * onG   + easuLumaW.z * onB;
#endif

    float bL = bcL.x;
    float cL = bcL.y;
    float iL = ijfeL.x;
    float jL = ijfeL.y;
    float fL = ijfeL.z;
    float eL = ijfeL.w;
    float kL = klhgL.x;
    float lL = klhgL.y;
    float hL = klhgL.z;
    float gL = klhgL.w;
    float oL = onL.x;
    float nL = onL.y;

    vec2 invPP = 1.0 - pp;
    vec2 dir = vec2(0.0);
    float len = 0.0;
    fsrEasuSet(dir, len, invPP.x * invPP.y, bL, eL, fL, gL, jL);
    fsrEasuSet(dir, len,    pp.x * invPP.y, cL, fL, gL, hL, kL);
    fsrEasuSet(dir, len, invPP.x *    pp.y, fL, iL, jL, kL, nL);
    fsrEasuSet(dir, len,    pp.x *    pp.y, gL, jL, kL, lL, oL);

    float dirR = dot(dir, dir);
    bool zro = dirR < EASU_ZERO_THRESH;
#if FastMath
    dir = zro ? vec2(1.0, 0.0) : dir * approxRsq(dirR);
#else
    dir = zro ? vec2(1.0, 0.0) : dir * inversesqrt(dirR);
#endif

    pix = fsrEasuFilter(
        pp, dir, len,
        bcR, bcG, bcB, ijfeR, ijfeG, ijfeB, klhgR, klhgG, klhgB, onR, onG, onB
    );

#if PassthroughAlpha
    outAlpha = HOOKED_tex((ppInit + vec2(0.5)) * texPt).a;
#endif
#endif

#if PassthroughAlpha
    vec4 outColor = vec4(pix, outAlpha);
#else
    vec4 outColor = vec4(pix, 1.0);
#endif

#if (HdrMode > 0) && !rcasEnable
    // If RCAS is disabled, undo HDR Prepare here (invert Gamma 2.0 + SRTM) and
    // restore the stream's tagged transfer curve via delinearize().
    if (isHDR) {
        vec3 lin = outColor.rgb * outColor.rgb;
        lin = (2.0 * lin) / max(1.0 / 32768.0, 1.0 - max(lin.r, max(lin.g, lin.b)));
        outColor = delinearize(vec4(lin, outColor.a));
    }
#endif

    imageStore(out_image, pos, outColor);
}

void hook() {
    uvec2 gxy = remap8x8(gl_LocalInvocationID.x) + (gl_WorkGroupID.xy << 4u);
    ivec2 outSize = imageSize(out_image);

#if HdrMode == 1
    const bool isHDR = true;
#elif HdrMode == 2
    bool isHDR = linearize(vec4(1.0)).r > 1.5;
#else
    const bool isHDR = false;
#endif

#if !FastLuma
    // 2x weighted luma matches AMD's (0.5*R + G + 0.5*B) scale: BT.2020 for HDR,
    // Rec.709 for SDR.
    vec3 easuLumaW = isHDR ? vec3(0.5254, 1.3560, 0.1186) : vec3(0.4252, 1.4304, 0.1444);
#else
    vec3 easuLumaW = vec3(0.0);
#endif

    // Hoist workgroup-uniform coordinate steps and gather offsets outside pixel calls.
    vec2 texSize = HOOKED_size;
    vec2 texPt = HOOKED_pt;
    vec2 uvOrigin = HOOKED_map(ivec2(0, 0));
    vec2 ppStepX = (HOOKED_map(ivec2(8, 0)) - uvOrigin) * texSize;
    vec2 ppStepY = (HOOKED_map(ivec2(0, 8)) - uvOrigin) * texSize;
    vec2 pp0 = HOOKED_map(ivec2(gxy)) * texSize - vec2(0.5);

#ifdef HOOKED_gather
    vec2 offP1 = vec2(-1.0, 2.0) * texPt;
    vec2 offP2 = vec2( 1.0, 2.0) * texPt;
    vec2 offP3 = vec2( 0.0, 4.0) * texPt;
#else
    vec2 offP1 = vec2(0.0);
    vec2 offP2 = vec2(0.0);
    vec2 offP3 = vec2(0.0);
#endif

    fsrEasuPixel(ivec2(gxy),                     outSize, pp0,                     texPt, offP1, offP2, offP3, easuLumaW, isHDR);
    fsrEasuPixel(ivec2(gxy + uvec2(8u, 0u)),     outSize, pp0 + ppStepX,           texPt, offP1, offP2, offP3, easuLumaW, isHDR);
    fsrEasuPixel(ivec2(gxy + uvec2(8u, 8u)),     outSize, pp0 + ppStepX + ppStepY, texPt, offP1, offP2, offP3, easuLumaW, isHDR);
    fsrEasuPixel(ivec2(gxy + uvec2(0u, 8u)),     outSize, pp0 + ppStepY,           texPt, offP1, offP2, offP3, easuLumaW, isHDR);
}

//!DESC FidelityFX Super Resolution v1.1 (RCAS - RGB)
//!HOOK MAIN
//!BIND HOOKED
//!BIND FSR1_RGB_EASU
//!COMPUTE 16 16 64 1
//!WHEN rcasEnable 0 >

// =============================================================================
// Pass 2: RCAS (Robust Contrast-Adaptive Sharpening)
// =============================================================================
// Strictly gated by FSR1_RGB_EASU so it only runs when rcasEnable > 0 and
// EASU - RGB actually upscaled MAIN. Uses a shared-memory 18x18 tile (16x16
// interior + 1px border halo) so each texel is fetched from global memory only
// once per workgroup.

// Maximum negative filter lobe weight (-3/16) guarantees filter stability.
#define FSR_RCAS_LIMIT (0.25 - (1.0 / 16.0))
#define RCAS_NEED_LUMA rcasDenoise

#if FastMath && rcasDenoise
// AMD FidelityFX SDK medium-precision reciprocal approximation (1 Newton-Raphson step).
float approxRcpMed(float a) {
    float b = uintBitsToFloat(0x7ef19fffu - floatBitsToUint(a));
    return b * (-b * a + 2.0);
}
#endif

// Stride 19 avoids shared-memory bank conflicts on column accesses.
#if PassthroughAlpha
shared vec4 rcasTile[18][19];
#elif RCAS_NEED_LUMA && !FastLuma
// Precompute luma into .a during tile load so each pixel avoids 5 dot products.
shared vec4 rcasTile[18][19];
#else
shared vec3 rcasTile[18][19];
#endif

uvec2 remap8x8(uint a) {
    return uvec2((a >> 1u) & 7u, ((a >> 3u) & 6u) | (a & 1u));
}

void fsrRcasPixel(
    uvec2 localXY,
    ivec2 groupBase,
    ivec2 outSize,
    float sharp,
    vec3 lumaW,
    bool isHDR
) {
    ivec2 pos = groupBase + ivec2(localXY);
    if (pos.x >= outSize.x || pos.y >= outSize.y) {
        return;
    }

    uint sx = localXY.x + 1u;
    uint sy = localXY.y + 1u;

    // Read 5-tap '+' cross from shared memory:
    //     b
    //   d e f
    //     h
#if PassthroughAlpha
    vec3 b  = rcasTile[sy - 1u][sx].rgb;
    vec3 d  = rcasTile[sy][sx - 1u].rgb;
    vec4 ee = rcasTile[sy][sx];
    vec3 e  = ee.rgb;
    float alpha = ee.a;
    vec3 f  = rcasTile[sy][sx + 1u].rgb;
    vec3 h  = rcasTile[sy + 1u][sx].rgb;
#if RCAS_NEED_LUMA
#if FastLuma
    float bL = b.g;
    float dL = d.g;
    float eL = e.g;
    float fL = f.g;
    float hL = h.g;
#else
    float bL = dot(b, lumaW);
    float dL = dot(d, lumaW);
    float eL = dot(e, lumaW);
    float fL = dot(f, lumaW);
    float hL = dot(h, lumaW);
#endif
#endif
#elif RCAS_NEED_LUMA && !FastLuma
    vec4 b4 = rcasTile[sy - 1u][sx];
    vec4 d4 = rcasTile[sy][sx - 1u];
    vec4 e4 = rcasTile[sy][sx];
    vec4 f4 = rcasTile[sy][sx + 1u];
    vec4 h4 = rcasTile[sy + 1u][sx];
    vec3 b = b4.rgb;
    vec3 d = d4.rgb;
    vec3 e = e4.rgb;
    vec3 f = f4.rgb;
    vec3 h = h4.rgb;
    float alpha = 1.0;
    float bL = b4.a;
    float dL = d4.a;
    float eL = e4.a;
    float fL = f4.a;
    float hL = h4.a;
#else
    vec3 b = rcasTile[sy - 1u][sx];
    vec3 d = rcasTile[sy][sx - 1u];
    vec3 e = rcasTile[sy][sx];
    vec3 f = rcasTile[sy][sx + 1u];
    vec3 h = rcasTile[sy + 1u][sx];
    float alpha = 1.0;
#if RCAS_NEED_LUMA
    float bL = b.g;
    float dL = d.g;
    float eL = e.g;
    float fL = f.g;
    float hL = h.g;
#endif
#endif

#if rcasDenoise
    // Estimate local noise/impulse ratio around center e, attenuating lobe up to 50%.
    float maxL = max(max(max(bL, dL), eL), max(fL, hL));
    float minL = min(min(min(bL, dL), eL), min(fL, hL));
    float nz = 0.25 * (bL + dL + fL + hL) - eL;
#if FastMath
    nz = clamp(abs(nz) * approxRcpMed(maxL - minL), 0.0, 1.0);
#else
    nz = clamp(abs(nz) / max(maxL - minL, 1e-7), 0.0, 1.0);
#endif
    nz = -0.5 * nz + 1.0;
#endif

    vec3 mn4 = min(min(b, d), min(f, h));
    vec3 mx4 = max(max(b, d), max(f, h));
    vec3 mn5 = min(mn4, e);
    vec3 mx5 = max(mx4, e);

    // Exact AMD RCAS per-channel [0, 1] clipping limit, taking the strictest channel across RGB.
    vec3 limit = min(mn5 / max(mx4, vec3(1e-7)), (1.0 - mx5) / max(1.0 - mn4, vec3(1e-7)));
    float lobe = -min(FSR_RCAS_LIMIT, 0.25 * min(limit.r, min(limit.g, limit.b))) * sharp;

#if rcasDenoise
    lobe *= nz;
#endif

    // Exact division avoids systematic darkening in inverse SRTM HDR output.
    float rcpL = 1.0 / (4.0 * lobe + 1.0);
#if rcasAntiRinging
    vec3 pix = clamp((lobe * (b + d + h + f) + e) * rcpL, mn5, mx5);
#else
    vec3 pix = clamp((lobe * (b + d + h + f) + e) * rcpL, vec3(0.0), vec3(1.0));
#endif

#if HdrMode > 0
    vec4 outColor;
    if (isHDR) {
        // Invert HDR Prepare: Gamma 2.0 -> linear, then inverse SRTM -> delinearize.
        vec3 lin = pix * pix;
        lin = (2.0 * lin) / max(1.0 / 32768.0, 1.0 - max(lin.r, max(lin.g, lin.b)));
        outColor = delinearize(vec4(lin, alpha));
    } else {
        outColor = vec4(pix, alpha);
    }
#else
    vec4 outColor = vec4(pix, alpha);
#endif

    imageStore(out_image, pos, outColor);
}

void loadRcasTile(uint idx, ivec2 tileOrigin, ivec2 maxCoord, vec3 lumaW) {
    // Fixed-point multiply-shift is exact for idx / 18 across 0..323.
    uint ty = (idx * 3641u) >> 16u;
    uint tx = idx - ty * 18u;
    ivec2 sampleCoord = clamp(tileOrigin + ivec2(int(tx), int(ty)), ivec2(0), maxCoord);
    vec4 texel = HOOKED_mul * texelFetch(HOOKED_raw, sampleCoord, 0);
    vec3 rgb = clamp(texel.rgb, vec3(0.0), vec3(1.0));
#if PassthroughAlpha
    rcasTile[ty][tx] = vec4(rgb, texel.a);
#elif RCAS_NEED_LUMA && !FastLuma
    rcasTile[ty][tx] = vec4(rgb, dot(rgb, lumaW));
#else
    rcasTile[ty][tx] = rgb;
#endif
}

void hook() {
    ivec2 outSize = imageSize(out_image);
    ivec2 groupBase = ivec2(gl_WorkGroupID.xy << 4u);
    ivec2 tileOrigin = groupBase - ivec2(1);
    ivec2 maxCoord = outSize - ivec2(1);

#if HdrMode == 1
    const bool isHDR = true;
#elif HdrMode == 2
    bool isHDR = linearize(vec4(1.0)).r > 1.5;
#else
    const bool isHDR = false;
#endif

#if RCAS_NEED_LUMA && !FastLuma
    // Standard 1x BT.2020 (HDR) / Rec.709 (SDR) luma weights.
    vec3 lumaW = isHDR ? vec3(0.2627, 0.6780, 0.0593) : vec3(0.2126, 0.7152, 0.0722);
#else
    vec3 lumaW = vec3(0.0);
#endif

    // Cooperatively load the 18x18 texel tile across 64 threads (5 unconditional + 4 tail).
    uint lid = gl_LocalInvocationID.x;
    loadRcasTile(lid,        tileOrigin, maxCoord, lumaW);
    loadRcasTile(lid +  64u, tileOrigin, maxCoord, lumaW);
    loadRcasTile(lid + 128u, tileOrigin, maxCoord, lumaW);
    loadRcasTile(lid + 192u, tileOrigin, maxCoord, lumaW);
    loadRcasTile(lid + 256u, tileOrigin, maxCoord, lumaW);
    if (lid < 4u) {
        loadRcasTile(lid + 320u, tileOrigin, maxCoord, lumaW);
    }
    barrier();

    float sharp = exp2(-Sharpness);
    uvec2 localXY = remap8x8(gl_LocalInvocationID.x);

    fsrRcasPixel(localXY, groupBase, outSize, sharp, lumaW, isHDR);
    localXY.x += 8u;
    fsrRcasPixel(localXY, groupBase, outSize, sharp, lumaW, isHDR);
    localXY.y += 8u;
    fsrRcasPixel(localXY, groupBase, outSize, sharp, lumaW, isHDR);
    localXY.x -= 8u;
    fsrRcasPixel(localXY, groupBase, outSize, sharp, lumaW, isHDR);
}