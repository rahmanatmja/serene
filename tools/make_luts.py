"""Generate Serene's built-in film-look LUTs (.cube, 33^3).

Each look is a small parametric grade applied to an identity grid:
tone curve -> saturation (global + per-hue) -> channel curves -> split toning.
These are original approximations "inspired by" popular film looks,
not copies of any manufacturer's recipes.

Run:  python3 tools/make_luts.py   (writes Serene/Resources/LUTs/*.cube)
"""
import os
import numpy as np

N = 33
OUT = os.path.join(os.path.dirname(__file__), "..", "Serene", "Resources", "LUTs")

LUM = np.array([0.2126, 0.7152, 0.0722])


def identity():
    g = np.linspace(0, 1, N)
    b, gg, r = np.meshgrid(g, g, g, indexing="ij")  # r fastest when flattened
    return np.stack([r, gg, b], axis=-1).reshape(-1, 3)


def s_curve(x, amt):
    """amt>0 adds contrast, amt<0 flattens. Pivots at 0.5."""
    sm = x * x * (3 - 2 * x)
    return np.clip(x + amt * (sm - x), 0, 1)


def lift_gain(x, lift=0.0, gain=1.0, gamma=1.0):
    y = lift + x * (gain - lift)
    return np.clip(y, 0, 1) ** gamma


def rgb_to_hsv(c):
    r, g, b = c[:, 0], c[:, 1], c[:, 2]
    mx = c.max(1); mn = c.min(1); d = mx - mn + 1e-9
    h = np.where(mx == r, ((g - b) / d) % 6, np.where(mx == g, (b - r) / d + 2, (r - g) / d + 4)) / 6
    s = np.where(mx > 0, (mx - mn) / (mx + 1e-9), 0)
    return h, s, mx


def hue_weight(h, center, width=0.09):
    d = np.abs(((h - center + 0.5) % 1) - 0.5)
    return np.clip(1 - d / width, 0, 1)


def saturate(c, amt, per_hue=None):
    """amt: global multiplier. per_hue: list of (hue_center, multiplier)."""
    l = (c @ LUM)[:, None]
    mult = np.full(len(c), amt)
    if per_hue:
        h, s, _ = rgb_to_hsv(c)
        for center, m in per_hue:
            w = hue_weight(h, center)
            mult = mult * (1 + w * (m - 1))
    return np.clip(l + (c - l) * mult[:, None], 0, 1)


def split_tone(c, shadow=(0, 0, 0), highlight=(0, 0, 0)):
    l = (c @ LUM)[:, None]
    ws = (1 - l) ** 2
    wh = l ** 2
    return np.clip(c + ws * np.array(shadow) + wh * np.array(highlight), 0, 1)


def channels(c, r=(0, 1, 1), g=(0, 1, 1), b=(0, 1, 1)):
    out = c.copy()
    for i, (lift, gain, gamma) in enumerate((r, g, b)):
        out[:, i] = lift_gain(c[:, i], lift, gain, gamma)
    return out


def mono(c, filt=(0.3, 0.59, 0.11)):
    l = c @ np.array(filt)
    return np.repeat(l[:, None], 3, 1)


# Hue centers (0..1): red 0.0, orange 0.08, yellow 0.16, green 0.33, cyan 0.5, blue 0.62, magenta 0.83
LOOKS = {
    "classic_chrome": lambda c: split_tone(
        channels(saturate(s_curve(c, 0.45), 0.72, [(0.62, 0.8), (0.0, 0.85), (0.33, 0.8)]),
                 r=(0.01, 0.98, 1.0), b=(0.03, 0.96, 1.0)),
        shadow=(-0.02, 0.01, 0.03), highlight=(0.02, 0.01, -0.02)),
    "classic_neg": lambda c: split_tone(
        channels(saturate(s_curve(c, 0.6), 0.8, [(0.33, 0.7), (0.08, 1.1)]),
                 r=(0.0, 1.0, 1.08), g=(0.025, 0.98, 1.0), b=(0.04, 0.94, 1.0)),
        shadow=(-0.04, 0.035, 0.035), highlight=(0.04, -0.01, -0.03)),
    "velvia": lambda c: channels(saturate(s_curve(c, 0.55), 1.45, [(0.33, 1.1), (0.62, 1.15)]),
                                 r=(0.0, 1.0, 1.05), b=(0.0, 1.0, 1.04)),
    "eterna": lambda c: split_tone(
        channels(saturate(s_curve(c, -0.25), 0.68, [(0.08, 1.05), (0.33, 0.75)]),
                 r=(0.04, 0.95, 1.0), g=(0.045, 0.96, 1.0), b=(0.06, 0.95, 1.0)),
        shadow=(-0.03, 0.015, 0.035), highlight=(0.025, 0.012, -0.02)),
    "portra_400": lambda c: split_tone(
        channels(saturate(s_curve(c, 0.1), 0.92, [(0.06, 1.05), (0.62, 0.85), (0.33, 0.85)]),
                 r=(0.035, 1.0, 0.95), g=(0.03, 0.98, 0.97), b=(0.04, 0.92, 1.0)),
        shadow=(0.0, 0.01, 0.02), highlight=(0.03, 0.015, -0.02)),
    "gold_200": lambda c: split_tone(
        channels(saturate(s_curve(c, 0.3), 1.15, [(0.16, 1.2), (0.62, 0.9)]),
                 r=(0.02, 1.0, 0.94), g=(0.015, 0.99, 0.97), b=(0.0, 0.85, 1.05)),
        highlight=(0.04, 0.025, -0.04)),
    "ccd_2005": lambda c: split_tone(
        channels(saturate(s_curve(c, 0.35), 1.1, [(0.62, 1.2), (0.0, 0.95)]),
                 r=(0.0, 0.95, 1.0), g=(0.0, 1.0, 0.96), b=(0.05, 1.0, 0.82)),
        shadow=(-0.01, 0.0, 0.05), highlight=(0.02, -0.01, 0.05)),
    "cinestill_800t": lambda c: split_tone(
        channels(saturate(s_curve(c, 0.3), 0.95, [(0.0, 1.15), (0.5, 1.15)]),
                 r=(0.0, 0.87, 1.1), g=(0.015, 0.97, 1.0), b=(0.08, 1.0, 0.82)),
        shadow=(-0.03, 0.03, 0.07), highlight=(0.04, 0.0, -0.02)),
    "acros": lambda c: s_curve(lift_gain(mono(c, (0.35, 0.55, 0.10)), 0.02, 0.98), 0.5),
}


def write_cube(name, data):
    path = os.path.join(OUT, f"{name}.cube")
    with open(path, "w") as f:
        f.write(f'TITLE "{name}"\nLUT_3D_SIZE {N}\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n')
        for r, g, b in data:
            f.write(f"{r:.6f} {g:.6f} {b:.6f}\n")
    return path


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    base = identity()
    for name, fn in LOOKS.items():
        print(write_cube(name, fn(base.copy())))
