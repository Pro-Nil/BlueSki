# Fetches the on-device hand, face and sound recognition files into ui\vendor. Each one is pinned and checked.
$ErrorActionPreference = 'Stop'
$vendor = Join-Path $PSScriptRoot 'ui\vendor'
$cdn = 'https://cdn.jsdelivr.net/npm/@mediapipe'
$models = 'https://storage.googleapis.com/mediapipe-models'
# MediaPipe is made by Google and licensed under Apache-2.0.
$files = @(
    @{ name = 'vision_bundle.mjs'; url = "$cdn/tasks-vision@1.5.0/vision_bundle.mjs"; sha256 = '841243FAE6E875AABC14EE1578EDB8CA3EB718AAA2914685DEDB9AD198A5E43E' }
    @{ name = 'vision_wasm_internal.js'; url = "$cdn/tasks-vision@1.5.0/wasm/vision_wasm_internal.js"; sha256 = '67B4AD679449712B3711F2979A580F893980E05E6CCEC74C89149094387ED8B4' }
    @{ name = 'vision_wasm_internal.wasm'; url = "$cdn/tasks-vision@1.5.0/wasm/vision_wasm_internal.wasm"; sha256 = '19A52123F13011BC106556D5C40F5DEDA922E01220EBB9ACCA9B2C7292BD0122' }
    @{ name = 'audio_bundle.mjs'; url = "$cdn/tasks-audio@1.5.0/audio_bundle.mjs"; sha256 = '89E8706ED169753D0BF3AA21B368ED9AD617AA010B3ED73F6264AE97ECAEDA61' }
    @{ name = 'audio_wasm_internal.js'; url = "$cdn/tasks-audio@1.5.0/wasm/audio_wasm_internal.js"; sha256 = '5F5B88294E33EBB77780880E04921863FA8B5F0540FC7B4FED2E253A7D54CD03' }
    @{ name = 'audio_wasm_internal.wasm'; url = "$cdn/tasks-audio@1.5.0/wasm/audio_wasm_internal.wasm"; sha256 = 'B5FE7C323BCB6B4D647D1F74E068DD963B8237D76D82AC510A47A2B1889D5A44' }
    @{ name = 'hand_landmarker.task'; url = "$models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task"; sha256 = 'FBC2A30080C3C557093B5DDFC334698132EB341044CCEE322CCF8BCF3607CDE1' }
    @{ name = 'blaze_face_short_range.tflite'; url = "$models/face_detector/blaze_face_short_range/float16/1/blaze_face_short_range.tflite"; sha256 = 'B4578F35940BF5A1A655214A1CCE5CAB13EBA73C1297CD78E1A04C2380B0152F' }
    @{ name = 'yamnet.tflite'; url = "$models/audio_classifier/yamnet/float32/1/yamnet.tflite"; sha256 = '4D8B4A53282DC83EF04E3E7DBC4FBC98082E34E44ED798E16C3A0CDD4C584FAF' }
)
New-Item -ItemType Directory -Force -Path $vendor | Out-Null
foreach ($f in $files) {
    $to = Join-Path $vendor $f.name
    if ((Test-Path $to) -and (Get-FileHash $to -Algorithm SHA256).Hash -eq $f.sha256) { continue }
    Write-Host "Fetching $($f.name)"
    $part = "$to.part"
    [Net.ServicePointManager]::SecurityProtocol = 'Tls12'
    $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try { Invoke-WebRequest -UseBasicParsing -Uri $f.url -OutFile $part } finally { $ProgressPreference = $old }
    if ((Get-FileHash $part -Algorithm SHA256).Hash -ne $f.sha256) { Remove-Item $part; throw "$($f.name) didn't match its checksum, so it was not kept." }
    Move-Item -Force $part $to
}
