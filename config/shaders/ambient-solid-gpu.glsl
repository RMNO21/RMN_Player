// ambient-solid-gpu.glsl — 100% GPU Ultra-Lightweight Adaptive Solid Ambient Fill
// Keeps hardware decoding (hwdec=auto-safe) active with zero CPU copyback, zero tpad RAM delay,
// and native libplacebo float16 dithering (zero banding).
// Requires video-aspect-override set to the target screen aspect ratio while active.

//!HOOK MAIN
//!BIND HOOKED
//!SAVE AMB_SOLID
//!DESC RMN Adaptive Peripheral Solid Color Sample (1x1)
//!WIDTH 1
//!HEIGHT 1

vec4 hook() {
    float va = HOOKED_size.x / HOOKED_size.y;
    float ta = target_size.x / target_size.y;
    bool is_lb = (va > ta);

    vec3 acc = vec3(0.0);
    float cnt = 0.0;

    if (is_lb) {
        // Sample top & bottom 12% peripheral bands (16x2 taps)
        for (int i = 0; i < 8; i++) {
            float u = (float(i) + 0.5) / 8.0;
            acc += HOOKED_tex(vec2(u, 0.04)).rgb;
            acc += HOOKED_tex(vec2(u, 0.10)).rgb;
            acc += HOOKED_tex(vec2(u, 0.90)).rgb;
            acc += HOOKED_tex(vec2(u, 0.96)).rgb;
            cnt += 4.0;
        }
    } else {
        // Sample left & right 12% peripheral bands (16x2 taps)
        for (int i = 0; i < 8; i++) {
            float v = (float(i) + 0.5) / 8.0;
            acc += HOOKED_tex(vec2(0.04, v)).rgb;
            acc += HOOKED_tex(vec2(0.10, v)).rgb;
            acc += HOOKED_tex(vec2(0.90, v)).rgb;
            acc += HOOKED_tex(vec2(0.96, v)).rgb;
            cnt += 4.0;
        }
    }

    vec3 col = acc / max(cnt, 1.0);
    // Subtle YouTube-style darkening & gentle desaturation so the video stays dominant
    float luma = dot(col, vec3(0.2126, 0.7152, 0.0722));
    col = mix(vec3(luma), col, 0.78);
    col = clamp(col * 0.42, 0.0, 1.0);
    return vec4(col, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND AMB_SOLID
//!DESC RMN Adaptive Solid Fill Composite
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h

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
            return HOOKED_tex(vec2(pos.x, (pos.y - bar) / h_frac));
        }
        return vec4(AMB_SOLID_tex(vec2(0.5, 0.5)).rgb, 1.0);
    } else {
        float w_frac = va / ta;
        float bar = (1.0 - w_frac) * 0.5;
        if (pos.x >= bar && pos.x <= (1.0 - bar)) {
            return HOOKED_tex(vec2((pos.x - bar) / w_frac, pos.y));
        }
        return vec4(AMB_SOLID_tex(vec2(0.5, 0.5)).rgb, 1.0);
    }
}
