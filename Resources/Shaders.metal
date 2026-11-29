// Resonance — shaders (compiled at runtime by the app).
//
// Styles: Haze (soft print that morphs from ambient to driving) and Rothko (color fields).
// Pass 1  sceneFragment : draws the active style(s) into an HDR texture, blending
//                         with the previous frame (feedback) so forms smear, bleed
//                         and evolve instead of just animating.
// Pass 2  postFragment  : bloom from mipmaps, tone mapping, chromatic aberration,
//                         vignette and film grain.

#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4 resolution; // w, h, 1/w, 1/h
    float4 time;       // t, dt, flow, -
    float4 weights;    // rothko, haze, -, -
    float4 bandsA;     // bass, lowMid, mid, high
    float4 bandsB;     // air, level, flux, beat
    float4 tempo;      // beatPhase, bpm, vibe, energySlow
    float4 rothko;     // split1, split2, third, gap
    float4 rothko2;    // marginX, marginY, roughness, seed
    float4 haze;       // blobCount, rMin, rMax, warp
    float4 haze2;      // halftone, streaks, scratches, seed
    float4 haze3;      // gradient, accent, misregistration, grain
    float4 misc;       // reset, centroid, output w, output h
    float4 hazeDyn;    // drive (0 ambient … 1 driving), haze clock, kick jitter seed, -
    float4 pal0, pal1, pal2, pal3;   // Rothko: ground, top, middle, bottom
    float4 hz0, hz1, hz2, hz3;       // Haze ink ramp: ground, halo, core, accent
    float4 haze4;      // composition: stretch (smears), flow (liquid ridges), cells (dot lattice), contour lines
    float4 haze5;      // print: ink dots (2nd-ink screen), spray (airbrush stipple), -, dot size
};

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VOut fullscreenVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

// ---------------------------------------------------------------- noise

float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

float vnoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash12(i), b = hash12(i + float2(1, 0));
    float c = hash12(i + float2(0, 1)), d = hash12(i + float2(1, 1));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float fbm(float2 p, int oct) {
    float s = 0.0, a = 0.5;
    const float2x2 m = float2x2(1.6, 1.2, -1.2, 1.6);
    for (int i = 0; i < oct; i++) {
        s += a * vnoise(p);
        p = m * p;
        a *= 0.5;
    }
    return s;
}

float2x2 rot(float a) {
    float c = cos(a), s = sin(a);
    return float2x2(c, s, -s, c);
}

// ---------------------------------------------------------------- Rothko fields

// Signed distance to a soft rectangle whose edges are frayed by noise.
float fieldSD(float2 p, float2 lo, float2 hi, float rough, float seed, float t, float shimmer) {
    float2 c = 0.5 * (lo + hi), h = 0.5 * (hi - lo);
    float nA = fbm(float2(p.x * 2.2, p.y * 5.0) + seed * 7.13 + float2(t * 0.021, -t * 0.013), 4) - 0.5;
    float nB = fbm(p * 22.0 + seed * 3.7 + float2(0.0, t * 0.05 + shimmer), 3) - 0.5;
    float2 d = abs(p - c) - h;
    float sd = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - 0.02;
    return sd + nA * rough + nB * rough * 0.45;
}

// Layered washes and horizontal brushwork inside a field; glows from within.
float3 paintField(float3 base, float2 p, float sd, float seed, float t, float glow) {
    float strokes = fbm(float2(p.x * 1.3, p.y * 12.0) + seed * 5.1 + float2(t * 0.006, 0.0), 5);
    float wash = fbm(p * 1.7 + seed * 2.3 + float2(-t * 0.012, t * 0.009), 4);
    float scumble = fbm(p * 6.0 + seed * 9.2 - t * 0.004, 3);
    float3 c = base * (0.74 + 0.48 * wash) * (0.88 + 0.24 * strokes);
    // a second, slightly warmer/lighter layer scumbled over the first
    float3 layer = base * float3(1.14, 1.06, 0.95);
    c = mix(c, layer, smoothstep(0.45, 0.75, scumble) * 0.45);
    float core = smoothstep(0.0, -0.22, sd);
    c *= 1.0 + glow * core;
    return c;
}

float3 rothkoScene(float2 uv, constant Uniforms& U) {
    float aspect = U.resolution.x * U.resolution.w;
    float2 p = float2(uv.x * aspect, 1.0 - uv.y);
    float t = U.time.z;
    float bass = U.bandsA.x, lowMid = U.bandsA.y, mid = U.bandsA.z, high = U.bandsA.w;
    float level = U.bandsB.y, beat = U.bandsB.w;

    float split1 = U.rothko.x, split2 = U.rothko.y, third = U.rothko.z, gap = U.rothko.w;
    float mx = U.rothko2.x, my = U.rothko2.y, rough = U.rothko2.z, seed = U.rothko2.w;

    // Ground: uneven stained canvas
    float g1 = fbm(p * 1.1 + seed + float2(t * 0.015, -t * 0.01), 5);
    float g2 = fbm(float2(p.x * 0.8, p.y * 6.0) + seed * 1.7, 4);
    float3 col = U.pal0.rgb * (0.68 + 0.5 * g1) * (0.93 + 0.14 * g2);
    float2 e = min(p, float2(aspect, 1.0) - p);
    col *= 0.78 + 0.22 * smoothstep(0.0, 0.3, min(e.x, e.y));

    float r = rough * (1.0 + 1.3 * mid + 0.7 * lowMid);
    float breath = 1.0 + 0.12 * bass + 0.05 * level + 0.05 * beat;
    float glow = 0.12 + 0.30 * bass + 0.1 * level;
    float feather = 0.012 + 0.03 * level + 0.012 * (0.5 + 0.5 * sin(t * 0.07));
    float shimmer = high * 0.6 + t * 0.02;

    float xl = mx, xr = aspect - mx;
    float gap2 = gap * third;

    float3 cBottom = mix(U.pal2.rgb, U.pal3.rgb, third);
    float3 cMiddle = U.pal2.rgb;
    float3 cTop = U.pal1.rgb;

    // bottom field
    float sdB = fieldSD(p, float2(xl, my), float2(xr, split2 - gap2 * 0.5), r, seed + 1.0, t, shimmer);
    // middle field — when there's no third field it extends down and swallows the bottom one
    float midLo = mix(my, split2 + gap2 * 0.5, third);
    float sdM = fieldSD(p, float2(xl, midLo), float2(xr, split1 - gap * 0.5), r, seed + 2.0, t, shimmer);
    // top field
    float sdT = fieldSD(p, float2(xl, split1 + gap * 0.5), float2(xr, 1.0 - my), r, seed + 3.0, t, shimmer);

    float sds[3] = { sdB, sdM, sdT };
    float3 cols[3] = { cBottom, cMiddle, cTop };
    float seeds[3] = { seed + 2.0, seed + 2.0, seed + 4.0 };   // bottom & middle share texture so they merge cleanly
    for (int i = 0; i < 3; i++) {
        float sd = sds[i];
        float3 fc = paintField(cols[i], p, sd, seeds[i], t, glow) * breath;
        fc = mix(fc, mix(fc, col, 0.35), smoothstep(-0.09, 0.0, sd));
        // luminous halo where paint thins out into the ground
        col += fc * 0.10 * exp(-max(sd, 0.0) * 35.0) * (0.6 + level);
        float m = 1.0 - smoothstep(-feather, feather, sd);
        m *= 0.93 + 0.07 * vnoise(p * 40.0 + seeds[i]);   // translucency: ground breathes through
        col = mix(col, fc, m);
    }

    // canvas weave
    float weave = fbm(p * float2(260.0, 240.0), 2);
    col *= 0.965 + 0.07 * weave;
    return col;
}

// ---------------------------------------------------------------- Haze (soft print)
//
// Drifting gaussian blobs build a scalar "ink density" field, domain-warped so the
// shapes stay organic. The density runs through a 4-stop ink ramp (ground → halo →
// core), which is what gives each blob its ringed halo. Paper, halftone, streaks,
// scratches and misregistration are added at full resolution in the post pass.

float3 hash32(float2 p) {
    float3 p3 = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yxz + 33.33);
    return fract((p3.xxy + p3.yzz) * p3.zyx);
}

float hazeField(float2 p, constant Uniforms& U, float t, float aspect) {
    float seed = U.haze2.w;
    float bass = U.bandsA.x, beat = U.bandsB.w;
    float D = U.hazeDyn.x;
    float count = U.haze.x + 5.0 * D;                          // driving prints get busier
    float stretch = U.haze4.x;
    float F = 0.0;
    for (int i = 0; i < 15; i++) {
        float wgt = clamp(count - float(i), 0.0, 1.0);        // fractional count → no pops
        if (wgt <= 0.0) break;
        float3 h = hash32(float2(float(i) * 7.31 + 1.7, 3.7));
        float sp = 0.3 + 0.5 * h.z;
        // seed only shifts phases, so changing it glides the blobs to a new arrangement
        float2 c = float2(sin(t * sp * 0.7 + 6.2831 * h.x + seed * (0.5 + h.y)) * 0.55 * aspect,
                          cos(t * sp * 0.55 + 6.2831 * h.y + seed * (0.3 + h.z)) * 0.42);
        float r = mix(U.haze.y, U.haze.z, h.z) * mix(1.0, 0.5, D)
                * (1.0 + 0.18 * bass * (0.5 + h.x) + 0.3 * beat * D * h.y);   // blobs punch on kicks
        float2 d = p - c;
        if (stretch > 0.01) {
            // smeared, out-of-focus streaks instead of round blobs
            d = rot(6.2831 * h.x + seed * 0.4 * (h.y - 0.5) + t * 0.06 * (h.z - 0.5)) * d;
            d *= float2(1.0 / (1.0 + 2.6 * stretch * (0.4 + 0.6 * h.y)), 1.0 + 0.45 * stretch);
        }
        F += wgt * (0.55 + 0.6 * h.y) * exp(-dot(d, d) / (r * r));
    }
    return F;
}

float3 hazeScene(float2 uv, constant Uniforms& U) {
    float aspect = U.resolution.x * U.resolution.w;
    float2 p = (uv - 0.5) * float2(aspect, -1.0);
    float t = U.hazeDyn.y;
    float mid = U.bandsA.z, level = U.bandsB.y;
    float seed = U.haze2.w;
    float D = U.hazeDyn.x;

    float warp = U.haze.w * (1.0 + 0.6 * mid);
    float2 w = float2(fbm(p * 1.3 + float2(t * 0.11, seed), 4),
                      fbm(p * 1.3 + float2(5.2, -t * 0.09 + seed * 0.7), 4)) - 0.5;
    float2 q = p + w * warp;

    float F = hazeField(q, U, t, aspect);
    F += (fbm(q * 2.2 + t * 0.05 + seed, 4) - 0.5) * 0.3;
    float bass = U.bandsA.x, beat = U.bandsB.w;

    // liquid: ridges of a twice-warped noise, like ink swirling in water
    float flow = U.haze4.y;
    if (flow > 0.01) {
        // marbled bands: a sine of twice-warped coordinates gives smooth ribbons, not blocky ridges
        float n1 = fbm(q * 0.8 + float2(seed * 1.7, t * 0.06), 3);
        float n2 = fbm(q * 1.3 + n1 * 1.4 + float2(-t * 0.045, seed), 3);
        float band = sin(11.0 * n2 + 1.6 * q.x + 0.8 * q.y + seed);
        float ridge = pow(0.5 + 0.5 * band, 2.2);
        float Ff = 0.15 + 1.0 * ridge * (0.8 + 0.4 * n1) + 0.12 * bass;
        F = mix(F, Ff, flow);
    }

    // cells: a loose lattice of ringed dots, each breathing on its own
    float cells = U.haze4.z;
    if (cells > 0.01) {
        float sc = 3.0 + 0.8 * sin(seed * 0.9);
        float2 g = q * sc + float2(seed * 0.7, t * 0.04);
        float2 gi = floor(g), gf = fract(g);
        float Fc = 0.0;
        for (int j = -1; j <= 1; j++) {
            for (int i = -1; i <= 1; i++) {
                float2 o = float2(i, j);
                float3 hh = hash32(gi + o + 11.3);
                float2 cp = o + 0.5 + 0.3 * sin(6.2831 * hh.xy + t * 0.3 * (0.5 + hh.z));
                float r = (0.17 + 0.13 * hh.z) * (0.55 + 0.9 * vnoise((gi + o) * 0.3 + seed))
                        * (1.0 + 0.2 * bass + 0.25 * beat * D * hh.y);
                float2 d = gf - cp;
                Fc += (0.75 + 0.5 * hh.y) * exp(-dot(d, d) / (r * r));
            }
        }
        F = mix(F, Fc + 0.12, cells);
    }

    float3 c0 = U.hz0.rgb, c1 = U.hz1.rgb, c2 = U.hz2.rgb, c3 = U.hz3.rgb;
    float3 col = mix(c0, c1, smoothstep(mix(0.12, 0.30, D), mix(0.55, 0.42, D), F));
    col = mix(col, c2, smoothstep(mix(0.62, 0.74, D), mix(1.05, 0.88, D), F));

    // some prints are a vertical gradient wash with the blobs floating in it
    float vg = smoothstep(-0.5, 0.5, p.y + 0.15 * sin(p.x * 1.7 + t * 0.2));
    col = mix(col, mix(c1, c3, vg), U.haze3.x * 0.6 * (1.0 - smoothstep(0.45, 0.95, F)));

    // a roaming accent glow
    float2 ac = float2(sin(t * 0.13 + seed) * 0.5 * aspect, cos(t * 0.11 + seed * 1.3) * 0.4);
    float A = exp(-dot(q - ac, q - ac) / 0.06);
    col = mix(col, c3, A * U.haze3.y);

    // contour lines traced around the ink, like a fine engraving
    float contour = U.haze4.w;
    if (contour > 0.01) {
        float v = F * 5.0;
        float dist = abs(fract(v + 0.5) - 0.5);
        float line = 1.0 - smoothstep(0.5, 1.6, dist / max(fwidth(v), 1e-4));
        col = mix(col, max(c1, c3) * 1.2 + 0.03, line * 0.38 * contour);
    }

    // ink density varies a little across the sheet
    col *= 0.93 + 0.12 * fbm(p * 3.0 + seed * 2.0, 3) + 0.06 * level;
    return col;
}

// ---------------------------------------------------------------- scene pass

fragment float4 sceneFragment(VOut in [[stage_in]],
                              constant Uniforms& U [[buffer(0)]],
                              texture2d<float> prev [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = in.uv;
    float wr = U.weights.x, wh = U.weights.y;
    float dt = U.time.y;

    float3 col = float3(0.0);
    float2 uvPrev = uv;

    if (wr > 0.001) col += rothkoScene(uv, U) * wr;
    if (wh > 0.001) col += hazeScene(uv, U) * wh;

    if (wr + wh > 0.001) {
        // paint / ink slowly creeps along a curl-noise flow field
        float aspect = U.resolution.x * U.resolution.w;
        float2 q = float2(uv.x * aspect, uv.y) * 1.4 + U.time.z * 0.03;
        const float e = 0.02;
        float n0 = fbm(q, 3);
        float nx = fbm(q + float2(e, 0.0), 3);
        float ny = fbm(q + float2(0.0, e), 3);
        float2 curl = float2(ny - n0, -(nx - n0)) / e;
        uvPrev += curl * 0.0009 * (1.0 + 2.0 * U.bandsB.y) * (dt * 60.0) * (wr + wh);
    }

    if (U.misc.x < 0.5) {
        float3 prevCol = prev.sample(s, uvPrev, level(0.0)).rgb;
        float persist = wr * 0.86 + wh * mix(0.82, 0.45, U.hazeDyn.x);
        persist = pow(max(persist, 0.0), dt * 60.0);
        col = mix(col, prevCol, persist);
    }
    return float4(max(col, 0.0), 1.0);
}

// ---------------------------------------------------------------- post pass

float3 softShoulder(float3 c) {
    float3 k = 0.8 + 0.2 * (1.0 - exp(-(c - 0.8) / 0.2));
    return select(c, k, c > 0.8);
}

fragment float4 postFragment(VOut in [[stage_in]],
                             constant Uniforms& U [[buffer(0)]],
                             texture2d<float> scene [[texture(0)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float2 uv = in.uv;
    float wr = U.weights.x, wh = U.weights.y;
    float beat = U.bandsB.w;
    float2 px = in.pos.xy;
    float outH = max(U.misc.w, 1.0);
    float pxScale = outH / 1000.0;            // keeps print textures the same size at any resolution
    float aspect = U.misc.z / outH;
    float2 dc = uv - 0.5;

    // Haze: riso-style plate misregistration
    float hD = U.hazeDyn.x;
    float ja = hash12(float2(U.hazeDyn.z, 4.1)) * 6.2831;   // a new direction every kick
    float2 mis = (float2(0.0022, -0.0014) * U.haze3.z + float2(cos(ja), sin(ja)) * 0.007 * beat * hD) * wh;
    float3 c;
    c.r = scene.sample(s, uv + mis, level(0.0)).r;
    c.g = scene.sample(s, uv, level(0.0)).g;
    c.b = scene.sample(s, uv - mis * 0.7, level(0.0)).b;

    // gentle bloom from the mip chain
    float3 b = scene.sample(s, uv, level(2.0)).rgb * 0.30
             + scene.sample(s, uv, level(3.5)).rgb * 0.30
             + scene.sample(s, uv, level(5.0)).rgb * 0.25
             + scene.sample(s, uv, level(6.5)).rgb * 0.15;
    c += max(b - 0.75, 0.0) * 0.3;

    c = softShoulder(c);

    if (wh > 0.001) {
        float seed = U.haze2.w;
        float3 h = c;
        // halftone screen
        float cell = max(3.0, 7.0 * pxScale);
        float2 hp = rot(0.26) * px / cell;
        float2 gc = fract(hp) - 0.5;
        float lum = dot(h, float3(0.3, 0.59, 0.11));
        float rad = 0.62 * sqrt(clamp(1.0 - sqrt(lum) * 0.9, 0.0, 1.0)) * (1.0 + 0.35 * U.bandsA.x * hD);
        float dotm = 1.0 - smoothstep(rad - 0.12, rad + 0.12, length(gc));
        float3 ht = mix(h * 1.18 + 0.02, h * 0.62, dotm);
        h = mix(h, ht, U.haze2.x);
        if (U.haze5.x > 0.01) {
            // a coarse dot screen printed in a second ink (the accent), sized by the image
            float cell2 = max(5.0, (10.0 + 8.0 * U.haze5.w) * pxScale);
            float2 ig = fract(rot(0.785) * px / cell2) - 0.5;
            float lumI = dot(h, float3(0.3, 0.59, 0.11));
            float dens = saturate(0.35 + 0.8 * (vnoise(px / (300.0 * pxScale) + seed) - 0.5) + 0.6 * (0.45 - lumI));
            float radI = 0.52 * sqrt(dens) * (1.0 + 0.25 * U.bandsA.x * hD);
            float dotI = 1.0 - smoothstep(radI - 0.07, radI + 0.07, length(ig));
            h = mix(h, U.hz3.rgb * (0.92 + 0.16 * hash12(floor(px) + 5.3)), dotI * 0.85 * U.haze5.x);
        }
        float streaks = U.haze2.y + 0.9 * beat * hD;          // kicks smear the print like a scanner glitch
        if (streaks > 0.01) {
        // vertical dash streaks
        float st = vnoise(float2(px.x / (2.5 * pxScale), px.y / (20.0 * pxScale) + seed * 40.0));
        h *= 1.0 + (st - 0.5) * 0.28 * streaks;
        }
        if (U.haze2.z > 0.01) {
        // scratches: a couple of hairlines wandering down the sheet
        float2 sp = float2(uv.x * aspect, uv.y);
        float l1 = abs(sp.x - (0.35 * aspect + 0.12 * sin(sp.y * 2.3 + seed) + 0.08 * sp.y));
        float l2 = abs(sp.x - (0.62 * aspect + 0.10 * sin(sp.y * 1.7 - seed * 1.3) - 0.12 * sp.y));
        float line = exp(-pow(l1 * outH / (1.1 * pxScale + 0.4), 2.0)) * smoothstep(0.1, 0.6, vnoise(float2(sp.y * 6.0, seed)))
                   + exp(-pow(l2 * outH / (0.9 * pxScale + 0.4), 2.0)) * smoothstep(0.3, 0.8, vnoise(float2(sp.y * 5.0, seed + 3.0)));
        h = mix(h, h * 1.25 + 0.035, saturate(line) * 0.55 * U.haze2.z);
        }
        if (U.haze5.y > 0.01) {
            // airbrush spray: clumpy speckle, dark flecks gather in the shadows, light in the highlights
            float2 sg = floor(px / max(1.0, 1.4 * pxScale));
            float clump = 0.6 + 0.8 * vnoise(px / (3.5 * pxScale) + 9.1);
            float lumS = sqrt(saturate(dot(h, float3(0.3, 0.59, 0.11))));
            float dark = step(hash12(sg + 31.7), (0.10 + 0.5 * (1.0 - lumS)) * clump);
            float lite = step(hash12(sg + 57.1), (0.08 + 0.35 * lumS) * clump);
            h *= 1.0 + U.haze5.y * (0.30 * lite - 0.38 * dark);
        }
        // paper: fibres, static tooth, dust
        float2 fp = rot(0.5) * px * float2(0.05, 0.35) / pxScale + seed;
        float fib = 0.65 * vnoise(fp) + 0.35 * vnoise(fp * 2.3 + 1.7);
        float tooth = hash12(floor(px)) - 0.5;
        float3 chroma = float3(hash12(floor(px) + 3.1), hash12(floor(px) + 7.7), hash12(floor(px) + 11.3)) - 0.5;
        float dust = step(0.9985, hash12(floor(px / max(1.0, 1.5 * pxScale)) + 17.0));
        h *= 1.0 + (fib - 0.5) * 0.10 * U.haze3.w + tooth * 0.17 * U.haze3.w + chroma * 0.06 * U.haze3.w;
        h = mix(h, h * 0.45, dust * 0.7);
        h *= 1.0 + (hash12(px + fract(U.time.x * 7.3) * 613.0) - 0.5) * 0.08 * hD;   // live grain when driving
        // ink on paper is never black
        h = mix(h, float3(0.86, 0.84, 0.80), 0.05);
        c = mix(c, h, wh);
    }

    // vignette
    float v = smoothstep(1.05, 0.2, length(dc * float2(1.0, 0.85)) * 1.25);
    c *= mix(mix(0.5, 0.78, wh), 1.0, v);

    // film grain
    float gr = hash12(px + fract(U.time.x * 13.7) * 917.0) - 0.5;
    c *= 1.0 + gr * (0.10 * wr + 0.05 * wh);

    return float4(max(c, 0.0), 1.0);
}
