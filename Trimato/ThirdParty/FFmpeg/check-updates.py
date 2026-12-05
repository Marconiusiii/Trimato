#!/usr/bin/env python3
"""Report official FFmpeg releases without downloading or replacing tools."""
import argparse
from datetime import datetime, timezone
from html.parser import HTMLParser
from pathlib import Path
import re
import subprocess
import sys

RELEASES_URL = "https://ffmpeg.org/releases/"
ROOT = Path(__file__).resolve().parent


def version_key(version):
    parts = tuple(int(part) for part in version.split("."))
    return parts + (0,) * (3 - len(parts))


class ReleaseLinks(HTMLParser):
    def __init__(self):
        super().__init__()
        self.versions = set()

    def handle_starttag(self, tag, attrs):
        if tag != "a":
            return
        href = dict(attrs).get("href", "")
        match = re.fullmatch(r"(?:https://ffmpeg\.org/releases/)?ffmpeg-(\d+\.\d+(?:\.\d+)?)\.tar\.xz", href)
        if match:
            self.versions.add(match[1])


def latest_releases(html, pinned):
    parser = ReleaseLinks()
    parser.feed(html)
    branch = version_key(pinned)[:2]
    maintenance = [v for v in parser.versions if version_key(v)[:2] == branch]
    if not maintenance:
        raise ValueError("The official release listing contains no releases for the pinned series. Check it manually.")
    return max(maintenance, key=version_key), max(parser.versions, key=version_key)


def tool_version(tool, output):
    match = re.match(rf"{re.escape(tool)} version (\d+\.\d+(?:\.\d+)?)(?:\s|$)", output)
    if not match:
        raise ValueError(f"Could not identify the bundled {tool} release.")
    return match[1]


def pinned_version():
    match = re.search(r'^FFMPEG_VERSION="(\d+\.\d+(?:\.\d+)?)"$',
                      (ROOT / "build-ffmpeg.sh").read_text(), re.MULTILINE)
    if not match:
        raise ValueError("Could not read the FFmpeg build pin.")
    return match[1]


def check_bundled(pinned):
    tools = ROOT.parents[1] / "Trimato" / "Resources" / "Tools"
    for tool in ("ffmpeg", "ffprobe"):
        result = subprocess.run([str(tools / tool), "-version"], check=True,
                                capture_output=True, text=True, timeout=15)
        actual = tool_version(tool, result.stdout)
        print(f"Bundled {tool}: {actual}")
        if actual != pinned:
            raise ValueError(f"Bundled {tool} {actual} does not match build pin {pinned}. Rebuild both tools.")
    swift = (ROOT.parents[1] / "Trimato" / "FFmpegRunner.swift").read_text()
    match = re.search(r'static let bundledVersion = "([^"\n]+)"', swift)
    if not match or match[1] != pinned:
        raise ValueError("The app's FFmpeg version does not match the build pin.")
    configuration = (ROOT / "build-configuration.txt").read_text().splitlines()[0]
    if configuration != f"FFmpeg version: {pinned}":
        raise ValueError("The recorded FFmpeg configuration does not match the build pin.")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--releases-html", type=Path, help="Read a saved listing for an offline diagnostic; not a live release check.")
    args = parser.parse_args(argv)
    try:
        pinned = pinned_version()
        print(f"Pinned FFmpeg: {pinned}")
        check_bundled(pinned)
        if args.releases_html:
            print("Source: offline snapshot (freshness not verified)")
            html = args.releases_html.read_text()
        else:
            response = subprocess.run(["/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
                "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "10", "--max-time", "30", RELEASES_URL],
                check=True, capture_output=True, text=True, timeout=35)
            html = response.stdout
            print(f"Source: {RELEASES_URL}")
            print(f"Checked at: {datetime.now(timezone.utc).isoformat(timespec='seconds')}")
        maintenance, stable = latest_releases(html, pinned)
        print(f"Latest in {'.'.join(pinned.split('.')[:2])} series: {maintenance}")
        print(f"Latest stable release: {stable}")
        if version_key(pinned) < version_key(maintenance):
            print("Maintenance update available. Review and rebuild before release preparation continues.")
            return 2
        if version_key(pinned) > version_key(maintenance):
            raise ValueError("The pinned version is newer than the listing. Verify the source and release listing manually.")
        print("The pinned series is up to date.")
        if version_key(stable) > version_key(pinned):
            print("A newer release series is available. Review compatibility before changing the pin.")
        print("No tools were downloaded or replaced.")
        return 0
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"FFmpeg update check failed: {error}. Update status is unverified.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
