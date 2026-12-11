# Windows Battle.net titles

Waypoint 0.6.0 includes Overwatch, Diablo IV and Diablo II: Resurrected as public
Preview profiles alongside Windows HotS. Availability is separate from full
gameplay qualification: the new profiles retain their Preview labels. Diablo
II: Resurrected is included without a real launch test. `WINDOWS_EXPERIMENTAL=1
scripts/bundle.sh` creates an isolated development app with a separate bundle
identifier and no public update feed; it is not required to enable these games.

| Product | Install uid | Web/registry codename | Graphics | Current minimum |
| --- | --- | --- | --- | --- |
| Heroes of the Storm (`hero`) | `heroes` | `Hero` | DXMT 0.80 | macOS 15, Apple silicon, Rosetta |
| Overwatch (`pro`) | `prometheus` | `Pro` | DX11 through D3DMetal 3.0 | macOS 26.5, Apple silicon, Rosetta |
| Diablo IV (`fenris`) | `fenris` | `Fen` | D3DMetal 3.0 | macOS 26.5, Apple silicon, Rosetta |
| Diablo II: Resurrected (`osi`) | `osi` | `OSI` | D3DMetal 3.0 | macOS 26.5, Apple silicon, Rosetta |

The new profiles' minimum is a conservative qualification target, not a claim that
the graphics component itself cannot run on earlier macOS. New profiles must
not inherit HotS's spoofed adapter IDs or 120 FPS cap. Overwatch disables D3D12
so the DX11 profile is explicit. Game compatibility is separate from creating
a D3D12 device; the latter alone does not qualify a title.

## Installation and ownership

Blizzard's current HTTPS product configurations supply Windows build paths,
language tags and CASC layout. The existing downloader and installer are used;
no Windows Battle.net client is required. `SPWin`/`TPWin` are Windows markers
in Overwatch's product configuration. The installer rejects a mixed platform
folder, and Windows-only profiles cannot be installed as native macOS games.
Public configuration snapshots are test fixtures, not replacement servers.

Each title has its own prefix under `Windows/<product>/prefix-v1`. The released
HotS path remains `Windows/Heroes/prefix-v1`; its component cache continues to
use `Runtimes/heroes-<manifest SHA>`. A global launch lease serializes Windows
games, including preparation and authentication. Owned process checks use the
Wine loader path, game directory and executable name. Recovery and cleanup
never target another app's bottle or a global wineserver.

Documents folders stay inside the prefix rather than linking to native game
settings. The game's own shipped C/C++ DLLs are copied into that prefix.
If Overwatch has no saved settings, Waypoint seeds borderless fullscreen before
launch. This also applies to existing prefixes without a settings file. It
avoids an exclusive-mode Retina desktop switch that left the window at half
the display dimensions. Existing settings are never replaced, and Waypoint
does not change the macOS display mode.
Direct SSO uses the normal native Waypoint account flow and a per-title
[stdin bridge](../windows-launch-options/README.md). No copied Battle.net
account databases or credentials from another Wine prefix are needed.

## Optional Apple graphics component

The app packages only a pinned manifest and the original license
text. On first use it presents the license in a native AppKit dialog. Acceptance
is keyed to the SHA-256 of the displayed bytes, which must match the downloaded
component's license. No Apple binaries are embedded in Waypoint or the existing
LGPL Wine runtime archive.

The downloader fetches the unmodified public
[Sikarugir Template 1.0.15 archive](https://github.com/Sikarugir-App/Wrapper/releases/download/v1.0/Template-1.0.15.tar.xz)
(87,477,092 bytes, SHA-256
`34273bcce885ce5a7fd6937af9ea344bb9961de7d55d6193f7413142e835c8c3`).
Only its `renderer/d3dmetal` subtree is extracted. Verification checks every
listed file, relative symlink, archive hash and size; extra code is rejected.
Apple's framework and `libd3dshared.dylib` must also pass strict `anchor apple`
signature verification. These checks authenticate the pinned contents and
Apple-signed native libraries; PE files are authenticated by the pinned hash.
The original license accompanies the extracted files. It is not replaced by
Waypoint's license. Upstream distribution changes require a reviewed update.

Wine searches its own Unix DLL directory before `WINEDLLPATH`. Consequently,
an environment override alone silently selects its bundled vkd3d. Waypoint
creates a complete private Wine engine copy, overlays the verified Apple
libraries in the expected relative layout and validates the complete tree.
This immutable copy is keyed to both component manifests. Shared HotS/DXMT
files remain intact. Damaged copies are repaired atomically. The original
Apple framework and its signature remain intact in the overlay.

The overlay also makes `WINEDLLPATH` unnecessary. This variable enables Wine's
renamed temporary loader links on macOS, placing the actual executable outside
the runtime cache. Leave it unset so lifecycle checks can identify the owned
engine by its loader path. The CX graphics path and Unix DLL links both resolve
to the same `lib/external/libd3dshared.dylib` inside the overlay.

Interrupted component acquisition cannot boot an empty prefix with the base
engine: the session commits its prepared component paths together. Experimental
bundles default to a separate identifier and no update feed, including signed
builds. The public release pipeline rejects experimental app bundles and checks
the title bridge, graphics descriptor and original license before publication.

## Optional Mach9 runtime (Experimental)

On Apple silicon Macs running macOS 26.4 or later, users can optionally opt into
the experimental [Mach9](https://github.com/athei/mach9) runtime during install,
per game from its **… → Windows Runtime** menu, or as the default Windows
runtime in **Settings → General**. The existing Wine runtime remains the default
while Mach9 gameplay compatibility is evaluated.

- **Pinned releases**: macOS 26.4–26.x uses Mach9 0.4.0 (`wine-v0.4.0-macos-arm64.tar.xz`,
  131,698,496 bytes); macOS 27.0+ uses Mach9 0.7.0 (`wine-v0.7.0-macos-arm64.tar.xz`,
  131,846,212 bytes). Both are verified by exact archive size, archive SHA-256,
  and canonical extracted tree digest (files, symlinks, and POSIX modes) before
  publication into `Runtimes/mach9-<version>`.
- **No Rosetta or Apple D3DMetal**: Mach9 runs Wine natively as arm64 with FEX
  emulating only x86/x64 game code. D3D10/11 run through ARM64X DXMT, and D3D12
  runs through vkd3d-proton on Mesa KosmicKrisp. Selecting Mach9 skips the Apple
  D3DMetal download and license prompt; switching back to Wine collects Apple's
  license before committing the change.
- **Separate prefix and local saves**: Each title keeps its Mach9 prefix at
  `Windows/<product>/prefix-mach9-v1`, separate from the default `prefix-v1`
  prefix, so switching runtimes never mixes D3DMetal DLLs or Wine versions and
  keeps local saves and settings (such as offline Diablo II characters) separate
  until you switch back. Mach9 prefixes preserve Mach9's ARM64X Wine builtins
  (`lib/wine/aarch64-windows/*.dll`) in `system32` and apply per-game rules via
  `WINE_COMPATDB` (hiding D3D12 for Overwatch to stay on DX11, disabling
  `nvapi64`/`nvngx` for D3D12/DX11 titles, and applying HotS's `DXMT_CONFIG`).
  Direct SSO uses the same per-title stdin bridge (`WAYPOINT-WINDOWS-2`), whose
  manifest declares supported titles (`["hero", "pro", "osi", "fenris"]`).

## Qualification evidence

On 2026-10-19 the production preparation path downloaded and verified the
component, prepared an isolated Diablo prefix and created a D3D12 feature-level
12.0 device through the private Metal engine. Reusing the verified cache also
succeeded. This is an infrastructure smoke test, not evidence of Diablo login,
license ownership, gameplay, performance or anti-cheat compatibility.

Later that day Diablo IV 3.2.3.73883 completed a full 171,154,757,479-byte
installation through the existing installer, including its storage verification
and finalization. An isolated test transport used curl for CDN transfers before
production installer finalization. Native Waypoint Play, its official web login
and the per-title SSO handoff opened the game through D3DMetal. The game reported
After Login and played its introductory cinematic; the tester confirmed entry.
That first login took about three minutes. Character gameplay, sustained frame
rate and purchased-account entitlement beyond that entry remain unqualified.
Diablo II: Resurrected has not had a real install/login/rendering test.

The first complete Overwatch installation (2.25.0.0.154088) and native Waypoint
sign-in succeeded, but the game process stalled before creating a window.
Direct launches reproduced the stall with MSync disabled, write-copy simulation
disabled, AVX advertisement disabled and a conventional C: path. A separate
Recall 1.4 engine with a fresh prefix also reproduced it. The cause remains
unconfirmed within DXMT. A controlled comparison in the same isolated prefix
showed D3DMetal DX11 opening a rendered window in about ten seconds. A subsequent
native Waypoint launch also rendered the game's SMS Protect requirement. The
account has not completed that requirement, so menu access, gameplay and
performance remain unqualified. Preview launches
now stay in Starting until an owned game window exists, and report a missing
window after 90 seconds while retaining process tracking to block duplicates.

With default exclusive display settings, that native launch switched the
3456×2234 Retina display from 1728×1117 points at 2x to 3456×2234 points at 1x,
while the game window retained 1728×1117 dimensions. Exiting restored 2x.
An isolated borderless launch kept 1728×1117 points at 2x throughout three
observations over 30 seconds; its window covered the display and its captured
image measured 3456×2234 pixels. Running production preparation against the
installed game's prefix seeded the same settings; a subsequent direct launch
also covered the display at 2x, rendering the in-game login screen. These checks
verify launch geometry, not gameplay or frame rate.

A held-device probe also confirmed the Apple framework and Unix library mapped
from the overlay. With `WINEDLLPATH` unset, a synthetic game-shaped probe was
visible to both the per-game and global owned-process guards. Source and fixes
were reviewed repeatedly with Claude Opus 5.5 at xhigh effort; default and
experimental tests, real DPAPI hand-offs and the device probe passed.

Unit tests cover public product profiles, platform separation, HotS environment
preservation, cross-title launch leases, bridge cache repair, graphics integrity,
offline reuse, license binding and Metal engine repair. The real legacy/v2 PE
bridge test covers DPAPI round trips with synthetic tickets and failed-launch
cleanup. Run it separately with an installed compatible Wine engine.

Useful primary references for launch identifiers:

- [Blizzard Overwatch launch log showing `-uid prometheus`](https://us.forums.blizzard.com/en/overwatch/t/game-wont-start-after-todays-patch-0xc000007b/935900/28)
- [Recall's documented macOS 26.5 minimum](https://github.com/AsherJN/recall#Get-started)
- [Battle.net GOG integration implementation](https://github.com/bartok765/galaxy_blizzard_plugin)

Keep account identifiers, tokens, private qualification logs and screenshots
out of the repository. A purchased Diablo IV license must be confirmed by the
game itself before reporting a successful licensed launch.
