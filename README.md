# Phantom Protocol

Created by BlckPhantom

Server-side flags, evidence, and staff alerts for FasterMP
servers. It watches what the server can actually see:
impossible travel, event flooding, banned and watched
players joining, and flags your other scripts report.
Every flag is saved as evidence with a score. Staff decide
what happens. Nothing auto-bans, ever.

Free (MIT). Server only, no client script.

## Honest limits

Read this before you install it.

- This is not a cheat detector. It cannot see aimbot,
  ESP/wallhack, overlays, menus, or client memory. No
  FasterMP resource can.
- There is no godmode check here. FasterMP build 197
  lets server scripts read a player's health, armour and
  maximum health, but this script doesn't use that.
  FasterMP has its own built-in godmode anticheat.
  Use that.
- Position, weapon, and death are claims from the player's
  game. Travel checks catch implausible claims, like a
  teleport across the map. A careful cheater who moves
  claims slowly can stay under the thresholds.
- Thresholds are starting guesses. Run log mode first,
  look at real flags on your server, then tune.
- Identity is the player's key or Fluxer account. A banned
  player who comes back on a new key or account is a new
  identity here. Player keys are never printed, sent to
  clients, or put in webhooks. Evidence shows a short
  hash and the last 4 characters only.

## How it works

- Each check has a mode in config: `off`, `log`, `alert`,
  or `kick`. Default is log. Kick mode only kicks once a
  player's score reaches `kick_at`. It never bans.
- Flags add score weight. Score decays over time, and one
  check can only add `cap_per_check` in total, so one kind
  of flag alone can't max a player out.
- Impossible travel: positions are polled every second.
  On foot and driving have different speed limits, with
  slack and a ping allowance. Passengers, zone changes,
  join/respawn grace, admin movement, and script teleports
  reported through `expect_teleport` are ignored. Distance
  is flat (x and y), so falling and climbing never flag.
  Staff `/bring` and `/tp` send no signal a script can hear,
  so a jump that ends within `staff_move_m` of an online
  admin is taken as a staff move. Other resources that move
  players (races, for one) must call `expect_teleport` first
  or their moves will flag. Calibrate in log mode.
- Banlist and watchlist are checked at the join gate
  (`player_connecting`), with a join-and-kick fallback.
  Watched players alert staff when they join.
- Event flooding: limits you set in config use the
  platform `net.limit`. Dropped events count as a weak
  flag, cooled down so one burst is one flag.
- Alerts go to online staff and, if set up, a Discord or
  Fluxer webhook (see Webhook setup). A webhook only goes
  out for checks set to `alert` or `kick`, once per player
  per `webhook_cooldown_s`, and at most `webhook_per_minute`
  in all. A kick by score is always sent.

## Install

1. Copy the `phantomprotocol` folder into your server's
   `resources/`.
2. In the server console: `refresh`, then
   `start phantomprotocol`.
3. Tune `phantomprotocol/config.luau`, then
   `restart phantomprotocol`.
4. Leave every check on `log` until you have seen real
   flags on your server and tuned the thresholds.

## Webhook setup

Webhooks post alerts to a Discord or Fluxer channel. They
are off until you set them up. Use a staff-only channel:
messages carry player names, a short hash and the reason.

1. Make a webhook in the channel's settings and copy its
   address. Treat it like a password. Whoever has it can
   post in your channel.
2. Put it in `server.toml`, not in a file you share:

```toml
[convars]
protocol_discord_webhook = "https://..."
protocol_fluxer_webhook = "https://..."
```

   `config.luau` also has `discord_webhook` and
   `fluxer_webhook` lines. The convars win when both are
   set. Players never receive convars, but every server
   resource can read them.
3. Allow the host of the address (the part after
   `https://`) in `server.toml`, or FasterMP refuses the
   request:

```toml
[network]
allow = ["discord.com"]
```

4. Set `webhook_destination` in `config.luau` to `discord`,
   `fluxer` or `both`.
5. Restart the server (needed after editing server.toml),
   then run `/protocol webhooktest`. It tells you for each
   webhook whether the message went out, and if not, why
   and which host to allow.

What is sent: the player's name, short hash, last 4
characters and a short reason. Never a key, and `@` is
broken so a name can't ping anyone. The webhook address is
never printed, logged or saved. A failure prints one line
(at most once per 5 minutes per webhook) with the host.

When: a score alert, a kick by score (always), a watched
player joining, and a banned player refused at the gate or
let in on `alert`. Checks on `log` send nothing. Limits are
`webhook_cooldown_s` per player and `webhook_per_minute`
in all.

Keep webhook addresses and store.json private. Never
commit them.

## Commands (admin)

- `/protocol flags <player>` - score and recent flags.
- `/protocol score <player>` - current score.
- `/protocol recent [count]` - newest flags, everyone.
- `/protocol watch <player> [reason]` - alert on join.
- `/protocol unwatch <player>`
- `/protocol watchlist`
- `/protocol ban <player> [days] [reason]` - staff ban.
  No days means permanent. Works on offline players by
  name or hash from the lists.
- `/protocol unban <player or hash>`
- `/protocol bans`
- `/protocol clear <player>` - clear score and flags.
  This is the appeal path.
- `/protocol webhooktest` - send a test message to your
  webhooks and show the result.
- `/protocolhelp`

## For other scripts

These work only while Phantom Protocol is running. When it
is not, `call` gives back `nil` and a reason, so test for
`== false` as below and your own script keeps working.

```lua
-- Report something suspicious your script caught.
call("phantomprotocol", "flag", player_id, "reported",
    "tried to sell from across the map", 10)

-- Or emit, no call needed:
emit("phantom:flag", player_id, "reported", "detail", 10)

-- Before your script teleports a player:
call("phantomprotocol", "expect_teleport", player_id, 10)

-- Rate limit a sensitive handler (3 buys per 10 seconds):
if call("phantomprotocol", "allow", player_id,
    "shop:buy", 3, 10) == false then return end

-- Read a score, or set a platform event limit:
local score = call("phantomprotocol", "score", player_id)
call("phantomprotocol", "limit_event", "shop:buy", 3, 10000)

-- Is this player on the watchlist?
local watched = call("phantomprotocol", "is_watched", player_id)
```

What each one does:

- `flag(id, label, detail, weight?)` returns `true`, or
  `false` and a reason. It always counts as the `reported`
  check, so it follows `checks.reported` and the score rules
  in config. `label` is shown in front of the detail
  (`shop: bought too fast`); a script can't raise a flag
  under `travel`, `banlist` or any other check. `weight` is
  optional (the config weight when left out), never below 0
  and never more than `cap_per_check`. One flag per player
  and label every 5 seconds. `emit("phantom:flag", ...)` and
  `emit("phantomprotocol:report", ...)` do the same.
- `allow(id, name, count, seconds)` is a token bucket: up to
  `count` uses at once, refilled evenly over `seconds`. It
  returns `true` to go ahead and `false` over the limit,
  and that refusal is an `event_flood` flag (at most one a
  minute per player and name). A wrong call (bad numbers, an
  offline player) is let through, never blocked.
- `score(id)` is the player's current score, whole number, 0
  for nobody.
- `limit_event(name, count, ms)` sets a platform `net.limit`
  on a net event: each player at most `count` times (1 to
  1000) in `ms` milliseconds. Over it, the event is dropped
  before any script hears it and is flagged as
  `event_flood`. It returns `true`, or `false` and why. The
  limit lasts until Phantom Protocol restarts, so call it
  when your own script starts. Limits you always want go in
  `event_limits` in config instead.
- `is_watched(id)` is `true` for an online player on the
  watchlist.

Phantom Protocol emits `phantomprotocol:flagged` to other
server resources for every flag, with one table: `id`,
`name`, `check`, `detail`, `score` and `hash` (the short
hash, left out for a guest). No player key in it.

## Secure your events checklist

Event abuse is how RP economies die. A modified client
can send any event with any values. In every handler:

- Use the sender id the server gives you, never an id
  the client sends.
- Prices, rewards, and amounts come from server tables,
  never from client arguments.
- Check distance, job/state, and ownership on the server
  before paying out or giving items.
- Clamp types and ranges. Reject anything unexpected.
- Cooldown every sensitive action per player
  (`allow` above, or `net.limit`).
- Never put secrets in client scripts. Event names are
  not secret either.
- Report failed checks with `flag` so staff see patterns.

## Tester checklist

Run log mode. These should NOT flag:

- Joining, respawning, dying, changing zone.
- Riding as a passenger, fast driving, falling.
- Admin movement with exempt_admins on.
- A script teleport after expect_teleport.
- Normal event use under your limits.

These SHOULD flag once, with evidence:

- Teleporting across the map on foot.
- Flooding a limited event.
- A watched player joining (staff alert).
- A banned player joining (refused at the gate).

False positive report: what you were doing, in a car or
on foot, driver or passenger, ping, zone, the exact flag
line from /protocol flags, and your config thresholds.

## Runner notes

Runs on FasterMP regardless of runner (Vodka, LarpCity, or
another one). Server only, so the runner doesn't matter.
If something looks off, report your runner and version.
Created by BlckPhantom

## Testing

Mock-tested on stock Lua 5.4 with stand-in FasterMP
functions: the join gate, ban and watch lists, impossible
travel, the score, webhooks and the commands. Also tested
server-side on a private FasterMP build 197 bench
(p11.202) on December 20, 2026: it loaded and restarted
clean with zero errors, and `/protocolhelp`, `recent`,
`bans`, `watchlist`, unknown-name refusals and
`webhooktest` (webhooks off) all answered as expected.
Real travel flags, the join gate with a real player,
event flooding, and webhook delivery to Discord or Fluxer
still need one human tester in game. If anything errors,
screenshot the console or F9 and send it to BlckPhantom.

## License

MIT. Copyright 2026 Zach Insco.
