--!native
-- WeatherSystem (Shared)
-- Real, changing weather for Earth-like worlds (liquid-water seas, ~1 bar air, 235-325 K).
--
-- One deterministic field, the same on every client (it only depends on server time), defined in
-- the frame of the low cloud layer, so the weather drifts east with the clouds that carry it:
--   * Synoptic pressure: drifting, growing and decaying highs and lows (domain-warped noise) on top
--     of the mean belts (equatorial trough, subtropical highs near 30 deg, subpolar lows near
--     60 deg). Lows are cloudy and wet, highs clear, dry and calm. Tight pressure gradients mark the
--     fronts: long bands of thick cloud and steady rain, with gusty wind.
--   * Moisture: the equatorial trough and ocean worlds are wet, the subtropics dry, and moist and
--     dry air masses wander about. Lows draw moist air in; sinking air in highs dries out.
--   * Convection: daytime heating of warm, moist air (and lifting at fronts) grows fair-weather
--     cumulus into towering cumulus, showers and thunderstorms, in small cells that live minutes.
--   * Temperature: latitude, height (lapse rate) and day/night (damped under cloud); it decides
--     rain, sleet or snow at the ground.
--   * Fog: moist air on calm, clear nights and around dawn in low ground (radiation fog); mist
--     under rain.
--
-- Sample(body, dlBody, t, opts) -> state (see the State type). CellAt(body, dLayer, t, sunL) is
-- the cheaper sample the cloud field uses for every lattice cell. A forced weather type (Testing
-- Mode, workspace attribute "WeatherOverride") replaces the field everywhere near the player.

local M = {}

local noise, clamp, abs, max, min, sqrt, exp = math.noise, math.clamp, math.abs, math.max, math.min, math.sqrt, math.exp
local PI = math.pi

M.LAYER_SPEED = 0.0004 -- rad/s: drift of the low cloud layer (CloudRenderer layer 1 uses this)
local EVOLVE = 2400 -- s per noise unit: how fast highs and lows grow and decay
local CELL_EVOLVE = 240 -- s per noise unit: convective cells (showers, thunderstorms)
local SYN_SCALE = 1.7 -- weather systems ~1/1.7 rad across (~10000 studs on a 16k world)
local CONV_SCALE = 16 -- convective cells ~1000 studs

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end
M.Smoothstep = smoothstep

export type State = {
	Name: string, -- "Clear", "Partly cloudy", "Overcast", "Rain", "Thunderstorm", "Snow", "Fog"...
	Cover: number, -- 0..1 cloud cover
	Precip: number, -- 0..1 precipitation intensity at the ground
	Kind: string, -- "Rain" | "Sleet" | "Snow" | "Hail"
	Storm: number, -- 0..1 thunderstorm (lightning) strength
	Conv: number, -- 0..1 convective potential (cumulus growth)
	Cell: number, -- 0..1 a convective cell right here (shower / storm core)
	Strat: number, -- 0..1 steady (frontal / low) precipitation
	Front: number, -- 0..1 frontal band
	Fog: number, -- 0..1
	Moist: number, -- 0..1
	Pressure: number, -- ~-1.5..1.5 (low..high)
	TempK: number,
	Gust: number, -- extra wind factor (0 = none, 1 = doubles the wind)
	High: number, -- 0..1 high cloud (cirrus / altostratus) moisture
	Forced: boolean,
}

------------------------------------------------------------------------------------------------
-- Which worlds have it
------------------------------------------------------------------------------------------------
local enabledCache: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any
function M.IsEnabled(body: any): boolean
	if type(body) ~= "table" then
		return false
	end
	local c = enabledCache[body]
	if c ~= nil then
		return c
	end
	local ok = false
	local P = body.AtmosphereParams
	local p = if P and P.HasAtmosphere ~= false then (P.SurfacePressureAtm or 0) else 0
	local T = body.SurfaceTempK or 0
	local arch = body.Archetype
	local earthy = arch == "Terrestrial" or arch == "Oceanic" or arch == "SuperEarth"
		or (type(body.Climate) == "table" and body.Climate.Archetype == "Terrestrial")
	if earthy and body.IsSpherical and body.HasOcean and p > 0.3 and p < 6 and T > 235 and T < 325 then
		ok = true
	end
	enabledCache[body] = ok
	return ok
end

local constCache: { [any]: any } = setmetatable({}, { __mode = "k" }) :: any
local function consts(body: any): any
	local c = constCache[body]
	if c then
		return c
	end
	local oceanic = body.Archetype == "Oceanic"
	c = {
		Seed = ((body.Seed or 1) % 997) * 0.6173 + 3.1,
		T0 = body.SurfaceTempK or 288,
		Wet = if oceanic then 0.7 else 0.6,
		-- the highest peaks are ~16 K colder than the coast (lapse rate on game-scale mountains)
		Lapse = 16 / max(body.MaxElevation or 300, 60),
		-- worlds with a spawn pole keep that pole temperate (SphericalPlanetMath makes it a lush
		-- plateau), so its climate is squeezed toward mid-latitudes; the other pole stays frozen
		NorthTemperate = body.LocalSpawnDir ~= nil,
	}
	constCache[body] = c
	return c
end

function M.LayerAngle(t: number): number
	return (t * M.LAYER_SPEED) % (2 * PI)
end

-- body-local direction -> layer-frame direction at time t (and back)
function M.ToLayer(dl: Vector3, t: number): Vector3
	return CFrame.Angles(0, M.LayerAngle(t), 0):VectorToObjectSpace(dl)
end
function M.FromLayer(dL: Vector3, t: number): Vector3
	return CFrame.Angles(0, M.LayerAngle(t), 0):VectorToWorldSpace(dL)
end

------------------------------------------------------------------------------------------------
-- Fields (layer frame)
------------------------------------------------------------------------------------------------
local function latDeg(d: Vector3): number
	return math.deg(math.asin(clamp(abs(d.Y), 0, 1)))
end

local function synoptic(c: any, d: Vector3, t: number): number
	local s = SYN_SCALE
	local tt = t / EVOLVE
	local sd = c.Seed
	-- domain warp: lows curl into comma shapes instead of round blobs
	local wx = noise(d.X * 1.3 + sd, d.Y * 1.3 + tt * 0.35, d.Z * 1.3)
	local wz = noise(d.X * 1.3 - 7.1, d.Y * 1.3 - sd, d.Z * 1.3 + tt * 0.35)
	local x, y, z = d.X * s + wx * 0.9, d.Y * s * 1.15, d.Z * s + wz * 0.9
	local p = noise(x + sd, y + tt, z - sd) + 0.5 * noise(x * 2.1 - sd, y * 2.1 + tt * 1.7 + 5.3, z * 2.1 + 1.7)
	p *= 1.35
	local ld = latDeg(d)
	local belt = 0.38 * exp(-((ld - 30) / 11) ^ 2) - 0.22 * exp(-(ld / 9) ^ 2) - 0.22 * exp(-((ld - 60) / 12) ^ 2)
	return clamp(p + belt, -1.6, 1.6)
end

local function tangents(d: Vector3): (Vector3, Vector3)
	local e = Vector3.yAxis:Cross(d)
	if e.Magnitude < 1e-4 then
		e = Vector3.xAxis:Cross(d)
	end
	e = e.Unit
	return e, d:Cross(e)
end

local function moisture(c: any, d: Vector3, t: number, p: number): number
	local tt = t / (EVOLVE * 1.6)
	local ld = latDeg(d)
	local m = c.Wet + 0.34 * noise(d.X * 3.3 - c.Seed, d.Y * 3.3 + tt, d.Z * 3.3 + 9.2)
	m += 0.16 * exp(-(ld / 10) ^ 2) -- equatorial trough
	m -= 0.14 * exp(-((ld - 27) / 10) ^ 2) -- subtropical deserts
	m -= 0.2 * p -- lows draw moist air in; highs sink and dry out
	return clamp(m, 0, 1)
end

local function convCell(c: any, d: Vector3, t: number): number
	local tt = t / CELL_EVOLVE
	local s = CONV_SCALE
	local n = noise(d.X * s + c.Seed * 3, d.Y * s + tt, d.Z * s - tt * 0.6) + 0.4 * noise(d.X * s * 2.2, d.Y * s * 2.2 - c.Seed, d.Z * s * 2.2 + tt * 1.4)
	return clamp(n * 0.6 + 0.5, 0, 1) -- ~0..1, most of the area 0.3..0.7
end

------------------------------------------------------------------------------------------------
-- Forced weather (Testing Mode)
------------------------------------------------------------------------------------------------
M.PRESETS = {
	Clear = { Cover = 0.04, Precip = 0, Storm = 0, Conv = 0.1, Fog = 0, Front = 0, Moist = 0.35, Pressure = 1.0, High = 0.1 },
	["Fair weather cumulus"] = { Cover = 0.28, Precip = 0, Storm = 0, Conv = 0.35, Fog = 0, Front = 0, Moist = 0.5, Pressure = 0.5, High = 0.2 },
	["Partly cloudy"] = { Cover = 0.5, Precip = 0, Storm = 0, Conv = 0.45, Fog = 0, Front = 0, Moist = 0.58, Pressure = 0.15, High = 0.5 },
	Overcast = { Cover = 0.96, Precip = 0, Storm = 0, Conv = 0.05, Fog = 0, Front = 0.2, Moist = 0.72, Pressure = -0.3, High = 0.6 },
	Fog = { Cover = 0.2, Precip = 0, Storm = 0, Conv = 0, Fog = 1, Front = 0, Moist = 0.95, Pressure = 0.6, High = 0.1 },
	Drizzle = { Cover = 0.98, Precip = 0.12, Storm = 0, Conv = 0.05, Fog = 0.35, Front = 0.2, Moist = 0.85, Pressure = -0.3, High = 0.4 },
	Showers = { Cover = 0.62, Precip = 0.45, Storm = 0, Conv = 0.62, Fog = 0, Front = 0.1, Moist = 0.75, Pressure = -0.2, High = 0.4, Cell = 0.8 },
	Rain = { Cover = 1, Precip = 0.45, Storm = 0, Conv = 0.15, Fog = 0.1, Front = 0.55, Moist = 0.88, Pressure = -0.8, High = 0.7 },
	["Heavy rain"] = { Cover = 1, Precip = 0.85, Storm = 0.05, Conv = 0.3, Fog = 0.15, Front = 0.85, Moist = 0.95, Pressure = -1.1, High = 0.8 },
	Thunderstorm = { Cover = 0.92, Precip = 0.9, Storm = 1, Conv = 0.95, Fog = 0.05, Front = 0.6, Moist = 0.92, Pressure = -0.9, High = 0.9, Cell = 1 },
	Snow = { Cover = 1, Precip = 0.45, Storm = 0, Conv = 0.1, Fog = 0.15, Front = 0.4, Moist = 0.8, Pressure = -0.6, High = 0.6, Kind = "Snow" },
	Blizzard = { Cover = 1, Precip = 0.95, Storm = 0, Conv = 0.1, Fog = 0.3, Front = 0.95, Moist = 0.9, Pressure = -1.2, High = 0.7, Kind = "Snow", Gust = 1.3 },
}
M.PRESET_ORDER = { "Auto", "Clear", "Fair weather cumulus", "Partly cloudy", "Overcast", "Fog", "Drizzle", "Showers", "Rain", "Heavy rain", "Thunderstorm", "Snow", "Blizzard" }

local function override(): any?
	local ok, v = pcall(function()
		return workspace:GetAttribute("WeatherOverride")
	end)
	if ok and type(v) == "string" and v ~= "" and v ~= "Auto" then
		return M.PRESETS[v], v
	end
	return nil
end
function M.GetOverride(): string?
	local _, name = override()
	return name
end

------------------------------------------------------------------------------------------------
-- Naming
------------------------------------------------------------------------------------------------
local function nameOf(s: any): string
	if s.Precip > 0.04 then
		if s.Kind == "Snow" then
			if s.Precip > 0.7 and s.Gust > 0.6 then
				return "Blizzard"
			end
			return if s.Precip > 0.55 then "Heavy snow" elseif s.Precip > 0.2 then "Snow" else "Light snow"
		elseif s.Kind == "Sleet" then
			return "Sleet"
		end
		if s.Storm > 0.25 then
			return if s.Kind == "Hail" then "Thunderstorm with hail" else "Thunderstorm"
		end
		if s.Cell > 0.3 and s.Cover < 0.85 then
			return "Showers"
		end
		return if s.Precip > 0.62 then "Heavy rain" elseif s.Precip > 0.28 then "Rain" elseif s.Precip > 0.12 then "Light rain" else "Drizzle"
	end
	if s.Fog > 0.5 then
		return "Fog"
	elseif s.Fog > 0.25 then
		return "Mist"
	end
	local c = s.Cover
	return if c < 0.1 then "Clear" elseif c < 0.3 then "Mostly clear" elseif c < 0.58 then "Partly cloudy" elseif c < 0.85 then "Mostly cloudy" else "Overcast"
end
M.NameOf = nameOf

------------------------------------------------------------------------------------------------
-- Core sample in the layer frame
------------------------------------------------------------------------------------------------
-- sunUp: cos of the sun's zenith angle at the spot (nil = assume mid-morning)
-- elevStuds: ground height above sea level (nil = 0)
local function core(body: any, d: Vector3, t: number, sunUp: number?, elevStuds: number?, wantName: boolean): State
	local c = consts(body)
	local su = if sunUp then sunUp else 0.4
	local elev = max(elevStuds or 0, 0)
	local p = synoptic(c, d, t)
	-- pressure gradient (fronts)
	local e, n = tangents(d)
	local eps = 0.02
	local pe = synoptic(c, (d + e * eps).Unit, t)
	local pn = synoptic(c, (d + n * eps).Unit, t)
	local g = sqrt((pe - p) ^ 2 + (pn - p) ^ 2) / eps / SYN_SCALE
	M._lastG = g
	local front = smoothstep(3.8, 6.5, g) * smoothstep(0.6, -0.2, p) -- fronts trail from lows
	local m = moisture(c, d, t, p)
	m = clamp(m + 0.15 * front, 0, 1)
	-- temperature at the ground
	local yT = d.Y
	if c.NorthTemperate and yT > 0 then
		yT *= 0.57
	end
	local s2 = yT * yT
	local Tbase = c.T0 + 14 - 45 * s2 - elev * c.Lapse
	-- cloud cover
	local cover = clamp(0.4 - 0.6 * p + 0.8 * (m - 0.55) + 0.5 * front, 0, 1)
	local day = smoothstep(-0.05, 0.6, su)
	local damp = 1 - 0.65 * cover
	local T = Tbase + (6 * day - 4 * (1 - day)) * damp
	-- convection: heating of warm moist air, plus lifting at fronts and in lows
	local warm = smoothstep(283, 298, Tbase)
	local conv = day * smoothstep(0.42, 0.78, m) * warm * (0.75 + 0.5 * max(-p, 0)) + 0.45 * front * smoothstep(0.5, 0.8, m)
	conv = clamp(conv * (1 - 0.5 * smoothstep(0.3, 1.0, p)), 0, 1) -- subsiding air in highs caps it
	local cv = convCell(c, d, t)
	local thr = 1 - 0.42 * conv
	local cell = smoothstep(thr, thr + 0.1, cv) * smoothstep(0.25, 0.55, conv)
	-- convection adds its own cloud (scattered towers)
	cover = clamp(cover + 0.35 * conv * (1 - cover) + 0.4 * cell, 0, 1)
	-- steady rain under thick cloud in lows and at fronts
	local strat = smoothstep(0.86, 1.0, cover) * smoothstep(0.62, 0.9, m + 0.25 * front)
	-- light to moderate in a low; heavy only in a strong frontal band
	strat *= 0.22 + 0.78 * max(front, 0.6 * smoothstep(0.3, 1.2, -p))
	local precip = max(strat, cell * (0.45 + 0.55 * conv))
	local storm = cell * smoothstep(0.55, 0.85, conv) * smoothstep(282, 291, T)
	-- radiation fog: moist, calm (no strong gradient), clear, night or dawn, low ground
	local night = 1 - smoothstep(-0.05, 0.3, su)
	local calm = 1 - smoothstep(1.2, 3.0, g)
	local fog = smoothstep(0.72, 0.92, m) * calm * night * (1 - smoothstep(0.45, 0.9, cover)) * (1 - smoothstep(60, 220, elev))
	-- a fog patchiness field so it settles in some places and not others
	fog *= smoothstep(-0.15, 0.25, noise(d.X * 9 + c.Seed, d.Y * 9, d.Z * 9 + t / 3000))
	local kind = "Rain"
	if T < 272.6 then
		kind = "Snow"
	elseif T < 275 then
		kind = "Sleet"
	elseif storm > 0.7 and conv > 0.85 then
		kind = "Hail"
	end
	local high = clamp(0.45 * m + 0.7 * front + 0.3 * smoothstep(0, 1, -p) + 0.25 * noise(d.X * 5 - c.Seed, d.Y * 5 + t / 2000, d.Z * 5), 0, 1)
	local s: any = {
		Cover = cover,
		Precip = precip,
		Kind = kind,
		Storm = storm,
		Conv = conv,
		Cell = cell,
		Strat = strat,
		Front = front,
		Fog = fog,
		Moist = m,
		Pressure = p,
		TempK = T,
		Gust = clamp(storm * 1.2 + front * 0.45 + cell * 0.3, 0, 1.5),
		High = high,
		Forced = false,
		Name = "",
	}
	-- forced weather: replace the field (cells keep a little spatial variety for natural cloud shapes)
	local ov = override()
	if ov then
		s.Forced = true
		s.Cover = clamp(ov.Cover + (if ov.Cover < 0.9 then 0.18 * (cv - 0.5) else 0), 0, 1)
		s.Precip = ov.Precip
		s.Storm = ov.Storm
		s.Conv = ov.Conv
		s.Fog = ov.Fog
		s.Front = ov.Front
		s.Moist = ov.Moist
		s.Pressure = ov.Pressure
		s.High = ov.High
		s.Strat = if (ov.Cell or 0) > 0 then 0 else ov.Precip
		local ocell = ov.Cell or 0
		s.Cell = if ocell > 0 then smoothstep(0.42, 0.55, cv) * ocell else 0
		s.Gust = ov.Gust or clamp(ov.Storm * 1.2 + ov.Front * 0.45, 0, 1.5)
		if ov.Kind then
			s.Kind = ov.Kind
			s.TempK = min(T, 268)
		elseif s.Kind == "Snow" or s.Kind == "Sleet" then
			s.Kind = "Rain" -- forced rain stays rain even where it is cold
			s.TempK = max(T, 279)
		elseif ov.Storm > 0.8 then
			s.Kind = "Rain"
		end
	end
	if wantName then
		s.Name = nameOf(s)
	end
	return s
end

--[[
	Sample(body, dlBody, t, opts) -> State at a spot on the ground (or under the camera).
	opts: SunUp (cos zenith), ElevStuds (height above sea level)
]]
function M.Sample(body: any, dl: Vector3, t: number, opts: any?): State
	local o = opts or {}
	return core(body, M.ToLayer(dl, t), t, o.SunUp, o.ElevStuds, true)
end

-- Cloud lattice cell (layer frame direction); sunL = sun direction in the layer frame
function M.CellAt(body: any, dL: Vector3, t: number, sunL: Vector3?): State
	return core(body, dL, t, if sunL then dL:Dot(sunL) else nil, nil, false)
end

-- Pressure in the body frame (PlanetWind blows round these highs and lows)
function M.PressureBody(body: any, dl: Vector3, t: number): number
	return synoptic(consts(body), M.ToLayer(dl, t), t) * 0.75
end

-- Extra wind (storm outflow, frontal gusts): factor to multiply the wind by
function M.WindBoost(body: any, dl: Vector3, t: number): number
	local s = core(body, M.ToLayer(dl, t), t, nil, nil, false)
	return 1 + s.Gust
end

return M

