-- Frame time profiler. Measures every frame and every part of the mod, and logs a summary with the slowest frames, so
-- stutters can be traced to the mod or to the game.

local core = require("core")

local native, N, log = core.native, core.N, core.log

local profiler = {}

local SLOW_MS = 30 -- a frame counts as slow if it takes this long
local SLOW_FACTOR = 1.7 -- and is this much slower than usual
local LISTED = 8 -- max. slow frames listed per summary

local frames, slow = {}, {}
local parts, total = {}, 0 -- current frame: part -> microseconds
local sums, peaks = {}, {} -- since the last summary
local mod_sum, mod_peak = 0, 0
local usual, frame_started = nil, nil
local depth = 0

function profiler.now()
    return native(N.MICROSECONDS)
end

local function finish(name, began, ...)
    depth = depth - 1
    local spent = profiler.now() - began
    parts[name] = (parts[name] or 0) + spent
    if depth == 0 then
        total = total + spent
    end
    return ...
end

-- Calls fn(...) and records the time under `name`. Nested parts count for both, but only once towards the total.
function profiler.measure(name, fn, ...)
    depth = depth + 1
    return finish(name, profiler.now(), fn(...))
end

local function largest(times)
    local list = {}
    for name, spent in pairs(times) do
        list[#list + 1] = { name = name, spent = spent }
    end
    table.sort(list, function(a, b)
        return a.spent > b.spent
    end)
    return list
end

-- Call once at the start of each frame. Evaluates the previous one.
function profiler.next_frame(seconds)
    local now = profiler.now()
    if frame_started then
        local ms, mod_ms = (now - frame_started) / 1000, total / 1000
        frames[#frames + 1] = ms
        mod_sum, mod_peak = mod_sum + mod_ms, math.max(mod_peak, mod_ms)
        for name, spent in pairs(parts) do
            sums[name] = (sums[name] or 0) + spent
            peaks[name] = math.max(peaks[name] or 0, spent)
        end
        usual = usual or ms
        if ms > SLOW_MS and ms > usual * SLOW_FACTOR then
            local worst = largest(parts)[1]
            slow[#slow + 1] =
                string.format("%.2f: %.0f (mod %.1f%s)", seconds, ms, mod_ms, worst and ", " .. worst.name or "")
        end
        usual = usual + (math.min(ms, usual * 2) - usual) * 0.02
    end
    frame_started, parts, total, depth = now, {}, 0, 0
end

-- Logs the summary and resets all counters.
function profiler.summary()
    local n = #frames
    if n < 10 then
        profiler.start_over()
        return
    end
    table.sort(frames)
    log(
        "frames: half take under %.1f ms, 95%% under %.1f, 99%% under %.1f, longest %.0f; %d slow one(s)",
        frames[n // 2],
        frames[math.ceil(n * 0.95)],
        frames[math.ceil(n * 0.99)],
        frames[n],
        #slow
    )
    local list = {}
    for i, part in ipairs(largest(sums)) do
        if i > 7 then
            break
        end
        list[i] = string.format("%s %.2f/%.1f", part.name, part.spent / n / 1000, peaks[part.name] / 1000)
    end
    log(
        "mod: %.2f ms per frame, at most %.1f. By part, usual/most: %s",
        mod_sum / n,
        mod_peak,
        table.concat(list, ", ")
    )
    if #slow > 0 then
        log(
            "slow frames, second: ms (of that this mod): %s%s",
            table.concat(slow, "; ", 1, math.min(#slow, LISTED)),
            #slow > LISTED and " ..." or ""
        )
    end
    log("lua memory: %.1f MB", collectgarbage("count") / 1024)
    profiler.start_over()
end

function profiler.start_over()
    frames, slow, sums, peaks, mod_sum, mod_peak, frame_started = {}, {}, {}, {}, 0, 0, nil
end

return profiler
