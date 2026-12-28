param([switch]$Form,[string]$OutputPath,[string]$Receipt,[switch]$HoldOpen)
$ErrorActionPreference = 'Stop'
if ($Form) {
    Add-Type -AssemblyName PresentationFramework
    $window = New-Object Windows.Window
    $window.Title = 'Round trip'
    $window.Width = 300
    $window.Height = 150
    $panel = New-Object Windows.Controls.StackPanel
    $editor = New-Object Windows.Controls.TextBox
    $save = New-Object Windows.Controls.Button
    $save.Content = 'Save'
    [Windows.Automation.AutomationProperties]::SetAutomationId($editor,'editor')
    [Windows.Automation.AutomationProperties]::SetAutomationId($save,'save')
    $save.Add_Click({ [IO.File]::WriteAllText($OutputPath,$editor.Text) })
    [void]$panel.Children.Add($editor)
    [void]$panel.Children.Add($save)
    $window.Content = $panel
    [void]$window.ShowDialog()
    exit
}
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$dir = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString()))
if ($HoldOpen) { [IO.File]::WriteAllText($Receipt,$dir.FullName) }
$file = Join-Path $dir.FullName 'result.txt'
$report = [ordered]@{schema='desktop-roundtrip/1';scope='owned-synthetic-form';commit=$env:GITHUB_SHA;session=[Diagnostics.Process]::GetCurrentProcess().SessionId;interactive=[Environment]::UserInteractive;stage='launch';verified=0;stopped=$false;clean=$false;verdict='FAIL'}
function Find-Control($root,$id) {
    $query = New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::AutomationIdProperty,$id)
    $found = $root.FindAll([Windows.Automation.TreeScope]::Descendants,$query)
    if ($found.Count -ne 1) {throw "Expected one $id, got $($found.Count)"}
    return $found[0]
}
$child = $null
try {
    $child = Start-Process "$PSHOME\powershell.exe" -ArgumentList "-NoProfile -STA -File ""$PSCommandPath"" -Form -OutputPath ""$file""" -PassThru
    $report.stage = 'window'
    for ($i=0; $i -lt 100; $i++) {
        $child.Refresh()
        if ($child.HasExited) {throw 'Form exited early'}
        if ($child.MainWindowTitle -eq "Round trip") {break}
        Start-Sleep -Milliseconds 100
    }
    if ($i -eq 100) {throw "Window not ready"}
    $root = [Windows.Automation.AutomationElement]::FromHandle($child.MainWindowHandle)
    if ($root.Current.ProcessId -ne $child.Id) {throw 'Wrong window owner'}
    $report.stage = 'selectors'
    $field = (Find-Control $root 'editor').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $button = (Find-Control $root 'save').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
    foreach ($prefix in @('hello',('Gr'+[char]0xfc+[char]0xdf+'e'),([string][char]0xe44+[char]0xe17+[char]0xe22))) {
        $value = "$prefix-$([guid]::NewGuid())"
        $report.stage = 'semantic-readback'
        $field.SetValue($value)
        if ($field.Current.Value -cne $value) {throw 'Value mismatch'}
        $report.stage = 'file-readback'
        $button.Invoke()
        for ($i=0; $i -lt 50; $i++) {
            try {if ([IO.File]::ReadAllText($file) -ceq $value) {break}} catch [IO.IOException] {}
            Start-Sleep -Milliseconds 100
        }
        if ($i -eq 50) {throw 'Saved effect missing'}
        $report.verified++
    }
    if ($HoldOpen) {
        [IO.File]::WriteAllText((Join-Path $dir.FullName 'ready'),[string]$child.Id)
        Start-Sleep -Seconds 30
        throw 'Controller failed to stop the form'
    }
    $report.stage = 'stop'
    if (!$child.CloseMainWindow() -or !$child.WaitForExit(5000)) {throw 'Stop failed'}
    $report.stopped = $true
    Start-Sleep -Milliseconds 500
    if ([IO.File]::ReadAllText($file) -cne $value) {throw 'Late change'}
    $report.stage = 'complete'
} finally {
    if ($child -and !$child.HasExited) { $child.Kill(); [void]$child.WaitForExit(3000) }
    Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    $report.clean = !(Test-Path -LiteralPath $dir.FullName) -and (!$child -or $child.HasExited)
    if ($report.stage -eq 'complete' -and $report.clean -and $report.stopped -and $report.verified -eq 3) {$report.verdict='PASS'}
    $json = $report | ConvertTo-Json -Compress
    if ($Receipt -and !$HoldOpen) { [IO.File]::WriteAllText($Receipt,$json) }
    Write-Output $json
    $json | Out-File $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append
}
if ($report.verdict -ne 'PASS') {throw 'Incomplete evidence'}
