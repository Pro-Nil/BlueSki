# Builds Blueski for Windows into windows\dist.
#   .\build.ps1            build
#   .\build.ps1 -Install   build, copy to %LOCALAPPDATA%\Programs\Blueski and add a Start menu shortcut
#   .\build.ps1 -Uninstall remove the app and its shortcut. Settings and saved keys stay
#   .\build.ps1 -Package   build, then make a zip, checksums and, with a signing key, the signed update file
#   .\build.ps1 -Check     run the tests that need no window, account or microphone
param([switch]$Install, [switch]$Uninstall, [switch]$Package, [switch]$Check)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$tools = Join-Path $here '.tools'

$home_ = Join-Path $env:LOCALAPPDATA 'Programs\Blueski'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'Blueski.lnk'

function Assert-Closed {
    if (Get-Process blueski -ErrorAction SilentlyContinue | Where-Object Path -eq "$home_\blueski.exe") { throw 'Quit Blueski first, then run this again.' }
}
if ($Uninstall) {
    Assert-Closed
    # Only the files this script puts there, so nothing else in the folder is touched.
    'blueski.exe', 'blueski-mcp.exe' | ForEach-Object { Remove-Item (Join-Path $home_ $_) -ErrorAction SilentlyContinue }
    if ((Test-Path $home_) -and -not (Get-ChildItem $home_)) { Remove-Item $home_ }
    Remove-Item $shortcut -ErrorAction SilentlyContinue
    Write-Host 'Blueski was removed. Settings are still in %LOCALAPPDATA%\Blueski, and API keys in Windows Credential Manager.'
    return
}

function Assert-Exit($what) { if ($LASTEXITCODE -ne 0) { throw "$what failed." } }

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) { throw 'Install Rust first: https://rustup.rs' }

# Speech recognition is C++, so it needs CMake from the Visual Studio Build Tools.
if (-not (Get-Command cmake -ErrorAction SilentlyContinue)) {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $cmake = if (Test-Path $vswhere) { & $vswhere -products * -latest -find 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe' | Select-Object -First 1 }
    if (-not $cmake) { throw 'Install the Visual Studio Build Tools with "Desktop development with C++".' }
    $env:PATH = "$(Split-Path $cmake);$env:PATH"
}

# Generating its bindings needs libclang, which is only used while building.
if (-not $env:LIBCLANG_PATH) {
    $clang = Join-Path $tools 'clang\native'
    if (-not (Test-Path "$clang\libclang.dll")) {
        if (-not (Get-Command python -ErrorAction SilentlyContinue)) { throw 'Install Python, or set LIBCLANG_PATH to a folder that contains libclang.dll.' }
        python -m pip install --quiet --disable-pip-version-check --target $tools libclang
        Assert-Exit 'Fetching libclang'
    }
    $env:LIBCLANG_PATH = $clang
}

# The Microsoft linker cannot open very long paths, so build output goes somewhere short.
if (-not $env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR = Join-Path $env:LOCALAPPDATA 'Temp\bsk' }

& (Join-Path $here 'get-models.ps1')

# Cargo reads .cargo\config.toml only from the folder it runs in, and the speech engine's speed depends on it.
Push-Location $here
try {
    if ($Check) {
        cargo test --locked --lib
        Assert-Exit 'Testing Blueski'
        cargo test --locked --manifest-path ..\engine\Cargo.toml
        Assert-Exit 'Testing the MCP server'
        return
    }
    cargo build --release --locked --bin blueski
    Assert-Exit 'Building Blueski'
    if ($Package) { cargo build --release --locked --example sign_manifest; Assert-Exit 'Building the signing tool' }
} finally { Pop-Location }
cargo build --release --locked --manifest-path "$here\..\engine\Cargo.toml"
Assert-Exit 'Building the MCP server'

$dist = Join-Path $here 'dist'
New-Item -ItemType Directory -Force $dist | Out-Null
Copy-Item "$env:CARGO_TARGET_DIR\release\blueski.exe", "$env:CARGO_TARGET_DIR\release\blueski-mcp.exe" $dist -Force
Write-Host "Built $dist\blueski.exe"

if ($Package) {
    $version = [regex]::Match((Get-Content "$here\Cargo.toml" -Raw), '(?m)^version = "([^"]+)"').Groups[1].Value
    $zip = Join-Path $dist "Blueski-$version-Windows.zip"
    Copy-Item "$here\README.md", "$here\..\LICENSE" $dist -Force
    Compress-Archive -Force -DestinationPath $zip -Path "$dist\blueski.exe", "$dist\blueski-mcp.exe", "$dist\README.md", "$dist\LICENSE"
    $made = @($zip)
    if ($env:BLUESKI_UPDATE_PRIVKEY) {
        if (-not $env:BLUESKI_RELEASE_URL) { throw 'Set BLUESKI_RELEASE_URL to the https address the zip will have.' }
        $signed = Join-Path $dist 'update-manifest-windows.signed.json'
        & "$env:CARGO_TARGET_DIR\release\examples\sign_manifest.exe" $zip $version $env:BLUESKI_RELEASE_URL $signed "Blueski $version"
        Assert-Exit 'Signing the update file'
        $made += $signed
    }
    $made | ForEach-Object { "$((Get-FileHash $_ -Algorithm SHA256).Hash.ToLower())  $(Split-Path $_ -Leaf)" } | Set-Content -Encoding ascii (Join-Path $dist 'SHA256SUMS-Windows.txt')
    Write-Host "Packaged $zip"
}

if ($Install) {
    Assert-Closed
    New-Item -ItemType Directory -Force $home_ | Out-Null
    Copy-Item "$dist\blueski.exe", "$dist\blueski-mcp.exe" $home_ -Force
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
    $link.TargetPath = "$home_\blueski.exe"
    $link.Save()
    Write-Host "Installed to $home_. Find Blueski in the Start menu."
}
