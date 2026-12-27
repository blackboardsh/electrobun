#!/bin/sh
# Match the SDK shader used in this build. Accept a staged shader directory
# from release CI, or generate a local copy using naga-cli.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
shaders=${1:-"$work"}
if [ "$shaders" = "$work" ]; then
    python3 shader.py "$work"
fi
for test in default_menu_macos_test component_bitmap_test component_metal_test; do
    xcrun clang++ -std=c++20 -fobjc-arc -I"$shaders" -framework Cocoa \
        -framework Metal -framework QuartzCore "$test.mm" -o "$work/$test"
    "$work/$test" || {
        status=$?
        if [ "$test" = component_metal_test ] && [ "$status" = 2 ]; then
            echo "Metal pixel test skipped because MTLCreateSystemDefaultDevice returned nil"
        else
            exit "$status"
        fi
    }
done
