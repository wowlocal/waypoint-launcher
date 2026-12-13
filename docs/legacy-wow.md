# Older World of Warcraft releases for Windows

Waypoint runs five original Windows clients through Mach9 0.4.0. A located
folder is identified by `Wow.exe`'s exact PE file version, never by its folder
name, and each release gets the profile that measured best for it. Code:
`LegacyClient.swift` (identification), `LegacyRuntime.swift` (launch),
`LegacyServerSettings.swift` (Server Settings…).

## Profiles

| Release | Build (FileVersion) | Product code | Graphics | Launch arguments | Prefix | Realm list read by the client |
|---|---|---|---|---|---|---|
| 1.12.1 | 1.12.1.5875 | `waypoint-vanilla-5875` | Direct3D 9 → mtld3d | none | `prefix-vanilla-v1` | `realmlist.wtf` in the game folder, else `WTF/Config.wtf` |
| 2.4.3 | 2.4.3.8606 | `waypoint-tbc-8606` | Direct3D 9 → mtld3d | none | `prefix-burningCrusade-v1` | `realmlist.wtf` in the game folder, else `WTF/Config.wtf` |
| 3.3.5a | 3.3.5.12340 | `waypoint-wrath-12340` (unchanged) | Direct3D 9 → mtld3d | none | `prefix-v1` (unchanged) | `Data/<locale>/realmlist.wtf`, else `WTF/Config.wtf` |
| 4.3.4 | 4.3.4.15595 | `waypoint-cata-15595` | Direct3D 11 → DXMT | `-d3d11` | `prefix-cataclysm-v1` | `Data/<locale>/realmlist.wtf`, else `WTF/Config.wtf` |
| 5.4.8 | 5.4.8.18414 | `waypoint-mists-18414` | Direct3D 11 → DXMT | `-d3d11` | `prefix-mists-v1` | `WTF/Config.wtf` only |

Every release uses the environment Wrath already used:
`WINE_COMPATDB=exe=Wow.exe;d3d9=mtld3d`,
`MTLD3D_CONFIG=render.scale=1.0;present.maxFps=0;color.hdr.enable=false`,
`WINEDLLOVERRIDES=mscoree,mshtml=`, Retina mode on, and Mach9's defaults for
everything else (reduced x87 precision, msync, DXMT pacing). Prefixes and the
shared engine cache live in `~/Library/Application Support/Waypoint/Wrath/`,
named before the other releases were added so Wrath keeps its prefix. Only the
32-bit `Wow.exe` is run. Identification also requires a few base archives in
`Data` (see `Edition.archives`). `-d3d11` is passed only while `WTF/Config.wtf`
names no `gxApi`, so a graphics API the player chose is kept.

## Library, download and concurrency

- The located clients are listed in their own **Older World of Warcraft** group
  below Blizzard's games and Available Games, in release order. The group
  appears only once a client is located, holds only located clients, and can be
  collapsed. Each row is named after its release and shows its patch; its
  tooltip gives the build. The Dock and menu bar menus list them in their own
  section too.
- Locating, listing and Server Settings never download anything, and the app
  bundle carries no engine or game data (`WINDOWS_RUNTIME=none` is how the
  review bundle was built; legacy releases never use the bundled runtime).
- The first Play downloads Mach9 the way the Windows runtime is downloaded:
  `NetworkRetry`, `DownloadTransfer` with the shared bandwidth limiter, size and
  SHA-256 verification, extraction into a private staging folder, a tree digest,
  then an atomic install. The row shows the same "Preparing Windows version"
  progress. A verified engine is reused without a request.
- Concurrent first Plays of different releases join one engine download
  (`SharedPreparation`, keyed by cache, version and digest) and each row sees
  its progress. A Play that is cancelled stops waiting at once; the download
  finishes into the cache for the next Play. Another Waypoint process filling
  the same cache is waited for (a `flock` on it). Nothing else is serialized:
  each release has its own launch lease and prefix, so different releases
  start and run side by side, other downloads continue meanwhile, and Server
  Settings holds only its own release. A second start of the *same* release
  is refused with a message that names it.
- Before starting a release with none of its clients running (checked again
  right before), Waypoint stops a `wineserver` left in that release's prefix,
  for example after a force quit.
- A running client is matched to its release by its working folder; one whose
  folder no longer identifies (moved or replaced while running) counts as
  every release until it quits.

## Evidence

Measured on a Mac mini (M4 Pro, macOS 27) with Mach9 0.4.0 and mtld3d 0.15.5,
windowed 3200×1800, 4× MSAA, local test realms. FPS are 60-second windows with
the game window covered, as in the Wrath reference run. Full method and data:
the legacy benchmark report of 2026-12-13.

- **1.12.1 and 2.4.3:** the Wrath profile won. Raid-heavy scenario 124.6 FPS
  (1.12.1) and 113.3 FPS (2.4.3), p99 10–12 ms. Ten-minute stability runs held
  122–127 and 113–115 FPS without memory growth, crashes or error reports.
  `wined3d`, client OpenGL and full x87 precision were each 3–20× slower;
  `present.maxFrameLatency=1` was worse; `shader.asyncCompile=false` and
  `WINEMSYNC=0` made no difference.
- **4.3.4:** Direct3D 11 through DXMT with Mach9's default pacing runs at the
  panel rate (60.1 FPS, p99 18 ms on 60 Hz). Direct3D 9 through mtld3d ran
  60 FPS with p99 25 ms. Uncapped, Direct3D 11 held 120 FPS, p99 11 ms, across a
  ten-minute run. The 64-bit client, `WINEMSYNC=0` and full x87 precision
  changed nothing measurable.
- **5.4.8:** Direct3D 11 through DXMT with default pacing: 60 FPS, p99 18 ms on
  60 Hz (uncapped 110–112 FPS, p99 10 ms, stable for ten minutes). The 64-bit
  client had the same average but p99 14 ms; full x87 precision was 22 % slower.

### Not adopted

- **5.4.8 in Direct3D 9.** It measured about 193 FPS, but 5.4.8 recreates the
  Direct3D 9 device at desktop size with MSAA off, so it was never compared at
  matched settings. It stays a follow-up candidate.
- **2.4.3 `query.flushImmediate=false;query.eventImmediate=false`.** +1.6 % in
  one scenario, not reproduced in the quiet scene, and unstable on 1.12.1
  (100–125 FPS). Mach9's built-in WoW profile stays in effect.
- **Uncapped DXMT** (`d3d11.preferredMaxFrameRate=1000`). Used only to measure
  headroom; it presents faster than a window can show.

### Checked against the real clients for this integration

- **Graphics API.** Without `gxApi` in `Config.wtf`, 4.3.4 creates a Direct3D 9
  device (`CGxDeviceD3d`); with `-d3d11` it creates a Direct3D 11 device
  (`CGxDeviceD3d11`) and saves `gxApi "D3D11"` itself on exit. 5.4.8 uses
  Direct3D 11 either way.
- **Realm list.** Each client was given different loopback ports in its realm
  list files and asked to log in; the logon challenge (with the client's build)
  arrived at the file listed in the table above. 1.12.1, 2.4.3 and 4.3.4 copy
  the address they used back into `Config.wtf` on exit; 5.4.8 ignores
  `Data/<locale>/realmlist.wtf`.
- **Network.** The benchmark blocked outbound HTTP for the clients. Without that
  block, 5.4.8 still logged in and entered the world (6.4 s from Enter World), so
  Waypoint doesn't need it.
- **Identification.** All five benchmark executables are recognized as their
  release by the opt-in test
  `WAYPOINT_LEGACY_CLIENTS=<folder> swift test --filter realClients`.

## Executables tested

Waypoint never modifies a client's executable. These are the copies the
profiles were measured with:

| Release | File | SHA-256 | Provenance |
|---|---|---|---|
| 1.12.1.5875 | `WoW.exe` | `b4756d38ef207c02ed651f4952bd89a70b4857b73a33413339e1b285b28d2dc7` | archive.org enUS package; unsigned, as 1.12 shipped |
| 2.4.3.8606 | `Wow.exe` | `8f8d7f4cf3909e61fd34b09df9c9b56c21aec76a9ad1883353f1fa5d9b8411e2` | retail disc patched with Blizzard's patches; Authenticode digest matches |
| 3.3.5a.12340 | `Wow.exe` | `aa63a5750d60ef16746c686b3d5e26876d98953eab08b1c026cd0faf78e88cb8` | Wrath reference client; Authenticode digest matches |
| 4.3.4.15595 | `Wow.exe` (**patched**) | `2ff3bc97412e183ce8245fd024f61e69907393a201722751a53ccc618d13dc3b` | community copy `4bd9a2a9…3ede` (already failing Authenticode), then patched by TrinityCore's `connection_patcher` (realm RSA modulus, portal, Battle.net, signature checks) so it accepts the test realm's redirect |
| 4.3.4.15595 | `Wow-64.exe` (**patched**, not run by Waypoint) | `6ca07c509591335dd3e6b553c246d58b3af19eb1b5523c30f55e184a0cb0dc7d` | archive.org copy `0ea9cc04…192a` (fails Authenticode), patched the same way |
| 5.4.8.18414 | `Wow.exe` (**modified**) | `ce77fba5811e1bb4f393df7c095cc2751f8450b8b93b813729b5d2759196ab0f` | private-server package; 16–27 bytes differ from other copies (NOP'd call sites); fails Authenticode |
| 5.4.8.18414 | `Wow-stock.exe` (not run) | `36272495ea03ea81fc5c02d415a1aea06704f32fc2c8217f34700cbe52952103` | same package's "stock" copy; also fails Authenticode |

## Limits

- No unmodified retail 32-bit `Wow.exe` exists for 4.3.4 or 5.4.8 on the test
  Mac, so those profiles were measured with community-modified executables.
  Servers for these releases usually require such a patched client anyway;
  Waypoint accepts any `Wow.exe` with the exact build and doesn't check its
  signature.
- The 2.4.3 measurements used the base game patched to 2.4.3; adding the
  expansion archives to it crashed entering Outland (expected without the
  expansion installer's own patch chain). Waypoint doesn't require
  `expansion.MPQ`.
- Cross-release FPS comparisons aren't controlled: the Wrath reference ran on a
  5K display with the screen locked.
- One copy of each release is listed; locating a second copy of the same
  release keeps the first, as for other games.
- A client that hangs can only be quit with Activity Monitor; Waypoint has no
  Force Quit for it yet.
- mtld3d writes its shader cache and logs into the game folder.
