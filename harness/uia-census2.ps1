# Enhanced UIA census (slice 2): supports ControlView and RawView walkers
# and a FindAll (full-tree materialisation) mode of the kind an AT client
# attach performs. Output JSON compatible with slice-1 census plus a
# per-mode summary. Windows PowerShell 5.1 compatible.
param(
    [Parameter(Mandatory=$true)][string[]]$ProcessNames,
    [Parameter(Mandatory=$true)][string]$OutFile,
    [ValidateSet('Control','Raw','FindAll')][string]$Mode = 'Control',
    [int]$MaxDepth = 10,
    [int]$MaxNodes = 4000
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib.ps1')
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
$script:nodeCount = 0; $script:maxDepthSeen = 0
function Dump-Element {
    param($Element, [int]$Depth, $Walker)
    if ($null -eq $Element -or $script:nodeCount -ge $MaxNodes) { return $null }
    $script:nodeCount++
    if ($Depth -gt $script:maxDepthSeen) { $script:maxDepthSeen = $Depth }
    $c = $Element.Current
    $rect = $null
    try { $r = $c.BoundingRectangle; if (-not $r.IsEmpty) { $rect = @{ x=[int]$r.X; y=[int]$r.Y; w=[int]$r.Width; h=[int]$r.Height } } } catch {}
    $node = [ordered]@{ name=$c.Name; controlType=($c.ControlType.ProgrammaticName -replace '^ControlType\.',''); automationId=$c.AutomationId; className=$c.ClassName; enabled=$c.IsEnabled; offscreen=$c.IsOffscreen; rect=$rect; children=@() }
    if ($Depth -lt $MaxDepth) {
        try {
            $child = $Walker.GetFirstChild($Element)
            while ($null -ne $child -and $script:nodeCount -lt $MaxNodes) {
                $cn = Dump-Element -Element $child -Depth ($Depth+1) -Walker $Walker
                if ($null -ne $cn) { $node.children = @($node.children) + $cn }
                $child = $Walker.GetNextSibling($child)
            }
        } catch {}
    }
    return $node
}
function Measure-Tree($Node) {
    if ($null -eq $Node) { return @{ total=0; named=0 } }
    $total = 1; $named = 0
    if ($Node.name -and $Node.name.Trim().Length -gt 0) { $named = 1 }
    foreach ($ch in @($Node.children)) { $m = Measure-Tree $ch; $total += $m.total; $named += $m.named }
    return @{ total=$total; named=$named }
}
$result = [ordered]@{ targets=$ProcessNames; mode=$Mode; session=Get-SessionFacts; processes=@(); windows=@(); capturedAt=(Get-Date).ToString('o') }
$pids = @()
foreach ($name in $ProcessNames) { foreach ($p in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) { $pids += $p.Id; $result.processes += [ordered]@{ name=$name; pid=$p.Id; sessionId=$p.SessionId; mainWindowTitle=$p.MainWindowTitle } } }
if ($pids.Count -gt 0) {
    $walker = if ($Mode -eq 'Raw') { [System.Windows.Automation.TreeWalker]::RawViewWalker } else { [System.Windows.Automation.TreeWalker]::ControlViewWalker }
    $win = $walker.GetFirstChild($AE::RootElement)
    while ($null -ne $win) {
        try {
            if ($pids -contains $win.Current.ProcessId) {
                if ($Mode -eq 'FindAll') {
                    # Force full materialisation the way an attached AT/UIA
                    # client does, then measure the flat descendant set.
                    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
                    $namedAll = 0
                    foreach ($e in $all) { if ($e.Current.Name -and $e.Current.Name.Trim().Length -gt 0) { $namedAll++ } }
                    $script:nodeCount = 0; $script:maxDepthSeen = 0
                    $tree = Dump-Element -Element $win -Depth 0 -Walker ([System.Windows.Automation.TreeWalker]::ControlViewWalker)
                    $result.windows += [ordered]@{ title=$win.Current.Name; processId=$win.Current.ProcessId; elementCount=($all.Count + 1); namedElements=$namedAll; maxDepth=$script:maxDepthSeen; findAllCount=$all.Count; tree=$tree }
                } else {
                    $script:nodeCount = 0; $script:maxDepthSeen = 0
                    $tree = Dump-Element -Element $win -Depth 0 -Walker $walker
                    if ($null -ne $tree) { $m = Measure-Tree $tree; $result.windows += [ordered]@{ title=$win.Current.Name; processId=$win.Current.ProcessId; elementCount=$m.total; namedElements=$m.named; maxDepth=$script:maxDepthSeen; truncated=($script:nodeCount -ge $MaxNodes); tree=$tree } }
                }
            }
        } catch {}
        $win = $walker.GetNextSibling($win)
    }
}
$dir = Split-Path -Parent $OutFile
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
($result | ConvertTo-Json -Depth 32) | Set-Content -Path $OutFile -Encoding UTF8
$t=0;$n=0; foreach ($w in $result.windows) { $t += $w.elementCount; $n += $w.namedElements }
Write-Host ("census2[{0}]: {1} window(s), {2} element(s), {3} named" -f $Mode, $result.windows.Count, $t, $n)
