# UIA census: dump the UI Automation tree of every top-level window owned by
# the named processes. Output is structured JSON: element names, control
# types, automation ids, class names, bounding rectangles, depth-capped.
# Windows PowerShell 5.1 compatible.
param(
    [Parameter(Mandatory=$true)][string[]]$ProcessNames,
    [Parameter(Mandatory=$true)][string]$OutFile,
    [int]$MaxDepth = 8,
    [int]$MaxNodes = 1500
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib.ps1')

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

$script:nodeCount = 0
$script:maxDepthSeen = 0

function Dump-Element {
    param($Element, [int]$Depth)
    if ($null -eq $Element) { return $null }
    if ($script:nodeCount -ge $MaxNodes) { return $null }
    $script:nodeCount++
    if ($Depth -gt $script:maxDepthSeen) { $script:maxDepthSeen = $Depth }
    $c = $Element.Current
    $rect = $null
    try {
        $r = $c.BoundingRectangle
        if (-not $r.IsEmpty) { $rect = @{ x = [int]$r.X; y = [int]$r.Y; w = [int]$r.Width; h = [int]$r.Height } }
    } catch {}
    $node = [ordered]@{
        name         = $c.Name
        controlType  = ($c.ControlType.ProgrammaticName -replace '^ControlType\.', '')
        automationId = $c.AutomationId
        className    = $c.ClassName
        enabled      = $c.IsEnabled
        offscreen    = $c.IsOffscreen
        hasFocus     = $c.HasKeyboardFocus
        rect         = $rect
        children     = @()
    }
    if ($Depth -lt $MaxDepth) {
        $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
        try {
            $child = $walker.GetFirstChild($Element)
            while ($null -ne $child -and $script:nodeCount -lt $MaxNodes) {
                $cn = Dump-Element -Element $child -Depth ($Depth + 1)
                if ($null -ne $cn) { $node.children = @($node.children) + $cn }
                $child = $walker.GetNextSibling($child)
            }
        } catch {}
    }
    return $node
}

function Measure-Tree {
    param($Node)
    if ($null -eq $Node) { return @{ total = 0; named = 0 } }
    $total = 1
    $named = 0
    if ($Node.name -and $Node.name.Trim().Length -gt 0) { $named = 1 }
    foreach ($ch in @($Node.children)) {
        $m = Measure-Tree $ch
        $total += $m.total
        $named += $m.named
    }
    return @{ total = $total; named = $named }
}

$result = [ordered]@{
    targets   = $ProcessNames
    session   = Get-SessionFacts
    processes = @()
    windows   = @()
    capturedAt = (Get-Date).ToString('o')
}

$pids = @()
foreach ($name in $ProcessNames) {
    foreach ($p in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
        $pids += $p.Id
        $result.processes += [ordered]@{ name = $name; pid = $p.Id; sessionId = $p.SessionId; mainWindowTitle = $p.MainWindowTitle }
    }
}

if ($pids.Count -gt 0) {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $win = $walker.GetFirstChild($root)
    while ($null -ne $win) {
        try {
            if ($pids -contains $win.Current.ProcessId) {
                $script:nodeCount = 0
                $tree = Dump-Element -Element $win -Depth 0
                if ($null -ne $tree) {
                    $m = Measure-Tree $tree
                    $result.windows += [ordered]@{
                        title         = $win.Current.Name
                        processId     = $win.Current.ProcessId
                        elementCount  = $m.total
                        namedElements = $m.named
                        maxDepth      = $script:maxDepthSeen
                        truncated     = ($script:nodeCount -ge $MaxNodes)
                        tree          = $tree
                    }
                }
            }
        } catch {}
        $win = $walker.GetNextSibling($win)
    }
}

$dir = Split-Path -Parent $OutFile
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
($result | ConvertTo-Json -Depth 32) | Set-Content -Path $OutFile -Encoding UTF8
$totalElements = 0; $totalNamed = 0
foreach ($w in $result.windows) { $totalElements += $w.elementCount; $totalNamed += $w.namedElements }
Write-Host ("census: {0} window(s), {1} element(s), {2} named" -f $result.windows.Count, $totalElements, $totalNamed)
