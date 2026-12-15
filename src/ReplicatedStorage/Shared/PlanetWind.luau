--!native
-- PlanetWind
-- Near-surface wind (10 m) on any body, from the body's own physical properties.
--
--   * No atmosphere (or a trace one): no wind at all.
--   * Strength: the stellar (plus tidal) heating drives the circulation; for the same heating a
--     denser atmosphere moves more slowly, U ~ (F / rho)^(1/3). Faster rotation keeps a stronger
--     equator-to-pole temperature contrast, so stronger winds.
--   * Pattern: the number of circulation cells per hemisphere grows with rotation rate and size
--     (Earth: 3 = trade winds, westerlies, polar easterlies; slow rotators like Titan/Venus: 1 Hadley
--     cell; fast giants: many bands). Calm belts sit where cells meet (doldrums, horse latitudes).
--   * Weather: drifting high/low pressure systems. Wind blows around them (geostrophic, turned by
--     Coriolis, none at the equator) and slightly in toward the lows (surface friction); on slow
--     rotators it blows straight down the pressure gradient. Large areas fall calm at times.
--   * Day/night: daytime convection mixes fast air down to the ground; nights and dawns are calmer
--     (damped under thick atmospheres, which barely cool at night).
--   * Terrain: ridges and peaks are windier, valleys and basins sheltered, open water a little
--     windier than land (smoother surface). Gusts are stronger over rough ground.
--
-- WindAt returns the real wind (m/s). WaveWind returns the "Earth-equivalent" wind for waves: the
-- stress that raises waves goes with rho_air * U^2, so thin air barely ripples water (Mars-like) and
-- thick air raises waves at low speed (Titan-like).

local M = {}

local sqrt, clamp, max, min, abs, noise = math.sqrt, math.clamp, math.max, math.min, math.abs, math.noise
local PI = math.pi

local EARTH_RADIUS = 16400 -- game studs (Verdant Prime is the Earth analogue)
local EARTH_DAY = 2400 -- game seconds
local BASE_WIND = 7.0 -- m/s, Earth-like mean surface wind for flux 1, rho 1
local MEAN_MOLAR = {
	-- mean molar mass relative to Earth air (density at the same P, T)
	Desert = 1.52, -- CO2
	Volcanic = 1.45, -- CO2 + SO2
	VolcanicSulfur = 2.2, -- SO2
	HazyAtmospheric = 0.97, -- N2 + CH4
	Cryogenic = 0.97, -- N2
	GasGiant = 0.08, -- H2/He
	IceGiant = 0.1,
}

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

local climateCache: { [any]: any } = {}

-- Earth-like worlds: the wind blows round WeatherSystem's own highs and lows (the same ones that
-- bring the clouds and rain), with gusts in storms and at fronts
local WX: any = nil
do
	local m = script.Parent:FindFirstChild("WeatherSystem")
	if m then
		local ok, r = pcall(require, m)
		if ok then
			WX = r
		end
	end
end

-- Per-body climate constants (cached)
function M.Climate(body: any): any
	local c = climateCache[body]
	if c then
		return c
	end
	local P = body.AtmosphereParams
	local pAtm = if P and P.HasAtmosphere ~= false then (P.SurfacePressureAtm or 0) else 0
	local T = max(body.SurfaceTempK or 288, 30)
	local molar = MEAN_MOLAR[body.Archetype or ""] or 1
	local rho = pAtm * (288 / T) * molar -- relative to Earth sea-level air
	local giant = body.Archetype == "GasGiant" or body.Archetype == "IceGiant"
	-- rotation rate relative to Earth's day; tidally locked moons turn once per orbit (days): slow
	local rot: number
	if (body.RotationPeriod or 0) > 0 then
		rot = EARTH_DAY / body.RotationPeriod
	elseif body.TidallyLocked then
		rot = 0.06
	else
		rot = 0.3
	end
	local size = (body.Radius or EARTH_RADIUS) / EARTH_RADIUS
	local cells = clamp(math.floor(3 * sqrt(rot * size) + 0.5), 1, 8)
	local flux = max((body.StellarFlux or 1) + (body.TidalHeatingK or 0) / 2000, 0.01)
	local U0 = 0
	if pAtm > 0.002 then
		if giant then
			-- deep atmospheres powered by internal heat: fast banded jets
			U0 = 45 * clamp(rot, 0.3, 3) ^ 0.5
		else
			U0 = BASE_WIND * flux ^ (1 / 3) * max(rho, 0.01) ^ (-1 / 3) * clamp(rot, 0.05, 4) ^ 0.2
			-- very thin air (< ~5 mbar) cannot hold a steady circulation near the ground
			U0 *= smoothstep(0.002, 0.03, pAtm)
			U0 = min(U0, 25)
		end
	end
	c = {
		Rho = rho,
		PressureAtm = pAtm,
		Rot = rot,
		Cells = cells,
		U0 = U0,
		-- how strongly the Coriolis effect turns the wind (0 = straight down the pressure gradient)
		RotK = smoothstep(0.03, 0.5, rot),
		-- day/night swing: thick atmospheres keep the same temperature day and night
		DiurnalK = clamp(1 - (rho - 1) / 6, 0.15, 1) * (if giant then 0 else 1),
		-- weather-system scale: more, smaller systems on fast-spinning worlds
		SynScale = 1.4 + 0.9 * sqrt(cells),
		Seed = (body.Seed or 1) * 0.731,
		Giant = giant,
	}
	climateCache[body] = c
	return c
end

local function tangentBasis(dl: Vector3): (Vector3, Vector3)
	local pole = Vector3.yAxis
	local east = pole:Cross(dl)
	if east.Magnitude < 1e-4 then
		east = Vector3.xAxis:Cross(dl)
	end
	east = east.Unit
	local north = dl:Cross(east)
	return east, north
end
M.TangentBasis = tangentBasis

-- Mean circulation (cells/bands), body-local vector in units of U0
local function zonal(c: any, dl: Vector3, east: Vector3, north: Vector3): Vector3
	local lat = math.asin(clamp(dl.Y, -1, 1))
	local alat = abs(lat)
	local n = c.Cells
	local x = alat / (PI * 0.5) * n -- 0..n: which cell, and where in it
	local cell = math.floor(x)
	if cell >= n then
		cell = n - 1
	end
	local f = x - cell
	-- calm where cells meet (doldrums at the equator, horse latitudes, polar front)
	local shape = math.sin(PI * f) ^ 0.7
	local westerly = (cell % 2 == 1)
	local zs = (if westerly then 1.25 else -0.9) * shape
	-- surface branch: equatorward in direct (Hadley/polar) cells, poleward in Ferrel cells
	local ms = (if westerly then 0.35 else -0.35) * math.sin(PI * f) * (if lat >= 0 then 1 else -1)
	if n == 1 then
		-- one big cell (slow rotator): weak easterlies, flow toward the equator
		zs = -0.35 * shape
		ms = -0.6 * math.sin(PI * f) * (if lat >= 0 then 1 else -1)
	end
	if c.Giant then
		zs = math.cos(lat * n * 2) * 1.0
		ms = 0
	end
	return east * zs + north * ms
end

-- Pressure field of drifting weather systems (0-centred, ~[-1, 1])
local function pressure(c: any, d: Vector3, t: number): number
	local s = c.SynScale
	-- systems drift east (rotate the field about the pole) and evolve
	local a = t / (EARTH_DAY * 20) * (0.6 + 0.4 * c.RotK)
	local ca, sa = math.cos(a), math.sin(a)
	local x = d.X * ca - d.Z * sa
	local z = d.X * sa + d.Z * ca
	local sd = c.Seed
	local tz = t / (EARTH_DAY * 6)
	return noise(x * s + sd, d.Y * s * 1.2 + tz, z * s - sd)
		+ 0.45 * noise(x * s * 2.3 - sd, d.Y * s * 2.3, z * s * 2.3 + tz * 1.7 + 11.3)
end

-- Terrain exposure: ridges windier, basins sheltered. Cached per ~80-stud cell.
local exposureCache: { [string]: number } = {}
local exposureCount = 0
local function exposure(body: any, PM: any, dl: Vector3): number
	if not PM or not PM.SampleSurface then
		return 1
	end
	local R = body.Radius or EARTH_RADIUS
	local q = 80 / R
	local key = body.Id .. ":" .. math.floor(dl.X / q) .. ":" .. math.floor(dl.Y / q) .. ":" .. math.floor(dl.Z / q)
	local v = exposureCache[key]
	if v then
		return v
	end
	local seaR = if body.HasOcean then (body.OceanRadius or R) else -math.huge
	local function h(d: Vector3): number
		local ok, r = pcall(PM.SampleSurface, body, d, false)
		if not ok or typeof(r) ~= "number" then
			return R
		end
		return max(r, seaR)
	end
	local east, north = tangentBasis(dl)
	local h0 = h(dl)
	local sum = 0
	local ang = 320 / R
	for k = 0, 5 do
		local a = k / 6 * 2 * PI
		sum += h((dl + (east * math.cos(a) + north * math.sin(a)) * ang).Unit)
	end
	local tpi = h0 - sum / 6 -- topographic position: + on ridges, - in hollows
	local maxE = max(body.MaxElevation or 300, 50)
	local elevK = clamp((h0 - R) / maxE, 0, 1)
	v = clamp(1 + tpi / 110, 0.35, 1.7) * (1 + 0.4 * elevK)
	if body.HasOcean and h0 <= seaR + 0.01 then
		v *= 1.12 -- smooth water surface: less drag than land
	end
	exposureCount += 1
	if exposureCount > 4000 then
		table.clear(exposureCache)
		exposureCount = 0
	end
	exposureCache[key] = v
	return v
end
M.Exposure = exposure

--[[
	WindAt(body, dl, t, opts) -> (windLocal: Vector3 m/s tangent in body-local axes, speed m/s, info)
	dl: body-local unit direction. t: server time. opts (optional):
	  PM       SphericalPlanetMath (enables terrain exposure)
	  SunUp    dot(local up, sun direction) at that spot (enables the day/night swing)
	  NoGust   true for the steady (gust-free) wind
	info = { Mean, Exposure, Calm, Diurnal, Gust, Rho }
]]
function M.WindAt(body: any, dl: Vector3, t: number, opts: any?): (Vector3, number, any)
	local c = M.Climate(body)
	if c.U0 <= 0 then
		return Vector3.zero, 0, { Mean = 0, Exposure = 1, Calm = 0, Diurnal = 1, Gust = 1, Rho = c.Rho }
	end
	local o: any = opts or {}
	local east, north = tangentBasis(dl)
	local mean = zonal(c, dl, east, north)
	-- weather systems: gradient of the pressure field along the surface
	local eps = 0.012
	local wxOn = WX ~= nil and WX.IsEnabled(body)
	local pf = if wxOn then function(dd: Vector3): number
		return WX.PressureBody(body, dd, t)
	end else function(dd: Vector3): number
		return pressure(c, dd, t)
	end
	local p0 = pf(dl)
	local pe = pf((dl + east * eps).Unit)
	local pn = pf((dl + north * eps).Unit)
	local gE, gN = (pe - p0) / eps, (pn - p0) / eps
	-- normalise by the field's typical gradient so a strong system gives ~1.3 x U0
	local gnorm = M.GRAD_NORM / c.SynScale
	gE *= gnorm
	gN *= gnorm
	local lat = math.asin(clamp(dl.Y, -1, 1))
	local hemi = clamp(lat / math.rad(12), -1, 1) -- no Coriolis turning on the equator
	local theta = math.rad(68) * c.RotK * abs(hemi) -- 0: down-gradient, 68 deg: nearly along isobars
	local s = if hemi >= 0 then 1 else -1
	-- down-gradient (toward low pressure) and the along-isobar (geostrophic) direction
	local dgE, dgN = -gE, -gN
	local geE, geN = -gN * s, gE * s
	local ct, st = math.cos(theta), math.sin(theta)
	local synE = dgE * ct + geE * st
	local synN = dgN * ct + geN * st
	local wind = mean * 0.6 + (east * synE + north * synN) * 0.95
	-- broad calm spells: whole regions fall still for hours (high-pressure ridges)
	local sd = c.Seed
	local calmN = noise(dl.X * 1.9 + sd * 2, dl.Y * 1.9 + t / (EARTH_DAY * 4), dl.Z * 1.9 - sd)
	local calm = smoothstep(-0.38, 0.22, calmN + 0.15 * p0)
	-- day/night
	local diurnal = 1
	if o.SunUp then
		local day = smoothstep(-0.12, 0.45, o.SunUp)
		diurnal = 1 - c.DiurnalK * 0.5 * (1 - day)
	end
	local expo = if o.PM then exposure(body, o.PM, dl) else 1
	local speedV = wind * c.U0 * calm * diurnal * expo
	if wxOn then
		local okB, boost = pcall(WX.WindBoost, body, dl, t)
		if okB and type(boost) == "number" then
			-- storms and fronts are never calm
			speedV = (wind * c.U0 * max(calm, 0.6 * (boost - 1)) * diurnal * expo) * boost
		end
	end
	local gust = 1
	if not o.NoGust then
		local rough = clamp(1.3 - expo * 0.5, 0.3, 1)
		local gn = noise(t * 0.55 + sd, dl.X * 40, dl.Z * 40) + 0.5 * noise(t * 1.7 - sd, dl.Y * 40, 3.1)
		gust = max(1 + gn * (0.25 + 0.35 * rough), 0.2)
		speedV *= gust
	end
	local speed = speedV.Magnitude
	return speedV, speed, { Mean = c.U0, Exposure = expo, Calm = calm, Diurnal = diurnal, Gust = gust, Rho = c.Rho, Cells = c.Cells }
end
M.GRAD_NORM = 0.85

-- Earth-equivalent wind for raising waves (m/s): same surface stress rho*U^2 as on Earth
function M.WaveWind(body: any, speed: number): number
	local c = M.Climate(body)
	return min(speed * sqrt(max(c.Rho, 0)), 30)
end

-- The climate's typical wave wind far out at sea (drives the long swell from distant storms)
function M.MeanWaveWind(body: any): number
	local c = M.Climate(body)
	return min(c.U0 * sqrt(max(c.Rho, 0)), 30)
end

------------------------------------------------------------------------------------------------
-- Client driver: workspace.GlobalWind (grass sway, particles) from the wind where the camera is
------------------------------------------------------------------------------------------------
local driverOn = false
-- A local gust that wins over the planet's wind while set (ShipDownwash: a hovering ship's
-- downwash flattening the grass). nil hands GlobalWind back to the driver.
local windOverride: Vector3? = nil
function M.SetOverride(v: Vector3?)
	windOverride = v
	if v then
		pcall(function()
			workspace.GlobalWind = v
		end)
	end
end
function M.HasOverride(): boolean
	return windOverride ~= nil
end
function M.StartClientDriver(registry: any, PM: any)
	if driverOn then
		return
	end
	driverOn = true
	local Lighting = game:GetService("Lighting")
	local cur = Vector3.zero
	task.spawn(function()
		while true do
			task.wait(0.25)
			local cam = workspace.CurrentCamera
			if cam and registry and registry.GetNearestPlanet then
				local camPos = cam.CFrame.Position
				local ok, body, surfDist = pcall(registry.GetNearestPlanet, camPos)
				local want = Vector3.zero
				local real = 0
				if ok and body and body.IsSpherical and surfDist and surfDist < 1500 then
					local cf = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(body.Center)
					local C = body.Center or cf.Position
					local rel = camPos - C
					if rel.Magnitude > 1 then
						local upW = rel.Unit
						local dl = cf:VectorToObjectSpace(upW)
						local sunUp = upW:Dot(Lighting:GetSunDirection())
						local okW, wl, sp = pcall(M.WindAt, body, dl, workspace:GetServerTimeNow(), { PM = PM, SunUp = sunUp })
						if okW and sp > 0.01 then
							-- GlobalWind is in studs/s and drives grass sway: use the air's push (rho U^2) so thin
							-- air barely stirs it, capped so storms don't flatten everything
							local push = M.WaveWind(body, sp)
							want = cf:VectorToWorldSpace(wl.Unit) * clamp(push * 0.9, 0, 28)
							real = sp
						end
					end
				end
				cur = cur:Lerp(want, 0.25)
				if not windOverride then
					pcall(function()
						workspace.GlobalWind = cur
					end)
				end
				workspace:SetAttribute("LocalWindMS", math.floor(real * 10 + 0.5) / 10)
			end
		end
	end)
end

return M

