# Synthetic Android accessibility practice fixture

An inert first-party fixture with no Android permissions, network, microphone,
external app, device control, account, credentials, or enrollment. It compares
explicit touch actions with fabricated transcript intents against a shared
in-memory state reducer. It never requests microphone input or performs speech
recognition. No actual task publishing, accounts or real user data are allowed.

## Controls exercised

- Open, read/describe, enlarge status, next/previous, and draft sample (inert)
- Fixed non-scrolling Stop/Pause row; Resume in the practice controls
- Large labeled buttons (64 dp minimum, 22 sp text), black/white contrast,
  status live region and status enlargement as a distinct fixture state
- Known fabricated transcript and touch produce equivalent semantic state;
  unknown phrases request clarification; paused and stopped states do not apply
  ordinary actions; stopped state survives UI recreation and Resume cannot clear it.
- Android-side touch tests are Espresso tests of this package alone, not
  platform-level remote control or cross-app interaction.

## Host regression (no Android SDK)

From this directory, on a machine with a Java 17+ JDK/compiler:

    ./run_host_test.sh

The script compiles into a fresh temporary directory and runs 17 assertions in
plain Java; it has no Android app, audio or external effects. It can also use
the JDK compiler module where the separate javac launcher isn't installed.

## Android instrumented regression (not a physical phone)

A standard isolated Linux GitHub-hosted CI job can provision JDK 17, Gradle
8.9, Android SDK Platform 35, a reviewed emulator image (e.g. API 28 and API 35
in separate disposable jobs), and its matching emulator runtime. API 23 is a
declared build minimum, **not** an observed support claim for older devices.

First perform capability census; if KVM or a supported acceleration path is
unavailable, record runtime HOLD rather than weakening a gate or spending on
a larger runner. Review and pin any third-party CI action by commit. Network
is needed for fetching official build/SDK dependencies only; test app itself
has no network permission. Use a single disposable emulator with no user
accounts, personal profile, connected physical device or external apps;
ensure the runner provisioner exports its emulator serial explicitly. The
test runner script fails closed without an explicit isolated-emulator
designation and serial.

Execute only in an already-proven disposable emulator job (not on a developer
machine or attached person's handset):

    ./run_host_test.sh
    ./run_native_test.sh

The second script expects the job's emplacement declaration and emulator
serial (AT02_ISOLATED_EMULATOR=1, ANDROID_SERIAL=the exact emulator serial).
Set the declaration only after runner isolation and single-target readiness
have been independently established. It uses Gradle's first-party
connectedDebugAndroidTest task for the fixture app; it does not provision the
runner or itself establish device isolation. Use emulator cleanup per runner
lifecycle and preserve the generated instrumentation test results (not screenshots,
recordings, personal artifacts or account data). Avoid publishing private project
source.

Pinned build candidate: AGP 8.7.3, Gradle 8.9, JDK 17, compile SDK 35, target 34
(test-only non-distribution fixture), min 23. AndroidX test runner 1.6.2,
JUnit extension 1.2.1, Espresso 3.6.1. Verify/retain installed tool versions.
References:
- https://developer.android.com/build/releases/agp-8-7-0-release-notes
- https://developer.android.com/jetpack/androidx/releases/test
- https://developer.android.com/training/testing/espresso
- https://docs.github.com/en/actions/concepts/runners/github-hosted-runners

## Qualification boundary

Native tests: four candidate methods cover semantic touch/transcript equality,
pause/stop, lifecycle recreation and minimum touch target/label checks.
A native PASS requires actual emulator boot + installed fixture test results.
Physical-device usability, audio input/output, real speech recognition,
accessibility service output, TalkBack and large-scale text fit are all
separate test surfaces. Fixed safety row placement/contrast/correct labels
are implemented, but not visually checked without the native runner.
No enrollment automation, account inspection, arbitrary UI control or native
release is implied. Participant device/content must remain outside CI.

## Local observation

OpenJDK 21 runtime and compiler module present; separate javac launcher,
Android SDK, Gradle, emulator and /dev/kvm absent. Pure Java semantic-state
regression 17/17 assertions PASS. Two manifest/resource XMLs parse, main
manifest declares no permissions. Shell syntax checks PASS. Native
instrumentation remains HOLD, unexecuted.

Voice transcript and touch use equivalent fixture state; independent state assertions do not prove acoustic or native transport.
