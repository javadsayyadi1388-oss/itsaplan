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
Step 'build web'
$env:NEXT_TELEMETRY_DISABLED = '1'
# The web build is memory-heavy; low-memory mode (apps/web/next.config.ts) turns
# off the React compiler and parallel compiles so it fits the runner. Those
# knobs are webpack-only, and Next 16 builds with Turbopack by default, which
# ignores them and uses far more memory on Windows. Force webpack, run Next
# under Node directly (so NODE_OPTIONS applies and no bun shim is involved),
# and cap the heap below the runner's RAM so workers keep headroom.
$env:NEXT_LOW_MEMORY = '1'
$env:NODE_OPTIONS = '--max-old-space-size=6144'
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
if ($os) { Write-Host "free RAM: $([math]::Round($os.FreePhysicalMemory / 1MB, 1)) GB of $([math]::Round($os.TotalVisibleMemorySize / 1MB, 1)) GB" }
$node = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $node) { throw 'node.exe not found on PATH (windows-latest preinstalls it; add actions/setup-node to the workflow)' }
Write-Host "node: $node $(& $node --version)"
$nextBin = @("$root\apps\web\node_modules\next\dist\bin\next", "$root\node_modules\next\dist\bin\next") |
  Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $nextBin) { throw 'next/dist/bin/next not found after bun install' }
Push-Location apps\web
& $node $nextBin build --webpack *> "$root\web-build.log"
$code = $LASTEXITCODE
Get-Content "$root\web-build.log" -Tail 60
Pop-Location
if ($code -ne 0) { $tail = (Get-Content "$root\web-build.log" -Tail 15) -join ' | '; throw "web build failed $code :: $tail" }
if (-not (Test-Path "$root\apps\web\.next\standalone")) { throw 'web build reported success but .next\standalone is missing' }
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
