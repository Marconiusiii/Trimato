# FFmpeg distribution notes

Trimato includes the `ffmpeg` and `ffprobe` command-line programs from FFmpeg 8.1.4. They support media inspection, conversion, effects, and exports alongside AVFoundation.

The bundled programs are universal macOS executables for arm64 and x86_64. Matching universal dSYM bundles are retained in `Symbols` and copied into every Xcode archive so FFmpeg and FFprobe crashes can be symbolicated. The build fails if an executable and its dSYM do not contain the same architecture UUIDs. The tools are compiled without `--enable-gpl` and without `--enable-nonfree`. No external GPL codec libraries are linked. H.264 output uses Apple's VideoToolbox framework and AAC output uses FFmpeg's native AAC encoder. If VideoToolbox reports that H.264 encoding is temporarily unavailable, Trimato retries with FFmpeg's LGPL MPEG-4 Part 2 encoder in the same MP4 container rather than failing the user's export.

Trimato's FFmpeg build is restricted to local media. FFmpeg networking, HLS input and output, and all general-purpose protocols are disabled. Only the `file`, `pipe`, and `fd` protocols are enabled for local files, progress reporting, and local file descriptors. The bundled tools cannot open HTTP, FTP, RTMP, RTP, SRTP, TCP, UDP, encrypted HLS, or FFmpeg `crypto` protocol sources.

FFmpeg is licensed under the GNU Lesser General Public License version 2.1 or later. The license text is included in `COPYING.LGPLv2.1`. Corresponding source is available from https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz and can be rebuilt with `build-ffmpeg.sh` in this directory.

The exact configure flags reported by the bundled binary are recorded in `build-configuration.txt` after each release build. Patent licensing requirements for H.264 and AAC are separate from FFmpeg's copyright license and must be evaluated before distribution.

The source archive, extracted source, and intermediate build directories are intentionally excluded from version control. Only the redistributable tools, matching dSYMs, license, build script, and recorded configuration belong in the app repository.

## Optimized builds

Install NASM or set `NASM` to its executable path before running `build-ffmpeg.sh`. The Intel slice uses FFmpeg's assembly routines and runtime CPU detection; the Apple silicon slice uses its native ARM optimizations. The script cross-compiles the other architecture without running its executables. Rosetta is not required for building. Execution tests on Intel still require an Intel Mac or an available Intel execution environment.

For an incremental rebuild, `FFMPEG_BUILD_ARCHITECTURES=x86_64` rebuilds only the Intel slice before combining both existing slices. A fresh build should use the default, which builds both architectures.

## Release preparation

Run `./Trimato/prepare-release.sh` from the repository root before a release build or Xcode archive. The local installer runs this check automatically. Ordinary Xcode builds and archives do not run an online check; repeat this preparation step when preparing another release.

The check executes only `ffmpeg -version` and `ffprobe -version`, checks the build pin, app version constant and configuration record, and reads the official HTTPS release listing. It reports the newest maintenance release in the pinned series and the newest stable release overall. It never downloads or installs replacement tools. Exit status 0 means the pinned series is current; 2 means a maintenance update is available; 1 means the check failed or local versions disagree. A newer series is reported for a deliberate compatibility review. A failed network check is never treated as confirmation that the tools are current.

For an offline diagnostic, `python3 Trimato/ThirdParty/FFmpeg/check-updates.py --releases-html /path/to/saved-listing.html` reads a saved listing and labels its freshness unverified. Use the live check for release preparation.

The source archive SHA-256 is pinned in `build-ffmpeg.sh`. Downloaded archives must match that checksum before extraction. Build intermediates are separated by version. The script stages both architectures and their debugging symbols and checks their UUIDs before copying the package into the app's resources. `FFMPEG_BUILD_JOBS` controls build concurrency and defaults to 4. NASM is a build-time prerequisite, not an app dependency. To repeat packaging after both slices have compiled, use `build-ffmpeg.sh --package-only`; both version-specific build stamps must match the pin.

When upgrading, update the build pin and source checksum, `FFmpegRunner.bundledVersion`, distribution notes, and version-specific tests. Rebuild both tools and both architectures. About uses the shared app version constant. Effect-render cache keys include this version so an engine upgrade does not reuse previous processed output; old entries remain subject to normal cache eviction.

Command-line verification, without launching Trimato or playing media:

```sh
python3 -B -m unittest discover -s Trimato/ThirdParty/FFmpeg -p 'test_*.py' -v
python3 BackgroundChecks/check_ffmpeg_release.py
```

The media check exercises representative audio/video filters, software encoding, FFprobe JSON, decoding, durations, protocols, and quiet-noise reduction. It does not establish speech quality, hardware encoder behavior, physical Intel execution, GUI accessibility, or distribution readiness.

## FFmpeg 9.1 compatibility review, December 5, 2026

Version 9.1 was reviewed at source level only and is not bundled. The current pin is 8.1.4.

Trimato invokes the command-line tools and reads FFprobe JSON; it does not link directly against the FFmpeg C libraries. Library ABI changes therefore do not directly require Swift API migration, but command-line behavior, probing output, timing, and decoded/encoded media still need regression checks.

Comparison of the official 8.1.4 and 9.1 source archives found identical implementations in `af_afftdn.c`, `af_loudnorm.c`, `af_afir.c`, `af_deesser.c`, `af_alimiter.c`, `vf_nlmeans.c`, `vf_xfade.c`, and `af_afade.c` (which also contains acrossfade). This is bounded evidence about those files, not proof that all filter behavior is unchanged. Shared libraries and format negotiation can still affect results. In particular, an upgrade does not supply a different background-noise algorithm in `afftdn`.

The [9.1 changelog](https://raw.githubusercontent.com/FFmpeg/FFmpeg/n9.1/Changelog) reports substantial AAC encoder changes, and the [API changes](https://raw.githubusercontent.com/FFmpeg/FFmpeg/n9.1/doc/APIchanges) identify AAC-related decoder pre-roll changes. Before adoption, compare AAC quality, leading/trailing samples, duration, and synchronization. Also check FFprobe JSON decoding, H.264/HEVC VideoToolbox paths, ProRes and alpha, HDR metadata, spatial/channel handling, transitions, seeking, and export cancellation. The 9.0/9.1 changelog also removes CELT support and the `asf_o` demuxer; assess affected legacy imports before adoption.

The 9.1 configure source still recognizes the AudioToolbox, VideoToolbox, GPL, and nonfree feature switches. Preserve the current local-only protocol restrictions and disabled external-library autodetection when building a candidate. No additional model, library, or external project was selected by this review. No 9.1 binary was built or executed.
