# Synthetic audio rehearsal — file, virtual stream and offline recognition

A small Linux-only RDTE harness. It generates four fixed, generic phrases with FFmpeg's built-in Flite voice. The phrases are test labels; transcripts never cause actions. No real microphone, external destination, user/device details, network, OS audio session or account is used.

## Run

Python 3, FFmpeg with `flite` and `asr` filters, PulseAudio + `pactl`, `paplay`, `parec` and an installed English PocketSphinx model are the candidate requirements. On an eligible disposable Ubuntu runner, the ordinary distro packages to **verify availability** before execution are `ffmpeg pulseaudio pulseaudio-utils pocketsphinx-en-us`. Use the runner's trusted distribution package sources; this harness does not install software or access the network. The model path layout is `/usr/share/pocketsphinx/model/en-us/{en-us,cmudict-en-us.dict,en-us.lm.bin}`. Missing prerequisites are HOLD, not a hosted substrate pass.

```sh
python3 rehearse.py --receipt receipt.json --require-full
```

The command writes JSON even when a stage is HOLD, exits 1 in strict mode for an incomplete path, and removes all temporary speech and stream captures. Runs are bounded. The independent stream lane starts an isolated PulseAudio server under a temporary home/socket with *only* a null sink and local Unix protocol; `paplay` and `parec` target exactly that sink/monitor. No system daemon, microphone, hardware audio, port, or default sound routing is changed. An denied Unix socket stops this lane. No arbitrary pulse server or phrase is accepted from a user. The direct file and stream ASR lanes are separate; both must return the expected fixed labels (otherwise abstain). The captured energy-envelope correlation is a stream-content sanity check, not exact acoustic integrity. Do not equate transcript match with proof of native touch, device audio routing, usability, or real assistant command execution.

## Standard hosted Linux runner

Use a normal Ubuntu VM runner with approved distro dependencies, a job timeout, no secrets and minimal repository permissions. Run the above command, record its exit and preserve the JSON receipt even if it is nonzero. A strict failure should remain visible. A runner lacking software, offline model, or a Unix-socket audio transport is held; do not silently substitute hosted inference or direct file recognition. Do not publish private project source or participant data with this generic fixture.

## Claim bounds

No device/app automation. This only tests synthetic waveform generation, private virtual audio stream and local speech recognition where independently observed. A HOLD receipt is valuable feasibility evidence but not qualification. Real accessibility, latency, interruption handling, participant experience and remote-device interaction are separate experiments. No production capability claim is inferred from this fixture.
