#!/bin/bash
# Opening and saving a film like those of a DJI camera: 10-bit, turned, with a preview picture and time code as extra tracks.
set -eo pipefail
T=$(mktemp -d)
cp Checks/video.swift "$T/main.swift"
xcrun -sdk macosx swiftc -O -target $(uname -m)-apple-macos15.0 "$T/main.swift" Serene/Filters/VideoLook.swift Serene/Filters/VideoCut.swift Serene/Photos/LiveMaker.swift -o "$T/check"
"$T/check" Checks/clip.mp4
