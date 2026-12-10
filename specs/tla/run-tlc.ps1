<#
.SYNOPSIS
    Run TLC model checker against HiveMind OS TLA+ specifications.

.DESCRIPTION
    Checks all hardened specifications under specs\tla\ by default (expecting 0 errors).
    Pass -Mode current to run the current-implementation models and inspect counterexamples,
    or -Spec <Name> to run a single specification.

.EXAMPLE
    .\specs\tla\run-tlc.ps1
    .\specs\tla\run-tlc.ps1 -Spec WorkflowLifecycle -Mode current
    .\specs\tla\run-tlc.ps1 -JarPath C:\tools\tla2tools.jar
#>
[CmdletBinding()]
param(
    [ValidateSet("all", "WorkflowLifecycle", "TriggerDeduplication", "DataClassificationGate", "AgentSupervision")]
    [string]$Spec = "all",

    [ValidateSet("hardened", "current")]
    [string]$Mode = "hardened",

    [string]$JavaPath = "",

    [string]$JarPath = "",

    [switch]$DownloadJar
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$SpecDir = $PSScriptRoot
$AllSpecs = @(
    "WorkflowLifecycle",
    "TriggerDeduplication",
    "DataClassificationGate",
    "AgentSupervision"
)
$TargetSpecs = if ($Spec -eq "all") { $AllSpecs } else { @($Spec) }

# Locate Java
if (-not $JavaPath) {
    $cmd = Get-Command java -ErrorAction SilentlyContinue
    if ($cmd) {
        $JavaPath = $cmd.Source
    } elseif ($env:JAVA_HOME -and (Test-Path (Join-Path $env:JAVA_HOME "bin\java.exe"))) {
        $JavaPath = Join-Path $env:JAVA_HOME "bin\java.exe"
    } else {
        $jabbaJava = Get-ChildItem -Path (Join-Path $env:USERPROFILE ".jabba\jdk") -Filter "java.exe" -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
        if ($jabbaJava) {
            $JavaPath = $jabbaJava
        }
    }
}
if (-not $JavaPath -or -not (Test-Path $JavaPath)) {
    throw "Java 11+ not found. Put 'java' on PATH, set JAVA_HOME, or pass -JavaPath."
}

# Locate tla2tools.jar
if (-not $JarPath -and $env:TLA2TOOLS_JAR -and (Test-Path $env:TLA2TOOLS_JAR)) {
    $JarPath = $env:TLA2TOOLS_JAR
}
if (-not $JarPath) {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "tla-tools\tla2tools.jar"),
        (Join-Path $env:TEMP "tla2tools.jar")
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) {
            $JarPath = $c
            break
        }
    }
}
if (-not $JarPath) {
    $vsCodeJar = Get-ChildItem -Path (Join-Path $env:USERPROFILE ".vscode\extensions") -Filter "tla2tools.jar" -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty FullName
    if ($vsCodeJar) {
        $JarPath = $vsCodeJar
    }
}
if (-not $JarPath -and $DownloadJar) {
    $cacheDir = Join-Path $env:LOCALAPPDATA "tla-tools"
    New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
    $JarPath = Join-Path $cacheDir "tla2tools.jar"
    Write-Host "Downloading tla2tools.jar to $JarPath..."
    Invoke-WebRequest -Uri "https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar" -OutFile $JarPath
}
if (-not $JarPath -or -not (Test-Path $JarPath)) {
    throw "tla2tools.jar not found. Set TLA2TOOLS_JAR, pass -JarPath, or pass -DownloadJar."
}

$failed = @()
foreach ($name in $TargetSpecs) {
    $tlaFile = Join-Path $SpecDir "$name.tla"
    $cfgName = if ($Mode -eq "current") { "${name}_current.cfg" } else { "$name.cfg" }
    $cfgFile = Join-Path $SpecDir $cfgName
    $metaDir = Join-Path $env:TEMP "tlc-hivemind-$name-$Mode"

    Write-Host "=== TLC [$Mode] $name ===" -ForegroundColor Cyan
    & $JavaPath -XX:+UseParallelGC -cp $JarPath tlc2.TLC `
        -deadlock -noGenerateSpecTE -workers auto -cleanup `
        -metadir $metaDir -config $cfgFile $tlaFile
    if ($LASTEXITCODE -ne 0) {
        $failed += $name
    }
}

if ($failed.Count -gt 0) {
    Write-Host ""
    Write-Host "TLC reported violations in: $($failed -join ', ')" -ForegroundColor Yellow
    exit 1
}

Write-Host ""
Write-Host "All checked TLA+ specifications passed with 0 errors." -ForegroundColor Green
exit 0
