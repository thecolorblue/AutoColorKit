// AutoColorKit — single shader translation unit (PLAN B.1). All kernels and helpers live here.
//
// Layout:
//   1. Shared per-op functions (transfer curves, matrices, A.4 primary grade, A.6 output mapping, G.7 tetrahedral
//      sampling, Oklab creative ops, C.2 YCbCr reconstruction/quantization). Each piece of math exists once.
//   2. Pipeline kernels (MetalColorProcessor): flat parameter block mirrored in GPUParameterBlock.swift.
//   3. Look uber-kernel (LookCompiler): op types are [[function_constant]]s; parameters live in a uniform buffer whose
//      layout is mirrored in LookGPUEncoding.swift.
//   4. HDR statistics reductions (H.4 256-thread shared-memory binary tree).
#include <metal_stdlib>
using namespace metal;

// =====================================================================================================================
// 1. Shared per-op functions
// =====================================================================================================================

// Transfer codes (TransferFunction declaration order in Swift).
constant int TF_LINEAR = 0, TF_SRGB = 1, TF_P24 = 2, TF_BT1886 = 3, TF_PQ = 4, TF_HLG = 5,
             TF_DI = 6, TF_APPLELOG = 7, TF_SLOG3 = 8, TF_LOGC3 = 9, TF_CLOG3 = 10, TF_ACESCC = 11, TF_ACESCCT = 12;

constant float3 DWG_Y = float3(0.27411851, 0.87363190, -0.14775041);
constant float3 REC2020_Y = float3(0.26270021, 0.67799807, 0.05930172);
constant float3 REC709_LUMA = float3(0.2126, 0.7152, 0.0722);
constant float DI_MIDDLE_GREY = 0.33604327f;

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

// ---- PQ (nits) ----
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
// Display-linear (relative to reference white) ↔ HLG signal, including the BT.2100 OOTF.
static inline float3 hlgDecodeRelative(float3 v, float refWhite, float peak, float gamma) {
    float3 E = float3(hlgInvOETF(v.x), hlgInvOETF(v.y), hlgInvOETF(v.z));
    float ys = max(dot(REC2020_Y, E), 0.0f);
    float s = ys > 0.0f ? peak * pow(ys, gamma - 1.0f) : 0.0f;
    return E * s / refWhite;
}
static inline float3 hlgEncodeRelative(float3 o, float refWhite, float peak, float gamma) {
    float3 d = o * refWhite;
    float yd = max(dot(REC2020_Y, d), 0.0f);
    float s = yd > 0.0f ? pow(yd / peak, (1.0f - gamma) / gamma) : 0.0f;
    float3 E = s * (d / peak);
    return float3(hlgOETF(E.x), hlgOETF(E.y), hlgOETF(E.z));
}

// ---- Per-channel scene/SDR transfers ----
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
        case TF_ACESCC:
            if (v < (9.72f - 15.0f) / 17.52f) return (exp2(v * 17.52f - 9.72f) - exp2(-16.0f)) * 2.0f;
            if (v < (log2(65504.0f) + 9.72f) / 17.52f) return exp2(v * 17.52f - 9.72f);
            return 65504.0f;
        case TF_ACESCCT:
            return v <= 0.155251141552511f ? (v - 0.0729055341958355f) / 10.5402377416545f : exp2(v * 17.52f - 9.72f);
        default: return v;
    }
}
static inline float encodeTF(int tf, float l) {
    switch (tf) {
        case TF_LINEAR: return l;
        case TF_SRGB: { float a = abs(l); float m = a <= 0.0031308f ? 12.92f * a : 1.055f * pow(a, 1.0f / 2.4f) - 0.055f; return l < 0 ? -m : m; }
        case TF_P24: return spow(l, 1.0f / 2.4f);
        case TF_BT1886: return pow(max(l, 0.0f), 1.0f / 2.4f);
        case TF_DI: return encodeDI(l);
        case TF_APPLELOG: {
            const float R0 = -0.05641088f, c = 47.28711236f, beta = 0.00964052f, gam = 0.08550479f, delta = 0.69336945f;
            if (l < R0) return 0.0f;
            if (l < 0.01f) return c * (l - R0) * (l - R0);
            return gam * log2(l + beta) + delta;
        }
        case TF_SLOG3:
            return l >= 0.01125f ? (420.0f + log10((l + 0.01f) / 0.19f) * 261.5f) / 1023.0f
                                 : (l * (171.2102946929f - 95.0f) / 0.01125f + 95.0f) / 1023.0f;
        case TF_LOGC3:
            return l > 0.010591f ? 0.247190f * log10(5.555556f * l + 0.052272f) + 0.385537f : 5.367655f * l + 0.092809f;
        case TF_CLOG3: {
            float x = l / 0.9f;
            float i;
            if (x < -0.014f) i = -0.36726845f * log10(1.0f - 14.98325f * x) + 0.12783901f;
            else if (x <= 0.014f) i = 1.9754798f * x + 0.12512219f;
            else i = 0.36726845f * log10(14.98325f * x + 1.0f) + 0.12240537f;
            return (i * 876.0f + 64.0f) / 1023.0f;
        }
        case TF_ACESCC:
            if (l <= 0.0f) return (-16.0f + 9.72f) / 17.52f;
            if (l < exp2(-15.0f)) return (log2(exp2(-16.0f) + l * 0.5f) + 9.72f) / 17.52f;
            return (log2(l) + 9.72f) / 17.52f;
        case TF_ACESCCT:
            return l <= 0.0078125f ? 10.5402377416545f * l + 0.0729055341958355f : (log2(l) + 9.72f) / 17.52f;
        default: return l;
    }
}
static inline float3 decodeTF3(int tf, float3 v) { return float3(decodeTF(tf, v.x), decodeTF(tf, v.y), decodeTF(tf, v.z)); }
static inline float3 encodeTF3(int tf, float3 v) { return float3(encodeTF(tf, v.x), encodeTF(tf, v.y), encodeTF(tf, v.z)); }

// ---- Tetrahedral LUT (G.7) on float4 node buffers, `.cube` order (R fastest) ----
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
static inline float3 trilinear(device const float4* lut, int size, float3 dmin, float3 dmax, float3 v) {
    float n = float(size - 1);
    float3 c = clamp((clamp(v, dmin, dmax) - dmin) / (dmax - dmin) * n, 0.0f, n);
    int3 b = min(int3(floor(c)), int3(size - 2));
    float3 f = c - float3(b);
    float3 c00 = mix(lutNode(lut, size, b.x, b.y, b.z), lutNode(lut, size, b.x + 1, b.y, b.z), f.x);
    float3 c10 = mix(lutNode(lut, size, b.x, b.y + 1, b.z), lutNode(lut, size, b.x + 1, b.y + 1, b.z), f.x);
    float3 c01 = mix(lutNode(lut, size, b.x, b.y, b.z + 1), lutNode(lut, size, b.x + 1, b.y, b.z + 1), f.x);
    float3 c11 = mix(lutNode(lut, size, b.x, b.y + 1, b.z + 1), lutNode(lut, size, b.x + 1, b.y + 1, b.z + 1), f.x);
    return mix(mix(c00, c10, f.y), mix(c01, c11, f.y), f.z);
}
static inline float3 lut1d(device const float4* lut, int size, float3 dmin, float3 dmax, float3 v) {
    float n = float(size - 1);
    float3 x = clamp((v - dmin) / (dmax - dmin), 0.0f, 1.0f) * n;
    int3 i = min(int3(x), int3(size - 2));
    float3 f = x - float3(i);
    return float3(mix(lut[i.x].x, lut[i.x + 1].x, f.x), mix(lut[i.y].y, lut[i.y + 1].y, f.y), mix(lut[i.z].z, lut[i.z + 1].z, f.z));
}

static inline bool inDomain(float3 v, float3 lo, float3 hi) { return all(v >= lo) && all(v <= hi); }

// ---- A.4 primary grade steps 4–8 on DI (steps 1–3 are the caller's linear matrix) ----
struct PrimaryParams {
    float pivot, contrast;
    float3 lift, gammaPow, gain;
    float shadows, highlights, sat, vib;
};
static inline float3 primary_grade_di(float3 lin, PrimaryParams p) {
    float3 v = encodeDI3(lin);
    v = p.pivot + (v - p.pivot) * p.contrast;
    v = v * p.gain + p.lift * (1.0f - v);
    v = float3(spow(v.x, p.gammaPow.x), spow(v.y, p.gammaPow.y), spow(v.z, p.gammaPow.z));
    float yc = clamp(dot(DWG_Y, v), 0.0f, 1.0f);
    float ws = 1.0f - sstep(0.05f, 0.45f, yc);
    float wh = sstep(0.50f, 0.90f, yc);
    v += p.shadows * 0.12f * ws + p.highlights * 0.12f * wh;
    float y = dot(DWG_Y, v);
    float3 c = v - y;
    float sEst = clamp(length(c) / 0.35f, 0.0f, 1.0f);
    float satMult = max(0.0f, p.sat + p.vib * 0.5f * (1.0f - sEst));
    return y + c * satMult;
}

// ---- A.6 output mapping ----
static inline float toneCurveKnee(float y, float k, float rMax) {
    return y <= k ? y : k + (rMax - k) * ((y - k) / ((y - k) + (rMax - k)));
}
static inline float toneCurve(float y, float rMax) {
    return toneCurveKnee(y, rMax <= 1.05f ? 0.60f : 0.80f * rMax, rMax);
}
// HDR→SDR whole-range compression (mirrors OutputTransform.hdrCompress).
static inline float hdrCompress(float y) {
    const float scale = 0.261f, exponent = 0.87f, toe = 0.01f;
    if (y >= toe) return scale * powr(y, exponent);
    return scale * powr(toe, exponent) * (y / toe);
}
// A.6 step 1 in linear DWG (OutputTransform.toneMapDWG).
static inline float3 a6_tone_map(float3 rgb, float rMax, bool hdrToSDR) {
    float yIn = max(dot(DWG_Y, rgb), 0.0f);
    // HDR→SDR knee mirrors OutputTransform.HDRToSDR.knee.
    float yOut = hdrToSDR ? toneCurveKnee(hdrCompress(yIn), 0.79f, rMax) : toneCurve(yIn, rMax);
    float3 tm = yIn > 1e-6f ? rgb * (yOut / yIn) : rgb;
    float t = sstep(0.75f * rMax, rMax, yOut);
    return mix(tm, float3(yOut), 0.35f * t);
}
// A.6 step 2 negative-component desaturation (OutputTransform.desaturateNegative).
static inline float3 a6_desaturate_negative(float3 o, float3 outY) {
    if (min(o.x, min(o.y, o.z)) >= 0.0f) return o;
    float yo = max(dot(outY, o), 0.0f);
    float alpha = 1.0f;
    if (o.x < 0) alpha = min(alpha, yo / max(yo - o.x, 1e-6f));
    if (o.y < 0) alpha = min(alpha, yo / max(yo - o.y, 1e-6f));
    if (o.z < 0) alpha = min(alpha, yo / max(yo - o.z, 1e-6f));
    return mix(float3(yo), o, alpha);
}

// ---- C.2 YCbCr reconstruction (nearest-fetch 4 texels → integer dequantize → bilinear at declared siting) ----
struct YCbCrParams {
    float range;   // 0 video, 1 full
    float bits;    // 8 or 10
    float kr, kb;
    float siting;  // 0 left, 1 center, 2 topLeft
    float subY;    // 2 for 4:2:0, 1 for 4:2:2
    float pad0, pad1;
};
static inline float2 dequantizeChroma(float2 raw, YCbCrParams p) {
    if (p.bits > 8.5f) {
        float2 code = round(raw * 65535.0f / 64.0f);
        return p.range < 0.5f ? (code - 512.0f) / 896.0f : (code - 512.0f) / 1023.0f;
    }
    float2 code = round(raw * 255.0f);
    return p.range < 0.5f ? (code - 128.0f) / 224.0f : (code - 128.0f) / 255.0f;
}
static inline float dequantizeLuma(float raw, YCbCrParams p) {
    if (p.bits > 8.5f) {
        float code = round(raw * 65535.0f / 64.0f);
        return p.range < 0.5f ? (code - 64.0f) / 876.0f : code / 1023.0f;
    }
    float code = round(raw * 255.0f);
    return p.range < 0.5f ? (code - 16.0f) / 219.0f : code / 255.0f;
}
static inline float3 read_ycbcr(texture2d<float, access::read> yTex, texture2d<float, access::read> cTex, uint2 gid, YCbCrParams p) {
    float yc = dequantizeLuma(yTex.read(gid).r, p);
    float cx = float(gid.x) * 0.5f;
    float cy = float(gid.y) / p.subY;
    int siting = int(p.siting);
    if (p.subY > 1.5f) {
        if (siting == 0) { cy = (float(gid.y) - 0.5f) * 0.5f; }
        else if (siting == 1) { cx = (float(gid.x) - 0.5f) * 0.5f; cy = (float(gid.y) - 0.5f) * 0.5f; }
    } else if (siting == 1) {
        cx = (float(gid.x) - 0.5f) * 0.5f;
    }
    int W = int(cTex.get_width()), H = int(cTex.get_height());
    float fx0 = floor(cx), fy0 = floor(cy);
    float fx = cx - fx0, fy = cy - fy0;
    int x0 = clamp(int(fx0), 0, W - 1), x1 = clamp(int(fx0) + 1, 0, W - 1);
    int y0 = clamp(int(fy0), 0, H - 1), y1 = clamp(int(fy0) + 1, 0, H - 1);
    float2 c00 = dequantizeChroma(cTex.read(uint2(x0, y0)).rg, p), c10 = dequantizeChroma(cTex.read(uint2(x1, y0)).rg, p);
    float2 c01 = dequantizeChroma(cTex.read(uint2(x0, y1)).rg, p), c11 = dequantizeChroma(cTex.read(uint2(x1, y1)).rg, p);
    float2 c = mix(mix(c00, c10, fx), mix(c01, c11, fx), fy);
    float kr = p.kr, kb = p.kb, kg = 1.0f - kr - kb;
    float r = yc + 2.0f * (1.0f - kr) * c.y;
    float b = yc + 2.0f * (1.0f - kb) * c.x;
    float g = (yc - kr * r - kb * b) / kg;
    return float3(r, g, b);
}
// Quantization with ties away from zero (C.2), MSB-aligned for 10-bit 16-bit containers.
static inline float roundAway(float x) { return x >= 0.0f ? floor(x + 0.5f) : -floor(-x + 0.5f); }
static inline float quantizeLuma(float y, YCbCrParams p) {
    if (p.bits > 8.5f) {
        float code = p.range < 0.5f ? clamp(roundAway(64.0f + 876.0f * y), 0.0f, 1023.0f) : clamp(roundAway(1023.0f * y), 0.0f, 1023.0f);
        return code * 64.0f / 65535.0f;
    }
    float code = p.range < 0.5f ? clamp(roundAway(16.0f + 219.0f * y), 0.0f, 255.0f) : clamp(roundAway(255.0f * y), 0.0f, 255.0f);
    return code / 255.0f;
}
static inline float2 quantizeChroma(float2 c, YCbCrParams p) {
    if (p.bits > 8.5f) {
        float2 code = p.range < 0.5f ? clamp(float2(roundAway(512.0f + 896.0f * c.x), roundAway(512.0f + 896.0f * c.y)), 0.0f, 1023.0f)
                                     : clamp(float2(roundAway(512.0f + 1023.0f * c.x), roundAway(512.0f + 1023.0f * c.y)), 0.0f, 1023.0f);
        return code * 64.0f / 65535.0f;
    }
    float2 code = p.range < 0.5f ? clamp(float2(roundAway(128.0f + 224.0f * c.x), roundAway(128.0f + 224.0f * c.y)), 0.0f, 255.0f)
                                 : clamp(float2(roundAway(128.0f + 255.0f * c.x), roundAway(128.0f + 255.0f * c.y)), 0.0f, 255.0f);
    return code / 255.0f;
}
static inline float2 rgbToCbCr(float3 c, float kr, float kb) {
    float y = kr * c.x + (1.0f - kr - kb) * c.y + kb * c.z;
    return float2(0.5f * (c.z - y) / (1.0f - kb), 0.5f * (c.x - y) / (1.0f - kr));
}

// ---- Oklab creative helpers (matrices supplied in the uniform header so CPU and GPU use the same values) ----
struct OklabM { float3x3 dwgToLMS, lmsToDWG, m2, m2Inv; };
static inline float3 cbrt3(float3 v) { return float3(sign(v.x) * pow(abs(v.x), 1.0f / 3.0f), sign(v.y) * pow(abs(v.y), 1.0f / 3.0f), sign(v.z) * pow(abs(v.z), 1.0f / 3.0f)); }
static inline float3 oklab_from_dwg(float3 rgb, OklabM M) { return M.m2 * cbrt3(M.dwgToLMS * rgb); }
static inline float3 oklab_to_dwg(float3 lab, OklabM M) { float3 c = M.m2Inv * lab; return M.lmsToDWG * (c * c * c); }

// =====================================================================================================================
// 2. Pipeline kernels (flat parameter block; indices mirrored in GPUParameterBlock.swift)
// =====================================================================================================================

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
constant int P_LOOK_MODE = 70;   // 0 post-primary (DI), 1 complete output transform
constant int P_LOOK_TF = 71;     // look-LUT profile transfer code
constant int P_LOOK_M = 72;      // 9: linear DWG → look primaries
constant int P_LOOK_MINV = 81;   // 9: look primaries → linear DWG
// Total: 90 floats.

static inline float3 encodedToLinearSource(constant float* P, float3 e) {
    int tf = int(P[P_IN_TF]);
    if (tf == TF_PQ) return float3(decodePQ(e.x), decodePQ(e.y), decodePQ(e.z)) / P[P_IN_REFWHITE];
    if (tf == TF_HLG) return hlgDecodeRelative(e, P[P_IN_REFWHITE], P[P_IN_HLGPEAK], P[P_IN_HLGGAMMA]);
    return decodeTF3(tf, e);
}

static inline PrimaryParams pipelinePrimary(constant float* P) {
    PrimaryParams p;
    p.pivot = P[P_PIVOT]; p.contrast = P[P_CONTRAST];
    p.lift = vec3(P, P_LIFT); p.gammaPow = vec3(P, P_GAMMAPOW); p.gain = vec3(P, P_GAIN);
    p.shadows = P[P_SHADOWS]; p.highlights = P[P_HIGHLIGHTS]; p.sat = P[P_SAT]; p.vib = P[P_VIB];
    return p;
}

// DI ↔ look-LUT profile encoding (A.4 step 9; LookSpaceConverter).
static inline float3 diToLookSpace(constant float* P, float3 v) {
    int tf = int(P[P_LOOK_TF]);
    if (tf == TF_DI && P[P_LOOK_M] == 1.0f && P[P_LOOK_M + 4] == 1.0f && P[P_LOOK_M + 8] == 1.0f && P[P_LOOK_M + 1] == 0.0f) return v;
    return encodeTF3(tf, mul3(P, P_LOOK_M, decodeDI3(v)));
}
static inline float3 lookSpaceToDI(constant float* P, float3 e) {
    int tf = int(P[P_LOOK_TF]);
    if (tf == TF_DI && P[P_LOOK_M] == 1.0f && P[P_LOOK_M + 4] == 1.0f && P[P_LOOK_M + 8] == 1.0f && P[P_LOOK_M + 1] == 0.0f) return e;
    return encodeDI3(mul3(P, P_LOOK_MINV, decodeTF3(tf, e)));
}

// Steps 4–9 (+ residual blend). `outOOD` counts out-of-domain user-LUT samples.
static inline float3 gradeDI(constant float* P, float3 lin, device const float4* look,
                             device const float4* resL, device const float4* resR, thread bool& outOOD) {
    float3 v = primary_grade_di(lin, pipelinePrimary(P));
    if (P[P_LOOK_ON] > 0.5f && P[P_LOOK_MODE] < 0.5f) {
        float3 lo = vec3(P, P_LOOK_DMIN), hi = vec3(P, P_LOOK_DMAX);
        float3 e = diToLookSpace(P, v);
        bool inside = inDomain(e, lo, hi);
        outOOD = outOOD || !inside;
        bool skip = P[P_LOOK_PRESERVE] > 0.5f && !inside;
        if (!skip) {
            float3 o = tetra(look, int(P[P_LOOK_SIZE]), lo, hi, e);
            v = lookSpaceToDI(P, mix(e, o, P[P_LOOK_K]));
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

static inline float3 outputEncode(constant float* P, float3 rgb) {
    float rMax = P[P_RMAX];
    float3 o;
    bool bypass = P[P_OUT_MODE] > 0.5f && P[P_OUT_MODE] < 1.5f;
    if (bypass) {
        o = mul3(P, P_OUT_M, rgb);
    } else {
        o = a6_desaturate_negative(mul3(P, P_OUT_M, a6_tone_map(rgb, rMax, P[P_OUT_MODE] > 1.5f)), vec3(P, P_OUT_Y));
    }
    int tf = int(P[P_OUT_TF]);
    float limit = (bypass && tf != TF_PQ && tf != TF_HLG) ? 1.0f : rMax;
    o = clamp(o, 0.0f, limit);
    float w = P[P_OUT_REFWHITE];
    float3 enc;
    if (tf == TF_PQ) enc = float3(encodePQ(o.x * w), encodePQ(o.y * w), encodePQ(o.z * w));
    else if (tf == TF_HLG) enc = hlgEncodeRelative(o, w, P[P_OUT_PEAK], P[P_OUT_HLGGAMMA]);
    else enc = encodeTF3(tf, o);
    return clamp(enc, 0.0f, 1.0f);
}

static inline YCbCrParams pipelineInputYCbCr(constant float* P) {
    YCbCrParams p;
    p.range = P[P_IN_RANGE]; p.bits = P[P_IN_BITS]; p.kr = P[P_IN_KR]; p.kb = P[P_IN_KB];
    p.siting = P[P_IN_SITING]; p.subY = 2.0f; p.pad0 = 0; p.pad1 = 0;
    return p;
}
static inline YCbCrParams pipelineOutputYCbCr(constant float* P) {
    YCbCrParams p;
    p.range = P[P_OUT_RANGE]; p.bits = 10.0f; p.kr = P[P_OUT_KR]; p.kb = P[P_OUT_KB];
    p.siting = 2.0f; p.subY = 2.0f; p.pad0 = 0; p.pad1 = 0;
    return p;
}

static inline float3 readEncodedRGB(constant float* P, texture2d<float, access::read> plane0,
                                    texture2d<float, access::read> plane1, uint2 gid) {
    if (P[P_IN_FORMAT] > 0.5f) return plane0.read(gid).rgb;
    return read_ycbcr(plane0, plane1, gid, pipelineInputYCbCr(P));
}

// Full pipeline for one pixel → encoded output RGB.
static inline float3 renderPixel(constant float* P, float3 encodedIn, device const float4* look,
                                 device const float4* resL, device const float4* resR, thread bool& ood) {
    float3 lin = mul3(P, P_M, encodedToLinearSource(P, encodedIn));
    if (P[P_GRADE_ON] > 0.5f) {
        float3 di = gradeDI(P, lin, look, resL, resR, ood);
        if (P[P_LOOK_ON] > 0.5f && P[P_LOOK_MODE] > 0.5f) {
            // H.3 complete output transform: graded DI → LUT input encoding → LUT → encoded output (A.6 skipped).
            float3 lo = vec3(P, P_LOOK_DMIN), hi = vec3(P, P_LOOK_DMAX);
            float3 e = diToLookSpace(P, di);
            ood = ood || !inDomain(e, lo, hi);
            return clamp(tetra(look, int(P[P_LOOK_SIZE]), lo, hi, e), 0.0f, 1.0f);
        }
        lin = decodeDI3(di);
    }
    return outputEncode(P, lin);
}

// Kernel 1: render to an RGBA texture (BGRA8 or RGBA16F) of encoded output RGB.
kernel void renderToRGBA(constant float* P [[buffer(0)]],
                         device const float4* look [[buffer(1)]],
                         device const float4* resL [[buffer(2)]],
                         device const float4* resR [[buffer(3)]],
                         device atomic_uint* oodCounter [[buffer(4)]],
                         texture2d<float, access::read> plane0 [[texture(0)]],
                         texture2d<float, access::read> plane1 [[texture(1)]],
                         texture2d<float, access::write> outTex [[texture(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    bool ood = false;
    float3 e = readEncodedRGB(P, plane0, plane1, gid);
    outTex.write(float4(renderPixel(P, e, look, resL, resR, ood), 1.0f), gid);
    if (ood) atomic_fetch_add_explicit(oodCounter, 1u, memory_order_relaxed);
}

// Kernel 2: encoded RGB (intermediate) → luma plane (10-bit MSB aligned in r16Unorm).
kernel void rgbToLuma(constant float* P [[buffer(0)]],
                      texture2d<float, access::read> rgbTex [[texture(0)]],
                      texture2d<float, access::write> yTex [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= yTex.get_width() || gid.y >= yTex.get_height()) return;
    YCbCrParams q = pipelineOutputYCbCr(P);
    float3 c = rgbTex.read(gid).rgb;
    float y = q.kr * c.x + (1.0f - q.kr - q.kb) * c.y + q.kb * c.z;
    yTex.write(float4(quantizeLuma(y, q)), gid);
}

// Kernel 3: encoded RGB → 4:2:0 top-left co-sited chroma with [1/4,1/2,1/4] separable filter.
kernel void rgbToChroma(constant float* P [[buffer(0)]],
                        texture2d<float, access::read> rgbTex [[texture(0)]],
                        texture2d<float, access::write> cTex [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= cTex.get_width() || gid.y >= cTex.get_height()) return;
    YCbCrParams q = pipelineOutputYCbCr(P);
    int W = int(rgbTex.get_width()), H = int(rgbTex.get_height());
    int cx = int(gid.x) * 2, cy = int(gid.y) * 2;
    const float taps[3] = {0.25f, 0.5f, 0.25f};
    float2 acc = float2(0.0f);
    for (int j = -1; j <= 1; j++) {
        int yy = clamp(cy + j, 0, H - 1);
        for (int i = -1; i <= 1; i++) {
            int xx = clamp(cx + i, 0, W - 1);
            acc += taps[i + 1] * taps[j + 1] * rgbToCbCr(rgbTex.read(uint2(xx, yy)).rgb, q.kr, q.kb);
        }
    }
    cTex.write(float4(quantizeChroma(acc, q), 0.0f, 0.0f), gid);
}

// Kernel 4: linear DWG (identity grade) for every source pixel into a float4 buffer.
kernel void sourceToLinear(constant float* P [[buffer(0)]],
                           texture2d<float, access::read> plane0 [[texture(0)]],
                           texture2d<float, access::read> plane1 [[texture(1)]],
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

// =====================================================================================================================
// 3. Look uber-kernel (op types are function constants; layout mirrored in LookGPUEncoding.swift)
// =====================================================================================================================

constant int LK_CDL = 1, LK_MATRIX = 2, LK_CURVES = 3, LK_SATURATION = 6, LK_CONTRAST = 7, LK_RANGE = 8,
             LK_CLAMP = 9, LK_FILMFADE = 10, LK_SPLITTONE = 11, LK_HUESHAPING = 12, LK_PRIMARY = 13, LK_TRANSFER = 14,
             LK_GAMUT_DESAT = 16, LK_GAMUT_SOFT = 17, LK_LUT1D = 18, LK_LUT3D = 19, LK_BLEND_BEGIN = 20, LK_BLEND_MID = 21,
             LK_BLEND_END = 22, LK_TONEMAP_A6 = 23, LK_BT2390 = 24, LK_BT2446 = 25, LK_HDR10P = 26, LK_LOG = 27;

// Uniform header: [0,16) slot offsets; [16,52) Oklab matrices (dwgToLMS, lmsToDWG, m2, m2Inv; row-major).
constant int LKH_OKLAB = 16;

constant int lkCount [[function_constant(0)]];
constant int lkT0 [[function_constant(1)]];
constant int lkT1 [[function_constant(2)]];
constant int lkT2 [[function_constant(3)]];
constant int lkT3 [[function_constant(4)]];
constant int lkT4 [[function_constant(5)]];
constant int lkT5 [[function_constant(6)]];
constant int lkT6 [[function_constant(7)]];
constant int lkT7 [[function_constant(8)]];
constant int lkT8 [[function_constant(9)]];
constant int lkT9 [[function_constant(10)]];
constant int lkT10 [[function_constant(11)]];
constant int lkT11 [[function_constant(12)]];
constant int lkT12 [[function_constant(13)]];
constant int lkT13 [[function_constant(14)]];
constant int lkT14 [[function_constant(15)]];
constant int lkT15 [[function_constant(16)]];
// Input layout: 0 = RGBA texture, 1 = biplanar YCbCr. Output kernel selection is by kernel name.
constant int lkInput [[function_constant(17)]];

static inline int lk_type(int i) {
    switch (i) {
        case 0: return lkT0; case 1: return lkT1; case 2: return lkT2; case 3: return lkT3;
        case 4: return lkT4; case 5: return lkT5; case 6: return lkT6; case 7: return lkT7;
        case 8: return lkT8; case 9: return lkT9; case 10: return lkT10; case 11: return lkT11;
        case 12: return lkT12; case 13: return lkT13; case 14: return lkT14; default: return lkT15;
    }
}

static inline float3x3 mat3At(constant float* U, int o) {
    // Row-major storage → Metal column-major float3x3.
    return float3x3(float3(U[o], U[o + 3], U[o + 6]), float3(U[o + 1], U[o + 4], U[o + 7]), float3(U[o + 2], U[o + 5], U[o + 8]));
}
static inline OklabM lk_oklab(constant float* U) {
    OklabM m;
    m.dwgToLMS = mat3At(U, LKH_OKLAB); m.lmsToDWG = mat3At(U, LKH_OKLAB + 9);
    m.m2 = mat3At(U, LKH_OKLAB + 18); m.m2Inv = mat3At(U, LKH_OKLAB + 27);
    return m;
}

static inline float lk_curve(constant float* U, int o, int n, float v) {
    // o: start of this curve block (16 xs, 16 ys, 16 m0, 16 m1); n points.
    if (n < 2) return v;
    if (v <= U[o]) return U[o + 16] + U[o + 32] * (v - U[o]);
    if (v >= U[o + n - 1]) return U[o + 16 + n - 1] + U[o + 48 + n - 2] * (v - U[o + n - 1]);
    int i = 0;
    for (int k = 0; k < 14; k++) { if (i < n - 2 && v > U[o + i + 1]) i++; }
    float x0 = U[o + i], x1 = U[o + i + 1], h = x1 - x0;
    float t = (v - x0) / h, t2 = t * t, t3 = t2 * t;
    return (2 * t3 - 3 * t2 + 1) * U[o + 16 + i] + (t3 - 2 * t2 + t) * h * U[o + 32 + i]
         + (-2 * t3 + 3 * t2) * U[o + 16 + i + 1] + (t3 - t2) * h * U[o + 48 + i];
}

static inline float lk_bump(float deg, float center, float width) {
    float d = fmod(abs(deg - center), 360.0f);
    if (d > 180.0f) d = 360.0f - d;
    return 1.0f - sstep(0.0f, width, d);
}

static inline float3 lk_transfer(constant float* U, int o, float3 v) {
    int kind = int(U[o]);
    bool decode = U[o + 1] < 0.5f;
    if (kind < 20) return decode ? decodeTF3(kind, v) : encodeTF3(kind, v);
    if (kind == 20) { float p = decode ? U[o + 2] : 1.0f / U[o + 2]; return float3(spow(v.x, p), spow(v.y, p), spow(v.z, p)); }
    if (kind == 21) {
        float w = U[o + 2];
        return decode ? float3(decodePQ(v.x), decodePQ(v.y), decodePQ(v.z)) / w : float3(encodePQ(v.x * w), encodePQ(v.y * w), encodePQ(v.z * w));
    }
    return decode ? hlgDecodeRelative(v, U[o + 2], U[o + 3], U[o + 4]) : hlgEncodeRelative(v, U[o + 2], U[o + 3], U[o + 4]);
}

static inline float3 lk_scale_luminance(float3 rgb, float yNew, float y) { return y > 1e-9f ? rgb * (yNew / y) : rgb; }

struct LKSampled {
    device const float4* l3a; device const float4* l3b; device const float4* l1a; device const float4* l1b;
};

static inline float3 lk_apply_op(int type, constant float* U, int o, float3 v, LKSampled S) {
    switch (type) {
        case LK_MATRIX: return mul3(U, o, v) + float3(U[o + 9], U[o + 10], U[o + 11]);
        case LK_CDL: {
            float3 x = v * vec3(U, o) + vec3(U, o + 3);
            float3 p = vec3(U, o + 6);
            bool clampStyle = U[o + 10] < 0.5f;
            if (clampStyle) { x = clamp(x, 0.0f, 1.0f); x = pow(x, p); }
            else { x = float3(x.x < 0 ? x.x : pow(x.x, p.x), x.y < 0 ? x.y : pow(x.y, p.y), x.z < 0 ? x.z : pow(x.z, p.z)); }
            float y = dot(REC709_LUMA, x);
            x = y + (x - y) * U[o + 9];
            return clampStyle ? clamp(x, 0.0f, 1.0f) : x;
        }
        case LK_CURVES: {
            int b = o + 4;
            float3 x = float3(lk_curve(U, b + 64, int(U[o + 1]), v.x), lk_curve(U, b + 128, int(U[o + 2]), v.y), lk_curve(U, b + 192, int(U[o + 3]), v.z));
            int nm = int(U[o]);
            return nm >= 2 ? float3(lk_curve(U, b, nm, x.x), lk_curve(U, b, nm, x.y), lk_curve(U, b, nm, x.z)) : x;
        }
        case LK_SATURATION: { float y = dot(REC709_LUMA, v); return y + (v - y) * U[o]; }
        case LK_CONTRAST: {
            float a = U[o], p = U[o + 1], s = U[o + 2];
            float3 d = v - p;
            return p + d * a / (1.0f + (a - 1.0f) * min(abs(d) / 0.45f, 1.0f) * s);
        }
        case LK_RANGE: {
            float3 x = (v - U[o]) * ((U[o + 3] - U[o + 2]) / (U[o + 1] - U[o])) + U[o + 2];
            if (U[o + 4] > 0.5f) x = clamp(x, min(U[o + 2], U[o + 3]), max(U[o + 2], U[o + 3]));
            return x;
        }
        case LK_CLAMP: {
            float3 x = v;
            if (U[o] > 0.5f) x = max(x, U[o + 1]);
            if (U[o + 2] > 0.5f) x = min(x, U[o + 3]);
            return x;
        }
        case LK_FILMFADE: {
            float3 lin = decodeDI3(v);
            float yLin = dot(DWG_Y, lin);
            if (yLin <= 1e-7f) return v;
            float y = encodeDI(yLin);
            float c = U[o + 3], d = y - DI_MIDDLE_GREY;
            float s = DI_MIDDLE_GREY + d * c / (1.0f + (c - 1.0f) * min(abs(d) / 0.45f, 1.0f) * 0.6f);
            s += U[o] * (1.0f - sstep(0.0f, U[o + 1], s));
            float r = U[o + 2];
            if (r > 0.0f && s > 0.75f) { float e = s - 0.75f; s = 0.75f + e / (1.0f + r * e / 0.25f); }
            return encodeDI3(lin * (decodeDI(s) / yLin));
        }
        case LK_SPLITTONE: {
            float3 lin = decodeDI3(v);
            if (dot(DWG_Y, lin) <= 1e-7f) return v;
            OklabM M = lk_oklab(U);
            float3 lab = oklab_from_dwg(lin, M);
            float l = lab.x;
            float2 ab = lab.yz;
            float chroma = length(ab);
            float k = U[o + 11];
            ab *= (k + (1.0f - k) * (1.0f - sstep(0.04f, 0.16f, chroma))) * U[o + 10];
            float bal = U[o + 7] * 0.1f;
            float ws = 1.0f - sstep(0.25f + bal, 0.62f + bal, l);
            float wh = sstep(0.55f + bal, 0.95f + bal, l);
            float wm = max(0.0f, 1.0f - ws - wh);
            float2 tint = float2(U[o + 1], U[o + 2]) * ws + float2(U[o + 3], U[o + 4]) * wm + float2(U[o + 5], U[o + 6]) * wh;
            ab += tint * U[o];
            ab += float2(U[o + 8], U[o + 9]) * sstep(0.0f, 0.3f, l);
            return encodeDI3(oklab_to_dwg(float3(l, ab), M));
        }
        case LK_HUESHAPING: {
            float3 lin = decodeDI3(v);
            if (dot(DWG_Y, lin) <= 1e-7f) return v;
            OklabM M = lk_oklab(U);
            float3 lab = oklab_from_dwg(lin, M);
            float chroma = length(lab.yz);
            if (chroma <= 1e-5f) return v;
            float deg = fmod(atan2(lab.z, lab.y) * 57.29577951308232f + 360.0f, 360.0f);
            float gate = sstep(0.0f, 0.02f, chroma);
            float shift = 0.0f, sat = 1.0f, dl = 0.0f;
            int n = int(U[o]);
            for (int i = 0; i < 8; i++) {
                if (i >= n) break;
                int b = o + 1 + 5 * i;
                float w = lk_bump(deg, U[b], U[b + 1]) * gate;
                shift += w * U[b + 2];
                sat *= 1.0f + w * (U[b + 3] - 1.0f);
                dl += w * U[b + 4];
            }
            float r = (deg + shift) * 0.017453292519943295f;
            float2 nab = float2(cos(r), sin(r)) * chroma * max(sat, 0.0f);
            return encodeDI3(oklab_to_dwg(float3(lab.x + dl, nab), M));
        }
        case LK_PRIMARY: {
            PrimaryParams p;
            p.pivot = U[o + 9]; p.contrast = U[o + 10];
            p.lift = vec3(U, o + 11); p.gammaPow = vec3(U, o + 14); p.gain = vec3(U, o + 17);
            p.shadows = U[o + 20]; p.highlights = U[o + 21]; p.sat = U[o + 22]; p.vib = U[o + 23];
            return primary_grade_di(mul3(U, o, decodeDI3(v)), p);
        }
        case LK_TRANSFER: return lk_transfer(U, o, v);
        case LK_GAMUT_DESAT: return a6_desaturate_negative(v, vec3(U, o));
        case LK_GAMUT_SOFT: {
            float ach = max(v.x, max(v.y, v.z));
            if (ach == 0.0f) return v;
            float thr = U[o], power = U[o + 2], scale = U[o + 3];
            float3 d = (ach - v) / abs(ach);
            float3 x = max(d - thr, 0.0f) / scale;
            float3 cd = thr + scale * x / pow(1.0f + pow(x, power), 1.0f / power);
            float3 out = ach - cd * abs(ach);
            return float3(d.x > thr ? out.x : v.x, d.y > thr ? out.y : v.y, d.z > thr ? out.z : v.z);
        }
        case LK_LUT1D: {
            device const float4* t = U[o] < 0.5f ? S.l1a : S.l1b;
            return lut1d(t, int(U[o + 1]), vec3(U, o + 2), vec3(U, o + 5), v);
        }
        case LK_LUT3D: {
            bool slotA = U[o] < 0.5f;
            device const float4* t = slotA ? S.l3a : S.l3b;
            float3 x = v;
            if (U[o + 8] > 0.5f) x = lut1d(slotA ? S.l1a : S.l1b, int(U[o + 9]), vec3(U, o + 10), vec3(U, o + 13), v);
            float3 lo = vec3(U, o + 2), hi = vec3(U, o + 5);
            if (U[o + 17] > 0.5f && !inDomain(x, lo, hi)) return v;
            return U[o + 16] > 0.5f ? trilinear(t, int(U[o + 1]), lo, hi, x) : tetra(t, int(U[o + 1]), lo, hi, x);
        }
        case LK_TONEMAP_A6: return a6_tone_map(v, U[o], U[o + 1] > 0.5f);
        case LK_BT2390: {
            float y = dot(DWG_Y, v);
            float nits = max(y * U[o + 2], 0.0f);
            float pqSrc = encodePQ(U[o]);
            float e1 = clamp(encodePQ(nits) / pqSrc, 0.0f, 1.0f);
            float maxLum = encodePQ(U[o + 1]) / pqSrc;
            float ks = 1.5f * maxLum - 0.5f;
            float e2 = e1;
            if (e1 >= ks && ks < 1.0f) {
                float t = (e1 - ks) / (1.0f - ks), t2 = t * t, t3 = t2 * t;
                e2 = (2 * t3 - 3 * t2 + 1) * ks + (t3 - 2 * t2 + t) * (1.0f - ks) + (-2 * t3 + 3 * t2) * maxLum;
            }
            return lk_scale_luminance(v, decodePQ(clamp(e2, 0.0f, 1.0f) * pqSrc) / U[o + 2], y);
        }
        case LK_BT2446: {
            float y = dot(DWG_Y, v);
            float hdrPeak = U[o];
            float rhoS = 1.0f + 32.0f * pow(0.01f, 1.0f / 2.4f);
            float rhoH = 1.0f + 32.0f * pow(hdrPeak / 10000.0f, 1.0f / 2.4f);
            float ySDR = pow(clamp(y, 0.0f, 1.0f), 1.0f / 2.4f);
            float yc = log(1.0f + (rhoS - 1.0f) * ySDR) / log(rhoS);
            float knee1 = 1.077f * 0.7399f;
            float knee2 = -1.1510f * 0.9909f * 0.9909f + 2.7811f * 0.9909f - 0.6302f;
            float yp;
            if (yc <= knee1) yp = yc / 1.077f;
            else if (yc <= knee2) { float a = -1.1510f, b = 2.7811f, c = -0.6302f - yc; yp = (-b + sqrt(b * b - 4 * a * c)) / (2 * a); }
            else yp = 2.0f * yc - 1.0f;
            float yH = (pow(rhoH, yp) - 1.0f) / (rhoH - 1.0f);
            return lk_scale_luminance(v, pow(clamp(yH, 0.0f, 1.0f), 2.4f) * hdrPeak / U[o + 1], y);
        }
        case LK_HDR10P: {
            float y = dot(DWG_Y, v);
            float x = clamp(y * 203.0f / U[o + 19], 0.0f, 1.0f);
            float kx = U[o], ky = U[o + 1];
            int na = int(U[o + 2]);
            float outY;
            if (x <= kx || kx >= 1.0f) {
                outY = kx > 0.0f ? ky / kx * x : x;
            } else {
                float t = (x - kx) / (1.0f - kx);
                int n = na + 1;
                // Bernstein sum with P0 = 0, P1..Pna = anchors, Pn = 1.
                float bsum = 0.0f, binom = 1.0f;
                for (int k = 0; k <= 16; k++) {
                    if (k > n) break;
                    float pk = k == 0 ? 0.0f : (k == n ? 1.0f : U[o + 3 + k - 1]);
                    bsum += binom * pow(t, float(k)) * pow(1.0f - t, float(n - k)) * pk;
                    binom = binom * float(n - k) / float(k + 1);
                }
                outY = ky + (1.0f - ky) * bsum;
            }
            return lk_scale_luminance(v, outY * U[o + 18] / 203.0f, y);
        }
        case LK_LOG: {
            float base = U[o], ls = U[o + 1], lo = U[o + 2], ms = U[o + 3], mo = U[o + 4];
            bool hasBreak = U[o + 5] > 0.5f;
            float brk = U[o + 6];
            float lnb = log(base);
            float yb = ls * log(ms * brk + mo) / lnb + lo;
            float slope = ls * ms / ((ms * brk + mo) * lnb);
            float3 r;
            if (U[o + 7] < 0.5f) {
                for (int c = 0; c < 3; c++) {
                    float x = v[c];
                    r[c] = (hasBreak && x < brk) ? yb + slope * (x - brk) : ls * log(max(ms * x + mo, 1e-30f)) / lnb + lo;
                }
            } else {
                for (int c = 0; c < 3; c++) {
                    float y = v[c];
                    r[c] = (hasBreak && y < yb) ? brk + (y - yb) / slope : (pow(base, (y - lo) / ls) - mo) / ms;
                }
            }
            return r;
        }
        default: return v;
    }
}

static inline float3 lk_apply(constant float* U, float3 v, LKSampled S) {
    float3 saveIn = v, saveA = v;
    for (int i = 0; i < 16; i++) {
        if (i >= lkCount) break;
        int type = lk_type(i);
        int o = int(U[i]);
        if (type == LK_BLEND_BEGIN) { saveIn = v; continue; }
        if (type == LK_BLEND_MID) { saveA = v; v = saveIn; continue; }
        if (type == LK_BLEND_END) { v = mix(saveA, v, U[o]); continue; }
        v = lk_apply_op(type, U, o, v, S);
    }
    return v;
}

struct LookIO {
    YCbCrParams input;
    YCbCrParams output;
};

static inline float3 lk_read(texture2d<float, access::read> p0, texture2d<float, access::read> p1, uint2 gid, constant LookIO& io) {
    if (lkInput == 1) return read_ycbcr(p0, p1, gid, io.input);
    return p0.read(gid).rgb;
}

// RGB(A) or YCbCr input → RGBA texture output (alpha preserved for RGBA input).
kernel void look_apply_rgba(constant float* U [[buffer(0)]],
                            constant LookIO& io [[buffer(1)]],
                            device const float4* l3a [[buffer(2)]], device const float4* l3b [[buffer(3)]],
                            device const float4* l1a [[buffer(4)]], device const float4* l1b [[buffer(5)]],
                            texture2d<float, access::read> p0 [[texture(0)]],
                            texture2d<float, access::read> p1 [[texture(1)]],
                            texture2d<float, access::write> outTex [[texture(2)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    LKSampled S = {l3a, l3b, l1a, l1b};
    float alpha = lkInput == 1 ? 1.0f : p0.read(gid).a;
    outTex.write(float4(lk_apply(U, lk_read(p0, p1, gid, io), S), alpha), gid);
}

// RGB(A) or YCbCr input → biplanar YCbCr output. One thread per chroma sample (2×2 block for 4:2:0, 2×1 for 4:2:2);
// chroma uses the C.2 [1/4,1/2,1/4] filter at top-left / left siting, recomputing the 3×3 (or 3×1) neighborhood.
kernel void look_apply_ycbcr(constant float* U [[buffer(0)]],
                             constant LookIO& io [[buffer(1)]],
                             device const float4* l3a [[buffer(2)]], device const float4* l3b [[buffer(3)]],
                             device const float4* l1a [[buffer(4)]], device const float4* l1b [[buffer(5)]],
                             texture2d<float, access::read> p0 [[texture(0)]],
                             texture2d<float, access::read> p1 [[texture(1)]],
                             texture2d<float, access::write> yOut [[texture(2)]],
                             texture2d<float, access::write> cOut [[texture(3)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= cOut.get_width() || gid.y >= cOut.get_height()) return;
    LKSampled S = {l3a, l3b, l1a, l1b};
    int W = int(yOut.get_width()), H = int(yOut.get_height());
    bool v420 = io.output.subY > 1.5f;
    int bx = int(gid.x) * 2, by = int(gid.y) * (v420 ? 2 : 1);
    const float taps[3] = {0.25f, 0.5f, 0.25f};
    float2 acc = float2(0.0f);
    float kr = io.output.kr, kb = io.output.kb;
    int jlo = v420 ? -1 : 0, jhi = v420 ? 1 : 0;
    for (int j = -1; j <= 1; j++) {
        if (j < jlo || j > jhi) continue;
        int yy = clamp(by + j, 0, H - 1);
        for (int i = -1; i <= 1; i++) {
            int xx = clamp(bx + i, 0, W - 1);
            float3 c = clamp(lk_apply(U, lk_read(p0, p1, uint2(xx, yy), io), S), 0.0f, 1.0f);
            float wv = v420 ? taps[j + 1] : 1.0f;
            acc += taps[i + 1] * wv * rgbToCbCr(c, kr, kb);
            bool inBlock = (i == 0 || i == 1) && (j == 0 || (v420 && j == 1));
            if (inBlock && bx + i < W && by + j < H) {
                float y = kr * c.x + (1.0f - kr - kb) * c.y + kb * c.z;
                yOut.write(float4(quantizeLuma(y, io.output)), uint2(bx + i, by + j));
            }
        }
    }
    // The block's right column (i = 1) is covered by the loop; nothing else to write.
    cOut.write(float4(quantizeChroma(acc, io.output), 0.0f, 0.0f), gid);
}

// =====================================================================================================================
// 4. HDR statistics (H.4 reduction layout: 256 threads, shared-memory binary tree, one partial per threadgroup)
// =====================================================================================================================

struct HDRStatsParams {
    int transferKind;       // LK_TRANSFER kind encoding (0..12 standard, 20 gamma, 21 PQ, 22 HLG)
    float a, b, c;          // transfer parameters (gamma / reference white, peak, HLG gamma)
    float referenceWhite;   // nits of linear 1.0
    float3 lumaWeights;     // luminance weights of the primaries
    uint width, height;
    float histMinLog2, histMaxLog2;
    uint bins;
};

static inline float3 hdr_decode(float3 v, constant HDRStatsParams& p) {
    int kind = p.transferKind;
    if (kind < 20) return decodeTF3(kind, v);
    if (kind == 20) return float3(spow(v.x, p.a), spow(v.y, p.a), spow(v.z, p.a));
    if (kind == 21) return float3(decodePQ(v.x), decodePQ(v.y), decodePQ(v.z)) / p.a;
    return hlgDecodeRelative(v, p.a, p.b, p.c);
}

kernel void hdr_stats_reduce(texture2d<float, access::read> tex [[texture(0)]],
                             constant HDRStatsParams& p [[buffer(0)]],
                             device float2* partials [[buffer(1)]],      // (max maxRGB nits, sum maxRGB nits) per threadgroup
                             device atomic_uint* histogram [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]],
                             uint2 tgPos [[threadgroup_position_in_grid]],
                             uint2 tgCount [[threadgroups_per_grid]],
                             uint lid [[thread_index_in_threadgroup]]) {
    threadgroup float tMax[256];
    threadgroup float tSum[256];
    float m = 0.0f;
    if (gid.x < p.width && gid.y < p.height) {
        float3 lin = max(hdr_decode(tex.read(gid).rgb, p), 0.0f) * p.referenceWhite;
        m = max(lin.x, max(lin.y, lin.z));
        float yN = max(dot(p.lumaWeights, lin), 1e-6f);
        float t = (log2(yN) - p.histMinLog2) / (p.histMaxLog2 - p.histMinLog2);
        uint bin = uint(clamp(t, 0.0f, 0.999999f) * float(p.bins));
        atomic_fetch_add_explicit(&histogram[bin], 1u, memory_order_relaxed);
    }
    tMax[lid] = m;
    tSum[lid] = m;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint s = 128; s > 0; s >>= 1) {
        if (lid < s) {
            tMax[lid] = max(tMax[lid], tMax[lid + s]);
            tSum[lid] = tSum[lid] + tSum[lid + s];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (lid == 0) partials[tgPos.y * tgCount.x + tgPos.x] = float2(tMax[0], tSum[0]);
}
