"""Generate Serene's built-in film-look LUTs (.cube, 33^3).

Looks are graded in OKLab/OKLCh (perceptual), the way a colourist would:
  1. per-hue hue shift / chroma / lightness (e.g. greens -> teal, warmer skin)
  2. filmic tone curve on lightness (contrast, toe, highlight shoulder, black/white point)
  3. chroma roll-off in deep shadows and bright highlights (like film)
  4. split toning (shadow / highlight tint) and overall warmth
These are original looks *inspired by* popular film stocks, not manufacturer recipes.

Run:  python3 tools/make_luts.py   (writes Serene/Resources/LUTs/*.cube)
"""
import os
import numpy as np

N = 33
OUT = os.path.join(os.path.dirname(__file__), "..", "Serene", "Resources", "LUTs")

# ---------------------------------------------------------------- colour maths
def srgb_to_lin(c):
    c = np.clip(c, 0, 1)
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)

def lin_to_srgb(c):
    c = np.clip(c, 0, None)
    return np.where(c <= 0.0031308, c * 12.92, 1.055 * np.power(c, 1 / 2.4) - 0.055)

M1 = np.array([[0.4122214708, 0.5363325363, 0.0514459929],
               [0.2119034982, 0.6806995451, 0.1073969566],
               [0.0883024619, 0.2817188376, 0.6299787005]])
M2 = np.array([[0.2104542553, 0.7936177850, -0.0040720468],
               [1.9779984951, -2.4285922050, 0.4505937099],
               [0.0259040371, 0.7827717662, -0.8086757660]])
M1i = np.linalg.inv(M1)
M2i = np.linalg.inv(M2)

def srgb_to_oklab(c):
    return np.cbrt(srgb_to_lin(c) @ M1.T) @ M2.T

def oklab_to_srgb(lab):
    lms = (lab @ M2i.T) ** 3
    return np.clip(lin_to_srgb(lms @ M1i.T), 0, 1)

# ---------------------------------------------------------------- grading ops
def tone(L, contrast=0.0, pivot=0.55, black=0.0, white=1.0, shoulder=0.0, toe=0.0):
    """Filmic curve on OKLab L (0..1)."""
    x = np.clip(L, 0, 1)
    if contrast > 0:
        k = 4 + 6 * contrast
        sig = lambda v: 1 / (1 + np.exp(-k * (v - pivot)))
        s = (sig(x) - sig(0.0)) / (sig(1.0) - sig(0.0))
        x = x + min(contrast * 1.6, 1.0) * (s - x)
    elif contrast < 0:
        x = x + (-contrast) * 0.6 * (pivot - x)
    if toe:       # lift & soften the deepest shadows
        x = x + toe * 0.25 * (1 - np.clip(x / 0.35, 0, 1)) ** 2 * 0.35
    if shoulder:  # gentle highlight roll-off instead of hard clipping
        t = 0.72
        y = t + (1 - t) * np.tanh((x - t) / (1 - t) * (1 + shoulder)) / np.tanh(1 + shoulder)
        x = np.where(x > t, y, x)
    return black + np.clip(x, 0, 1) * (white - black)

def hue_w(h, center, width=38.0):
    d = np.abs(((h - center + 180) % 360) - 180)
    return np.clip(1 - d / width, 0, 1) ** 1.5

# OKLCh hue centres (degrees)
RED, ORANGE, SKIN, YELLOW, GREEN, CYAN, BLUE, MAGENTA = 29, 45, 60, 100, 140, 200, 262, 340

def grade(rgb, *, tone_args=None, chroma=1.0, hues=(), shadow_desat=0.0, hi_desat=0.0,
          shadow=(0, 0), highlight=(0, 0), mono=None, warmth=(0, 0)):
    lab = srgb_to_oklab(rgb)
    L, a, b = lab[:, 0].copy(), lab[:, 1], lab[:, 2]

    if mono is not None:  # black & white with a colour filter
        lin = srgb_to_lin(rgb) @ np.array(mono)
        L = np.cbrt(np.clip(lin, 0, None))
        a = np.zeros_like(L); b = np.zeros_like(L)

    C = np.hypot(a, b)
    H = np.degrees(np.arctan2(b, a)) % 360

    dH = np.zeros_like(H); cMul = np.ones_like(C); dL = np.zeros_like(L)
    for center, shift, cm, lo in hues:
        w = hue_w(H, center) * np.clip(C / 0.05, 0, 1)
        dH += w * shift
        cMul *= 1 + w * (cm - 1)
        dL += w * lo
    H = H + dH
    C = C * cMul * chroma
    L = L + dL

    if tone_args:
        L = tone(L, **tone_args)

    C = C * (1 - shadow_desat * np.clip(1 - L / 0.45, 0, 1) ** 2) \
          * (1 - hi_desat * np.clip((L - 0.75) / 0.25, 0, 1) ** 2)

    a = C * np.cos(np.radians(H)) + warmth[0]
    b = C * np.sin(np.radians(H)) + warmth[1]
    ws = np.clip(1 - L / 0.55, 0, 1) ** 1.3
    wh = np.clip((L - 0.5) / 0.5, 0, 1) ** 1.3
    a = a + ws * shadow[0] + wh * highlight[0]
    b = b + ws * shadow[1] + wh * highlight[1]
    return oklab_to_srgb(np.stack([L, a, b], -1))

# (a, b) tints in OKLab:  +a magenta/red, -a green, +b yellow, -b blue
LOOKS = {
    # Classic Chrome-ish: muted, firm shadows, olive greens, deep cyan-blue skies
    "classic_chrome": dict(
        tone_args=dict(contrast=0.3, pivot=0.5, black=0.015, shoulder=0.6),
        chroma=0.78,
        hues=[(GREEN, -14, 0.72, -0.02), (BLUE, -10, 0.85, -0.04), (RED, 6, 0.85, 0),
              (YELLOW, -8, 0.75, 0), (SKIN, 0, 0.95, 0.008)],
        shadow_desat=0.35, hi_desat=0.3, shadow=(-0.006, -0.008), highlight=(0.002, 0.008)),
    # Classic Negative-ish: punchy, cyan-green shadows, warm-magenta highlights
    "classic_neg": dict(
        tone_args=dict(contrast=0.45, pivot=0.52, black=0.01, shoulder=0.9),
        chroma=0.85,
        hues=[(GREEN, 20, 0.75, -0.02), (YELLOW, -10, 0.8, 0), (RED, -6, 1.05, -0.01),
              (BLUE, -8, 0.9, -0.03), (SKIN, -3, 0.95, 0)],
        shadow_desat=0.25, hi_desat=0.35, shadow=(-0.018, -0.006), highlight=(0.010, 0.012)),
    # Nostalgic Neg-ish: amber highlights, soft shadows, warm reds
    "nostalgic_neg": dict(
        tone_args=dict(contrast=0.18, pivot=0.5, black=0.025, shoulder=1.0, toe=0.5),
        chroma=0.95,
        hues=[(RED, 4, 1.08, 0), (ORANGE, 0, 1.05, 0.01), (GREEN, -10, 0.8, 0), (BLUE, 0, 0.85, -0.02)],
        shadow_desat=0.2, hi_desat=0.2, shadow=(0.002, -0.002), highlight=(0.010, 0.026)),
    # Eterna-ish (cinema): flat, low saturation, teal shadows — dark & cinematic
    "eterna": dict(
        tone_args=dict(contrast=-0.2, pivot=0.5, black=0.03, white=0.97, shoulder=1.0, toe=0.5),
        chroma=0.7,
        hues=[(GREEN, 14, 0.7, -0.02), (BLUE, -6, 0.85, -0.02), (SKIN, 0, 1.0, 0.0)],
        shadow_desat=0.15, hi_desat=0.4, shadow=(-0.014, -0.012), highlight=(0.004, 0.010)),
    # Velvia-ish: saturated landscape slide film
    "velvia": dict(
        tone_args=dict(contrast=0.5, pivot=0.52, shoulder=0.5),
        chroma=1.28,
        hues=[(GREEN, 6, 1.1, -0.02), (BLUE, -4, 1.15, -0.05), (RED, -4, 1.1, 0), (SKIN, 0, 0.88, 0)],
        shadow_desat=0.1, hi_desat=0.2),
    # Portra-ish: soft, warm skin, creamy highlights, muted greens/blues
    "portra_400": dict(
        tone_args=dict(contrast=0.1, pivot=0.5, black=0.025, shoulder=1.0, toe=0.5),
        chroma=0.9,
        hues=[(SKIN, 4, 1.05, 0.012), (GREEN, -14, 0.72, 0), (BLUE, -10, 0.78, 0), (YELLOW, -4, 0.9, 0)],
        shadow_desat=0.2, hi_desat=0.35, shadow=(0.0, -0.005), highlight=(0.006, 0.014)),
    # Gold-ish: golden, punchy, nostalgic
    "gold_200": dict(
        tone_args=dict(contrast=0.28, pivot=0.5, black=0.015, shoulder=0.8),
        chroma=1.08,
        hues=[(YELLOW, -6, 1.15, 0.01), (ORANGE, 0, 1.1, 0), (GREEN, -14, 0.85, 0), (BLUE, 0, 0.8, -0.02)],
        shadow_desat=0.2, hi_desat=0.2, highlight=(0.008, 0.026), warmth=(0.002, 0.008)),
    # 800T-ish: tungsten film — cool cast, cyan shadows, warm-red highlights
    "cinestill_800t": dict(
        tone_args=dict(contrast=0.28, pivot=0.5, black=0.015, shoulder=0.7),
        chroma=0.95,
        hues=[(RED, 0, 1.15, 0), (CYAN, 0, 1.1, 0), (SKIN, -6, 0.95, 0)],
        shadow_desat=0.15, hi_desat=0.25, shadow=(-0.014, -0.018), highlight=(0.012, 0.006),
        warmth=(-0.003, -0.012)),
    # 2000s CCD compact: cool, crisp, slightly magenta highlights
    "ccd_2005": dict(
        tone_args=dict(contrast=0.4, pivot=0.55),
        chroma=1.05,
        hues=[(BLUE, 0, 1.2, 0), (SKIN, -4, 0.95, 0.02), (GREEN, 8, 0.9, 0)],
        shadow=(0.0, -0.010), highlight=(0.006, -0.006), warmth=(0.0, -0.008)),
    # Acros-ish B&W: red-filter mix, deep blacks, smooth highlights
    "acros": dict(
        tone_args=dict(contrast=0.42, pivot=0.5, shoulder=0.8),
        mono=(0.40, 0.48, 0.12)),
}


def identity():
    g = np.linspace(0, 1, N)
    b, gg, r = np.meshgrid(g, g, g, indexing="ij")  # red fastest when flattened
    return np.stack([r, gg, b], axis=-1).reshape(-1, 3)


def build(name):
    return grade(identity(), **LOOKS[name])


def write_cube(name, data):
    path = os.path.join(OUT, f"{name}.cube")
    with open(path, "w") as f:
        f.write(f'TITLE "{name}"\nLUT_3D_SIZE {N}\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n')
        for r, g, b in data:
            f.write(f"{r:.6f} {g:.6f} {b:.6f}\n")
    return path


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    for name in LOOKS:
        print(write_cube(name, build(name)))
