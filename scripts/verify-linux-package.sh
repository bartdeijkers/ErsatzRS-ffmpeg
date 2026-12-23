#!/usr/bin/env bash
# Release gate for an unpacked Linux package directory, run through host Docker.
#
# Usage: verify-linux-package.sh PACKAGE_DIR DOCKER_PLATFORM FFMPEG_VERSION
#   e.g. verify-linux-package.sh /tmp/ersatzrs-ffmpeg-2.1.1-linux-arm64 linux/arm64 9.1
#
# Every check runs on a clean Debian Bookworm image (the ErsatzRS runtime
# baseline) for the requested platform. Non-native platforms run under the
# host's QEMU binfmt emulation: this proves software execution, not native
# hardware acceleration. The checks mirror the linux-x64 job in release.yml.
set -euo pipefail

if [[ $# -ne 3 ]]; then
    echo "usage: $0 PACKAGE_DIR DOCKER_PLATFORM FFMPEG_VERSION" >&2
    exit 2
fi
pkg="$(cd "$1" && pwd)"
platform="$2"
ffmpeg_version="$3"
scripts="$(cd "$(dirname "$0")" && pwd)"

test -x "$pkg/ffmpeg" && test -x "$pkg/ffprobe"

run() {
    docker run --rm --platform "$platform" -v "$pkg:/pkg:ro" debian:bookworm-slim "$@"
}

# The requested upstream version, so a successful build cannot publish the
# wrong FFmpeg line.
for tool in ffmpeg ffprobe; do
    version_output="$(run "/pkg/$tool" -version)"
    printf '%s\n' "$version_output"
    first_line="${version_output%%$'\n'*}"
    [[ "$first_line" == "$tool version n${ffmpeg_version}"* ]]
done

# The ErsatzRS graphics runtime contract: drawvg, drawtext and text shaping.
filters="$(run /pkg/ffmpeg -hide_banner -filters)"
grep -Eq '(^|[[:space:]])drawvg[[:space:]]' <<< "$filters"
grep -Eq '(^|[[:space:]])drawtext[[:space:]]' <<< "$filters"
buildconf="$(run /pkg/ffmpeg -hide_banner -buildconf)"
for flag in --enable-librsvg --enable-cairo --enable-fontconfig --enable-libfreetype \
    --enable-libharfbuzz --enable-libfribidi --enable-libzvbi; do
    grep -Fq -- "$flag" <<< "$buildconf"
done

proof="$(mktemp -d)"
trap 'rm -rf "$proof"' EXIT
printf '%s' 'ErsatzRS' > "$proof/text.txt"
docker run --rm --platform "$platform" -v "$pkg:/pkg:ro" -v "$proof:/proof:ro" \
    debian:bookworm-slim sh -ec "apt-get update -qq && \
      apt-get install -yqq --no-install-recommends fonts-dejavu-core >/dev/null && \
      /pkg/ffmpeg -hide_banner -loglevel error \
      -f lavfi -i color=c=black:s=64x64:d=0.1 \
      -vf 'drawtext=fontfile=/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf:textfile=/proof/text.txt:reload=1:fontsize=16:x=4:y=4,format=yuv420p' \
      -frames:v 1 -f null -"

# Decoded SVG output (alpha, scaling and text).
docker run --rm --platform "$platform" -v "$pkg:/pkg:ro" -v "$scripts:/scripts:ro" \
    python:3.12-slim-bookworm sh -ec "apt-get update -qq && \
      apt-get install -yqq --no-install-recommends fonts-dejavu-core fontconfig >/dev/null && \
      python3 /scripts/verify-svg.py /pkg/ffmpeg"

# Patch 0037: live HLS playlists must start at their first packet. Emulated
# runs are slower, so each case gets a longer timeout.
docker run --rm --platform "$platform" -e TIMEOUT=180 -v "$pkg:/pkg:ro" \
    -v "$scripts/upstream-regressions/tests:/tests:ro" \
    debian:bookworm-slim bash /tests/hls-live-start-time.sh /pkg/ffmpeg

echo "package gate passed: $pkg ($platform)"
