# Render every step-*.json in a results directory into a Markdown summary
# (job summary when GITHUB_STEP_SUMMARY is set) plus summary.json. A step
# whose result file is missing or unparseable is reported, not hidden.
# Windows PowerShell 5.1 compatible.
param(
    [Parameter(Mandatory=$true)][string]$ResultsDir,
    [Parameter(Mandatory=$true)][string]$Scope
)
$ErrorActionPreference = 'Continue'

$files = @(Get-ChildItem -Path $ResultsDir -Filter 'step-*.json' -ErrorAction SilentlyContinue | Sort-Object Name)
$rows = @()
foreach ($f in $files) {
    try {
        $r = Get-Content $f.FullName -Raw | ConvertFrom-Json
        $rows += [ordered]@{ step = $r.step; status = $r.status; evidence = $r.evidence; file = $f.Name }
    } catch {
        $rows += [ordered]@{ step = $f.BaseName; status = 'FAIL'; evidence = 'result file unparseable'; file = $f.Name }
    }
}
if ($rows.Count -eq 0) {
    $rows += [ordered]@{ step = '(none)'; status = 'NOT_RUN'; evidence = 'no step result files were produced'; file = '' }
}

$lines = @()
$lines += "## RDTE results - $Scope"
$lines += ''
$lines += '| Step | Result | Evidence |'
$lines += '|---|---|---|'
foreach ($r in $rows) {
    $ev = ($r.evidence -replace '\|', '/')
    $lines += "| $($r.step) | **$($r.status)** | $ev |"
}
$lines += ''
$lines += ("Artifacts: {0} file(s) in the results set." -f @(Get-ChildItem -Path $ResultsDir -File -ErrorAction SilentlyContinue).Count)
$md = $lines -join "`n"

$mdPath = Join-Path $ResultsDir 'summary.md'
$md | Set-Content -Path $mdPath -Encoding UTF8
if ($env:GITHUB_STEP_SUMMARY) { $md | Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 }

$summary = [ordered]@{ scope = $Scope; steps = $rows; generatedAt = (Get-Date).ToString('o') }
($summary | ConvertTo-Json -Depth 6) | Set-Content -Path (Join-Path $ResultsDir 'summary.json') -Encoding UTF8
Write-Host $md

exit 0
