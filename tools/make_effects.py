"""Dust and scratch textures for Serene's film effects (2048², grayscale PNG).
dust.png:     black background, white specks / fibres (screened onto the photo).
scratches.png: mid-grey (128) background with thin vertical light and dark scratches.
Run: python3 tools/make_effects.py
"""
import os
import numpy as np, cv2

S = 2048
OUT = os.path.join(os.path.dirname(__file__), "..", "Serene", "Resources", "Effects")
rng = np.random.default_rng(42)

def dust():
    img = np.zeros((S, S), np.float32)
    for _ in range(260):  # specks
        x, y = rng.integers(0, S, 2)
        r = max(1, int(abs(rng.normal(0, 2.2))) + 1)
        a = rng.uniform(0.35, 1.0)
        cv2.circle(img, (int(x), int(y)), r, a, -1, lineType=cv2.LINE_AA)
    for _ in range(26):   # fibres / hairs
        p = rng.uniform(0, S, 2)
        pts = [p.copy()]
        ang = rng.uniform(0, 2 * np.pi)
        for _ in range(rng.integers(12, 40)):
            ang += rng.normal(0, 0.35)
            p = p + 4 * np.array([np.cos(ang), np.sin(ang)])
            pts.append(p.copy())
        cv2.polylines(img, [np.array(pts, np.int32)], False, rng.uniform(0.4, 0.9), 1, lineType=cv2.LINE_AA)
    img = cv2.GaussianBlur(img, (0, 0), 0.7)
    return np.clip(img, 0, 1)

def scratches():
    img = np.zeros((S, S), np.float32)
    for _ in range(14):
        x = rng.uniform(0, S)
        y0 = rng.uniform(-S * 0.2, S * 0.5)
        y1 = y0 + rng.uniform(S * 0.3, S * 1.2)
        sign = 1 if rng.random() < 0.65 else -1
        a = rng.uniform(0.15, 0.5) * sign
        xs = x + np.cumsum(rng.normal(0, 0.25, 200))
        ys = np.linspace(y0, y1, 200)
        pts = np.stack([xs, ys], 1).astype(np.int32)
        cv2.polylines(img, [pts], False, a, 1, lineType=cv2.LINE_AA)
    img = cv2.GaussianBlur(img, (0, 0), 0.6)
    return np.clip(0.5 + img, 0, 1)

if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    cv2.imwrite(os.path.join(OUT, "dust.png"), (dust() * 255 + 0.5).astype(np.uint8))
    cv2.imwrite(os.path.join(OUT, "scratches.png"), (scratches() * 255 + 0.5).astype(np.uint8))
    print("ok")
