-- Phantom Protocol configuration. Edit, then
-- `restart phantomprotocol` in the server console.
-- Server only. Never put this file in a client script.
-- Created by BlckPhantom
Config = {
    -- Turn the whole thing on or off.
    enabled = true,

    -- What each check does when it flags a player:
    -- "off"   = check does nothing
    -- "log"   = save evidence, print to console (default)
    -- "alert" = log + tell online staff + webhook
    -- "kick"  = alert + kick, but only once the player's
    --           score reaches kick_at_score below.
    -- Nothing here ever auto-bans. Bans are staff only,
    -- with /protocol ban.
    checks = {
        travel = "log",        -- impossible travel
        event_flood = "log",   -- net.limit drops
        reported = "log",      -- flags other scripts report
        -- watchlist: "off" ignores it, "log" saves evidence, "alert"
        -- also tells online staff. A watch never refuses a join.
        watchlist = "alert",   -- watched player joins
        -- banlist: "off" ignores the list, "log" and "alert" let a
        -- banned player in (evidence, and staff told for "alert"),
        -- "kick" refuses them at the gate. Only "kick" enforces a ban.
        banlist = "kick",      -- banned player tries to join
    },

    -- Score: flags add weight, score fades over time.
    -- One check can only add cap_per_check in total, so
    -- one kind of flag on its own can't max a player out.
    score = {
        alert_at = 50,         -- webhook/staff alert at this score
        kick_at = 100,         -- kick mode kicks at this score
        decay_per_hour = 10,   -- score points lost per hour
        cap_per_check = 40,    -- most one check can add
    },
    -- How much each kind of flag adds before the cap.
    weights = {
        travel = 20,
        event_flood = 10,
        reported = 10,
        watchlist = 0,
    },

    -- Impossible travel. These speeds are starting guesses
    -- for tester calibration, not tuned values. Run log
    -- mode on a busy server first and tune from real flags.
    poll_ms = 1000,            -- how often positions are checked
    travel = {
        foot_mps = 15,         -- fastest on foot, metres/second
        driver_mps = 90,       -- fastest driving
        slack_m = 50,          -- extra metres allowed every check
        min_flag_m = 120,      -- never flag a jump shorter than this
        flag_cooldown_s = 10,  -- seconds between travel flags
        -- Staff /bring and /tp move a player without a signal a script
        -- can hear. A jump that ends within this many metres of an
        -- online admin is taken as a staff move and not flagged.
        -- 0 turns this off.
        staff_move_m = 60,
    },
    -- Seconds travel checks stay quiet after these moments.
    grace = {
        join_s = 15,
        respawn_s = 10,
        zone_s = 10,
    },
    -- Admins never get travel flags.
    exempt_admins = true,

    -- Webhook alerts to a Discord or Fluxer channel.
    -- A webhook address is a secret: whoever has it can post
    -- in your channel. Best is to keep it out of this file and
    -- set it in server.toml, where scripts can read it but
    -- players never can:
    --   [convars]
    --   protocol_discord_webhook = "https://..."
    --   protocol_fluxer_webhook = "https://..."
    -- Those win over the two lines below. The lines below are
    -- fine on a private server, but never commit or share them.
    -- The server owner must also allow the host of the address
    -- (the part after https://) in server.toml, then restart
    -- the server, or FasterMP refuses the request:
    --   [network]
    --   allow = ["discord.com"]
    -- Webhooks never contain player keys. Only checks set to
    -- "alert" or "kick" send one, plus a kick by score, which
    -- is always sent. /protocol webhooktest sends a test.
    webhook_destination = "none", -- none | discord | fluxer | both
    discord_webhook = "",
    fluxer_webhook = "",
    -- Most one webhook per player in this many seconds.
    webhook_cooldown_s = 300,
    -- Most webhooks in all per minute. More are held back.
    webhook_per_minute = 20,

    -- Event rate limits applied at start, using the
    -- platform net.limit: each player may send the event at
    -- most count times (1 to 1000) in ms milliseconds. Over
    -- it, the event is dropped before any script hears it,
    -- and Phantom Protocol flags event_flood (once a minute
    -- per player and event). Add your own sensitive events:
    -- { name = "shop:buy", count = 3, ms = 10000 },
    event_limits = {
    },

    -- Evidence kept per player. Old flags drop off.
    max_flags_per_player = 200,
    -- Reason shown when kick mode or the banlist kicks.
    kick_message = "Kicked by Phantom Protocol. Created by BlckPhantom",
}
