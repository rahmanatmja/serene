"""Draws Serene's app icon (1024x1024, no alpha): a cream lens ring with a warm
halation glow around a sunset-like gradient, on warm black, with fine film grain."""
import os, math
import numpy as np, cv2, cairocffi as cairo

S = 1024
OUT = os.path.join(os.path.dirname(__file__), "..", "Serene", "Resources", "Assets.xcassets", "AppIcon.appiconset")

surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, S, S)
c = cairo.Context(surf)

# background: warm black, slightly lifted top-left
bg = cairo.RadialGradient(S * 0.32, S * 0.28, 0, S * 0.5, S * 0.5, S * 0.78)
bg.add_color_stop_rgb(0, 0.17, 0.13, 0.11)
bg.add_color_stop_rgb(1, 0.05, 0.045, 0.04)
c.set_source(bg); c.paint()

cx, cy, R = S / 2, S / 2 + 6, 300
# inner "sunset through the lens"
inner = cairo.RadialGradient(cx + 70, cy - 90, 10, cx, cy, R - 18)
inner.add_color_stop_rgb(0.00, 1.00, 0.80, 0.52)
inner.add_color_stop_rgb(0.28, 0.95, 0.52, 0.24)
inner.add_color_stop_rgb(0.62, 0.42, 0.15, 0.09)
inner.add_color_stop_rgb(1.00, 0.10, 0.06, 0.05)
c.arc(cx, cy, R - 18, 0, 2 * math.pi); c.set_source(inner); c.fill()

# ring
c.set_line_width(36)
c.set_source_rgb(0.94, 0.90, 0.83)
c.arc(cx, cy, R, 0, 2 * math.pi); c.stroke()
# thin inner ring detail
c.set_line_width(4)
c.set_source_rgba(0.94, 0.90, 0.83, 0.55)
c.arc(cx, cy, R - 44, 0, 2 * math.pi); c.stroke()

buf = np.frombuffer(surf.get_data(), np.uint8).reshape(S, S, 4)[..., :3][..., ::-1].astype(np.float32) / 255  # BGRA->RGB

# halation glow around the ring
mask = np.zeros((S, S), np.float32)
cv2.circle(mask, (int(cx), int(cy)), R, 1.0, 36, lineType=cv2.LINE_AA)
glow = cv2.GaussianBlur(mask, (0, 0), 26)[..., None] * np.array([1.0, 0.36, 0.14], np.float32) * 0.9
img = 1 - (1 - buf) * (1 - np.clip(glow, 0, 1))

# film grain
rng = np.random.default_rng(7)
g = cv2.GaussianBlur(rng.standard_normal((S, S)).astype(np.float32), (0, 0), 0.9)
g /= g.std()
L = img @ np.array([0.2126, 0.7152, 0.0722], np.float32)
w = 0.15 + 3.4 * L * (1 - L)
img = np.clip(img + (g * 0.03 * w)[..., None], 0, 1)

out = cv2.cvtColor((img * 255 + 0.5).astype(np.uint8), cv2.COLOR_RGB2BGR)
os.makedirs(OUT, exist_ok=True)
cv2.imwrite(os.path.join(OUT, "icon-1024.png"), out)
print("ok")
