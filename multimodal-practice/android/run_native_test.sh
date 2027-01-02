#!/usr/bin/env bash
# First-party inert fixture only; run in a disposable, isolated emulator job.
set -euo pipefail
cd "$(dirname "$0")"
if [[ "${AT02_ISOLATED_EMULATOR:-}" != "1" || ! "${ANDROID_SERIAL:-}" =~ ^emulator-[0-9]+$ ]]; then
    echo "HOLD: requires reviewed disposable emulator-only job and explicit emulator serial" >&2
    exit 78
fi
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$sdk" || ! -d "$sdk/platforms/android-35" ]]; then
    echo "HOLD: Android SDK platform 35 unavailable" >&2
    exit 78
fi
if ! command -v gradle >/dev/null 2>&1; then
    echo "HOLD: Gradle 8.9 unavailable" >&2
    exit 78
fi
if ! gradle --version | grep -Eq '^Gradle 8\.9([[:space:]]|$)'; then
    echo "HOLD: exact reviewed Gradle 8.9 prerequisite unavailable" >&2
    exit 78
fi
# Android Gradle Plugin selects the explicitly scoped ANDROID_SERIAL.
# No raw device/control client, no external app interaction.
gradle --no-daemon :app:connectedDebugAndroidTest
