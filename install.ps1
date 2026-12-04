# AI Wala Kapil Studio - Windows installer.
# Run in PowerShell from the awk-studio folder:
#   powershell -ExecutionPolicy Bypass -File install.ps1
# Options: -SkipModel (don't download the 1.6 GB whisper model), -SkipNpm (skip the Remotion install)
param([switch]$SkipModel, [switch]$SkipNpm)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"   # makes Invoke-WebRequest much faster
$Root = $PSScriptRoot
$Awk = Join-Path $env:USERPROFILE ".awk"
$Bin = Join-Path $Awk "bin"
New-Item -ItemType Directory -Force -Path $Bin | Out-Null

function Say($m) { Write-Host "==> $m" -ForegroundColor Green }
function Warn($m) { Write-Host "!!  $m" -ForegroundColor Yellow }
function Refresh-Path {
  $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
}
function Add-UserPath($dir) {
  $p = [Environment]::GetEnvironmentVariable("Path", "User"); if (-not $p) { $p = "" }
  if (($p -split ";") -notcontains $dir) {
    [Environment]::SetEnvironmentVariable("Path", ($dir + ";" + $p).TrimEnd(";"), "User")   # first, so our python3 wins
  }
  Refresh-Path
  if ($env:GITHUB_PATH) { Add-Content $env:GITHUB_PATH $dir }   # CI: later steps see it too
}
function Has($cmd) { [bool](Get-Command $cmd -ErrorAction SilentlyContinue) }
function Winget($id, $check) {
  if (Has $check) { Say "$check already installed"; return }
  if (-not (Has "winget")) { throw "winget not found. Update 'App Installer' from the Microsoft Store, then run this again." }
  Say "installing $id"
  winget install -e --id $id --silent --accept-package-agreements --accept-source-agreements | Out-Host
  Refresh-Path
}

# 1. Tools
Winget "Git.Git" "git"                    # Claude Code on Windows needs Git Bash
Winget "Gyan.FFmpeg" "ffmpeg"
Winget "OpenJS.NodeJS.LTS" "node"
$py312 = Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"
if ((Has "python") -and ((& python --version | Out-String) -match "3\.12")) { $py312 = (Get-Command python).Source }
$hasPy312 = (Test-Path $py312) -or ((Has "py") -and ((& py -0p | Out-String) -match "3\.12"))
if (-not $hasPy312) {
  Say "installing Python 3.12"
  winget install -e --id Python.Python.3.12 --silent --accept-package-agreements --accept-source-agreements | Out-Host
  Refresh-Path
}
if (-not (Test-Path $py312)) { $py312 = (& py -3.12 -c "import sys; print(sys.executable)").Trim() }

# 2. Python environment for the skills (MediaPipe = face tracking + person cut-out on Windows)
$Venv = Join-Path $Awk "venv"
$VPy = Join-Path $Venv "Scripts\python.exe"
if (-not (Test-Path $VPy)) { Say "creating Python environment"; & $py312 -m venv $Venv }
Say "installing mediapipe + numpy"
& $VPy -m pip install --quiet --upgrade pip
& $VPy -m pip install --quiet mediapipe numpy
if ($LASTEXITCODE -ne 0) { throw "pip install failed" }

# python3 command (the skills call python3) for PowerShell/cmd and for Git Bash
Set-Content -Path (Join-Path $Bin "python3.cmd") -Value "@`"%USERPROFILE%\.awk\venv\Scripts\python.exe`" %*" -Encoding ASCII
[IO.File]::WriteAllText((Join-Path $Bin "python3"), "#!/bin/sh`nexec `"`$HOME/.awk/venv/Scripts/python.exe`" `"`$@`"`n")
Add-UserPath $Bin
[Environment]::SetEnvironmentVariable("PYTHONUTF8", "1", "User"); $env:PYTHONUTF8 = "1"   # Hindi text in files
if ($env:GITHUB_ENV) { Add-Content $env:GITHUB_ENV "PYTHONUTF8=1" }

# 3. whisper.cpp (speech to text)
if (-not (Has "whisper-cli")) {
  Say "downloading whisper.cpp"
  # Windows builds are attached to the build releases (e.g. b5907), not always to the tagged one: take the newest that has them
  $want = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "whisper-bin-win-cpu-arm64.zip" } else { "whisper-bin-x64.zip" }
  $rels = Invoke-RestMethod "https://api.github.com/repos/ggml-org/whisper.cpp/releases?per_page=30" -Headers @{ "User-Agent" = "awk-studio-installer" }
  $asset = $rels | ForEach-Object { $_.assets } | Where-Object { $_.name -eq $want } | Select-Object -First 1
  if (-not $asset) { throw "$want not found in the recent whisper.cpp releases" }
  $zip = Join-Path $env:TEMP $want
  Invoke-WebRequest $asset.browser_download_url -OutFile $zip
  $wdir = Join-Path $Awk "whisper"
  if (Test-Path $wdir) { Remove-Item -Recurse -Force $wdir }
  Expand-Archive $zip -DestinationPath $wdir
  $exe = Get-ChildItem $wdir -Recurse -Filter "whisper-cli.exe" | Select-Object -First 1
  if (-not $exe) { throw "whisper-cli.exe not found in the whisper.cpp download" }
  Add-UserPath $exe.DirectoryName
}

# 4. Whisper model (1.6 GB, once)
$model = if ($env:AWK_WHISPER_MODEL) { $env:AWK_WHISPER_MODEL } else { Join-Path $env:USERPROFILE "whisper-models\ggml-large-v3-turbo.bin" }
if (-not (Test-Path $model)) {
  if ($SkipModel) { Warn "skipped the whisper model. Later download ggml-large-v3-turbo.bin to $model" }
  else {
    Say "downloading the whisper model (1.6 GB, one time)"
    New-Item -ItemType Directory -Force -Path (Split-Path $model) | Out-Null
    curl.exe -L --fail -C - -o $model "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin"
    if ($LASTEXITCODE -ne 0) { throw "model download failed; run install.ps1 again to resume" }
  }
}

# 5. Link the skills into Claude Code (junctions need no admin rights)
$Skills = Join-Path $env:USERPROFILE ".claude\skills"
New-Item -ItemType Directory -Force -Path $Skills | Out-Null
Get-ChildItem (Join-Path $Root "skills") -Directory -Filter "awk-*" | ForEach-Object {
  $link = Join-Path $Skills $_.Name
  if (Test-Path $link) { (Get-Item $link).Delete() }
  New-Item -ItemType Junction -Path $link -Target $_.FullName | Out-Null
  Write-Host "installed $($_.Name)"
}

# 6. Remotion studio + sound effects
if (-not $SkipNpm -and -not (Test-Path (Join-Path $Root "studio\node_modules"))) {
  Say "installing Remotion (npm install)"
  Push-Location (Join-Path $Root "studio"); npm install; $ok = $LASTEXITCODE; Pop-Location
  if ($ok -ne 0) { throw "npm install failed" }
}
if (-not (Test-Path (Join-Path $Root "sfx\pop.wav"))) { & $VPy (Join-Path $Root "sfx\make_sfx.py") }

Say "done. Close this window, open a NEW terminal, restart Claude Code, then try: /awk-auto-cut"
