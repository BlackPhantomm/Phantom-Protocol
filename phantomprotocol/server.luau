-- Phantom Protocol server: flags, evidence, staff alerts.
-- Created by BlckPhantom
-- Server only, no client script. Log-only by default.
-- Nothing here auto-bans. Bans are staff decisions.
--
-- Early build. The checks land piece by piece:
-- join gate, impossible travel with the score, webhook alerts, and
-- the event protection API for other scripts (this piece).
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
    "/protocol flags <player>, score <player>, recent [count]",
    "/protocol clear <player> (clears score and flags)",
    "/protocol webhooktest (sends a test to your webhooks)",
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

-- A config number, or `default` when it is missing or not a number.
local function num(v, default)
    v = tonumber(v)
    if v == nil then
        return default
    end
    return v
end

local function round(n)
    return math.floor(n + 0.5)
end

-- Month-day and time of a saved moment, UTC.
local function clock(t)
    local ok, s = pcall(os.date, "!%m-%d %H:%M", t)
    if ok and s then
        return s
    end
    return tostring(t)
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
local function note(check, name, h, l4, detail, force, score)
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
    evidence[#evidence + 1] = { t = t, check = check, name = name, h = h, l4 = l4, detail = detail,
        score = score and round(score) or nil }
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

-- Webhooks -----------------------------------------------------------------------
-- Alerts can also go to a Discord or Fluxer channel (webhook_destination).
-- The address of a webhook is a secret: it is never printed or saved, and
-- a failure names only the host. Only a name, the short hash, the last 4
-- characters and the detail go out. Never a key.

local HOOKS = {
    -- no_pings: send allowed_mentions with nothing allowed. Fluxer pings
    -- nobody when it is left out, so it is left out there.
    discord = { label = "Discord", convar = "protocol_discord_webhook", field = "discord_webhook", no_pings = true },
    fluxer = { label = "Fluxer", convar = "protocol_fluxer_webhook", field = "fluxer_webhook", no_pings = false },
}
local HOOK_NAME = "Phantom Protocol"
local WEBHOOK_MAX = 900         -- bytes of text, so even all "@" stays under 2000
local WEBHOOK_BACKOFF = 300     -- seconds between printed failures of one webhook
local WEBHOOK_TEST_WAIT = 10    -- seconds between two /protocol webhooktest

local hook_sent = {}            -- when the recent webhooks went out, for the per-minute cap
local hook_last = {}            -- per player: when a webhook last went out
local hook_last_count = 0
local hook_failed = {}          -- per hook: when a failure was last printed
local hook_test_at = 0

local function destinations()
    local d = string.lower(tostring(cfg.webhook_destination or "none"))
    if d == "discord" then
        return { "discord" }
    elseif d == "fluxer" then
        return { "fluxer" }
    elseif d == "both" then
        return { "discord", "fluxer" }
    end
    return {}
end

-- The address of one hook and its host. Without one, nil and what is wrong.
-- [convars] in server.toml win over config.luau.
local function hook_target(name)
    local def = HOOKS[name]
    local url
    if convar and convar.get then
        local ok, v = pcall(convar.get, def.convar, "")
        if ok and type(v) == "string" then
            url = v
        end
    end
    if url == nil or url == "" then
        url = cfg[def.field]
    end
    if type(url) ~= "string" then
        return nil, "no address set"
    end
    url = string.gsub(url, "^%s+", "")
    url = string.gsub(url, "%s+$", "")
    if url == "" then
        return nil, "no address set (" .. def.convar .. " in [convars], or " .. def.field .. " in config.luau)"
    end
    local host = #url <= 1024 and not string.find(url, "[%s%c]") and string.match(url, "^https://([%w%.%-]+):?%d*/%S+$")
    if not host then
        return nil, "the address must be one https:// webhook address with no spaces"
    end
    return url, host
end

-- Error text with every address taken out, and the secret part of this
-- hook's own as well. Only this ever reaches the console or a staff reply.
local function scrub(text, url)
    text = clean(text, 200)
    text = string.gsub(text, "https?://%S+", "[address]")
    if url then
        local secrets = { string.match(url, "^https://[^/]+(/.+)$") or "", string.match(url, "([^/]+)/?$") or "" }
        for _, secret in ipairs(secrets) do
            if #secret >= 8 then
                local a, b = string.find(text, secret, 1, true)
                while a do
                    text = string.sub(text, 1, a - 1) .. "[hidden]" .. string.sub(text, b + 1)
                    a, b = string.find(text, secret, a + 8, true)
                end
            end
        end
    end
    return text
end

-- What goes in a message: one line, no ping, and nothing that looks like a key.
local function hook_text(text)
    text = clean(text, WEBHOOK_MAX)
    text = string.gsub(text, "key:%S+", "key:[hidden]")
    text = string.gsub(text, "@", "@\u{200B}")
    return text
end

-- The JSON body, or nil. The text is encoded on its own because an empty
-- table would encode as {} and not [] for allowed_mentions.
local function hook_body(def, text)
    local function build(t)
        local body = '{"content":' .. json.encode(t) .. ',"username":"' .. HOOK_NAME .. '"'
        if def.no_pings then
            body = body .. ',"allowed_mentions":{"parse":[]}'
        end
        return body .. "}"
    end
    local ok, body = pcall(build, text)
    if ok then
        return body
    end
    -- A cut off multi-byte character can fail to encode: send plain ASCII.
    ok, body = pcall(build, (string.gsub(text, "[\128-\255]", "?")))
    if ok then
        return body
    end
    return nil
end

-- Sends `text` to one hook. done(ok, why) runs once, later for a request,
-- at once when nothing could be sent. `why` never holds an address.
local function send_one(name, text, done)
    local def = HOOKS[name]
    local url, host = hook_target(name)
    if not url then
        done(false, host)
        return
    end
    if not (http and http.request and json and json.encode) then
        done(false, "this server has no http.request or json (older FasterMP build?)")
        return
    end
    local body = hook_body(def, text)
    if not body then
        done(false, "the message could not be turned into JSON")
        return
    end
    local ok, err = pcall(http.request, {
        url = url,
        method = "POST",
        headers = { ["Content-Type"] = "application/json" },
        body = body,
    }, function(status, _, _, why)
        status = tonumber(status) or 0
        if status >= 200 and status < 300 then
            done(true, "status " .. status)
        elseif status == 0 then
            done(false, scrub(why or "no reply", url))
        elseif status == 429 then
            done(false, "rate limited by " .. host .. " (429)")
        else
            done(false, "answered " .. status)
        end
    end)
    if not ok then
        done(false, scrub(err, url))
    end
end

-- Prints a failure, but not more than once in WEBHOOK_BACKOFF seconds per hook.
local function hook_failure(name, why)
    local t = os.time()
    if hook_failed[name] and t - hook_failed[name] < WEBHOOK_BACKOFF then
        return
    end
    hook_failed[name] = t
    local def = HOOKS[name]
    if not def then
        print("[phantomprotocol] webhook " .. why .. ".")
        return
    end
    local url, host = hook_target(name)
    local line = string.format("[phantomprotocol] %s webhook not delivered: %s.", def.label, why)
    if url and (string.find(why, "not allowed", 1, true) or string.find(why, "network off", 1, true)) then
        line = line .. string.format(" The server owner must add %s to [network] allow in server.toml, "
            .. "then restart the server.", host)
    end
    print(line)
end

-- At most webhook_per_minute messages a minute in all.
local function under_cap()
    local t = os.time()
    local keep = {}
    for _, s in ipairs(hook_sent) do
        if t - s < 60 then
            keep[#keep + 1] = s
        end
    end
    hook_sent = keep
    if #hook_sent >= math.floor(num(cfg.webhook_per_minute, 20)) then
        return false
    end
    hook_sent[#hook_sent + 1] = t
    return true
end

-- Sends `text` for the player `who` (the short hash, or "guest:<id>") to
-- every destination in config. One per player per webhook_cooldown_s, except
-- `force` (a kick is always sent). The per-minute cap holds for everything.
-- Returns whether it was sent.
local function webhook(who, text, force)
    local list = destinations()
    if #list == 0 then
        return false
    end
    local t = os.time()
    if not force and hook_last[who] and t - hook_last[who] < num(cfg.webhook_cooldown_s, 300) then
        return false
    end
    if not under_cap() then
        hook_failure("cap", "messages held back: more than webhook_per_minute in a minute")
        return false
    end
    if hook_last_count > 2000 then
        hook_last = {}
        hook_last_count = 0
    end
    if not hook_last[who] then
        hook_last_count = hook_last_count + 1
    end
    hook_last[who] = t
    local msg = hook_text(text)
    for _, name in ipairs(list) do
        send_one(name, msg, function(ok, why)
            if not ok then
                hook_failure(name, why)
            end
        end)
    end
    return true
end

-- Said once at start: where webhooks go, or what is wrong with the setup.
local function check_webhooks()
    local d = string.lower(tostring(cfg.webhook_destination or "none"))
    if d == "none" then
        return
    end
    local list = destinations()
    if #list == 0 then
        print("[phantomprotocol] note: webhook_destination \"" .. clean(d, 20)
            .. "\" is not none, discord, fluxer or both. No webhooks will be sent.")
        return
    end
    if not (http and http.request and json and json.encode) then
        print("[phantomprotocol] note: webhooks need http.request and json, and this server has not got them. "
            .. "No webhooks will be sent.")
        return
    end
    for _, name in ipairs(list) do
        local url, host = hook_target(name)
        if url then
            print(string.format("[phantomprotocol] %s webhook is set (host %s). The server owner must allow that "
                .. "host in [network] in server.toml. /protocol webhooktest checks it.", HOOKS[name].label, host))
        else
            print(string.format("[phantomprotocol] note: %s webhook: %s.", HOOKS[name].label, host))
        end
    end
end

-- Tells the other server resources about a flag. They hear
-- "phantomprotocol:flagged" with a summary: id, name, check, detail, score
-- and the short hash. Never a key.
local publish_said = false
local function publish(id, name, h, check, detail, total)
    if not emit then
        return
    end
    local ok, err = pcall(emit, "phantomprotocol:flagged", {
        id = id,
        name = clean(name, 32),
        check = check,
        detail = clean(detail, 160),
        score = round(total),
        hash = h,
    })
    if not ok and not publish_said then
        publish_said = true
        print("[phantomprotocol] could not emit phantomprotocol:flagged: " .. clean(tostring(err), 120))
    end
end

-- Score ------------------------------------------------------------------------
-- Each kind of flag adds its weight to its own part of a player's score.
-- No part grows past cap_per_check, and the whole score fades by
-- decay_per_hour. Scores are kept by the short hash, so they survive a
-- reconnect and a restart. A guest's score lives only while they are on.

local function limits()
    local sc = cfg.score or {}
    return num(sc.alert_at, 50), num(sc.kick_at, 100), num(sc.cap_per_check, 30), num(sc.decay_per_hour, 10)
end

local scores = load_list("scores")
for k, s in pairs(scores) do
    if type(s) ~= "table" or type(s.parts) ~= "table" then
        scores[k] = nil
    end
end
local alerted = {}

local function total_of(s)
    local n = 0
    for _, v in pairs(s.parts) do
        n = n + v
    end
    return n
end

-- Takes off what has faded since the score was last looked at, spread
-- over the parts in proportion so each keeps its share.
local function decay(s)
    local _, _, _, per_hour = limits()
    local t = os.time()
    local lost = per_hour * (t - (s.t or t)) / 3600
    s.t = t
    if lost <= 0 then
        return
    end
    local total = total_of(s)
    if total <= 0 then
        return
    end
    local left = total - lost
    if left <= 0 then
        s.parts = {}
        return
    end
    local f = left / total
    for k, v in pairs(s.parts) do
        s.parts[k] = v * f
    end
end

local function current_score(key)
    local s = scores[key]
    if not s then
        return 0
    end
    decay(s)
    return total_of(s)
end

-- Saves the scores that are still above nothing. Guests are not saved.
local function save_scores()
    local out = {}
    for k, s in pairs(scores) do
        if string.sub(k, 1, 6) ~= "guest:" then
            decay(s)
            if total_of(s) >= 0.5 then
                out[k] = s
            else
                scores[k] = nil
            end
        end
    end
    save("scores", out)
end

-- One flag: evidence, score, and what the check's mode does with it.
-- log = evidence only. alert = also tells staff once the score reaches
-- alert_at. kick = also kicks at kick_at. Nothing here bans.
local function add_flag(id, name, h, l4, check, detail, weight)
    local mode = checks[check] or "log"
    if mode == "off" then
        return
    end
    local alert_at, kick_at, cap = limits()
    local key = h or ("guest:" .. id)
    local s = scores[key]
    if not s then
        s = { parts = {}, t = os.time() }
        scores[key] = s
    end
    s.name = clean(name, 32)
    s.l4 = l4
    decay(s)
    weight = weight or num(cfg.weights and cfg.weights[check], 0)
    s.parts[check] = math.min(cap, (s.parts[check] or 0) + weight)
    local total = total_of(s)
    note(check, name, h, l4, string.format("%s [score %d]", detail, round(total)), true, total)
    save_scores()
    publish(id, name, h, check, detail, total)
    if mode == "log" then
        return
    end
    if total >= alert_at then
        if not alerted[key] then
            alerted[key] = true
            alert_staff(clean(string.format("Protocol: #%d %s (%s) score %d. %s",
                id, clean(name, 32), h or "guest", round(total), detail), 190))
            webhook(key, string.format("Protocol alert: #%d %s (%s ..%s) score %d. %s",
                id, clean(name, 32), h or "guest", l4 or "-", round(total), clean(detail, 160)))
        end
    else
        alerted[key] = nil
    end
    if mode == "kick" and total >= kick_at then
        note("kick", name, h, l4, string.format("score %d reached %d", round(total), kick_at), true)
        -- Always sent: an alert at the same moment must not hide the kick.
        webhook(key, string.format("Protocol kick: #%d %s (%s ..%s) score %d reached %d. %s",
            id, clean(name, 32), h or "guest", l4 or "-", round(total), round(kick_at), clean(detail, 160)), true)
        kick(id, cfg.kick_message or ("Kicked by Phantom Protocol. " .. CREDIT))
    end
end

-- Said once at start when a setting can never do what it says: even every
-- scored check at its cap would stay under the alert or kick score.
local function warn_thresholds()
    local alert_at, kick_at, cap = limits()
    local kinds, wants_alert, wants_kick = 0, false, false
    for _, name in ipairs({ "travel", "event_flood", "reported" }) do
        local mode = checks[name] or "log"
        if mode ~= "off" and num(cfg.weights and cfg.weights[name], 0) > 0 then
            kinds = kinds + 1
        end
        if mode == "alert" or mode == "kick" then
            wants_alert = true
        end
        if mode == "kick" then
            wants_kick = true
        end
    end
    local most = cap * kinds
    if wants_kick and most < kick_at then
        print(string.format("[phantomprotocol] note: kick mode can't fire. All scored checks at their cap total %d, "
            .. "under kick_at %d. Raise cap_per_check or lower kick_at in config.luau.", round(most), round(kick_at)))
    end
    if wants_alert and most < alert_at then
        print(string.format("[phantomprotocol] note: staff alerts can't fire. All scored checks at their cap total %d, "
            .. "under alert_at %d. Raise cap_per_check or lower alert_at in config.luau.", round(most), round(alert_at)))
    end
end

-- Event protection ---------------------------------------------------------------
-- Other scripts reach this through call("phantomprotocol", name, ...):
-- flag, allow, score, limit_event, is_watched (expect_teleport is with the
-- travel check). A server script can also emit "phantom:flag" or
-- "phantomprotocol:report". A flag from a script is always the "reported"
-- check, so a script can't raise one under travel, the ban list or any
-- other check it doesn't own. Net events a player sends too fast are
-- dropped by the platform (net.limit) and net_limited turns that into an
-- event_flood flag. Nothing here bans or kicks on its own.

local REPORT_COOLDOWN = 5     -- seconds between flags from scripts, per player and label
local FLOOD_COOLDOWN = 60     -- seconds between event_flood flags, per player and event
local BUCKET_NAMES_MAX = 32   -- allow() names kept per player
local NAME_MAX = 64

-- Returns a function: true when `key` was not seen in the last `secs`
-- seconds (and marks it seen now), false inside the cooldown.
local function new_cooldown(secs)
    local seen, count = {}, 0
    return function(key)
        local t = now()
        if seen[key] and t - seen[key] < secs then
            return false
        end
        if count > 2000 then
            seen, count = {}, 0
        end
        if not seen[key] then
            count = count + 1
        end
        seen[key] = t
        return true
    end
end
local report_ok = new_cooldown(REPORT_COOLDOWN)
local flood_ok = new_cooldown(FLOOD_COOLDOWN)

local buckets = {}            -- [player id] = { names = { [name] = bucket }, n = count }
local said = {}               -- lines already printed once

local function say_once(text)
    if not said[text] then
        said[text] = true
        print("[phantomprotocol] " .. text)
    end
end

-- The online player behind an id: record, ids, short hash, last 4.
local function who_is(id)
    if type(id) ~= "number" then
        return nil
    end
    local p = player(id)
    if type(p) ~= "table" then
        return nil
    end
    local ids = identity(p)
    local h, l4 = tag(ids)
    return p, ids, h, l4
end

-- A flag from another script. `label` says what it caught; weight is
-- optional and never more than cap_per_check.
local function report(id, label, detail, weight)
    if cfg.enabled == false then
        return false, "Phantom Protocol is disabled"
    end
    if (checks.reported or "log") == "off" then
        return false, "the reported check is off in config.luau"
    end
    local p, _, h, l4 = who_is(id)
    if not p then
        return false, "no such player online"
    end
    label = clean(label, 24)
    detail = clean(detail, 120)
    local key = h or ("guest:" .. id)
    if not report_ok(key .. "|" .. label) then
        return false, "too fast: one flag per player and label every " .. REPORT_COOLDOWN .. " seconds"
    end
    local text = detail
    if label ~= "" and label ~= "reported" then
        text = detail ~= "" and (label .. ": " .. detail) or label
    end
    if text == "" then
        text = "reported by a script"
    end
    local w = tonumber(weight)
    if w == nil or w ~= w then
        w = nil
    else
        local _, _, cap = limits()
        w = math.min(cap, math.max(0, w))
    end
    add_flag(p.id, p.name, h, l4, "reported", text, w)
    return true
end

-- Token bucket: `count` uses at once, refilled evenly over `seconds`.
-- true = go ahead, false = over the limit (and an event_flood flag, at most
-- once a minute per player and name). A wrong call is let through, since
-- a mistake here must not stop a shop from working.
local function allow(id, name, count, seconds)
    if cfg.enabled == false then
        return true
    end
    count, seconds = tonumber(count), tonumber(seconds)
    if type(id) ~= "number" or type(name) ~= "string" or name == "" or #name > NAME_MAX
        or count == nil or seconds == nil or count ~= count or seconds ~= seconds
        or count < 1 or count > 1000 or seconds <= 0 or seconds > 3600 then
        say_once("allow() needs (player id, name, count 1 to 1000, seconds above 0 up to 3600). Letting it through.")
        return true
    end
    count = math.floor(count)
    local mine = buckets[id]
    if not mine then
        if type(player(id)) ~= "table" then
            return true
        end
        mine = { names = {}, n = 0 }
        buckets[id] = mine
    end
    local t = now()
    local b = mine.names[name]
    if not b then
        if mine.n >= BUCKET_NAMES_MAX then
            say_once("allow() is tracking " .. BUCKET_NAMES_MAX .. " names for a player already. Letting new ones through.")
            return true
        end
        b = { tokens = count, t = t }
        mine.names[name] = b
        mine.n = mine.n + 1
    end
    b.tokens = math.min(count, b.tokens + (t - b.t) * count / seconds)
    b.t = t
    if b.tokens >= 1 then
        b.tokens = b.tokens - 1
        return true
    end
    local p, _, h, l4 = who_is(id)
    if p then
        if flood_ok((h or ("guest:" .. id)) .. "|" .. name) then
            add_flag(p.id, p.name, h, l4, "event_flood",
                string.format("%s refused: over %g in %g s", clean(name, 40), count, seconds))
        end
    end
    return false
end

local function score_of(id)
    local p, _, h = who_is(id)
    if not p then
        return 0
    end
    return round(current_score(h or ("guest:" .. id)))
end

-- Sets a platform limit on one net event: each player at most `count`
-- times in `ms` milliseconds. They last until Phantom Protocol restarts,
-- so call it again when your own script starts.
local function limit_event(name, count, ms)
    if type(name) ~= "string" or name == "" or #name > 128 then
        return false, "name must be a net event name"
    end
    if type(count) ~= "number" or type(ms) ~= "number" then
        return false, "count and ms must be numbers"
    end
    if not (net and net.limit) then
        return false, "this server has no net.limit"
    end
    local ok, err = pcall(net.limit, name, count, ms)
    if not ok then
        return false, clean(tostring(err), 120)
    end
    return true
end

local function is_watched(id)
    local p, ids = who_is(id)
    if not p or #ids == 0 then
        return false
    end
    return find_entry(watch, ids) ~= nil
end

-- What other resources may call. A mistake inside never reaches them as a
-- crash: they get nil and a reason (allow gets true, as above).
local function guarded(name, fn, on_error)
    provide(name, function(...)
        local ok, a, b = pcall(fn, ...)
        if not ok then
            print("[phantomprotocol] " .. name .. " error: " .. clean(tostring(a), 160))
            return on_error, "error inside phantomprotocol"
        end
        return a, b
    end)
end
guarded("flag", report, false)
guarded("allow", allow, true)
guarded("score", score_of, 0)
guarded("limit_event", limit_event, false)
guarded("is_watched", is_watched, false)

local function reported_by_event(id, label, detail, weight)
    local ok, err = pcall(report, id, label, detail, weight)
    if not ok then
        print("[phantomprotocol] flag event error: " .. clean(tostring(err), 160))
    end
end
on("phantom:flag", reported_by_event)
on("phantomprotocol:report", reported_by_event)

on("net_limited", function(id, name)
    if cfg.enabled == false then
        return
    end
    local ok, err = pcall(function()
        local p, _, h, l4 = who_is(id)
        if not p then
            return
        end
        name = clean(name, 40)
        if flood_ok((h or ("guest:" .. id)) .. "|" .. name) then
            add_flag(p.id, p.name, h, l4, "event_flood", name .. " sent too fast and was dropped")
        end
    end)
    if not ok then
        print("[phantomprotocol] net_limited error: " .. clean(tostring(err), 160))
    end
end)

-- The limits from event_limits in config, set once at start.
local function apply_event_limits()
    local list = cfg.event_limits
    if type(list) ~= "table" or #list == 0 then
        return
    end
    if not (net and net.limit) then
        print("[phantomprotocol] note: event_limits are set but this server has no net.limit. None applied.")
        return
    end
    local applied = 0
    for i, e in ipairs(list) do
        if type(e) == "table" and type(e.name) == "string" and e.name ~= ""
            and type(e.count) == "number" and type(e.ms) == "number" then
            local ok, err = pcall(net.limit, e.name, e.count, e.ms)
            if ok then
                applied = applied + 1
            else
                print(string.format("[phantomprotocol] note: event_limits #%d (%s) refused: %s",
                    i, clean(e.name, 40), clean(tostring(err), 120)))
            end
        else
            print(string.format("[phantomprotocol] note: event_limits #%d needs name, count and ms. Skipped.", i))
        end
    end
    print(string.format("[phantomprotocol] %d of %d event limits set.", applied, #list))
end

-- Impossible travel ----------------------------------------------------------------
-- Every poll_ms the server looks at where each player says they are. A
-- jump bigger than their speed, a slack, and their ping allow is a flag.
-- Position is the player's own claim, so this catches a teleport across
-- the map, not a careful cheater who moves slowly. Distance is flat
-- (x and y), so falling and climbing never flag.

local travel_state = {}
local travel_errors = 0

-- A fresh player is left alone for join_s while their game settles.
local function start_travel(id)
    local g = cfg.grace or {}
    travel_state[id] = { grace_until = now() + num(g.join_s, 15) }
end

local function state_of(id)
    local st = travel_state[id]
    if not st then
        st = {}
        travel_state[id] = st
    end
    return st
end

-- A script that is about to move a player calls this first, so the jump
-- is not a flag. Other resources reach it as call("phantomprotocol",
-- "expect_teleport", id, seconds).
local function expect_teleport(id, seconds)
    if type(id) ~= "number" then
        return false
    end
    state_of(id).tp_until = now() + math.min(60, math.max(1, num(seconds, 10)))
    return true
end
provide("expect_teleport", expect_teleport)

on("player_left", function(p)
    if type(p) ~= "table" then
        return
    end
    travel_state[p.id] = nil
    buckets[p.id] = nil
    scores["guest:" .. p.id] = nil
    alerted["guest:" .. p.id] = nil
end)

-- A player who is down is not checked: their game moves them when they
-- come back, and the respawn grace covers that.
on("player_died", function(p)
    if type(p) == "table" then
        state_of(p.id).dead = true
    end
end)

on("player_respawned", function(p)
    if type(p) ~= "table" then
        return
    end
    local g = cfg.grace or {}
    local st = state_of(p.id)
    st.dead = false
    st.grace_until = now() + num(g.respawn_s, 10)
end)

-- Staff /bring and /tp move a player without any event a script can hear.
-- A jump that ends next to an online admin is taken as one of those.
local function near_admin(list, id, x, y, radius)
    if radius <= 0 then
        return false
    end
    for _, q in ipairs(list) do
        local pos = q.pos
        if q.id ~= id and type(pos) == "table" and type(pos.x) == "number" and type(pos.y) == "number"
            and is_admin(q.id) then
            local dx, dy = pos.x - x, pos.y - y
            if math.sqrt(dx * dx + dy * dy) <= radius then
                return true
            end
        end
    end
    return false
end

local function poll()
    if cfg.enabled == false then
        return
    end
    local tr = cfg.travel or {}
    local g = cfg.grace or {}
    local foot = num(tr.foot_mps, 15)
    local drive = num(tr.driver_mps, 90)
    local slack = num(tr.slack_m, 50)
    local min_flag = num(tr.min_flag_m, 120)
    local cooldown = num(tr.flag_cooldown_s, 10)
    local staff_m = num(tr.staff_move_m, 60)
    local zone_s = num(g.zone_s, 10)
    local skip_admins = cfg.exempt_admins ~= false
    local t = now()
    local list = players() or {}
    for _, p in ipairs(list) do
        local st = travel_state[p.id]
        if not st then
            st = { grace_until = t + num(g.join_s, 15) }
            travel_state[p.id] = st
        end
        local pos = p.pos
        if type(pos) == "table" and type(pos.x) == "number" and type(pos.y) == "number" then
            local x, y = pos.x, pos.y
            local in_car = type(p.car) == "table"
            local driver = in_car and p.car.driver == true
            if st.zone ~= nil and p.zone ~= st.zone then
                st.zone_until = t + zone_s
            end
            st.zone = p.zone
            local skip = st.dead == true
                or t < (st.grace_until or 0)
                or t < (st.tp_until or 0)
                or t < (st.zone_until or 0)
                or (in_car and not driver)
                or (skip_admins and is_admin(p.id))
            local dt = t - (st.t or t)
            if skip or st.x == nil or dt <= 0 or dt > 3 then
                -- Nothing to compare: start again from here.
                st.x, st.y, st.t, st.changed_at, st.driver = x, y, t, t, driver
            else
                local dx, dy = x - st.x, y - st.y
                local dist = math.sqrt(dx * dx + dy * dy)
                if dist < 0.5 then
                    st.t = t
                    st.driver = driver
                else
                    -- A player who stood still a while may have just not been
                    -- heard from, so the time allowed reaches back to when
                    -- they last moved, up to 5 seconds.
                    local span = math.max(dt, math.min(5, t - (st.changed_at or t)))
                    local fast = driver or st.driver == true
                    local speed = fast and drive or foot
                    local allowed = speed * (span + (tonumber(p.ping) or 0) / 1000) + slack
                    if dist > allowed and dist >= min_flag and t - (st.last_flag or -1e9) >= cooldown
                        and not near_admin(list, p.id, x, y, staff_m) then
                        st.last_flag = t
                        local h, l4 = tag(identity(p))
                        add_flag(p.id, p.name, h, l4, "travel", string.format(
                            "%d m in %.1f s %s (allowed %d m), ping %s, zone %s, from %d,%d to %d,%d",
                            round(dist), span, fast and "driving" or "on foot", round(allowed),
                            p.ping and tostring(p.ping) or "?", tostring(p.zone or "?"),
                            round(st.x), round(st.y), round(x), round(y)))
                    end
                    st.x, st.y, st.t, st.changed_at, st.driver = x, y, t, t, driver
                end
            end
        end
    end
end

local function start_travel_poll()
    if (checks.travel or "log") == "off" then
        return
    end
    set_interval(math.max(250, num(cfg.poll_ms, 1000)), function()
        local ok, err = pcall(poll)
        if not ok then
            travel_errors = travel_errors + 1
            if travel_errors == 1 or travel_errors % 60 == 0 then
                print("[phantomprotocol] travel check error (" .. travel_errors .. "): " .. tostring(err))
            end
        end
    end)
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
        webhook(h, string.format("Banned player %s (%s ..%s) was refused at the gate. Reason: %s",
            clean(p.name, 32), h, l4 or "-", clean(b.reason or "", 80)))
        return false, ban_text(b)
    end
    if mode == "alert" then
        alert_staff(string.format("Banned player %s (%s) is joining.", clean(p.name, 32), h or "guest"))
        webhook(h, string.format("Banned player %s (%s ..%s) is joining. Reason: %s",
            clean(p.name, 32), h, l4 or "-", clean(b.reason or "", 80)))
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
            webhook(h, string.format("Banned player %s (%s ..%s) got past the gate and was kicked. Reason: %s",
                clean(p.name, 32), h, l4 or "-", clean(b.reason or "", 80)))
            kick(p.id, ban_text(b))
            return
        end
    end
    start_travel(p.id)
    buckets[p.id] = nil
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
                webhook(h, string.format("Watchlist: #%d %s (%s ..%s) joined. Reason: %s",
                    p.id, clean(p.name, 32), h, l4 or "-", clean(w.reason or "", 80)))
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

-- Finds a player to act on: online first, then recently seen, then
-- (when `extra` gives a pool) anyone else the extra pool knows.
local function resolve(src, arg, extra)
    local pools = { online_pool, function() return list_pool(known) end }
    if extra then
        pools[#pools + 1] = extra
    end
    for _, make in ipairs(pools) do
        local who, many = match(arg, make())
        if who then
            return who
        end
        if many then
            say_many(src, many)
            return nil
        end
    end
    reply(src, "No player matches \"" .. clean(arg, 32) .. "\".")
    return nil
end

-- Everyone who has a saved score, for the commands that read scores.
local function score_pool()
    local pool = {}
    for k, s in pairs(scores) do
        if string.sub(k, 1, 6) ~= "guest:" then
            pool[#pool + 1] = { name = clean(s.name or "?", 32), ids = {}, h = k, l4 = s.l4 }
        end
    end
    return pool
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

-- Flags and score. These checks come from the player's own claims, so
-- staff read them as evidence, not proof.
local FLAG_CHECKS = { travel = true, event_flood = true, reported = true, watchlist = true, banlist = true }

local function key_of(who)
    if who.h then
        return who.h
    end
    if who.id then
        return "guest:" .. who.id
    end
    return nil
end

local function parts_text(s)
    local out = {}
    for k, v in pairs(s.parts) do
        if v >= 0.5 then
            out[#out + 1] = string.format("%s %d", k, round(v))
        end
    end
    table.sort(out)
    if #out == 0 then
        return "none"
    end
    return table.concat(out, ", ")
end

local function cmd_score(src, args)
    if not args[2] then
        reply(src, "Usage: /protocol score <player>")
        return
    end
    local who = resolve(src, args[2], score_pool)
    if not who then
        return
    end
    local key = key_of(who)
    local total = key and current_score(key) or 0
    local s = key and scores[key] or nil
    local alert_at, kick_at = limits()
    reply(src, string.format("%s (%s): score %d (%s). Alert at %d, kick at %d.", who.name, who.h or "guest",
        round(total), s and parts_text(s) or "none", round(alert_at), round(kick_at)))
end

local function cmd_flags(src, args)
    if not args[2] then
        reply(src, "Usage: /protocol flags <player>")
        return
    end
    local who = resolve(src, args[2], score_pool)
    if not who then
        return
    end
    local key = key_of(who)
    local total = key and current_score(key) or 0
    local s = key and scores[key] or nil
    reply(src, string.format("%s (%s ..%s): score %d (%s).", who.name, who.h or "guest", who.l4 or "-",
        round(total), s and parts_text(s) or "none"))
    if not who.h then
        reply(src, "Guests have no saved evidence. See /protocol recent.")
        return
    end
    local shown = 0
    for i = #evidence, 1, -1 do
        if shown >= 8 then
            break
        end
        local e = evidence[i]
        if e.h == who.h then
            reply(src, clean(clock(e.t) .. " " .. e.check .. " " .. (e.detail or ""), 190))
            shown = shown + 1
        end
    end
    if shown == 0 then
        reply(src, "No evidence lines.")
    end
end

local function cmd_recent(src, args)
    local n = math.floor(num(args[2], 10))
    if n ~= n or n < 1 then
        n = 1
    end
    if n > 25 then
        n = 25
    end
    if #evidence == 0 then
        reply(src, "No evidence saved yet.")
        return
    end
    reply(src, string.format("Newest %d of %d evidence lines (UTC):", math.min(n, #evidence), #evidence))
    local shown = 0
    for i = #evidence, 1, -1 do
        if shown >= n then
            break
        end
        local e = evidence[i]
        reply(src, clean(string.format("%s %s %s (%s) %s", clock(e.t), e.check, e.name or "?", e.h or "guest",
            e.detail or ""), 190))
        shown = shown + 1
    end
end

-- The appeal path: clears a player's score and their flags. Staff actions
-- (bans, watches, this clear) stay in the evidence as the record.
local function cmd_clear(src, args)
    if not args[2] then
        reply(src, "Usage: /protocol clear <player>")
        return
    end
    local who = resolve(src, args[2], score_pool)
    if not who then
        return
    end
    local key = key_of(who)
    if key then
        scores[key] = nil
        alerted[key] = nil
    end
    local removed = 0
    if who.h then
        for i = #evidence, 1, -1 do
            local e = evidence[i]
            if e.h == who.h and FLAG_CHECKS[e.check] then
                table.remove(evidence, i)
                removed = removed + 1
            end
        end
        save("evidence", evidence)
    end
    save_scores()
    note("clear", who.name, who.h, who.l4, string.format("by %s, %d flags removed", actor(src), removed), true)
    reply(src, string.format("Cleared the score and %d flags for %s (%s).", removed, who.name, who.h or "guest"))
end

-- Sends one test message to each webhook in config and tells the sender how
-- each went. It skips the per-player cooldown and the per-minute cap, so it
-- can't be used to flood: one test every WEBHOOK_TEST_WAIT seconds.
local function cmd_webhooktest(src)
    local list = destinations()
    if #list == 0 then
        reply(src, "Webhooks are off: set webhook_destination in config.luau (discord, fluxer or both).")
        return
    end
    local t = os.time()
    if t - hook_test_at < WEBHOOK_TEST_WAIT then
        reply(src, "Wait a few seconds between webhook tests.")
        return
    end
    hook_test_at = t
    local waiting, lines = #list, {}
    reply(src, "Sending a test message...")
    for _, name in ipairs(list) do
        local label = HOOKS[name].label
        send_one(name, hook_text("Phantom Protocol webhook test. " .. CREDIT), function(ok, why)
            if ok then
                lines[#lines + 1] = string.format("%s webhook: sent (%s).", label, why)
            else
                local url, host = hook_target(name)
                local line = string.format("%s webhook: NOT sent. %s.", label, why)
                if url and (string.find(why, "not allowed", 1, true) or string.find(why, "network off", 1, true)) then
                    line = line .. string.format(" The server owner must add %s to [network] allow in server.toml and restart.", host)
                end
                lines[#lines + 1] = clean(line, 300)
            end
            waiting = waiting - 1
            if waiting == 0 then
                for _, l in ipairs(lines) do
                    -- The sender may have left while the request ran.
                    pcall(reply, src, l)
                end
            end
        end)
    end
end

local SUBS = {
    webhooktest = cmd_webhooktest,
    score = cmd_score,
    flags = cmd_flags,
    recent = cmd_recent,
    clear = cmd_clear,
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
    usage = "/protocol <flags|score|recent|clear|ban|unban|bans|watch|unwatch|watchlist|webhooktest> ...",
    details = {
        "flags: a player's score and newest evidence",
        "score: a player's current score",
        "recent: newest evidence lines, everyone",
        "clear: clear a player's score and flags (appeal)",
        "ban: player id, hash or name, then optional days, then a reason",
        "unban: a player's name or hash from /protocol bans",
        "bans: the active ban list",
        "watch: alert staff when this player joins",
        "unwatch: take a player off the watchlist",
        "watchlist: who is watched",
        "webhooktest: send a test message to your Discord/Fluxer webhooks",
    },
    complete = { { "flags", "score", "recent", "clear", "ban", "unban", "bans", "watch", "unwatch", "watchlist",
        "webhooktest" } },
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
            webhook(h, string.format("Banned player %s (%s ..%s) was already online and was kicked. Reason: %s",
                clean(p.name, 32), h, l4 or "-", clean(b.reason or "", 80)))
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
    start_travel_poll()
    warn_thresholds()
    apply_event_limits()
    check_webhooks()
    print("[phantomprotocol] Phantom Protocol v0.1.0 ready. "
        .. "Created by BlckPhantom. Log-only by default, "
        .. "nothing auto-bans. " .. #bans .. " bans, " .. #watch .. " watched.")
end
