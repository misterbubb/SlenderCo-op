-- Vector math. Vectors are plain lists { x, y, z }, unlike Unreal's { X, Y, Z }.
local V = {}

-- Identity transform.
V.IDENTITY = {
    Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
    Translation = { X = 0.0, Y = 0.0, Z = 0.0 },
    Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 },
}

-- Converts a rotator to its axes: forward, right, up.
function V.axes(r)
    local p, y, l = math.rad(r.Pitch), math.rad(r.Yaw), math.rad(r.Roll)
    local cp, sp, cy, sy, cr, sr = math.cos(p), math.sin(p), math.cos(y), math.sin(y), math.cos(l), math.sin(l)
    return { cp * cy, cp * sy, sp }, { sr * sp * cy - cr * sy, sr * sp * sy + cr * cy, -sr * cp }, {
        -(cr * sp * cy + sr * sy),
        cy * sr - cr * sp * sy,
        cr * cp,
    }
end

-- Converts three axes back to a rotator.
function V.rot(x, y, z)
    local pitch, yaw = math.atan(x[3], math.sqrt(x[1] ^ 2 + x[2] ^ 2)), math.atan(x[2], x[1])
    local sx, sy = -math.sin(yaw), math.cos(yaw)
    return {
        Pitch = math.deg(pitch),
        Yaw = math.deg(yaw),
        Roll = math.deg(math.atan(z[1] * sx + z[2] * sy, y[1] * sx + y[2] * sy)),
    }
end

function V.dot(a, b)
    return a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
end

function V.cross(a, b)
    return { a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1] }
end

-- a * ka + b * kb
function V.mix(a, ka, b, kb)
    return { a[1] * ka + b[1] * kb, a[2] * ka + b[2] * kb, a[3] * ka + b[3] * kb }
end

function V.of(v)
    return { v.X, v.Y, v.Z }
end

-- Axes of the rotation that maps the item's local axis `f` (front) to `F` and `t` (top) to `U`.
function V.orient(f, fs, t, ts, F, U)
    local ef, et = { 0, 0, 0 }, { 0, 0, 0 }
    ef[f], et[t] = fs, ts
    local es, W = V.cross(ef, et), V.cross(F, U)
    local col = {}
    for k = 1, 3 do
        col[k] = {
            F[1] * ef[k] + U[1] * et[k] + W[1] * es[k],
            F[2] * ef[k] + U[2] * et[k] + W[2] * es[k],
            F[3] * ef[k] + U[3] * et[k] + W[3] * es[k],
        }
    end
    return col[1], col[2], col[3]
end

function V.length(a)
    return math.sqrt(V.dot(a, a))
end

function V.unit(a)
    local l = V.length(a)
    if l < 1e-9 then
        return { 1, 0, 0 }
    end
    return { a[1] / l, a[2] / l, a[3] / l }
end

-- Weighted sum of any number of vectors: V.sum(a, ka, b, kb, ...)
function V.sum(...)
    local out, terms = { 0, 0, 0 }, { ... }
    for i = 1, #terms, 2 do
        for k = 1, 3 do
            out[k] = out[k] + terms[i][k] * terms[i + 1]
        end
    end
    return out
end

-- The component of `a` perpendicular to `n`, normalized.
function V.square_to(a, n)
    return V.unit(V.mix(a, 1, n, -V.dot(a, n)))
end

-- spin() and turn() return a function that rotates a vector: around an axis, or along the shortest arc from a to b.
function V.spin(axis, angle)
    local c, s = math.cos(angle), math.sin(angle)
    return function(v)
        local d, w = V.dot(axis, v) * (1 - c), V.cross(axis, v)
        return {
            v[1] * c + w[1] * s + axis[1] * d,
            v[2] * c + w[2] * s + axis[2] * d,
            v[3] * c + w[3] * s + axis[3] * d,
        }
    end
end

function V.turn(a, b)
    a, b = V.unit(a), V.unit(b)
    local c = V.dot(a, b)
    if c < -0.9999 then
        local any = math.abs(a[3]) < 0.9 and { 0, 0, 1 } or { 1, 0, 0 }
        return V.spin(V.square_to(any, a), math.pi)
    end
    local x = V.cross(a, b)
    return function(v)
        local d, w = V.dot(x, v) / (1 + c), V.cross(x, v)
        return { v[1] * c + w[1] + x[1] * d, v[2] * c + w[2] + x[2] * d, v[3] * c + w[3] + x[3] * d }
    end
end

-- Forward direction for a pitch and yaw in degrees.
function V.forward(pitch, yaw)
    local p, y = math.rad(pitch), math.rad(yaw)
    return math.cos(p) * math.cos(y), math.cos(p) * math.sin(y), math.sin(p)
end

-- World position to camera space: { forward, right, up }.
function V.in_view(from, rotation, point)
    local F, R, U = V.axes(rotation)
    local d = { point.X - from.X, point.Y - from.Y, point.Z - from.Z }
    return { V.dot(d, F), V.dot(d, R), V.dot(d, U) }
end

return V
