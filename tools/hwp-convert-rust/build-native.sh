#!/bin/sh
# Build locally on macOS. Development outputs remain inside the project.
set -eu

if [ "$#" -ne 1 ]; then
    printf '%s\n' 'Usage: sh tools/hwp-convert-rust/build-native.sh <new-output-directory>' >&2
    exit 2
fi

script_dir=$(CDPATH= cd -P "$(dirname "$0")" && pwd -P)
repo=$(CDPATH= cd -P "$script_dir/../.." && pwd -P)
case "$1" in /*) requested=$1 ;; *) requested=$PWD/$1 ;; esac
parent=$(CDPATH= cd -P "$(dirname "$requested")" && pwd -P)
name=$(basename "$requested")
case "$name" in ''|.|..) printf '%s\n' 'Invalid output directory.' >&2; exit 2 ;; esac
case "$parent/" in "$repo/"*) ;; *) printf '%s\n' 'Output must remain inside the project.' >&2; exit 2 ;; esac
output=$parent/$name
if [ -e "$output" ] || [ -L "$output" ]; then
    printf '%s\n' 'Output directory already exists.' >&2
    exit 2
fi

if [ "$(uname -s)" != Darwin ]; then
    printf '%s\n' 'This script builds natively on macOS only.' >&2
    exit 2
fi
case "$(uname -m)" in
    arm64) platform=macos-arm64 ;;
    x86_64) platform=macos-x64 ;;
    *) printf '%s\n' 'Unsupported macOS processor.' >&2; exit 2 ;;
esac
command -v cargo >/dev/null 2>&1 || { printf '%s\n' 'Rust cargo is required.' >&2; exit 2; }
command -v shasum >/dev/null 2>&1 || { printf '%s\n' 'shasum is required.' >&2; exit 2; }

project_tmp=$repo/tmp
[ ! -L "$project_tmp" ] || { printf '%s\n' 'Project tmp cannot be a symbolic link.' >&2; exit 2; }
if [ ! -e "$project_tmp" ]; then mkdir -m 700 "$project_tmp"; fi
[ -d "$project_tmp" ] || { printf '%s\n' 'Project tmp is not a directory.' >&2; exit 2; }
tmp_physical=$(CDPATH= cd -P "$project_tmp" && pwd -P)
case "$tmp_physical/" in "$repo/"*) ;; *) printf '%s\n' 'Project tmp resolves outside the project.' >&2; exit 2 ;; esac
for cache in "$project_tmp/cargo-hwp-engine" "$project_tmp/cargo-hwp-build"; do
    [ ! -L "$cache" ] || { printf '%s\n' 'Cargo cache cannot be a symbolic link.' >&2; exit 2; }
    [ ! -e "$cache" ] || [ -d "$cache" ] || { printf '%s\n' 'Cargo cache is not a directory.' >&2; exit 2; }
done
export CARGO_HOME="$project_tmp/cargo-hwp-engine"
export CARGO_TARGET_DIR="$project_tmp/cargo-hwp-build"
export TMPDIR="$project_tmp" TEMP="$project_tmp" TMP="$project_tmp"
if [ -n "${RUSTFLAGS:-}" ] && [ -z "${CARGO_ENCODED_RUSTFLAGS:-}" ]; then
    printf '%s\n' 'Use CARGO_ENCODED_RUSTFLAGS instead of RUSTFLAGS for a privacy-safe build.' >&2; exit 2
fi
sep=$(printf '\037')
encoded=${CARGO_ENCODED_RUSTFLAGS:-}
if [ -n "${HOME:-}" ] && [ ${#HOME} -gt 3 ]; then
    encoded="${encoded:+$encoded$sep}--remap-path-prefix=$HOME=/build-user"
fi
encoded="${encoded:+$encoded$sep}--remap-path-prefix=$repo=/workspace"
export CARGO_ENCODED_RUSTFLAGS="$encoded"
cargo build --release --locked --manifest-path "$script_dir/Cargo.toml" --bin contentrium-hwp-convert
built=$CARGO_TARGET_DIR/release/contentrium-hwp-convert
[ -f "$built" ] || { printf '%s\n' 'Build output missing.' >&2; exit 1; }
if LC_ALL=C grep -a -F -q -- "$repo" "$built" || { [ -n "${HOME:-}" ] && [ ${#HOME} -gt 3 ] && LC_ALL=C grep -a -F -q -- "$HOME" "$built"; }; then
    printf '%s\n' 'Build contains a private local path; output was not published.' >&2; exit 1
fi
mkdir -m 700 "$output"
cp "$built" "$output/contentrium-hwp-convert"
chmod u+x "$output/contentrium-hwp-convert"
hash=$(shasum -a 256 "$output/contentrium-hwp-convert")
printf 'Platform: %s\nFile: %s\nSHA-256: %s\nNative smoke test: not run\n' "$platform" "$output/contentrium-hwp-convert" "${hash%% *}"
