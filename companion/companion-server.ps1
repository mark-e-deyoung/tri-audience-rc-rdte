# Companion semantic-agent server (slice 2, WS2). Minimal UIA companion:
# snapshot / invoke / set-value and nothing more. Runs INSIDE the target
# desktop session (same session as the apps it exposes). Transport: TCP
# loopback only (127.0.0.1, default port 47391). Protocol: one JSON object
# per line in, one JSON object per line out.
#   {"op":"snapshot","process":"SimDesktop"}
#   {"op":"set-value","ref":"e3","value":"text"}
#   {"op":"invoke","ref":"e5"}
#   {"op":"shutdown"}
# Snapshot assigns stable refs (e0, e1, ...) valid until the next snapshot.
# Every element record carries name, controlType, automationId, bounding
# rect and the list of supported UIA pattern names. Windows PowerShell 5.1.
param([int]$Port = 47391, [string]$LogFile = '')
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
# MSAA bridge (third rung of the semantic ladder): HWND-backed elements
# that expose no UIA pattern at all can still be reached through the
# classic IAccessible interface on their native window handle (oleacc).
# Compiled once; if compilation fails the rung is simply unavailable.
$script:msaaAvailable = $false
try {
    $msaaCode = @'
using System;
using System.Runtime.InteropServices;
public static class MsaaBridge
{
    [DllImport("oleacc.dll")]
    private static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint dwObjectID, ref Guid refiid, [MarshalAs(UnmanagedType.Interface)] out object ppvObject);
    private static object Acc(long hwnd)
    {
        Guid iid = new Guid("{618736E0-3C3D-11CF-810C-00AA00389B71}");
        object obj;
        int hr = AccessibleObjectFromWindow(new IntPtr(hwnd), 0, ref iid, out obj);
        if (hr != 0 || obj == null) throw new InvalidOperationException("AccessibleObjectFromWindow failed: 0x" + hr.ToString("X8"));
        return obj;
    }
    public static string GetValue(long hwnd) { dynamic acc = Acc(hwnd); object v = acc.accValue[0]; return v == null ? "" : v.ToString(); }
    public static void SetValue(long hwnd, string value) { dynamic acc = Acc(hwnd); acc.accValue[0] = value; }
    public static void DoDefaultAction(long hwnd) { dynamic acc = Acc(hwnd); acc.accDoDefaultAction(0); }
}
'@
    Add-Type -TypeDefinition $msaaCode -ReferencedAssemblies 'Microsoft.CSharp' -Language CSharp
    $script:msaaAvailable = $true
} catch { $script:msaaAvailable = $false }
$AE = [System.Windows.Automation.AutomationElement]
$script:refs = @{}
$script:seq = 0

function Log-Line([string]$s) {
    if ($LogFile) { Add-Content -Path $LogFile -Value ("{0} {1}" -f (Get-Date).ToString('o'), $s) -Encoding UTF8 }
    Write-Host $s
}
function Get-Patterns($el) {
    $names = @()
    foreach ($p in @([System.Windows.Automation.ValuePattern]::Pattern, [System.Windows.Automation.InvokePattern]::Pattern,
                     [System.Windows.Automation.TogglePattern]::Pattern, [System.Windows.Automation.SelectionItemPattern]::Pattern,
                     [System.Windows.Automation.ExpandCollapsePattern]::Pattern, [System.Windows.Automation.TextPattern]::Pattern,
                     [System.Windows.Automation.ScrollItemPattern]::Pattern)) {
        try { if ($el.GetCurrentPattern($p)) { $names += $p.ProgrammaticName -replace 'PatternIdentifiers\.Pattern$','' -replace '^.*\.','' } } catch {}
        # ProgrammaticName cleanup above is best-effort; fall back to pattern id string
    }
    # Recompute cleanly with explicit names (the loop above can mangle names on PS5.1)
    $clean = @()
    $map = [ordered]@{
        Value = [System.Windows.Automation.ValuePattern]::Pattern
        Invoke = [System.Windows.Automation.InvokePattern]::Pattern
        Toggle = [System.Windows.Automation.TogglePattern]::Pattern
        SelectionItem = [System.Windows.Automation.SelectionItemPattern]::Pattern
        ExpandCollapse = [System.Windows.Automation.ExpandCollapsePattern]::Pattern
        Text = [System.Windows.Automation.TextPattern]::Pattern
    }
    foreach ($k in $map.Keys) { try { if ($el.GetCurrentPattern($map[$k])) { $clean += $k } } catch {} }
    # LegacyIAccessible is probed separately: if its type cannot be resolved
    # in this runtime, only the legacy listing is lost, never the snapshot.
    try {
        $legacyPattern = [System.Windows.Automation.LegacyIAccessiblePattern]::Pattern
        if ($el.GetCurrentPattern($legacyPattern)) { $clean += 'LegacyIAccessible' }
    } catch {}
    return $clean
}
function Walk-Element($el, [int]$depth, [int]$maxDepth, [ref]$count, [int]$maxNodes) {
    if ($null -eq $el -or $count.Value -ge $maxNodes) { return $null }
    $count.Value++
    $ref = "e$($script:seq)"; $script:seq++
    $script:refs[$ref] = $el
    $c = $el.Current
    $rect = $null
    try { $r = $c.BoundingRectangle; if (-not $r.IsEmpty) { $rect = @{ x=[int]$r.X; y=[int]$r.Y; w=[int]$r.Width; h=[int]$r.Height } } } catch {}
    $hwnd = 0
    try { $hwnd = [int]$c.NativeWindowHandle } catch {}
    $pats = @(Get-Patterns $el)
    if ($hwnd -ne 0 -and $script:msaaAvailable) { $pats += 'MSAA' }
    $node = [ordered]@{
        ref = $ref; name = $c.Name
        controlType = ($c.ControlType.ProgrammaticName -replace '^ControlType\.','')
        automationId = $c.AutomationId; className = $c.ClassName
        enabled = $c.IsEnabled; offscreen = $c.IsOffscreen; hasFocus = $c.HasKeyboardFocus
        nativeWindowHandle = $hwnd
        rect = $rect; patterns = $pats; children = @()
    }
    if ($depth -lt $maxDepth) {
        $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
        try {
            $child = $walker.GetFirstChild($el)
            while ($null -ne $child -and $count.Value -lt $maxNodes) {
                $cn = Walk-Element $child ($depth+1) $maxDepth $count $maxNodes
                if ($null -ne $cn) { $node.children = @($node.children) + $cn }
                $child = $walker.GetNextSibling($child)
            }
        } catch {}
    }
    return $node
}
function Do-Snapshot([string]$process) {
    $script:refs = @{}; $script:seq = 0
    $procs = @(Get-Process -Name $process -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return @{ ok=$false; error="process not running: $process" } }
    $pids = @($procs | ForEach-Object { $_.Id })
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $win = $walker.GetFirstChild($AE::RootElement)
    $windows = @(); $total = 0; $walkError = ''
    while ($null -ne $win) {
        try {
            if ($pids -contains $win.Current.ProcessId) {
                $count = [ref]0
                $tree = Walk-Element $win 0 8 $count 1500
                $total += $count.Value
                $windows += @{ title = $win.Current.Name; processId = $win.Current.ProcessId; elementCount = $count.Value; tree = $tree }
            }
        } catch { $walkError = $_.Exception.Message }
        $win = $walker.GetNextSibling($win)
    }
    if ($windows.Count -eq 0) { return @{ ok=$false; error="no top-level window for process: $process; walkError: $walkError" } }
    return @{ ok=$true; windows=$windows; elementCount=$total }
}
function Handle-Request($req) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resp = $null
    try {
        switch ($req.op) {
            'snapshot' { $resp = Do-Snapshot ([string]$req.process) }
            'set-value' {
                $el = $script:refs[[string]$req.ref]
                if ($null -eq $el) { $resp = @{ ok=$false; error="unknown ref: $($req.ref)" } }
                else {
                    # Ladder: UIA ValuePattern -> UIA LegacyIAccessible ->
                    # classic MSAA (IAccessible on the native window handle).
                    try {
                        $vp = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                        $vp.SetValue([string]$req.value)
                        $readback = $vp.Current.Value
                        $resp = @{ ok=($readback -eq [string]$req.value); value=$readback; via='ValuePattern' }
                    } catch {
                        try {
                            $lp = $el.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
                            $lp.SetValue([string]$req.value)
                            $readback2 = $lp.Current.Value
                            $resp = @{ ok=($readback2 -eq [string]$req.value); value=$readback2; via='LegacyIAccessible' }
                        } catch {
                            try {
                                if (-not $script:msaaAvailable) { throw 'msaa bridge unavailable' }
                                $h = [long]$el.Current.NativeWindowHandle
                                if ($h -eq 0) { throw 'element has no native window handle' }
                                [MsaaBridge]::SetValue($h, [string]$req.value)
                                $readback3 = [MsaaBridge]::GetValue($h)
                                $resp = @{ ok=($readback3 -eq [string]$req.value); value=$readback3; via='MSAA' }
                            } catch { $resp = @{ ok=$false; error="set-value failed: $($_.Exception.Message)" } }
                        }
                    }
                }
            }
            'invoke' {
                $el = $script:refs[[string]$req.ref]
                if ($null -eq $el) { $resp = @{ ok=$false; error="unknown ref: $($req.ref)" } }
                else {
                    # Ladder: InvokePattern -> LegacyIAccessible default
                    # action -> MSAA default action -> focus+space.
                    try {
                        $ip = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                        $ip.Invoke()
                        $resp = @{ ok=$true; via='InvokePattern' }
                    } catch {
                        try {
                            $lp2 = $el.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
                            $lp2.DoDefaultAction()
                            $resp = @{ ok=$true; via='LegacyIAccessible.DoDefaultAction' }
                        } catch {
                            try {
                                if (-not $script:msaaAvailable) { throw 'msaa bridge unavailable' }
                                $h2 = [long]$el.Current.NativeWindowHandle
                                if ($h2 -eq 0) { throw 'element has no native window handle' }
                                [MsaaBridge]::DoDefaultAction($h2)
                                $resp = @{ ok=$true; via='MSAA.DoDefaultAction' }
                            } catch {
                                try { $el.SetFocus(); Start-Sleep -Milliseconds 200; Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.SendKeys]::SendWait(' '); $resp = @{ ok=$true; via='focus+space-fallback' } }
                                catch { $resp = @{ ok=$false; error="invoke failed: $($_.Exception.Message)" } }
                            }
                        }
                    }
                }
            }
            'shutdown' { $resp = @{ ok=$true; bye=$true } }
            default { $resp = @{ ok=$false; error="unknown op: $($req.op)" } }
        }
    } catch { $resp = @{ ok=$false; error="exception: $($_.Exception.Message)" } }
    $sw.Stop()
    $resp.latencyMs = [int]$sw.ElapsedMilliseconds
    $resp.op = $req.op
    return $resp
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
Log-Line "companion listening on 127.0.0.1:$Port pid=$PID session=$((Get-Process -Id $PID).SessionId)"
$running = $true
while ($running) {
    $client = $listener.AcceptTcpClient()
    try {
        $stream = $client.GetStream()
        $reader = New-Object System.IO.StreamReader($stream)
        $writer = New-Object System.IO.StreamWriter($stream)
        $writer.AutoFlush = $true
        while ($true) {
            $line = $reader.ReadLine()
            if ($null -eq $line) { break }
            if ($line.Trim().Length -eq 0) { continue }
            $req = $line | ConvertFrom-Json
            $resp = Handle-Request $req
            $writer.WriteLine(($resp | ConvertTo-Json -Depth 24 -Compress))
            Log-Line ("op={0} ok={1} latencyMs={2}" -f $resp.op, $resp.ok, $resp.latencyMs)
            if ($resp.bye) { $running = $false; break }
        }
    } catch { Log-Line "client error: $($_.Exception.Message)" }
    finally { $client.Close() }
}
$listener.Stop()
Log-Line 'companion stopped'
