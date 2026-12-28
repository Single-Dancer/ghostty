#pragma once
#include "MoonlitGeometry.h"

namespace moonlit {
    using namespace metal;

    // Vertex buffer layout matches MoonlitPerformance.Pluck.
    struct Pluck {
        float age, drift;
        ushort pitch;
        uchar string, fret;
        float frequency;
    };

    // Nut, six 相 and first 品 in artwork coordinates. Each row starts at
    // string IV and steps towards I. The red knot sits between III and IV 相.
    static constant float4 stops[] = {
        {1324.4, 437.7, 4.1, 0.8}, {1320.0, 448.7, 4.3, 0.9},
        {1315.5, 459.5, 4.5, 1.0}, {1311.0, 471.0, 4.6, 1.1},
        {1298.6, 503.8, 5.0, 1.2}, {1292.8, 517.1, 5.4, 1.2},
        {1287.0, 530.0, 5.7, 1.3}, {1281.5, 543.0, 5.9, 1.4},
    };

    struct StringGeometry {
        float2 fret, bridge;
        float span, pick;
    };

    inline StringGeometry stringGeometry(Pluck pluck) {
        float column = 4 - pluck.string;
        float4 row = stops[pluck.fret];
        float2 fret = row.xy + column * row.zw;
        float2 bridge = float2(1197.2, 729.7) + column * float2(10.9, 1.75);
        float span = length(bridge - fret);
        // The right hand stays over the soundboard as the left hand changes frets.
        return {fret, bridge, span, 1 - 74 / span};
    }

    // Mist and seal share the same plucking point, drift and age. A common
    // horizontal speed keeps successive columns from overtaking each other.
    inline float2 pitchCenter(Pluck pluck, StringGeometry string) {
        float life = pluck.age / 2.8f;
        float2 center = mix(string.fret, string.bridge, string.pick);
        center.x -= 274 * life + 35 * (1 - exp(-life * 10));
        center.y -= 194 * life + (34 + 16 * pluck.drift) * sin(life * M_PI_F);
        return center;
    }
}
