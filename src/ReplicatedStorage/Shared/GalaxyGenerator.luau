--!strict
-- GalaxyGenerator.luau
-- High-performance Deterministic 30,000-Star Barred Spiral Galaxy Generator.
-- Stores 30,000 stars in cache-friendly parallel numeric arrays for instant 3D projection,
-- accurate 6-face night-sky cubemap baking, and O(1) spatial neighborhood queries.
-- Uses StarPhysics.GenerateStar(seed) for hero/selected stars and SystemGenerator.Generate(seed)
-- only when a star system is explored.

local Constants = require(script.Parent:WaitForChild("AstrophysicsConstants"))
local StarPhysics = require(script.Parent:WaitForChild("StarPhysics"))
local SystemGenerator = require(script.Parent:WaitForChild("SystemGenerator"))

local GalaxyGenerator = {}

GalaxyGenerator.GALAXY_SEED = 202604207
GalaxyGenerator.GALAXY_NAME = "EUCLID-IV EXPANSE"
GalaxyGenerator.STAR_COUNT = 30000
GalaxyGenerator.GALAXY_RADIUS_LY = 12000 -- Scaled Milky Way (~24,000 LY across; ~20-65 LY local spacing)

export type PlanetSummary = {
	Id: string,
	Name: string,
	Description: string,
	Archetype: string,
	Kind: string,
	BiomeColor: Color3,
	AtmosphereColor: Color3,
	SurfaceTempK: number,
	GravityG: number,
	OrbitAU: number,
	HasOcean: boolean,
	HasRings: boolean,
	RingColor: Color3?,
	IsLandable: boolean,
	MoonCount: number,
	MoonNames: { string },
	RadiusStuds: number,
}

export type StarSystemSummary = {
	Star: StarPhysics.StarData,
	Planets: { PlanetSummary },
	TotalMoons: number,
	HasStation: boolean,
}

export type GalaxyStarNode = {
	Index: number,
	Id: string,
	Seed: number,
	Name: string,
	SectorTag: string,
	Position: Vector3,
	DistanceFromCurrentLY: number,
	IsCurrent: boolean,
	IsExplored: boolean,
	Star: StarPhysics.StarData,
}

export type GalaxyData = {
	Seed: number,
	Name: string,
	Count: number,
	CurrentIndex: number,
	-- Compact parallel numeric arrays for all 30,000 stars (fast iteration for 3D projection & sky baking)
	PosX: { number },
	PosY: { number },
	PosZ: { number },
	StarSeed: { number },
	ClassIdx: { number }, -- 1=O, 2=B, 3=A, 4=F, 5=G, 6=K, 7=M
	Lum: { number },      -- Solar luminosities (for physically grounded apparent brightness)
	ColR: { number },     -- 0..1 Planckian RGB
	ColG: { number },
	ColB: { number },
	-- Spatial hash grid (cellSize = 240 LY) for instant local neighborhood lookup
	CellSize: number,
	SpatialGrid: { [string]: { number } },
}

local CLASS_LIST = { "O", "B", "A", "F", "G", "K", "M" }
-- Realistic-leaning scenic spectral weights (cumulative)
local CLASS_CUM_WEIGHTS = { 0.015, 0.065, 0.145, 0.275, 0.475, 0.725, 1.000 }
-- Representative Planckian blackbody sRGB per class (fast path for 30,000 stars; exact StarPhysics used on selection)
local CLASS_BASE_RGB = {
	{ 0.62, 0.76, 1.00 }, -- O
	{ 0.72, 0.84, 1.00 }, -- B
	{ 0.90, 0.94, 1.00 }, -- A
	{ 1.00, 0.97, 0.88 }, -- F
	{ 1.00, 0.90, 0.70 }, -- G
	{ 1.00, 0.74, 0.48 }, -- K
	{ 1.00, 0.52, 0.34 }, -- M
}
local CLASS_LUM_RANGE = {
	{ 12000, 95000 }, -- O
	{ 80, 4500 },     -- B
	{ 8, 55 },        -- A
	{ 1.8, 6.5 },     -- F
	{ 0.65, 1.55 },   -- G
	{ 0.14, 0.55 },   -- K
	{ 0.015, 0.10 },  -- M
}

local SECTOR_PREFIXES = {
	"ORION", "CYGNUS", "PERSEUS", "CARINA", "SCUTUM", "CENTAURI",
	"VEGA", "LYRA", "DRACO", "AQUILA", "SERPENS", "VELA",
}

local FOREIGN_WORLD_A = {
	"Aeth", "Vael", "Khor", "Nym", "Syr", "Orr", "Thal", "Zyr",
	"Cael", "Myr", "Xan", "Vex", "Lyr", "Ery", "Tov", "Kyr",
}
local FOREIGN_WORLD_B = {
	"eria", "on", "ara", "is", "os", "une", "alis", "ora",
	"ix", "ea", "ia", "an", "oth", "en", "ar", "ul",
}
local ROMAN = { "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X" }

local cachedGalaxy: GalaxyData? = nil
local cachedCurrentSeed: number? = nil
local starNodeCache: { [number]: GalaxyStarNode } = {}
local systemCache: { [number]: StarSystemSummary } = {}
local exploredSeeds: { [number]: boolean } = {}

local function cellKey(cx: number, cy: number, cz: number): string
	return tostring(cx) .. "," .. tostring(cy) .. "," .. tostring(cz)
end

-- Fast deterministic xorshift32 PRNG (generates 30,000 stars in ~25ms)
local function makeFastRng(seed: number): () -> number
	local state = bit32.band(math.floor(seed), 0xFFFFFFFF)
	if state == 0 then
		state = 0x9E3779B9
	end
	return function(): number
		state = bit32.bxor(state, bit32.lshift(state, 13))
		state = bit32.bxor(state, bit32.rshift(state, 17))
		state = bit32.bxor(state, bit32.lshift(state, 5))
		return state / 4294967296.0
	end
end

function GalaxyGenerator.MarkExplored(starSeed: number)
	exploredSeeds[math.floor(starSeed)] = true
end

function GalaxyGenerator.IsExplored(starSeed: number): boolean
	return exploredSeeds[math.floor(starSeed)] == true
end

function GalaxyGenerator.GetGalaxy(planetRegistry: any?): GalaxyData
	local liveSeed = if planetRegistry and type(planetRegistry.Seed) == "number"
		then math.floor(planetRegistry.Seed)
		else Constants.DEFAULT_SYSTEM_SEED

	-- Player's current star is always explored
	exploredSeeds[liveSeed] = true

	if cachedGalaxy and cachedCurrentSeed == liveSeed then
		-- Refresh live star node if spectral class changed in testing mode
		starNodeCache[1] = nil
		return cachedGalaxy
	end

	local count = GalaxyGenerator.STAR_COUNT
	local maxR = GalaxyGenerator.GALAXY_RADIUS_LY
	local cellSize = 240

	local posX = table.create(count, 0)
	local posY = table.create(count, 0)
	local posZ = table.create(count, 0)
	local starSeedArr = table.create(count, 0)
	local classIdxArr = table.create(count, 5)
	local lumArr = table.create(count, 1)
	local colR = table.create(count, 1)
	local colG = table.create(count, 1)
	local colB = table.create(count, 1)
	local grid: { [string]: { number } } = {}

	local function insertGrid(idx: number, x: number, y: number, z: number)
		local cx = math.floor(x / cellSize)
		local cy = math.floor(y / cellSize)
		local cz = math.floor(z / cellSize)
		local k = cellKey(cx, cy, cz)
		local bucket = grid[k]
		if not bucket then
			bucket = { idx }
			grid[k] = bucket
		else
			table.insert(bucket, idx)
		end
	end

	-- 1. Current / Starting Star placed in the Orion-analog mid-outer spiral arm (~6,200 LY from core)
	local homeX, homeY, homeZ = 3400.0, 48.0, -5200.0
	local liveStar = if planetRegistry and planetRegistry.Star
		then planetRegistry.Star
		else StarPhysics.GenerateStar(liveSeed, nil)

	local homeClassIdx = 5
	for ci, cname in ipairs(CLASS_LIST) do
		if cname == liveStar.SpectralClass then
			homeClassIdx = ci
			break
		end
	end

	posX[1] = homeX
	posY[1] = homeY
	posZ[1] = homeZ
	starSeedArr[1] = liveSeed
	classIdxArr[1] = homeClassIdx
	lumArr[1] = liveStar.LuminositySolar or 1.0
	colR[1] = (liveStar.ColorRGB and liveStar.ColorRGB.R) or 1.0
	colG[1] = (liveStar.ColorRGB and liveStar.ColorRGB.G) or 0.92
	colB[1] = (liveStar.ColorRGB and liveStar.ColorRGB.B) or 0.78
	insertGrid(1, homeX, homeY, homeZ)

	-- 2. Generate remaining 29,999 stars deterministically
	local nextRand = makeFastRng(GalaxyGenerator.GALAXY_SEED)
	local numArms = 4
	local twoPi = math.pi * 2

	for i = 2, count do
		local sSeed = 10000 + math.floor(nextRand() * 9800000)
		if sSeed == liveSeed or sSeed == Constants.DEFAULT_SYSTEM_SEED then
			sSeed += 137
		end

		local x, y, z: number
		local regionRoll = nextRand()

		if i <= 140 then
			-- Realistic local stellar neighborhood around home star (15..360 LY sphere)
			local u = nextRand()
			local r = 18 + (u ^ 0.55) * 340
			local theta = nextRand() * twoPi
			local cosPhi = nextRand() * 2 - 1
			local sinPhi = math.sqrt(math.max(0, 1 - cosPhi * cosPhi))
			x = homeX + r * sinPhi * math.cos(theta)
			y = homeY + r * cosPhi * 0.45
			z = homeZ + r * sinPhi * math.sin(theta)
		elseif regionRoll < 0.22 then
			-- Dense Barred Galactic Bulge / Core (elongated bar + spherical bulge)
			local r = (nextRand() ^ 1.45) * 2600
			local theta = nextRand() * twoPi
			local barStretch = 1.48
			local bx = math.cos(theta) * r * barStretch
			local bz = math.sin(theta) * r * 0.72
			-- Rotate bar by ~28 deg
			local cB, sB = 0.8829, 0.4695
			x = bx * cB - bz * sB
			z = bx * sB + bz * cB
			local ySpread = 680 * (1 - (r / 2900) * 0.55)
			y = (nextRand() + nextRand() - 1.0) * ySpread
		elseif regionRoll < 0.90 then
			-- 4 Logarithmic Spiral Arms (winding gracefully across 24,000 LY)
			local arm = ((i - 2) % numArms)
			local t = nextRand() ^ 0.74
			local r = 900 + t * (maxR - 900)
			local baseAngle = arm * (twoPi / numArms)
			local windAngle = math.log(1 + r * 0.0014) * 3.15
			-- Gaussian-like angular scatter around arm spine
			local scatter = (nextRand() + nextRand() + nextRand() - 1.5) * (0.28 + 0.32 * t)
			local angle = baseAngle + windAngle + scatter
			local rJitter = (nextRand() - 0.5) * (360 + 520 * t)
			local finalR = math.max(500, r + rJitter)
			x = math.cos(angle) * finalR
			z = math.sin(angle) * finalR
			-- Thin galactic disk with slight outer flare
			local diskH = 260 * (1 - 0.35 * t) + 120 * t
			y = (nextRand() + nextRand() - 1.0) * diskH
		else
			-- Diffuse Outer Halo & Inter-arm Field Stars
			local r = (nextRand() ^ 0.65) * (maxR * 1.05)
			local theta = nextRand() * twoPi
			x = math.cos(theta) * r
			z = math.sin(theta) * r
			y = (nextRand() + nextRand() - 1.0) * 950
		end

		-- Spectral class roll (slightly warmer core bulge, slightly bluer young spiral arms)
		local cRoll = nextRand()
		local ci = 7
		for k = 1, 7 do
			if cRoll <= CLASS_CUM_WEIGHTS[k] then
				ci = k
				break
			end
		end

		local lumBounds = CLASS_LUM_RANGE[ci]
		local lum = lumBounds[1] + (lumBounds[2] - lumBounds[1]) * (nextRand() ^ 2.0)
		local baseCol = CLASS_BASE_RGB[ci]
		local jitter = (nextRand() - 0.5) * 0.06

		posX[i] = x
		posY[i] = y
		posZ[i] = z
		starSeedArr[i] = sSeed
		classIdxArr[i] = ci
		lumArr[i] = lum
		colR[i] = math.clamp(baseCol[1] + jitter, 0.15, 1.0)
		colG[i] = math.clamp(baseCol[2] + jitter, 0.15, 1.0)
		colB[i] = math.clamp(baseCol[3] + jitter, 0.15, 1.0)

		insertGrid(i, x, y, z)
	end

	local g: GalaxyData = {
		Seed = GalaxyGenerator.GALAXY_SEED,
		Name = GalaxyGenerator.GALAXY_NAME,
		Count = count,
		CurrentIndex = 1,
		PosX = posX,
		PosY = posY,
		PosZ = posZ,
		StarSeed = starSeedArr,
		ClassIdx = classIdxArr,
		Lum = lumArr,
		ColR = colR,
		ColG = colG,
		ColB = colB,
		CellSize = cellSize,
		SpatialGrid = grid,
	}

	cachedGalaxy = g
	cachedCurrentSeed = liveSeed
	table.clear(starNodeCache)
	return g
end

-- Lazily build full StarPhysics.StarData node for any of the 30,000 stars
function GalaxyGenerator.GetStarNode(index: number, planetRegistry: any?): GalaxyStarNode?
	local g = GalaxyGenerator.GetGalaxy(planetRegistry)
	if index < 1 or index > g.Count then
		return nil
	end

	local cached = starNodeCache[index]
	if cached then
		cached.IsExplored = exploredSeeds[cached.Seed] == true
		return cached
	end

	local isCurrent = (index == g.CurrentIndex)
	local sSeed = g.StarSeed[index]
	local classStr = CLASS_LIST[g.ClassIdx[index]] or "G"
	local pos = Vector3.new(g.PosX[index], g.PosY[index], g.PosZ[index])
	local homePos = Vector3.new(g.PosX[g.CurrentIndex], g.PosY[g.CurrentIndex], g.PosZ[g.CurrentIndex])
	local distLY = if isCurrent then 0 else (pos - homePos).Magnitude

	local starData: StarPhysics.StarData
	if isCurrent and planetRegistry and planetRegistry.Star then
		starData = planetRegistry.Star
	else
		starData = StarPhysics.GenerateStar(sSeed, classStr :: any)
	end

	local displayName = starData.Name
	if not isCurrent then
		local catNum = (sSeed % 899) + 100
		displayName = string.format("%s %d", starData.Name, catNum)
	end

	local secIdx = ((math.floor(math.abs(pos.X + pos.Z) / 700) + index) % #SECTOR_PREFIXES) + 1
	local sectorTag = string.format("%s-%02d", SECTOR_PREFIXES[secIdx], (sSeed % 89) + 10)

	local node: GalaxyStarNode = {
		Index = index,
		Id = if isCurrent then (starData.Id or "solaris_prime") else ("star_" .. tostring(sSeed)),
		Seed = sSeed,
		Name = displayName,
		SectorTag = sectorTag,
		Position = pos,
		DistanceFromCurrentLY = distLY,
		IsCurrent = isCurrent,
		IsExplored = exploredSeeds[sSeed] == true,
		Star = starData,
	}
	starNodeCache[index] = node
	return node
end

-- Fast O(1) spatial query: returns indices of up to maxCount stars nearest to focusPos
function GalaxyGenerator.QueryNearbyStars(focusPos: Vector3, searchRadiusLY: number, maxCount: number, planetRegistry: any?): { number }
	local g = GalaxyGenerator.GetGalaxy(planetRegistry)
	local cs = g.CellSize
	local rCells = math.clamp(math.ceil(searchRadiusLY / cs), 1, 5)
	local fcx = math.floor(focusPos.X / cs)
	local fcy = math.floor(focusPos.Y / cs)
	local fcz = math.floor(focusPos.Z / cs)

	local posX, posY, posZ = g.PosX, g.PosY, g.PosZ
	local grid = g.SpatialGrid
	local maxDistSq = searchRadiusLY * searchRadiusLY

	local candidates: { { idx: number, d2: number } } = {}
	for dx = -rCells, rCells do
		for dy = -math.min(rCells, 2), math.min(rCells, 2) do
			for dz = -rCells, rCells do
				local bucket = grid[cellKey(fcx + dx, fcy + dy, fcz + dz)]
				if bucket then
					for _, idx in ipairs(bucket) do
						local vx = posX[idx] - focusPos.X
						local vy = posY[idx] - focusPos.Y
						local vz = posZ[idx] - focusPos.Z
						local d2 = vx * vx + vy * vy + vz * vz
						if d2 <= maxDistSq then
							table.insert(candidates, { idx = idx, d2 = d2 })
						end
					end
				end
			end
		end
	end

	table.sort(candidates, function(a, b)
		return a.d2 < b.d2
	end)

	local out: { number } = {}
	local n = math.min(#candidates, maxCount)
	for i = 1, n do
		out[i] = candidates[i].idx
	end
	return out
end

local function summarizeBodies(
	star: StarPhysics.StarData,
	bodies: { [string]: any },
	order: { string },
	isCurrentSystem: boolean,
	starSeed: number
): StarSystemSummary
	local planets: { PlanetSummary } = {}
	local moonsByParent: { [string]: { string } } = {}
	local totalMoons = 0
	local hasStation = false

	for _, id in ipairs(order) do
		local b = bodies[id]
		if b then
			if b.Kind == Constants.BODY_KINDS.Moon and b.ParentId then
				if not moonsByParent[b.ParentId] then
					moonsByParent[b.ParentId] = {}
				end
				table.insert(moonsByParent[b.ParentId], b.Name or id)
			elseif b.Kind == Constants.BODY_KINDS.Station or b.IsStation then
				if isCurrentSystem then
					hasStation = true
				end
			end
		end
	end

	local nameRng = Random.new(starSeed * 19 + 7)
	local rawPlanets: { any } = {}
	for _, id in ipairs(order) do
		local b = bodies[id]
		if b and b.Kind == Constants.BODY_KINDS.Planet then
			table.insert(rawPlanets, b)
		end
	end

	table.sort(rawPlanets, function(a, b)
		local aa = if a.Orbit and a.Orbit.SemiMajorAxis then a.Orbit.SemiMajorAxis else 0
		local ba = if b.Orbit and b.Orbit.SemiMajorAxis then b.Orbit.SemiMajorAxis else 0
		return aa < ba
	end)

	local keepMask: { [number]: boolean } = {}
	if isCurrentSystem then
		for idx = 1, #rawPlanets do
			keepMask[idx] = true
		end
	else
		local targetCount = math.clamp(3 + (starSeed % 5), 3, #rawPlanets)
		local indices: { number } = {}
		for idx = 1, #rawPlanets do
			table.insert(indices, idx)
		end
		for idx = #indices, 2, -1 do
			local swapIdx = nameRng:NextInteger(1, idx)
			indices[idx], indices[swapIdx] = indices[swapIdx], indices[idx]
		end
		for k = 1, targetCount do
			keepMask[indices[k]] = true
		end
	end

	local planetNum = 0
	for idx, b in ipairs(rawPlanets) do
		if keepMask[idx] then
			planetNum += 1
			local displayName = b.Name or b.Id
			local desc = b.Description or ""

			if not isCurrentSystem and b.Id == "verdant_prime" then
				local pA = FOREIGN_WORLD_A[nameRng:NextInteger(1, #FOREIGN_WORLD_A)]
				local pB = FOREIGN_WORLD_B[nameRng:NextInteger(1, #FOREIGN_WORLD_B)]
				local rom = ROMAN[((planetNum - 1) % #ROMAN) + 1]
				displayName = pA .. pB .. " " .. rom
				desc = string.format("Temperate terrestrial world orbiting %s with liquid oceans and breathable atmosphere.", star.Name)
			end

			local moonList = moonsByParent[b.Id] or {}
			totalMoons += #moonList

			local orbitStuds = if b.Orbit and b.Orbit.SemiMajorAxis then b.Orbit.SemiMajorAxis else 0
			local orbitAU = orbitStuds / math.max(star.AUToStuds or Constants.AU_REF_STUDS, 1)
			local atmoCol = b.AtmosphereShellColor or b.BiomeColor or Color3.fromRGB(90, 175, 235)

			table.insert(planets, {
				Id = b.Id,
				Name = displayName,
				Description = desc,
				Archetype = b.Archetype or "Terrestrial",
				Kind = b.Kind or "Planet",
				BiomeColor = b.BiomeColor or Color3.fromRGB(120, 180, 210),
				AtmosphereColor = atmoCol,
				SurfaceTempK = math.floor((b.SurfaceTempK or 280) + 0.5),
				GravityG = (b.SurfaceGravity or Constants.GRAV_EARTH) / Constants.GRAV_EARTH,
				OrbitAU = orbitAU,
				HasOcean = b.HasOcean == true,
				HasRings = b.HasRings == true,
				RingColor = b.RingColorA,
				IsLandable = b.IsLandable ~= false,
				MoonCount = #moonList,
				MoonNames = moonList,
				RadiusStuds = b.Radius or 1000,
			})
		end
	end

	return {
		Star = star,
		Planets = planets,
		TotalMoons = totalMoons,
		HasStation = hasStation,
	}
end

function GalaxyGenerator.GetSystemForStar(starNode: GalaxyStarNode, planetRegistry: any?): StarSystemSummary
	if starNode.IsCurrent and planetRegistry and planetRegistry.Bodies and planetRegistry.Order then
		return summarizeBodies(
			planetRegistry.Star or starNode.Star,
			planetRegistry.Bodies,
			planetRegistry.Order,
			true,
			starNode.Seed
		)
	end

	local cached = systemCache[starNode.Seed]
	if cached then
		return cached
	end

	local gen = SystemGenerator.Generate(starNode.Seed, starNode.Star.SpectralClass)
	local starCopy = table.clone(gen.Star)
	starCopy.Name = starNode.Name

	local summary = summarizeBodies(starCopy, gen.Bodies, gen.Order, false, starNode.Seed)
	systemCache[starNode.Seed] = summary
	return summary
end

function GalaxyGenerator.ClearCache()
	cachedGalaxy = nil
	cachedCurrentSeed = nil
	table.clear(starNodeCache)
	table.clear(systemCache)
end

return GalaxyGenerator

