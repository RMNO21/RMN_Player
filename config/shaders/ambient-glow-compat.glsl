// ambient-glow-compat.glsl — Portable Ambilight Glow Fill (vo=gpu & vo=gpu-next compatible)
// Pure fragment shader without buffer or compute directives.

//!HOOK MAIN
//!BIND HOOKED
//!SAVE AMB_GLOW_DS
//!DESC RMN Ambilight Compat Downsample (48x27)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 pos = HOOKED_pos;
    vec2 off = vec2(0.5 / 48.0, 0.5 / 27.0);
    vec3 c = HOOKED_tex(pos).rgb * 0.4;
    c += HOOKED_tex(clamp(pos + vec2( off.x,  off.y), 0.0, 1.0)).rgb * 0.15;
    c += HOOKED_tex(clamp(pos + vec2(-off.x,  off.y), 0.0, 1.0)).rgb * 0.15;
    c += HOOKED_tex(clamp(pos + vec2( off.x, -off.y), 0.0, 1.0)).rgb * 0.15;
    c += HOOKED_tex(clamp(pos + vec2(-off.x, -off.y), 0.0, 1.0)).rgb * 0.15;
    return vec4(clamp(c, 0.0, 1.0), 1.0);
}

//!HOOK MAIN
//!BIND AMB_GLOW_DS
//!SAVE AMB_GLOW_BH
//!DESC RMN Ambilight Compat Blur H (48x27)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 pos = AMB_GLOW_DS_pos;
    vec2 pt = vec2(1.0 / 48.0, 0.0);
    vec3 sum = AMB_GLOW_DS_tex(pos).rgb * 0.227027;
    float w1 = 0.1945946, w2 = 0.1216216, w3 = 0.054054, w4 = 0.016216;
    sum += (AMB_GLOW_DS_tex(clamp(pos + pt * 1.5, 0.0, 1.0)).rgb + AMB_GLOW_DS_tex(clamp(pos - pt * 1.5, 0.0, 1.0)).rgb) * w1;
    sum += (AMB_GLOW_DS_tex(clamp(pos + pt * 3.5, 0.0, 1.0)).rgb + AMB_GLOW_DS_tex(clamp(pos - pt * 3.5, 0.0, 1.0)).rgb) * w2;
    sum += (AMB_GLOW_DS_tex(clamp(pos + pt * 6.0, 0.0, 1.0)).rgb + AMB_GLOW_DS_tex(clamp(pos - pt * 6.0, 0.0, 1.0)).rgb) * w3;
    sum += (AMB_GLOW_DS_tex(clamp(pos + pt * 9.0, 0.0, 1.0)).rgb + AMB_GLOW_DS_tex(clamp(pos - pt * 9.0, 0.0, 1.0)).rgb) * w4;
    return vec4(clamp(sum, 0.0, 1.0), 1.0);
}

//!HOOK MAIN
//!BIND AMB_GLOW_BH
//!SAVE AMB_GLOW_BV
//!DESC RMN Ambilight Compat Blur V (48x27)
//!WIDTH 48
//!HEIGHT 27

vec4 hook() {
    vec2 pos = AMB_GLOW_BH_pos;
    vec2 pt = vec2(0.0, 1.0 / 27.0);
    vec3 sum = AMB_GLOW_BH_tex(pos).rgb * 0.227027;
    float w1 = 0.1945946, w2 = 0.1216216, w3 = 0.054054, w4 = 0.016216;
    sum += (AMB_GLOW_BH_tex(clamp(pos + pt * 1.5, 0.0, 1.0)).rgb + AMB_GLOW_BH_tex(clamp(pos - pt * 1.5, 0.0, 1.0)).rgb) * w1;
    sum += (AMB_GLOW_BH_tex(clamp(pos + pt * 3.5, 0.0, 1.0)).rgb + AMB_GLOW_BH_tex(clamp(pos - pt * 3.5, 0.0, 1.0)).rgb) * w2;
    sum += (AMB_GLOW_BH_tex(clamp(pos + pt * 6.0, 0.0, 1.0)).rgb + AMB_GLOW_BH_tex(clamp(pos - pt * 6.0, 0.0, 1.0)).rgb) * w3;
    sum += (AMB_GLOW_BH_tex(clamp(pos + pt * 9.0, 0.0, 1.0)).rgb + AMB_GLOW_BH_tex(clamp(pos - pt * 9.0, 0.0, 1.0)).rgb) * w4;
    return vec4(clamp(sum, 0.0, 1.0), 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND AMB_GLOW_BV
//!DESC RMN Ambilight Compat Full-Canvas Composite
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

    vec3 c00 = AMB_GLOW_BV_tex(vec2(t0.x, t0.y)).rgb;
    vec3 c10 = AMB_GLOW_BV_tex(vec2(t1.x, t0.y)).rgb;
    vec3 c01 = AMB_GLOW_BV_tex(vec2(t0.x, t1.y)).rgb;
    vec3 c11 = AMB_GLOW_BV_tex(vec2(t1.x, t1.y)).rgb;

    float sx = s0.x;
    float sy = s0.y;
    return mix(mix(c11, c01, sx), mix(c10, c00, sx), sy);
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
            return HOOKED_tex(vec2(pos.x, v));
        }
    } else {
        float w_frac = va / ta;
        float bar = (1.0 - w_frac) * 0.5;
        if (pos.x >= bar && pos.x <= (1.0 - bar)) {
            float u = (pos.x - bar) / w_frac;
            return HOOKED_tex(vec2(u, pos.y));
        }
    }

    vec3 rgb = clamp(sample_bspline_48x27(pos), 0.0, 1.0);

    // Subtle cinema Eq curve matching ambient-glow-gpu.glsl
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

    vec2 px = gl_FragCoord.xy;
    float ign1 = fract(52.9829189 * fract(dot(px, vec2(0.06711056, 0.00583715))));
    float ign2 = fract(52.9829189 * fract(dot(px + vec2(17.0, 31.0), vec2(0.06711056, 0.00583715))));
    float dither = (ign1 + ign2 - 1.0) * (0.6 / 255.0);
    vec3 mid_mask = step(vec3(0.0005), out_rgb) * step(out_rgb, vec3(0.9995));
    out_rgb = clamp(out_rgb + dither * mid_mask, 0.0, 1.0);

    return vec4(out_rgb, 1.0);
}
