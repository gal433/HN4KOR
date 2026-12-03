<#
.SYNOPSIS
Copy the Hacker News plugin to a Kindle that runs KOReader, over SSH.

.DESCRIPTION
On the Kindle, start KOReader's SSH server first:
Tools > More tools > SSH server > Start SSH server (port 2222 by default).

Login: with "Login without password" turned on, press Enter at the password
prompt. With an SSH key, put the public key in
koreader/settings/SSH/authorized_keys on the Kindle.

The copy uses tar over SSH, because the Kindle has no scp program.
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
$plugins = "$KOReaderDir/plugins"

Write-Host "Copying hackernews.koplugin to ${User}@${KindleHost}:$plugins ..."
# Run the pipe in cmd.exe: Windows PowerShell 5.1 changes binary data in pipes between programs.
$cmd = "tar -cf - -C `"$PSScriptRoot`" hackernews.koplugin | ssh -p $Port -o ConnectTimeout=10 ${User}@${KindleHost} `"tar -xf - -C $plugins && md5sum $plugins/hackernews.koplugin/*.lua`""
cmd /c $cmd
if ($LASTEXITCODE -ne 0) { throw "Copy failed with exit code $LASTEXITCODE" }

Write-Host "Done. Restart KOReader to load the plugin (Menu > Exit > Restart KOReader)."
