# Thanks For The Buff

A small World of Warcraft addon that automatically thanks players who apply a
buff to you.

By default it performs a **directed built-in emote** (`/thank <player>`), so it
does **not** whisper anyone. Whisper, party, and raid messages are available only
if you explicitly switch to them.

Passive paladin auras are ignored by default, and you can ignore specific spells
or whole classes.

## How it works

The addon watches `UNIT_AURA` for the player and, when a new helpful aura
appears, asks the client who applied it with
`C_UnitAuras.GetAuraCasterGUID`. If the caster is another player, a thank-you is
queued after a short delay (1.5 seconds by default) and sent at a fixed interval.
Each player is thanked at most once per cooldown period (10 minutes by default).

The default output is a directed built-in emote
(`C_ChatInfo.PerformEmote("THANK", name)`). Built-in emotes are allowed for
addons and can target a player. Custom emote text and `/say` are not used,
because the client restricts addon-driven text outdoors.

The combat log (`COMBAT_LOG_EVENT_UNFILTERED`) is **not** used. WoW Forever
1.60.1 and Midnight 12.x block addons from registering it, which caused the
"AddOn has been blocked from an action only available to the Blizzard UI"
popup at login. `UNIT_AURA` is the supported replacement.

The addon never thanks anyone during combat:

- buffs seen during combat are treated as a baseline, not as new gifts;
- queued thank-yous are cleared when combat starts;
- the sender refuses to send while `InCombatLockdown()` is true.

## Installation

The addon is already installed in both the `_forever_` and `_anniversary_`
clients at:

```
.../World of Warcraft/_forever_/Interface/AddOns/ThanksForTheBuff/
.../World of Warcraft/_anniversary_/Interface/AddOns/ThanksForTheBuff/
```

To use it on another client (Classic Era, Anniversary/TBC, retail, etc.), copy
the `ThanksForTheBuff` folder into that client's `Interface/AddOns/` directory.
The `.toc` lists interface versions for all current flavors.

If the game marks it out of date, update the `## Interface:` line in
`ThanksForTheBuff.toc` to your client's current interface number.

## Commands

Type `/tftb` (or `/thanksbuff`) in game:

| Command | Description |
| --- | --- |
| `/tftb` | Show current settings and help |
| `/tftb on` / `off` / `toggle` | Enable or disable the addon |
| `/tftb channel emote\|whisper\|party\|raid` | Output mode (default: directed emote) |
| `/tftb emote thank\|bow\|cheer\|salute\|applaud\|wave\|nod\|kiss\|dance` | Pick the directed emote |
| `/tftb message <text>` | Message for whisper/party/raid; use `%s` for the spell name |
| `/tftb cooldown <seconds>` | Per-player cooldown (default: 600) |
| `/tftb delay <seconds>` | Delay before a queued thank-you is sent (default: 1.5) |
| `/tftb interval <seconds>` | Minimum gap between thank-yous (default: 1.5) |
| `/tftb group on\|off` | Only thank party/raid members |
| `/tftb ignore <spell>` | Never thank for a specific spell |
| `/tftb unignore <spell>` | Remove a spell from the ignore list |
| `/tftb ignoreclass <class>` | Ignore buffs from a class (e.g. `PALADIN`) |
| `/tftb unignoreclass <class>` | Remove a class from the ignore list |
| `/tftb ignorelist` | Show ignored spells and classes |
| `/tftb auras` | List current buffs and the player the addon thinks cast them |
| `/tftb scan` | Re-read buffs and establish a fresh baseline |
| `/tftb debug` | Print detection details in chat |
| `/tftb test [spell]` | Preview the output without sending it |
| `/tftb reset` | Restore default settings |

Examples:

```
/tftb emote thank
/tftb channel emote
/tftb delay 1.5
/tftb cooldown 300
/tftb ignore Arcane Intellect
/tftb ignoreclass PALADIN
```

## Notes and limitations

- The default output is an emote, not a whisper. If you previously saved the
  whisper channel, version 2 migrated it to the directed emote once. You can
  still choose `/tftb channel whisper` explicitly.
- Passive paladin auras (Devotion/Retribution/Concentration/Crusader/Sanctity/
  resistance auras) are ignored by default. Use `/tftb ignore`, `/tftb unignore`,
  `/tftb ignoreclass` and `/tftb unignoreclass` to customize.
- Detection uses aura data, not the combat log. If the client hides aura data
  (combat, encounters, Mythic+, PvP), the addon pauses and rebuilds a baseline
  when data is readable again instead of erroring.
- Buffs applied by pets, totems, or NPCs are ignored, because only player
  sources are thanked.
- Buffs already on you at login or while zoning are treated as a baseline and
  are not thanked.
- Nothing is thanked while you are in combat, and queued thank-yous are
  dropped when combat starts.
- `/say` and custom emote text are not offered: the client restricts
  addon-driven text outdoors. Built-in emotes and chat channels that you
  explicitly select are used instead.
- A player can only be thanked when the client reveals who cast the aura. Some
  stranger buffs may not expose a caster, in which case the addon skips them
  rather than guessing.
- On Forever, character names use the client's native first-name + surname
  format, so the addon uses `GetUnitName(unit, true)` / the name returned by
  `GetPlayerInfoByGUID` instead of building `Name-Realm` manually.
- This sends automated emotes or chat messages. Keep the cooldown/throttle
  sensible and use it responsibly.

## Troubleshooting

If the protected-action popup ever mentions `ThanksForTheBuff`, enable
`/tftb debug` and check chat: the addon prints the exact blocked function. In
normal operation no `ADDON_ACTION_BLOCKED`/`ADDON_ACTION_FORBIDDEN` event from
this addon should appear. If the popup names a different addon, that addon is
the source.

## Files

- `ThanksForTheBuff.toc` — addon metadata and load order
- `ThanksForTheBuff.lua` — the addon logic
- `README.md` — this file
# ThanksForTheBuff-WoWF
