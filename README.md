# StatBar

A lightweight macOS menu bar system monitor (iStat Menus alternative for the essentials).
Single-file Swift/AppKit + SwiftUI app, compiled with `swiftc`, no dependencies, no root needed.

![StatBar menu bar item](docs/example.png)

## Shows in the menu bar (toggleable)

iStat-Menus-style two-row blocks: a label on the top row and the value on the bottom row
(labels 9pt semibold, values 11pt semibold, full strength) — `CPU 29%`, `GPU 67%`,
`CPU 86°`, `GPU 78°`, `FPS 144` (display refresh rate), `MEM 57%`, `SSD 82%` (used %),
plus a network pair with `↑` / `↓` arrows and the up/down rates (smaller fonts: 8pt arrows,
10pt numbers in medium weight, 10pt units).
Every block has a fixed width derived from a template string (`99%`, `99°`, `888.8M/s`) and
the number is split from its unit: the numeric part sits in a fixed field and the unit stays
at a fixed x, so changing numbers never move the unit or resize the menu bar item
(total width stays constant, 266pt). Blocks are left-aligned inside their slot; in the
network block the number is centred between the arrow and the unit.
(No FPS block — there is no cheap public source for it.) Disk free space is shown in the
click popover.

| Item | Source |
|------|--------|
| ↓ Download / ↑ Upload speed | `sysctl NET_RT_IFLIST2` 64-bit byte counters on `en*` interfaces |
| CPU usage | `host_processor_info` tick deltas (per core + total) |
| GPU usage | `IOAccelerator` → `PerformanceStatistics` → `Device Utilization %` |
| CPU temperature | SMC keys via IOKit `AppleSMC` (`Tc0a/Tc0b/Tc0x/Tc0z`, falls back to `Tp*`, `TC0P/TC0D`) |
| GPU temperature | private `IOHIDEventSystemClient` sensors (`GPU MTR Temp Sensor*`, page 0xff00 usage 5), SMC `Tg*` as fallback |
| FPS (display refresh rate) | `CVDisplayLink` vsync callback count (CoreVideo), sampled once per tick |
| Disk free | `statfs("/System/Volumes/Data")` |

The click-popover adds: network totals since launch, per-core CPU bars, GPU memory in use,
RAM used/total, battery temperature, disk usage bar, per-item menu bar toggles, refresh
interval (1s/2s/5s), and "Launch at login".

Right-click the menu bar item for a small menu (Show Stats / Refresh Settings / Quit).

## Build & install

```bash
./install.sh            # builds with swiftc, installs to /Applications/StatBar.app, opens it
./install.sh --no-open
```

Requires Xcode Command Line Tools (`swiftc`). The build is ad-hoc signed like HermesBar.

## Notes / limitations

- Temperature sensors differ across Apple Silicon generations **and** macOS versions.
  On the M1 Air (macOS 26) the classic `Tp01…Tp0T` keys are gone; cluster diodes
  `Tc0a/Tc0b/Tc0x/Tc0z` are used instead. GPU temperature is not available via SMC on
  this machine (`Tg*` keys read 0), so it comes from the private IOHID sensor API
  (`GPU MTR Temp Sensor1/4`, same route as exelban/stats); the SMC `Tg*` path remains
  as a fallback on other Macs. On Intel Macs the `TC0P/TC0D` fallback applies.
  A fresh IOHID client returns a stale `30.0` for the first few seconds — that value is
  discarded so the UI shows `—` instead of a wrong number.
- Network speed counts `en*` interfaces only (Wi-Fi, Ethernet, USB tethering), so VPN
  `utun` traffic is not double-counted. `getifaddrs`'s `if_data` counters are 32-bit and
  truncate on machines that have passed 4 GB; this app uses the 64-bit `if_data64` path.
- Disk sizes use decimal GB (like Finder); memory uses binary GiB.
- Test modes: `StatBar --dump` (prints samples to stdout) and `StatBar --selftest`
  (checks the status item frame + popover, then exits).
