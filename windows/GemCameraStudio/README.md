# Gem Camera Studio for Windows

Native Windows companion for the **Gem Camera iOS app** in this repository.

It connects to the iPhone's TCP listener on port **48210** and implements the same
GEM1 framing, packet types, JSON control messages, and media-frame headers used by
`ios/GemCamera`.

## Features

- Connect to the Gem Camera iPhone app over the same Wi-Fi network.
- Read the phone's hello, capability manifest, state snapshot, and telemetry packets.
- Send camera selection, capture mode, resolution/FPS, H.264/HEVC bitrate, zoom,
  focus, exposure, white-balance, simulated-aperture, stabilization, torch, and
  iPhone-local-recording commands.
- Preview incoming H.264/HEVC video in an FFplay window.
- Record incoming video and PCM audio on the PC and mux to MP4 with FFmpeg.

## Build

```powershell
dotnet publish GemCameraStudio.csproj -c Release -r win-x64 --self-contained true
```

The CI workflow bundles FFmpeg's `ffplay.exe`, `ffmpeg.exe`, and required DLLs.

## Connect

1. Run Gem Camera on the iPhone and keep it in the foreground.
2. Put the Windows PC and iPhone on the same Wi-Fi network.
3. Enter the iPhone's local IP address in Gem Camera Studio.
4. Connect on TCP port 48210.

This is a companion application written for Gem Camera's protocol. An iOS IPA cannot
be converted into a Windows executable. No Gem Mirroring source or components are used.
