#include "MoonlitPluck.h"
using namespace metal;

namespace moonlit {
    struct Mist {
        float4 position [[position]];
        float2 point;
    };

    struct Wisp {
        float4 position [[position]];
        float2 point;
        float3 plume;
    };

    // One small volume shared across windows. Advect every octave in the
    // same direction so fine detail travels with the body of the cloud.
    float noise(texture3d<half> field, float3 point) {
        constexpr sampler linear(coord::normalized, address::repeat, filter::linear);
        return float(field.sample(linear, point / 64.0f).r) - 0.5f;
    }

    float bank(texture3d<half> field, float2 point, float height, float radius,
               float seed, float speed, float4 wind) {
        float2 local = float2(point.x / 92, (point.y - height) / radius);
        float3 pos = float3(local.x - speed * wind.z, local.y * 0.85f + seed, seed + wind.w);
        float curl = noise(field, pos);
        pos.y += 1.25f * curl;
        float billow = noise(field, pos * 2 + 12) * 0.56f + noise(field, pos * 4) * 0.24f;
        float density = 0.56f + curl + billow;
        float depth = local.y + curl * 1.3f + 0.24f * sin(point.x * 0.014f - wind.x + seed);
        return smoothstep(0.0f, 1.35f, density - 0.35f * depth * depth);
    }

    struct Silk {
        float4 position [[position]];
        float4 cloth;
    };
}

// Follow the painted wisp between the pipa and the distant gold flecks.
// Evaluate the live plucks at the strip's vertices, never per fragment.
vertex moonlit::Wisp moonlitPipaMistVertex(uint vertexID [[vertex_id]],
                                         constant uint2 &counts [[buffer(0)]],
                                         constant moonlit::Pluck *plucks [[buffer(1)]],
                                         constant float4 &wind [[buffer(2)]]) {
    float along = float(vertexID >> 1) / counts.x;
    float across = (vertexID & 1) ? 1.0f : -1.0f;
    float x = mix(807.0f, 1254.0f, along);
    float height = 437 + 40 * smoothstep(826.0f, 923.0f, x) - 9 * smoothstep(923.0f, 1007.0f, x)
                 + 72 * smoothstep(1016.0f, 1107.0f, x) + 49 * smoothstep(1174.0f, 1246.0f, x);
    float offset = 5 * sin(0.031f * x - wind.x) + 3 * cos(0.053f * x - wind.y);
    float pulse = 0, lift = 0;
    for (uint index = 0; index < counts.y; ++index) {
        moonlit::Pluck note = plucks[index];
        float2 center = moonlit::pitchCenter(note, moonlit::stringGeometry(note));
        float pitch = float(note.pitch) / 15;
        float distance = (x - center.x) / mix(97.0f, 73.0f, pitch);
        float envelope = smoothstep(0.0f, 0.18f, note.age) * (1 - smoothstep(1.5f, 2.8f, note.age));
        float weight = envelope * (1 - smoothstep(0.0f, 1.0f, abs(distance)));
        // The front curls up while the wake settles toward the drifting name.
        offset += weight * (clamp((center.y - height) * 0.48f, -14.0f, 27.0f) + 32 * distance - 18 * pitch);
        pulse += weight;
        lift += weight * pitch;
    }
    float radius = 25 + 22 * saturate(pulse) - 11 * saturate(lift);
    float2 point = float2(x, height + offset + across * radius);
    return {moonlit::clip(point), point, float3(across, saturate(pulse), saturate(lift))};
}

fragment half4 moonlitPipaMistFragment(moonlit::Wisp in [[stage_in]],
                                       texture3d<half> field [[texture(0)]],
                                       constant float4 &wind [[buffer(0)]]) {
    float x = in.point.x, y = in.point.y;
    float across = in.plume.x, pulse = in.plume.y, lift = in.plume.z;
    // Let the vapour disappear behind the left edge of the soundboard.
    float mask = smoothstep(807.0f, 931.0f, x) * (1 - smoothstep(1210.0f, 1252.0f, x));
    mask *= 1 - smoothstep(1224.0f, 1240.0f, x + 0.73f * (y - 584));
    mask *= 1 - smoothstep(0.61f, 1.0f, abs(across));
    float3 pos = float3(x / 56 - wind.z, 17.4f + across, 9.8f + wind.w);
    float curl = moonlit::noise(field, pos);
    pos.y += 0.85f * curl;
    float eddy = moonlit::noise(field, pos * 2 + 23);
    float detail = moonlit::noise(field, pos * 4);
    float depth = across + 0.63f * curl + 0.28f * eddy + 0.09f * detail;
    float veil = exp(-5 * depth * depth) * (0.53f + 0.53f * eddy + 0.27f * detail);
    float filament = exp(-92 * depth * depth) * (0.43f + 0.61f * curl);
    float density = mask * (veil + filament) * (0.25f + 0.65f * pulse);
    float3 tint = mix(float3(0.34, 0.72, 0.69), float3(0.94, 0.85, 0.56), 0.62f * lift + 0.28f * filament);
    return half4(half3(tint), 1) * half(saturate(density));
}

// Only shade the two regions containing the mountain and moon mist.
vertex moonlit::Mist moonlitMistVertex(uint vertexID [[vertex_id]], uint region [[instance_id]]) {
    float2 uv = float2(vertexID & 1, vertexID >> 1);
    float2 point = region == 0 ? float2(0, 550) + uv * float2(1164, 442)
                               : float2(1010, 264) + uv * float2(576, 150);
    return {moonlit::clip(point), point};
}

fragment half4 moonlitMistFragment(moonlit::Mist in [[stage_in]],
                                   texture3d<half> field [[texture(0)]],
                                   constant float4 &wind [[buffer(0)]]) {
    float2 point = in.point;
    float x = point.x, y = point.y;
    float3 tint = float3(0.47f, 0.705f, 0.694f);
    float amount = 0;
    if (y < 414) {
        float height = 350 + 16 * sin(0.012f * x - 1.7f);
        float glow = smoothstep(1020.0f, 1214.0f, x) * (1 - smoothstep(372.0f, 401.0f, y));
        glow *= smoothstep(21.0f, 38.0f, length(point - float2(1366, 374)));
        tint = mix(tint, float3(1, 0.85f, 0.58f), smoothstep(1190.0f, 1350.0f, x));
        amount = 0.35f * glow * moonlit::bank(field, point, height, 14, 43.45f, 0.75f, wind);
    } else {
        // Match the three painted ridgelines so the mist passes behind them.
        float ridge = 749 - 20 * cos((x - 105) * 0.0109f) + 15 * sin(0.005f * x) + 6 * sin(0.021f * x);
        if (y < ridge + 27) {
            float height = 732 + 15 * sin(0.0078f * x - 1.2f) + 8 * cos(0.017f * x);
            float mask = smoothstep(560.0f, 615.0f, y) * (1 - smoothstep(ridge - 1, ridge + 27, y));
            amount += mask * 0.53f * moonlit::bank(field, point, height, 49, 7.35f, 0.75f, wind);
        }
        if (y > 690 && y < 931) {
            float height = 817 + 27 * sin(0.007f * x - 2.5f) - 10 * sin(0.021f * x);
            float hill = 853 - 63 * exp(-powr(abs(x - 305) / 181, 1.55f));
            float facing = smoothstep(hill - 16, hill + 19, y) * (1 - smoothstep(638.0f, 776.0f, x));
            float mask = smoothstep(690.0f, 741.0f, y) * (1 - smoothstep(893.0f, 931.0f, y));
            amount += mask * (1 - 0.84f * facing) * 0.58f * moonlit::bank(field, point, height, 37, 21.4f, 1, wind);
        }
        if (y > 767 && x < 970) {
            float height = 879 + 16 * sin(0.012f * x + 1.9f) - 0.052f * (x - 310);
            float cliff = 973 - 0.34f * max(x - 491, 0.0f);
            float mask = smoothstep(767.0f, 815.0f, y) * (1 - smoothstep(cliff - 31, cliff + 6, y));
            mask *= 1 - smoothstep(776.0f, 970.0f, x);
            amount += mask * 0.49f * moonlit::bank(field, point, height, 29, 35.1f, 1.25f, wind);
        }
        amount *= 1 - smoothstep(903.0f, 1162.0f, x);
    }
    return half4(half3(tint), 1) * half(saturate(amount));
}

vertex moonlit::Silk moonlitSilkVertex(uint vertexID [[vertex_id]], uint lower [[instance_id]],
                                        constant float4 *points [[buffer(0)]],
                                        constant float4 &wind [[buffer(1)]],
                                        constant uint &segments [[buffer(2)]]) {
    uint joint = vertexID >> 1;
    float distance = float(joint) / segments;
    float across = (vertexID & 1) == 0 ? -1 : 1;
    float4 point = points[lower * (segments + 1) + joint];
    float angle = point.z, tilt = point.w;
    float3 along = float3(cos(angle) * cos(tilt), sin(angle) * cos(tilt), sin(tilt));
    float3 side = float3(-sin(angle), cos(angle), 0);
    float delay = lower * 1.06f;
    float twist = 0.14f + (0.78f + 0.20f * distance) * cos(distance * 10.8f - wind.y + delay + 0.36f);
    twist += 0.47f * sin(distance * 5.3f - wind.x + delay) + 0.21f * across;
    float3 axis = side * cos(twist) + cross(along, side) * sin(twist);
    float width = (lower ? 8.4f : 9.1f) * (0.39f + 0.61f * smoothstep(0.0f, 0.13f, distance));
    width *= 1 - 0.96f * smoothstep(0.79f, 1.0f, distance);
    float light = abs(dot(cross(along, axis), normalize(float3(-0.47f, -0.52f, 0.7f))));
    float sheen = 0.15f + 0.55f * light + 0.27f * powr(light, 10.0f);
    float shade = (lower ? 0.88f : 1.0f) * (0.68f + 0.32f * smoothstep(0.0f, 0.17f, distance));
    return {moonlit::clip(point.xy + axis.xy * width * across), float4(distance, across, sheen, shade)};
}

fragment half4 moonlitSilkFragment(moonlit::Silk in [[stage_in]]) {
    float across = in.cloth.y;
    float sheen = in.cloth.z;
    float3 silk = mix(float3(0.47f, 0.099f, 0.054f), float3(0.83f, 0.265f, 0.121f), sheen);
    float edge = smoothstep(0.74f, 1.0f, abs(across));
    float highlight = powr(max(0.0f, 1 - abs(across - 0.28f)), 6.0f);
    silk += float3(0.84f, 0.51f, 0.24f) * (edge * 0.165f + highlight * 0.12f) * sheen;
    float alpha = saturate((1 - abs(across)) / max(0.001f, fwidth(across)) + 0.5f);
    return half4(half3(silk * in.cloth.w), 1) * half(alpha);
}
