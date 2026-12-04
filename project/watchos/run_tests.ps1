$ErrorActionPreference = "Stop"
$base = Split-Path -Parent $MyInvocation.MyCommand.Path
$renderer = Join-Path $base "MinecraftPEWatch\Renderer"
$tests = Join-Path $base "tests"
$exe = Join-Path $tests "SoftwareRendererTests.exe"

python -m ziglang c++ -std=c++14 -O2 -Wall -Wextra -Wpedantic `
    -I $renderer `
    (Join-Path $renderer "WatchGLSoftware.cpp") `
    (Join-Path $tests "SoftwareRendererTests.cpp") `
    -o $exe
if ($LASTEXITCODE -ne 0) { throw "Renderer compilation failed" }
& $exe
if ($LASTEXITCODE -ne 0) { throw "Renderer tests failed" }

python (Join-Path $base "validate_watchos_project.py")
if ($LASTEXITCODE -ne 0) { throw "Project validation failed" }
