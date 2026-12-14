"""Generate Serene's tileable film-grain textures (RGB = 3 independent grain fields).

Boolean-model film grain: silver grains are random discs (Poisson process) whose
radii vary; the developed density is 1 - exp(-coverage). Convolution is done with
FFT (circular), so every texture tiles seamlessly. Higher ISO stocks get bigger,
more varied grains and low-frequency clumping.
Run: python3 tools/make_grain.py   (writes Serene/Resources/Grain/*.png)
"""
import os
import numpy as np
import cv2

S = 1024
OUT = os.path.join(os.path.dirname(__file__), "..", "Serene", "Resources", "Grain")

# name: (mean radius px, radius spread, grains per px, clumping)
TYPES = {
    "fine":   (0.55, 0.20, 1.40, 0.00),
    "iso400": (0.80, 0.30, 0.80, 0.04),
    "push":   (1.10, 0.35, 0.45, 0.06),
    "16mm":   (1.45, 0.35, 0.28, 0.07),
    "super8": (1.90, 0.40, 0.17, 0.08),
}

def disc_kernel_fft(r):
    y, x = np.mgrid[0:S, 0:S]
    x = np.minimum(x, S - x); y = np.minimum(y, S - y)
    d = np.hypot(x, y)
    k = np.clip(r + 0.5 - d, 0, 1)  # anti-aliased disc
    return np.fft.rfft2(k / max(k.sum(), 1e-6) * np.pi * r * r)

def lowfreq(rng, scale):
    n = rng.standard_normal((S, S))
    f = np.fft.rfft2(n)
    fy = np.fft.fftfreq(S)[:, None]; fx = np.fft.rfftfreq(S)[None, :]
    f *= np.exp(-(fx**2 + fy**2) * (S / scale) ** 2)
    lf = np.fft.irfft2(f, s=(S, S))
    return lf / (lf.std() + 1e-9)

def field(rng, r, spread, dens, clump):
    radii = np.clip(r * np.exp(spread * rng.standard_normal(4)), 0.35, None)  # 4 size classes
    lf = 1 + clump * lowfreq(rng, 5 * r)
    cov = np.zeros((S, S))
    for rad in radii:
        lam = dens / 4 * np.clip(lf, 0.05, None)
        pts = rng.poisson(lam).astype(np.float64)
        cov += np.fft.irfft2(np.fft.rfft2(pts) * disc_kernel_fft(rad), s=(S, S))
    g = 1 - np.exp(-cov * 0.9)
    z = (g - g.mean()) / (g.std() + 1e-9)
    return z

if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    for i, (name, p) in enumerate(TYPES.items()):
        rng = np.random.default_rng(100 + i)
        chans = [field(rng, *p) for _ in range(3)]
        img = np.stack(chans, -1)
        u8 = np.clip(128 + img * 40 + rng.uniform(-0.5, 0.5, img.shape), 0, 255).astype(np.uint8)
        cv2.imwrite(os.path.join(OUT, f"grain_{name}.png"), cv2.cvtColor(u8, cv2.COLOR_RGB2BGR))
        print(name, u8.mean(), u8.std())
