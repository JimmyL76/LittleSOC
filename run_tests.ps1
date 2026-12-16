<#
.SYNOPSIS
    Batch-run LittleSOC SystemVerilog testbenches in Vivado XSim (no GUI).
.DESCRIPTION
    Compiles each test's sources with xvlog, elaborates with xelab, and runs with
    xsim -R. Each test builds in its own directory under -BuildRoot so tests can
    run in parallel without clobbering a shared xsim.dir.

    Sources come from three trees, named in the source map below with a prefix:
        soc:  this repository
        gpu:  the LittleGPU submodule
        cpu:  the LittleRISC-V submodule
    A test's top module name is identical to its testbench file name. Compile
    order is the order listed in the source map.

    Build output defaults to $env:TEMP\littlesoc_sim, outside OneDrive. Building
    under OneDrive can fail with "Could not remove the obj directory".

    Before each simulation the runner copies every Src\InitMem\*.mem into the
    test's build directory, so $readmemh("channel0.mem") style paths resolve. A
    test may also name a program image, which is copied in as instr.mem because
    the CPU's memory.sv opens that exact relative path.

    A test is classified from its log:
        PASS          ALL TESTS PASSED, no failed checks, no simulator Error/Fatal
        FAIL (n)      "n TESTS FAILED" printed by the testbench
        FAIL (sim)    xsim printed an Error: or Fatal: line (assertion, $error, $fatal)
        NO_SUMMARY    simulation ended with no summary line (hang, early $finish)
        COMPILE_FAIL  xvlog returned an error
        ELAB_FAIL     xelab returned an error
    The exit code is nonzero if any selected test is not PASS.

    PowerShell script execution may be disabled by policy. Run with:
        powershell -NoProfile -ExecutionPolicy Bypass -File .\run_tests.ps1 <args>
.PARAMETER Tests
    Test names to run. Omit (or pass 'all') to run every available test.
.PARAMETER Parallel
    Run the selected tests concurrently as background jobs. Aliases: -p, --parallel.
.PARAMETER List
    Print available test names and exit. Aliases: -l, --list.
.PARAMETER BuildRoot
    Directory for per-test build and log folders.
    Default: $env:TEMP\littlesoc_sim
.PARAMETER Quiet
    Write simulator output to each log only, not to the console.
.PARAMETER CpuRoot
    Use this directory instead of the LittleRISC-V submodule.
.PARAMETER GpuRoot
    Use this directory instead of the LittleGPU submodule.
.EXAMPLE
    .\run_tests.ps1 --list
    .\run_tests.ps1 tb_smoke
    .\run_tests.ps1 -Parallel -Quiet
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Tests,
    [Alias('p')]
    [switch]$Parallel,
    [Alias('l')]
    [switch]$List,
    [string]$BuildRoot,
    [switch]$Quiet,
    [string]$CpuRoot,
    [string]$GpuRoot
)

# --- Roots ------------------------------------------------------------------
# the submodules by default. -CpuRoot and -GpuRoot point at another checkout, for
# example the owning repository, so uncommitted changes there can be tested before
# a commit exists to pin
$roots = @{
    soc = $PSScriptRoot
    gpu = if ($GpuRoot) { $GpuRoot } else { Join-Path $PSScriptRoot 'LittleGPU' }
    cpu = if ($CpuRoot) { $CpuRoot } else { Join-Path $PSScriptRoot 'LittleRISC-V' }
}

# --- Source map -------------------------------------------------------------
# name -> Files (compile order) and optional Image (program image copied in as
# instr.mem). Add an entry when a test is written. An entry whose files do not
# exist yet is listed as planned and skipped, so entries can be added early.
$gpuCommon = 'gpu:Src/common.sv'
$gpuTbPkg  = 'gpu:Testbenches/tb_common.sv'
# whole LittleRISC-V design, in dependency order, as complete_risc_v instantiates it
$cpuRtl = @('clk_div.sv', 'REG.sv', 'memory.sv', 'mmio_controller.sv', 'uart.sv',
            'debug_controller.sv', 'io_controller.sv', 'risc_v.sv', 'complete_risc_v.sv') | ForEach-Object { "cpu:Src/$_" }

$testSpecs = [ordered]@{
    # runner and submodule-pin self-test, no DUT
    'tb_smoke' = @{
        Files = @($gpuCommon, $gpuTbPkg, 'soc:Testbenches/tb_smoke.sv')
    }
    # live in LittleRISC-V, which has no runner of its own
    'tb_mmio_decode' = @{
        Files = @('cpu:Src/mmio_controller.sv', 'cpu:Testbenches/tb_mmio_decode.sv')
    }
    'tb_cpu_mul' = @{
        Files = @($cpuRtl + 'cpu:Testbenches/tb_cpu_mul.sv')
    }
    'tb_cpu_x0' = @{
        Files = @($cpuRtl + 'cpu:Testbenches/tb_cpu_x0.sv')
    }
    # measurement #1. needs the image: cd Sw; make TARGET=gemm_cpu
    'tb_cpu_gemm' = @{
        Files = @($cpuRtl + 'soc:Testbenches/tb_cpu_gemm.sv')
        Image = 'soc:Sw/Build/gemm_cpu.mem'
    }
    # lives in LittleGPU, run here so one command covers the whole system
    'tb_axil_gpu_ctrl' = @{
        Files = @($gpuCommon, 'gpu:Src/axil_gpu_ctrl.sv', $gpuTbPkg,
                  'gpu:Testbenches/axil_checker.sv', 'gpu:Testbenches/tb_axil_gpu_ctrl.sv')
    }
}

function Resolve-SrcPath {
    param([string]$Token)
    if ($Token -match '^(soc|gpu|cpu):(.+)$') {
        return (Join-Path $roots[$Matches[1]] ($Matches[2] -replace '/', '\'))
    }
    throw "Bad source token '$Token' (expected soc:, gpu: or cpu: prefix)"
}

# --- Result classification --------------------------------------------------
# Text is the whole log. SimText is the xsim portion only, so a compile-time
# message that starts with ERROR: cannot be mistaken for a simulator failure.
function Get-TestStatus {
    param([string]$Text, [string]$SimText)
    if ($Text -match '(\d+) TESTS FAILED')      { return "FAIL ($($Matches[1]))" }
    if ($SimText -match '(?m)^(Error|Fatal):')  { return 'FAIL (sim)' }
    if ($Text -match 'ALL TESTS PASSED')        { return 'PASS' }
    return 'NO_SUMMARY'
}

# Allow dot-sourcing to load the functions above without running anything.
if ($MyInvocation.InvocationName -eq '.') { return }

# --- Normalize POSIX-style flags --------------------------------------------
$cleanTests = @()
foreach ($t in $Tests) {
    switch -Regex ($t) {
        '^(--parallel|-p)$' { $Parallel = $true; break }
        '^(--list|-l)$'     { $List = $true; break }
        default             { $cleanTests += $t }
    }
}
$Tests = $cleanTests
$ErrorActionPreference = 'Continue'

# --- Availability -----------------------------------------------------------
$available = [ordered]@{}
$planned   = @()
$notBuilt  = @{}
foreach ($name in $testSpecs.Keys) {
    $files = $testSpecs[$name].Files | ForEach-Object { Resolve-SrcPath $_ }
    $missing = $files | Where-Object { -not (Test-Path $_) }
    if ($missing) { $planned += $name; continue }
    # a test that runs a program needs its image built first, see Sw/makefile
    if ($testSpecs[$name].Image) {
        $img = Resolve-SrcPath $testSpecs[$name].Image
        if (-not (Test-Path $img)) { $notBuilt[$name] = $testSpecs[$name].Image; continue }
    }
    $available[$name] = $files
}

if ($List) {
    $available.Keys | Sort-Object
    if ($planned)  { Write-Host "(planned, sources not written yet: $($planned -join ', '))" -ForegroundColor DarkGray }
    if ($notBuilt.Count) { Write-Host "(program image not built yet, run make in Sw: $(($notBuilt.Keys | ForEach-Object { "$_ needs $($notBuilt[$_])" }) -join ', '))" -ForegroundColor DarkGray }
    return
}

# --- Resolve requested set --------------------------------------------------
if (-not $Tests -or $Tests -contains 'all') {
    $selected = @($available.Keys | Sort-Object)
} else {
    $selected = @()
    foreach ($t in $Tests) {
        if ($available.Contains($t))  { $selected += $t }
        elseif ($planned -contains $t) { Write-Warning "Test '$t' is planned but its source files do not exist yet" }
        elseif ($notBuilt.ContainsKey($t)) { Write-Warning "Test '$t' needs its program image $($notBuilt[$t]). Build it in WSL: cd Sw; make TARGET=$([System.IO.Path]::GetFileNameWithoutExtension($notBuilt[$t]))" }
        else                           { Write-Warning "Unknown test '$t' (use --list to see names)" }
    }
}
if (-not $selected) { Write-Error 'No runnable tests selected.'; exit 2 }

# --- Tools ------------------------------------------------------------------
if (-not (Get-Command xvlog -ErrorAction SilentlyContinue)) {
    $candidates = @(
        $env:VIVADO_BIN,
        'C:\AMDDesignTools\2025.2\Vivado\bin',
        'G:\Xilinx\2025.1\Vivado\bin',
        'C:\Xilinx\2025.1\Vivado\bin'
    ) | Where-Object { $_ }
    $vivado = $candidates | Where-Object { Test-Path (Join-Path $_ 'xvlog.bat') } | Select-Object -First 1
    if (-not $vivado) {
        Write-Error "xvlog not found. Set VIVADO_BIN or add Vivado's bin directory to PATH. Looked in: $($candidates -join ', ')"
        exit 2
    }
    $env:PATH = "$vivado;$env:PATH"
}

# --- Build root -------------------------------------------------------------
if (-not $BuildRoot) { $BuildRoot = Join-Path $env:TEMP 'littlesoc_sim' }
if ($env:OneDrive -and $BuildRoot.StartsWith($env:OneDrive, [StringComparison]::OrdinalIgnoreCase)) {
    Write-Warning "BuildRoot is inside OneDrive ($BuildRoot). xelab may fail with 'Could not remove the obj directory'."
}

# Data files every test gets: generated per-channel and expected-result images.
$dataFiles = @()
$initDir = Join-Path $roots.soc 'Src\InitMem'
if (Test-Path $initDir) { $dataFiles = @(Get-ChildItem $initDir -Filter *.mem | Select-Object -ExpandProperty FullName) }

# --- The work performed for a single test -----------------------------------
$runOne = {
    param($name, $files, $dataFiles, $image, $buildRoot, $quiet, $classifierSource)
    $work = Join-Path $buildRoot $name
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $log = Join-Path $work 'run.log'
    $simLog = Join-Path $work 'sim.log'
    Remove-Item $log, $simLog -ErrorAction SilentlyContinue
    . ([scriptblock]::Create($classifierSource))
    $ErrorActionPreference = 'Continue'

    foreach ($f in $dataFiles) { Copy-Item $f $work -Force }
    if ($image) { Copy-Item $image (Join-Path $work 'instr.mem') -Force }

    $emit = { param($line) if (-not $quiet) { Write-Host $line } }
    Push-Location $work
    try {
        & xvlog -sv @files 2>&1 | ForEach-Object { $_.ToString() } | Tee-Object -FilePath $log | ForEach-Object { & $emit $_ }
        if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Test=$name; Status='COMPILE_FAIL'; Log=$log } }

        & xelab $name -s "${name}_snap" 2>&1 | ForEach-Object { $_.ToString() } | Tee-Object -FilePath $log -Append | ForEach-Object { & $emit $_ }
        if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Test=$name; Status='ELAB_FAIL'; Log=$log } }

        & xsim "${name}_snap" -R 2>&1 | ForEach-Object { $_.ToString() } | Tee-Object -FilePath $simLog | ForEach-Object { & $emit $_ }
        Get-Content $simLog | Add-Content $log
        $status = Get-TestStatus -Text (Get-Content $log -Raw) -SimText (Get-Content $simLog -Raw)
        return [pscustomobject]@{ Test=$name; Status=$status; Log=$log }
    }
    finally { Pop-Location }
}

# The job runspace has no access to this script's functions, so pass the
# classifier's source text and re-create it there.
$classifierSource = (Get-Command Get-TestStatus).ScriptBlock.Ast.Extent.Text

# --- Dispatch ---------------------------------------------------------------
Write-Host "Running $($selected.Count) test(s): $($selected -join ', ')" -ForegroundColor Cyan
Write-Host "Build root: $BuildRoot" -ForegroundColor DarkGray
$specArgs = @{}
foreach ($name in $selected) {
    $image = $null
    if ($testSpecs[$name].Image) { $image = Resolve-SrcPath $testSpecs[$name].Image }
    $specArgs[$name] = @($name, $available[$name], $dataFiles, $image, $BuildRoot, [bool]$Quiet, $classifierSource)
}
$results = @()
if ($Parallel) {
    $jobs = foreach ($name in $selected) {
        Start-Job -ScriptBlock $runOne -ArgumentList $specArgs[$name]
    }
    $results = $jobs | Wait-Job | Receive-Job
    $jobs | Remove-Job
} else {
    foreach ($name in $selected) {
        Write-Host "  -> $name" -ForegroundColor DarkGray
        $oneArgs = $specArgs[$name]
        $results += & $runOne @oneArgs
    }
}

# --- Report -----------------------------------------------------------------
$results = @($results | Where-Object { $_ -and $_.PSObject.Properties['Status'] })
Write-Host "`n==================== RESULTS ====================" -ForegroundColor Cyan
$results | Sort-Object Test | ForEach-Object {
    $color = if ($_.Status -eq 'PASS') { 'Green' } else { 'Red' }
    Write-Host ('{0,-40} {1}' -f $_.Test, $_.Status) -ForegroundColor $color
}
Write-Host "=================================================" -ForegroundColor Cyan
Write-Host "Logs under: $BuildRoot\<test>\run.log"
$bad = @($results | Where-Object { $_.Status -ne 'PASS' })
if ($results.Count -ne $selected.Count -or $bad.Count -gt 0) { exit 1 } else { exit 0 }
