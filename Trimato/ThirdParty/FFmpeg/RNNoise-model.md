# Bundled RNNoise speech model

Vocal Isolation uses FFmpeg's existing `arnndn` filter and one locally bundled
model. No additional executable, inference library, service, or runtime download
is used. The bundled FFmpeg's networking remains disabled.

## Provenance and license

- Resource: `Trimato/Resources/Models/rnnoise-std.rnnn`
- Original model: Xiph RNNoise v0.1, `src/rnn_data.c`.
- Original source: https://github.com/xiph/rnnoise/blob/v0.1/src/rnn_data.c
- License: BSD 3-Clause, https://github.com/xiph/rnnoise/blob/v0.1/COPYING
- Compatible text model: https://github.com/richardpl/arnndn-models/blob/0fda24c46d78f0207d820bb970fbe85c1971b39c/std.rnnn
- Size: 302,903 bytes.
- SHA-256: `6b8943dc4a9b6b24425873992a44f29c0577503276456af46a8854774faeb294`.

All 15 arrays (87,503 weights and biases) were compared with the original v0.1
source and matched. The original copyright, conditions, and disclaimer are
included in `RNNoise-LICENSE.txt`, bundled with the app and displayed in About's
Third-Party Licenses window. The model mirror is archived; use the pinned bytes,
not a moving branch or a runtime fetch.

## Processing contract

Validate the bundled model hash before creating its processing graph. Include the
model hash and graph revision in rendered-media cache identities. Model changes
require explicit review, updated provenance and notices, and quality regression
checks.

The model runs at 48 kHz. Restore the source rate after processing, flush the
final block, and compensate for its 480-sample signal delay. A dry reference
branch sets the exact output duration. Process channels independently through
FFmpeg and preserve their layout. Mix processed and original samples linearly;
zero percent bypasses the model and resampling.

The evaluation used generated speech and controlled noise. It supports technical
compatibility, not a guarantee of intelligibility for all voices or separation
of overlapping speakers. Real-recording listening checks remain part of release
validation.

## Headless verification

After building Debug products, run:

```sh
zsh BackgroundChecks/check-vocal-isolation.sh /path/to/Build/Products/Debug
```

The check runs the production model and renderer without initializing an
application, creating windows, or playing audio.
