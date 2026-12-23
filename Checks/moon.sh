#!/bin/bash
# Compiles the moon stacking for the Mac and runs it on made-up frames.
set -eo pipefail
T=$(mktemp -d)
sed '/^\/\/\/ Takes the series/,$d' Serene/Camera/MoonStack.swift > "$T/MoonStack.swift"
cp Checks/moon.swift "$T/main.swift"
xcrun -sdk macosx swiftc -O "$T/main.swift" "$T/MoonStack.swift" -o "$T/check"
"$T/check"
