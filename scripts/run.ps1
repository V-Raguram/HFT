# Compile + simulate one testbench with Icarus Verilog.
# Usage:  .\scripts\run.ps1 -Top tb_eth_mac_rx
param(
    [string]$Top = "tb_eth_mac_rx"
)

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

New-Item -ItemType Directory -Force "$root\sim" | Out-Null

# Icarus on Windows prefers repo-relative paths.
# Packages must be compiled before their importers -> hft_pkg goes first.
$rtl = @("rtl/hft_pkg.sv") + @(Get-ChildItem "rtl\*.sv" |
        Where-Object { $_.Name -ne "hft_pkg.sv" } |
        ForEach-Object { "rtl/$($_.Name)" })
$tb  = "tb/$Top.sv"

if (-not (Test-Path $tb)) {
    Write-Host "Testbench not found: $tb" -ForegroundColor Red
    exit 1
}

iverilog -g2012 -o "sim/$Top.vvp" -s $Top $rtl $tb
if ($LASTEXITCODE -ne 0) {
    Write-Host "COMPILE FAILED" -ForegroundColor Red
    exit 1
}

vvp "sim/$Top.vvp"
Write-Host ""
Write-Host "Waves: gtkwave sim\$Top.vcd" -ForegroundColor Cyan
