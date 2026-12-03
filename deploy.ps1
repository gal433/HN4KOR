<#
.SYNOPSIS
Copy the Hacker News plugin to a Kindle that runs KOReader, over SSH.

.DESCRIPTION
On the Kindle, start KOReader's SSH server first:
Tools > More tools > SSH server > Start SSH server (port 2222 by default).
For a login without a password, put your public key in
koreader/settings/SSH/authorized_keys on the Kindle, or turn on
"Login without password" (only on a network that you trust).

After the copy, restart KOReader to load the new plugin version.

.EXAMPLE
./deploy.ps1 -KindleHost 192.168.1.50
#>
param(
    [Parameter(Mandatory = $true)][string]$KindleHost,
    [int]$Port = 2222,
    [string]$User = "root",
    [string]$KOReaderDir = "/mnt/us/koreader"
)

$ErrorActionPreference = "Stop"
$src = Join-Path $PSScriptRoot "hackernews.koplugin"
$target = "${User}@${KindleHost}:${KOReaderDir}/plugins/"

Write-Host "Copying $src to $target ..."
# -O uses the classic scp protocol. The SSH server in KOReader (dropbear) has no SFTP.
& scp -O -P $Port -r $src $target
if ($LASTEXITCODE -ne 0) { throw "scp failed with exit code $LASTEXITCODE" }

Write-Host "Done. Restart KOReader to load the plugin (Menu > Exit > Restart KOReader)."
