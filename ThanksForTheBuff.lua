-- ThanksForTheBuff
-- Automatically thanks players who apply a buff to you.
--
-- By default this is a directed built-in emote (/thank <player>), which the
-- client allows addons to request. Optional whisper/party/raid messages are
-- only used if you explicitly switch to them.
--
-- How it works: watches UNIT_AURA for changes to the player's helpful auras,
-- then asks the client which unit/GUID applied each newly seen aura via
-- C_UnitAuras.GetAuraCasterGUID. New thank-yous are queued and sent at a
-- fixed interval so that a raid-wide buff pass does not turn into a wall of
-- emotes. Nothing is sent while the player is in combat.
--
-- The combat log (COMBAT_LOG_EVENT_UNFILTERED) is deliberately NOT used:
-- WoW Forever 1.60.1 and Midnight 12.x block addons from registering it,
-- which produces the "blocked from an action only available to the Blizzard
-- UI" popup at login.
--
-- Saved variable: ThanksForTheBuffDB

local ADDON_NAME = ...

-- 12.x "secret values" guards (no-ops on clients that do not have them).
local issecretvalue = issecretvalue or function() return false end
local function Plain(value)
    return not issecretvalue(value)
end
local function PlainString(value)
    return Plain(value) and type(value) == "string" and value ~= ""
end
local function PlainNumber(value)
    return Plain(value) and type(value) == "number"
end
-- AuraData may arrive as a "forbidden" table in restricted content; indexing
-- it would throw an immediate Lua error, so check before touching fields.
local function TableReadable(value)
    if type(value) ~= "table" then
        return true
    end
    if type(issecrettable) == "function" then
        local ok, secret = pcall(issecrettable, value)
        if ok and secret then
            return false
        end
    end
    if type(canaccesstable) == "function" then
        local ok, allowed = pcall(canaccesstable, value)
        if ok and not allowed then
            return false
        end
    end
    return true
end

local SendChat = (C_ChatInfo and C_ChatInfo.SendChatMessage) or SendChatMessage
local instanceCategory = LE_PARTY_CATEGORY_INSTANCE or 2
local DB_VERSION = 3

-- Built-in emote tokens that can be directed at another player. THANK is the
-- default; all of these exist on the supported clients.
local emotes = {
    THANK = true, BOW = true, CHEER = true, SALUTE = true, APPLAUD = true,
    WAVE = true, NOD = true, KISS = true, DANCE = true,
}

local classTokens = {
    WARRIOR = true, PALADIN = true, HUNTER = true, ROGUE = true,
    PRIEST = true, DEATHKNIGHT = true, SHAMAN = true, MAGE = true,
    WARLOCK = true, MONK = true, DRUID = true, DEMONHUNTER = true,
    EVOKER = true,
}

local defaults = {
    enabled = true,
    channel = "EMOTE",              -- EMOTE, WHISPER, PARTY, RAID
    emote = "THANK",                -- built-in emote used by channel = EMOTE
    message = "Thanks for the %s!", -- %s = spell name (chat channels only)
    perPlayerCooldown = 600,        -- seconds before thanking the same player again
    sendInterval = 1.5,             -- seconds between queued messages
    thanksDelay = 1.5,              -- delay before the first queued thank is sent
    onlyGroup = false,              -- if true, only thank party/raid members
    ignore = {                      -- lower-case spell names to ignore
        ["devotion aura"] = true,
        ["retribution aura"] = true,
        ["concentration aura"] = true,
        ["crusader aura"] = true,
        ["sanctity aura"] = true,
        ["shadow resistance aura"] = true,
        ["frost resistance aura"] = true,
        ["fire resistance aura"] = true,
    },
    ignoreClasses = {},             -- upper-case class tokens to ignore (e.g. PALADIN)
    debug = false,                  -- print detection details in chat
}

local DB
local playerGUID
local queue = {}
local lastSend = 0
local lastThanked = {}              -- [guid] = GetTime()
local seenAuras = {}                -- [aura key] = expirationTime
local baseline = true               -- first readable scan never sends thanks
local quietUntil = 0                -- ignore buffs for a moment after loading/combat

-- Only ADDON_LOADED is registered at file-load time. The remaining events are
-- registered after this addon loads, so nothing sensitive happens in the main
-- chunk where another addon's taint could interfere.
local eventFrame = CreateFrame("Frame")
local senderFrame
local diagnosticFrame
local scanQueued = false

local function Print(message)
    print("|cff33ff99ThanksForTheBuff|r: " .. tostring(message))
end

local function SafeText(value)
    if not Plain(value) then
        return "<restricted>"
    end
    local ok, text = pcall(tostring, value)
    return ok and text or "<unavailable>"
end

local function After(delay, callback)
    if C_Timer and C_Timer.After then
        C_Timer.After(delay, callback)
    else
        callback()
    end
end

-- GetTime() can be stale at PLAYER_ENTERING_WORLD right after a loading
-- screen; GetTimePreciseSec is a safer clock for the quiet window.
local function Clock()
    if type(GetTimePreciseSec) == "function" then
        return GetTimePreciseSec()
    end
    return GetTime()
end

local function InCombat()
    if InCombatLockdown and InCombatLockdown() then
        return true
    end
    if UnitAffectingCombat and UnitAffectingCombat("player") then
        return true
    end
    return false
end

-- The client can hide aura data (combat, encounters, M+, PvP). When it does,
-- we stop reading and re-establish a baseline once data is readable again.
local function AurasAreSecret()
    if C_Secrets and type(C_Secrets.ShouldAurasBeSecret) == "function" then
        local ok, secret = pcall(C_Secrets.ShouldAurasBeSecret)
        if not ok or not Plain(secret) then
            return true
        end
        return secret and true or false
    end
    return false
end

local function MessagingIsLocked()
    if C_ChatInfo and type(C_ChatInfo.InChatMessagingLockdown) == "function" then
        local ok, locked = pcall(C_ChatInfo.InChatMessagingLockdown)
        if not ok or not Plain(locked) then
            return true
        end
        return locked and true or false
    end
    return false
end

local function ApplyDefaults(source, target)
    for key, value in pairs(source) do
        if type(value) == "table" then
            if type(target[key]) ~= "table" then
                target[key] = {}
            end
            ApplyDefaults(value, target[key])
        elseif target[key] == nil then
            target[key] = value
        end
    end
end

local function FormatMessage(template, spellName)
    local name = PlainString(spellName) and spellName or "buff"
    local ok, result = pcall(string.format, template, name)
    if ok and PlainString(result) then
        return result
    end
    return template
end

local function GroupChatType()
    if IsInGroup(instanceCategory) then
        return "INSTANCE_CHAT"
    elseif IsInRaid() then
        return "RAID"
    elseif IsInGroup() then
        return "PARTY"
    end
    -- Never fall back to SAY: addon-driven /say is blocked outdoors.
    return nil
end

-- Forever (Camelot) uses "first name + surname" instead of name + realm.
local function IsForeverClient()
    local _, _, _, toc = GetBuildInfo()
    return type(toc) == "number" and toc >= 16000 and toc < 20000
end

local function IsGroupGUID(guid)
    if not PlainString(guid) then
        return false
    end
    local own = UnitGUID("player")
    if PlainString(own) and own == guid then
        return true
    end
    for i = 1, 4 do
        local value = UnitGUID("party" .. i)
        if PlainString(value) and value == guid then
            return true
        end
    end
    for i = 1, 40 do
        local value = UnitGUID("raid" .. i)
        if PlainString(value) and value == guid then
            return true
        end
    end
    return false
end

-- Find a live unit token for a GUID without changing the player's target.
local function UnitForGUID(guid)
    if not PlainString(guid) then
        return nil
    end
    if type(UnitTokenFromGUID) == "function" then
        local ok, unit = pcall(UnitTokenFromGUID, guid)
        if ok and PlainString(unit) then
            local current = UnitGUID(unit)
            if PlainString(current) and current == guid then
                return unit
            end
        end
    end
    local candidates = { "player", "target", "focus", "mouseover" }
    for i = 1, 4 do
        candidates[#candidates + 1] = "party" .. i
    end
    for i = 1, 40 do
        candidates[#candidates + 1] = "raid" .. i
    end
    for i = 1, 40 do
        candidates[#candidates + 1] = "nameplate" .. i
    end
    for _, unit in ipairs(candidates) do
        local ok, current = pcall(UnitGUID, unit)
        if ok and PlainString(current) and current == guid then
            return unit
        end
    end
    return nil
end

local function ClassForGUID(guid, unit)
    local token = unit
    if not token and PlainString(guid) then
        token = UnitForGUID(guid)
    end
    if token and type(UnitClass) == "function" then
        local ok, _, classFile = pcall(UnitClass, token)
        if ok and PlainString(classFile) then
            return classFile:upper()
        end
    end
    if PlainString(guid) and guid:match("^Player%-")
        and type(GetPlayerInfoByGUID) == "function" then
        local ok, _, classFile = pcall(GetPlayerInfoByGUID, guid)
        if ok and PlainString(classFile) then
            return classFile:upper()
        end
    end
    return nil
end

-- Forever uses "first name + surname" and GetUnitName(unit, true) returns the
-- client's native full name. Only fall back to GetPlayerInfoByGUID when the
-- player has no unit token anymore (a passing stranger).
local function NameForGUID(guid)
    local unit = UnitForGUID(guid)
    if unit then
        local ok, name = pcall(GetUnitName, unit, true)
        if ok and PlainString(name) then
            return name, unit
        end
    end
    if type(GetPlayerInfoByGUID) == "function" and PlainString(guid)
        and guid:match("^Player%-") then
        local ok, _, _, _, _, _, name, realm = pcall(GetPlayerInfoByGUID, guid)
        if ok and PlainString(name) then
            -- On Forever the second return is not a realm and must not be
            -- appended; name already contains the full character name.
            if IsForeverClient() then
                return name, unit
            end
            if type(RegionalUniqueNamesEnabled) == "function" then
                local nameOk, unique = pcall(RegionalUniqueNamesEnabled)
                if not nameOk or not Plain(unique) or unique then
                    return name, unit
                end
            end
            if PlainString(realm) then
                local myRealm = GetRealmName()
                if PlainString(myRealm)
                    and realm:gsub("%s+", "") ~= myRealm:gsub("%s+", "") then
                    return name .. "-" .. realm:gsub("%s+", ""), unit
                end
            end
            return name, unit
        end
    end
    return nil, unit
end

local function ClearQueue()
    for i = #queue, 1, -1 do
        queue[i] = nil
    end
end

local function QueueThanks(key, name, spellName)
    if not PlainString(key) or not PlainString(name) then
        return
    end
    local now = GetTime()
    local last = lastThanked[key]
    if last and (now - last) < DB.perPlayerCooldown then
        return
    end
    for i = 1, #queue do
        if queue[i].key == key then
            return
        end
    end
    lastThanked[key] = now
    local delay = tonumber(DB.thanksDelay) or defaults.thanksDelay
    if delay < 0 then delay = 0 end
    queue[#queue + 1] = {
        key = key,
        name = name,
        spell = spellName,
        notBefore = now + delay,
    }
end

-- Ask the client to perform a directed, built-in emote. Built-in emotes such
-- as THANK are allowed for addons and accept a target name. Custom emote text
-- (SendChatMessage(..., "EMOTE")) is restricted outdoors, so it is not used.
local function PerformBuiltinEmote(emote, targetName)
    if not PlainString(emote) or not PlainString(targetName) then
        return false, "missing emote or target"
    end
    local perform = C_ChatInfo and C_ChatInfo.PerformEmote
    if type(perform) == "function" then
        local ok, success = pcall(perform, emote, targetName, false)
        if not ok then
            return false, success
        end
        return true, success
    end
    if type(DoEmote) == "function" then
        local ok, success = pcall(DoEmote, emote, targetName)
        if not ok then
            return false, success
        end
        return true, success
    end
    return false, "the client has no emote API"
end

local function SendThanks(entry)
    local channel = DB.channel
    if channel == "EMOTE" then
        local emote = DB.emote or defaults.emote
        local ok, result = PerformBuiltinEmote(emote, entry.name)
        if not ok then
            Print("Could not send thanks to " .. SafeText(entry.name)
                .. " (" .. SafeText(result) .. ")")
        elseif DB.debug then
            if result == false then
                Print(("The client refused /%s at %s.")
                    :format(emote:lower(), entry.name))
            else
                Print(("Performed /%s at %s."):format(emote:lower(), entry.name))
            end
        end
        return
    end

    if not SendChat or MessagingIsLocked() then
        return
    end
    local text = FormatMessage(DB.message, entry.spell)
    local ok, err = pcall(function()
        if channel == "PARTY" or channel == "RAID" then
            local groupType = GroupChatType()
            if groupType then
                SendChat(text, groupType)
            else
                -- No group: a directed emote is better than an unrequested
                -- whisper or a blocked /say.
                PerformBuiltinEmote(DB.emote or defaults.emote, entry.name)
            end
        else
            SendChat(text, "WHISPER", nil, entry.name)
        end
    end)
    if not ok then
        Print("Could not send thanks to " .. SafeText(entry.name)
            .. " (" .. SafeText(err) .. ")")
    elseif DB.debug then
        Print(("Sent to %s: %s"):format(entry.name, text))
    end
end

-- Returns the AuraData table, or nil plus `restricted` when the client refused
-- to provide aura data.
local function GetAura(index)
    if C_UnitAuras and type(C_UnitAuras.GetAuraDataByIndex) == "function" then
        local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, "player", index, "HELPFUL")
        if not ok or not TableReadable(aura) then
            return nil, true
        end
        return aura
    end
    if type(UnitBuff) == "function" then
        local ok, name, icon, count, dispel, duration, expiration, source, stealable, _, spellId =
            pcall(UnitBuff, "player", index)
        if not ok then
            return nil, true
        end
        if name == nil then
            return nil
        end
        if not Plain(name) then
            return nil
        end
        return {
            name = name,
            icon = icon,
            applications = count,
            dispelName = dispel,
            duration = duration,
            expirationTime = expiration,
            sourceUnit = source,
            isStealable = stealable,
            spellId = spellId,
        }
    end
    return nil, true
end

local function AuraSpellName(aura)
    if PlainString(aura.name) then
        return aura.name
    end
    local spellId = aura.spellId
    if PlainNumber(spellId) then
        if C_Spell and type(C_Spell.GetSpellName) == "function" then
            local ok, name = pcall(C_Spell.GetSpellName, spellId)
            if ok and PlainString(name) then
                return name
            end
        end
        if type(GetSpellInfo) == "function" then
            local ok, name = pcall(GetSpellInfo, spellId)
            if ok and PlainString(name) then
                return name
            end
        end
    end
    return nil
end

-- Resolve the player who applied an aura. Prefer the aura's source unit, then
-- ask the client for the aura's caster GUID. Returns (guid, unit, restricted).
local function AuraCaster(aura)
    local source = aura.sourceUnit
    if PlainString(source) then
        local ok, guid = pcall(UnitGUID, source)
        if ok and PlainString(guid) then
            return guid, source
        end
    end

    local id = aura.auraInstanceID
    if C_UnitAuras and type(C_UnitAuras.GetAuraCasterGUID) == "function"
        and PlainNumber(id) then
        local ok, guid = pcall(C_UnitAuras.GetAuraCasterGUID, "player", id)
        if not ok then
            return nil, nil, true
        end
        if PlainString(guid) then
            return guid, UnitForGUID(guid)
        end
        return nil, nil
    end
    return nil, nil
end

-- A buff that just landed still has (almost) its full duration left. Buffs
-- carried over from a previous session or a loading screen have run down and
-- must not be thanked as new.
local function JustApplied(aura, now)
    local duration, expiry = aura.duration, aura.expirationTime
    if not PlainNumber(duration) or duration <= 0 then
        return true
    end
    if not PlainNumber(expiry) or expiry <= 0 then
        return true
    end
    return (expiry - now) >= (duration - 5)
end

local function AuraKey(aura, spellName, casterGUID)
    local id = aura.auraInstanceID
    if PlainNumber(id) then
        return "instance:" .. id
    end
    if PlainString(casterGUID) and spellName then
        return "guid:" .. casterGUID .. ":" .. spellName
    end
    if spellName then
        return "spell:" .. spellName
    end
    return nil
end

local function ResetDetection(quietSeconds)
    seenAuras = {}
    baseline = true
    if quietSeconds and quietSeconds > 0 then
        quietUntil = Clock() + quietSeconds
    end
end

local function Scan()
    if not DB then
        return
    end
    if InCombat() then
        ResetDetection()
        return
    end
    if AurasAreSecret() then
        ResetDetection()
        if DB.debug then
            Print("Aura data is restricted right now; waiting for a readable baseline.")
        end
        return
    end

    local now = GetTime()
    local quiet = Clock() < quietUntil
    local current = {}
    local complete = true

    for index = 1, 255 do
        local aura, restricted = GetAura(index)
        if restricted then
            complete = false
            break
        end
        if not aura then
            break
        end
        if not Plain(aura) then
            complete = false
            break
        end

        local spellName = AuraSpellName(aura)
        local casterGUID, unit = AuraCaster(aura)
        local expiry = PlainNumber(aura.expirationTime) and aura.expirationTime or 0
        local key = AuraKey(aura, spellName, casterGUID)

        if key then
            local previous = seenAuras[key]
            local refreshed = previous and previous > 0 and expiry > 0
                and expiry > previous + 0.5
            local isNew = (previous == nil or refreshed) and JustApplied(aura, now)
            current[key] = expiry

            local own = playerGUID or UnitGUID("player")
            if not PlainString(own) then
                own = nil
            end
            local isSelf = PlainString(casterGUID) and own and casterGUID == own
            local isOtherPlayer = PlainString(casterGUID)
                and casterGUID:match("^Player%-")
                and not isSelf
            local ignored = PlainString(spellName) and DB.ignore[spellName:lower()]
            local casterClass
            if isOtherPlayer and DB.ignoreClasses and next(DB.ignoreClasses) then
                casterClass = ClassForGUID(casterGUID, unit)
                if PlainString(casterClass) and DB.ignoreClasses[casterClass] then
                    ignored = true
                end
            end

            if isNew and not baseline and not quiet and not ignored
                and DB.enabled and isOtherPlayer then
                if not DB.onlyGroup or IsGroupGUID(casterGUID) then
                    local name, liveUnit = NameForGUID(casterGUID)
                    if not casterClass and DB.debug then
                        casterClass = ClassForGUID(casterGUID, liveUnit or unit)
                    end
                    if name then
                        if DB.debug then
                            local classTag = PlainString(casterClass)
                                and (" [" .. casterClass .. "]") or ""
                            Print(("Detected %s from %s%s%s"):format(
                                spellName or "a buff", name,
                                liveUnit and (" (" .. liveUnit .. ")") or "",
                                classTag))
                        end
                        QueueThanks(casterGUID, name, spellName)
                    elseif DB.debug then
                        Print(("Detected %s, but the client would not give a name for %s")
                            :format(spellName or "a buff", casterGUID))
                    end
                elseif DB.debug then
                    Print(("Ignored %s from a non-group player"):format(
                        spellName or "a buff"))
                end
            elseif isNew and DB.debug and not baseline and not quiet
                and not isOtherPlayer and not isSelf then
                Print(("Detected %s, but could not identify a player caster")
                    :format(spellName or "a buff"))
            end
        end
    end

    if not complete then
        ResetDetection()
        if DB.debug then
            Print("Aura scan incomplete; re-baselining.")
        end
        return
    end

    seenAuras = current
    baseline = false
end

local function SafeScan()
    if not DB then
        return
    end
    local ok, err = pcall(Scan)
    if not ok and DB.debug then
        Print("Scan error: " .. SafeText(err))
    end
end

local function QueueScan()
    if scanQueued then
        return
    end
    scanQueued = true
    After(0.1, function()
        scanQueued = false
        SafeScan()
    end)
end

local function ShowStatus()
    local mode
    if DB.channel == "EMOTE" then
        mode = "/" .. (DB.emote or defaults.emote):lower() .. " (directed emote)"
    else
        mode = DB.channel
    end
    Print(("Enabled: %s | Mode: %s | Group only: %s | Combat: skipped")
        :format(DB.enabled and "on" or "off", mode,
            DB.onlyGroup and "yes" or "no"))
    if DB.channel == "EMOTE" then
        Print("No whispers are sent. Chat messages only if you pick whisper/party/raid.")
    else
        Print(("Message: %s"):format(DB.message))
    end
    Print(("Per-player cooldown: %ss | Delay: %ss | Send interval: %ss | Debug: %s")
        :format(DB.perPlayerCooldown,
            tonumber(DB.thanksDelay) or defaults.thanksDelay,
            DB.sendInterval, DB.debug and "on" or "off"))

    local ignored = {}
    for spell in pairs(DB.ignore) do
        ignored[#ignored + 1] = spell
    end
    table.sort(ignored)
    if #ignored > 0 then
        Print("Ignored spells: " .. table.concat(ignored, ", "))
    end

    local ignoredClasses = {}
    for classToken in pairs(DB.ignoreClasses or {}) do
        ignoredClasses[#ignoredClasses + 1] = classToken
    end
    table.sort(ignoredClasses)
    if #ignoredClasses > 0 then
        Print("Ignored classes: " .. table.concat(ignoredClasses, ", "))
    end

    Print("Detection: UNIT_AURA (combat log is blocked by the client)")
    Print("Commands: on | off | channel emote|whisper|party|raid | "
        .. "emote thank|bow|cheer|salute|applaud|wave|nod|kiss|dance | "
        .. "message <text> | cooldown <sec> | delay <sec> | interval <sec> | "
        .. "group on|off | ignore <spell> | unignore <spell> | "
        .. "ignoreclass <class> | unignoreclass <class> | ignorelist | "
        .. "auras | scan | debug | test | reset")
end

local function ShowAuras()
    if InCombat() or AurasAreSecret() then
        Print("Aura information is restricted right now (combat/encounter/PvP).")
        return
    end
    Print("Current helpful auras (no thanks are sent by this check):")
    local shown = 0
    for index = 1, 255 do
        local aura, restricted = GetAura(index)
        if restricted then
            Print("Aura information became restricted.")
            return
        end
        if not aura then
            break
        end
        if Plain(aura) then
            local spellName = AuraSpellName(aura) or "Unknown buff"
            local casterGUID, unit = AuraCaster(aura)
            local caster
            if PlainString(casterGUID) then
                local name = NameForGUID(casterGUID)
                caster = name or casterGUID
            else
                caster = unit or "unidentified"
            end
            Print(("%s -> %s"):format(spellName, caster))
            shown = shown + 1
        end
    end
    if shown == 0 then
        Print("No helpful auras found.")
    end
end

local function HandleCommand(message)
    if not DB then
        Print("Still loading, try again in a moment.")
        return
    end

    local command, rest = (message or ""):match("^%s*(%S*)%s*(.-)%s*$")
    command = (command or ""):lower()
    rest = rest or ""

    if command == "" or command == "status" or command == "help" then
        ShowStatus()
    elseif command == "on" then
        DB.enabled = true
        ResetDetection()
        Print("Enabled.")
    elseif command == "off" then
        DB.enabled = false
        ClearQueue()
        Print("Disabled.")
    elseif command == "toggle" then
        DB.enabled = not DB.enabled
        if not DB.enabled then
            ClearQueue()
        end
        ResetDetection()
        Print(DB.enabled and "Enabled." or "Disabled.")
    elseif command == "channel" then
        local channel = rest:upper()
        if channel == "EMOTE" or channel == "WHISPER" or channel == "PARTY"
            or channel == "RAID" then
            DB.channel = channel
            if channel == "EMOTE" then
                Print(("Mode set to a directed /%s emote; no whispers.")
                    :format((DB.emote or defaults.emote):lower()))
            else
                Print("Channel set to " .. channel .. ".")
            end
        else
            Print("Usage: /tftb channel emote|whisper|party|raid")
            Print("SAY is not offered because the client blocks addon-driven say.")
        end
    elseif command == "emote" then
        local emote = rest:upper()
        if emotes[emote] then
            DB.emote = emote
            DB.channel = "EMOTE"
            Print(("Using a directed /%s; no whispers."):format(emote:lower()))
        else
            Print("Usage: /tftb emote thank|bow|cheer|salute|applaud|wave|nod|kiss|dance")
        end
    elseif command == "message" then
        if rest ~= "" then
            DB.message = rest
            Print("Message set. Use %s for the spell name.")
        else
            Print("Usage: /tftb message Thanks for the %s!")
        end
    elseif command == "cooldown" then
        local seconds = tonumber(rest)
        if seconds and seconds >= 0 then
            DB.perPlayerCooldown = seconds
            Print("Per-player cooldown set to " .. seconds .. "s.")
        else
            Print("Usage: /tftb cooldown <seconds>")
        end
    elseif command == "delay" then
        local seconds = tonumber(rest)
        if seconds and seconds >= 0 then
            DB.thanksDelay = seconds
            Print("Thanks delay set to " .. seconds .. "s.")
        else
            Print("Usage: /tftb delay <seconds>")
        end
    elseif command == "interval" then
        local seconds = tonumber(rest)
        if seconds and seconds >= 0.5 then
            DB.sendInterval = seconds
            Print("Send interval set to " .. seconds .. "s.")
        else
            Print("Usage: /tftb interval <seconds, minimum 0.5>")
        end
    elseif command == "group" then
        local value = rest:lower()
        if value == "on" or value == "yes" or value == "true" then
            DB.onlyGroup = true
            Print("Only thanking party/raid members.")
        elseif value == "off" or value == "no" or value == "false" then
            DB.onlyGroup = false
            Print("Thanking everyone.")
        else
            Print("Usage: /tftb group on|off")
        end
    elseif command == "ignore" then
        if rest ~= "" then
            DB.ignore[rest:lower()] = true
            Print("Ignoring spell: " .. rest)
        else
            Print("Usage: /tftb ignore <spell name>")
        end
    elseif command == "unignore" then
        if rest ~= "" then
            DB.ignore[rest:lower()] = nil
            Print("No longer ignoring spell: " .. rest)
        else
            Print("Usage: /tftb unignore <spell name>")
        end
    elseif command == "ignoreclass" then
        local token = rest:upper():gsub("%s+", "")
        if token ~= "" and classTokens[token] then
            DB.ignoreClasses = DB.ignoreClasses or {}
            DB.ignoreClasses[token] = true
            Print("Ignoring buffs from class: " .. token)
        else
            Print("Usage: /tftb ignoreclass <class> (e.g. PALADIN, DRUID)")
        end
    elseif command == "unignoreclass" then
        local token = rest:upper():gsub("%s+", "")
        if token ~= "" then
            DB.ignoreClasses = DB.ignoreClasses or {}
            DB.ignoreClasses[token] = nil
            Print("No longer ignoring class: " .. token)
        else
            Print("Usage: /tftb unignoreclass <class>")
        end
    elseif command == "ignorelist" then
        local any = false
        local spells = {}
        for spell in pairs(DB.ignore) do
            spells[#spells + 1] = spell
        end
        table.sort(spells)
        for _, spell in ipairs(spells) do
            any = true
            Print("Ignored spell: " .. spell)
        end
        local classes = {}
        for classToken in pairs(DB.ignoreClasses or {}) do
            classes[#classes + 1] = classToken
        end
        table.sort(classes)
        for _, classToken in ipairs(classes) do
            any = true
            Print("Ignored class: " .. classToken)
        end
        if not any then
            Print("The ignore list is empty.")
        end
    elseif command == "auras" then
        ShowAuras()
    elseif command == "scan" then
        ResetDetection()
        SafeScan()
        Print("Rescanned the player's buffs.")
    elseif command == "debug" then
        DB.debug = not DB.debug
        Print("Debug " .. (DB.debug and "enabled." or "disabled."))
    elseif command == "test" then
        local spell = rest ~= "" and rest or "Arcane Intellect"
        if DB.channel == "EMOTE" then
            Print(("Would perform a directed /%s at the player who buffs you.")
                :format((DB.emote or defaults.emote):lower()))
        else
            Print("Would send: " .. FormatMessage(DB.message, spell))
        end
    elseif command == "reset" then
        DB.enabled = defaults.enabled
        DB.channel = defaults.channel
        DB.emote = defaults.emote
        DB.message = defaults.message
        DB.perPlayerCooldown = defaults.perPlayerCooldown
        DB.sendInterval = defaults.sendInterval
        DB.thanksDelay = defaults.thanksDelay
        DB.onlyGroup = defaults.onlyGroup
        DB.debug = defaults.debug
        DB.ignore = {}
        for spell in pairs(defaults.ignore) do
            DB.ignore[spell] = true
        end
        DB.ignoreClasses = {}
        for classToken in pairs(defaults.ignoreClasses) do
            DB.ignoreClasses[classToken] = true
        end
        DB.dbVersion = DB_VERSION
        ClearQueue()
        ResetDetection()
        Print("Settings reset to defaults.")
    else
        Print("Unknown command '" .. command .. "'. Type /tftb for help.")
    end
end

local function Initialize()
    ThanksForTheBuffDB = ThanksForTheBuffDB or {}
    DB = ThanksForTheBuffDB

    local oldVersion = tonumber(DB.dbVersion) or 0

    -- Version 2 changed the default from whisper to a directed built-in emote.
    -- Migrate an existing whisper/say choice once so current users stop
    -- whispering immediately; explicit party/raid choices are preserved.
    if oldVersion < 2 then
        if DB.channel == nil or DB.channel == "WHISPER" or DB.channel == "SAY" then
            DB.channel = defaults.channel
        end
    end

    -- Version 3 adds a short thanks delay and default paladin-aura ignores.
    -- Existing users keep their send interval unless they reset, but get the
    -- new delay default and the new ignore entries via ApplyDefaults below.
    if oldVersion < 3 then
        if DB.thanksDelay == nil then
            DB.thanksDelay = defaults.thanksDelay
        end
    end

    DB.dbVersion = DB_VERSION
    if DB.channel == "SAY" then
        DB.channel = defaults.channel
    end

    ApplyDefaults(defaults, DB)
    playerGUID = UnitGUID("player")

    -- Diagnostic: only report blocked actions caused by this addon. If this
    -- ever prints again, it names the exact function the client refused.
    diagnosticFrame = CreateFrame("Frame")
    diagnosticFrame:RegisterEvent("ADDON_ACTION_BLOCKED")
    diagnosticFrame:RegisterEvent("ADDON_ACTION_FORBIDDEN")
    diagnosticFrame:SetScript("OnEvent", function(_, event, addonName, funcName)
        if Plain(addonName) and addonName == ADDON_NAME then
            Print(("Blocked action (%s): %s"):format(event, SafeText(funcName)))
        end
    end)

    senderFrame = CreateFrame("Frame")
    senderFrame:SetScript("OnUpdate", function()
        if not DB or not DB.enabled or #queue == 0 then
            return
        end
        if InCombat() then
            ClearQueue()
            return
        end
        if DB.channel ~= "EMOTE" and MessagingIsLocked() then
            return
        end
        local now = GetTime()
        local interval = tonumber(DB.sendInterval) or defaults.sendInterval
        if interval < 0 then interval = 0 end
        if (now - lastSend) < interval then
            return
        end
        local index
        for i = 1, #queue do
            local entry = queue[i]
            if not entry.notBefore or now >= entry.notBefore then
                index = i
                break
            end
        end
        if not index then
            return
        end
        local entry = table.remove(queue, index)
        if entry then
            lastSend = now
            SendThanks(entry)
        end
    end)

    eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
    eventFrame:RegisterEvent("PLAYER_LEAVING_WORLD")
    eventFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
    eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
    if type(eventFrame.RegisterUnitEvent) == "function" then
        eventFrame:RegisterUnitEvent("UNIT_AURA", "player")
    else
        eventFrame:RegisterEvent("UNIT_AURA")
    end
end

eventFrame:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        local loadedAddon = ...
        if loadedAddon == ADDON_NAME then
            self:UnregisterEvent("ADDON_LOADED")
            Initialize()
        end
    elseif event == "PLAYER_ENTERING_WORLD" then
        playerGUID = UnitGUID("player")
        ClearQueue()
        ResetDetection(5)
        SafeScan()
        -- Re-read once while the quiet window is still active, in case aura
        -- data was not ready at the exact moment the loading screen ended.
        -- Scheduling this after the quiet window would mistake login buffs
        -- for fresh gifts.
        After(3, function()
            if DB and not InCombat() then
                SafeScan()
            end
        end)
    elseif event == "PLAYER_LEAVING_WORLD" then
        ClearQueue()
        ResetDetection()
    elseif event == "PLAYER_REGEN_DISABLED" then
        -- Entering combat: drop anything that was still waiting to be sent and
        -- treat every buff currently active in combat as a baseline.
        ClearQueue()
        ResetDetection()
    elseif event == "PLAYER_REGEN_ENABLED" then
        ResetDetection(2)
        SafeScan()
    elseif event == "UNIT_AURA" then
        local unit = ...
        if Plain(unit) and (unit == "player" or unit == nil) then
            QueueScan()
        end
    end
end)

eventFrame:RegisterEvent("ADDON_LOADED")

SLASH_THANKSFORTHEBUFF1 = "/tftb"
SLASH_THANKSFORTHEBUFF2 = "/thanksbuff"
SlashCmdList["THANKSFORTHEBUFF"] = HandleCommand
