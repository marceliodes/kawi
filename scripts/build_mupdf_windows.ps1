# Builds MuPDF 1.24.10 + native/src/mupdf_bridge.c into
# native/prebuilt/windows/x64/mupdf.dll for Windows x64 (MSVC).
# Intended for execution inside an MSVC x64 Developer environment (e.g., ilammy/msvc-dev-cmd).

$ErrorActionPreference = "Stop"

$MuPdfVersion = "1.24.10"
$MuPdfUrl = "https://mupdf.com/downloads/archive/mupdf-$MuPdfVersion-source.tar.gz"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = (Resolve-Path (Join-Path $ScriptDir "..")).Path
$WorkDir = Join-Path $RepoRoot "build\mupdf-windows"
$SrcDir = Join-Path $WorkDir "mupdf-$MuPdfVersion-source"
$OutDir = Join-Path $RepoRoot "native\prebuilt\windows\x64"
$OutDll = Join-Path $OutDir "mupdf.dll"

New-Item -ItemType Directory -Force -Path $WorkDir, $OutDir | Out-Null

if (-not (Test-Path $SrcDir)) {
    $Tarball = Join-Path $WorkDir "mupdf-$MuPdfVersion-source.tar.gz"
    if (-not (Test-Path $Tarball)) {
        Write-Host "Downloading MuPDF $MuPdfVersion..."
        Invoke-WebRequest -Uri $MuPdfUrl -OutFile $Tarball
    }
    Write-Host "Extracting MuPDF $MuPdfVersion..."
    tar -xzf $Tarball -C $WorkDir
    if ($LASTEXITCODE -ne 0) { throw "Failed to extract $Tarball" }
}

$SlnPath = Join-Path $SrcDir "platform\win32\mupdf.sln"
if (-not (Test-Path $SlnPath)) {
    throw "MuPDF Visual Studio solution not found at $SlnPath"
}

Write-Host "Building MuPDF $MuPdfVersion static libraries (Release|x64)..."
msbuild $SlnPath `
    /t:libmupdf `
    /p:Configuration=Release `
    /p:Platform=x64 `
    /m `
    /nologo
if ($LASTEXITCODE -ne 0) { throw "msbuild failed for libmupdf" }

$LibOutDir = Join-Path $SrcDir "platform\win32\x64\Release"
$MuPdfLibs = Get-ChildItem -Path $LibOutDir -Filter "lib*.lib" | ForEach-Object { $_.FullName }
if (-not $MuPdfLibs -or $MuPdfLibs.Count -eq 0) {
    throw "No static libraries found in $LibOutDir"
}

Write-Host "Found MuPDF static libs:"
$MuPdfLibs | ForEach-Object { Write-Host "  $_" }

$BridgeSrc = Join-Path $RepoRoot "native\src\mupdf_bridge.c"
$RepoInclude = Join-Path $RepoRoot "native\include"
$MuPdfInclude = Join-Path $SrcDir "include"
$ObjFile = Join-Path $WorkDir "mupdf_bridge.obj"

Write-Host "Compiling and linking $OutDll..."
$ClArgs = @(
    "/nologo",
    "/LD",
    "/O2",
    "/MD",
    "/I$RepoInclude",
    "/I$MuPdfInclude",
    "/Fo$ObjFile",
    $BridgeSrc,
    "/Fe$OutDll",
    "/link"
) + $MuPdfLibs + @(
    "user32.lib",
    "gdi32.lib",
    "advapi32.lib",
    "comdlg32.lib",
    "shell32.lib"
)

& cl.exe @ClArgs
if ($LASTEXITCODE -ne 0) { throw "cl.exe failed to build $OutDll" }

if (-not (Test-Path $OutDll)) {
    throw "Expected output DLL not found at $OutDll"
}

$SizeMB = [math]::Round((Get-Item $OutDll).Length / 1MB, 2)
Write-Host "Built $OutDll ($SizeMB MB)"
