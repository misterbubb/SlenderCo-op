-- Shares every player's exact point of view. For each player the host moves two small replicated markers: one at the
-- eye, one far ahead along the view direction. They reach the clients through Unreal's normal movement replication. The
-- rotations of the markers carry extra data: a timestamp, and what the player sees (zoom, FOV, glitch strength).

local core = require("core")
local game = require("engine.game")
local V = require("engine.math3d")
local messages = require("engine.messages")

local log, try, S, CLIENT, clock, valid, short_name =
    core.log, core.try, core.S, core.CLIENT, core.clock, core.valid, core.short_name
local prop, engine_class = core.prop, core.engine_class
local world, local_pc, pawn_of, players, controllers, controller_of, location =
    game.world, game.local_pc, game.pawn_of, game.players, game.controllers, game.controller_of, game.location
local distance_squared = game.distance_squared

local views = {}

views.AHEAD = 10000 -- distance between the two markers
local AHEAD = views.AHEAD
local ANGLE_STEP = 360 / 256 -- rotations are replicated with one byte per axis
local CLOCK_RANGE = 65536 -- milliseconds that fit into two bytes

local tracks = {} -- key -> samples of a view (or a walking pawn), oldest first
local markers = {} -- player id -> { eye, aim }
local seen = {} -- player id -> { zoom, fov, glitch }

function views.angles(v)
    local dx, dy, dz = v.ax - v.x, v.ay - v.y, v.az - v.z
    return math.deg(math.atan(dz, math.sqrt(dx * dx + dy * dy))), math.deg(math.atan(dy, dx))
end

-- Interpolation ---------------------------------------------------------------

-- Samples arrive unevenly, so each track is played back slightly in the past, just late enough that the next sample has
-- usually arrived.
local function push_sample(v, t, late, x, y, z, ax, ay, az)
    local last = v[#v]
    local gap = last and t - last.t or 0
    if gap < 0.5 then
        v.peak = math.max(gap + late, (v.peak or 0.06) - 0.001)
    end
    v.delay = (v.delay or 0.1) + (math.max(0.06, math.min(0.25, (v.peak or 0.06) * 1.15)) - (v.delay or 0.1)) * 0.03
    -- after a pause, interpolate from now instead of from when the pause began
    if gap > 0.3 then
        v[#v + 1] = { t = t - 0.03, x = last.x, y = last.y, z = last.z, ax = last.ax, ay = last.ay, az = last.az }
    end
    v[#v + 1] = { t = t, x = x, y = y, z = z, ax = ax, ay = ay, az = az }
    v.n = v.n + 1
    while #v > 40 do
        table.remove(v, 1)
    end
end

local function track(key)
    if not tracks[key] then
        tracks[key] = { n = 0 }
    end
    return tracks[key]
end

-- Adds a sample with the sender's timestamp in milliseconds, which makes playback independent of network jitter.
function views.add_timed_sample(key, ms, x, y, z, ax, ay, az)
    local v, now = track(key), clock()
    ms = ms % CLOCK_RANGE
    if v.ms == ms then
        return
    end
    local step = v.ms and (ms - v.ms) % CLOCK_RANGE / 1000 or 0
    -- out of order
    if step > 60 then
        return
    end
    v.ms, v.sent = ms, (v.sent or 0) + step
    local off = now - v.sent
    if not v.off or off < v.off or off > v.off + 1 then
        v.off = off
    else
        v.off = v.off + (off - v.off) * 0.005
    end
    push_sample(v, v.sent, off - v.off, x, y, z, ax, ay, az)
end

-- Playback delay of a track in seconds.
function views.lateness(key)
    return tracks[key] and tracks[key].delay or 0.1
end

-- The interpolated view at the current playback time.
function views.at(key)
    local v = tracks[key]
    if not v or #v == 0 then
        return nil
    end
    local want = clock() - (v.off or 0) - (v.delay or 0.1)
    local i = #v
    while i > 1 and v[i].t > want do
        i = i - 1
    end
    local a, b = v[i], v[i + 1]
    if a.t > want then
        return a
    end
    if not b then
        v.dry = (v.dry or 0) + 1
        return a
    end
    local moved = (b.x - a.x) ^ 2 + (b.y - a.y) ^ 2 + (b.z - a.z) ^ 2
    -- teleported, don't interpolate across the map
    if moved > 1000 ^ 2 then
        return b
    end
    local k = (want - a.t) / math.max(b.t - a.t, 0.001)
    local out = {}
    for _, c in ipairs({ "x", "y", "z", "ax", "ay", "az" }) do
        out[c] = a[c] + (b[c] - a[c]) * k
    end
    return out
end

-- Packing data into marker rotations ------------------------------------------

local function to_byte(angle)
    return math.floor(angle / ANGLE_STEP + 0.5) % 256
end

-- Packs a millisecond timestamp into two bytes.
local function pack_time(ms)
    ms = ms % CLOCK_RANGE
    return { Pitch = 0.0, Yaw = (ms // 256) * ANGLE_STEP, Roll = (ms % 256) * ANGLE_STEP }
end

local function unpack_time(r)
    return to_byte(r.Yaw) * 256 + to_byte(r.Roll)
end

local function pack_seen(x)
    local function angle(value, most)
        return math.max(0, math.min(most, math.floor(value + 0.5))) * ANGLE_STEP
    end
    return { Pitch = angle(x.zoom * 60, 60), Yaw = angle(x.fov * 2, 255), Roll = angle(x.glitch * 255, 255) }
end

local function unpack_seen(r)
    return { zoom = math.min(60, to_byte(r.Pitch)) / 60, fov = to_byte(r.Yaw) / 2, glitch = to_byte(r.Roll) / 255 }
end

-- What a player sees (zoom, FOV, glitch strength) -----------------------------

local reports = {} -- host: last report of each client
local last_report = nil

-- 0 = calm, 1 = no sanity left. Drives the static on the screen.
local function fear_of(pawn)
    local most = pawn.MaxSanity
    return 1 - math.max(0, math.min(1, pawn.Sanity / (most > 0 and most or 100)))
end

function views.seen_by(id)
    return seen[id]
end

local function host_seen(c)
    if c.is_local then
        return {
            fov = c.pc.PlayerCameraManager:GetFOVAngle(),
            zoom = c.pawn:GetFOVZoom(),
            glitch = c.pawn.EffectsSystem.GlitchIntensity,
        }
    end
    local told = reports[c.id] or { fov = 0, zoom = 0, glitch = 0 }
    return { fov = told.fov, zoom = told.zoom, glitch = math.max(fear_of(c.pawn), told.glitch) }
end

-- Client: reports zoom and glitches to the host when they change. The host already knows the sanity.
function views.report()
    local me, camera = pawn_of(local_pc()), game.camera()
    if not me or not camera or S.local_dead then
        return
    end
    local effects = prop(me, "EffectsSystem")
    -- placeholder pawn while connecting
    if not valid(effects) then
        return
    end
    local fov, zoom, glitch = camera:GetFOVAngle(), me:GetFOVZoom(), effects.GlitchIntensity
    if glitch <= fear_of(me) + 0.1 then
        glitch = 0
    end
    local last = last_report
    if
        last
        and math.abs(last.fov - fov) < 0.6
        and math.abs(last.zoom - zoom) < 0.02
        and math.abs(last.glitch - glitch) < 0.2
    then
        return
    end
    last_report = { fov = fov, zoom = zoom, glitch = glitch }
    messages.to_host(string.format("me|%.1f|%.2f|%.2f", fov, zoom, glitch))
end

messages.from_client.me = function(rest, player_state)
    local fov, zoom, glitch = rest:match("^([%d%.]+)|([%d%.]+)|([%d%.]+)$")
    local c = controller_of(player_state)
    if c and fov then
        reports[c.id] = { fov = tonumber(fov) or 0, zoom = tonumber(zoom) or 0, glitch = tonumber(glitch) or 0 }
    end
end

-- Host: moving the markers ----------------------------------------------------

local function spawn_marker(at, owner)
    local marker = world():SpawnActor(engine_class("CameraActor"), at, { Pitch = 0, Yaw = 0, Roll = 0 })
    marker:SetOwner(owner)
    game.replicate_fast(marker)
    marker:SetReplicates(true)
    marker:SetReplicateMovement(true)
    return marker
end

-- Eye position without the walking camera shake. Spectators play that shake themselves, relative to the arms and the
-- light.
local function eye_of(c, m)
    local l, camera = location(c.pawn), c.pc.PlayerCameraManager
    local eye = valid(camera) and camera:GetCameraLocation()
    if not eye or distance_squared(eye, l) > 500 ^ 2 then -- a client's camera isn't valid right after joining
        local height = c.pawn.BaseEyeHeight
        return { X = l.X, Y = l.Y, Z = l.Z + (height > 10 and height or 130) }
    end
    if c.is_local then
        local own_camera = c.pawn.FirstPersonCameraComponent
        if not valid(own_camera) then -- already destroyed while leaving the level
            return eye
        end
        local own = own_camera:K2_GetComponentLocation()
        return distance_squared(own, eye) < 100 ^ 2 and own or eye
    end
    local up = eye.Z - l.Z
    m.up = m.up and m.up + (up - m.up) * 0.15 or up
    return { X = l.X, Y = l.Y, Z = l.Z + m.up }
end

local function move_markers(c)
    -- use the time at which the client had this view, not when it arrived
    local ms = c.is_local and math.floor(clock() * 1000) or game.client_clock(c.pawn)
    if not ms then
        return
    end
    local m = markers[c.id] or {}
    local eye, look = eye_of(c, m), c.pc:GetControlRotation()
    local dx, dy, dz = V.forward(look.Pitch, look.Yaw)
    local aim = { X = eye.X + dx * AHEAD, Y = eye.Y + dy * AHEAD, Z = eye.Z + dz * AHEAD }
    views.add_timed_sample(c.id, ms, eye.X, eye.Y, eye.Z, aim.X, aim.Y, aim.Z)
    if not valid(m.eye) or not valid(m.aim) then
        m.eye = spawn_marker(eye, c.ps)
        m.aim = spawn_marker(aim, m.eye)
        markers[c.id] = m
        log("view markers for player %d: %s and %s", c.id, short_name(m.eye), short_name(m.aim))
    end
    seen[c.id] = host_seen(c)
    m.eye:K2_SetActorLocationAndRotation(eye, pack_time(ms), false, {}, true)
    m.aim:K2_SetActorLocationAndRotation(aim, pack_seen(seen[c.id]), false, {}, true)
end

-- Client: reading the markers -------------------------------------------------

-- Clients send their movement 30 times a second, and only 12 times while standing still, which makes a player who just
-- looks around turn in visible steps. Raise both to 60.
function views.send_often()
    local settings = core.find("/Script/Engine.Default__GameNetworkManager")
    log(
        "own movement goes out every %.3f s, every %.3f s when standing; now every frame",
        settings.ClientNetSendMoveDeltaTime,
        settings.ClientNetSendMoveDeltaTimeStationary
    )
    for _, name in ipairs({
        "ClientNetSendMoveDeltaTime",
        "ClientNetSendMoveDeltaTimeThrottled",
        "ClientNetSendMoveDeltaTimeStationary",
    }) do
        settings[name] = 1 / 60
    end
end

local AUTHORITY = 3 -- ROLE_Authority
local next_search = 0

-- The eye marker is owned by the PlayerState, the aim marker by the eye marker.
local function find_markers()
    local by_state = {}
    for _, p in ipairs(players()) do
        by_state[p.ps:GetAddress()] = p.id
    end
    local eyes, aims = {}, {}
    for _, a in ipairs(FindAllOf("CameraActor") or {}) do
        local owner = valid(a) and a:GetLocalRole() ~= AUTHORITY and a:GetOwner() or nil
        if valid(owner) then
            local id = by_state[owner:GetAddress()]
            if id then
                eyes[id] = a
            else
                aims[owner:GetAddress()] = a
            end
        end
    end
    for id, eye in pairs(eyes) do
        local aim, old = aims[eye:GetAddress()], markers[id]
        if aim and (not old or old.eye ~= eye or old.aim ~= aim) then
            markers[id] = { eye = eye, aim = aim }
            log("found the view markers of player %d", id)
        end
    end
end

local function read_markers()
    if clock() > next_search then
        next_search = clock() + 1
        find_markers()
    end
    for id, m in pairs(markers) do
        if valid(m.eye) and valid(m.aim) then
            local e, a = location(m.eye), location(m.aim)
            views.add_timed_sample(id, unpack_time(m.eye:K2_GetActorRotation()), e.X, e.Y, e.Z, a.X, a.Y, a.Z)
            seen[id] = unpack_seen(m.aim:K2_GetActorRotation())
        else
            markers[id], tracks[id] = nil, nil
        end
    end
end

-- Every frame.
function views.tick()
    if S.net == CLIENT then
        try("views", read_markers)
        return
    end
    for _, c in ipairs(controllers()) do
        if c.pawn and not S.dead[c.id] then
            try("views", move_markers, c)
        end
    end
end

-- Stats for the log: update rate, playback delay, and how often the next sample was missing.
function views.statistics(seconds)
    local out = {}
    for id, v in pairs(tracks) do
        if math.type(id) == "integer" then
            out[#out + 1] = string.format(
                "player %d view %.0f/s shown %.0f ms late, ran dry %d times",
                id,
                (v.n - (v.reported or 0)) / seconds,
                (v.delay or 0) * 1000,
                v.dry or 0
            )
            v.reported, v.dry = v.n, 0
        end
    end
    return table.concat(out, ", ")
end

core.on_new_world(function()
    tracks, markers, seen, reports, last_report = {}, {}, {}, {}, nil
end)

return views
