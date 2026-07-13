# SD Card Eraser for macOS

Native macOS batch-formatting utility for removable SD cards connected through USB hubs.

Supports up to 64 SD cards across four 16-port hubs, provided macOS detects every card as a separate external physical disk.

Each physical reader path receives one persistent slot from 1–64, displayed as Hub.Card (`1.1`–`1.16`, `2.1`–`2.16`, etc.). Missing cards leave gaps and never renumber the other detected cards. Keep every hub connected to the same physical USB port for stable numbering. The activity log includes both Hub.Card and macOS disk identifier when an operation succeeds or fails.

The fixed 64-slot board uses no color for an empty slot, orange for detected/formatting, green for complete, and red for failure. Manual mode refreshes only when requested. After the user explicitly arms Automatic Mode, the app scans every three seconds and automatically formats detected mapped cards.

All 64 slots, card names, and statuses are displayed together in a non-scrolling 4×16 dashboard.

## Port calibration

Click **Calibrate Ports**. Insert a card in physical port 1.1, wait for automatic detection, then click **Lock This Card**. Insert the next card in physical port 1.2 and lock it; continue sequentially through the required ports. Click **Finish Calibration** once all connected reader ports are locked. Only calibrated slots are eligible for Automatic Mode.

Finishing calibration locks the mapping for the current app session. Refreshes and random card replacements cannot change it. Close the app or confirm **Reset Calibration** to begin a new mapping.

The app traverses the native IOKit registry from each BSD disk to its parent USB reader and includes the stable USB `locationID` in calibration. This distinguishes physical sub-ports even when every reader reports the same product name and serial number. Replacements reconnect to the calibrated Hub.Card through the physical USB location rather than temporary `diskN` identifiers.

Automatic Mode scans once per second. If several ports are vacant and one replacement is inserted, it remains unassigned instead of being placed in the wrong slot; click the correct empty Hub.Card tile to bind it. Completed slots are tracked independently and are not formatted again until a removal is observed and a replacement is assigned.

Automatic Mode uses an independent job per calibrated slot. Scanning continues while other cards are formatting, so replacing a completed card can start a new job without waiting for the rest of the batch.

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
