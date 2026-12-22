"""Synthesises Serene's shutter sounds (no samples): python3 tools/make_sounds.py"""
import os, wave
import numpy as np
SR = 44100
OUT = os.path.join(os.path.dirname(__file__), "..", "Serene", "Resources", "Sounds")
rng = np.random.default_rng(7)

def hit(buf, at, gain, lo, hi, decay, thump=0.0, thump_hz=150.0):
    """One mechanical click: band-limited noise burst with metal resonances and an optional low thump."""
    n = int(SR * decay * 7)
    t = np.arange(n) / SR
    spec = np.fft.rfft(rng.standard_normal(n))
    f = np.fft.rfftfreq(n, 1 / SR)
    spec *= np.exp(-((np.log(np.maximum(f, 1)) - np.log(np.sqrt(lo * hi))) / (0.5 * np.log(hi / lo))) ** 2)
    x = np.fft.irfft(spec, n)
    x /= np.abs(x).max()
    x *= np.exp(-t / decay)
    for hz, g in ((lo * 1.7, .35), (hi * .55, .25)):
        x += g * np.sin(2 * np.pi * hz * t + rng.uniform(0, 6)) * np.exp(-t / (decay * .8))
    x += thump * np.sin(2 * np.pi * thump_hz * t * (1 - 1.2 * t)) * np.exp(-t / (decay * 1.8))
    x[:20] *= np.linspace(0, 1, 20)
    i = int(at * SR)
    x = x[: len(buf) - i]
    buf[i:i + len(x)] += gain * x

def save(name, x, peak):
    x = np.tanh(x * 1.2)
    x *= peak / np.abs(x).max()
    x[-400:] *= np.linspace(1, 0, 400)
    with wave.open(os.path.join(OUT, name + ".wav"), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes((x * 32767).astype("<i2").tobytes())

os.makedirs(OUT, exist_ok=True)
b = np.zeros(int(SR * .32))
hit(b, 0, .9, 900, 5200, .010, .9, 135); hit(b, .012, .45, 2200, 8500, .005)
hit(b, .082, 1., 1100, 6200, .011, .7, 165); hit(b, .098, .35, 2500, 9000, .006); hit(b, .13, .12, 700, 3000, .018)
save("slr", b, .85)
b = np.zeros(int(SR * .18))
hit(b, 0, .8, 1600, 6500, .005, .25, 210); hit(b, .034, .5, 2000, 7500, .004); hit(b, .05, .12, 900, 3500, .01)
save("rangefinder", b, .6)
b = np.zeros(int(SR * .5))
hit(b, 0, .8, 2200, 8000, .004, .15, 260)
t = np.arange(int(SR * .3)) / SR
f0 = 330 + 90 * np.minimum(t / .06, 1)
ph = 2 * np.pi * np.cumsum(f0) / SR
motor = sum(np.sin(k * ph) / k ** 1.3 for k in range(1, 9)) * (1 + .35 * np.sin(2 * np.pi * 62 * t))
motor *= np.minimum(t / .02, 1) * np.minimum((.3 - t) / .05, 1)
b[int(.07 * SR):int(.07 * SR) + len(t)] += .13 * motor
hit(b, .38, .25, 1800, 6000, .005)
save("compact", b, .6)
b = np.zeros(int(SR * .62))
for i in range(11):
    hit(b, .02 + .046 * i + rng.uniform(-.004, .004), .35 + .25 * np.sin(np.pi * i / 10), 1500, 6000, .004, .12, 240)
hit(b, .55, .8, 1000, 4500, .008, .4, 170)
save("wind", b, .5)
