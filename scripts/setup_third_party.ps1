[CmdletBinding()]
param(
    [switch]$Force
)

$ErrorActionPreference = "Stop"

function Write-Info {
    param([string]$Message)
    Write-Host "[setup] $Message"
}

function Resolve-FileName {
    param([string]$Url)
    $clean = ($Url -split '\?')[0]
    return [System.IO.Path]::GetFileName($clean)
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$thirdParty = Join-Path $repoRoot "third_party"
$binDir = Join-Path $repoRoot "src\backend\services\processing\layers\02-watermarking\confusion-matrix-layer\binaries"
$libtorchDir = Join-Path $thirdParty "libtorch"
$libtorchSentinel = Join-Path $libtorchDir "lib\torch_cpu.dll"
$pdfiumSentinel = Join-Path $binDir "pdfium.dll"
$pdfiumWorkDir = Join-Path $thirdParty "pdfium-windows"

New-Item -ItemType Directory -Force -Path $thirdParty | Out-Null
New-Item -ItemType Directory -Force -Path $binDir | Out-Null

# These must match the crates in confusion-matrix-layer/rust/Cargo.lock.
$libtorchVersion = "2.16"
$pdfiumBuild = "8179"

$defaultLibTorchUrl = "https://download.pytorch.org/libtorch/cpu/libtorch-win-shared-with-deps-2.16.0%2Bcpu.zip"
$defaultPdfiumUrl = "https://github.com/bblanchon/pdfium-binaries/releases/download/chromium/8179/pdfium-win-x64.tgz"

$libtorchUrl = if ($env:LIBTORCH_URL) { $env:LIBTORCH_URL } else { $defaultLibTorchUrl }
$pdfiumUrl = if ($env:PDFIUM_URL) { $env:PDFIUM_URL } else { $defaultPdfiumUrl }
$libtorchArchive = Join-Path $thirdParty (Resolve-FileName $libtorchUrl)
$pdfiumArchive = Join-Path $thirdParty (Resolve-FileName $pdfiumUrl)

function Download-File {
    param(
        [string]$Url,
        [string]$Destination,
        [bool]$Redownload
    )

    if (-not $Redownload -and (Test-Path $Destination)) {
        Write-Info "Using cached $(Split-Path $Destination -Leaf)"
        return
    }

    Write-Info "Downloading $(Split-Path $Destination -Leaf)"
    $temp = "$Destination.partial"
    Remove-Item -Force $temp -ErrorAction SilentlyContinue
    Invoke-WebRequest -Uri $Url -OutFile $temp
    Move-Item -Force $temp $Destination
}

function Verify-Checksum {
    param(
        [string]$FilePath,
        [string]$Expected
    )

    if (-not $Expected) {
        return
    }

    $actual = (Get-FileHash -Algorithm SHA256 -Path $FilePath).Hash.ToLower()
    if ($actual -ne $Expected.ToLower()) {
        throw "Checksum mismatch for $FilePath.`nExpected: $Expected`nActual:   $actual"
    }
}

# Both archives record their version. Nothing is returned when the record is missing, as it can be in
# a custom build, and that copy is then kept.
function Get-LibTorchVersion {
    $file = Join-Path $libtorchDir "build-version"
    if (Test-Path $file) {
        return (Get-Content -Raw $file).Trim()
    }
}

function Get-PdfiumBuild {
    $file = Join-Path $pdfiumWorkDir "VERSION"
    if (Test-Path $file) {
        $line = Get-Content $file | Where-Object { $_ -match '^BUILD=' } | Select-Object -First 1
        if ($line) { return ($line -replace '^BUILD=', '').Trim() }
    }
}

function Install-LibTorch {
    $redownload = $Force.IsPresent
    if (-not $redownload -and (Test-Path $libtorchSentinel)) {
        $installed = Get-LibTorchVersion
        if (-not $installed -or $installed -eq $libtorchVersion -or $installed.StartsWith("$libtorchVersion.")) {
            Write-Info "libtorch $installed already installed at $libtorchDir"
            return
        }
        Write-Info "Replacing libtorch $installed, because the Rust layer needs $libtorchVersion"
        $redownload = $true
    }

    Download-File -Url $libtorchUrl -Destination $libtorchArchive -Redownload $redownload
    Verify-Checksum -FilePath $libtorchArchive -Expected $env:LIBTORCH_SHA256

    Write-Info "Extracting libtorch..."
    Remove-Item -Recurse -Force $libtorchDir -ErrorAction SilentlyContinue
    Expand-Archive -Path $libtorchArchive -DestinationPath $thirdParty -Force
}

function Install-Pdfium {
    $redownload = $Force.IsPresent
    if (-not $redownload) {
        $installed = Get-PdfiumBuild
        # A custom PDFIUM_URL may point at any build, so only the default one is checked.
        if ($installed -and $installed -ne $pdfiumBuild -and $pdfiumUrl -eq $defaultPdfiumUrl) {
            Write-Info "Replacing Pdfium $installed, because the Rust layer needs $pdfiumBuild"
            # The archive has the same name in every release, so a cached one is out of date too.
            $redownload = $true
        } elseif (Test-Path $pdfiumSentinel) {
            Write-Info "Pdfium $installed already available at $pdfiumSentinel"
            return
        }
    }

    if (-not (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
        throw "tar.exe is required to extract pdfium-win-x64.tgz. Install the Windows tar utility (Windows 10+ includes it)."
    }

    Download-File -Url $pdfiumUrl -Destination $pdfiumArchive -Redownload $redownload
    Verify-Checksum -FilePath $pdfiumArchive -Expected $env:PDFIUM_SHA256

    Write-Info "Extracting Pdfium..."
    Remove-Item -Recurse -Force $pdfiumWorkDir -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $pdfiumWorkDir | Out-Null
    tar -xzf $pdfiumArchive -C $pdfiumWorkDir

    $dllPath = Join-Path $pdfiumWorkDir "bin\\pdfium.dll"
    if (-not (Test-Path $dllPath)) {
        throw "Pdfium archive did not contain pdfium.dll at $dllPath"
    }

    Copy-Item -Path $dllPath -Destination $pdfiumSentinel -Force
    Write-Info "Pdfium library placed at $pdfiumSentinel"
}

Install-LibTorch
Install-Pdfium

Write-Info "Native dependencies ready."
Write-Info "Set LIBTORCH=$libtorchDir (e.g. in .env) so the Rust layer can locate libtorch."
