# Gem Camera Studio for Windows

Native Windows companion for the **Gem Camera iOS app** in this repository.

It discovers Gem Camera via Bonjour/mDNS (`_gemcamera._tcp`) or connects manually over TCP port **48210**, speaking the exact same **GEM1** protocol, packet types, JSON control messages, and media headers implemented in `ios/GemCamera`.

## Features

- Automatic local-network discovery of Gem Camera (`_gemcamera._tcp.local.`) plus manual IP/port entry (including `127.0.0.1` for USB tunnels).
- Full GEM1 handshake, capability manifest parsing, monotonic `stateRevision` tracking, active heartbeat/RTT monitoring, and ACK-confirmed remote commands.
- Capability-gated remote camera controls: camera selection, Standard/Cinematic/Depth modes, camera-supported resolution and FPS lists (keeping `cinematicFps` separate), H.264/HEVC codec & bitrate, zoom, standard manual/tap focus & Cinematic tracking/fixed focus, exposure, white balance, Cinematic simulated aperture (explicitly distinguished from hardware-fixed optical aperture), format-supported stabilization modes, orientation, torch, microphone selection, keyframe recovery, and iPhone local recording.
- Bounded non-blocking live video preview via bundled `ffplay.exe` (video-only preview; audio is metered and recorded in PC MP4 captures).
- Bounded PC recording (video + PCM Float32LE audio, aligned on first IDR keyframe and PTS timestamps) muxed to MP4 when `ffmpeg.exe` is available.
- Missing optional FFplay/FFmpeg binaries never prevent the application from launching.

## Diagnostics

Startup and runtime logs are written to:

`%LOCALAPPDATA%\GemCameraStudio\studio.log` and `%LOCALAPPDATA%\GemCameraStudio\startup.log`

## Build

```powershell
dotnet publish GemCameraStudio.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true
```

The GitHub Actions workflow bundles FFmpeg's `ffplay.exe`, `ffmpeg.exe`, and required DLLs alongside `GemCameraStudio.exe`.
