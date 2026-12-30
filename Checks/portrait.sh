#!/bin/bash
# The portrait blur on a made-up scene: no line between a blurred foreground and a blurred background.
set -eo pipefail
T=$(mktemp -d)
cat > "$T/Stubs.swift" <<'S'
import CoreImage
import Foundation
enum RecipeRenderer { static func normalized(_ i: CIImage) -> CIImage { i.transformed(by: CGAffineTransform(translationX: -i.extent.minX, y: -i.extent.minY)) } }
struct FilmSettings { var portraitBlur = 0.0, focusX = -1.0, focusY = -1.0 }
S
(echo "import CoreImage"; sed -n '/^enum FilmKernels/,/^}/p' Serene/Filters/FilmPipeline.swift) > "$T/Kernels.swift"
xcrun -sdk macosx metal -fcikernel -c Serene/Filters/FilmKernels.ci.metal -o "$T/k.air"
xcrun -sdk macosx metallib -cikernel "$T/k.air" -o "$T/default.metallib"
cp Checks/portrait.swift "$T/main.swift"
xcrun -sdk macosx swiftc -O -target $(uname -m)-apple-macos15.0 "$T/main.swift" "$T/Stubs.swift" "$T/Kernels.swift" Serene/Filters/Portrait.swift -o "$T/check"
"$T/check"
