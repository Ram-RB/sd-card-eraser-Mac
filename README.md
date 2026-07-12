# SD Card Eraser for macOS

Native macOS batch-formatting utility for removable SD cards connected through USB hubs.

Supports up to 64 SD cards across four 16-port hubs, provided macOS detects every card as a separate external physical disk.

Each hub hardware path receives a persistent hub number, and its cards are displayed as Hub.Card (`1.1`–`1.16`, `2.1`–`2.16`, etc.). Keep every hub connected to the same physical USB port for stable numbering. The activity log includes both Hub.Card and macOS disk identifier when an operation succeeds or fails.

The device list scans once when the app opens. After inserting or removing cards, click **Refresh** to scan again; there is no automatic polling.

## Safety

- Only whole physical disks reported by macOS as external are displayed. This supports multi-slot readers that omit USB/removable flags.
- Internal and virtual disks are rejected again immediately before formatting.
- Every selected card is renamed using exactly the same chosen volume name (up to the FAT-compatible 11-character limit).
- Formatting is destructive and cannot be undone. Verify every disk and size before confirming.

## Build and run

```zsh
chmod +x build-app.sh
./build-app.sh
open "outputs/SD Card Eraser.app"
```

Choose ExFAT for broad compatibility and cards larger than 32 GB. FAT32 is useful for older devices. macOS may request permission to access removable volumes.

The app calls `/usr/sbin/diskutil eraseDisk` directly. For production deployment, sign and notarize it with an Apple Developer certificate.
