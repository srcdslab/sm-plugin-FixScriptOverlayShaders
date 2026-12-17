# FixScriptOverlayShaders

Stops the white screen on Counter-Strike: Source maps that put a screen overlay built on a shader
shipped in the map, since client build 11345315 (2026-12-15): script overlays
(`SetScriptOverlayMaterial`), `r_screenoverlay` sent through `point_clientcommand`, and
`env_screenoverlay`. Linux servers (x86_64 and i386).

## The problem

Maps can ship compiled shaders (`shaders/fxc/*.vcs`) in their pakfile and use them through
`screenspace_general` materials (`$pixshader`, `$vertexshader`). `ze_collective_css7` does it for its
map preview overlay: every player gets `luffaren/no_map_overlay` (or a `mapimages/*` picture), a
`screenspace_general` material whose pixel shader `mapimage_shader_ps20b` is in the BSP.

The client update of 2026-12-15 no longer loads shaders from the map: `shaderapidx9.dll` now opens
`shaders\fxc\<name>.vcs` with a new filesystem flag, and the client console prints

```
Couldn't load pixel shader mapimage_shader_ps20b
```

A `screenspace_general` material without its shader draws the whole screen white. The `.vcs` cannot
be sent through FastDL either: `.vcs` is on the client's download blocklist (with `.nut`, `.lua`,
`vscripts/`...). No server-side change can bring the effect back; only the white screen can go.

Map authors fix it in the map with `self.SetScriptOverlayMaterial(null)`. This plugin does the same for
every map, without editing them.

## The fix

Every overlay goes through the same check: the plugin opens `materials/<name>.vmt` through the game
filesystem (the map pakfile included), follows `patch` materials to their `include`, and flags the
material when `$pixshader` or `$vertexshader` names a shader found in the map (`shaders/fxc`,
`shaders/psh` or `shaders/vsh` under the `BSP` search path). A `_ps20` pixel shader also counts when
the map ships its `_ps20b` build: `screenspace_general` swaps `_ps20` for `_ps20b` on every current
client, and maps such as ze_lotr_middle_earth_b7 only ship the `_ps20b` file. Materials on stock shaders
(`UnlitGeneric`, `Refract`, ...) are left alone. The verdict is cached per material and reset on every
map start. Each flagged material is logged once per map:

```
[FixScriptOverlayShaders.smx] Clearing screen overlay "luffaren/no_map_overlay": its shader "mapimage_shader_ps20b" ships in the map and CS:S clients no longer load map shaders (white screen).
```

The three ways a map puts an overlay on screen:

- **Script overlays.** Post-detours on `CBasePlayer::SetScriptOverlayMaterial` (VScript) and
  `CBasePlayer::InputSetScriptOverlayMaterial` (the `SetScriptOverlayMaterial` input, which inlines the
  former). Right after a new overlay is written, a flagged `m_szScriptOverlayMaterial` is cleared, in the
  same tick, before any snapshot is sent: the client never receives it.
- **`point_clientcommand`.** Pre-detour on `CPointClientCommand::InputCommand`. When the command line
  holds an `r_screenoverlay` (case ignored), it is split on `;` and new lines outside quotes, like the
  client does. A flagged `r_screenoverlay <material>` becomes `r_screenoverlay off`, and the commands are
  sent to the activator one by one with `ClientCommand`. Lines without a flagged overlay, lines too long
  for `ClientCommand` (254 bytes per command, 16 commands) and bots are left to the engine.
- **`env_screenoverlay`.** Pre-detours on `CEnvScreenOverlay::InputStartOverlay` and
  `InputSwitchOverlay`. Flagged names (`OverlayName1` to `OverlayName10`) are emptied before the
  entity starts or switches. The client stops a sequence at an empty name, so the overlays after a
  flagged one in `StartOverlays` are not shown either; a `SwitchOverlay` to a flagged slot is refused by
  the entity and the current overlay stays.

## When to remove it

Remove the plugin if Valve lets the client load map shaders again. The overlays then work as before
the update, and the plugin would hide them for nothing.

## Requirements

- Counter-Strike: Source, Linux server: x86_64 (`linux64` keys, tested on build 11345315 with
  `ze_collective_css7`) or i386 (`linux` keys, same symbols, not tested). Windows and macOS are not
  supported (no keys).
- SourceMod 1.11 or newer (DHooks detours in core).
