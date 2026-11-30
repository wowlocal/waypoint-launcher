# Waypoint TODO

## Next

- [ ] Prototype ARM64 Wine for Windows Heroes of the Storm on macOS 27.
  - Start with Wine 11.23, FEX, and ARM64 DXMT. Verify that we can distribute
    the Wine loader with Developer ID signing and Apple's cross-architecture
    entitlement and provisioning profile.
  - Reuse an existing HotS installation with a separate Wine prefix. On a
    Mac without Rosetta, complete Waypoint sign-in and play a match. Compare
    launch time and frame pacing with the current runtime.
  - Keep the current Wine runtime as the production default during testing
    and retain it for HotS on macOS 15 and 26. Qualify Overwatch and both
    Diablo titles separately with an ARM64-compatible graphics backend.

Apple is limiting Rosetta to certain older games starting with macOS 28.
[Apple's Rosetta timeline](https://support.apple.com/en-us/102527)

[Wine 11.23 release notes](https://www.winehq.org/news/2026112701) ·
[CodeWeavers' ARM64 preview](https://www.codeweavers.com/blog/mjohnson/2026/7/31/crossover-preview-the-right-to-bear-arm64-on-mac) ·
[Waypoint's Windows profiles](tools/wine-runtime/WINDOWS-TITLES.md)
