// ambient-solid-compat.glsl — Portable Solid Ambient Fill (vo=gpu & vo=gpu-next compatible)
// Pure fragment shader without buffer or compute directives.

//!HOOK MAIN
//!BIND HOOKED
//!SAVE AMB_SOLID_C
//!DESC RMN Solid Ambient Fill Compat (1x1 Average)
//!WIDTH 1
//!HEIGHT 1

vec4 hook() {
    vec3 sum = vec3(0.0);
    for (int y = 0; y < 4; y++) {
        float v = (float(y) + 0.5) * 0.25;
        for (int x = 0; x < 4; x++) {
            float u = (float(x) + 0.5) * 0.25;
            sum += HOOKED_tex(vec2(u, v)).rgb;
        }
    }
    vec3 avg = clamp(sum / 16.0, 0.0, 1.0);
    // Subtle cinema darkening for comfortable framing
    return vec4(avg * 0.72, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND AMB_SOLID_C
//!DESC RMN Solid Ambient Fill Compat Composite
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
            float v = (pos.y - bar) / h_frac;
            return HOOKED_tex(vec2(pos.x, v));
        }
        return vec4(AMB_SOLID_C_tex(vec2(0.5, 0.5)).rgb, 1.0);
    } else {
        float w_frac = va / ta;
        float bar = (1.0 - w_frac) * 0.5;
        if (pos.x >= bar && pos.x <= (1.0 - bar)) {
            float u = (pos.x - bar) / w_frac;
            return HOOKED_tex(vec2(u, pos.y));
        }
        return vec4(AMB_SOLID_C_tex(vec2(0.5, 0.5)).rgb, 1.0);
    }
}
