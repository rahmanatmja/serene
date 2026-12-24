#include <CoreImage/CoreImage.h>

// Core Image colour kernels for Serene's film effects.
// Kernels (not built-in compositing filters) keep the maths exact and alpha at 1 —
// built-in "addition" compositing also adds alpha, which darkens and corrupts the image.

extern "C" {
namespace coreimage {

    /// One pass for the gamma-space finishing steps: fade, vignette, grain, scratches, dust.
    /// g = (grain amount, grain colour mix, dust, scratches)
    /// v = (vignette, fade, centre x, centre y); halfSize = half the image size.
    float4 serene_finish(sample_t img, sample_t grain, sample_t dust, sample_t scratch,
                         float4 g, float4 v, float2 halfSize, destination dest) {
        float3 c = img.rgb;

        // Fade: lifted, very slightly warm blacks.
        float a = v.y * 0.14;
        c = c * (1.0 - a) + a * float3(1.0, 1.0, 0.92);

        // Vignette: smooth darkening towards the corners.
        float2 d = (dest.coord() - float2(v.z, v.w)) / halfSize;
        float r = length(d) * 0.7071;
        float fall = pow(clamp((r - 0.25) / 0.85, 0.0, 1.0), 1.6);
        c *= clamp(1.0 - v.x * fall * 1.2, 0.0, 1.0);

        // Grain: luminance-weighted, additive (brightness never shifts).
        float3 gr = mix(float3(grain.g), grain.rgb, g.y) - 0.5;
        float L = clamp(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
        c += gr * g.x * (0.15 + 3.4 * L * (1.0 - L));

        // Scratches: texture centred on 0.5, light and dark lines.
        c += (scratch.r - 0.5) * g.w * 0.9;

        // Dust: white specks, screened.
        float ds = clamp(dust.r * g.z, 0.0, 1.0);
        c = 1.0 - (1.0 - clamp(c, 0.0, 1.0)) * (1.0 - ds);

        return float4(c, img.a);
    }

    /// Glow (halation / bloom): tinted blurred highlight masks, screen-blended.
    /// keepOff = 1 keeps the glow off the highlight itself (halation), 0 lets it cover it (bloom).
    float4 serene_glow(sample_t img, sample_t mask, sample_t small, sample_t large,
                       float amount, float3 tint, float keepOff) {
        float m = mask.r;
        float glow = (0.6 * small.r + 0.4 * large.r) * (1.0 - keepOff * m) * amount;
        float3 t = clamp(glow * tint, 0.0, 1.0);
        float3 base = clamp(img.rgb, 0.0, 1.0);
        return float4(1.0 - (1.0 - base) * (1.0 - t), img.a);
    }

    /// Highlight mask: ((L − t) / (1 − t))², clamped.
    float4 serene_highlight_mask(sample_t img, float threshold) {
        float L = dot(img.rgb, float3(0.2126, 0.7152, 0.0722));
        float m = clamp((L - threshold) / (1.0 - threshold), 0.0, 1.0);
        m = m * m;
        return float4(m, m, m, 1.0);
    }

    /// Double exposure: lighten-style blend of two frames (keeps the brightest parts of each).
    float4 serene_double(sample_t a, sample_t b, float mixAmount) {
        float3 screen = 1.0 - (1.0 - clamp(a.rgb, 0.0, 1.0)) * (1.0 - clamp(b.rgb, 0.0, 1.0));
        float3 avg = 0.5 * (a.rgb + b.rgb);
        return float4(mix(avg, screen, mixAmount), 1.0);
    }

    /// Zebra stripes over clipped highlights (preview only). t moves the stripes.
    float4 serene_zebra(sample_t img, float threshold, float t, destination dest) {
        float L = dot(img.rgb, float3(0.2126, 0.7152, 0.0722));
        float2 p = dest.coord();
        float stripe = step(0.5, fract((p.x + p.y + t) / 14.0));
        if (L > threshold) {
            return float4(mix(img.rgb, float3(stripe), 0.75), 1.0);
        }
        return img;
    }

    /// Focus peaking: colours edges with strong local contrast (preview only).
    float4 serene_peaking(sampler src, float threshold, float3 tint) {
        float2 c = src.coord();
        float2 d = src.transform(float2(1.0, 1.0)) - src.transform(float2(0.0, 0.0));
        float3 w = float3(0.2126, 0.7152, 0.0722);
        float lx = dot(src.sample(c + float2(d.x, 0.0)).rgb, w) - dot(src.sample(c - float2(d.x, 0.0)).rgb, w);
        float ly = dot(src.sample(c + float2(0.0, d.y)).rgb, w) - dot(src.sample(c - float2(0.0, d.y)).rgb, w);
        float g = sqrt(lx * lx + ly * ly);
        float4 base = src.sample(c);
        float k = smoothstep(threshold, threshold * 1.6, g);
        return float4(mix(base.rgb, tint, k * 0.9), base.a);
    }

    /// Portrait: how blurred a point is, from its disparity (1 / distance). 0.5 = sharp, > 0.5 behind, < 0.5 in front.
    float4 serene_coc(sample_t d, float focus, float scale, float amount) {
        float x = (focus - d.r) / max(scale, 0.01);
        float m = clamp((abs(x) - 0.10) * 1.25, 0.0, 1.0) * amount;
        if (x < 0.0) { m *= 0.8; }      // in front of the focus: a little gentler
        float v = 0.5 + 0.5 * sign(x) * m;
        return float4(v, v, v, 1.0);
    }

    /// Enlarges the small blur map along the edges of the picture (both already have the same size).
    /// step = distance between two values of the small map.
    float4 serene_edges(sampler map, sampler guide, float step, destination dest) {
        float2 p = dest.coord();
        float3 here = sqrt(max(guide.sample(guide.transform(p)).rgb, 0.0));
        float sum = 0.0, total = 0.0;
        for (int j = -2; j <= 2; j++) {
            for (int i = -2; i <= 2; i++) {
                float2 q = p + float2(float(i), float(j)) * step;
                float3 d = sqrt(max(guide.sample(guide.transform(q)).rgb, 0.0)) - here;
                float w = exp(-float(i * i + j * j) / 4.5) * (exp(-dot(d, d) / 0.012) + 0.002);
                sum += map.sample(map.transform(q)).r * w;
                total += w;
            }
        }
        float v = sum / total;
        return float4(v, v, v, 1.0);
    }

    /// Blur map without the subject (r) and how much of it is left (g).
    float4 serene_cocout(sample_t coc, sample_t grown) {
        float k = 1.0 - clamp(grown.r, 0.0, 1.0);
        return float4(coc.r * k, k, 0.0, 1.0);
    }

    /// How far out of focus, 0...1 (1 = the full blur of this lens).
    float4 serene_cocabs(sample_t coc, float amount) {
        float v = clamp(abs(coc.r - 0.5) * 2.0 / max(amount, 0.02), 0.0, 1.0);
        return float4(v, v, v, 1.0);
    }

    /// Exact outline: the subject is sharp, and right next to it the background has the background's own blur.
    /// away: the least blur close by; people far behind the subject are not kept sharp by the mask.
    float4 serene_cocfix(sample_t coc, sample_t matte, sample_t grown, sample_t around, sample_t away) {
        float here = 1.0 - smoothstep(0.35, 0.7, away.r);
        float m = smoothstep(0.3, 0.7, matte.r) * here;
        float back = around.g > 0.02 ? around.r / around.g : coc.r;
        float v = mix(coc.r, back, clamp(grown.r, 0.0, 1.0) * here * (1.0 - m));
        v = mix(v, 0.5, m);
        return float4(v, v, v, 1.0);
    }

    // Lens blur in two layers: what is behind the focus, and what is in front of it. They are blurred
    // separately and stacked, so no sharp line is left where one meets the other.
    // R = widest blur in pixels; the blur map is 0.5 in focus, up to 1 behind, down to 0 in front.
    float serene_lamp(float3 c) { return 1.0 + 5.0 * smoothstep(0.6, 1.0, dot(c, float3(0.2126, 0.7152, 0.0722))); }

    /// Small disc within one layer: prepares the picture (and fills gaps) for the wide ones.
    float4 serene_within(sampler src, sampler coc, float R, float size, float taps, destination dest) {
        float2 p = dest.coord();
        float4 base = src.sample(src.transform(p));
        float c0 = (coc.sample(coc.transform(p)).r - 0.5) * 2.0;
        float r0 = abs(c0) * R;
        float3 sum = base.rgb * 0.001;
        float total = 0.001;
        int n = int(taps);
        for (int i = 0; i < n; i++) {
            float r = sqrt((float(i) + 0.5) / taps) * size;
            float a = float(i) * 2.39996323;
            float2 q = p + float2(cos(a), sin(a)) * r;
            float c1 = (coc.sample(coc.transform(q)).r - 0.5) * 2.0;
            if (c1 * c0 <= 0.0) { continue; }
            float3 s = src.sample(src.transform(q)).rgb;
            float w = smoothstep(r - 1.0, r + 1.0, min(abs(c1) * R, r0)) * serene_lamp(s);
            sum += s * w;
            total += w;
        }
        return float4(sum / total, base.a);
    }

    /// Everything behind the focus; also filled in under the edge of what stands in front.
    float4 serene_far(sampler src, sampler coc, float R, float taps, destination dest) {
        float2 p = dest.coord();
        float4 base = src.sample(src.transform(p));
        float c0 = (coc.sample(coc.transform(p)).r - 0.5) * 2.0;
        float r0 = abs(c0) * R;
        float3 sum = base.rgb * 0.001;
        float total = 0.001;
        int n = int(taps);
        for (int i = 0; i < n; i++) {
            float r = sqrt((float(i) + 0.5) / taps) * R;
            float a = float(i) * 2.39996323;
            float2 q = p + float2(cos(a), sin(a)) * r;
            float c1 = (coc.sample(coc.transform(q)).r - 0.5) * 2.0;
            if (c1 <= 0.0) { continue; }
            float r1 = c1 * R;
            if (c0 > 0.0) { r1 = min(r1, r0 + 1.0); }
            float3 s = src.sample(src.transform(q)).rgb;
            float w = smoothstep(r - 1.0, r + 1.0, r1) * serene_lamp(s);
            sum += s * w;
            total += w;
        }
        return float4(sum / total, 1.0);
    }

    /// Everything in front of the focus: spreads over its own edge and thins out there (premultiplied).
    float4 serene_near(sampler src, sampler coc, float R, float taps, destination dest) {
        float2 p = dest.coord();
        float4 base = src.sample(src.transform(p));
        float3 sum = base.rgb * 0.0001;
        float total = 0.0001;
        float cover = 0.0;
        int n = int(taps);
        for (int i = 0; i < n; i++) {
            float r = sqrt((float(i) + 0.5) / taps) * R;
            float a = float(i) * 2.39996323;
            float2 q = p + float2(cos(a), sin(a)) * r;
            float c1 = (coc.sample(coc.transform(q)).r - 0.5) * 2.0;
            if (c1 >= 0.0) { continue; }
            float r1 = -c1 * R;
            float3 s = src.sample(src.transform(q)).rgb;
            float w = smoothstep(r - 1.0, r + 1.0, r1) * smoothstep(0.0, 0.06, -c1) * (R * R / max(r1 * r1, 4.0)) / taps;
            cover += w;
            w *= serene_lamp(s);
            sum += s * w;
            total += w;
        }
        float k = clamp(cover * 2.0, 0.0, 1.0);
        return float4(sum / total * k, k);
    }

    /// Sharp picture, background over it, foreground on top (the layers come from a smaller picture).
    float4 serene_layers(sample_t sharp, sample_t behind, sample_t front, sample_t coc, float R) {
        float c = (coc.r - 0.5) * 2.0;
        float3 out = mix(sharp.rgb, behind.rgb, smoothstep(0.5, 3.5, c * R));
        float k = max(clamp(front.a, 0.0, 1.0), smoothstep(0.5, 3.5, -c * R));
        float3 f = front.a > 0.001 ? front.rgb / front.a : out;
        return float4(mix(out, f, k), sharp.a);
    }

    /// Night mode, running average that leaves out what moved: where the new frame differs from the first one
    /// (both slightly blurred), it counts less.
    float4 serene_still(sample_t acc, sample_t b, sample_t softA, sample_t softB, float t) {
        float3 d = sqrt(max(softA.rgb, 0.0)) - sqrt(max(softB.rgb, 0.0));
        float w = t * (1.0 - smoothstep(0.05, 0.13, length(d)));
        return float4(mix(acc.rgb, b.rgb, w), 1.0);
    }

    /// Running average for night mode: a + (b - a) * t.
    float4 serene_lerp(sample_t a, sample_t b, float t) {
        return float4(mix(a.rgb, b.rgb, t), 1.0);
    }

    // ---- Editor: HSL per colour (8 bands) ----
    float3 serene_rgb2hsv(float3 c) {
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float d = mx - mn;
        float h = 0.0;
        if (d > 1e-5) {
            if (mx == c.r)      h = fmod((c.g - c.b) / d + 6.0, 6.0);
            else if (mx == c.g) h = (c.b - c.r) / d + 2.0;
            else                h = (c.r - c.g) / d + 4.0;
            h /= 6.0;
        }
        float s = mx > 1e-5 ? d / mx : 0.0;
        return float3(h, s, mx);
    }

    float3 serene_hsv2rgb(float3 c) {
        float3 p = abs(fract(c.xxx + float3(1.0, 2.0/3.0, 1.0/3.0)) * 6.0 - 3.0);
        return c.z * mix(float3(1.0), clamp(p - 1.0, 0.0, 1.0), c.y);
    }

    float serene_band(float h, float center, float width) {
        float d = abs(h - center);
        d = min(d, 1.0 - d);
        return clamp(1.0 - d / width, 0.0, 1.0);
    }

    float4 serene_hsl(sample_t img, float4 hueA, float4 hueB, float4 satA, float4 satB, float4 lumA, float4 lumB) {
        float3 hsv = serene_rgb2hsv(clamp(img.rgb, 0.0, 1.0));
        // red, orange, yellow, green, aqua, blue, purple, magenta
        float c[8] = {0.0, 0.083, 0.167, 0.333, 0.5, 0.611, 0.75, 0.889};
        float hs[8] = {hueA.x, hueA.y, hueA.z, hueA.w, hueB.x, hueB.y, hueB.z, hueB.w};
        float ss[8] = {satA.x, satA.y, satA.z, satA.w, satB.x, satB.y, satB.z, satB.w};
        float ls[8] = {lumA.x, lumA.y, lumA.z, lumA.w, lumB.x, lumB.y, lumB.z, lumB.w};
        float dh = 0.0, ds = 0.0, dl = 0.0;
        for (int i = 0; i < 8; i++) {
            float w = serene_band(hsv.x, c[i], 0.09);
            dh += w * hs[i]; ds += w * ss[i]; dl += w * ls[i];
        }
        float colourful = smoothstep(0.04, 0.25, hsv.y);
        hsv.x = fract(hsv.x + dh * 0.08 * colourful + 1.0);
        hsv.y = clamp(hsv.y * (1.0 + ds * colourful), 0.0, 1.0);
        hsv.z = clamp(hsv.z * (1.0 + dl * 0.35 * colourful), 0.0, 1.0);
        float3 rgb = serene_hsv2rgb(hsv);
        // keep out-of-range input untouched where nothing changed
        return float4(rgb, img.a);
    }

    /// Split toning: tint shadows and highlights (gamma space).
    float4 serene_split(sample_t img, float3 shadowTint, float3 highTint, float balance) {
        float L = dot(img.rgb, float3(0.2126, 0.7152, 0.0722));
        float pivot = clamp(0.5 + balance * 0.3, 0.1, 0.9);
        float ws = 1.0 - smoothstep(0.0, pivot * 2.0, L);
        float wh = smoothstep(pivot * 2.0 - 1.0, 1.0, L);
        float3 rgb = img.rgb + shadowTint * ws + highTint * wh;
        return float4(rgb, img.a);
    }
}
}
