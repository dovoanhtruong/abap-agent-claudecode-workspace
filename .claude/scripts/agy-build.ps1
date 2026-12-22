<#
.SYNOPSIS
  Windows PowerShell wrapper for .claude/scripts/agy-build.mjs.

.DESCRIPTION
  Delegates to the cross-platform Node.js generator (.claude/scripts/agy-build.mjs) so
  Windows, macOS, and Linux share one single implementation with zero drift.

.PARAMETER Check
  Verify only: exit 1 if .agents/ is stale vs .claude/ (no files written).
.PARAMETER NoMemory
  Skip the Claude auto-memory snapshot.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .claude/scripts/agy-build.ps1
#>
param([switch]$Check, [switch]$NoMemory)
$ErrorActionPreference = 'Stop'

$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) {
  Write-Error 'node is required to run .claude/scripts/agy-build.mjs (install Node.js and ensure it is on PATH).'
  exit 1
}

$argsList = @(Join-Path $PSScriptRoot 'agy-build.mjs')
if ($Check)    { $argsList += '--check' }
if ($NoMemory) { $argsList += '--no-memory' }

& $node.Source @argsList
exit $LASTEXITCODE
