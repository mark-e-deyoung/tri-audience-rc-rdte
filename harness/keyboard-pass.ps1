# Keyboard-only pass (synthetic tier): drive the simulated desktop app and
# Notepad by keyboard alone. Every step is verified by structured readback
# (UIA focus/value/name, file contents) - never by pixels. Per-step results
# are written as JSON. Windows PowerShell 5.1 compatible.
param(
    [Parameter(Mandatory=$true)][string]$MockExe,
    [Parameter(Mandatory=$true)][string]$WorkDir,
    [Parameter(Mandatory=$true)][string]$ResultsDir,
    [string]$Prefix = 'host'
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib.ps1')

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

$AE = [System.Windows.Automation.AutomationElement]
$steps = @()
function Add-Step {
    param([string]$Name, [string]$Action, [bool]$Pass, [string]$Observed)
    $script:steps += [ordered]@{ step = $Name; action = $Action; pass = $Pass; observed = $Observed }
    Write-Host ("keyboard step {0}: pass={1} observed={2}" -f $Name, $Pass, $Observed)
}
function Get-Focused {
    try {
        $f = $AE::FocusedElement
        if ($null -eq $f) { return @{ name = ''; automationId = ''; controlType = '' } }
        return @{ name = $f.Current.Name; automationId = $f.Current.AutomationId; controlType = ($f.Current.ControlType.ProgrammaticName -replace '^ControlType\.','') }
    } catch { return @{ name = ''; automationId = ''; controlType = '' } }
}
function Find-ByAutomationId {
    param($Root, [string]$Id)
    $cond = New-Object System.Windows.Automation.PropertyCondition($AE::AutomationIdProperty, $Id)
    return $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
}
function Wait-WindowForProcess {
    param([int]$ProcessId, [int]$TimeoutSec = 30)
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $win = $walker.GetFirstChild($AE::RootElement)
        while ($null -ne $win) {
            try { if ($win.Current.ProcessId -eq $ProcessId) { return $win } } catch {}
            $win = $walker.GetNextSibling($win)
        }
        Start-Sleep -Seconds 2
    }
    return $null
}
$shell = New-Object -ComObject WScript.Shell

# ---------- Simulated desktop app ----------
$marker = 'rdte-marker-42'
$mock = $null
try {
    $mock = Start-Process -FilePath $MockExe -PassThru
    $win = Wait-WindowForProcess -ProcessId $mock.Id -TimeoutSec 30
    Add-Step 'mock-launch' 'start simulated desktop app' ($null -ne $win) ("window found: {0}" -f ($null -ne $win))
    if ($null -ne $win) {
        # Do not SetFocus on the top-level window (not UIA-focusable in
        # every session): activate the app and let the form's own tab order
        # place focus on the first control.
        $null = $shell.AppActivate($mock.Id)
        Start-Sleep -Seconds 1
        # Tab until the input field has focus. Identification cannot use
        # AutomationId (WinForms surfaces native handles there) nor the
        # control type (the MSAA bridge reports these controls as Pane).
        # What is stable on this stack: the tab cycle is fixed, every
        # button carries its text as the UIA name, and the text field is
        # the one tab stop whose name is empty. Land on the empty-named
        # stop and verify end-to-end via the status line.
        $reached = $false; $trail = @(); $inputEl = $null
        for ($i = 0; $i -lt 12; $i++) {
            [System.Windows.Forms.SendKeys]::SendWait('{TAB}')
            Start-Sleep -Milliseconds 400
            $f = Get-Focused
            $trail += ("{0}:{1}" -f $f.controlType, $f.name)
            if (($null -eq $f.name -or $f.name -eq '') -and $i -ge 1) {
                $reached = $true
                try { $inputEl = $AE::FocusedElement } catch {}
                break
            }
        }
        Add-Step 'mock-tab-to-input' 'TAB navigation to the (empty-named) input field' $reached ("focus trail: {0}" -f ($trail -join ' -> '))
        if ($reached) {
            [System.Windows.Forms.SendKeys]::SendWait($marker)
            Start-Sleep -Milliseconds 400
            $val = ''
            try { $val = $inputEl.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value } catch { $val = '(no ValuePattern)' }
            Add-Step 'mock-type-marker' 'type marker text by keyboard (best-effort value readback)' ($val -eq $marker) ("input value readback: '{0}'" -f $val)
            [System.Windows.Forms.SendKeys]::SendWait('{TAB}')
            Start-Sleep -Milliseconds 400
            $f2 = Get-Focused
            Add-Step 'mock-tab-to-open' 'TAB to the Open button' ($f2.name -eq 'Open') ("focused: {0}:{1}" -f $f2.controlType, $f2.name)
            [System.Windows.Forms.SendKeys]::SendWait(' ')
            Start-Sleep -Milliseconds 600
            # Search every descendant by name pattern: on this stack the
            # status label does not surface as ControlType Text.
            $allEls = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            $statusText = ''
            foreach ($t in $allEls) { if ($t.Current.Name -match '^Opened:') { $statusText = $t.Current.Name } }
            Add-Step 'mock-activate-open' 'SPACE activates Open; status readback' ($statusText -eq ("Opened: " + $marker)) ("status: '{0}'" -f $statusText)
        }
    }
} catch {
    Add-Step 'mock-sequence' 'simulated app keyboard sequence' $false ("exception: {0}" -f $_.Exception.Message)
} finally {
    if ($null -ne $mock) { Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue }
}

# ---------- Notepad ----------
$noteFile = Join-Path $WorkDir 'kb-notepad.txt'
if (Test-Path $noteFile) { Remove-Item $noteFile -Force }
$np = $null
try {
    $npStub = Start-Process -FilePath 'notepad.exe' -PassThru
    Start-Sleep -Seconds 5
    # The packaged Notepad activates under a different process than the
    # launcher stub: find its window by title and activate that process.
    $npWin0 = $null
    $walker0 = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $w0 = $walker0.GetFirstChild($AE::RootElement)
    while ($null -ne $w0) {
        try {
            if ($w0.Current.Name -match 'Notepad|Untitled') { $npWin0 = $w0; break }
        } catch {}
        $w0 = $walker0.GetNextSibling($w0)
    }
    if ($null -ne $npWin0) {
        $np = Get-Process -Id $npWin0.Current.ProcessId -ErrorAction SilentlyContinue
        $null = $shell.AppActivate($npWin0.Current.ProcessId)
    } else {
        $np = $npStub
        $null = $shell.AppActivate($np.Id)
    }
    Start-Sleep -Milliseconds 500
    [System.Windows.Forms.SendKeys]::SendWait($marker)
    Start-Sleep -Milliseconds 600
    # Typing leg verified independently of saving: read the document text
    # back through UIA TextPattern on the Notepad window.
    $docText = ''
    try {
        $npWin = Wait-WindowForProcess -ProcessId $np.Id -TimeoutSec 10
        if ($null -ne $npWin) {
            $all = $npWin.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            foreach ($el in $all) {
                try {
                    $tp = $el.GetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern)
                    $docText = $tp.DocumentRange.GetText(-1)
                    if ($docText) { break }
                } catch {}
            }
        }
    } catch {}
    Add-Step 'notepad-type' 'type marker in Notepad; UIA TextPattern readback' ($docText -match [regex]::Escape($marker)) ("document text readback length: {0}; contains marker: {1}" -f $docText.Length, ($docText -match [regex]::Escape($marker)))
    [System.Windows.Forms.SendKeys]::SendWait('^s')
    Start-Sleep -Seconds 3
    if (-not (Test-Path $noteFile)) {
        # Save dialog: locate it in the Notepad process (class #32770),
        # set the file-name field through UIA, and confirm.
        $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
        $dlg = $null
        $winEl = $walker.GetFirstChild($AE::RootElement)
        while ($null -ne $winEl) {
            try {
                # The modern save picker may be hosted by a different
                # process than Notepad itself: match any top-level dialog.
                if ($winEl.Current.ClassName -eq '#32770') { $dlg = $winEl; break }
            } catch {}
            $winEl = $walker.GetNextSibling($winEl)
        }
        if ($null -ne $dlg) {
            $editCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)
            $edits = $dlg.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCond)
            foreach ($e in $edits) {
                try {
                    $vp = $e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                    $vp.SetValue($noteFile)
                    break
                } catch {}
            }
            Start-Sleep -Milliseconds 300
            [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
            Start-Sleep -Seconds 3
        } else {
            [System.Windows.Forms.SendKeys]::SendWait($noteFile)
            Start-Sleep -Milliseconds 300
            [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
            Start-Sleep -Seconds 3
        }
    }
    $content = ''
    if (Test-Path $noteFile) { $content = (Get-Content $noteFile -Raw -ErrorAction SilentlyContinue) }
    $ok = ($content -match [regex]::Escape($marker))
    Add-Step 'notepad-save' 'Ctrl+S, save dialog via UIA, verify file on disk' $ok ("file exists: {0}; content contains marker: {1}" -f (Test-Path $noteFile), $ok)
} catch {
    Add-Step 'notepad-save' 'Ctrl+S, save dialog via UIA, verify file on disk' $false ("exception: {0}" -f $_.Exception.Message)
} finally {
    if ($null -ne $np) { Stop-Process -Id $np.Id -Force -ErrorAction SilentlyContinue }
}

$allPass = -not ($steps | Where-Object { -not $_.pass })
$out = [ordered]@{
    harness = 'keyboard-only (synthetic tier)'
    session = Get-SessionFacts
    steps   = $steps
    allPass = $allPass
}
$outPath = Join-Path $ResultsDir ("keyboard-{0}.json" -f $Prefix)
($out | ConvertTo-Json -Depth 8) | Set-Content -Path $outPath -Encoding UTF8
Write-StepResult -Path (Join-Path $ResultsDir ("step-keyboard-{0}.json" -f $Prefix)) `
    -Step ("keyboard-only pass ({0})" -f $Prefix) -Status $(if ($allPass) { 'PASS' } else { 'FAIL' }) `
    -Evidence ("{0}/{1} keyboard steps passed; see keyboard-{0}.json" -f @($steps | Where-Object { $_.pass }).Count, $steps.Count, $Prefix)
