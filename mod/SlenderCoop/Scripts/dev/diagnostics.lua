-- State dumps (F8, or automatically after a level starts) and performance stats for bug reports.

local core = require("core")
local game = require("engine.game")
local travel = require("session.travel")
local views = require("players.views")
local profiler = require("dev.profiler")
local ping = require("session.ping")
local sounds = require("players.sounds")

local native, N, log, try, cfg, S, SOLO = core.native, core.N, core.log, core.try, core.cfg, core.S, core.SOLO
local clock, valid, full_name, short_name, prop = core.clock, core.valid, core.full_name, core.short_name, core.prop
local world, local_pc, pawn_of, players, location = game.world, game.local_pc, game.pawn_of, game.players, game.location

local diagnostics = {}

local SPEED_EVERY = 20
local snapshot_at = nil
local frames, since = 0, 0

function diagnostics.snapshot(why)
    log("===== SNAPSHOT (%s) =====", why)
    local w = world()
    if not w then
        log("no world")
        return
    end
    log("world %s | level info %s", full_name(w), tostring(travel.level_at(travel.current_level())))
    log("gamemode %s | gamestate %s", short_name(w.AuthorityGameMode), short_name(w.GameState))
    local m, rc, hits, dropped, stood_in = native(N.STATS)
    log(
        "native mode=%s redirects=%s hits=%s dropped=%s stand-in hits=%s",
        tostring(m),
        tostring(rc),
        tostring(hits),
        tostring(dropped),
        tostring(stood_in)
    )
    try("snap view", function()
        local pc = local_pc()
        local me = pawn_of(pc)
        if me then
            local eye, l, half =
                pc.PlayerCameraManager:GetCameraLocation(),
                location(me),
                me.CapsuleComponent:GetScaledCapsuleHalfHeight()
            log(
                "my view: eye %.0f above my feet, capsule height %.0f, base eye height %.0f, crouched=%s",
                eye.Z - (l.Z - half),
                half * 2,
                me.BaseEyeHeight,
                tostring(me.bIsCrouched)
            )
        end
    end)
    try("snap players", function()
        for _, p in ipairs(players()) do
            local l = p.pawn and location(p.pawn)
            log(
                "player id=%d name=%s score=%s ping=%s pawn=%s at %s localrole=%s remoterole=%s dead=%s",
                p.id,
                p.ps:GetPlayerName():ToString(),
                tostring(prop(p.ps, "Score")),
                tostring(ping.of(p)),
                short_name(p.pawn),
                l and string.format("(%.0f,%.0f,%.0f)", l.X, l.Y, l.Z) or "-",
                p.pawn and tostring(p.pawn:GetLocalRole()) or "-",
                p.pawn and tostring(p.pawn:GetRemoteRole()) or "-",
                tostring(S.dead[p.id])
            )
            if p.pawn then
                log(
                    "   team=%s sanity=%s stamina=%s health=%s canMove=%s",
                    tostring(prop(p.ps, "Team")),
                    tostring(prop(p.pawn, "Sanity")),
                    tostring(prop(p.pawn, "Stamina")),
                    tostring(prop(p.pawn, "Health")),
                    tostring(prop(p.pawn, "bCanMove"))
                )
            end
        end
    end)
    try("snap enemies", function()
        for _, c in ipairs(FindAllOf("ProjectXCharacter") or {}) do
            local ctrl = prop(c, "Controller")
            local cls = short_name(c:GetClass())
            if not cls:find("Survivor") then
                local l = location(c)
                log(
                    "enemy %s at (%.0f,%.0f,%.0f) hidden=%s role=%s rep=%s target=%s",
                    short_name(c),
                    l.X,
                    l.Y,
                    l.Z,
                    tostring(c.bHidden),
                    tostring(c:GetLocalRole()),
                    tostring(c.bReplicates),
                    valid(ctrl)
                            and (try("target", function()
                                return short_name(ctrl:GetTarget())
                            end) or "?")
                        or "no controller"
                )
            end
        end
    end)
    try("snap items", function()
        for _, it in ipairs(FindAllOf("Item") or {}) do
            local l = location(it)
            log(
                "item %s at (%.0f,%.0f,%.0f) shared=%s role=%s hidden=%s",
                short_name(it),
                l.X,
                l.Y,
                l.Z,
                tostring(it.bReplicates),
                tostring(it:GetLocalRole()),
                tostring(it.bHidden)
            )
        end
    end)
    log("===== END SNAPSHOT =====")
end

function diagnostics.level_started()
    snapshot_at = cfg.auto_snapshot and S.net ~= SOLO and clock() + 8 or nil
end

-- Every frame.
function diagnostics.tick(now)
    frames = frames + 1
    if snapshot_at and now > snapshot_at then
        snapshot_at = nil
        try("snapshot", diagnostics.snapshot, "level start")
    end
    if now - since < SPEED_EVERY then
        return
    end
    -- also logged in single-player, for comparison
    if since > 0 and not game.in_main_menu() then
        log(
            "speed: %.0f frames/s, window in front=%s, %s",
            frames / (now - since),
            tostring(core.is_focused()),
            views.statistics(now - since)
        )
        if S.net ~= SOLO then
            log("ping: %s", try("ping for the log", ping.summary) or "unknown")
            log("sounds: %s", try("sounds for the log", sounds.summary) or "unknown")
        end
        profiler.summary()
    else
        profiler.start_over()
    end
    frames, since = 0, now
end

return diagnostics
