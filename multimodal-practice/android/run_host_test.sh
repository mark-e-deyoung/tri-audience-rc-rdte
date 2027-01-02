#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sources=(app/src/main/java/org/example/accessiblepractice/PracticeState.java host-test/PracticeStateTest.java)
if command -v javac >/dev/null 2>&1; then
    javac -encoding UTF-8 -d "$work" "${sources[@]}"
else
    java --module jdk.compiler/com.sun.tools.javac.Main -encoding UTF-8 -d "$work" "${sources[@]}"
fi
java -cp "$work" org.example.accessiblepractice.PracticeStateTest
