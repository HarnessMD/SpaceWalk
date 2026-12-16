# Audio Fixtures (Phase 4)

All tests in SpaceWalk run without live microphone access.

- **Committed fixtures (`MIT`):**
  - `silence-1s.wav` — 1.0 s, 16 kHz mono 16-bit PCM silence.
  - `speech-burst-cadence.wav` — 3.0 s, 16 kHz mono 16-bit PCM synthetic two-burst cadence for testing `RecordedAudioSource`, RMS levels, and VAD frame streaming.
- **Spoken English fixtures (generated locally, not committed):**
  - Run `scripts/generate-audio-fixtures.sh <output-dir>` on macOS to synthesize the spoken command and background-chatter WAV files from `manifest.json` using `/usr/bin/say` + `/usr/bin/afconvert`.
  - Unit tests (`PushToTalkFixtureTests`) also generate ephemeral spoken WAV files in a temporary directory on macOS and remove them when the test finishes, so no Apple voice audio is redistributed in git.
- **Real human recordings:**
  - Any 16 kHz (or standard) WAV/CAF/M4A file can be passed directly to `RecordedAudioSource` and `PushToTalkSession.transcribeRecordedFile(url:sink:)`.
