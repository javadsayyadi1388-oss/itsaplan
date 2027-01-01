# Builds the all-in-one Windows bundle in dist\Itsaplan (run on windows-latest).
$ErrorActionPreference = 'Stop'
# Native commands are checked explicitly (Check / $LASTEXITCODE) so failures can
# surface their own log tail instead of a generic exit message. Keep pwsh from
# turning a native non-zero exit (or stderr output) into its own terminating
# error before those checks run, and keep Invoke-WebRequest progress rendering
# from slowing the large runtime downloads to a crawl.
$PSNativeCommandUseErrorActionPreference = $false
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path $PSScriptRoot -Parent
function Step($name) { Write-Host "::group::$name" }
function Check($name) { if ($LASTEXITCODE -ne 0) { throw "$name failed with exit code $LASTEXITCODE" } }
# Every failure lands in three places: the log, an ::error annotation (outside
# any ::group::, which can hide it), and the job summary with the web build
# log tail, so the real error is visible without opening the raw log.
trap {
  $msg = $_.Exception.Message
  $line = $_.InvocationInfo.ScriptLineNumber
  Write-Host '::endgroup::'
  $esc = $msg -replace '%','%25' -replace "`r",'%0D' -replace "`n",'%0A'
  Write-Host "::error title=build.ps1 line $line::$esc"
  if ($env:GITHUB_STEP_SUMMARY) {
    $tail = ''
    if (Test-Path "$root\web-build.log") { $tail = (Get-Content "$root\web-build.log" -Tail 40) -join "`n" }
    Add-Content $env:GITHUB_STEP_SUMMARY "## build.ps1 failed (line $line)`n`n$msg`n`n``````text`n$tail`n``````"
  }
  exit 1
}
$stage = Join-Path $root 'dist\Itsaplan'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage | Out-Null

# Pinned runtimes. Checksums verified against publisher checksum files where available.
$BunVersion = '1.4.4'
$NodeVersion = '24.24.0'
$PgVersion = '17.7-1'

function Fetch($url, $out) {
  Write-Host "download $url"
  foreach ($attempt in 1..3) {
    try { Invoke-WebRequest $url -OutFile $out; return }
    catch { if ($attempt -eq 3) { throw }; Write-Host "retry $attempt after: $($_.Exception.Message)"; Start-Sleep 5 }
  }
}

# 1) Install deps and build the web app (standalone output).
Step 'install dependencies'
Push-Location $root
bun install --frozen-lockfile; Check 'bun install'
Write-Host '::endgroup::'
Step 'fetch official web image'
# Building Next on the Windows runner OOM-kills repeatedly (Turbopack and
# webpack alike). Use the official prebuilt web image instead: download its
# layers from GHCR, verify digests, and stage its standalone output.
$webTmp = Join-Path $root 'dist\webimage'; New-Item -ItemType Directory -Force $webTmp | Out-Null
$tok = (Invoke-RestMethod 'https://ghcr.io/token?service=ghcr.io&scope=repository:croffasia/itsaplan-web:pull').token
$hdr = @{ Authorization = "Bearer $tok"; Accept = 'application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json' }
$index = Invoke-RestMethod 'https://ghcr.io/v2/croffasia/itsaplan-web/manifests/latest' -Headers $hdr
$amd = $index.manifests | Where-Object { $_.platform.architecture -eq 'amd64' -and $_.platform.os -eq 'linux' } | Select-Object -First 1
if (-not $amd) { throw 'amd64 manifest not found in itsaplan-web index' }
Write-Host "web image manifest: $($amd.digest)"
$manifest = Invoke-RestMethod "https://ghcr.io/v2/croffasia/itsaplan-web/manifests/$($amd.digest)" -Headers $hdr
foreach ($layer in $manifest.layers) {
  $blob = Join-Path $webTmp 'layer.tar.gz'
  Invoke-WebRequest "https://ghcr.io/v2/croffasia/itsaplan-web/blobs/$($layer.digest)" -Headers @{ Authorization = "Bearer $tok" } -OutFile $blob
  $hash = 'sha256:' + (Get-FileHash $blob -Algorithm SHA256).Hash.ToLower()
  if ($hash -ne $layer.digest) { throw "layer digest mismatch: $hash vs $($layer.digest)" }
  tar.exe -xzf $blob -C $webTmp 2>$null
  Remove-Item $blob -Force
}
$serverJs = Get-ChildItem $webTmp -Recurse -Filter 'server.js' | Where-Object { $_.FullName -match 'apps[\\/]web[\\/]server\.js$' } | Select-Object -First 1
if (-not $serverJs) { throw 'apps/web/server.js not found in web image' }
$webRoot = Split-Path (Split-Path (Split-Path $serverJs.FullName -Parent) -Parent) -Parent
Write-Host "web standalone root: $webRoot"
$standalone = Join-Path $root 'apps\web\.next\standalone'
New-Item -ItemType Directory -Force $standalone | Out-Null
robocopy $webRoot $standalone /E /XD usr lib64 bin sbin etc var proc sys dev | Out-Null
if ($LASTEXITCODE -ge 8) { throw "web image robocopy failed $LASTEXITCODE" }
if (-not (Test-Path "$standalone\apps\web\server.js")) { throw 'standalone server.js missing after copy' }
Pop-Location
Write-Host '::endgroup::'

# 2) Stage app source + production node_modules. Bare /XD names match at any
# depth, so nested node_modules and apps\web\.next stay out of the stage copy
# (the standalone output is copied separately below).
robocopy $root $stage /E /XD .git dist node_modules .next charts docs /XF '*.md' 'web-build.log' | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy failed $LASTEXITCODE" }
Step 'stage production dependencies'
Push-Location $stage
bun install --frozen-lockfile --production; Check 'production bun install'
Pop-Location
Write-Host '::endgroup::'
# Web standalone (server.js + traced node_modules + static + public)
robocopy (Join-Path $root 'apps\web\.next\standalone') $stage /E | Out-Null
if ($LASTEXITCODE -ge 8) { throw "standalone robocopy failed $LASTEXITCODE" }
if (Test-Path (Join-Path $root 'apps\web\.next\static')) { robocopy (Join-Path $root 'apps\web\.next\static') (Join-Path $stage 'apps\web\.next\static') /E | Out-Null; if ($LASTEXITCODE -ge 8) { throw "static robocopy failed $LASTEXITCODE" } }
if (Test-Path (Join-Path $root 'apps\web\public')) { robocopy (Join-Path $root 'apps\web\public') (Join-Path $stage 'apps\web\public') /E | Out-Null; if ($LASTEXITCODE -ge 8) { throw "public robocopy failed $LASTEXITCODE" } }

# 3) Runtimes: bun.exe + node.exe
$tmp = Join-Path $root 'dist\tmp'; New-Item -ItemType Directory -Force $tmp, (Join-Path $stage 'runtime') | Out-Null
Fetch "https://github.com/oven-sh/bun/releases/download/bun-v$BunVersion/bun-windows-x64.zip" "$tmp\bun.zip"
Fetch "https://github.com/oven-sh/bun/releases/download/bun-v$BunVersion/SHASUMS256.txt" "$tmp\SHASUMS256.txt"
$expected = ((Get-Content "$tmp\SHASUMS256.txt" | Select-String 'bun-windows-x64.zip') -split '\s+')[0]
$actual = (Get-FileHash "$tmp\bun.zip" -Algorithm SHA256).Hash.ToLower()
if ($expected -ne $actual) { throw "bun checksum mismatch" }
Expand-Archive "$tmp\bun.zip" "$tmp\bun" -Force
Copy-Item "$tmp\bun\bun-windows-x64\bun.exe" "$stage\runtime\bun.exe"

Fetch "https://nodejs.org/dist/v$NodeVersion/node-v$NodeVersion-win-x64.zip" "$tmp\node.zip"
Fetch "https://nodejs.org/dist/v$NodeVersion/SHASUMS256.txt" "$tmp\node-SHASUMS256.txt"
$expected = ((Get-Content "$tmp\node-SHASUMS256.txt" | Select-String "node-v$NodeVersion-win-x64.zip") -split '\s+')[0]
$actual = (Get-FileHash "$tmp\node.zip" -Algorithm SHA256).Hash.ToLower()
if ($expected -ne $actual) { throw "node checksum mismatch" }
Expand-Archive "$tmp\node.zip" "$tmp\node" -Force
Copy-Item "$tmp\node\node-v$NodeVersion-win-x64\node.exe" "$stage\runtime\node.exe"

# 4) Embedded PostgreSQL binaries (EDB zip), trimmed.
Fetch "https://get.enterprisedb.com/postgresql/postgresql-$PgVersion-windows-x64-binaries.zip" "$tmp\pg.zip"
Write-Host "postgres zip sha256: $((Get-FileHash "$tmp\pg.zip" -Algorithm SHA256).Hash.ToLower())"
Expand-Archive "$tmp\pg.zip" "$tmp\pg" -Force
robocopy "$tmp\pg\pgsql" "$stage\postgres" /E /XD doc include pgAdmin* StackBuilder | Out-Null
if ($LASTEXITCODE -ge 8) { throw "postgres robocopy failed $LASTEXITCODE" }

# 5) Launcher shortcut script
@'
@echo off
title Itsaplan
"%~dp0runtime\bun.exe" run "%~dp0windows\launcher.ts"
pause
'@ | Set-Content "$stage\Itsaplan.bat" -Encoding ascii

Write-Host "staged: $stage"
Get-ChildItem $stage | Select-Object Name
