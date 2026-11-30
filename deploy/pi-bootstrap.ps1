<#
 Run on the PC (PowerShell). Sends deploy/linux/bootstrap.sh to the Pi over ssh, which installs
 git, .NET 10, Claude Code and clones/updates the repo. Then it opens an interactive session on the Pi.

 Usage:  .\deploy\pi-bootstrap.ps1 -User pi
         .\deploy\pi-bootstrap.ps1 -User pi -HostName 192.168.1.50 -Key $env:USERPROFILE\.ssh\discpi -NoShell
#>
param(
    [Parameter(Mandatory)] [string] $User,
    [string] $HostName = 'discpi.local',
    [string] $Key,
    [string] $Branch = 'web-linux',
    [switch] $NoShell
)
$ErrorActionPreference = 'Stop'
$sshArgs = @()
if ($Key) { $sshArgs += @('-i', $Key) }
$dest = "$User@$HostName"

# The Pi pulls from GitHub, so the branch must be pushed first. Nothing is pushed by this script.
$local  = git rev-parse $Branch 2>$null
$remote = git rev-parse "origin/$Branch" 2>$null
if (-not $remote)       { Write-Warning "Branch '$Branch' is not on GitHub yet. Run: git push -u origin $Branch  (then run this again)"; exit 1 }
if ($local -ne $remote) { Write-Warning "Local '$Branch' differs from origin/$Branch. The Pi will get the pushed version only." }

$script = (Get-Content -Raw (Join-Path $PSScriptRoot 'linux\bootstrap.sh')) -replace "`r`n", "`n"
Write-Host "Installing on $dest ..."
$script | ssh @sshArgs -o StrictHostKeyChecking=accept-new $dest "BRANCH=$Branch bash -s"
if ($LASTEXITCODE -ne 0) { Write-Error "Bootstrap failed (exit $LASTEXITCODE)"; exit $LASTEXITCODE }

if (-not $NoShell) { ssh -t @sshArgs $dest 'cd ~/data-recovery && exec bash -l' }
