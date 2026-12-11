// AutoColorKit — single shader translation unit (PLAN B.1). All kernels and helpers live here.
// Parameter block is a flat float array; indices are mirrored in GPUParameterBlock.swift.
#include <metal_stdlib>
using namespace metal;

// ---- Parameter indices (keep in sync with GPUParameterBlock.swift) ----
constant int P_M = 0;            // 9: encoded-linear source → graded linear DWG (row-major)
constant int P_IN_TF = 9;
constant int P_IN_REFWHITE = 10;
constant int P_IN_HLGPEAK = 11;
constant int P_IN_HLGGAMMA = 12;
constant int P_IN_RANGE = 13;    // 0 video, 1 full
constant int P_IN_KR = 14;
constant int P_IN_KB = 15;
constant int P_PIVOT = 16;
constant int P_CONTRAST = 17;
constant int P_LIFT = 18;        // 3
constant int P_GAMMAPOW = 21;    // 3
constant int P_GAIN = 24;        // 3
constant int P_SHADOWS = 27;
constant int P_HIGHLIGHTS = 28;
constant int P_SAT = 29;
constant int P_VIB = 30;
constant int P_LOOK_ON = 31;
constant int P_LOOK_K = 32;
constant int P_LOOK_SIZE = 33;
constant int P_RES_L_ON = 34;
constant int P_RES_R_ON = 35;
constant int P_RES_MIX = 36;
constant int P_RES_SIZE = 37;
constant int P_GRADE_ON = 38;
constant int P_OUT_MODE = 39;    // 0 filmic, 1 bypass, 2 HDR→SDR
constant int P_RMAX = 40;
constant int P_OUT_M = 41;       // 9: linear DWG → output primaries
constant int P_OUT_Y = 50;       // 3
constant int P_OUT_TF = 53;
constant int P_OUT_REFWHITE = 54;
constant int P_OUT_PEAK = 55;
constant int P_OUT_HLGGAMMA = 56;
constant int P_OUT_KR = 57;
constant int P_OUT_KB = 58;
constant int P_OUT_RANGE = 59;
constant int P_LOOK_DMIN = 60;   // 3
constant int P_LOOK_DMAX = 63;   // 3
constant int P_IN_BITS = 66;
constant int P_IN_FORMAT = 67;   // 0 biplanar YCbCr, 1 RGB texture
constant int P_IN_SITING = 68;   // 0 left, 1 center, 2 topLeft
constant int P_LOOK_PRESERVE = 69; // 1 = bypass out-of-domain inputs

// Transfer codes (TransferFunction order in Swift).
constant int TF_LINEAR = 0, TF_SRGB = 1, TF_P24 = 2, TF_BT1886 = 3, TF_PQ = 4, TF_HLG = 5,
             TF_DI = 6, TF_APPLELOG = 7, TF_SLOG3 = 8, TF_LOGC3 = 9, TF_CLOG3 = 10;

constant float3 DWG_Y = float3(0.27411851, 0.87363190, -0.14775041);
constant float3 REC2020_Y = float3(0.26270021, 0.67799807, 0.05930172);

static inline float spow(float x, float p) { return x >= 0.0f ? pow(x, p) : -pow(-x, p); }
static inline float sstep(float a, float b, float x) { float t = clamp((x - a) / (b - a), 0.0f, 1.0f); return t * t * (3.0f - 2.0f * t); }

static inline float3 mul3(constant float* P, int o, float3 v) {
    return float3(P[o] * v.x + P[o + 1] * v.y + P[o + 2] * v.z,
                  P[o + 3] * v.x + P[o + 4] * v.y + P[o + 5] * v.z,
                  P[o + 6] * v.x + P[o + 7] * v.y + P[o + 8] * v.z);
}
static inline float3 vec3(constant float* P, int o) { return float3(P[o], P[o + 1], P[o + 2]); }

// ---- DaVinci Intermediate ----
static inline float encodeDI(float l) { return l <= 0.00262409f ? l * 10.44426855f : (log2(l + 0.0075f) + 7.0f) * 0.07329248f; }
static inline float decodeDI(float v) { return v <= 0.02740668f ? v / 10.44426855f : exp2(v / 0.07329248f - 7.0f) - 0.0075f; }
static inline float3 encodeDI3(float3 v) { return float3(encodeDI(v.x), encodeDI(v.y), encodeDI(v.z)); }
static inline float3 decodeDI3(float3 v) { return float3(decodeDI(v.x), decodeDI(v.y), decodeDI(v.z)); }

// ---- PQ ----
static inline float decodePQ(float n) {
    const float m1 = 0.1593017578125f, m2 = 78.84375f, c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
    float p = pow(max(n, 0.0f), 1.0f / m2);
    float num = max(p - c1, 0.0f);
    float den = c2 - c3 * p;
    return 10000.0f * pow(num / max(den, 1e-12f), 1.0f / m1);
}
static inline float encodePQ(float nits) {
    const float m1 = 0.1593017578125f, m2 = 78.84375f, c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
    float y = clamp(nits / 10000.0f, 0.0f, 1.0f);
    float ym = pow(y, m1);
    return pow((c1 + c2 * ym) / (1.0f + c3 * ym), m2);
}

// ---- HLG ----
static inline float hlgOETF(float e) {
    return e <= 1.0f / 12.0f ? sqrt(3.0f * max(e, 0.0f)) : 0.17883277f * log(12.0f * e - 0.28466892f) + 0.55991073f;
}
static inline float hlgInvOETF(float v) {
    if (v <= 0.5f) { return v < 0.0f ? -(v * v) / 3.0f : (v * v) / 3.0f; }
    return (exp((v - 0.55991073f) / 0.17883277f) + 0.28466892f) / 12.0f;
}

// ---- Scene/SDR transfer decode/encode ----
static inline float decodeTF(int tf, float v) {
    switch (tf) {
        case TF_LINEAR: return v;
        case TF_SRGB: { float a = abs(v); float m = a <= 0.04045f ? a / 12.92f : pow((a + 0.055f) / 1.055f, 2.4f); return v < 0 ? -m : m; }
        case TF_P24: return spow(v, 2.4f);
        case TF_BT1886: return pow(max(v, 0.0f), 2.4f);
        case TF_DI: return decodeDI(v);
        case TF_APPLELOG: {
            const float R0 = -0.05641088f, c = 47.28711236f, beta = 0.00964052f, gam = 0.08550479f, delta = 0.69336945f;
            const float Pt = c * (0.01f - R0) * (0.01f - R0);
            if (v < 0) return R0;
            if (v < Pt) return sqrt(v / c) + R0;
            return exp2((v - delta) / gam) - beta;
        }
        case TF_SLOG3:
            return v >= 171.2102946929f / 1023.0f ? pow(10.0f, (v * 1023.0f - 420.0f) / 261.5f) * 0.19f - 0.01f
                                                  : (v * 1023.0f - 95.0f) * 0.01125f / (171.2102946929f - 95.0f);
        case TF_LOGC3:
            return v > 0.149658f ? (pow(10.0f, (v - 0.385537f) / 0.247190f) - 0.052272f) / 5.555556f : (v - 0.092809f) / 5.367655f;
        case TF_CLOG3: {
            float i = (v * 1023.0f - 64.0f) / 876.0f;
            float l;
            if (i < 0.097465473f) l = -(pow(10.0f, (0.12783901f - i) / 0.36726845f) - 1.0f) / 14.98325f;
            else if (i <= 0.15277891f) l = (i - 0.12512219f) / 1.9754798f;
            else l = (pow(10.0f, (i - 0.12240537f) / 0.36726845f) - 1.0f) / 14.98325f;
            return 0.9f * l;
        }
        default: return v;
    }
}
static inline float encodeSDR(int tf, float l) {
    switch (tf) {
        case TF_SRGB: { float a = abs(l); float m = a <= 0.0031308f ? 12.92f * a : 1.055f * pow(a, 1.0f / 2.4f) - 0.055f; return l < 0 ? -m : m; }
        case TF_BT1886: return pow(max(l, 0.0f), 1.0f / 2.4f);
        default: return spow(l, 1.0f / 2.4f);
    }
}

// ---- Input interpretation (A.3) ----
static inline float3 encodedToLinearSource(constant float* P, float3 e) {
    int tf = int(P[P_IN_TF]);
    if (tf == TF_PQ) {
        return float3(decodePQ(e.x), decodePQ(e.y), decodePQ(e.z)) / P[P_IN_REFWHITE];
    }
    if (tf == TF_HLG) {
        float3 E = float3(hlgInvOETF(e.x), hlgInvOETF(e.y), hlgInvOETF(e.z));
        float ys = max(dot(REC2020_Y, E), 0.0f);
        float s = ys > 0.0f ? P[P_IN_HLGPEAK] * pow(ys, P[P_IN_HLGGAMMA] - 1.0f) : 0.0f;
        return E * s / P[P_IN_REFWHITE];
    }
    return float3(decodeTF(tf, e.x), decodeTF(tf, e.y), decodeTF(tf, e.z));
}

// ---- Tetrahedral LUT (G.7) ----
static inline float3 lutNode(device const float4* lut, int size, int r, int g, int b) {
    return lut[r + size * (g + size * b)].xyz;
}
static inline float3 tetra(device const float4* lut, int size, float3 dmin, float3 dmax, float3 v) {
    float n = float(size - 1);
    float3 c = clamp((clamp(v, dmin, dmax) - dmin) / (dmax - dmin) * n, 0.0f, n);
    int3 base = min(int3(floor(c)), int3(size - 2));
    float3 f = c - float3(base);
    int a0, a1, a2;
    // Sort descending, ties R before G before B.
    if (f.x >= f.y) {
        if (f.y >= f.z) { a0 = 0; a1 = 1; a2 = 2; }
        else if (f.x >= f.z) { a0 = 0; a1 = 2; a2 = 1; }
        else { a0 = 2; a1 = 0; a2 = 1; }
    } else {
        if (f.x >= f.z) { a0 = 1; a1 = 0; a2 = 2; }
        else if (f.y >= f.z) { a0 = 1; a1 = 2; a2 = 0; }
        else { a0 = 2; a1 = 1; a2 = 0; }
    }
    int3 p1 = base; p1[a0] += 1;
    int3 p2 = p1; p2[a1] += 1;
    float fa = f[a0], fb = f[a1], fc = f[a2];
    float3 v0 = lutNode(lut, size, base.x, base.y, base.z);
    float3 v1 = lutNode(lut, size, p1.x, p1.y, p1.z);
    float3 v2 = lutNode(lut, size, p2.x, p2.y, p2.z);
    float3 v3 = lutNode(lut, size, base.x + 1, base.y + 1, base.z + 1);
    return (1.0f - fa) * v0 + (fa - fb) * v1 + (fb - fc) * v2 + fc * v3;
}

static inline bool inDomain(float3 v, float3 lo, float3 hi) { return all(v >= lo) && all(v <= hi); }

// ---- Primary grade A.4 steps 4–9 on DI ----
static inline float3 gradeDI(constant float* P, float3 lin, device const float4* look,
                             device const float4* resL, device const float4* resR) {
    float3 v = encodeDI3(lin);
    v = P[P_PIVOT] + (v - P[P_PIVOT]) * P[P_CONTRAST];
    float3 L = vec3(P, P_LIFT), gp = vec3(P, P_GAMMAPOW), Gn = vec3(P, P_GAIN);
    v = v * Gn + L * (1.0f - v);
    v = float3(spow(v.x, gp.x), spow(v.y, gp.y), spow(v.z, gp.z));
    float yc = clamp(dot(DWG_Y, v), 0.0f, 1.0f);
    float ws = 1.0f - sstep(0.05f, 0.45f, yc);
    float wh = sstep(0.50f, 0.90f, yc);
    v += P[P_SHADOWS] * 0.12f * ws + P[P_HIGHLIGHTS] * 0.12f * wh;
    float y = dot(DWG_Y, v);
    float3 c = v - y;
    float sEst = clamp(length(c) / 0.35f, 0.0f, 1.0f);
    float satMult = max(0.0f, P[P_SAT] + P[P_VIB] * 0.5f * (1.0f - sEst));
    v = y + c * satMult;
    if (P[P_LOOK_ON] > 0.5f) {
        float3 lo = vec3(P, P_LOOK_DMIN), hi = vec3(P, P_LOOK_DMAX);
        bool skip = P[P_LOOK_PRESERVE] > 0.5f && !inDomain(v, lo, hi);
        if (!skip) {
            float3 o = tetra(look, int(P[P_LOOK_SIZE]), lo, hi, v);
            v = mix(v, o, P[P_LOOK_K]);
        }
    }
    bool rl = P[P_RES_L_ON] > 0.5f, rr = P[P_RES_R_ON] > 0.5f;
    if (rl || rr) {
        int rs = int(P[P_RES_SIZE]);
        bool inside = inDomain(v, float3(0.0f), float3(1.0f));
        float3 a = (rl && inside) ? tetra(resL, rs, float3(0.0f), float3(1.0f), v) : v;
        float3 b = (rr && inside) ? tetra(resR, rs, float3(0.0f), float3(1.0f), v) : v;
        v = mix(a, b, P[P_RES_MIX]);
    }
    return v;
}

// ---- Output rendering A.6 ----
static inline float toneCurve(float y, float rMax) {
    float k = rMax <= 1.05f ? 0.60f : 0.80f * rMax;
    return y <= k ? y : k + (rMax - k) * ((y - k) / ((y - k) + (rMax - k)));
}

// HDR→SDR whole-range compression (mirrors OutputTransform.hdrCompress).
static inline float hdrCompress(float y) {
    const float scale = 0.206f, exponent = 0.73f, toe = 0.01f;
    if (y >= toe) return scale * powr(y, exponent);
    return scale * powr(toe, exponent) * (y / toe);
}

static inline float3 outputEncode(constant float* P, float3 rgb) {
    float rMax = P[P_RMAX];
    float3 o;
    // P_OUT_MODE: 0 = filmic rolloff, 1 = bypass, 2 = HDR→SDR.
    bool bypass = P[P_OUT_MODE] > 0.5f && P[P_OUT_MODE] < 1.5f;
    if (bypass) {
        o = mul3(P, P_OUT_M, rgb);
    } else {
        float yIn = max(dot(DWG_Y, rgb), 0.0f);
        float yMapped = P[P_OUT_MODE] > 1.5f ? hdrCompress(yIn) : yIn;
        float yOut = toneCurve(yMapped, rMax);
        float3 tm = yIn > 1e-6f ? rgb * (yOut / yIn) : rgb;
        float t = sstep(0.75f * rMax, rMax, yOut);
        tm = mix(tm, float3(yOut), 0.35f * t);
        o = mul3(P, P_OUT_M, tm);
        if (min(o.x, min(o.y, o.z)) < 0.0f) {
            float yo = max(dot(vec3(P, P_OUT_Y), o), 0.0f);
            float alpha = 1.0f;
            if (o.x < 0) alpha = min(alpha, yo / max(yo - o.x, 1e-6f));
            if (o.y < 0) alpha = min(alpha, yo / max(yo - o.y, 1e-6f));
            if (o.z < 0) alpha = min(alpha, yo / max(yo - o.z, 1e-6f));
            o = mix(float3(yo), o, alpha);
        }
    }
    int tf = int(P[P_OUT_TF]);
    float limit = (bypass && tf != TF_PQ && tf != TF_HLG) ? 1.0f : rMax;
    o = clamp(o, 0.0f, limit);
    float w = P[P_OUT_REFWHITE];
    float3 enc;
    if (tf == TF_PQ) {
        enc = float3(encodePQ(o.x * w), encodePQ(o.y * w), encodePQ(o.z * w));
    } else if (tf == TF_HLG) {
        float peak = P[P_OUT_PEAK], g = P[P_OUT_HLGGAMMA];
        float3 d = o * w;
        float yd = max(dot(REC2020_Y, d), 0.0f);
        float s = yd > 0.0f ? pow(yd / peak, (1.0f - g) / g) : 0.0f;
        float3 E = s * (d / peak);
        enc = float3(hlgOETF(E.x), hlgOETF(E.y), hlgOETF(E.z));
    } else {
        enc = float3(encodeSDR(tf, o.x), encodeSDR(tf, o.y), encodeSDR(tf, o.z));
    }
    return clamp(enc, 0.0f, 1.0f);
}

// ---- Input sampling ----
static inline float3 readEncodedRGB(constant float* P, texture2d<float, access::sample> plane0,
                                    texture2d<float, access::sample> plane1, uint2 gid) {
    constexpr sampler nearestS(coord::pixel, address::clamp_to_edge, filter::nearest);
    constexpr sampler linearS(coord::normalized, address::clamp_to_edge, filter::linear);
    if (P[P_IN_FORMAT] > 0.5f) {
        return plane0.sample(nearestS, float2(gid) + 0.5f).rgb;
    }
    float bits = P[P_IN_BITS];
    float yRaw = plane0.sample(nearestS, float2(gid) + 0.5f).r;
    // Chroma sample position in chroma-texel units for siting (C.2).
    float cx = float(gid.x) * 0.5f;
    float cy = float(gid.y) * 0.5f;
    int siting = int(P[P_IN_SITING]);
    if (siting == 0) { cy = (float(gid.y) - 0.5f) * 0.5f; }
    else if (siting == 1) { cx = (float(gid.x) - 0.5f) * 0.5f; cy = (float(gid.y) - 0.5f) * 0.5f; }
    float2 csize = float2(plane1.get_width(), plane1.get_height());
    float2 cRaw = plane1.sample(linearS, (float2(cx, cy) + 0.5f) / csize).rg;
    float yc, cb, cr;
    if (bits > 8.5f) {
        float yCode = round(yRaw * 65535.0f) / 64.0f;
        float2 cCode = round(cRaw * 65535.0f) / 64.0f;
        if (P[P_IN_RANGE] < 0.5f) { yc = (yCode - 64.0f) / 876.0f; cb = (cCode.x - 512.0f) / 896.0f; cr = (cCode.y - 512.0f) / 896.0f; }
        else { yc = yCode / 1023.0f; cb = (cCode.x - 512.0f) / 1023.0f; cr = (cCode.y - 512.0f) / 1023.0f; }
    } else {
        float yCode = yRaw * 255.0f;
        float2 cCode = cRaw * 255.0f;
        if (P[P_IN_RANGE] < 0.5f) { yc = (yCode - 16.0f) / 219.0f; cb = (cCode.x - 128.0f) / 224.0f; cr = (cCode.y - 128.0f) / 224.0f; }
        else { yc = yCode / 255.0f; cb = (cCode.x - 128.0f) / 255.0f; cr = (cCode.y - 128.0f) / 255.0f; }
    }
    float kr = P[P_IN_KR], kb = P[P_IN_KB], kg = 1.0f - kr - kb;
    float r = yc + 2.0f * (1.0f - kr) * cr;
    float b = yc + 2.0f * (1.0f - kb) * cb;
    float g = (yc - kr * r - kb * b) / kg;
    return float3(r, g, b);
}

// Full pipeline for one pixel → encoded output RGB.
static inline float3 renderPixel(constant float* P, float3 encodedIn, device const float4* look,
                                 device const float4* resL, device const float4* resR) {
    float3 lin = mul3(P, P_M, encodedToLinearSource(P, encodedIn));
    if (P[P_GRADE_ON] > 0.5f) {
        lin = decodeDI3(gradeDI(P, lin, look, resL, resR));
    }
    return outputEncode(P, lin);
}

// Kernel 1: render to an RGBA texture (BGRA8 or RGBA16F) of encoded output RGB.
kernel void renderToRGBA(constant float* P [[buffer(0)]],
                         device const float4* look [[buffer(1)]],
                         device const float4* resL [[buffer(2)]],
                         device const float4* resR [[buffer(3)]],
                         texture2d<float, access::sample> plane0 [[texture(0)]],
                         texture2d<float, access::sample> plane1 [[texture(1)]],
                         texture2d<float, access::write> outTex [[texture(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float3 e = readEncodedRGB(P, plane0, plane1, gid);
    outTex.write(float4(renderPixel(P, e, look, resL, resR), 1.0f), gid);
}

// Kernel 2: encoded RGB (intermediate) → luma plane (10-bit MSB aligned in r16Unorm, or r8Unorm).
kernel void rgbToLuma(constant float* P [[buffer(0)]],
                      texture2d<float, access::read> rgbTex [[texture(0)]],
                      texture2d<float, access::write> yTex [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= yTex.get_width() || gid.y >= yTex.get_height()) return;
    float3 c = rgbTex.read(gid).rgb;
    float kr = P[P_OUT_KR], kb = P[P_OUT_KB], kg = 1.0f - kr - kb;
    float y = kr * c.x + kg * c.y + kb * c.z;
    float code = P[P_OUT_RANGE] < 0.5f ? clamp(round(64.0f + 876.0f * y), 0.0f, 1023.0f)
                                       : clamp(round(1023.0f * y), 0.0f, 1023.0f);
    yTex.write(float4(code * 64.0f / 65535.0f), gid);
}

// Kernel 3: encoded RGB → 4:2:0 top-left co-sited chroma with [1/4,1/2,1/4] separable filter.
kernel void rgbToChroma(constant float* P [[buffer(0)]],
                        texture2d<float, access::read> rgbTex [[texture(0)]],
                        texture2d<float, access::write> cTex [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= cTex.get_width() || gid.y >= cTex.get_height()) return;
    int W = int(rgbTex.get_width()), H = int(rgbTex.get_height());
    int cx = int(gid.x) * 2, cy = int(gid.y) * 2;
    const float taps[3] = {0.25f, 0.5f, 0.25f};
    float kr = P[P_OUT_KR], kb = P[P_OUT_KB], kg = 1.0f - kr - kb;
    float cb = 0.0f, cr = 0.0f;
    for (int j = -1; j <= 1; j++) {
        int yy = clamp(cy + j, 0, H - 1);
        for (int i = -1; i <= 1; i++) {
            int xx = clamp(cx + i, 0, W - 1);
            float3 c = rgbTex.read(uint2(xx, yy)).rgb;
            float y = kr * c.x + kg * c.y + kb * c.z;
            float w = taps[i + 1] * taps[j + 1];
            cb += w * 0.5f * (c.z - y) / (1.0f - kb);
            cr += w * 0.5f * (c.x - y) / (1.0f - kr);
        }
    }
    float2 code = P[P_OUT_RANGE] < 0.5f ? clamp(round(512.0f + 896.0f * float2(cb, cr)), 0.0f, 1023.0f)
                                        : clamp(round(512.0f + 1023.0f * float2(cb, cr)), 0.0f, 1023.0f);
    cTex.write(float4(code * 64.0f / 65535.0f, 0.0f, 0.0f), gid);
}

// Kernel 4: linear DWG (identity grade) for every source pixel into a float4 buffer.
kernel void sourceToLinear(constant float* P [[buffer(0)]],
                           texture2d<float, access::sample> plane0 [[texture(0)]],
                           texture2d<float, access::sample> plane1 [[texture(1)]],
                           device float4* outBuf [[buffer(1)]],
                           constant uint2& dims [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dims.x || gid.y >= dims.y) return;
    float3 e = readEncodedRGB(P, plane0, plane1, gid);
    float3 lin = mul3(P, P_M, encodedToLinearSource(P, e));
    outBuf[gid.y * dims.x + gid.x] = float4(lin, 1.0f);
}

// Kernel 5: exact area-weighted box downsample of a float4 buffer (D.2).
kernel void boxDownsample(device const float4* src [[buffer(0)]],
                          device float4* dst [[buffer(1)]],
                          constant uint4& dims [[buffer(2)]], // srcW, srcH, dstW, dstH
                          uint2 gid [[thread_position_in_grid]]) {
    uint W = dims.x, H = dims.y, w = dims.z, h = dims.w;
    if (gid.x >= w || gid.y >= h) return;
    float x0 = float(gid.x) * float(W) / float(w), x1 = float(gid.x + 1) * float(W) / float(w);
    float y0 = float(gid.y) * float(H) / float(h), y1 = float(gid.y + 1) * float(H) / float(h);
    float3 acc = float3(0.0f);
    float wsum = 0.0f;
    for (int py = int(floor(y0)); py < int(ceil(y1)); py++) {
        float wy = min(float(py + 1), y1) - max(float(py), y0);
        for (int px = int(floor(x0)); px < int(ceil(x1)); px++) {
            float wx = min(float(px + 1), x1) - max(float(px), x0);
            acc += src[uint(py) * W + uint(px)].xyz * (wx * wy);
            wsum += wx * wy;
        }
    }
    dst[gid.y * w + gid.x] = float4(acc / max(wsum, 1e-12f), 1.0f);
}
