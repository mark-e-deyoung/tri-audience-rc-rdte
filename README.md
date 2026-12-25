# Tri-Audience Remote Control — RDTE Harness

Research, development, test & evaluation (RDTE) harness for **tri-audience
remote control of Windows**: one control surface that must serve three
audiences at once —

1. **Humans** (including assistive-technology users),
2. **Deterministic automation** (scripts, CI), and
3. **Reasoning agents** (semantic, element-addressed control — never
   screenshot-driving).

The composition under test:

| Leg | Technology | Audience it serves |
|---|---|---|
| Deterministic / CLI | Windows OpenSSH Server, key-only auth | automation, agents |
| Human presence | RustDesk (self-host server design; client tested here) | humans |
| Semantic | UI Automation (UIA) tree census + keyboard-only operation | agents, AT, automation |

## What the workflow does

Runs on **free public GitHub Actions runners** (`windows-latest` /
`windows-2025`). Two independent jobs, one report job:

- **host-channels** — on the runner itself:
  - Enables Windows OpenSSH Server, creates a throwaway local test user with
    key-only authentication (keypair generated in-job, destroyed with the
    runner), and proves loopback SSH command execution with structured
    readback, including a file write/read roundtrip and a check that password
    authentication is refused.
  - Installs the **RustDesk client 1.5.4** (official GitHub release, SHA256
    verified in-script), launches it, and censuses its window's UIA tree.
  - Installs the real **Omnissa Horizon Client 8.20.1** (official Omnissa
    CDN, SHA256 verified in-script), launches it, and censuses the UIA tree
    of its initial server-connect window. No Horizon server exists in this
    environment; the census is of the client chrome only, by design.
  - Compiles and runs a clearly-labelled **simulated desktop** app (a
    WinForms window titled as simulated, containing nested named controls)
    and censuses it the same way, to test whether session-like nested
    content is UIA-visible through a client-like window. Simulation
    evidence is labelled simulation everywhere it appears.
  - Runs a **keyboard-only pass** (synthetic tier): drives the simulated
    app and Notepad by keyboard alone, verifying every step by structured
    readback (UIA values, file contents), never by pixels.

- **nested-vm** — builds a **real Windows desktop inside the runner** using
  nested virtualization (Hyper-V on the Windows runner), following a
  pattern previously proven in this project's public CI history:
  - Downloads a Windows 11 Enterprise evaluation ISO through Microsoft's
    own link-generation route (Fido, pinned, SHA256-verified script;
    download host and computed ISO hash recorded as provenance).
  - Creates a Hyper-V generation-2 VM, installs Windows unattended
    (answer file generated in-job; the guest admin password is generated
    in-job and never stored in this repository), and attaches a payload
    VHD carrying the harness and both installers.
  - At first logon, inside the guest's interactive desktop session, runs
    the same census + keyboard harness against Notepad, the simulated
    desktop, the RustDesk window, and the Horizon Client connect window,
    writing structured results back to the payload VHD, then shuts down.
  - The host mounts the payload VHD and collects the guest's results.

- **report** — merges both jobs' results into one job summary.

## Evidence discipline

Every step writes a structured JSON result (`PASS` / `FAIL` / `NOT_RUN`)
with a one-line evidence string and supporting data. A green workflow
check mark is **not** a pass: the summary renders the per-step JSON, and a
step whose artifact is empty or missing is reported as such. Claims are
tiered to the evidence that exists — runner results are not desktop
results, and simulation results are not product results.

## Layout

- `.github/workflows/rdte.yml` — the workflow.
- `harness/` — UIA census, keyboard-only pass, shared helpers, and the
  simulated desktop app (`harness/mock/SimDesktop.cs`).
- `host/` — runner-level channel scripts (SSH, installers, census driver).
- `guest/` — nested-VM build script, unattended-install answer file
  template, and the in-guest harness driver.
- `scripts/summarize.ps1` — renders per-step JSON results into the job
  summary.

## Pinned third-party artifacts

| Artifact | Source | SHA256 |
|---|---|---|
| RustDesk client 1.5.4 (x86_64) | github.com/rustdesk/rustdesk releases | `9661a978cf138453dfffd6db3140fd5a8775a66c98bc676d247db576388673e0` |
| Omnissa Horizon Client 8.20.1 (2609) | download3.omnissa.com (publisher CDN) | `b91010487b466e9f97f3ee066584e2eea4c059958c3d4c874ae402f6c8ddfaad` |
| Fido 1.72 (ISO link generator) | github.com/pbatard/Fido release tag | `89a26b4a8be2721e610ba3f563ec44024e6cf7975938ee5b61d624d2bfbf4643` |

All test accounts and keys are throwaway, generated inside a single job,
and destroyed with the ephemeral runner. Nothing in this repository is a
real credential.
