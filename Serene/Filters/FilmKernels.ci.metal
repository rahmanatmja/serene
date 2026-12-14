#include <CoreImage/CoreImage.h>

// Core Image colour kernels for Serene's film effects.
// Written as kernels (not built-in compositing filters) so the maths is exact and
// alpha always stays 1 — built-in "addition" compositing also adds alpha, which
// darkens and corrupts the image.

extern "C" {
namespace coreimage {

    /// Film grain: img + (grain − 0.5)·amount·w(L), w = 0.15 + 3.4·L·(1−L).
    /// `tex` holds three independent grain fields (R, G, B); G is used for mono grain.
    float4 serene_grain(sample_t img, sample_t tex, float amount, float colorMix) {
        float3 g = mix(float3(tex.g), tex.rgb, colorMix) - 0.5;
        float L = dot(img.rgb, float3(0.2126, 0.7152, 0.0722));
        float w = 0.15 + 3.4 * clamp(L, 0.0, 1.0) * (1.0 - clamp(L, 0.0, 1.0));
        return float4(img.rgb + g * amount * w, img.a);
    }

    /// Halation: red-orange glow from blurred highlight masks, kept off the highlight
    /// itself, screen-blended over the image.
    float4 serene_halation(sample_t img, sample_t mask, sample_t small, sample_t large, float amount) {
        float m = mask.r;
        float glow = (0.6 * small.r + 0.4 * large.r) * (1.0 - m) * amount;
        float3 tint = clamp(glow * float3(1.0, 0.32, 0.10), 0.0, 1.0);
        float3 base = clamp(img.rgb, 0.0, 1.0);
        return float4(1.0 - (1.0 - base) * (1.0 - tint), img.a);
    }

    /// Highlight mask for halation: ((L − 0.8) / 0.2)², clamped.
    float4 serene_highlight_mask(sample_t img) {
        float L = dot(img.rgb, float3(0.2126, 0.7152, 0.0722));
        float m = clamp((L - 0.8) / 0.2, 0.0, 1.0);
        m = m * m;
        return float4(m, m, m, 1.0);
    }
}
}
