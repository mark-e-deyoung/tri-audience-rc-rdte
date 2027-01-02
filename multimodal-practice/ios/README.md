# Inert iOS Simulator accessibility fixture

This is a minimal, independent, public-safe app and UI-test candidate; it has no participant details, accounts, credentials, network actions, microphone use, remote control, or external app interactions.

The test target exercises only the fixture's own touch controls and a fabricated transcript pathway for the same in-memory state. It asserts equivalent goal state, named controls, pause/resume and stopped-state hold. The screen uses native buttons, readable text and a no-color-only status summary. Touch target sizes and real accessibility experience require independent native review. Sample transcript is not a speech/ASR result or consent.

## Qualification

Run on a standard GitHub-hosted macOS runner with Xcode and an installed iOS simulator runtime >=16. No nested VM, signing account, microphone requirement or paid runner. Prefer an ephemeral, newly created simulator and inspect the recorded venue.txt, xcodebuild.log and .xcresult.

    bash multimodal-practice/ios/run_simulator.sh

The runner script creates and deletes only its uniquely named local fixture simulator. Readiness mismatch exits 77/HOLD; test failures remain failures and retain local result evidence. Set a job timeout in the parent CI job. The build/test source must be independently reviewed before public projection. Do not copy private source or data into a public repository.

Local static-only checks:

    python3 multimodal-practice/ios/validate_static.py
    bash -n at03_ios/run_simulator.sh

On Linux the native run intentionally returns 77. iOS/Xcode compilation and simulator execution are not proved by the static checks. The test target's three cases are candidate native acceptance, not claimed executed on this host. Local OS virtual audio endpoints, acoustic TTS/STT, built-in iOS accessibility settings and real phones are separate qualifications. No native audio or product qualification is inferred.
