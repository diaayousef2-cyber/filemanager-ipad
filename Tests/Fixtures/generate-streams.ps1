$ErrorActionPreference = 'Stop'
$base = Join-Path (Get-Location) '.test-results/media-hls-fixtures'
$clear = Join-Path $base 'clear'
$aes = Join-Path $base 'aes'
$fmp4 = Join-Path $base 'fmp4'
New-Item -ItemType Directory -Force -Path $clear, $aes, $fmp4 | Out-Null

$keyPath = Join-Path $aes 'key.bin'
[byte[]]$keyBytes = 0..15
[System.IO.File]::WriteAllBytes($keyPath, $keyBytes)
$keyInfo = [System.IO.Path]::GetTempFileName()
$keyInfoText = 'key.bin' + [char]10 + $keyPath + [char]10
[System.IO.File]::WriteAllText($keyInfo, $keyInfoText, [System.Text.Encoding]::ASCII)

$encode = @(
  '-hide_banner', '-loglevel', 'error', '-y',
  '-f', 'lavfi', '-i', 'testsrc2=size=96x64:rate=12:duration=4',
  '-f', 'lavfi', '-i', 'sine=frequency=880:sample_rate=22050:duration=4',
  '-t', '4', '-map', '0:v:0', '-map', '1:a:0',
  '-c:v', 'libx264', '-preset', 'ultrafast', '-tune', 'zerolatency',
  '-pix_fmt', 'yuv420p', '-profile:v', 'baseline',
  '-b:v', '16k', '-maxrate', '24k', '-bufsize', '48k',
  '-g', '24', '-keyint_min', '24', '-sc_threshold', '0',
  '-c:a', 'aac', '-b:a', '16k', '-ac', '1', '-ar', '22050'
)

try {
  $referenceArgs = $encode + @('-movflags', '+faststart', (Join-Path $base 'reference.mp4'))
  & ffmpeg @referenceArgs
  if ($LASTEXITCODE -ne 0) { throw "reference MP4 ffmpeg failed with exit code $LASTEXITCODE" }

  $common = $encode + @('-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_flags', 'independent_segments')

  $clearArgs = $common + @(
    '-hls_segment_type', 'mpegts',
    '-hls_segment_filename', (Join-Path $clear 'seg%03d.ts'),
    (Join-Path $clear 'index.m3u8')
  )
  & ffmpeg @clearArgs
  if ($LASTEXITCODE -ne 0) { throw "clear ffmpeg failed with exit code $LASTEXITCODE" }

  $aesArgs = $common + @(
    '-hls_segment_type', 'mpegts',
    '-hls_key_info_file', $keyInfo,
    '-hls_segment_filename', (Join-Path $aes 'seg%03d.ts'),
    (Join-Path $aes 'index.m3u8')
  )
  & ffmpeg @aesArgs
  if ($LASTEXITCODE -ne 0) { throw "AES-128 ffmpeg failed with exit code $LASTEXITCODE" }

  Push-Location $fmp4
  try {
    $fmp4Args = $common + @(
      '-hls_segment_type', 'fmp4',
      '-hls_fmp4_init_filename', 'init.mp4',
      '-hls_segment_filename', 'seg%03d.m4s',
      'index.m3u8'
    )
    & ffmpeg @fmp4Args
    if ($LASTEXITCODE -ne 0) { throw "fMP4 ffmpeg failed with exit code $LASTEXITCODE" }
  }
  finally {
    Pop-Location
  }
}
finally {
  Remove-Item -LiteralPath $keyInfo -Force -ErrorAction SilentlyContinue
}
