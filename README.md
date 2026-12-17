# FixScriptOverlayShaders

Stops the white screen on Counter-Strike: Source maps that put a script overlay
(`SetScriptOverlayMaterial`) built on a shader shipped in the map, since client build 11345315
(2026-12-15). Linux servers (x86_64 and i386).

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

The plugin detours `CBasePlayer::SetScriptOverlayMaterial` (VScript) and
`CBasePlayer::InputSetScriptOverlayMaterial` (the `SetScriptOverlayMaterial` input, which inlines the
former). Right after a new overlay is written, it reads the material (`m_szScriptOverlayMaterial`):

- it opens `materials/<name>.vmt` through the game filesystem (the map pakfile included) and follows
  `patch` materials to their `include`;
- if `$pixshader` or `$vertexshader` names a shader found in the map (`shaders/fxc`, `shaders/psh` or
  `shaders/vsh` under the `BSP` search path), it clears the overlay.

The check runs in the same tick as the write, before any snapshot is sent: the client never receives
the broken material. Materials on stock shaders (`UnlitGeneric`, `Refract`, ...) are left alone. The
verdict is cached per material and reset on every map start. The plugin logs each cleared material once
per map:

```
[FixScriptOverlayShaders.smx] Clearing script overlay "luffaren/no_map_overlay": its shader "mapimage_shader_ps20b" ships in the map and CS:S clients no longer load map shaders (white screen).
```

`r_screenoverlay` sent through `point_clientcommand` is a client command and is not covered.

## When to remove it

Remove the plugin if Valve lets the client load map shaders again. The overlays then work as before
the update, and the plugin would hide them for nothing.

## Requirements

- Counter-Strike: Source, Linux server: x86_64 (`linux64` keys, tested on build 11345315 with
  `ze_collective_css7`) or i386 (`linux` keys, same symbols, not tested). Windows and macOS are not
  supported (no keys).
- SourceMod 1.11 or newer (DHooks detours in core).
