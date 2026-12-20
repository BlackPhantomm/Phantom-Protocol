-- Phantom Protocol server: flags, evidence, staff alerts.
-- Created by BlckPhantom
-- Server only, no client script. Log-only by default.
-- Nothing here auto-bans. Bans are staff decisions.
--
-- Early build. The checks land piece by piece:
-- join gate (this piece), impossible travel, webhook alerts, and the
-- event protection API for other scripts.
-- Player keys are never printed, sent to clients, or put
-- in webhooks. Staff see a short hash and the last 4 characters.

local cfg = Config or {}
local checks = cfg.checks or {}
local CREDIT = "Created by BlckPhantom"

local KNOWN_MAX = 500      -- recently seen players kept, so staff can ban one who left
local EVIDENCE_MAX = 2000  -- evidence lines kept in all
local NOTE_COOLDOWN = 60   -- seconds between the same evidence line for one player
local MAX_BAN_DAYS = 3650

local function reply(id, text)
    if id == 0 then
        print("[phantomprotocol] " .. text)
    else
        notice(id, text)
    end
end

local HELP = {
    "Phantom Protocol. Created by BlckPhantom",
    "Server-side anticheat-lite for FasterMP.",
    "Flags, evidence, staff alerts. Log-only by default.",
    "Nothing auto-bans. Staff decide.",
    "/protocol ban <player> [days] [reason]",
    "/protocol unban <player or hash>, /protocol bans",
    "/protocol watch <player> [reason], unwatch, watchlist",
    "Settings are in phantomprotocol/config.luau.",
    "Restart after editing: restart phantomprotocol",
}

-- Text helpers -------------------------------------------------------

-- One line, no control characters, at most `max` bytes.
local function clean(s, max)
    s = tostring(s or "")
    s = string.gsub(s, "%c", " ")
    s = string.gsub(s, "^%s+", "")
    s = string.gsub(s, "%s+$", "")
    if #s > max then
        s = string.sub(s, 1, max)
    end
    return s
end

-- A short, not secret, 32 bit FNV-1a hash of a string. Staff see this
-- instead of a player key. The multiply is split in two so it stays
-- exact: 16777619 is 2^24 + 403.
local function short(s)
    local h = 2166136261
    for i = 1, #s do
        h = bit32.bxor(h, string.byte(s, i))
        h = (bit32.lshift(h, 24) + h * 403) % 4294967296
    end
    return string.format("%08x", h)
end

local function stamp(t)
    local ok, s = pcall(os.date, "!%Y-%m-%d %H:%M UTC", t)
    if ok and s then
        return s
    end
    return tostring(t)
end

-- Identity ------------------------------------------------------------
-- A player is known by their key and, when signed in, their Fluxer
-- account. A list of both means a ban holds if either comes back.
-- A guest has neither, so nothing can hold on them.

local function fluxer_id(f)
    if type(f) == "table" then
        f = f.id
    end
    if f == nil then
        return nil
    end
    f = tostring(f)
    if f == "" then
        return nil
    end
    return f
end

local function identity(p)
    local ids = {}
    if type(p.key) == "string" and p.key ~= "" then
        ids[#ids + 1] = "key:" .. p.key
    end
    local f = fluxer_id(p.fluxer)
    if f then
        ids[#ids + 1] = "fluxer:" .. f
    end
    return ids
end

-- Short hash and last 4 characters, the only forms ever shown.
local function tag(ids)
    if #ids == 0 then
        return nil, nil
    end
    return short(ids[1]), string.sub(ids[1], -4)
end

local function overlaps(a, b)
    for _, x in ipairs(a) do
        for _, y in ipairs(b) do
            if x == y then
                return true
            end
        end
    end
    return false
end

local function union(a, b)
    local out, seen = {}, {}
    for _, x in ipairs(a) do
        if not seen[x] then
            seen[x] = true
            out[#out + 1] = x
        end
    end
    for _, x in ipairs(b) do
        if not seen[x] then
            seen[x] = true
            out[#out + 1] = x
        end
    end
    return out
end

local function find_entry(list, ids)
    if #ids == 0 then
        return nil
    end
    for i, e in ipairs(list) do
        if type(e.ids) == "table" and overlaps(e.ids, ids) then
            return i
        end
    end
    return nil
end

-- Saved lists -----------------------------------------------------------
-- bans, watch and known hold keys, so store.json is private. Evidence
-- holds the short hash and last 4 only.

local function load_list(name)
    local v = store.get(name)
    if type(v) ~= "table" then
        return {}
    end
    return v
end

local bans = load_list("bans")
local watch = load_list("watch")
local known = load_list("known")
local evidence = load_list("evidence")

local function save(name, value)
    local ok, err = pcall(store.set, name, value)
    if not ok then
        print("[phantomprotocol] could not save " .. name .. ": " .. tostring(err))
    end
    return ok
end

-- Drops bans that have run out.
local function prune_bans()
    local t = os.time()
    local changed = false
    for i = #bans, 1, -1 do
        local e = bans[i]
        if e.expires and t >= e.expires then
            table.remove(bans, i)
            changed = true
        end
    end
    if changed then
        save("bans", bans)
    end
end

local function banned_entry(ids)
    prune_bans()
    local i = find_entry(bans, ids)
    if i then
        return bans[i]
    end
    return nil
end

-- What a banned player is shown.
local function ban_text(b)
    local when = "permanent"
    if b.expires then
        when = "until " .. stamp(b.expires)
    end
    return clean(string.format("Banned: %s (%s). %s", clean(b.reason or "", 100), when, CREDIT), 190)
end

-- Evidence ----------------------------------------------------------------

local last_note = {}
local last_note_count = 0

-- Saves one evidence line and prints it. The same line for the same
-- player is kept once a minute so a reconnect loop is one line, unless
-- `force` (staff actions are always kept).
local function note(check, name, h, l4, detail, force)
    local t = os.time()
    if not force and h then
        local k = h .. check
        if last_note[k] and t - last_note[k] < NOTE_COOLDOWN then
            return
        end
        if last_note_count > 2000 then
            last_note = {}
            last_note_count = 0
        end
        if not last_note[k] then
            last_note_count = last_note_count + 1
        end
        last_note[k] = t
    end
    name = clean(name, 32)
    detail = clean(detail, 160)
    evidence[#evidence + 1] = { t = t, check = check, name = name, h = h, l4 = l4, detail = detail }
    -- Old lines drop off: per player first, then overall.
    local cap = tonumber(cfg.max_flags_per_player) or 200
    if h then
        local count = 0
        for _, e in ipairs(evidence) do
            if e.h == h then
                count = count + 1
            end
        end
        local i = 1
        while count > cap and i <= #evidence do
            if evidence[i].h == h then
                table.remove(evidence, i)
                count = count - 1
            else
                i = i + 1
            end
        end
    end
    while #evidence > EVIDENCE_MAX do
        table.remove(evidence, 1)
    end
    save("evidence", evidence)
    print(string.format("[phantomprotocol] %s: %s (%s ..%s) %s", check, name, h or "guest", l4 or "-", detail))
end

-- Tells every online admin, except `except`.
local function alert_staff(text, except)
    for _, p in ipairs(players() or {}) do
        if p.id ~= except and is_admin(p.id) then
            notice(p.id, text)
        end
    end
end

-- Known players ---------------------------------------------------------------

local function remember(p, ids, h, l4)
    if #ids == 0 then
        return false
    end
    local i = find_entry(known, ids)
    local e
    if i then
        e = table.remove(known, i)
        e.ids = union(e.ids, ids)
    else
        e = { h = h, l4 = l4, ids = ids }
    end
    e.name = clean(p.name, 32)
    e.seen = os.time()
    known[#known + 1] = e
    while #known > KNOWN_MAX do
        table.remove(known, 1)
    end
    return true
end

-- The join gate -------------------------------------------------------------------
-- banlist mode: off = ignored, log = evidence only, alert = evidence and
-- staff told, kick = refused at the gate (default). Nothing bans on its own.

local function gate(p)
    if cfg.enabled == false then
        return nil
    end
    local mode = checks.banlist or "kick"
    if mode == "off" then
        return nil
    end
    local ids = identity(p)
    local b = banned_entry(ids)
    if not b then
        return nil
    end
    local h, l4 = tag(ids)
    note("banlist", p.name, h, l4, "banned player tried to join: " .. clean(b.reason or "", 80))
    if mode == "kick" then
        return false, ban_text(b)
    end
    if mode == "alert" then
        alert_staff(string.format("Banned player %s (%s) is joining.", clean(p.name, 32), h or "guest"))
    end
    return nil
end

-- A handler that errors lets the player in, so a mistake here must not
-- end as a refused or a broken join. The join fallback below still looks.
on("player_connecting", function(p)
    local ok, a, b = pcall(gate, p)
    if not ok then
        print("[phantomprotocol] join gate error, letting them in: " .. tostring(a))
        return nil
    end
    if a == false then
        return false, b
    end
    return nil
end)

-- watchlist mode: off = ignored, log = evidence only, alert (or kick) =
-- evidence and staff told. A watch never refuses a join.
local function joined(p)
    if cfg.enabled == false then
        return
    end
    local ids = identity(p)
    local h, l4 = tag(ids)
    if (checks.banlist or "kick") == "kick" then
        local b = banned_entry(ids)
        if b then
            note("banlist", p.name, h, l4, "banned player got past the gate, kicked")
            kick(p.id, ban_text(b))
            return
        end
    end
    if remember(p, ids, h, l4) then
        save("known", known)
    end
    local wm = checks.watchlist or "alert"
    if wm ~= "off" then
        local i = find_entry(watch, ids)
        if i then
            local w = watch[i]
            note("watchlist", p.name, h, l4, "watched player joined: " .. clean(w.reason or "", 80))
            if wm ~= "log" then
                alert_staff(string.format("Watchlist: #%d %s (%s) joined. Reason: %s",
                    p.id, clean(p.name, 32), h or "guest", clean(w.reason or "", 80)), p.id)
            end
        end
    end
end

on("player_joined", function(p)
    local ok, err = pcall(joined, p)
    if not ok then
        print("[phantomprotocol] join check error: " .. tostring(err))
    end
end)

-- Staff commands -----------------------------------------------------------------------

local function online_pool()
    local pool = {}
    for _, p in ipairs(players() or {}) do
        local ids = identity(p)
        local h, l4 = tag(ids)
        pool[#pool + 1] = { id = p.id, name = clean(p.name, 32), ids = ids, h = h, l4 = l4 }
    end
    return pool
end

local function list_pool(list)
    local pool = {}
    for i, e in ipairs(list) do
        pool[#pool + 1] = { idx = i, name = clean(e.name or "?", 32), ids = e.ids or {}, h = e.h, l4 = e.l4,
            reason = e.reason }
    end
    return pool
end

-- One entry for `arg` (a #id, a hash, or a name), or nil and the list
-- of entries when several match.
local function match(arg, pool)
    local q = string.lower(arg)
    local num = tonumber((string.gsub(q, "^#", "")))
    if num then
        for _, e in ipairs(pool) do
            if e.id and e.id == num then
                return e
            end
        end
    end
    for _, e in ipairs(pool) do
        if e.h and e.h == q then
            return e
        end
    end
    local exact, part = {}, {}
    for _, e in ipairs(pool) do
        local n = string.lower(e.name)
        if n == q then
            exact[#exact + 1] = e
        elseif string.find(n, q, 1, true) then
            part[#part + 1] = e
        end
    end
    if #exact == 1 then
        return exact[1]
    end
    if #exact > 1 then
        return nil, exact
    end
    if #part == 1 then
        return part[1]
    end
    if #part > 1 then
        return nil, part
    end
    return nil, nil
end

local function say_many(src, many)
    local parts = {}
    for i = 1, math.min(#many, 5) do
        local e = many[i]
        local who = e.name .. " (" .. (e.h or "guest") .. ")"
        if e.id then
            who = "#" .. e.id .. " " .. who
        end
        parts[#parts + 1] = who
    end
    reply(src, "Several match: " .. table.concat(parts, ", ") .. ". Use the id or the hash.")
end

-- Finds a player to act on: online first, then recently seen.
local function resolve(src, arg)
    local who, many = match(arg, online_pool())
    if who then
        return who
    end
    if many then
        say_many(src, many)
        return nil
    end
    who, many = match(arg, list_pool(known))
    if who then
        return who
    end
    if many then
        say_many(src, many)
    else
        reply(src, "No player matches \"" .. clean(arg, 32) .. "\".")
    end
    return nil
end

-- Finds an entry in a saved list (bans or watch).
local function resolve_in(src, arg, list, what)
    local who, many = match(arg, list_pool(list))
    if who then
        return who
    end
    if many then
        say_many(src, many)
    else
        reply(src, "Nobody on the " .. what .. " matches \"" .. clean(arg, 32) .. "\".")
    end
    return nil
end

local function actor(src)
    if src == 0 then
        return "console"
    end
    local p = player(src)
    return clean(p and p.name or "staff", 32)
end

local function when_text(e)
    if e.expires then
        return "until " .. stamp(e.expires)
    end
    return "permanent"
end

local function cmd_ban(src, args)
    if not args[2] then
        reply(src, "Usage: /protocol ban <player> [days] [reason]")
        return
    end
    local who = resolve(src, args[2])
    if not who then
        return
    end
    if #who.ids == 0 then
        reply(src, who.name .. " has no key or Fluxer account (a guest), so a ban can't hold. Use kick.")
        return
    end
    if who.id and who.id == src then
        reply(src, "You can't ban yourself.")
        return
    end
    if who.id and is_admin(who.id) then
        reply(src, who.name .. " is an admin. Take their admin away first.")
        return
    end
    local days = nil
    local first = 3
    local d = tonumber(args[3])
    if d and d > 0 and d == math.floor(d) then
        days = d
        first = 4
    end
    if days and days > MAX_BAN_DAYS then
        reply(src, "Most is " .. MAX_BAN_DAYS .. " days. Leave days off for a permanent ban.")
        return
    end
    local reason = clean(table.concat(args, " ", first), 100)
    if reason == "" then
        reason = "No reason given"
    end
    prune_bans()
    local t = os.time()
    local entry = { h = who.h, l4 = who.l4, ids = who.ids, name = who.name, reason = reason, by = actor(src), at = t }
    if days then
        entry.expires = t + days * 86400
    end
    local verb = "Banned"
    local i = find_entry(bans, who.ids)
    if i then
        entry.ids = union(bans[i].ids, who.ids)
        entry.h = bans[i].h or who.h
        entry.l4 = bans[i].l4 or who.l4
        bans[i] = entry
        verb = "Updated the ban on"
    else
        bans[#bans + 1] = entry
    end
    local saved = save("bans", bans)
    note("ban", who.name, entry.h, entry.l4, "by " .. entry.by .. ", " .. when_text(entry) .. ": " .. reason, true)
    if who.id then
        kick(who.id, ban_text(entry))
    end
    local text = string.format("%s %s (%s), %s: %s", verb, who.name, entry.h or "guest", when_text(entry), reason)
    if not saved then
        text = text .. " Not saved to disk: see the console."
    end
    reply(src, text)
end

local function cmd_unban(src, args)
    if not args[2] then
        reply(src, "Usage: /protocol unban <player or hash>")
        return
    end
    prune_bans()
    local who = resolve_in(src, args[2], bans, "ban list")
    if not who then
        return
    end
    table.remove(bans, who.idx)
    save("bans", bans)
    note("unban", who.name, who.h, who.l4, "by " .. actor(src), true)
    reply(src, string.format("Unbanned %s (%s).", who.name, who.h or "guest"))
end

local function cmd_bans(src)
    prune_bans()
    if #bans == 0 then
        reply(src, "No active bans.")
        return
    end
    reply(src, string.format("%d active bans, newest first:", #bans))
    local shown = 0
    for i = #bans, 1, -1 do
        if shown >= 15 then
            break
        end
        local b = bans[i]
        reply(src, string.format("%s %s - %s - %s", b.h or "?", clean(b.name or "?", 32), when_text(b),
            clean(b.reason or "", 80)))
        shown = shown + 1
    end
    if #bans > shown then
        reply(src, string.format("...and %d more.", #bans - shown))
    end
end

local function cmd_watch(src, args)
    if not args[2] then
        reply(src, "Usage: /protocol watch <player> [reason]")
        return
    end
    local who = resolve(src, args[2])
    if not who then
        return
    end
    if #who.ids == 0 then
        reply(src, who.name .. " has no key or Fluxer account (a guest), so a watch can't hold.")
        return
    end
    local reason = clean(table.concat(args, " ", 3), 100)
    if reason == "" then
        reason = "No reason given"
    end
    local entry = { h = who.h, l4 = who.l4, ids = who.ids, name = who.name, reason = reason, by = actor(src),
        at = os.time() }
    local i = find_entry(watch, who.ids)
    if i then
        entry.ids = union(watch[i].ids, who.ids)
        entry.h = watch[i].h or who.h
        entry.l4 = watch[i].l4 or who.l4
        watch[i] = entry
    else
        watch[#watch + 1] = entry
    end
    save("watch", watch)
    note("watch", who.name, entry.h, entry.l4, "by " .. entry.by .. ": " .. reason, true)
    reply(src, string.format("Watching %s (%s): %s", who.name, entry.h or "guest", reason))
end

local function cmd_unwatch(src, args)
    if not args[2] then
        reply(src, "Usage: /protocol unwatch <player or hash>")
        return
    end
    local who = resolve_in(src, args[2], watch, "watchlist")
    if not who then
        return
    end
    table.remove(watch, who.idx)
    save("watch", watch)
    note("unwatch", who.name, who.h, who.l4, "by " .. actor(src), true)
    reply(src, string.format("No longer watching %s (%s).", who.name, who.h or "guest"))
end

local function cmd_watchlist(src)
    if #watch == 0 then
        reply(src, "Nobody is on the watchlist.")
        return
    end
    reply(src, string.format("%d on the watchlist, newest first:", #watch))
    local shown = 0
    for i = #watch, 1, -1 do
        if shown >= 15 then
            break
        end
        local w = watch[i]
        reply(src, string.format("%s %s - %s", w.h or "?", clean(w.name or "?", 32), clean(w.reason or "", 80)))
        shown = shown + 1
    end
    if #watch > shown then
        reply(src, string.format("...and %d more.", #watch - shown))
    end
end

local SUBS = {
    ban = cmd_ban,
    unban = cmd_unban,
    bans = cmd_bans,
    watch = cmd_watch,
    unwatch = cmd_unwatch,
    watchlist = cmd_watchlist,
}

register_command("protocol", function(source, args)
    if source ~= 0 and not is_admin(source) then
        return
    end
    local f = SUBS[string.lower(args[1] or "")]
    if not f then
        reply(source, "Phantom Protocol: unknown command. Try /protocolhelp")
        return
    end
    local ok, err = pcall(f, source, args)
    if not ok then
        print("[phantomprotocol] command error: " .. tostring(err))
        reply(source, "Something went wrong. Check the server console.")
    end
end, {
    help = "Phantom Protocol staff commands",
    restricted = true,
    usage = "/protocol <ban|unban|bans|watch|unwatch|watchlist> ...",
    details = {
        "ban: player id, hash or name, then optional days, then a reason",
        "unban: a player's name or hash from /protocol bans",
        "bans: the active ban list",
        "watch: alert staff when this player joins",
        "unwatch: take a player off the watchlist",
        "watchlist: who is watched",
    },
    complete = { { "ban", "unban", "bans", "watch", "unwatch", "watchlist" } },
})

register_command("protocolhelp", function(source)
    for _, line in ipairs(HELP) do
        reply(source, line)
    end
end, { help = "Phantom Protocol help", restricted = true })

-- Start ------------------------------------------------------------------------------------

-- Players already online when this resource starts were never at the
-- gate: look at them once, and remember them for the ban command.
local function sweep()
    if cfg.enabled == false then
        return
    end
    local changed = false
    for _, p in ipairs(players() or {}) do
        local ids = identity(p)
        local h, l4 = tag(ids)
        local b = nil
        if (checks.banlist or "kick") == "kick" then
            b = banned_entry(ids)
        end
        if b then
            note("banlist", p.name, h, l4, "banned player was already online, kicked")
            kick(p.id, ban_text(b))
        elseif remember(p, ids, h, l4) then
            changed = true
        end
    end
    if changed then
        save("known", known)
    end
end

if cfg.enabled == false then
    print("[phantomprotocol] Phantom Protocol is disabled "
        .. "in config.luau. Created by BlckPhantom.")
else
    prune_bans()
    set_timeout(1000, sweep)
    print("[phantomprotocol] Phantom Protocol v0.1.0 ready. "
        .. "Created by BlckPhantom. Log-only by default, "
        .. "nothing auto-bans. " .. #bans .. " bans, " .. #watch .. " watched.")
end
