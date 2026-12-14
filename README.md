# Serene

Film camera for iPhone — live film looks, real film-grain textures, re-editable photos.
SwiftUI + AVFoundation + Core Image (Metal kernels). Personal build (sideloaded).

## v1.0
**Camera**
- Live filtered viewfinder (Metal); Frame or Full-screen view; grid; level
- Tap = focus/expose · hold = AE/AF lock · drag up/down = exposure · pinch = zoom to the max
- Lenses .5 / 1 / 2 / 3, optional *native lenses only*, macro on/off, front camera
- Ratios 3:4 · 2:3 · 9:16 · 1:1, timer 3s/10s, flash, date stamp
- Apple ProRAW (developed from RAW in Bake mode, DNG kept in Editable mode)
- Video 1080p/4K, 24/30 fps, stabilisation — look rendered into every frame, with audio

**Looks**
- Serene looks (OKLab-graded), 24-LUT pack, import your own `.cube` (auto-smoothed)
- Tabs: ★ Favourites · Serene · Pack · Presets · Import
- Adjust: look strength, exposure, temp, contrast, saturation, fade, grain (5 film types, size, colour), halation, vignette, light leak
- Save your own presets

**Library**
- Everything goes to the *Serene* album; in-app gallery with video playback
- Bake (filtered only) or Editable (original + recipe; re-edit anytime, revert in Photos)
- Edit any photo from the iPhone library; copy / paste a recipe between photos

**Languages:** Bahasa Indonesia, English (switch in Settings, applies instantly).

## Build (no Mac needed)
Pushes to `main` are compile-checked by GitHub Actions. Pushing a `v*` tag builds the unsigned
`Serene.ipa` and publishes it as a GitHub Release (and on the `dist` branch).

## Tools
```
tools/make_luts.py   Serene film looks (.cube)
tools/make_grain.py  film-grain textures (boolean grain model, tileable)
tools/make_icon.py   app icon
```

## Note
The *Pack* LUTs come from third-party LUT collections; keep this repo private.
