//!HOOK MAIN
//!BIND HOOKED
//!DESC RMN Anime Crisp (Lightweight single-pass line sharpening & clean cel-shading)

#define STRENGTH 0.65
#define LINE_THRESHOLD 0.02

float get_luma(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

vec4 hook() {
    vec4 center = HOOKED_texOff(vec2(0.0, 0.0));
    vec3 c  = center.rgb;
    vec3 n  = HOOKED_texOff(vec2( 0.0, -1.0)).rgb;
    vec3 s  = HOOKED_texOff(vec2( 0.0,  1.0)).rgb;
    vec3 w  = HOOKED_texOff(vec2(-1.0,  0.0)).rgb;
    vec3 e  = HOOKED_texOff(vec2( 1.0,  0.0)).rgb;
    vec3 nw = HOOKED_texOff(vec2(-1.0, -1.0)).rgb;
    vec3 ne = HOOKED_texOff(vec2( 1.0, -1.0)).rgb;
    vec3 sw = HOOKED_texOff(vec2(-1.0,  1.0)).rgb;
    vec3 se = HOOKED_texOff(vec2( 1.0,  1.0)).rgb;

    float lc  = get_luma(c);
    float ln  = get_luma(n);
    float ls  = get_luma(s);
    float lw  = get_luma(w);
    float le  = get_luma(e);

    // Local min/max luminance for halo-free clamping
    float lmin = min(lc, min(min(ln, ls), min(lw, le)));
    float lmax = max(lc, max(max(ln, ls), max(lw, le)));
    float contrast = lmax - lmin;

    // Average neighborhood (3x3 soft kernel)
    vec3 blur = (n + s + w + e) * 0.15 + (nw + ne + sw + se) * 0.05 + c * 0.20;
    float lblur = get_luma(blur);

    // Detect crisp ink edges while leaving flat cel-shaded fills clean and noise-free
    float edge_mask = smoothstep(LINE_THRESHOLD, 0.14, contrast);
    float detail = lc - lblur;

    // Push dark line edges slightly deeper & brighten adjacent edge crisply (no saturation shift)
    float l_out = clamp(lc + detail * STRENGTH * edge_mask, lmin, lmax);
    float scale = (lc > 0.0001) ? (l_out / lc) : 1.0;

    return vec4(clamp(c * scale, 0.0, 1.0), center.a);
}
