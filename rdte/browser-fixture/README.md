# Public synthetic browser and native-toolchain smoke
Workload-only canary in an ordinary public hosted runner. No account, private repository,
credential, private evaluation, product code, remote target, or network-facing service.
The Rust test verifies the compiler substrate, not any product. The browser test
checks accessible semantic labels, keyboard reachability, Stop, reset and two matching
synthetic browser outcomes. A semantic snapshot is not a screen reader or switch/voice/gaze
qualification. Dependencies download from the public package/browser distribution;
the page itself has no external content and denies page network requests. Logs only,
no retained artifacts or cache. Run logs give actual tool versions and source commit.
