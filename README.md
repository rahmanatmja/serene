# Serene

Film camera for iPhone with live film looks (Fuji / Kodak / CCD / Cinestill-inspired), built in SwiftUI + Core Image + Metal.

## Status — v0.1
- Live filtered viewfinder (Metal), lens buttons .5 / 1 / 2 / 3
- 10 looks: Natural, Chrome, Neg, Eterna, Velvia, Portra, Gold, 800T, CCD, Acros
- Adjust: look strength, exposure, temperature, contrast, saturation, fade, grain, halation, vignette, light leak
- **Bake** save: filter is rendered into a full-res HEIC; the original is not kept

## Roadmap
- v0.2 — Editable mode (original + recipe via PHAdjustmentData), re-edit screen
- v0.3 — ✅ LUT pack (24), import `.cube` from Files (auto-smoothed), Apple ProRAW
- v0.4 — ✅ Video recording (1080p HEVC + audio) with the live look

## Build (no Mac needed)
Every push to `main` runs **GitHub Actions** (macOS runner): XcodeGen → xcodebuild (unsigned) → `Serene.ipa`, published under **Releases** (`build-N`).

Install on iPhone with **Sideloadly** (Windows, free Apple ID, re-sign every 7 days), AltStore/SideStore, or try LiveContainer.

## Project layout
```
project.yml                 XcodeGen spec (the .xcodeproj is generated in CI)
Serene/App                  App entry
Serene/Camera               Capture session, live Metal preview, photo processing
Serene/Filters              Looks, settings/recipe, .cube loader, film pipeline
Serene/Photos               Saving to the photo library
Serene/UI                   Camera screen, adjust panel
Serene/Resources/LUTs       Built-in 33³ .cube LUTs
tools/make_luts.py          Regenerates the built-in LUTs
```
