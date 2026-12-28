#pragma once
#include <metal_stdlib>

namespace moonlit {
    // Artwork coordinates, with the still sky above the moon clipped in SwiftUI.
    inline metal::float4 clip(metal::float2 point) {
        metal::float2 uv = (point - metal::float2(0, 186)) / metal::float2(1586, 806);
        return metal::float4(uv * metal::float2(2, -2) + metal::float2(-1, 1), 0, 1);
    }
}
