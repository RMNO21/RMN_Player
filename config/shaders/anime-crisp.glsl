//!HOOK MAIN
//!BIND HOOKED
//!DESC RMN Anime Crisp v2 (Fast single-pass Anime4K-style line sharpening & ink darkening)

// Tuned for clearly visible crispness on 720p & 1080p anime with minimal GPU cost.
#define EDGE_SHARPEN 1.85     // Unsharp strength on detected outlines (higher = sharper)
#define LINE_DARKEN  0.22     // Subtle ink-line darkening for cleaner cel-shaded contrast
#define FLAT_DENOISE 0.32     // Smooths compression mosquito noise in flat anime fills
#define LINE_MIN     0.015    // Minimum edge contrast to protect flat areas
#define LINE_MAX     0.12     // Full edge mask threshold

float luma(vec3 c) {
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

    float lc  = luma(c);
    float ln  = luma(n);
    float ls  = luma(s);
    float lw  = luma(w);
    float le  = luma(e);
    float lnw = luma(nw);
    float lne = luma(ne);
    float lsw = luma(sw);
    float lse = luma(se);

    // Sobel gradient magnitude (accurately separates real anime ink lines from noise)
    float gx = -lnw - 2.0 * lw - lsw + lne + 2.0 * le + lse;
    float gy = -lnw - 2.0 * ln - lne + lsw + 2.0 * ls + lse;
    float grad = sqrt(gx * gx + gy * gy);
    float edge_mask = smoothstep(LINE_MIN, LINE_MAX, grad);

    // Soft 3x3 average for clean noise suppression on flat cel fills & unsharp base
    vec3 blur = (n + s + w + e) * 0.14 + (nw + ne + sw + se) * 0.06 + c * 0.20;
    float lblur = luma(blur);

    // 1) Flat regions: gently suppress H.264/HEVC blocking & ringing noise
    vec3 clean_flat = mix(c, blur, FLAT_DENOISE * (1.0 - edge_mask));

    // 2) Outlines: strong edge-aware unsharp boost with wide anti-ringing envelope
    float lmin = min(lc, min(min(ln, ls), min(lw, le)));
    float lmax = max(lc, max(max(ln, ls), max(lw, le)));
    float detail = lc - lblur;

    // Allow slightly stronger crispness beyond immediate neighbor min/max while preventing harsh halos
    float margin = (lmax - lmin) * 0.18;
    float l_sharp = clamp(lc + detail * EDGE_SHARPEN, max(0.0, lmin - margin), min(1.0, lmax + margin));

    // 3) Ink-line darkening: dark pixels sitting right on a strong Sobel edge get crisper & deeper
    float is_dark_line = smoothstep(0.0, 0.08, lblur - lc);
    float l_final = l_sharp - (is_dark_line * edge_mask * LINE_DARKEN * (0.25 + (1.0 - lc) * 0.75));
    l_final = clamp(l_final, 0.0, 1.0);

    // Apply luminance-only ratio to the edge-cleaned color (zero fake saturation shift)
    float l_base = max(luma(clean_flat), 0.0001);
    float target_l = mix(l_base, l_final, edge_mask);
    vec3 out_rgb = clamp(clean_flat * (target_l / l_base), 0.0, 1.0);

    return vec4(out_rgb, center.a);
}
