-- Phantom Protocol server: flags, evidence, staff alerts.
-- Created by BlckPhantom
-- Server only, no client script. Log-only by default.
-- Nothing here auto-bans. Bans are staff decisions.
--
-- Early build. The checks land piece by piece:
-- join gate, impossible travel, webhook alerts, and the
-- event protection API for other scripts. Until then this
-- loads clean, reads config.luau, and answers help.
-- Player keys are never printed, sent to clients, or put
-- in webhooks.

local cfg = Config or {}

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
    "Settings are in phantomprotocol/config.luau.",
    "Restart after editing: restart phantomprotocol",
}

register_command("protocolhelp", function(source)
    for _, line in ipairs(HELP) do reply(source, line) end
end, { help = "Phantom Protocol help", restricted = true })

if cfg.enabled == false then
    print("[phantomprotocol] Phantom Protocol is disabled "
        .. "in config.luau. Created by BlckPhantom.")
else
    print("[phantomprotocol] Phantom Protocol v0.1.0 ready. "
        .. "Created by BlckPhantom. Log-only by default, "
        .. "nothing auto-bans.")
end
