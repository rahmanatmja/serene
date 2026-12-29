#!/bin/bash
# Which way up a photo is saved.
set -eo pipefail
T=$(mktemp -d)
cp Checks/hold.swift "$T/main.swift"
xcrun -sdk macosx swiftc "$T/main.swift" Serene/Camera/HoldAngle.swift -o "$T/check"
"$T/check"
