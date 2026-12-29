# flutter_app_updater

Shared Flutter updater package for multi-package apps (Android phone, Google TV, desktop/Flatpak) that checks **GitHub Releases** and an **auto-discovered LAN dev server** in parallel and installs whichever build is newer.

## Features
- Parallel GitHub Releases + LAN proxy (`/api/updates/latest`) checks with newest-wins skew guards.
- Passive UDP LAN discovery with directed subnet broadcast and `/24` unicast fallback (never mutates playback/proxy settings).
- Multi-package specs (`UpdatePackageSpec`) — single app (e.g. player client) or client + optional companion server APK.
- Strict APK download URL and redirect validation (HTTPS GitHub hosts only, matching proxy host/port + `/download/*.apk`), 250 MB cap, per-chunk timeouts, and atomic `.part` file replacement.
- Optional Flatpak mode with copyable one-line `flatpak install --user` command.
- TV-friendly dark dialog (`AppUpdatesDialog`) with zero URL inputs, zero track tabs, 2px white D-pad focus rings, and default focus on the primary update action.

## Usage
```yaml
dependencies:
  flutter_app_updater:
    git:
      url: https://github.com/danilovsergei/flutter-app-updater.git
      ref: v0.1.0
```
