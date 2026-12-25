# RustDesk UIA re-census with AT attached (slice 2, WS3). Host-side.
# Conditions, all against RustDesk 1.5.4 main window, same run:
#   A baseline   : ControlView census, no Narrator (slice-1 method)
#   B narrator   : Narrator started BEFORE RustDesk launch, then
#                  ControlView + RawView + FindAll censuses
#   C at-attach  : no Narrator; a UIA client subscribes to structure/focus
#                  events on the RustDesk window for 10 s (AT attach
#                  pattern), then ControlView + RawView + FindAll censuses
# Verdict: POPULATED if any AT condition materially exceeds baseline
# (elements >= baseline+5 or depth > baseline), else CONFIRMED-OPAQUE.
# No RustDesk modification. Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')
$root = Split-Path -Parent $PSScriptRoot
New-Item -ItemType Directory -Force -Path $ResultsDir | Out-Null

function Summarize-Census([string]$file) {
    if (-not (Test-Path $file)) { return @{ windows=0; elements=0; named=0; maxDepth=0 } }
    try {
        $c = Get-Content $file -Raw | ConvertFrom-Json
        $e=0;$n=0;$d=0
        foreach ($w in @($c.windows)) { $e += $w.elementCount; $n += $w.namedElements; if ($w.maxDepth -gt $d) { $d = $w.maxDepth } }
        return @{ windows=@($c.windows).Count; elements=$e; named=$n; maxDepth=$d }
    } catch { return @{ windows=0; elements=0; named=0; maxDepth=0 } }
}
function Run-Census([string]$label, [string]$mode) {
    $out = Join-Path $ResultsDir ("recensus-{0}.json" -f $label)
    & (Join-Path $root 'harness\uia-census2.ps1') -ProcessNames @('rustdesk') -OutFile $out -Mode $mode | Out-Null
    return Summarize-Census $out
}
function Ensure-RustDesk {
    $exe = 'C:\Program Files\RustDesk\RustDesk.exe'
    if (-not (Test-Path $exe)) { $f = Get-ChildItem 'C:\Program Files' -Recurse -Filter 'rustdesk.exe' -ErrorAction SilentlyContinue | Select-Object -First 1; if ($f) { $exe = $f.FullName } }
    return $exe
}
function Stop-RustDesk { Get-Process -Name 'rustdesk' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 3 }
function Start-RustDesk([string]$exe) { Start-Process -FilePath $exe | Out-Null; Start-Sleep -Seconds 12 }

$exe = Ensure-RustDesk
if (-not (Test-Path $exe)) {
    Write-StepResult -Path (Join-Path $ResultsDir 'step-rustdesk-recensus.json') -Step 'rustdesk UIA re-census (AT attached)' -Status 'NOT_RUN' -Evidence 'rustdesk exe not found (install step must run first)' -Data @{ session = Get-SessionFacts }
    exit 0
}
$table = [ordered]@{ baselineSlice1 = @{ elements=3; maxDepth=1; note='slice-1 record: 3 elements, depth 1, UIA-thin' }; conditions = [ordered]@{} }

# --- Condition A: baseline, no Narrator ---
Stop-RustDesk
Start-RustDesk $exe
$a = Run-Census 'a-baseline-control' 'Control'
$table.conditions['A_baseline_control'] = $a

# --- Condition B: Narrator before launch ---
Stop-RustDesk
$narratorStarted = $false
try {
    Start-Process -FilePath "$env:WINDIR\System32\Narrator.exe" | Out-Null
    $narratorStarted = $true
    Start-Sleep -Seconds 8
} catch {}
Start-RustDesk $exe
$bControl = Run-Census 'b-narrator-control' 'Control'
$bRaw = Run-Census 'b-narrator-raw' 'Raw'
$bFind = Run-Census 'b-narrator-findall' 'FindAll'
$table.conditions['B_narrator_control'] = $bControl
$table.conditions['B_narrator_raw'] = $bRaw
$table.conditions['B_narrator_findall'] = $bFind
Get-Process -Name 'Narrator' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

# --- Condition C: UIA event subscription (AT attach pattern) ---
Stop-RustDesk
Start-RustDesk $exe
$eventCount = 0; $eventError = ''
try {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $AE = [System.Windows.Automation.AutomationElement]
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $win = $walker.GetFirstChild($AE::RootElement)
    $target = $null
    $rdPids = @(Get-Process -Name 'rustdesk' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    while ($null -ne $win) { try { if ($rdPids -contains $win.Current.ProcessId) { $target = $win; break } } catch {}; $win = $walker.GetNextSibling($win) }
    if ($target) {
        $script:evCount = 0
        $handler = [System.Windows.Automation.StructureChangedEventHandler]{ param($s,$e) $script:evCount++ }
        [System.Windows.Automation.Automation]::AddStructureChangedEventHandler($target, [System.Windows.Automation.TreeScope]::Subtree, $handler)
        $focusHandler = [System.Windows.Automation.AutomationFocusChangedEventHandler]{ param($s,$e) $script:evCount++ }
        [System.Windows.Automation.Automation]::AddAutomationFocusChangedEventHandler($focusHandler)
        Start-Sleep -Seconds 10
        $eventCount = $script:evCount
        [System.Windows.Automation.Automation]::RemoveAllEventHandlers()
    } else { $eventError = 'rustdesk window not found for event subscription' }
} catch { $eventError = $_.Exception.Message }
$cControl = Run-Census 'c-attach-control' 'Control'
$cRaw = Run-Census 'c-attach-raw' 'Raw'
$cFind = Run-Census 'c-attach-findall' 'FindAll'
$table.conditions['C_attach_events'] = @{ eventsObserved=$eventCount; eventError=$eventError }
$table.conditions['C_attach_control'] = $cControl
$table.conditions['C_attach_raw'] = $cRaw
$table.conditions['C_attach_findall'] = $cFind
$table.narratorStarted = $narratorStarted
($table | ConvertTo-Json -Depth 8) | Set-Content -Path (Join-Path $ResultsDir 'rustdesk-recensus-table.json') -Encoding UTF8

$baseE = [int]$a.elements; $baseD = [int]$a.maxDepth
if ($baseE -eq 0) { $baseE = 3; $baseD = 1 }
$best = 0; $bestDepth = 0
foreach ($k in @('B_narrator_control','B_narrator_raw','B_narrator_findall','C_attach_control','C_attach_raw','C_attach_findall')) {
    $v = $table.conditions[$k]; if ($v.elements -gt $best) { $best = $v.elements }; if ($v.maxDepth -gt $bestDepth) { $bestDepth = $v.maxDepth }
}
$populated = ($best -ge $baseE + 5) -or ($bestDepth -gt $baseD)
$verdict = if ($populated) { 'POPULATED' } else { 'CONFIRMED-OPAQUE' }
Write-StepResult -Path (Join-Path $ResultsDir 'step-rustdesk-recensus.json') -Step 'rustdesk UIA re-census (AT attached)' `
    -Status 'PASS' `
    -Evidence ("verdict {0}: baseline A control={1} elem depth {2}; best AT condition={3} elem depth {4}; narrator started={5}; attach events observed={6}; see rustdesk-recensus-table.json" -f $verdict, $a.elements, $a.maxDepth, $best, $bestDepth, $narratorStarted, $eventCount) `
    -Data @{ verdict=$verdict; session = Get-SessionFacts }
Stop-RustDesk
exit 0
