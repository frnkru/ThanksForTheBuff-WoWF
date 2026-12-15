# Changelog

All notable changes to ThanksForTheBuff are documented here.

## [1.3.0] - 2026-12-15

### Added
- Configurable thanks delay before sending (`/tftb delay <seconds>`, default: 1.5s).
- Ignore list for caster classes (`/tftb ignoreclass <class>` / `/tftb unignoreclass <class>`).
- Default ignored passive paladin auras: Devotion Aura, Retribution Aura, Concentration Aura, Crusader Aura, Sanctity Aura, Shadow Resistance Aura, Frost Resistance Aura, Fire Resistance Aura.
- Class name shown in debug detection lines when available.

### Changed
- Default send interval changed to 1.5 seconds (was 2 seconds).
- Status and ignore list output now show delay and ignored classes.

### Fixed
- Version migration no longer re-forces whisper users back to emote mode on later upgrades (only the v1 -> v2 migration does that).

## [1.2.0] - 2026-12-04

### Changed
- Default output changed from whisper to a directed built-in `/thank` emote (no private messages).
- Existing v1 whisper setting migrated once to emote mode; explicit party/raid choices preserved.
- Added `/tftb emote thank|bow|cheer|salute|applaud|wave|nod|kiss|dance`.
- `/tftb channel` now supports `emote|whisper|party|raid`.
- When configured for party/raid but not in a group, the addon falls back to a directed emote instead of a whisper or blocked `/say`.

### Fixed
- Login protected-action popup (`ADDON_ACTION_FORBIDDEN` for `Frame:RegisterEvent`) by not registering `COMBAT_LOG_EVENT_UNFILTERED`.

## [1.1.0] - 2026-12-04

### Changed
- Replaced combat-log detection (`COMBAT_LOG_EVENT_UNFILTERED`) with `UNIT_AURA` + `C_UnitAuras` caster resolution for WoW Forever 1.60.1 / Midnight 12.x compatibility.
- Added secret-value/restricted-aura guards (`issecretvalue`, `C_Secrets.ShouldAurasBeSecret`) to avoid errors in restricted content.
- Buffs present at login/zoning are treated as a baseline and do not trigger thanks.
- Combat buffs are not thanked; queued messages are cleared on combat start.

### Added
- Debug diagnostics for blocked addon actions (prints the blocked function when it belongs to this addon).
- `/tftb auras` and `/tftb scan` commands.

## [1.0.0] - 2026-12-04

### Added
- Initial release.
- Detects buffs applied to the player and thanks the caster.
- Whisper/party/raid output modes, message template, per-player cooldown, send throttle.
- Group-only filter, spell ignore list, debug/test/status commands.
- Combat-safe behavior (no thanks during combat).
