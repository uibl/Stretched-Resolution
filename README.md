# Stretched Resolution

A Windows PowerShell script that lets you play at a stretched resolution (for example 1568x1080 on a 1920x1080 monitor) while keeping the native refresh rate, without creating custom resolutions by hand in NVIDIA Control Panel.

## Purpose

Some games look better or run better at a stretched resolution. Setting it up manually means creating custom resolutions in NVIDIA Control Panel, which is slow and can break after a driver update. This script automates the whole process.

The script makes the stretched resolution behave like a native resolution: Windows and games list it as a regular monitor mode, so you do not need custom resolutions in NVIDIA Control Panel.

## Features

- Treats the stretched resolution as a **native** resolution: an EDID override (similar to CRU) makes Windows and games list it as a normal monitor resolution, not as a custom or NVIDIA-created one.
- Removes the custom resolutions saved in NVIDIA Control Panel, including entries such as Ultra HD, HD and SD, so the stretched resolution is the only one added.
- Keeps the native refresh rate (for example 180 Hz).
- Optional game watcher: switches to the stretched resolution when a selected game starts and returns to native when it closes.
- Desktop ON / OFF shortcuts: switch the resolution manually whenever you want, with no watcher.
- Desktop launch shortcuts for detected games (Steam, Epic, Riot, GOG, Xbox, Roblox and others).
- Default mode: removes everything the setup changed and restores the original monitor settings.
- Asks you to confirm the new display settings. If you do not confirm within the countdown, the change is undone automatically.

## Requirements

- Windows 10 or 11.
- NVIDIA GPU with the 64-bit driver (`nvapi64.dll`).
- Administrator rights (the script asks for them automatically).
- For VALORANT and other Riot games: Riot Client installed.

## How to use

1. Right-click `StretchedResolution.ps1` and choose **Run with PowerShell**, or run it from an elevated PowerShell.
2. Choose **1. Stretched Resolution: Setup**.
3. Pick the resolution and the games, or press `0` for ON / OFF shortcuts only.
4. Confirm the screen within the countdown.
5. Use the desktop shortcuts, or let the watcher handle it.
6. When the setup finishes, it opens NVIDIA Control Panel. Set **Scaling: Full-screen**, **Perform scaling on: GPU**, tick **Override the scaling mode set by games and programs**, then click **Apply**.

**Important for VALORANT and other Riot games:** apply the stretched resolution first (use **Stretched ON** or the game shortcut) before launching the game. Otherwise the game may not pick up the stretched resolution correctly.

To undo everything, run the script again and choose **2. Stretched Resolution: Default**.

## Warnings

- The script disables monitors in Device Manager, writes a monitor EDID override, and restarts the NVIDIA driver. The screen goes black for a few seconds.
- A PC restart may be needed in some cases.
- **Not tested on laptops.** Laptops with a built-in display may behave differently.
- Test on a non-critical setup first. Use at your own risk.

## Files created

All files are stored in `C:\ProgramData\StretchedResolution\`: `config.json`, `display.cs`, `toggle.ps1`, `launch.ps1`, and `watcher.ps1` (only when a game watcher is used). Shortcuts are placed on the desktop.

## Troubleshooting

- **The resolution does not appear in Windows:** restart the PC, then run Setup again.
- **The screen stays black:** wait for the countdown to finish. If it does not recover, restart the PC; the saved desktop resolution returns.
- **A game does not switch:** make sure the game name is selected in Setup, then run Setup again.
- **VALORANT does not use the stretched resolution:** turn on **Stretched ON** first, then launch the game.

