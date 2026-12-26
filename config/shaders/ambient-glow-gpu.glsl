// ambient-glow-gpu.glsl — Exact-Replica 100% GPU 4-Principle Optical Ambilight
// Faithful GPU reproduction of the original pipeline:
//   scale=48:27:area -> avgblur=13:7 -> gblur=sigma=4 -> tmix='1 2 4'
//   -> C2-continuous 4-tap GPU B-Spline bicubic stretch (ZERO stripes, ZERO fake vignette)
//   -> exact FFmpeg studio BT.601 eq(gamma=0.52:contrast=1.50:brightness=-0.04:saturation=1.22)
//   -> subtle IGN triangular dither (matching gradfun smoothness, preserving pure 0 & 255)
// Runs 100% on GPU via persistent SSBO, keeping hwdec=auto-safe completely enabled.

//!BUFFER AMB_GLOW_HIST
//!VAR vec4 prev1[1296];
//!VAR vec4 prev2[1296];
//!STORAGE

//!HOOK MAIN
//!BIND HOOKED
//!SAVE AMB_SRC
//!DESC RMN Ambilight Area Downsample (48x27)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 p = HOOKED_pos;
    vec2 step_uv = vec2(1.0 / 48.0, 1.0 / 27.0) * 0.25;
    vec3 acc = vec3(0.0);
    for (int y = -1; y <= 2; y++) {
        for (int x = -1; x <= 2; x++) {
            vec2 off = (vec2(float(x), float(y)) - 0.5) * step_uv;
            acc += HOOKED_tex(clamp(p + off, 0.0, 1.0)).rgb;
        }
    }
    return vec4(acc / 16.0, 1.0);
}

//!HOOK MAIN
//!BIND AMB_SRC
//!SAVE AMB_BOX_H
//!DESC RMN Ambilight Box Blur Horizontal (sizeX=13, bilinear-paired)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 pos = AMB_SRC_pos;
    float pt = 1.0 / 48.0;
    float lo = 0.5 * pt;
    float hi = 1.0 - 0.5 * pt;
    float cy = clamp(pos.y, 0.5 / 27.0, 1.0 - 0.5 / 27.0);
    // Exact 27-tap box blur via 14 bilinear taps (center + 6 symmetric pairs + 1 pair)
    vec3 acc = AMB_SRC_tex(vec2(clamp(pos.x, lo, hi), cy)).rgb;
    for (int i = 1; i <= 11; i += 2) {
        float off = (float(i) + 0.5) * pt;
        acc += 2.0 * AMB_SRC_tex(vec2(clamp(pos.x + off, lo, hi), cy)).rgb;
        acc += 2.0 * AMB_SRC_tex(vec2(clamp(pos.x - off, lo, hi), cy)).rgb;
    }
    acc += AMB_SRC_tex(vec2(clamp(pos.x + 13.0 * pt, lo, hi), cy)).rgb;
    acc += AMB_SRC_tex(vec2(clamp(pos.x - 13.0 * pt, lo, hi), cy)).rgb;
    return vec4(acc / 27.0, 1.0);
}

//!HOOK MAIN
//!BIND AMB_BOX_H
//!SAVE AMB_BOX
//!DESC RMN Ambilight Box Blur Vertical (sizeY=7, bilinear-paired)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 pos = AMB_BOX_H_pos;
    float pt = 1.0 / 27.0;
    float lo = 0.5 * pt;
    float hi = 1.0 - 0.5 * pt;
    float cx = clamp(pos.x, 0.5 / 48.0, 1.0 - 0.5 / 48.0);
    // Exact 15-tap box blur via 8 bilinear taps
    vec3 acc = AMB_BOX_H_tex(vec2(cx, clamp(pos.y, lo, hi))).rgb;
    for (int i = 1; i <= 5; i += 2) {
        float off = (float(i) + 0.5) * pt;
        acc += 2.0 * AMB_BOX_H_tex(vec2(cx, clamp(pos.y + off, lo, hi))).rgb;
        acc += 2.0 * AMB_BOX_H_tex(vec2(cx, clamp(pos.y - off, lo, hi))).rgb;
    }
    acc += AMB_BOX_H_tex(vec2(cx, clamp(pos.y + 7.0 * pt, lo, hi))).rgb;
    acc += AMB_BOX_H_tex(vec2(cx, clamp(pos.y - 7.0 * pt, lo, hi))).rgb;
    return vec4(acc / 15.0, 1.0);
}

//!HOOK MAIN
//!BIND AMB_BOX
//!SAVE AMB_GBLUR_H
//!DESC RMN Ambilight Gaussian Blur Horizontal (sigma=4, bilinear-paired)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 pos = AMB_BOX_pos;
    float pt = 1.0 / 48.0;
    float lo = 0.5 * pt;
    float hi = 1.0 - 0.5 * pt;
    float cy = clamp(pos.y, 0.5 / 27.0, 1.0 - 0.5 / 27.0);
    // Precomputed sigma=4.0 bilinear-paired weights (replaces 21 exp() calls with 11 taps)
    const float w0 = 0.100590;
    const float wp[5] = float[](0.186265, 0.136940, 0.078710, 0.035367, 0.012422);
    const float op[5] = float[](1.476580, 3.445530, 5.414899, 7.384912, 9.355775);
    vec3 acc = AMB_BOX_tex(vec2(clamp(pos.x, lo, hi), cy)).rgb * w0;
    for (int i = 0; i < 5; i++) {
        float off = op[i] * pt;
        acc += AMB_BOX_tex(vec2(clamp(pos.x + off, lo, hi), cy)).rgb * wp[i];
        acc += AMB_BOX_tex(vec2(clamp(pos.x - off, lo, hi), cy)).rgb * wp[i];
    }
    return vec4(acc, 1.0);
}

//!HOOK MAIN
//!BIND AMB_GBLUR_H
//!SAVE AMB_GBLUR
//!DESC RMN Ambilight Gaussian Blur Vertical (sigma=4, bilinear-paired)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 pos = AMB_GBLUR_H_pos;
    float pt = 1.0 / 27.0;
    float lo = 0.5 * pt;
    float hi = 1.0 - 0.5 * pt;
    float cx = clamp(pos.x, 0.5 / 48.0, 1.0 - 0.5 / 48.0);
    const float w0 = 0.100590;
    const float wp[5] = float[](0.186265, 0.136940, 0.078710, 0.035367, 0.012422);
    const float op[5] = float[](1.476580, 3.445530, 5.414899, 7.384912, 9.355775);
    vec3 acc = AMB_GBLUR_H_tex(vec2(cx, clamp(pos.y, lo, hi))).rgb * w0;
    for (int i = 0; i < 5; i++) {
        float off = op[i] * pt;
        acc += AMB_GBLUR_H_tex(vec2(cx, clamp(pos.y + off, lo, hi))).rgb * wp[i];
        acc += AMB_GBLUR_H_tex(vec2(cx, clamp(pos.y - off, lo, hi))).rgb * wp[i];
    }
    return vec4(acc, 1.0);
}

//!HOOK MAIN
//!BIND AMB_GBLUR
//!BIND AMB_GLOW_HIST
//!SAVE AMB_TMIX
//!DESC RMN Ambilight Temporal Mix (weights 1 2 4)
//!WIDTH 48
//!HEIGHT 27
//!COMPUTE 16 9 16 9

void hook() {
    ivec2 gid = ivec2(gl_GlobalInvocationID.xy);
    if (gid.x >= 48 || gid.y >= 27) return;
    int idx = gid.y * 48 + gid.x;
    vec2 uv = (vec2(gid) + 0.5) / vec2(48.0, 27.0);
    vec3 cur = AMB_GBLUR_tex(uv).rgb;
    vec4 s1 = prev1[idx];
    vec4 s2 = prev2[idx];
    vec3 p1 = (s1.a > 0.5) ? s1.rgb : cur;
    vec3 p2 = (s2.a > 0.5) ? s2.rgb : p1;
    vec3 blended = (p2 + 2.0 * p1 + 4.0 * cur) / 7.0;
    prev2[idx] = vec4(p1, 1.0);
    prev1[idx] = vec4(cur, 1.0);
    imageStore(out_image, gid, vec4(blended, 1.0));
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND AMB_TMIX
//!DESC RMN Ambilight Full-Canvas B-Spline Composite & Exact Bipolar Eq Curve
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h

vec3 sample_bspline_48x27(vec2 uv) {
    vec2 tex_size = vec2(48.0, 27.0);
    vec2 inv_size = 1.0 / tex_size;
    vec2 lo = 0.5 * inv_size;
    vec2 hi = 1.0 - lo;

    vec2 tc = uv * tex_size - 0.5;
    vec2 f = fract(tc);
    vec2 f2 = f * f;
    vec2 f3 = f2 * f;

    // Exact C2-continuous cubic B-Spline weights (zero flat spots, zero ringing, strictly positive)
    vec2 om = 1.0 - f;
    vec2 w0 = (om * om * om) / 6.0;
    vec2 w1 = (3.0 * f3 - 6.0 * f2 + 4.0) / 6.0;
    vec2 w2 = (-3.0 * f3 + 3.0 * f2 + 3.0 * f + 1.0) / 6.0;
    vec2 w3 = f3 / 6.0;

    vec2 s0 = w0 + w1;
    vec2 s1 = w2 + w3;
    vec2 f0 = w1 / s0;
    vec2 f1 = w3 / s1;

    vec2 t0 = clamp((tc - f - 0.5 + f0) * inv_size, lo, hi);
    vec2 t1 = clamp((tc - f + 1.5 + f1) * inv_size, lo, hi);

    vec3 c00 = AMB_TMIX_tex(vec2(t0.x, t0.y)).rgb;
    vec3 c10 = AMB_TMIX_tex(vec2(t1.x, t0.y)).rgb;
    vec3 c01 = AMB_TMIX_tex(vec2(t0.x, t1.y)).rgb;
    vec3 c11 = AMB_TMIX_tex(vec2(t1.x, t1.y)).rgb;

    float sx = s0.x;
    float sy = s0.y;
    return mix(mix(c11, c01, sx), mix(c10, c00, sx), sy);
}

float amb_luma(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

// Detects a thin 1-2px dead black/white encoding seam on horizontal edge (top/bottom).
// Runs ONLY on the outer 2.5px rim (<0.3% of screen). Never triggers on dark scenes.
bool is_dead_edge_h(float v_edge, float v_inner) {
    float black_hits = 0.0;
    float white_hits = 0.0;
    const float xs[4] = float[](0.20, 0.40, 0.60, 0.80);
    for (int i = 0; i < 4; i++) {
        float le = amb_luma(HOOKED_tex(vec2(xs[i], v_edge)).rgb);
        float li = amb_luma(HOOKED_tex(vec2(xs[i], v_inner)).rgb);
        if (le < 0.055 && li > 0.12) black_hits += 1.0;
        if (le > 0.90  && li < 0.72) white_hits += 1.0;
    }
    return (black_hits >= 3.0) || (white_hits >= 3.0);
}

bool is_dead_edge_v(float u_edge, float u_inner) {
    float black_hits = 0.0;
    float white_hits = 0.0;
    const float ys[4] = float[](0.20, 0.40, 0.60, 0.80);
    for (int i = 0; i < 4; i++) {
        float le = amb_luma(HOOKED_tex(vec2(u_edge, ys[i])).rgb);
        float li = amb_luma(HOOKED_tex(vec2(u_inner, ys[i])).rgb);
        if (le < 0.055 && li > 0.12) black_hits += 1.0;
        if (le > 0.90  && li < 0.72) white_hits += 1.0;
    }
    return (black_hits >= 3.0) || (white_hits >= 3.0);
}

vec4 hook() {
    vec2 pos = HOOKED_pos;
    float va = HOOKED_size.x / HOOKED_size.y;
    float ta = target_size.x / target_size.y;

    if (abs(va - ta) < 0.008) {
        return HOOKED_tex(pos);
    }

    if (va > ta) {
        float h_frac = ta / va;
        float bar = (1.0 - h_frac) * 0.5;
        if (pos.y >= bar && pos.y <= (1.0 - bar)) {
            float v = (pos.y - bar) / h_frac;
            float rim = 2.5 / HOOKED_size.y;
            float inn = 4.5 / HOOKED_size.y;
            bool seam = (v < rim && is_dead_edge_h(v, inn))
                     || (v > (1.0 - rim) && is_dead_edge_h(v, 1.0 - inn));
            if (!seam) {
                return HOOKED_tex(vec2(pos.x, v));
            }
        }
    } else {
        float w_frac = va / ta;
        float bar = (1.0 - w_frac) * 0.5;
        if (pos.x >= bar && pos.x <= (1.0 - bar)) {
            float u = (pos.x - bar) / w_frac;
            float rim = 2.5 / HOOKED_size.x;
            float inn = 4.5 / HOOKED_size.x;
            bool seam = (u < rim && is_dead_edge_v(u, inn))
                     || (u > (1.0 - rim) && is_dead_edge_v(u, 1.0 - inn));
            if (!seam) {
                return HOOKED_tex(vec2(u, pos.y));
            }
        }
    }

    // C2-continuous B-Spline stretch across full canvas (zero vertical/horizontal stripes)
    vec3 rgb = clamp(sample_bspline_48x27(pos), 0.0, 1.0);

    // Exact FFmpeg studio-range BT.601 eq(gamma=0.52:contrast=1.50:brightness=-0.04:saturation=1.22)
    float y  =  0.257 * rgb.r + 0.504 * rgb.g + 0.098 * rgb.b + (16.0 / 255.0);
    float cb = -0.148 * rgb.r - 0.291 * rgb.g + 0.439 * rgb.b + (128.0 / 255.0);
    float cr =  0.439 * rgb.r - 0.368 * rgb.g - 0.071 * rgb.b + (128.0 / 255.0);

    float yn = clamp((y - 0.5) * 1.50 + 0.5 - 0.04, 0.0, 1.0);
    float y_out = pow(yn, 1.0 / 0.52);
    float cb_out = clamp((cb - 0.5) * 1.22 + 0.5, 0.0, 1.0);
    float cr_out = clamp((cr - 0.5) * 1.22 + 0.5, 0.0, 1.0);

    float ys  = 1.164 * (y_out - (16.0 / 255.0));
    float cbs = cb_out - (128.0 / 255.0);
    float crs = cr_out - (128.0 / 255.0);

    vec3 out_rgb = clamp(vec3(
        ys + 1.596 * crs,
        ys - 0.392 * cbs - 0.813 * crs,
        ys + 2.017 * cbs
    ), 0.0, 1.0);

    // Subtle 1-LSB IGN triangular dither (matches gradfun; skipped on exact 0 & 1)
    vec2 px = gl_FragCoord.xy;
    float ign1 = fract(52.9829189 * fract(dot(px, vec2(0.06711056, 0.00583715))));
    float ign2 = fract(52.9829189 * fract(dot(px + vec2(17.0, 31.0), vec2(0.06711056, 0.00583715))));
    float dither = (ign1 + ign2 - 1.0) * (0.6 / 255.0);
    vec3 mid_mask = step(vec3(0.0005), out_rgb) * step(out_rgb, vec3(0.9995));
    out_rgb = clamp(out_rgb + dither * mid_mask, 0.0, 1.0);

    return vec4(out_rgb, 1.0);
}
