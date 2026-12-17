#!/bin/sh
# Linux GIO test. Run from package/src/hop/native.
set -eu
test "$(uname -s)" = Linux
dir=$(mktemp -d /tmp/spark-applications.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
"${CXX:-c++}" -std=c++17 -nostdinc++ applications_test.cpp -ldl -o "$dir/check"
export XDG_DATA_HOME="$dir" XDG_DATA_DIRS="$dir"
mkdir "$dir/applications"
cat > "$dir/applications/spark.desktop" <<ENTRY
[Desktop Entry]
Name=Spark fixture
Type=Application
Exec=/usr/bin/touch $dir/launched
ENTRY
cat > "$dir/applications/hidden.desktop" <<ENTRY
[Desktop Entry]
Name=Hidden fixture
Type=Application
NoDisplay=true
Exec=/usr/bin/touch $dir/unexpected
ENTRY
"$dir/check"
for _ in 1 2 3 4 5; do
    if test -e "$dir/launched"; then break; fi
    sleep 1
done
test -e "$dir/launched"
test ! -e "$dir/unexpected"
