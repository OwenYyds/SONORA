#include <metal_stdlib>
using namespace metal;

// MARK: - 共享 Uniform 与实例数据结构（16 字节对齐，与 Swift 端 1:1 对应）

struct FluidUniforms {
    float4 fallbackColors[4]; // 无封面时的优雅回退暗色（sRGB in .xyz）
    float2 resolution;        // 视口分辨率 (fbW, fbH)
    float time;               // 流动时间（秒）
    float transitionMix;      // 切歌封面 crossfade 进度 [0..1]
    float scrimStrength;      // 暗化遮罩强度 [0..0.85]
    float bgSaturation;       // 背景饱和度倍率 [0.20..1.60]
    float bgContrast;         // 深度对比度 [0.50..1.50]
    float hasArtwork;         // 1.0=采样真实专辑封面纹理，0.0=回退渐变
    float lyricsMode;         // 0.0=封面模式，1.0=歌词模式（平滑过渡）
    float _pad0;
    float _pad1;
    float _pad2;
};

struct GlyphUniforms {
    float2 viewport;
    float perspectiveDistance;
    float _pad;
    float4 edgeMask;      // (topStart, topSolid, botSolid, botEnd) in top-down normalized Y
};

struct KawaseUniforms {
    float2 halfPixel;
    float offset;
    float _pad;
};

struct GlowBlurUniforms {
    float2 stepUv;
    float2 _pad;
};

struct BloomCompositeUniforms {
    float4 edgeMask;       // (topStart, topSolid, botSolid, botEnd) in top-down normalized Y
    float4 highlightColor; // RGB in .xyz
    float intensity;
    float tintMix;
    float2 _pad;
};

struct GlyphInstance {
    float4 rect;          // (x, y, w, h) logical pt, top-left origin
    float4 uvRect;        // (u0, v0, u1, v1)
    float4 anim;          // (sweepEnabled + glowStrength, baseAlpha, highlightAlpha, dofLevel [0..3])
    float4 sweep;         // (sweepDistLeft, sweepDistRight, feather, flags + halfContour)
    float4 perspective;   // (opticalCenterX, opticalCenterY, depthPx, 0)
};

// MARK: - 1. 全屏三角形顶点着色器（Metal Top-Left UV: (0,0)=左上, (1,1)=右下）

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

vertex FullscreenOut fullscreenVertex(uint vid [[vertex_id]]) {
    float2 pos = float2(float((vid << 1) & 2), float(vid & 2));
    FullscreenOut out;
    out.position = float4(pos.x * 2.0 - 1.0, 1.0 - pos.y * 2.0, 0.0, 1.0);
    out.uv = pos;
    return out;
}

// MARK: - 2. 原版 Apple Music 风格多层真实封面旋转渲染器 (RotatingArtworkRenderer)

static inline float2 rot2d(float2 v, float angle) {
    float c = cos(angle);
    float s = sin(angle);
    return float2(v.x * c - v.y * s, v.x * s + v.y * c);
}

static inline float3 sampleBlendedArtwork(
    texture2d<float> srcTex,
    texture2d<float> dstTex,
    sampler samp,
    float2 uv,
    float mixVal
) {
    // 略微内缩采样区，避免部分专辑封面外缘 1-2px 白边/黑框渗入流动背景
    float2 safeUv = clamp(uv, float2(0.03), float2(0.97));
    if (mixVal >= 0.999) {
        return dstTex.sample(samp, safeUv).rgb;
    }
    if (mixVal <= 0.001) {
        return srcTex.sample(samp, safeUv).rgb;
    }
    float3 a = srcTex.sample(samp, safeUv).rgb;
    float3 b = dstTex.sample(samp, safeUv).rgb;
    return mix(a, b, mixVal);
}

fragment float4 fluidFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> sourceArtTex [[texture(0)]],
    texture2d<float> destArtTex [[texture(1)]],
    sampler linearSampler [[sampler(0)]],
    constant FluidUniforms &u [[buffer(0)]]
) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = float2((in.uv.x - 0.5) * aspect, in.uv.y - 0.5);
    float t = u.time;

    if (u.hasArtwork < 0.5) {
        // 无封面曲目的优雅深丝绒回退渐变
        float2 q = rot2d(p, t * 0.06);
        float wTop = smoothstep(0.55, -0.55, q.y);
        float wSide = smoothstep(-0.45, 0.45, q.x);
        float3 cTop = mix(u.fallbackColors[0].xyz, u.fallbackColors[1].xyz, wSide);
        float3 cBot = mix(u.fallbackColors[2].xyz, u.fallbackColors[3].xyz, 1.0 - wSide);
        return float4(mix(cBot, cTop, wTop), 1.0);
    }

    float tMix = clamp(u.transitionMix, 0.0, 1.0);

    // Layer 0: 全屏超大底图缓慢顺时针旋转，锚定主氛围与边缘色彩（零黑边）
    float2 uv0 = rot2d(p * 0.72, t * 0.065) + 0.5;
    float3 col = sampleBlendedArtwork(sourceArtTex, destArtTex, linearSampler, uv0, tMix);

    // Layer 1: 大尺度斜向流云层，缓慢偏心公转 + 逆时针自转，形成冷暖交替光带
    float2 c1 = float2(sin(t * 0.11 + 0.4) * 0.18, cos(t * 0.09 + 1.1) * 0.24);
    float2 d1 = p - c1;
    float2 uv1 = rot2d(d1 * 1.06, -t * 0.095 + 0.9) + 0.5;
    float w1 = 0.64 * smoothstep(0.92, 0.10, length(d1));
    float3 s1 = sampleBlendedArtwork(sourceArtTex, destArtTex, linearSampler, uv1, tMix);
    col = mix(col, s1, w1);

    // Layer 2: 中尺度漫射光斑层，在中上部宽轨道游走，塑造柔和亮团
    float2 c2 = float2(cos(t * 0.14 + 2.1) * 0.25, sin(t * 0.12 + 0.7) * 0.30 - 0.06);
    float2 d2 = p - c2;
    float2 uv2 = rot2d(d2 * 1.42, t * 0.13 + 2.4) + 0.5;
    float w2 = 0.56 * smoothstep(0.70, 0.06, length(d2));
    float3 s2 = sampleBlendedArtwork(sourceArtTex, destArtTex, linearSampler, uv2, tMix);
    col = mix(col, s2, w2);

    // Layer 3: 小尺度点缀光晕层，在中下部反向游走，丰富画面纵向呼吸层次
    float2 c3 = float2(sin(t * 0.16 + 3.9) * 0.23, cos(t * 0.13 + 2.7) * 0.28 + 0.10);
    float2 d3 = p - c3;
    float2 uv3 = rot2d(d3 * 1.82, -t * 0.17 + 4.2) + 0.5;
    float w3 = 0.45 * smoothstep(0.56, 0.04, length(d3));
    float3 s3 = sampleBlendedArtwork(sourceArtTex, destArtTex, linearSampler, uv3, tMix);
    col = mix(col, s3, w3);

    return float4(clamp(col, 0.0, 1.0), 1.0);
}

// MARK: - 3. 原版 Apple Music Pinch 网格扭曲 + 3 步色彩控制 + 梯度抖动 (PinchRenderer)

static inline float2 applyPinchSwirl(float2 p, float2 center, float radius, float twistRad, float pull) {
    float2 disp = p - center;
    float dist = length(disp);
    if (dist < radius && dist > 1e-4) {
        float ratio = (radius - dist) / radius;
        float smoothR = ratio * ratio;
        float angle = smoothR * twistRad;
        float2 twisted = rot2d(disp, angle);
        // 轻微径向拉伸/收缩，模拟网格节点呼吸起伏
        twisted *= (1.0 - smoothR * pull);
        return center + twisted;
    }
    return p;
}

fragment float4 fluidCompositeFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> bgTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant FluidUniforms &u [[buffer(0)]]
) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = float2((in.uv.x - 0.5) * aspect, in.uv.y - 0.5);
    float t = u.time;

    // 1) 克制的双核心有机 Pinch 扭曲（对齐原版 PinchRenderer 的柔和丝绸流淌感）
    float2 pCenter1 = float2(sin(t * 0.15) * 0.18, cos(t * 0.12 + 0.8) * 0.26);
    float2 pCenter2 = float2(cos(t * 0.13 + 2.6) * 0.20, sin(t * 0.16 + 1.9) * 0.28);
    float2 pw = applyPinchSwirl(p, pCenter1, 0.68, sin(t * 0.18) * 0.42, 0.07);
    pw = applyPinchSwirl(pw, pCenter2, 0.62, cos(t * 0.15 + 1.4) * 0.36, -0.05);
    float2 warpedUv = float2(pw.x / max(0.001, aspect) + 0.5, pw.y + 0.5);
    warpedUv = clamp(warpedUv, float2(0.015), float2(0.985));

    float3 c = bgTex.sample(linearSampler, warpedUv).rgb;

    // 2) Step A: Vibrance 曲线饱和度补偿（低彩度保护白/灰不发绿，中彩度对抗模糊发灰，高彩度防霓虹溢色）
    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
    float maxC = max(c.r, max(c.g, c.b));
    float minC = min(c.r, min(c.g, c.b));
    float chroma = maxC - minC;
    float lowGate = smoothstep(0.015, 0.095, chroma);
    float highCalm = 1.0 - smoothstep(0.45, 0.88, chroma);
    float baseSatBoost = mix(1.04, mix(1.10, 1.72, highCalm), lowGate);
    float satFactor = clamp(u.bgSaturation, 0.15, 1.80) * baseSatBoost;
    c = clamp(mix(float3(luma), c, satFactor), 0.0, 1.0);

    // 3) Step B: 原版 BackdropLUT 同款数学防溢色曲线（灰阶 100% 恒等，柔和收敛纯红/纯蓝为丝绒质感）
    float excessR = max(0.0, c.r - max(c.g, c.b));
    float redPull = excessR * excessR * 0.30;
    c.r -= redPull;
    c.gb += redPull * 0.20;

    float excessB = max(0.0, c.b - max(c.r, c.g));
    float bluePull = excessB * excessB * 0.28;
    c.b -= bluePull;
    c.rg += bluePull * 0.16;
    c = clamp(c, 0.0, 1.0);

    // 4) Step C: 色相保持的柔和层次对比度（按亮度比例缩放，绝不产生逐通道幂次偏色）
    float l2 = dot(c, float3(0.2126, 0.7152, 0.0722));
    float contrast = clamp(u.bgContrast, 0.50, 1.55);
    float lCentered = clamp((l2 - 0.38) * contrast + 0.38, 0.0, 1.0);
    float lScale = (l2 > 0.005) ? (lCentered / l2) : 1.0;
    c = clamp(c * mix(1.0, lScale, 0.72), 0.0, 1.0);

    // 5) Step D: 原版自适应线性黑色幕布（默认 scrimStrength=0.22 -> 基础 blackScrim ≈ 0.33）
    //    亮白封面平滑追加少量保护黑幕保证白字清晰，暗封面保留深邃光影不被碾平
    float l3 = dot(c, float3(0.2126, 0.7152, 0.0722));
    float userScrim = clamp(u.scrimStrength, 0.0, 0.85);
    float baseScrim = clamp(userScrim * 0.90 + 0.13, 0.04, 0.86);
    float brightGuard = smoothstep(0.45, 0.95, l3) * mix(0.10, 0.17, clamp(u.lyricsMode, 0.0, 1.0));
    float totalBlackScrim = clamp(baseScrim + brightGuard + 0.02 * clamp(u.lyricsMode, 0.0, 1.0), 0.04, 0.88);
    c *= (1.0 - totalBlackScrim);

    // 极轻柔底部播控护眼压暗，不吃掉四周与顶部的明亮流光带
    float bottomShade = smoothstep(0.70, 1.0, in.uv.y) * 0.08;
    c *= (1.0 - bottomShade);

    // 6) 交错梯度抖动，消除 8-bit 屏幕暗部渐变色带
    float dither = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715)))) - 0.5;
    return float4(clamp(c + dither / 255.0, 0.0, 1.0), 1.0);
}

// MARK: - 4. Dual-Kawase 降采样与升采样 (kawaseDown / kawaseUp)

fragment float4 kawaseDownFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant KawaseUniforms &u [[buffer(0)]]
) {
    float2 o = u.halfPixel * u.offset;
    float4 sum = srcTex.sample(linearSampler, in.uv) * 4.0;
    sum += srcTex.sample(linearSampler, in.uv - o.xy);
    sum += srcTex.sample(linearSampler, in.uv + o.xy);
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x, -o.y));
    sum += srcTex.sample(linearSampler, in.uv - float2(o.x, -o.y));
    return sum * 0.125;
}

fragment float4 kawaseUpFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant KawaseUniforms &u [[buffer(0)]]
) {
    float2 o = u.halfPixel * u.offset;
    float4 sum = float4(0.0);
    sum += srcTex.sample(linearSampler, in.uv + float2(-o.x * 2.0, 0.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(-o.x, o.y)) * 2.0;
    sum += srcTex.sample(linearSampler, in.uv + float2(0.0, o.y * 2.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x, o.y)) * 2.0;
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x * 2.0, 0.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x, -o.y)) * 2.0;
    sum += srcTex.sample(linearSampler, in.uv + float2(0.0, -o.y * 2.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(-o.x, -o.y)) * 2.0;
    return sum * (1.0 / 12.0);
}

// MARK: - 5. Apple 轮廓外光可分离高斯模糊与合成 (CALayer.shadowRadius 1:1 对齐)

constant float kGlowGaussianWeights[15] = {
    0.0692782f, 0.0682677f, 0.0653237f, 0.0606964f, 0.0547637f,
    0.0479799f, 0.0408191f, 0.0337213f, 0.0270509f, 0.0210716f,
    0.0159386f, 0.0117068f, 0.0083496f, 0.0057827f, 0.0038889f
};

fragment float4 glowGaussianBlurFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant GlowBlurUniforms &u [[buffer(0)]]
) {
    float sum = srcTex.sample(linearSampler, in.uv).r * kGlowGaussianWeights[0];
    for (int i = 1; i <= 14; i++) {
        float2 off = u.stepUv * float(i);
        float w = kGlowGaussianWeights[i];
        sum += (srcTex.sample(linearSampler, in.uv + off).r + srcTex.sample(linearSampler, in.uv - off).r) * w;
    }
    return float4(sum, sum, sum, 1.0);
}

fragment float4 bloomCompositeFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> glowTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant BloomCompositeUniforms &u [[buffer(0)]]
) {
    float g = glowTex.sample(linearSampler, in.uv).r;

    // Metal 全屏纹理 UV.y = 0 在顶部、1 在底部，天然就是 topDownY
    float topDownY = in.uv.y;
    float topFade = smoothstep(u.edgeMask.x, u.edgeMask.y, topDownY);
    float botFade = 1.0 - smoothstep(u.edgeMask.z, u.edgeMask.w, topDownY);
    float energy = clamp(g * u.intensity * topFade * botFade, 0.0, 0.95);

    float3 tint = mix(float3(1.0), u.highlightColor.xyz, clamp(u.tintMix, 0.0, 1.0));
    return float4(tint * energy, energy);
}

// MARK: - 6. 实例化字形顶点与片元着色器 (glyph.vert.glsl / glyph.frag.glsl)

struct GlyphOut {
    float4 position [[position]];
    float2 uv;
    float2 screenNorm;
    float4 anim;
    float sweepDistance;
    float2 sweepParams [[flat]];
    float2 contourUv [[flat]];
};

constant float2 kUnitQuad[6] = {
    float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
    float2(1.0, 0.0), float2(1.0, 1.0), float2(0.0, 1.0)
};

vertex GlyphOut glyphVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device GlyphInstance *instances [[buffer(0)]],
    constant GlyphUniforms &u [[buffer(1)]]
) {
    float2 quadPos = kUnitQuad[vid];
    GlyphInstance inst = instances[iid];

    float2 posCss = inst.rect.xy + quadPos * inst.rect.zw;
    float2 norm = posCss / max(u.viewport, float2(1.0));
    float2 ndc = float2(norm.x * 2.0 - 1.0, 1.0 - norm.y * 2.0);

    float4 clipPos = float4(ndc, 0.0, 1.0);
    if (inst.perspective.z > 0.0) {
        float2 pivot = inst.perspective.xy / max(u.viewport, float2(1.0));
        float2 local = norm - pivot;
        float depth = inst.perspective.z / max(1.0, u.perspectiveDistance);
        float clipW = max(0.05, 1.0 - depth);
        float2 pivotNdc = float2(pivot.x * 2.0 - 1.0, 1.0 - pivot.y * 2.0);
        // Metal 裁剪空间 Z 为 [0, clipW]，设 z=0.0 避免负深度被近平面裁剪，同时保留完整 1/clipW 透视放大
        clipPos = float4(pivotNdc * clipW + float2(2.0, -2.0) * local, 0.0, clipW);
        norm = pivot + local / clipW;
    }

    GlyphOut out;
    out.position = clipPos;
    out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, quadPos);
    out.screenNorm = norm;
    out.anim = inst.anim;
    out.sweepDistance = mix(inst.sweep.x, inst.sweep.y, quadPos.x);
    float flags = floor(inst.sweep.w + 0.5);
    float contourPx = (inst.sweep.w - flags) * 2.0;
    out.sweepParams = float2(inst.sweep.z, flags);
    if (flags > 2.5) {
        // flags == 3: 原版点按高亮圆角底板（16pt 圆角解析 SDF，contourUv 携带 halfSize）
        out.contourUv = inst.rect.zw * 0.5;
    } else {
        out.contourUv = contourPx * (inst.uvRect.zw - inst.uvRect.xy) / max(inst.rect.zw, float2(1.0e-6));
    }
    return out;
}

static inline float sampleGlyphMask(
    float2 uv,
    float dof,
    texture2d<float> atlas0,
    texture2d<float> atlas1,
    texture2d<float> atlas2,
    texture2d<float> atlas3,
    sampler sharpSampler,
    sampler blurSampler
) {
    if (dof <= 0.002) {
        return atlas0.sample(sharpSampler, uv).r;
    }
    float d = clamp(dof, 0.0, 3.0);
    if (d < 1.0) {
        return mix(atlas0.sample(sharpSampler, uv).r, atlas1.sample(blurSampler, uv).r, d);
    } else if (d < 2.0) {
        return mix(atlas1.sample(blurSampler, uv).r, atlas2.sample(blurSampler, uv).r, d - 1.0);
    } else {
        return mix(atlas2.sample(blurSampler, uv).r, atlas3.sample(blurSampler, uv).r, d - 2.0);
    }
}

fragment float4 glyphFragment(
    GlyphOut in [[stage_in]],
    texture2d<float> atlas0 [[texture(0)]],
    texture2d<float> atlas1 [[texture(1)]],
    texture2d<float> atlas2 [[texture(2)]],
    texture2d<float> atlas3 [[texture(3)]],
    sampler sharpSampler [[sampler(0)]],
    sampler blurSampler [[sampler(1)]],
    constant GlyphUniforms &u [[buffer(0)]]
) {
    float flags = in.sweepParams.y;
    if (flags > 2.5) {
        // 解析圆角矩形 SDF：对齐 Apple Music highlightView（白底 8%、圆角 16pt）并服从上下 edgeMask 柔化
        float2 halfSize = max(in.contourUv, float2(1.0));
        float r = min(in.sweepParams.x, min(halfSize.x, halfSize.y));
        float2 q = abs(in.uv) - (halfSize - float2(r));
        float dist = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
        float aa = max(0.5, fwidth(dist));
        float pillMask = 1.0 - smoothstep(-aa, aa, dist);
        if (pillMask <= 0.001) discard_fragment();
        float topFade = smoothstep(u.edgeMask.x, u.edgeMask.y, in.screenNorm.y);
        float botFade = 1.0 - smoothstep(u.edgeMask.z, u.edgeMask.w, in.screenNorm.y);
        float a = clamp(pillMask * in.anim.y * topFade * botFade, 0.0, 1.0);
        return float4(a, a, a, a);
    }
    bool emissive = (flags > 0.5 && flags < 1.5);
    float glowStrength = clamp(in.anim.x - 1.0, 0.0, 1.0);

    float mask = sampleGlyphMask(in.uv, in.anim.w, atlas0, atlas1, atlas2, atlas3, sharpSampler, blurSampler);
    if (in.contourUv.x > 0.0 && in.anim.w < 0.65) {
        float2 dx = float2(in.contourUv.x, 0.0);
        float2 dy = float2(0.0, in.contourUv.y);
        float side = max(atlas0.sample(sharpSampler, in.uv - dx).r, atlas0.sample(sharpSampler, in.uv + dx).r);
        float vertical = max(atlas0.sample(sharpSampler, in.uv + dy).r, atlas0.sample(sharpSampler, in.uv - 0.48 * dy).r);
        float edgeStrength = mix(0.70, 0.42, glowStrength) * (1.0 - smoothstep(0.0, 0.65, in.anim.w));
        mask = max(mask, max(side, vertical) * edgeStrength);
    }
    if (mask <= 0.001) discard_fragment();

    float edgeFade = 1.0;
    if (flags < 1.5) {
        float topFade = smoothstep(u.edgeMask.x, u.edgeMask.y, in.screenNorm.y);
        float botFade = 1.0 - smoothstep(u.edgeMask.z, u.edgeMask.w, in.screenNorm.y);
        edgeFade = topFade * botFade;
        if (edgeFade <= 0.001) discard_fragment();
    }

    float wipe = 0.0;
    float movingLight = 0.0;
    if (in.anim.x > 0.5) {
        // 对齐 Apple Music LineProgressGradientView (30pt 线性渐变 [1.0 -> 0.0])：
        // sweepDistance = pixelX - frontX，[-feather, 0] 线性过渡 1 -> 0
        float dist = in.sweepDistance / max(in.sweepParams.x, 0.001);
        wipe = clamp(-dist, 0.0, 1.0);
        if (emissive || glowStrength > 0.0) {
            movingLight = smoothstep(-1.55, -0.78, dist) * (1.0 - smoothstep(-0.78, -0.08, dist));
        }
    }

    if (emissive) {
        // 对齐 Apple Music lineView.maskView = wordsContainerView × gradientView
        float litAlpha = mix(in.anim.y, in.anim.z, wipe);
        float e = clamp(mask * litAlpha * edgeFade, 0.0, 1.0);
        return float4(e, e, e, e);
    }

    float litWipe = wipe * (1.0 - glowStrength * mix(0.065, 0.018, movingLight));
    float finalAlpha = mix(in.anim.y, in.anim.z, litWipe);
    float a = clamp(mask * finalAlpha * edgeFade, 0.0, 1.0);
    return float4(a, a, a, a);
}
