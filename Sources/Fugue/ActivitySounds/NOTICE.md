These seven activity sound samples were recorded from the user-installed third-party reference application
0.1.0 (1696) for the requested local alignment. ScreenCaptureKit included only the
owned reference application's audio. The original sound design remains the property
of its respective owners. No synthesis implementation was recovered or copied.

provenance.json records captured/exported hashes and active sample boundaries.
Reproduce an export with scripts/generate-activity-sounds.py using an authorized
per-application audio capture.
The exporter trims silence and converts Float32 to PCM16 at 48 kHz stereo without
gain normalization. The samples are bundled.
