#!/bin/sh
# Exercise the macOS build script's filesystem logic with mocked platform tools.
set -eu
repo=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd -P)
REAL_MKDIR=$(command -v mkdir); export REAL_MKDIR
host_platform=$(uname -s)
root="$repo/tmp/native-build-shell-test-$$"
mkdir "$root"
project="$root/project"
mkdir -p "$project/tools/hwp-convert-rust" "$project/dist" "$root/bin" "$root/outside"
cp "$repo/tools/hwp-convert-rust/build-native.sh" "$project/tools/hwp-convert-rust/build-native.sh"
cat > "$root/bin/uname" <<'EOF'
#!/bin/sh
case "$1" in -s) echo Darwin ;; -m) echo arm64 ;; *) exit 2 ;; esac
EOF
cat > "$root/bin/cargo" <<'EOF'
#!/bin/sh
mkdir -p "$CARGO_TARGET_DIR/release"
if [ "${MOCK_LEAK:-}" = 1 ]; then printf '%s\n' "$CARGO_TARGET_DIR" > "$CARGO_TARGET_DIR/release/contentrium-hwp-convert"
else printf '#!/bin/sh\nexit 0\n' > "$CARGO_TARGET_DIR/release/contentrium-hwp-convert"; fi
printf '%s\n' "$CARGO_ENCODED_RUSTFLAGS" > "$CARGO_TARGET_DIR/../cargo-flags"
printf 'called\n' >> "$CARGO_TARGET_DIR/../cargo-calls"
EOF
cat > "$root/bin/shasum" <<'EOF'
#!/bin/sh
shift 2
if command -v sha256sum >/dev/null 2>&1; then exec sha256sum "$@"; fi
exec /usr/bin/shasum -a 256 "$@"
EOF
cat > "$root/bin/mkdir" <<'EOF'
#!/bin/sh
if [ "${1-}" = '-m' ]; then shift 2; fi
exec "$REAL_MKDIR" "$@"
EOF
chmod u+x "$root/bin/uname" "$root/bin/cargo" "$root/bin/shasum" "$root/bin/mkdir"
PATH="$root/bin:$PATH"; export PATH
sh "$project/tools/hwp-convert-rust/build-native.sh" "$project/dist/native-build" > "$root/result.txt"
[ -d "$project/tmp" ]
[ -f "$project/dist/native-build/contentrium-hwp-convert" ]
grep -q 'Platform: macos-arm64' "$root/result.txt"
grep -q 'Native smoke test: not run' "$root/result.txt"
[ "$(wc -l < "$project/tmp/cargo-calls")" -eq 1 ]
grep -F -q -- "--remap-path-prefix=$project=/workspace" "$project/tmp/cargo-flags"
if MOCK_LEAK=1 sh "$project/tools/hwp-convert-rust/build-native.sh" "$project/dist/leaked" > "$root/leak-refused.txt" 2>&1; then
    echo 'Expected a binary containing the project path to be rejected.' >&2; exit 1
fi
[ ! -e "$project/dist/leaked" ]
printf 'not a directory\n' > "$project/tmp/cargo-hwp-engine"
if sh "$project/tools/hwp-convert-rust/build-native.sh" "$project/dist/second" > "$root/refused.txt" 2>&1; then
    echo 'Expected a file in the Cargo cache location to be rejected.' >&2; exit 1
fi
[ "$(wc -l < "$project/tmp/cargo-calls")" -eq 2 ]
if sh "$project/tools/hwp-convert-rust/build-native.sh" "$root/outside/third" > "$root/outside-refused.txt" 2>&1; then
    echo 'Expected output outside the project to be rejected.' >&2; exit 1
fi
linked="$root/linked-project"
mkdir -p "$linked/tools/hwp-convert-rust" "$linked/dist" "$linked/tmp"
cp "$repo/tools/hwp-convert-rust/build-native.sh" "$linked/tools/hwp-convert-rust/build-native.sh"
if ln -s "$root/outside" "$linked/tmp/cargo-hwp-engine" 2>/dev/null && [ -L "$linked/tmp/cargo-hwp-engine" ]; then
    if sh "$linked/tools/hwp-convert-rust/build-native.sh" "$linked/dist/result" > "$root/link-refused.txt" 2>&1; then
        echo 'Expected a linked Cargo cache to be rejected.' >&2; exit 1
    fi
    [ ! -e "$linked/tmp/cargo-calls" ]
    echo 'Linked Cargo cache rejected.'
else
    if [ "$host_platform" = Darwin ]; then echo 'macOS symbolic-link test could not run.' >&2; exit 1; fi
    echo 'Symbolic-link creation unavailable; link check not executed.'
fi
echo "Mocked macOS filesystem checks passed: $root"
