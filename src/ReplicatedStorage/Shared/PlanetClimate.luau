--!strict
-- PlanetClimate.luau
-- Temperature-driven planet generator. One number, the planet's global mean surface temperature
-- (Kelvin), decides the whole world:
--   * terrain family (ice shell / continents / dry scorched plates / volcanic rifts)
--   * sea state: frozen solid, pack ice at the poles, liquid, shrinking and salty, boiled away,
--     or replaced by lava seas
--   * local climate: temperature falls toward the poles (scaled by how well the air carries heat)
--     and with altitude (lapse rate), so snow lines, tree lines and ice caps move with the slider
--   * rock colour: nitrogen frost and tholins, water ice, tundra, forests and deserts, baked
--     oxidised rock, then rock glowing like a stove plate (black-body colour above ~750 K) and lava
--   * the atmosphere (thin N2 haze -> N2/O2 -> steam -> CO2/H2SO4 shroud -> rock vapour)
--   * ground weather read by ClimateEffectsController (snow, diamond dust, spindrift, steam,
--     heat haze, embers, ash)
-- Used by SystemGenerator (overrides from the Planet Generator tab), SphericalPlanetMath (surface
-- shape + colour) and the client renderers.

local PlanetClimate = {}

PlanetClimate.MIN_K = 30
PlanetClimate.MAX_K = 3000

PlanetClimate.PRESETS = {
	{ Name = "Nitrogen ice", K = 45 },
	{ Name = "Ice moon", K = 110 },
	{ Name = "Snowball", K = 215 },
	{ Name = "Ice age", K = 262 },
	{ Name = "Temperate", K = 288 },
	{ Name = "Hothouse", K = 322 },
	{ Name = "Steam", K = 368 },
	{ Name = "Scorched", K = 640 },
	{ Name = "Lava", K = 1300 },
	{ Name = "Magma ocean", K = 2200 },
}

local function clamp01(x: number): number
	return math.clamp(x, 0, 1)
end

local function smoothstep(e0: number, e1: number, x: number): number
	if e0 == e1 then
		return if x >= e1 then 1 else 0
	end
	local t = clamp01((x - e0) / (e1 - e0))
	return t * t * (3 - 2 * t)
end

local function lerp(a: number, b: number, t: number): number
	return a + (b - a) * t
end

local function rgb(r: number, g: number, b: number): Color3
	return Color3.fromRGB(r, g, b)
end

PlanetClimate.Smoothstep = smoothstep

-- Black-body colour (what hot rock / lava looks like to the eye, normalised brightness)
local BB: { { number } } = {
	{ 650, 0.16, 0.00, 0.00 },
	{ 800, 0.46, 0.04, 0.00 },
	{ 950, 0.70, 0.12, 0.01 },
	{ 1100, 0.90, 0.24, 0.03 },
	{ 1300, 1.00, 0.38, 0.07 },
	{ 1600, 1.00, 0.54, 0.18 },
	{ 2000, 1.00, 0.68, 0.34 },
	{ 2600, 1.00, 0.80, 0.56 },
	{ 3200, 1.00, 0.87, 0.70 },
}

function PlanetClimate.BlackBody(k: number): Color3
	if k <= BB[1][1] then
		local f = clamp01(k / BB[1][1])
		return Color3.new(BB[1][2] * f, 0, 0)
	end
	for i = 2, #BB do
		local a, b = BB[i - 1], BB[i]
		if k <= b[1] then
			local t = (k - a[1]) / (b[1] - a[1])
			return Color3.new(lerp(a[2], b[2], t), lerp(a[3], b[3], t), lerp(a[4], b[4], t))
		end
	end
	local l = BB[#BB]
	return Color3.new(l[2], l[3], l[4])
end

function PlanetClimate.Classify(t: number): (string, string)
	if t < 75 then
		return "Nitrogen-ice world", "Nitrogen and methane frost fill the basins, tholin-stained water-ice uplands, a faint blue haze. Like Pluto."
	elseif t < 150 then
		return "Ice-shell world", "Water ice as hard as rock, reddish fracture lines and chaos terrain, no liquid anywhere. Like Europa."
	elseif t < 245 then
		return "Snowball world", "One ice sheet pole to pole, the seas frozen flat, glacier-blue crevasses and dry diamond-dust air."
	elseif t < 276 then
		return "Ice-age world", "Ice caps reach mid-latitudes, pack ice on the seas, tundra and a narrow green belt at the equator."
	elseif t < 305 then
		return "Temperate world", "Liquid oceans, forests and deserts, polar ice caps and snow on the high peaks."
	elseif t < 345 then
		return "Hothouse world", "No ice left, deserts spreading out of the tropics, a humid and cloudy sky."
	elseif t < 390 then
		return "Steam world", "Near-boiling seas shrinking back, white salt flats on the exposed shelves, thick steamy cloud."
	elseif t < 760 then
		return "Scorched world", "Oceans boiled away (runaway greenhouse), baked dark rock and salt basins under a yellow sulfuric sky."
	elseif t < 1250 then
		return "Incandescent world", "The rock itself glows dull red, brightest in the canyons, with lava pooling on the canyon floors."
	elseif t < 1900 then
		return "Lava world", "Lava seas and glowing rifts between plates of black crust, rock-vapour haze. Like CoRoT-7b."
	end
	return "Magma-ocean world", "Almost the whole surface is molten; thin plates of crust drift on a glowing sea. Like 55 Cancri e."
end

export type ClimateProfile = {
	TempK: number,
	Label: string,
	Description: string,
	Archetype: string,
	HasOcean: boolean,
	FrozenSea: boolean,
	SeaDropFrac: number,
	LatDelta: number,
	Lapse: number,
	LavaLevel: number?,
	Glow: number,
	Vegetation: boolean,
	HazeFloor: number,
	GlareBoost: number,
	OceanColor: Color3,
	OceanDeepColor: Color3,
	BiomeColor: Color3,
}

function PlanetClimate.Profile(tempK: number): ClimateProfile
	local t = math.clamp(tempK, PlanetClimate.MIN_K, PlanetClimate.MAX_K)
	local label, desc = PlanetClimate.Classify(t)

	local arch = if t < 150 then "Cryogenic" elseif t < 390 then "Terrestrial" elseif t < 1250 then "Desert" else "Volcanic"

	-- Heat transport: thin cold air and bare rock keep big contrasts; thick hot air evens them out
	local latDelta: number
	if t < 150 then
		latDelta = 34
	elseif t < 330 then
		latDelta = 46
	elseif t < 1100 then
		latDelta = lerp(46, 10, smoothstep(330, 700, t))
	else
		latDelta = lerp(10, 60, smoothstep(1100, 1700, t))
	end

	local lavaLevel: number? = nil
	if t >= 950 and t < 1250 then
		lavaLevel = lerp(-0.75, -0.32, smoothstep(950, 1250, t))
	elseif t >= 1250 then
		lavaLevel = lerp(-0.42, 0.42, smoothstep(1250, 2300, t))
	end

	local oceanCol = rgb(14, 58, 108)
	local oceanDeep = rgb(8, 22, 52)
	if t < 276 then
		oceanCol = rgb(16, 46, 82)
		oceanDeep = rgb(6, 16, 38)
	elseif t > 345 then
		oceanCol = rgb(52, 98, 112)
		oceanDeep = rgb(22, 46, 60)
	elseif t > 305 then
		oceanCol = rgb(18, 84, 112)
		oceanDeep = rgb(8, 30, 58)
	end

	local biome = if t < 75 then rgb(222, 206, 196)
		elseif t < 150 then rgb(212, 206, 198)
		elseif t < 245 then rgb(226, 236, 246)
		elseif t < 276 then rgb(180, 196, 200)
		elseif t < 305 then rgb(58, 178, 138)
		elseif t < 390 then rgb(196, 150, 96)
		elseif t < 760 then rgb(150, 118, 86)
		elseif t < 1250 then rgb(140, 70, 40)
		else rgb(238, 94, 42)

	local hazeFloor = 1.45
	local glareBoost = 1.25
	if t < 150 then
		hazeFloor, glareBoost = 0.9, 1.1
	elseif t < 245 then
		hazeFloor, glareBoost = 1.1, 1.2
	elseif t < 345 then
		hazeFloor, glareBoost = lerp(1.35, 1.9, smoothstep(276, 345, t)), 1.25
	elseif t < 390 then
		hazeFloor, glareBoost = 2.7, 1.3
	elseif t < 1100 then
		hazeFloor, glareBoost = 3.6, 1.4
	else
		hazeFloor, glareBoost = lerp(3.0, 2.2, smoothstep(1100, 2200, t)), 1.3
	end

	return {
		TempK = t,
		Label = label,
		Description = desc,
		Archetype = arch,
		HasOcean = (t >= 245 and t < 390),
		FrozenSea = (arch == "Terrestrial" and t < 245),
		SeaDropFrac = smoothstep(330, 395, t) * 0.3,
		LatDelta = latDelta,
		Lapse = if t < 700 then 36 else 22,
		LavaLevel = lavaLevel,
		Glow = smoothstep(720, 1500, t),
		Vegetation = (t >= 245 and t < 345),
		HazeFloor = hazeFloor,
		GlareBoost = glareBoost,
		OceanColor = oceanCol,
		OceanDeepColor = oceanDeep,
		BiomeColor = biome,
	}
end

-- Local surface temperature (K) at planet-local latitude y (= unitDir.Y) and elevation (0..1 of
-- MaxElevation above the datum). The 1/3 keeps the planet-wide average at the global value.
function PlanetClimate.LocalTemp(c: ClimateProfile, y: number, elev01: number): number
	return c.TempK + c.LatDelta * (1 / 3 - y * y) - c.Lapse * math.clamp(elev01, 0, 1.6)
end

-- Atmosphere for a temperature: blends anchor presets so the slider has no jumps
type Anchor = { K: number, Base: string, P: number, Cloud: number, Tint: Color3, MieMul: number, Ray: Vector3?, Abs: Vector3? }

local ANCHORS: { Anchor } = {
	{ K = 40, Base = "Cryogenic", P = 0.04, Cloud = 0.0, Tint = rgb(220, 232, 248), MieMul = 0.6 },
	{ K = 120, Base = "Cryogenic", P = 0.14, Cloud = 0.06, Tint = rgb(220, 234, 250), MieMul = 0.8 },
	{ K = 215, Base = "Cryogenic", P = 0.55, Cloud = 0.2, Tint = rgb(230, 240, 252), MieMul = 1.0 },
	{ K = 262, Base = "Terrestrial", P = 0.95, Cloud = 0.36, Tint = rgb(242, 246, 252), MieMul = 1.0 },
	{ K = 288, Base = "Terrestrial", P = 1.0, Cloud = 0.48, Tint = rgb(244, 248, 254), MieMul = 1.0 },
	{ K = 325, Base = "Oceanic", P = 1.25, Cloud = 0.62, Tint = rgb(238, 244, 250), MieMul = 1.2 },
	{ K = 372, Base = "Oceanic", P = 1.6, Cloud = 0.8, Tint = rgb(228, 232, 234), MieMul = 2.2 },
	-- Venus-like CO2 with sulfuric-acid cloud: yellow-white from space, dim orange daylight below
	{
		K = 520, Base = "HazyAtmospheric", P = 2.4, Cloud = 0.84, Tint = rgb(238, 220, 168), MieMul = 1.1,
		Ray = Vector3.new(0.060, 0.082, 0.120), Abs = Vector3.new(0.010, 0.060, 0.210),
	},
	{
		K = 900, Base = "HazyAtmospheric", P = 2.6, Cloud = 0.7, Tint = rgb(226, 196, 140), MieMul = 1.2,
		Ray = Vector3.new(0.062, 0.078, 0.104), Abs = Vector3.new(0.012, 0.070, 0.230),
	},
	-- Lava worlds: SO2 / ash plumes, then a thin rock-vapour (Na, SiO) atmosphere
	{ K = 1300, Base = "Volcanic", P = 0.75, Cloud = 0.3, Tint = rgb(128, 108, 98), MieMul = 1.0 },
	{ K = 2300, Base = "Volcanic", P = 0.35, Cloud = 0.1, Tint = rgb(214, 160, 112), MieMul = 0.7 },
}

function PlanetClimate.BuildAtmosphere(tempK: number, gravity: number, seed: number, AtmosphericScattering: any): any
	local t = math.clamp(tempK, PlanetClimate.MIN_K, PlanetClimate.MAX_K)
	local i1, i2, f = 1, 1, 0
	if t <= ANCHORS[1].K then
		i1, i2, f = 1, 1, 0
	elseif t >= ANCHORS[#ANCHORS].K then
		i1, i2, f = #ANCHORS, #ANCHORS, 0
	else
		for i = 2, #ANCHORS do
			if t <= ANCHORS[i].K then
				i1, i2 = i - 1, i
				f = smoothstep(0, 1, (t - ANCHORS[i - 1].K) / (ANCHORS[i].K - ANCHORS[i - 1].K))
				break
			end
		end
	end
	local function build(a: Anchor): any
		local p = AtmosphericScattering.BuildPresetForBody(a.Base, t, gravity, seed)
		p.SurfacePressureAtm = a.P
		p.CloudCoverage = a.Cloud
		p.CloudTintBase = a.Tint
		p.MieBeta = p.MieBeta * a.MieMul
		if a.Ray then
			p.RayleighBeta = a.Ray
		end
		if a.Abs then
			p.AbsorptionBeta = a.Abs
		end
		return p
	end
	local A = build(ANCHORS[i1])
	if i1 == i2 then
		return A
	end
	local B = build(ANCHORS[i2])
	local out: any = {}
	for k, va in pairs(A) do
		local vb = B[k]
		local tv = typeof(va)
		if vb == nil then
			out[k] = va
		elseif tv == "number" then
			out[k] = lerp(va, vb, f)
		elseif tv == "Vector3" then
			out[k] = va + (vb - va) * f
		elseif tv == "Color3" then
			out[k] = (va :: Color3):Lerp(vb, f)
		else
			out[k] = if f < 0.5 then va else vb
		end
	end
	return out
end

-- Surface shape: frozen seas, sea ice and lava seas (applied after the base terrain)
local function lavaRadius(planet: any, c: ClimateProfile): number?
	if c.LavaLevel == nil then
		return nil
	end
	local datum: number = planet.TerrainDatum or planet.OceanRadius or planet.Radius
	return datum + (c.LavaLevel :: number) * math.max(planet.MaxElevation or 82, 1)
end
PlanetClimate.LavaRadius = lavaRadius

local SEA_ICE_FREEBOARD = 2.6

-- Sea-surface temperature with a little noise so the pack-ice edge breaks up into floes
function PlanetClimate.SeaTemp(planet: any, unitDir: Vector3): number
	local c: ClimateProfile = planet.Climate
	local seed: number = planet.Seed or 42.7
	local px, py, pz = unitDir.X, unitDir.Y, unitDir.Z
	local floe = math.noise(px * 22 + seed, py * 22, pz * 22 - seed) * 4
		+ math.noise(px * 90 - seed, py * 90, pz * 90) * 2
	return c.TempK + c.LatDelta * (1 / 3 - py * py) + floe
end

function PlanetClimate.AdjustRadius(planet: any, unitDir: Vector3, r: number): number
	local c: ClimateProfile = planet.Climate
	local seed: number = planet.Seed or 42.7
	local px, py, pz = unitDir.X, unitDir.Y, unitDir.Z
	local datum: number = planet.TerrainDatum or planet.OceanRadius or planet.Radius
	if c.FrozenSea then
		if r < datum + 0.5 then
			-- a frozen sea: flat ice with pressure ridges along the old currents
			local R: number = planet.Radius or 820
			local s = R / 260
			local ridge = 1 - math.abs(math.noise(px * s + seed, py * s, pz * s - seed))
			return datum + 0.5 + ridge ^ 6 * 2.2
		end
		return r
	end
	if planet.HasOcean then
		local oceanR: number = planet.OceanRadius or datum
		if r < oceanR + SEA_ICE_FREEBOARD then
			if PlanetClimate.SeaTemp(planet, unitDir) < 271 then
				-- pack ice: plates and floes standing a few studs above the water
				local R: number = planet.Radius or 820
				local s = R / 300
				local ridge = 1 - math.abs(math.noise(px * s - seed, py * s + 3.3, pz * s))
				return math.max(r, oceanR + SEA_ICE_FREEBOARD + ridge ^ 5 * 1.6)
			end
		end
		return r
	end
	local lavaR = lavaRadius(planet, c)
	if lavaR and r < lavaR then
		-- lava seas fill everything below their level; a little crust relief floats on them
		local R: number = planet.Radius or 820
		local s = R / 180
		local crust = math.max(math.noise(px * s + seed, py * s, pz * s + 7.1), 0)
		return lavaR + crust * 1.2
	end
	return r
end

-- Surface colour + biome id (returns visualRadius, colour, isOcean, rawRadius, biomeId)
function PlanetClimate.SampleSurface(
	planet: any,
	unitDir: Vector3,
	rawR: number,
	isOrbital: boolean?,
	finalize: (Color3) -> Color3
): (number, Color3, boolean, number, string)
	local c: ClimateProfile = planet.Climate
	local R: number = planet.Radius or 820
	local oceanR: number = planet.OceanRadius or R
	local datum: number = planet.TerrainDatum or oceanR
	local maxElev: number = math.max(planet.MaxElevation or 82, 1)
	local seed: number = planet.Seed or 42.7
	local T = c.TempK
	local px, py, pz = unitDir.X, unitDir.Y, unitDir.Z

	-- 1. Liquid sea
	if planet.HasOcean and rawR <= oceanR then
		local depth = clamp01((oceanR - rawR) / math.max(maxElev * 0.48, 24))
		local colShelf: Color3 = planet.OceanColor or rgb(14, 58, 108)
		local colAbyss: Color3 = planet.OceanDeepColor or rgb(8, 22, 52)
		local colReef = if T > 345 then rgb(96, 142, 140) elseif T > 300 then rgb(30, 140, 150) else rgb(28, 112, 136)
		local col = if depth < 0.24
			then colReef:Lerp(colShelf, smoothstep(0, 0.24, depth))
			else colShelf:Lerp(colAbyss, smoothstep(0.24, 1.0, depth))
		local shallowK = 1 - smoothstep(0, 9, oceanR - rawR)
		if shallowK > 0 then
			col = col:Lerp(rgb(122, 168, 150), shallowK * 0.6)
		end
		return oceanR, finalize(col), true, rawR, "Ocean"
	end

	local elev = rawR - datum
	local elev01 = elev / maxElev
	local warp = math.noise(px * 9.0 + seed + 51.3, py * 9.0, pz * 9.0) * 0.6
		+ math.noise(px * 33.0 + seed + 7.7, py * 33.0, pz * 33.0) * 0.4
	local tLoc = PlanetClimate.LocalTemp(c, py, elev01) + warp * 5
	local n1 = math.noise(px * 3.2 + seed, py * 3.2, pz * 3.2) * 0.5 + 0.5
	local n2 = math.noise(px * 11 + seed + 9.1, py * 11, pz * 11) * 0.5 + 0.5

	local col: Color3
	local biome = "Rock"
	local arch = c.Archetype

	if arch == "Cryogenic" then
		local wx = math.noise(px * 2.4 + seed, py * 2.4, pz * 2.4) * 0.24
		local wy = math.noise(px * 2.4, py * 2.4 + seed + 9.3, pz * 2.4) * 0.24
		local wz = math.noise(px * 2.4, py * 2.4, pz * 2.4 + seed + 18.7) * 0.24
		local l1 = math.abs(math.noise((px + wx) * 4.2 + seed + 12.4, (py + wy) * 4.2, (pz + wz) * 4.2))
		local crack = 1 - smoothstep(0.0, 0.095, l1)
		if T < 75 then
			-- Pluto: tholin-dark equatorial belt, bright N2/CH4 frost in basins and at the poles
			local ice = rgb(206, 196, 186)
			local tholin = rgb(112, 64, 46)
			local frost = rgb(240, 236, 230)
			local tholinMask = smoothstep(0.42, 0.72, n1) * (1 - smoothstep(0.25, 0.62, math.abs(py)))
			col = ice:Lerp(rgb(170, 140, 118), n2 * 0.35)
			col = col:Lerp(tholin, tholinMask)
			biome = if tholinMask > 0.5 then "Tholin" else "Ice"
			local frostMask = math.max(1 - smoothstep(-0.18, 0.02, elev01), smoothstep(0.62, 0.8, math.abs(py)))
			if frostMask > 0 then
				col = col:Lerp(frost, frostMask)
				if frostMask > 0.5 then
					biome = "Frost"
				end
			end
			-- Pluto's cracks are faint next to Europa's lineae
			local crackThin = 1 - smoothstep(0.0, 0.05, l1)
			col = col:Lerp(rgb(150, 106, 86), crackThin * 0.35)
		else
			-- Europa: white-beige ice, reddish lineae, mottled chaos patches
			local ice = rgb(222, 222, 220)
			local beige = rgb(184, 160, 132)
			local lineae = rgb(134, 78, 56)
			col = ice:Lerp(beige, smoothstep(0.55, 0.85, n1) * 0.8)
			col = col:Lerp(rgb(168, 196, 220), smoothstep(0.35, 0.95, elev01 + 0.4) * 0.15)
			col = col:Lerp(lineae, crack * 0.8)
			biome = if crack > 0.45 then "IceChasm" else "Ice"
		end
	elseif arch == "Terrestrial" then
		local moisture = clamp01(
			math.noise(px * 2.8 + seed + 123.4, py * 2.8, pz * 2.8) * 0.56
				+ math.noise(px * 6.5 + seed + 88.1, py * 6.5, pz * 6.5) * 0.18
				+ 0.5
		)
		local colBeach = rgb(196, 182, 148)
		local colDesert = rgb(184, 148, 104):Lerp(rgb(156, 96, 62), 1 - moisture)
		local colMeadow = rgb(68, 102, 58)
		local colForest = rgb(32, 62, 38)
		local colTaiga = rgb(30, 52, 40)
		local plant: Color3? = (c :: any).PlantColor
		if plant then
			-- pigments tuned to this star's light (dark purple under red dwarfs, ochre under K stars)
			colMeadow = plant:Lerp(rgb(120, 110, 70), 0.2)
			colForest = plant:Lerp(rgb(0, 0, 0), 0.35)
			colTaiga = plant:Lerp(rgb(20, 24, 26), 0.5)
		end
		local colTundra = rgb(118, 112, 88)
		local colHighland = rgb(98, 96, 72)
		local colRock = rgb(92, 90, 88)
		local colSnow = rgb(236, 242, 250)
		local colGlacier = rgb(156, 196, 224)
		local colSeaIce = rgb(214, 228, 238)
		local colSalt = rgb(228, 222, 206)

		local beachH = 3.2 + 3.5 * (math.noise(px * 60.0 + seed, py * 60.0 + 4.1, pz * 60.0) + 0.5)
		local isSeaIce = false
		if c.FrozenSea then
			isSeaIce = rawR <= datum + 3.0
		elseif planet.HasOcean then
			isSeaIce = rawR <= oceanR + SEA_ICE_FREEBOARD + 1.65 and PlanetClimate.SeaTemp(planet, unitDir) < 271
		end

		if isSeaIce then
			-- pack ice: bright plates, blue-grey leads of refrozen water between them
			local leads = 1 - smoothstep(0.0, 0.05, math.abs(math.noise(px * 40 + seed, py * 40, pz * 40)))
			col = colSeaIce:Lerp(rgb(120, 150, 172), leads * 0.55)
			col = col:Lerp(rgb(246, 250, 255), n2 * 0.25)
			if c.FrozenSea then
				-- snowball sea glaciers: snow-covered toward the poles, bare blue ice in the tropics where
				-- sublimation beats snowfall, wind streaks running east-west
				local bare = (1 - smoothstep(0.16, 0.5, math.abs(py) + (n1 - 0.5) * 0.35))
					* smoothstep(0.35, 0.65, n2 * 0.6 + n1 * 0.4)
				col = col:Lerp(rgb(128, 168, 202), bare * 0.75)
				local streak = math.noise(px * 4 + seed, py * 60, pz * 4) * 0.5 + 0.5
				col = col:Lerp(rgb(250, 252, 255), smoothstep(0.6, 0.9, streak) * 0.3 * (1 - bare))
			end
			biome = "SeaIce"
		else
			-- vegetation belt and deserts by local temperature + moisture
			-- no life, no plants: bare soil and rock where the forests would be
			local veg = smoothstep(266, 278, tLoc) * (1 - smoothstep(312, 338, tLoc)) * (if c.Vegetation == false then 0 else 1)
			local arid = math.max(
				smoothstep(0.46, 0.20, moisture) * smoothstep(0.56, 0.14, math.abs(py)),
				smoothstep(300, 326, tLoc)
			)
			local green = colMeadow:Lerp(colForest, smoothstep(0.38, 0.78, moisture))
			green = green:Lerp(colTaiga, (1 - smoothstep(276, 290, tLoc)) * smoothstep(0.3, 0.6, moisture))
			local dry = colDesert:Lerp(rgb(162, 92, 58), smoothstep(320, 380, tLoc) * 0.6)
			local low = colTundra:Lerp(green:Lerp(dry, arid), veg)
			if tLoc > 330 then
				low = dry:Lerp(rgb(140, 110, 84), smoothstep(340, 390, tLoc) * 0.5)
			end
			col = low

			local beachT = if planet.HasOcean then 1.0 - smoothstep(beachH * 0.45, beachH, rawR - oceanR) else 0
			local rockT = smoothstep(0.50, 0.74, elev01 + warp * 0.075)
			col = col:Lerp(colBeach, beachT)
			col = col:Lerp(colHighland:Lerp(green, 0.35 * moisture * veg), smoothstep(0.3, 0.56, elev01 + warp * 0.075) * 0.7)
			col = col:Lerp(colRock:Lerp(rgb(58, 60, 64), 0.32), rockT)

			-- exposed old sea floor (the sea has dropped): pale silt, white evaporite rings along the
			-- retreating shore and salt pans in the hollows
			local salt = 0
			if c.SeaDropFrac > 0 and rawR < datum + 2 then
				local seabed = smoothstep(datum + 2, datum - 4, rawR)
				col = col:Lerp(rgb(176, 164, 140), seabed * 0.75)
				local ring = if planet.HasOcean then 1 - smoothstep(0, 10, rawR - oceanR) else 0
				salt = seabed * math.max(smoothstep(0.58, 0.8, n2), ring)
				col = col:Lerp(colSalt, salt)
			end

			-- snow and ice where it is below freezing (latitude + altitude)
			local snowT = smoothstep(273, 263, tLoc)
			if snowT > 0 then
				local ice = colSnow:Lerp(rgb(208, 222, 238), smoothstep(0.3, 0.8, n1) * 0.5 * smoothstep(262, 230, tLoc))
				ice = ice:Lerp(colGlacier, smoothstep(0.55, 0.9, n2) * 0.45 * smoothstep(250, 200, tLoc))
				-- wind-scoured ridges and nunataks poke through the ice sheet
				col = col:Lerp(ice, snowT * (1 - rockT * smoothstep(0.45, 0.8, n2) * 0.7))
			end

			biome = "Meadow"
			if snowT > 0.52 then
				biome = "Snow"
			elseif salt > 0.5 then
				biome = "SaltFlat"
			elseif rockT > 0.52 then
				biome = "Rock"
			elseif beachT > 0.52 then
				biome = "Beach"
			elseif veg < 0.35 then
				biome = if tLoc < 280 then "Tundra" else "Desert"
			elseif arid > 0.48 then
				biome = "Desert"
			elseif elev01 > 0.42 then
				biome = "Highland"
			elseif moisture > 0.55 then
				biome = "Forest"
			end
		end
	elseif arch == "Desert" then
		-- Scorched dry world: baked rock, sulfur, salt basins, then glowing rock and canyon lava
		local baked = rgb(150, 114, 82):Lerp(rgb(96, 82, 72), smoothstep(420, 700, T))
		local dark = rgb(70, 62, 58):Lerp(rgb(44, 38, 38), smoothstep(700, 1100, T))
		local sulfur = rgb(190, 164, 92)
		col = baked:Lerp(dark, smoothstep(0.35, 0.75, n1))
		col = col:Lerp(rgb(124, 72, 52), smoothstep(0.62, 0.92, n2) * 0.35 * (1 - smoothstep(600, 900, T)))
		biome = if elev01 > 0.55 then "Mesa" else "Scorched"
		if T < 760 and elev01 < -0.2 then
			local salt = smoothstep(-0.2, -0.38, elev01) * (1 - smoothstep(560, 760, T))
			col = col:Lerp(rgb(214, 204, 182), salt)
			if salt > 0.5 then
				biome = "SaltFlat"
			end
		end
		if T > 520 and T < 1000 then
			local sm = smoothstep(0.66, 0.86, n2) * (1 - smoothstep(-0.1, 0.3, elev01))
			col = col:Lerp(sulfur, sm * 0.55)
		end
		-- incandescence: lows are hottest
		if c.Glow > 0 then
			local tg = tLoc + (1 - clamp01(elev01 + 0.5)) * 120
			local bb = PlanetClimate.BlackBody(tg)
			local g = smoothstep(720, 1250, tg) * 0.7
			col = Color3.new(
				clamp01(col.R * (1 - g * 0.5) + bb.R * g),
				clamp01(col.G * (1 - g * 0.5) + bb.G * g),
				clamp01(col.B * (1 - g * 0.5) + bb.B * g)
			)
			if g > 0.45 then
				biome = "HotRock"
			end
		end
		local lavaR = lavaRadius(planet, c)
		if lavaR and rawR <= lavaR + 1.3 then
			col = PlanetClimate.BlackBody(math.max(T, 1150) + 150)
			biome = "Lava"
		end
	else
		-- Lava world (Volcanic geometry): black crust plates, glowing rifts, lava seas
		local wx = math.noise(px * 2.2 + seed, py * 2.2, pz * 2.2) * 0.30
		local wy = math.noise(px * 2.2, py * 2.2 + seed + 11.4, pz * 2.2) * 0.30
		local wz = math.noise(px * 2.2, py * 2.2, pz * 2.2 + seed + 22.8) * 0.30
		local riftField = math.abs(math.noise((px + wx) * 3.4 + seed + 7.2, (py + wy) * 3.4, (pz + wz) * 3.4))
		local rift = 1 - smoothstep(0.03, 0.13, riftField)
		local crustCol = rgb(30, 28, 30):Lerp(rgb(68, 60, 58), smoothstep(0.2, 0.9, elev01))
		local crustGlow = smoothstep(1100, 2000, tLoc) * 0.55
		local bbCrust = PlanetClimate.BlackBody(tLoc)
		col = crustCol:Lerp(bbCrust, crustGlow * (0.4 + 0.6 * n2))
		biome = "Basalt"
		local lavaR = lavaRadius(planet, c)
		local lavaHot = PlanetClimate.BlackBody(math.max(T, 1300) + 200)
		if rift > 0.25 then
			col = col:Lerp(lavaHot, rift)
			if rift > 0.5 then
				biome = "Lava"
			end
		end
		if lavaR and rawR <= lavaR + 1.3 then
			-- molten sea: the skin cools to ~1200-1500 K and glows orange, hotter upwellings glow yellow;
			-- dark crust floes break up along bright seams and get rarer as it gets hotter
			local up = smoothstep(0.35, 0.85, n1 * 0.55 + n2 * 0.45)
			local skinK = lerp(1100, math.max(T, 1300), 0.15 + 0.7 * up ^ 1.5)
			local lava = PlanetClimate.BlackBody(skinK)
			local s1 = math.abs(math.noise((px + wx) * 7.5 + seed + 3.1, (py + wy) * 7.5, (pz + wz) * 7.5))
			local s2 = math.abs(math.noise((px - wz) * 17 + seed + 9.7, (py + wx) * 17, (pz - wy) * 17))
			local seam = 1 - smoothstep(0.02, 0.08, math.min(s1, s2 * 1.4))
			local cover = 0.12 + 0.55 * (1 - smoothstep(1300, 2600, T))
			local n3 = math.noise(px * 5.2 + seed + 31.7, py * 5.2, pz * 5.2) * 0.5 + 0.5
			local floe = smoothstep(1 - cover - 0.06, 1 - cover + 0.06, n3 * 0.75 + n2 * 0.25) * (1 - seam)
			col = lava:Lerp(rgb(36, 26, 24):Lerp(PlanetClimate.BlackBody(1000), 0.18), floe)
			biome = if floe > 0.55 then "Basalt" else "Lava"
		end
	end

	-- From orbit a sulfuric-acid cloud deck hides the ground completely (Venus): pale yellow-white
	-- cloud tops with faint dark streaks swept along the super-rotating winds
	local phys = planet.Physics
	if isOrbital and phys and phys.CloudKind == "H2SO4" and phys.Clouds > 0.9 then
		local sw = math.noise(px * 1.6 + seed, py * 1.6, pz * 1.6) * 0.35
		local band = math.noise(px * 2.2 + seed + 4.4, (py + sw) * 9, pz * 2.2) * 0.5 + 0.5
		local chev = math.noise(px * 3 + seed, math.abs(py) * 14 + px * 2, pz * 3) * 0.5 + 0.5
		local deck = rgb(236, 222, 182):Lerp(rgb(206, 182, 136), smoothstep(0.45, 0.85, band) * 0.6)
		deck = deck:Lerp(rgb(184, 160, 118), smoothstep(0.62, 0.9, chev) * 0.35)
		-- smooth cloud-top sphere above the highest peaks
		local deckR = datum + maxElev * 1.15
		return deckR, finalize(deck), false, rawR, "CloudDeck"
	end

	-- fine brightness detail so the land holds up in sharp orbit textures
	if biome ~= "Lava" and biome ~= "HotRock" then
		local d = (math.noise(px * 24 + seed + 301.7, py * 24, pz * 24) * 0.55
			+ math.noise(px * 51 + seed + 13.1, py * 51, pz * 51) * 0.3
			+ math.noise(px * 109 + seed + 7.7, py * 109, pz * 109) * 0.15) * 0.08
		col = Color3.new(clamp01(col.R * (1 + d)), clamp01(col.G * (1 + d)), clamp01(col.B * (1 + d)))
	end

	if not isOrbital then
		local microVar = math.noise(px * 26 + seed, py * 26, pz * 26) * 0.055
		col = Color3.new(clamp01(col.R + microVar * 0.6), clamp01(col.G + microVar * 0.7), clamp01(col.B + microVar * 0.5))
	end
	if biome == "Lava" or biome == "HotRock" then
		return rawR, col, false, rawR, biome
	end
	return rawR, finalize(col), false, rawR, biome
end

-- Ground weather at a spot (for ClimateEffectsController). y = local latitude (unitDir.Y)
function PlanetClimate.Weather(c: ClimateProfile, y: number, elev01: number, atmo: any?): { [string]: number }
	local tLoc = PlanetClimate.LocalTemp(c, y, elev01)
	local hasAir = atmo ~= nil and atmo.HasAtmosphere == true
	local p = if hasAir then (atmo :: any).SurfacePressureAtm or 0 else 0
	local cloud = if hasAir then (atmo :: any).CloudCoverage or 0 else 0
	local airK = smoothstep(0.02, 0.4, p)
	return {
		LocalK = tLoc,
		Snow = smoothstep(274, 262, tLoc) * smoothstep(175, 225, c.TempK) * airK * (0.35 + cloud),
		DiamondDust = smoothstep(250, 170, tLoc) * airK,
		Spindrift = smoothstep(268, 245, tLoc) * airK,
		Steam = smoothstep(335, 372, c.TempK) * (1 - smoothstep(380, 395, c.TempK)),
		HeatHaze = smoothstep(305, 360, tLoc),
		Embers = smoothstep(780, 1300, tLoc),
		Ash = smoothstep(950, 1500, c.TempK) * (1 - smoothstep(2200, 2800, c.TempK) * 0.6),
		Cold = smoothstep(280, 200, tLoc),
		Hot = smoothstep(310, 900, tLoc),
	}
end

return PlanetClimate

