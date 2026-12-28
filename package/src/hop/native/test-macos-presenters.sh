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
for test in default_menu_macos_test managed_updates_macos_test pointer_passthrough_macos_test component_bitmap_test component_metal_test; do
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

# Verify the optional hook against the exact Dawn image staged for this SDK.
# This needs no display or Metal adapter on the build runner.
if [ -n "${2:-}" ]; then
    cd ../../ui-core
    ELECTROBUN_UI_TEST_DAWN="$2" "${ZIG:-zig}" build test -Dtest-filter="Dawn Metal" --summary all
fi
