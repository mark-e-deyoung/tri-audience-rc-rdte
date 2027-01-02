# Inert first-party WinForms multimodal practice fixture.
# Standard hosted Windows CI only. No remote control, network, users or account actions.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'HOLD: run only in the isolated hosted CI fixture' }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$state = @{ mode = 'ready'; count = 0 }
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Synthetic practice'
$form.ClientSize = New-Object System.Drawing.Size(560,400)
$form.Font = New-Object System.Drawing.Font('Segoe UI',18)
$panel = New-Object System.Windows.Forms.FlowLayoutPanel
$panel.Dock = 'Fill'
$form.Controls.Add($panel)
function New-FixtureButton([string] $Label, [int] $Index) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $Label
  $b.AccessibleName = $Label
  $b.TabIndex = $Index
  $b.TabStop = $true
  $b.Size = New-Object System.Drawing.Size(248,90)
  $panel.Controls.Add($b)
  return $b
}
$next = New-FixtureButton 'Next item' 0
$pause = New-FixtureButton 'Pause' 1
$resume = New-FixtureButton 'Resume' 2
$stop = New-FixtureButton 'Stop' 3
$next.Add_Click({ if ($state['mode'] -eq 'ready') { $state['count']++ } })
$pause.Add_Click({ if ($state['mode'] -ne 'stopped') { $state['mode'] = 'paused' } })
$resume.Add_Click({ if ($state['mode'] -eq 'paused') { $state['mode'] = 'ready' } })
$stop.Add_Click({ $state['mode'] = 'stopped' })
function Assert-Fixture([bool] $Pass, [string] $Label) { if (-not $Pass) { throw "FAIL: $Label" }; Write-Output "PASS: $Label" }
try {
  if (-not [Environment]::UserInteractive) { throw 'HOLD: runner is not an interactive Windows session' }
  $form.Show()
  [System.Windows.Forms.Application]::DoEvents()
  Assert-Fixture ($next.AccessibleName -eq $next.Text -and $stop.AccessibleName -eq 'Stop' -and $next.TabStop -and $stop.TabStop) 'named keyboard-reachable controls'
  $next.PerformClick()
  Assert-Fixture ($state['count'] -eq 1) 'owned button event'
  # Exact fabricated transcript label mapped to the same owned control event.
  $fabricatedTranscript = 'next item'
  if ($fabricatedTranscript -eq 'next item') { $next.PerformClick() }
  Assert-Fixture ($state['count'] -eq 2) 'fabricated transcript uses same action'
  $pause.PerformClick(); $next.PerformClick()
  Assert-Fixture ($state['mode'] -eq 'paused' -and $state['count'] -eq 2) 'pause holds effect'
  $resume.PerformClick(); $next.PerformClick()
  Assert-Fixture ($state['mode'] -eq 'ready' -and $state['count'] -eq 3) 'explicit resume'
  $stop.PerformClick(); $resume.PerformClick(); $next.PerformClick()
  Assert-Fixture ($state['mode'] -eq 'stopped' -and $state['count'] -eq 3) 'stop latches'
  @{scope='owned Windows form only'; interface='accessible names, owned controls and fabricated transcript'; native_remote_session=$false; speech_recognition=$false; state=$state; result='PASS'} | ConvertTo-Json -Depth 4
}
finally { $form.Close(); $form.Dispose() }
