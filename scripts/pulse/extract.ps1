# Unpack a Pulse setup image into a directory.
#
# PulseSetup-<version>.exe is not an archive Scoop can open. It is the upstream
# bootstrapper followed by an xz stream and a 56-byte trailer: the magic
# "PULSEPK1", the payload offset, the payload size, and the sha256 of the
# stream. The stream decompresses to "PPKM", a 4-byte little-endian manifest
# length, the UTF-8 JSON manifest, then every file in manifest order.
#
# Only the file tree is taken. The upstream setup also installs under Program
# Files, writes HKLM and registers the PulseIndex service, none of which
# belongs to a Scoop install.
#
# The launcher refuses any path with a reparse-point ancestor, and Scoop builds
# its shortcuts after linking current, so the manifest declares the shortcut
# for Scoop's own uninstall cleanup and then post_install retargets it at the
# real version directory.

function Read-Le64([byte[]] $Bytes, [int] $Offset) {
    $value = [uint64]0
    for ($i = 7; $i -ge 0; $i--) {
        $value = ($value -shl 8) -bor $Bytes[$Offset + $i]
    }
    return $value
}

function Read-Le32([byte[]] $Bytes, [int] $Offset) {
    return [int]$Bytes[$Offset] -bor ([int]$Bytes[$Offset + 1] -shl 8) -bor
        ([int]$Bytes[$Offset + 2] -shl 16) -bor ([int]$Bytes[$Offset + 3] -shl 24)
}

function Get-Sha256Hex([byte[]] $Bytes, [int] $Offset, [int] $Count) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash($Bytes, $Offset, $Count) }
    finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($digest)).Replace('-', '').ToLower()
}

# End of the packed image. Authenticode signing appends its certificate table
# after the trailer, so a signed setup ends where that table starts.
function Get-SetupImageEnd([System.IO.Stream] $Stream, [long] $Size) {
    $reader = New-Object System.IO.BinaryReader($Stream)
    $Stream.Position = 0
    if ($reader.ReadUInt16() -ne 0x5a4d) { return $Size }
    $Stream.Position = 0x3c
    $peOffset = [long]$reader.ReadUInt32()
    if ($peOffset -le 0 -or $peOffset -ge $Size) { return $Size }
    $Stream.Position = $peOffset
    if ($reader.ReadUInt32() -ne 0x00004550) { return $Size }
    $Stream.Position = $peOffset + 24
    $magic = $reader.ReadUInt16()
    if ($magic -ne 0x20b -and $magic -ne 0x10b) { return $Size }
    $Stream.Position = $peOffset + 24 + $(if ($magic -eq 0x20b) { 112 } else { 96 }) + 4 * 8
    $certOffset = [long]$reader.ReadUInt32()
    $certSize = [long]$reader.ReadUInt32()
    if ($certOffset -gt 0 -and $certSize -gt 0 -and ($certOffset + $certSize) -eq $Size) { return $certOffset }
    return $Size
}

function Extract-PulseSetup([string] $Setup, [string] $Destination, [string] $Version) {
    if (!(Test-Path $Setup -PathType Leaf)) { abort "Pulse: setup image '$Setup' is missing." }
    $stream = [System.IO.File]::OpenRead($Setup)
    try {
        $size = $stream.Length
        if ($size -lt 56) { abort 'Pulse: the setup image carries no payload.' }
        $imageEnd = Get-SetupImageEnd $stream $size
        # The packer aligns the image to 8 bytes.
        $trailerAt = -1
        for ($pad = 0; $pad -lt 8 -and $trailerAt -lt 0 -and $imageEnd -ge 56 + $pad; $pad++) {
            $stream.Position = $imageEnd - 56 - $pad
            $head = New-Object byte[] 8
            if ($stream.Read($head, 0, 8) -ne 8) { break }
            if ([System.Text.Encoding]::ASCII.GetString($head) -eq 'PULSEPK1') { $trailerAt = $imageEnd - 56 - $pad }
        }
        if ($trailerAt -lt 0) { abort 'Pulse: the setup image has no payload trailer. Download it again.' }
        $stream.Position = $trailerAt
        $trailer = New-Object byte[] 56
        if ($stream.Read($trailer, 0, 56) -ne 56) { abort 'Pulse: cannot read the setup trailer.' }
        $payloadOffset = [long](Read-Le64 $trailer 8)
        $payloadSize = [long](Read-Le64 $trailer 16)
        $expected = ([System.BitConverter]::ToString($trailer, 24, 32)).Replace('-', '').ToLower()
        if ($payloadSize -le 0 -or ($payloadOffset + $payloadSize) -gt $trailerAt) {
            abort 'Pulse: the setup payload bounds are invalid.'
        }

        $payload = New-Object byte[] $payloadSize
        $stream.Position = $payloadOffset
        $filled = 0
        while ($filled -lt $payloadSize) {
            $read = $stream.Read($payload, $filled, $payloadSize - $filled)
            if ($read -le 0) { abort 'Pulse: the setup payload is truncated.' }
            $filled += $read
        }
        if ((Get-Sha256Hex $payload 0 $payloadSize) -ne $expected) {
            abort 'Pulse: the setup payload checksum does not match. Download it again.'
        }
    } finally {
        $stream.Dispose()
    }

    # The stream is xz with the BCJ x86 filter, which .NET cannot decode.
    $archive = Join-Path $Destination 'pulse-payload.xz'
    $raw = Join-Path $Destination 'pulse-payload.bin'
    [System.IO.File]::WriteAllBytes($archive, $payload)
    try {
        & (Get-HelperPath -Helper 7zip) x $archive "-o$Destination" -y | Out-Null
        if ($LASTEXITCODE -ne 0) { abort "Pulse: 7zip could not decompress the setup payload ($LASTEXITCODE)." }
    } finally {
        Remove-Item -Force $archive
    }
    Move-Item -Force (Join-Path $Destination 'pulse-payload') $raw

    $bytes = [System.IO.File]::ReadAllBytes($raw)
    try {
        if ($bytes.Length -lt 8 -or [System.Text.Encoding]::ASCII.GetString($bytes, 0, 4) -ne 'PPKM') {
            abort 'Pulse: the setup manifest is missing.'
        }
        $manifestLength = Read-Le32 $bytes 4
        if ($manifestLength -le 0 -or $manifestLength -gt 16MB -or (8 + $manifestLength) -gt $bytes.Length) {
            abort 'Pulse: the setup manifest size is invalid.'
        }
        $manifest = [System.Text.Encoding]::UTF8.GetString($bytes, 8, $manifestLength) | ConvertFrom-Json
        if ($manifest.version -ne $Version) {
            abort "Pulse: the setup image carries $($manifest.version), not $Version."
        }
        $at = 8 + $manifestLength
        foreach ($file in $manifest.files) {
            $relative = [string]$file.path
            if ($relative -match '^[\\/]' -or $relative -match '^[A-Za-z]:' -or $relative -match '(^|[\\/])\.\.([\\/]|$)') {
                abort "Pulse: the setup manifest names an unsafe path '$relative'."
            }
            $length = [int]$file.size
            if ($length -lt 0 -or ($at + $length) -gt $bytes.Length) { abort "Pulse: '$relative' is truncated." }
            if ((Get-Sha256Hex $bytes $at $length) -ne [string]$file.sha256) {
                abort "Pulse: '$relative' does not match the setup manifest."
            }
            $target = Join-Path $Destination ($relative -replace '/', '\')
            $parent = Split-Path -Parent $target
            if (!(Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            $out = [System.IO.File]::Create($target)
            try { $out.Write($bytes, $at, $length) } finally { $out.Dispose() }
            $at += $length
        }
        if ($at -ne $bytes.Length) { abort 'Pulse: the setup payload has trailing data.' }
    } finally {
        Remove-Item -Force $raw -ErrorAction SilentlyContinue
    }
}
