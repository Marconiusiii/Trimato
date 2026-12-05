#!/bin/zsh
set -euo pipefail

if (( $# > 1 )) || [[ "${1:-}" != "" && "${1:-}" != "--package-only" ]]; then
    print -u2 "Usage: build-ffmpeg.sh [--package-only]"
    exit 1
fi

FFMPEG_VERSION="8.1.4"
SOURCE_SHA256="8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac"
SCRIPT_DIRECTORY="${0:A:h}"
PROJECT_DIRECTORY="${SCRIPT_DIRECTORY:h:h}"
SOURCE_ARCHIVE="${SCRIPT_DIRECTORY}/ffmpeg-${FFMPEG_VERSION}.tar.xz"
SOURCE_DIRECTORY="${SCRIPT_DIRECTORY}/ffmpeg-${FFMPEG_VERSION}"
BUILD_ROOT="${SCRIPT_DIRECTORY}/build-lgpl/${FFMPEG_VERSION}"
OUTPUT_DIRECTORY="${PROJECT_DIRECTORY}/Trimato/Resources/Tools"
SYMBOL_DIRECTORY="${SCRIPT_DIRECTORY}/Symbols"
DEPLOYMENT_TARGET="13.0"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"

if [[ ! -f "${SOURCE_ARCHIVE}" ]]; then
    curl --fail --location --connect-timeout 20 --max-time 300 "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz" -o "${SOURCE_ARCHIVE}"
fi

actual_sha256="$(shasum -a 256 "${SOURCE_ARCHIVE}" | awk '{print $1}')"
if [[ "${actual_sha256}" != "${SOURCE_SHA256}" ]]; then
    print -u2 "FFmpeg source checksum mismatch. Download the pinned release again."
    exit 1
fi

if [[ ! -d "${SOURCE_DIRECTORY}" ]]; then
    tar -xf "${SOURCE_ARCHIVE}" -C "${SCRIPT_DIRECTORY}"
fi

mkdir -p "${BUILD_ROOT}" "${OUTPUT_DIRECTORY}" "${SYMBOL_DIRECTORY}"

build_architecture() {
    local architecture="$1"
    local architecture_build="${BUILD_ROOT}/${architecture}"
    local architecture_install="${architecture_build}/install"
    local -a assembly_options=()
    local -a cross_options=()
    if [[ "$(uname -m)" != "${architecture}" ]]; then
        cross_options=(--enable-cross-compile)
    fi
    if [[ "${architecture}" == "x86_64" ]]; then
        local assembler="${NASM:-nasm}"
        if ! command -v "${assembler}" >/dev/null; then
            print -u2 "NASM is required to build the optimized Intel FFmpeg tools. Set NASM to its executable path."
            exit 1
        fi
        assembly_options=("--x86asmexe=${assembler}")
    fi
    mkdir -p "${architecture_build}" "${architecture_install}"

    pushd "${architecture_build}" >/dev/null
    "${SOURCE_DIRECTORY}/configure" \
        --prefix="/opt/trimato-ffmpeg/${architecture}" \
        --arch="${architecture}" \
        --cc="$(xcrun --find clang)" \
        --host-cc="$(xcrun --find clang)" \
        --host-cflags="-isysroot ${MACOS_SDK}" \
        --host-ldflags="-isysroot ${MACOS_SDK}" \
        --sysroot="${MACOS_SDK}" \
        --extra-cflags="-arch ${architecture} -isysroot ${MACOS_SDK} -mmacosx-version-min=${DEPLOYMENT_TARGET}" \
        --extra-ldflags="-arch ${architecture} -isysroot ${MACOS_SDK} -mmacosx-version-min=${DEPLOYMENT_TARGET}" \
        --target-os=darwin \
        "${cross_options[@]}" \
        --disable-autodetect \
        "${assembly_options[@]}" \
        --disable-shared \
        --enable-static \
        --enable-debug=1 \
        --disable-stripping \
        --disable-doc \
        --disable-ffplay \
        --disable-gpl \
        --disable-nonfree \
        --disable-network \
        --disable-protocols \
        --enable-protocol=file \
        --enable-protocol=pipe \
        --enable-protocol=fd \
        --disable-demuxer=hls \
        --disable-muxer=hls \
        --enable-audiotoolbox \
        --enable-videotoolbox
    make -j"${FFMPEG_BUILD_JOBS:-4}" ffmpeg ffprobe
    cp ffmpeg ffprobe "${architecture_install}/"
    print -r -- "${FFMPEG_VERSION}" > "${architecture_install}/version"
    popd >/dev/null
}

build_architectures=(arm64 x86_64)
if [[ -n "${FFMPEG_BUILD_ARCHITECTURES:-}" ]]; then
    build_architectures=(${=FFMPEG_BUILD_ARCHITECTURES})
fi
if [[ "${1:-}" != "--package-only" ]]; then
    for architecture in "${build_architectures[@]}"; do
        build_architecture "${architecture}"
    done
fi

# Stage the complete package before replacing the redistributable tools.
for architecture in arm64 x86_64; do
    [[ "$(cat "${BUILD_ROOT}/${architecture}/install/version")" == "${FFMPEG_VERSION}" ]] || exit 1
done
STAGING_DIRECTORY="$(mktemp -d "${BUILD_ROOT}/package.XXXXXX")"
mkdir -p "${STAGING_DIRECTORY}/Symbols"

lipo -create \
    "${BUILD_ROOT}/arm64/install/ffmpeg" \
    "${BUILD_ROOT}/x86_64/install/ffmpeg" \
    -output "${STAGING_DIRECTORY}/ffmpeg"
lipo -create \
    "${BUILD_ROOT}/arm64/install/ffprobe" \
    "${BUILD_ROOT}/x86_64/install/ffprobe" \
    -output "${STAGING_DIRECTORY}/ffprobe"
chmod 755 "${STAGING_DIRECTORY}/ffmpeg" "${STAGING_DIRECTORY}/ffprobe"

for tool_name in ffmpeg ffprobe; do
    tool_path="${STAGING_DIRECTORY}/${tool_name}"
    symbol_path="${STAGING_DIRECTORY}/Symbols/${tool_name}.dSYM"
    xcrun dsymutil "${tool_path}" -o "${symbol_path}"

    binary_uuids="$(xcrun dwarfdump --uuid "${tool_path}" | sed -E 's/^UUID: ([^ ]+) \(([^)]+)\).*/\2 \1/' | sort)"
    symbol_uuids="$(xcrun dwarfdump --uuid "${symbol_path}" | sed -E 's/^UUID: ([^ ]+) \(([^)]+)\).*/\2 \1/' | sort)"
    if [[ "${binary_uuids}" != "${symbol_uuids}" ]]; then
        print -u2 "The ${tool_name} dSYM UUIDs do not match the executable."
        print -u2 "Executable UUIDs:\n${binary_uuids}"
        print -u2 "dSYM UUIDs:\n${symbol_uuids}"
        exit 1
    fi
done

# Record the configuration from both actual builds rather than maintaining release flags by hand.
python3 - "${BUILD_ROOT}" "${DEPLOYMENT_TARGET}" "${FFMPEG_VERSION}" "${STAGING_DIRECTORY}" <<'PYCONFIG'
import json
from pathlib import Path
import re
import sys
root = Path(sys.argv[1])
lines = [f"FFmpeg version: {sys.argv[3]}", "Architectures: arm64 x86_64", f"Minimum macOS: {sys.argv[2]}", "License: LGPL version 2.1 or later", ""]
for architecture in ("arm64", "x86_64"):
    header = (root / architecture / "config.h").read_text()
    value = re.search(r'^#define FFMPEG_CONFIGURATION (".*")$', header, re.MULTILINE)
    if value is None:
        raise SystemExit(f"Missing {architecture} configuration")
    lines += [f"Complete {architecture} configuration:", json.loads(value[1]), ""]
(Path(sys.argv[4]) / "build-configuration.txt").write_text("\n".join(lines))
PYCONFIG

for tool_name in ffmpeg ffprobe; do
    "${STAGING_DIRECTORY}/${tool_name}" -version | head -n 1 | grep -F "${tool_name} version ${FFMPEG_VERSION} "
    architectures="$(lipo -archs "${STAGING_DIRECTORY}/${tool_name}" | tr ' ' '\n' | sort | paste -sd ' ' -)"
    [[ "${architectures}" == "arm64 x86_64" ]] || { print -u2 "Missing FFmpeg architecture."; exit 1; }
done
for tool_name in ffmpeg ffprobe; do
    cp "${STAGING_DIRECTORY}/${tool_name}" "${OUTPUT_DIRECTORY}/${tool_name}"
    ditto "${STAGING_DIRECTORY}/Symbols/${tool_name}.dSYM" "${SYMBOL_DIRECTORY}/${tool_name}.dSYM"
done
cp "${STAGING_DIRECTORY}/build-configuration.txt" "${SCRIPT_DIRECTORY}/build-configuration.txt"

"${OUTPUT_DIRECTORY}/ffmpeg" -hide_banner -version
"${OUTPUT_DIRECTORY}/ffprobe" -hide_banner -version
lipo -archs "${OUTPUT_DIRECTORY}/ffmpeg"
lipo -archs "${OUTPUT_DIRECTORY}/ffprobe"
xcrun dwarfdump --uuid "${SYMBOL_DIRECTORY}/ffmpeg.dSYM"
xcrun dwarfdump --uuid "${SYMBOL_DIRECTORY}/ffprobe.dSYM"
