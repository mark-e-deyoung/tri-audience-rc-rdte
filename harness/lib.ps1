# Shared helpers for the RDTE harness. Windows PowerShell 5.1 compatible.

function Write-StepResult {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$Step,
        [Parameter(Mandatory=$true)][ValidateSet('PASS','FAIL','NOT_RUN')][string]$Status,
        [Parameter(Mandatory=$true)][string]$Evidence,
        [hashtable]$Data
    )
    $rec = [ordered]@{
        step     = $Step
        status   = $Status
        evidence = $Evidence
        at       = (Get-Date).ToString('o')
    }
    if ($Data) { $rec.data = $Data }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    ($rec | ConvertTo-Json -Depth 8) | Set-Content -Path $Path -Encoding UTF8
    Write-Host ("[{0}] {1} - {2}" -f $Status, $Step, $Evidence)
}

function Get-SessionFacts {
    $os = Get-CimInstance Win32_OperatingSystem
    $p  = Get-Process -Id $PID
    [ordered]@{
        user      = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        sessionId = $p.SessionId
        computer  = $env:COMPUTERNAME
        os        = $os.Caption
        build     = $os.BuildNumber
    }
}

function Test-Hash {
    param([string]$Path, [string]$ExpectedSha256)
    if (-not (Test-Path $Path)) { return $false }
    $h = (Get-FileHash -Path $Path -Algorithm SHA256).Hash
    return ($h -ieq $ExpectedSha256)
}
