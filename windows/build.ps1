# Builds the all-in-one Windows bundle in dist\Itsaplan (run on windows-latest).
$ErrorActionPreference = 'Stop'
# Native commands are checked explicitly (Check / $LASTEXITCODE) so failures can
# surface their own log tail in an annotation instead of a generic exit message.
function Step($name) { Write-Host "::group::$name" }
function Check($name) { if ($LASTEXITCODE -ne 0) { throw "$name failed with exit code $LASTEXITCODE" } }
trap { $m = ($_.Exception.Message -replace '%','%25' -replace "`r",'%0D' -replace "`n",'%0A'); Write-Host "::error title=build.ps1 line $($_.InvocationInfo.ScriptLineNumber)::$m"; exit 1 }
$root = Split-Path $PSScriptRoot -Parent
$stage = Join-Path $root 'dist\Itsaplan'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage | Out-Null

# Pinned runtimes. Checksums verified against publisher checksum files where available.
$BunVersion = '1.4.4'
$NodeVersion = '24.24.0'
$PgVersion = '17.7-1'

function Fetch($url, $out) { Write-Host "download $url"; Invoke-WebRequest $url -OutFile $out }

# 1) Install deps and build the web app (standalone output).
Step 'install dependencies'
Push-Location $root
bun install --frozen-lockfile; Check 'bun install'
Write-Host '::endgroup::'
Step 'build web'
$env:NEXT_TELEMETRY_DISABLED = '1'
# The web build is memory-heavy; low-memory mode (apps/web/next.config.ts) turns
# off the React compiler and parallel compiles so it fits the runner.
$env:NEXT_LOW_MEMORY = '1'
$env:NODE_OPTIONS = '--max-old-space-size=8192'
Push-Location apps\web; bun run build *> "$root\web-build.log"; $code = $LASTEXITCODE; Get-Content "$root\web-build.log" -Tail 60; if ($code -ne 0) { $tail = (Get-Content "$root\web-build.log" -Tail 15) -join ' | '; throw "web build failed $code :: $tail" }; Pop-Location
Pop-Location
Write-Host '::endgroup::'

# 2) Stage app source + production node_modules.
$exclude = @('.git', 'dist', 'node_modules', '.next', 'charts', 'docs')
robocopy $root $stage /E /XD ($exclude | ForEach-Object { Join-Path $root $_ }) /XF '*.md' | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy failed $LASTEXITCODE" }
Step 'stage production dependencies'
Push-Location $stage
bun install --frozen-lockfile --production; Check 'production bun install'
Pop-Location
Write-Host '::endgroup::'
# Web standalone (server.js + traced node_modules + static + public)
robocopy (Join-Path $root 'apps\web\.next\standalone') $stage /E | Out-Null
if ($LASTEXITCODE -ge 8) { throw "standalone robocopy failed $LASTEXITCODE" }
robocopy (Join-Path $root 'apps\web\.next\static') (Join-Path $stage 'apps\web\.next\static') /E | Out-Null
if ($LASTEXITCODE -ge 8) { throw "static robocopy failed $LASTEXITCODE" }
robocopy (Join-Path $root 'apps\web\public') (Join-Path $stage 'apps\web\public') /E | Out-Null
if ($LASTEXITCODE -ge 8) { throw "public robocopy failed $LASTEXITCODE" }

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
