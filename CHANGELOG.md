Version 1.01 - TBD

What's new for version 1.01:

- New icon combining support for hyprland groups. SHA: TBD
- New hover effects SHA: TBD
- New placement support (auto, left, right, top, bottom) SHA: TBD
- Improved icon dialog. SHA: TBD

Bug fixes for version 1.01:

- Icons can now overflow scale outside of the panel without being clipped.
- Cava Process Leak fixed. SHA: TBD
- 1-second poll now runs one hyprctl clients -j instead of two. SHA: TBD
- clientsProbe no longer fails silently. SHA: TBD
- clientsProbe parses newline-safe JSON rows so multiline window titles/classes can't forge minimized or group state. SHA: TBD
- Minimized groups now show a single group icon instead of splitting back out into per-app icons. SHA: TBD
- Minimized apps and groups now restore to the workspace they were minimized from. SHA: TBD
- Extracted the inline atomic-write script into an auditable helper. SHA: TBD
- updateDockItems() is now debounced at 120ms for all burst sources. SHA: TBD
- Icon cache now invalidates on theme switch. SHA: TBD