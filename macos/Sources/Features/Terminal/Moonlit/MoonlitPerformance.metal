#include "MoonlitPluck.h"
using namespace metal;

namespace moonlit {
    struct Detail {
        float4 position [[position]];
        float4 local;
        float4 data [[flat]];
        uint kind [[flat]];
    };

    half4 lunarShadow(float2 point, float2 light) {
        float2 uv = (point - float2(1338.4, 303.3)) / float2(97.6, 93.6);
        // Project the painted disc onto a sphere. Sample just inside the rim
        // so the soft terminator leaves no glowing outline at new moon.
        float radiusSquared = dot(uv, uv);
        float depth = sqrt(max(0.01f, 1 - radiusSquared));
        float incidence = dot(float2(uv.x, depth), light);
        float lit = smoothstep(-0.045f, 0.075f, incidence);
        float grazing = 1 - smoothstep(0.0f, 0.42f, incidence);
        float shade = 1 - lit * (1 - 0.25f * abs(light.x) * grazing);
        float mask = 1 - smoothstep(1.0f, 1.032f, sqrt(radiusSquared));
        // The carved pegbox passes in front of the lower edge of the moon.
        float peg = length((point - float2(1367.1, 376.7)) / float2(26.7, 26.3));
        mask *= smoothstep(0.97f, 1.035f, peg);
        float3 night = mix(float3(0.012, 0.064, 0.086), float3(0.09, 0.17, 0.21), uv.y * 0.3f + 0.45f);
        return half4(half3(night), 1) * half(shade * mask * 0.954f);
    }

    half4 stringLight(float4 local, float4 wave) {
        float age = wave.x;
        float fade = 1 - smoothstep(0.48f, 0.94f, age);
        // local.y is distance from the pick, local.z the fraction of free string.
        float u = saturate(local.z) * M_PI_F;
        float deflection = wave.z * sin(u) + wave.w * sin(2 * u);
        float distance = abs(local.x - deflection);
        float glint = exp(-abs(local.y) * 0.05f - age * 3);
        float core = 1 - smoothstep(0.8f, 2.5f, distance);
        float glow = exp(-0.33f * distance) * (0.53f + glint);
        float pick = (1 - smoothstep(0.8f, 5.6f, distance)) * glint;
        float oldString = 1 - smoothstep(0.65f, 1.65f, abs(local.x));
        float shine = saturate(max(core, glow) + pick);
        float3 tone = mix(float3(0.37, 0.19, 0.09), float3(1, 0.91, 0.60), shine);
        tone += float3(0, 0.18, 0.48) * glint;
        float alpha = max(shine, oldString * 0.9f) * smoothstep(0.0f, 0.06f, sin(u));
        alpha *= smoothstep(8.0f, 11.0f, abs(local.w)); // The string passes behind the knot.
        return half4(half3(tone), 1) * half(alpha * fade * wave.y);
    }

    half4 fingerLight(float2 local, float age) {
        float radius = length(local);
        // Keep a small, sharp center on the selected string even at the
        // reduced resolution of the animated layer.
        float bead = 1 - smoothstep(3.0f, 5.0f, radius);
        float halo = exp(-0.18f * radius);
        float ring = 1 - smoothstep(0.5f, 2.3f, abs(radius - 7.6f - age * 6));
        float alpha = saturate(bead + halo + ring * exp(-1.65f * age));
        half3 gold = mix(half3(1, 0.78, 0.34), half3(1, 1, 0.90), half(bead));
        return half4(gold, 1) * half(alpha * (1 - smoothstep(0.6f, 0.94f, age)));
    }

    half4 pitchName(float2 uv, float age, uint pitch, texture2d_array<half> atlas) {
        constexpr sampler linearFilter(coord::normalized, address::clamp_to_edge, filter::linear);
        half ink = atlas.sample(linearFilter, uv, pitch).r;
        float life = age / 2.8f;
        float fade = smoothstep(0.0f, 0.10f, life) * (1 - smoothstep(0.56f, 1.0f, life));
        // The four high pitches pick up a little more moonlight.
        half3 gold = pitch >= 12 ? half3(1, 0.95, 0.75) : half3(1, 0.82, 0.48);
        return half4(gold, 1) * (saturate(ink * 1.35h) * half(fade));
    }
}

// Draw the previous string and stop (0, 1) behind the latest (2, 3).
// The renderer skips expired pairs without shifting the moon or names.
vertex moonlit::Detail moonlitPerformanceVertex(uint vertexID [[vertex_id]], uint instance [[instance_id]],
                                               constant float2 &moonLight [[buffer(0)]],
                                               constant moonlit::Pluck *plucks [[buffer(1)]]) {
    float2 uv = float2(vertexID & 1, vertexID >> 1);
    if (instance == 4) {
        // At full moon the artwork needs no shadow or fragment work.
        float2 size = moonLight.y < 1 ? float2(206, 200) : float2(0);
        float2 point = float2(1235, 202) + uv * size;
        return {moonlit::clip(point), float4(point, 0, 0), float4(moonLight, 0, 0), 0};
    }

    moonlit::Pluck pluck = plucks[instance < 4 ? 1 - instance / 2 : instance - 5];
    auto string = moonlit::stringGeometry(pluck);
    float strength = instance < 2 ? 1 - smoothstep(0.0f, 0.20f, plucks[0].age) : 1;
    if (instance == 0 || instance == 2) {
        float2 tangent = (string.bridge - string.fret) / string.span;
        float2 normal = float2(tangent.y, -tangent.x);
        // On the same string only the previous stop should linger.
        bool replaced = instance == 0 && pluck.string == plucks[0].string;
        float distance = (uv.x - 0.5f) * (strength > 0 && !replaced ? 30.0f : 0.0f);
        float2 point = mix(string.fret, string.bridge, uv.y) + distance * normal;
        float knot = dot(point - float2(1317, 486), float2(-0.26, 0.966));
        // Slow by 120x so even E-flat 4 stays below 3 Hz at the 6 fps power cap.
        float phase = pluck.age * pluck.frequency * (2 * M_PI_F / 120);
        float decay = exp(-3.6f * pluck.age);
        float fundamental = 7.6f * decay * cos(phase);
        float harmonic = 3.8f * decay * decay * cos(M_PI_F * string.pick) * cos(2 * phase);
        return {moonlit::clip(point), float4(distance, (uv.y - string.pick) * string.span, uv.y, knot),
                float4(pluck.age, strength, fundamental, harmonic), 1};
    }
    if (instance < 4) {
        float size = pluck.fret && strength > 0 ? 30.0f : 0.0f;
        float2 local = (uv - 0.5f) * size;
        return {moonlit::clip(string.fret + local), float4(local, 0, 0), float4(pluck.age, strength, 0, 0), 2};
    }

    float life = pluck.age / 2.8f;
    float2 center = moonlit::pitchCenter(pluck, string);
    float angle = 0.055f * sin(life * 6 + pluck.drift);
    float2 local = (uv - 0.5f) * float2(46, 138);
    float2 rotated = local * cos(angle) + float2(-local.y, local.x) * sin(angle);
    float scale = mix(0.70f, 1.0f, smoothstep(0.0f, 0.15f, life));
    return {moonlit::clip(center + rotated * scale), float4(uv, 0, 0),
            float4(pluck.age, float(pluck.pitch), 0, 0), 3};
}

fragment half4 moonlitPerformanceFragment(moonlit::Detail in [[stage_in]],
                                         texture2d_array<half> atlas [[texture(0)]]) {
    if (in.kind == 0) return moonlit::lunarShadow(in.local.xy, in.data.xy);
    if (in.kind == 1) return moonlit::stringLight(in.local, in.data);
    if (in.kind == 2) return moonlit::fingerLight(in.local.xy, in.data.x) * half(in.data.y);
    return moonlit::pitchName(in.local.xy, in.data.x, uint(in.data.y), atlas);
}
