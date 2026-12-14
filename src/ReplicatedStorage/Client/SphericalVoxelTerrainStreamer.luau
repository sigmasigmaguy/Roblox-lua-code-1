--!strict
-- SphericalVoxelTerrainStreamer.luau
-- Ground-level Roblox smooth terrain around the player on any landable planet or moon.
--
-- From space the planet is the PlanetQuadtreeRenderer mesh. Near the ground (camera below
-- ACTIVE_ALT) this module writes real Workspace.Terrain voxels in a ring of chunks around the
-- camera: grass, leafy grass, rock, slate, sand, snow, mud and water picked from the planet's
-- own biome, height and slope, plus boulders and procedural forests. Voxels are world-locked,
-- so they are only used while the body is at rest in the world (true in the body's co-rotating
-- reference frame, which is active whenever you are near its surface). If the body moves or
-- turns in the world, or the camera climbs past CLEAR_ALT, everything is cleared again.
--
-- The voxel surface sits RAISE studs above the sampled surface so it covers the mesh, and the
-- outer ring of chunks sinks below the mesh so the hand-over line is soft instead of a step.

local RunService = game:GetService("RunService")
local AssetService = game:GetService("AssetService")

local SphericalVoxelTerrainStreamer = {}

local CHUNK = 64 -- studs per chunk side (16 voxels)
local VOX = 4
local CELLS = CHUNK // VOX
local RAD = 9 -- chunks around the centre chunk (19 x 19): detailed voxel ground to ~600 studs
local TREE_RAD = 3 -- full-detail forests within this ring (~200-250 studs); beyond it the low-detail copies match 1:1
-- Distant forests (low-detail trees, no colliders), by chunk ring. Settings:
local LOD1_RAD = 14 -- simple trees out to ~900 studs
local LOD2_RAD = 31 -- simplest trees out to ~2000 studs
local FAR_DENSITY = 1.0 -- 0.5 = half as many distant trees (cheaper), 1.5 = denser
-- perf: players on a lower graphics level get fewer distant trees (the far forest is ~15k parts)
do
	local okQ, q = pcall(function()
		return UserSettings().GameSettings.SavedQualityLevel.Value
	end)
	if okQ and type(q) == "number" and q > 0 then
		FAR_DENSITY = if q <= 3 then 0.55 elseif q <= 6 then 0.75 else 1.0
	end
end
local FAR_BUDGET = 0.003 -- seconds per frame for distant forests once the ground is built
-- Farthest tier (LOD3): forest "stands" (one baked clump of very simple trees per 64-stud spot of
-- forest) and far landmarks, in 256-stud blocks beyond the per-chunk rings. Rings count the camera's
-- height too, so as you climb the near rings coarsen and the stands take over; forests stay visible
-- from the air up to FOREST_ALT instead of vanishing at CLEAR_ALT.
local BLOCK = 256 -- studs per block side (4 x 4 chunks)
local STAND = 64 -- one stand per 64-stud spot
local LOD3_IN = 8 -- blocks at least this far (block rings, counting height) use stands
local LOD3_RAD = 20 -- stands out to ~5,000 studs
local FOREST_ALT = 3600 -- above this height (studs over the ground) all trees are cleared
local ACTIVE_ALT = 650
local CLEAR_ALT = 900
local RAISE = 1.5
local EDGE_SINK = 9
local SUB_DEPTH = 7 -- surface material depth before bedrock
local MAX_WATER_DEPTH = 400 -- the voxel seabed follows the real ocean floor (deep oceans, 100-270 studs)
local SEABED_SINK = 2.6 -- seabed and low beach drawn this far under their true height (keep in step with LocalTerrainCollider / SphericalGravityController)
local FRAME_BUDGET = 0.006
local STABLE_TIME = 0.5

local Mat = Enum.Material
local wetSandOn = false

type Column = {
	Top: number, -- solid surface height along the grid axis (relative to body centre)
	Water: number?, -- water surface height, if under the sea
	Dir: Vector3, -- world radial direction
	Rel: Vector3, -- surface point relative to body centre (world axes)
	Biome: string,
	Ocean: boolean,
	Slope: number, -- cos of the angle between surface normal and local up
	Normal: Vector3?, -- surface normal (world axes)
	Elev: number, -- height above sea level (studs)
	W1: number, -- grid-plane coordinates (for noise fields)
	W2: number,
}

type Chunk = {
	I: number,
	J: number,
	Edge: boolean,
	Region: Region3?,
	Trees: Folder?,
	Built: boolean,
}

local registry: any = nil
local PM: any = nil
local enabled = true
local propStreamer: any = nil

local terrain: Terrain = workspace.Terrain
local treeRoot: Folder? = nil
local coneTemplate: MeshPart? = nil
local coneEM: any = nil

local active = false
local voxOn = false -- voxel ground and full-detail trees are built (camera low enough)
local activeBody: any = nil
local activeCF: CFrame? = nil
local lastSeenCF: CFrame? = nil
local stableSince = 0
local axisA, axisH1, axisH2, axisSign = 2, 1, 3, 1
local centreI: number? = nil
local centreJ: number? = nil
local chunks: { [string]: Chunk } = {}
type FarCell = { I: number, J: number, Level: number, Folder: Folder?, Want: number }
local farCells: { [string]: FarCell } = {}
local farRoot: Folder? = nil
local treeKill: { Instance } = {} -- folders waiting to be destroyed (spread over frames)
local generation = 0
local stats = { Loaded = 0, Pending = 0 }

local function comp(v: Vector3, i: number): number
	return if i == 1 then v.X elseif i == 2 then v.Y else v.Z
end

local function fromAxes(a: number, b: number, c: number): Vector3
	-- (H1, H2, A) components -> world Vector3
	local x, y, z = 0, 0, 0
	if axisA == 1 then
		x, y, z = c, a, b
	elseif axisA == 2 then
		x, y, z = a, c, b
	else
		x, y, z = a, b, c
	end
	return Vector3.new(x, y, z)
end

local function key(i: number, j: number): string
	return i .. "," .. j
end

local function smoothstep(e0: number, e1: number, x: number): number
	local t = math.clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

local function hash2(i: number, j: number, s: number): number
	local h = math.sin(i * 127.1 + j * 311.7 + s * 74.7) * 43758.5453
	return h - math.floor(h)
end

-- Materials ------------------------------------------------------------------------------------

local PALETTES: { [string]: { [Enum.Material]: Color3 } } = {
	Terrestrial = {
		[Mat.Grass] = Color3.fromRGB(86, 112, 54),
		[Mat.LeafyGrass] = Color3.fromRGB(70, 96, 44),
		[Mat.Ground] = Color3.fromRGB(100, 84, 64),
		[Mat.Mud] = Color3.fromRGB(70, 58, 44),
		[Mat.Rock] = Color3.fromRGB(112, 110, 106),
		[Mat.Slate] = Color3.fromRGB(84, 86, 88),
		[Mat.Sand] = Color3.fromRGB(196, 182, 146),
		[Mat.Sandstone] = Color3.fromRGB(158, 126, 92),
		[Mat.Snow] = Color3.fromRGB(236, 240, 246),
		[Mat.Glacier] = Color3.fromRGB(190, 214, 228),
		[Mat.Basalt] = Color3.fromRGB(58, 56, 58),
		-- wet sand along the waterline: Salt is overridden by the glossy "WetSand1" MaterialVariant
		-- (MaterialService), tinted cooler to sit next to the dry sand
		[Mat.Salt] = Color3.fromRGB(156, 182, 238), -- (the variant's texture is warm: tint cools it to darkened sand)
	},
	Desert = {
		[Mat.Sand] = Color3.fromRGB(178, 106, 66),
		[Mat.Sandstone] = Color3.fromRGB(142, 80, 54),
		[Mat.Rock] = Color3.fromRGB(110, 72, 58),
		[Mat.Ground] = Color3.fromRGB(132, 80, 58),
		[Mat.Slate] = Color3.fromRGB(84, 56, 48),
		[Mat.Snow] = Color3.fromRGB(232, 234, 240),
		[Mat.Basalt] = Color3.fromRGB(70, 48, 42),
	},
	Barren = {
		[Mat.Rock] = Color3.fromRGB(124, 122, 118),
		[Mat.Slate] = Color3.fromRGB(88, 88, 90),
		[Mat.Ground] = Color3.fromRGB(136, 134, 128),
		[Mat.Basalt] = Color3.fromRGB(70, 70, 72),
		[Mat.Sand] = Color3.fromRGB(150, 148, 142),
	},
	Ice = {
		[Mat.Snow] = Color3.fromRGB(226, 234, 242),
		[Mat.Glacier] = Color3.fromRGB(150, 190, 220),
		[Mat.Ice] = Color3.fromRGB(176, 210, 232),
		[Mat.Rock] = Color3.fromRGB(96, 110, 124),
		[Mat.Slate] = Color3.fromRGB(70, 84, 100),
	},
	Volcanic = {
		[Mat.Basalt] = Color3.fromRGB(42, 40, 42),
		[Mat.CrackedLava] = Color3.fromRGB(232, 96, 30),
		[Mat.Rock] = Color3.fromRGB(70, 64, 62),
		[Mat.Slate] = Color3.fromRGB(56, 52, 52),
		[Mat.Ground] = Color3.fromRGB(78, 70, 64),
		[Mat.Sand] = Color3.fromRGB(196, 176, 86),
		[Mat.Sandstone] = Color3.fromRGB(170, 120, 52),
	},
	Hazy = {
		[Mat.Ground] = Color3.fromRGB(88, 70, 48),
		[Mat.Sandstone] = Color3.fromRGB(166, 122, 70),
		[Mat.Mud] = Color3.fromRGB(56, 46, 34),
		[Mat.Rock] = Color3.fromRGB(96, 84, 70),
		[Mat.Slate] = Color3.fromRGB(70, 62, 54),
		[Mat.Sand] = Color3.fromRGB(150, 118, 76),
		[Mat.Snow] = Color3.fromRGB(212, 186, 140),
	},
}

local function paletteFor(arch: string): string
	if arch == "Terrestrial" or arch == "Oceanic" or arch == "SuperEarth" then
		return "Terrestrial"
	elseif arch == "Desert" then
		return "Desert"
	elseif arch == "Cryogenic" or arch == "CryovolcanicIcy" then
		return "Ice"
	elseif arch == "Volcanic" or arch == "VolcanicSulfur" then
		return "Volcanic"
	elseif arch == "HazyAtmospheric" then
		return "Hazy"
	end
	return "Barren"
end

local function applyPalette(body: any)
	local pal = PALETTES[paletteFor(body.Archetype or "Terrestrial")]
	-- wet sand needs its MaterialVariant (Salt's own texture reads as cracked mud)
	local MS = game:GetService("MaterialService")
	if MS:FindFirstChild("WetSand1", true) then
		pcall(function()
			MS:SetBaseMaterialOverride(Mat.Salt, "WetSand1")
		end)
		wetSandOn = MS:GetBaseMaterialOverride(Mat.Salt) == "WetSand1"
	else
		wetSandOn = false
	end
	for m, c in pairs(pal) do
		pcall(function()
			terrain:SetMaterialColor(m, c)
		end)
	end
	-- Planet Generator worlds: material colours follow the temperature (tholin ground, baked rock...)
	local climate = body.Climate
	if climate then
		local T: number = climate.TempK
		local over: { [Enum.Material]: Color3 } = {}
		if T < 75 then
			over[Mat.Ground] = Color3.fromRGB(116, 70, 52)
			over[Mat.Snow] = Color3.fromRGB(238, 234, 228)
			over[Mat.Glacier] = Color3.fromRGB(206, 200, 194)
			over[Mat.Rock] = Color3.fromRGB(150, 138, 128)
		elseif T < 150 then
			over[Mat.Ground] = Color3.fromRGB(170, 150, 128)
			over[Mat.Snow] = Color3.fromRGB(232, 232, 228)
			over[Mat.Glacier] = Color3.fromRGB(204, 208, 212)
			over[Mat.Ice] = Color3.fromRGB(198, 214, 226)
			over[Mat.Rock] = Color3.fromRGB(150, 146, 140)
		elseif T < 390 then
			over[Mat.Snow] = Color3.fromRGB(232, 240, 248)
			over[Mat.Glacier] = Color3.fromRGB(150, 190, 220)
			over[Mat.Ice] = Color3.fromRGB(196, 218, 234)
			over[Mat.Limestone] = Color3.fromRGB(226, 220, 204)
			if T >= 300 then
				-- hot dry ground: sun-baked ochre and rust instead of the temperate palette
				local k = math.clamp((T - 300) / 70, 0, 1)
				over[Mat.Sand] = Color3.fromRGB(198, 172, 124):Lerp(Color3.fromRGB(190, 138, 90), k)
				over[Mat.Ground] = Color3.fromRGB(132, 104, 72):Lerp(Color3.fromRGB(152, 100, 66), k)
				over[Mat.Sandstone] = Color3.fromRGB(176, 128, 86):Lerp(Color3.fromRGB(166, 108, 72), k)
			end
			if T < 276 then
				over[Mat.Ground] = Color3.fromRGB(110, 100, 78)
			end
		elseif T < 1250 then
			local k = math.clamp((T - 420) / 600, 0, 1)
			over[Mat.Ground] = Color3.fromRGB(150, 112, 82):Lerp(Color3.fromRGB(68, 58, 54), k)
			over[Mat.Sand] = Color3.fromRGB(176, 136, 96):Lerp(Color3.fromRGB(86, 72, 64), k)
			over[Mat.Sandstone] = Color3.fromRGB(150, 108, 74):Lerp(Color3.fromRGB(78, 62, 56), k)
			over[Mat.Basalt] = Color3.fromRGB(54, 46, 44)
			over[Mat.Slate] = Color3.fromRGB(84, 74, 68):Lerp(Color3.fromRGB(52, 46, 44), k)
			over[Mat.Limestone] = Color3.fromRGB(214, 204, 182)
			over[Mat.CrackedLava] = Color3.fromRGB(232, 96, 30)
		else
			-- lava worlds: black basalt crust, dark ash, glowing cracked lava
			over[Mat.Ground] = Color3.fromRGB(46, 40, 40)
			over[Mat.Basalt] = Color3.fromRGB(36, 32, 32)
			over[Mat.Slate] = Color3.fromRGB(44, 40, 40)
			over[Mat.Rock] = Color3.fromRGB(52, 46, 44)
			over[Mat.Sand] = Color3.fromRGB(58, 50, 48)
			over[Mat.CrackedLava] = Color3.fromRGB(240, 104, 30)
		end
		for m, c in pairs(over) do
			pcall(function()
				terrain:SetMaterialColor(m, c)
			end)
		end
	end
	-- one pcall per property: Decoration is not writable from game scripts in every context
	local props: { [string]: any } = {
		Decoration = (body.Climate == nil or body.Climate.Vegetation == true), -- grass blades (also set on the Terrain in Studio)
		GrassLength = 0.9,
		-- fairly opaque: the planet mesh's own sea plane sits just under the voxel water
		WaterColor = Color3.fromRGB(28, 84, 102),
		WaterTransparency = 0.25,
		-- no reflection: the skybox is the starfield, so reflections turned the sea black and speckled
		WaterReflectance = 0,
		WaterWaveSize = 0.12,
		WaterWaveSpeed = 8,
	}
	for k, v in pairs(props) do
		pcall(function()
			(terrain :: any)[k] = v
		end)
	end
end

-- Surface material from biome, slope and two noise fields (w1, w2 = world plane coordinates)
local function surfaceMaterial(arch: string, c: Column, w1: number, w2: number, seed: number): (Enum.Material, Enum.Material)
	local n1 = math.noise(w1 / 41, w2 / 41, seed)
	local n2 = math.noise(w1 / 17 + 40, w2 / 17, seed + 3.3)
	local s = c.Slope
	local pal = paletteFor(arch)
	if c.Ocean then
		-- wet sand in the shallows (seen through clear water), mud and sand further out
		if c.Elev > -7 then
			return Mat.Sand, Mat.Sandstone
		end
		-- deeper down: sand, with rock where the floor is steep
		-- (Mud/Ground/Sandstone patches read as black or orange blotches under the water)
		if c.Slope < 0.7 then
			return Mat.Rock, Mat.Rock
		end
		return Mat.Sand, Mat.Rock
	end
	-- Planet Generator biomes (PlanetClimate) map to materials whatever the palette
	local cb = c.Biome
	if cb == "SeaIce" then
		return (if n2 > 0.35 then Mat.Ice else Mat.Glacier), Mat.Ice
	elseif cb == "Frost" then
		return Mat.Snow, Mat.Glacier
	elseif cb == "Tholin" then
		return (if n1 > 0.15 then Mat.Ground else Mat.Glacier), Mat.Glacier
	elseif cb == "Tundra" then
		if s < 0.78 then
			return Mat.Rock, Mat.Rock
		end
		return (if n2 > 0.45 then Mat.Snow elseif n1 > 0 then Mat.Ground else Mat.Mud), Mat.Rock
	elseif cb == "SaltFlat" then
		return Mat.Limestone, Mat.Sandstone
	elseif cb == "Scorched" then
		if s < 0.8 then
			return Mat.Slate, Mat.Basalt
		end
		return (if n1 > 0.25 then Mat.Ground elseif n2 > 0 then Mat.Sand else Mat.Basalt), Mat.Basalt
	elseif cb == "HotRock" then
		return (if n2 > -0.1 then Mat.CrackedLava else Mat.Basalt), Mat.Basalt
	elseif cb == "Lava" and pal ~= "Volcanic" then
		return Mat.CrackedLava, Mat.Basalt
	end
	if c.Elev < 2.3 and c.Slope > 0.8 and pal == "Terrestrial" then
		-- the swash zone: sand the run-up keeps wet (dark and glossy)
		return (if wetSandOn then Mat.Salt else Mat.Sand), Mat.Sandstone
	end
	if pal == "Terrestrial" then
		local b = c.Biome
		if b == "Snow" then
			if s < 0.74 then
				return Mat.Rock, Mat.Rock
			end
			return (if s < 0.86 and n2 > 0.2 then Mat.Glacier else Mat.Snow), Mat.Rock
		elseif b == "Rock" then
			if s < 0.8 or n1 > 0.1 then
				return Mat.Rock, Mat.Rock
			end
			return (if n2 > 0 then Mat.Slate else Mat.Ground), Mat.Rock
		elseif b == "Highland" then
			if s < 0.72 then
				return Mat.Rock, Mat.Rock
			elseif s < 0.86 then
				return (if n2 > 0 then Mat.Slate else Mat.Ground), Mat.Rock
			end
			if n1 > 0.28 then
				return Mat.Ground, Mat.Rock
			elseif n2 > 0.5 then
				return Mat.Rock, Mat.Rock
			end
			return Mat.Grass, Mat.Ground
		elseif b == "Beach" then
			if s < 0.75 then
				return Mat.Rock, Mat.Rock
			end
			return Mat.Sand, Mat.Sandstone
		elseif b == "Desert" then
			if s < 0.84 then
				return Mat.Sandstone, Mat.Sandstone
			end
			return (if n2 > 0.45 then Mat.Ground else Mat.Sand), Mat.Sandstone
		elseif b == "Forest" then
			if s < 0.7 then
				return Mat.Rock, Mat.Rock
			elseif s < 0.83 then
				return (if n2 > 0 then Mat.Ground else Mat.Mud), Mat.Rock
			end
			if n2 > 0.55 then
				return Mat.Mud, Mat.Ground
			elseif n1 < 0.1 then
				-- Grass carries the swaying grass blades; LeafyGrass patches break it up
				return Mat.Grass, Mat.Ground
			end
			return Mat.LeafyGrass, Mat.Ground
		end
		-- Meadow and anything else green
		if s < 0.7 then
			return Mat.Rock, Mat.Rock
		elseif s < 0.83 then
			return Mat.Ground, Mat.Rock
		end
		if n1 > 0.32 then
			return Mat.LeafyGrass, Mat.Ground
		elseif n2 > 0.62 then
			return Mat.Ground, Mat.Ground
		end
		return Mat.Grass, Mat.Ground
	elseif pal == "Desert" then
		if c.Biome == "Snow" then
			return Mat.Snow, Mat.Rock
		elseif s < 0.78 then
			return Mat.Rock, Mat.Rock
		elseif s < 0.88 or c.Biome == "Mesa" then
			return Mat.Sandstone, Mat.Rock
		end
		return (if n1 > 0.35 then Mat.Ground else Mat.Sand), Mat.Sandstone
	elseif pal == "Ice" then
		if s < 0.78 then
			return Mat.Glacier, Mat.Rock
		end
		if c.Biome == "IceChasm" then
			return Mat.Ice, Mat.Glacier
		end
		return (if n1 > 0.3 then Mat.Glacier else Mat.Snow), Mat.Glacier
	elseif pal == "Volcanic" then
		if c.Biome == "Lava" then
			return Mat.CrackedLava, Mat.Basalt
		elseif c.Biome == "SulfurPlain" then
			return (if n1 > 0.2 then Mat.Sandstone else Mat.Sand), Mat.Rock
		end
		if s < 0.8 then
			return Mat.Slate, Mat.Basalt
		end
		return (if n2 > 0.3 then Mat.Ground else Mat.Basalt), Mat.Basalt
	elseif pal == "Hazy" then
		if s < 0.8 then
			return Mat.Rock, Mat.Rock
		elseif c.Biome == "Highland" then
			return (if n1 > 0 then Mat.Sandstone else Mat.Snow), Mat.Rock
		end
		return (if n2 > 0.4 then Mat.Mud else Mat.Ground), Mat.Rock
	end
	-- Barren / cratered moons
	if s < 0.8 then
		return Mat.Slate, Mat.Rock
	elseif c.Biome == "CraterRim" then
		return Mat.Rock, Mat.Rock
	end
	return (if n1 > 0.25 then Mat.Rock else Mat.Ground), Mat.Rock
end

-- Surface sampling -----------------------------------------------------------------------------

local function bodyCFOf(body: any): CFrame
	if typeof(body.WorldCF) == "CFrame" then
		return body.WorldCF
	end
	return CFrame.new(body.Center)
end

-- Height of the surface along the grid axis at plane coordinates (w1, w2), relative to the centre
local function sampleColumn(body: any, bodyCF: CFrame, centre: Vector3, w1: number, w2: number, offset: number): Column
	local r1 = w1 - comp(centre, axisH1)
	local r2 = w2 - comp(centre, axisH2)
	local rho2 = r1 * r1 + r2 * r2
	local R = body.Radius
	local hr = math.sqrt(math.max(R * R - rho2, 1))
	local surfR, isOcean, rawR, biome = R, false, R, "Rock"
	local dirW = Vector3.yAxis
	for _ = 1, 2 do
		dirW = fromAxes(r1, r2, axisSign * hr).Unit
		local dl = bodyCF:VectorToObjectSpace(dirW)
		local sr, _, oc, raw, bi = PM.SampleSurface(body, dl, false)
		surfR, isOcean, rawR, biome = sr, oc, raw, bi
		hr = math.sqrt(math.max(sr * sr - rho2, 1))
	end
	local top: number
	local water: number? = nil
	if isOcean then
		-- the shallow seabed always stays under the live sea surface (no ground poking through)
		-- (SEABED_SINK below the true seabed: 4-stud voxels round shallow floors up by ~2 studs, and
		-- low tide must not uncover wide flats)
		local floorR = math.max(rawR - SEABED_SINK, surfR - MAX_WATER_DEPTH)
		top = math.sqrt(math.max(floorR * floorR - rho2, 1))
		-- voxel water sits under the wave troughs: OceanWaveRenderer draws the live sea surface above it
		-- (deeper on low-gravity worlds, whose seas run higher). Keep in step with OceanWaveRenderer.
		local drop = 4 * math.clamp(196.2 / math.max(body.SurfaceGravity or 196.2, 1), 1, 2)
		local wr = if offset < 0 then surfR + offset else surfR + 0.35 - drop
		water = math.sqrt(math.max(wr * wr - rho2, 1))
	else
		local off = offset
		if body.HasOcean and offset > 0 then
			-- beaches slope smoothly under the water instead of ending in a raised lip at the waterline
			local elev = rawR - (body.OceanRadius or R)
			local k = smoothstep(0.4, 3.0, elev)
			off = offset * k - SEABED_SINK * (1 - k)
		end
		local tr = surfR + off
		top = math.sqrt(math.max(tr * tr - rho2, 1))
	end
	local rel = fromAxes(r1, r2, axisSign * top)
	return {
		Top = top,
		Water = water,
		Dir = dirW,
		Rel = rel,
		Biome = biome or "Rock",
		Ocean = isOcean,
		Slope = 1,
		Normal = nil,
		Elev = rawR - (body.OceanRadius or R),
		W1 = w1,
		W2 = w2,
	}
end

-- Builds the (CELLS+2)^2 column grid of a chunk (one-column border for slopes)
local function sampleChunk(body: any, bodyCF: CFrame, centre: Vector3, ci: number, cj: number, edge: boolean): { { Column } }
	local cols: { { Column } } = table.create(CELLS + 2)
	local cI, cJ = centreI :: number, centreJ :: number
	local midW1 = (cI + 0.5) * CHUNK
	local midW2 = (cJ + 0.5) * CHUNK
	for a = 0, CELLS + 1 do
		local row: { Column } = table.create(CELLS + 2)
		local w1 = ci * CHUNK + (a - 0.5) * VOX
		for b = 0, CELLS + 1 do
			local w2 = cj * CHUNK + (b - 0.5) * VOX
			local off = RAISE
			if edge then
				local q = math.max(math.abs(w1 - midW1), math.abs(w2 - midW2)) / CHUNK
				off = RAISE - (RAISE + EDGE_SINK) * smoothstep(RAD - 0.5, RAD + 0.45, q)
			end
			row[b + 1] = sampleColumn(body, bodyCF, centre, w1, w2, off)
		end
		cols[a + 1] = row
	end
	for a = 2, CELLS + 1 do
		for b = 2, CELLS + 1 do
			local c = cols[a][b]
			local du = cols[a + 1][b].Rel - cols[a - 1][b].Rel
			local dv = cols[a][b + 1].Rel - cols[a][b - 1].Rel
			local n = du:Cross(dv)
			if n.Magnitude > 1e-6 then
				local nu = n.Unit
				if nu:Dot(c.Dir) < 0 then
					nu = -nu
				end
				c.Normal = nu
				c.Slope = math.abs(n.Unit:Dot(c.Dir))
			end
		end
	end
	return cols
end

-- Trees ----------------------------------------------------------------------------------------

-- Keep the spawn plateau and the equator outpost clear (same areas the old prop streamer kept clear)
local function nearPOI(body: any, dirW: Vector3): boolean
	if body.Id ~= "verdant_prime" then
		return false
	end
	local dl = bodyCFOf(body):VectorToObjectSpace(dirW)
	local R = body.Radius
	local spawnDir = (typeof(body.LocalSpawnDir) == "Vector3" and body.LocalSpawnDir.Unit) or Vector3.yAxis
	return (dl - spawnDir).Magnitude * R <= 60 or (dl - Vector3.xAxis).Magnitude * R <= 45
end

-- Keep trees and boulders off outposts, landing pads, stations and parked ships
local structureParams = OverlapParams.new()
structureParams.FilterType = Enum.RaycastFilterType.Include
local function refreshStructureFilter()
	local list = {}
	for _, name in ipairs({ "SolarSystem", "PlayerShips", "SpawnLocation" }) do
		local inst = workspace:FindFirstChild(name)
		if inst then
			table.insert(list, inst)
		end
	end
	structureParams.FilterDescendantsInstances = list
end
local function nearStructure(worldPos: Vector3, radius: number): boolean
	local ok, hits = pcall(function()
		return workspace:GetPartBoundsInRadius(worldPos, radius, structureParams)
	end)
	return ok and hits ~= nil and #hits > 0
end

local function ensureCone(): MeshPart?
	if coneTemplate then
		return coneTemplate
	end
	local ok, mp = pcall(function()
		local em = AssetService:CreateEditableMesh({})
		local top = em:AddVertex(Vector3.new(0, 1, 0))
		local ring = {}
		local N = 16
		for k = 0, N - 1 do
			local ang = k / N * math.pi * 2
			ring[k] = em:AddVertex(Vector3.new(math.cos(ang), -1, math.sin(ang)))
		end
		local bot = em:AddVertex(Vector3.new(0, -1, 0))
		for k = 0, N - 1 do
			local k2 = (k + 1) % N
			em:AddTriangle(top, ring[k2], ring[k])
			em:AddTriangle(bot, ring[k], ring[k2])
		end
		-- bake to FixedSize: a live dynamic EditableMesh reserves ~1/8 of the shared mesh budget
		local okF, fx = pcall(function()
			return AssetService:CreateEditableMeshAsync(Content.fromObject(em), { FixedSize = true })
		end)
		if okF and fx then
			pcall(function() em:Destroy() end)
			em = fx
		end
		coneEM = em
		return AssetService:CreateMeshPartAsync(Content.fromObject(em))
	end)
	if ok and mp then
		local p = mp :: MeshPart
		p.Anchored = true
		p.CanCollide = false
		p.CanQuery = false
		p.CanTouch = false
		p.CastShadow = true
		p.Material = Mat.LeafyGrass
		coneTemplate = p
	end
	return coneTemplate
end

local function newPart(shape: Enum.PartType, size: Vector3, cf: CFrame, color: Color3, material: Enum.Material, collide: boolean, parent: Instance): Part
	local p = Instance.new("Part")
	p.Shape = shape
	p.Anchored = true
	p.CanCollide = collide
	p.CanQuery = collide
	p.CanTouch = false
	p.CastShadow = true
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	p.Material = material
	p.Color = color
	p.Size = size
	p.CFrame = cf
	p.Parent = parent
	return p
end

local LEAF_A = Color3.fromRGB(44, 78, 34)
local LEAF_B = Color3.fromRGB(86, 116, 48)
local PINE_A = Color3.fromRGB(28, 54, 34)
local PINE_B = Color3.fromRGB(50, 80, 46)
local BARK = Color3.fromRGB(86, 66, 50)

local function broadleaf(base: CFrame, rng: Random, parent: Instance)
	local H = 13 + rng:NextNumber() * 11
	local trunkH = H * 0.7
	local tw = 1.3 + rng:NextNumber() * 0.9
	newPart(Enum.PartType.Cylinder, Vector3.new(trunkH + 1, tw, tw), base * CFrame.new(0, trunkH * 0.5 - 0.5, 0) * CFrame.Angles(0, 0, math.pi / 2), BARK, Mat.Wood, true, parent)
	local crown = 5.5 + rng:NextNumber() * 3.5 + H * 0.12
	local leaf = LEAF_A:Lerp(LEAF_B, rng:NextNumber())
	local blobs = 4 + rng:NextInteger(0, 2)
	for k = 1, blobs do
		local ang = k / blobs * math.pi * 2 + rng:NextNumber()
		local rr = if k == 1 then 0 else crown * (0.32 + rng:NextNumber() * 0.2)
		local d = crown * (if k == 1 then 1 else 0.55 + rng:NextNumber() * 0.3)
		local y = trunkH + (if k == 1 then crown * 0.2 else (rng:NextNumber() - 0.45) * crown * 0.6)
		local c = leaf:Lerp(LEAF_B, (rng:NextNumber() - 0.3) * 0.4)
		newPart(Enum.PartType.Ball, Vector3.new(d, d, d), base * CFrame.new(math.cos(ang) * rr, y, math.sin(ang) * rr), c, Mat.LeafyGrass, false, parent)
	end
end

local function conifer(base: CFrame, rng: Random, parent: Instance)
	local H = 18 + rng:NextNumber() * 14
	local tw = 1.1 + rng:NextNumber() * 0.6
	newPart(Enum.PartType.Cylinder, Vector3.new(H * 0.45, tw, tw), base * CFrame.new(0, H * 0.22, 0) * CFrame.Angles(0, 0, math.pi / 2), BARK, Mat.Wood, true, parent)
	local cone = ensureCone()
	local col = PINE_A:Lerp(PINE_B, rng:NextNumber())
	if cone then
		local tiers = 3
		for t = 1, tiers do
			local f = (t - 1) / tiers
			local w = H * 0.46 * (1 - f * 0.55)
			local hh = H * 0.42 * (1 - f * 0.25)
			local y = H * 0.16 + f * H * 0.58 + hh * 0.5
			local c = cone:Clone()
			c.Size = Vector3.new(w, hh, w)
			c.Color = col
			c.CFrame = base * CFrame.new(0, y, 0) * CFrame.Angles(0, rng:NextNumber() * math.pi, 0)
			c.Parent = parent
		end
	else
		local d = H * 0.35
		newPart(Enum.PartType.Ball, Vector3.new(d, d, d), base * CFrame.new(0, H * 0.6, 0), col, Mat.LeafyGrass, false, parent)
	end
end

local function baseFrame(c: Column, centre: Vector3, rng: Random, sink: number): CFrame
	local up = c.Dir
	local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
	local right = ref:Cross(up).Unit
	local back = right:Cross(up).Unit
	local pos = centre + c.Rel - up * sink
	return CFrame.fromMatrix(pos, right, up, back) * CFrame.Angles(0, rng:NextNumber() * math.pi * 2, 0)
end

local function buildTrees(body: any, chunk: Chunk, cols: { { Column } }, centre: Vector3)
	if chunk.Trees then
		chunk.Trees:Destroy()
		chunk.Trees = nil
	end
	local pal = paletteFor(body.Archetype or "Terrestrial")
	if pal ~= "Terrestrial" then
		return
	end
	local nForest, nMeadow, nHigh = 0, 0, 0
	for a = 2, CELLS + 1 do
		for b = 2, CELLS + 1 do
			local bi = cols[a][b].Biome
			if not cols[a][b].Ocean then
				if bi == "Forest" then
					nForest += 1
				elseif bi == "Meadow" then
					nMeadow += 1
				elseif bi == "Highland" then
					nHigh += 1
				end
			end
		end
	end
	local total = CELLS * CELLS
	local want = math.floor(nForest / total * 14 + nMeadow / total * 2.5 + nHigh / total * 3 + 0.5)
	if want <= 0 then
		return
	end
	local rng = Random.new(math.floor(hash2(chunk.I, chunk.J, (body.Seed or 17) * 0.37) * 1e6))
	refreshStructureFilter()
	local folder = Instance.new("Folder")
	folder.Name = "Trees_" .. key(chunk.I, chunk.J)
	local placed: { Vector3 } = {}
	local tries = 0
	while #placed < want and tries < want * 4 do
		tries += 1
		local a = rng:NextInteger(2, CELLS + 1)
		local b = rng:NextInteger(2, CELLS + 1)
		local c = cols[a][b]
		if not c.Ocean and c.Slope > 0.86 and (c.Biome == "Forest" or c.Biome == "Meadow" or c.Biome == "Highland") and not nearPOI(body, c.Dir) then
			local p = c.Rel + Vector3.new(rng:NextNumber() - 0.5, 0, rng:NextNumber() - 0.5) * 3
			local ok = true
			for _, q in ipairs(placed) do
				if (q - p).Magnitude < 7.5 then
					ok = false
					break
				end
			end
			if ok and nearStructure(centre + c.Rel + c.Dir * 8, 12) then
				ok = false
			end
			if ok then
				table.insert(placed, p)
				local base = baseFrame(c, centre, rng, 0.8)
				local pine = c.Biome == "Highland" or (c.Biome == "Forest" and rng:NextNumber() < 0.4)
				if pine then
					conifer(base, rng, folder)
				else
					broadleaf(base, rng, folder)
				end
			end
		end
	end
	folder.Parent = treeRoot
	chunk.Trees = folder
end

-- Realistic forests and rocks (FloraLibrary meshes) -------------------------------------------------

local Flora: any = nil
local floraReady = false

local ROCK_TINT: { [string]: Color3 } = {
	Terrestrial = Color3.fromRGB(152, 148, 142),
	Desert = Color3.fromRGB(176, 112, 82),
	Barren = Color3.fromRGB(150, 148, 144),
	Ice = Color3.fromRGB(172, 186, 200), -- old, dust-stained water-ice blocks: a little darker than fresh frost
	Volcanic = Color3.fromRGB(66, 62, 64),
	Hazy = Color3.fromRGB(128, 106, 84),
}

-- Forest cover at a column, 0 (open) .. 1 (closed forest), and height above sea / MaxElevation.
-- Stands and clearings come from a two-scale noise field; steep ground (no soil), the treeline
-- and the salt-sprayed shore thin the forest out.
local function forestCover(body: any, c: Column, seed: number): (number, number)
	local e = c.Elev / math.max(body.MaxElevation or 82, 1)
	if c.Ocean then
		return 0, e
	end
	local bi = c.Biome
	local F = math.noise(c.W1 / 260, c.W2 / 260, seed) * 0.75 + math.noise(c.W1 / 75 + 31.7, c.W2 / 75, seed + 1.7) * 0.35
	local d
	if bi == "Forest" then
		d = smoothstep(-0.3, 0.15, F)
	elseif bi == "Meadow" then
		d = smoothstep(0.22, 0.55, F) * 0.75
	elseif bi == "Highland" then
		d = smoothstep(-0.15, 0.35, F) * 0.6
	else
		return 0, e
	end
	d *= smoothstep(0.76, 0.9, c.Slope)
	d *= 1 - smoothstep(0.42, 0.53, e)
	d *= smoothstep(0.004, 0.03, e)
	return d, e
end

-- Frame at a column: up = local vertical bent toward the ground normal by `follow`, random heading
local function groundCF(c: Column, centre: Vector3, rng: Random, sink: number, follow: number, lean: number, jitter: number): CFrame
	local up = c.Dir
	if follow > 0 and c.Normal then
		up = c.Dir:Lerp(c.Normal :: Vector3, follow).Unit
	end
	local v = Vector3.new(rng:NextNumber() - 0.5, rng:NextNumber() - 0.5, rng:NextNumber() - 0.5)
	local t = v - c.Dir * v:Dot(c.Dir)
	if lean > 0 and t.Magnitude > 1e-3 then
		up = (up + t.Unit * lean * rng:NextNumber()).Unit
	end
	local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
	local right = ref:Cross(up).Unit
	local back = right:Cross(up).Unit
	local pos = centre + c.Rel - c.Dir * sink + t * jitter
	return CFrame.fromMatrix(pos, right, up, back) * CFrame.Angles(0, rng:NextNumber() * math.pi * 2, 0)
end

-- Small stones vanished into the voxel ground (its surface ends up 1-2 studs above the sampled
-- column on rough moon relief). Re-seat a placement on the real terrain surface below it.
local snapParams = RaycastParams.new()
snapParams.FilterType = Enum.RaycastFilterType.Include
snapParams.FilterDescendantsInstances = { workspace.Terrain }
snapParams.IgnoreWater = true
local function snapToVoxels(cf: CFrame, up: Vector3, sink: number): CFrame
	local hit = workspace:Raycast(cf.Position + up * 14, -up * 30, snapParams)
	if not hit then
		return cf
	end
	local target = hit.Position - up * sink
	return cf + (target - cf.Position):Dot(up) * up
end

local function vary(c: Color3, rng: Random, amt: number): Color3
	local k = 1 - amt + rng:NextNumber() * amt * 1.6
	return Color3.new(math.clamp(c.R * k, 0, 1), math.clamp(c.G * k, 0, 1), math.clamp(c.B * k, 0, 1))
end

-- Shared tree and rock spots ------------------------------------------------------------------------
-- Every tree stands in an 8-stud slot of the planet grid, every outcrop / landmark in a 16-stud slot.
-- Whether a slot holds one, and its kind, size, model variant, heading, lean and tint, come from
-- hashes of the slot's global coordinates and from the ground at one of its voxel columns, so the
-- full-detail chunk and the distant low-detail rings draw the SAME tree in the SAME spot.
local TREE_SLOT = 8
local ROCK_SLOT = 16
local TREE_P = 0.6 -- trees per slot in closed forest
local FAR_THIN = 0.55 -- share of trees kept in the outer low-detail ring (the inner ring keeps all)
local FAR_DENSE_RING = TREE_RAD + 2 -- up to this ring the low-detail forest matches the near one 1:1
local FAR_L2_SPLIT = 9 -- thinned ring: LOD1 models up to here, LOD2 models beyond (want 4)
local L2_MUL = 1.25 -- perf: was 1.6 (the simplest ring held ~6k of the ~15k far trees) -- the simplest ring samples every 4th slot, so it keeps more of those
local FAR_ROCK_MIN = 4.5 -- outcrops at least this big are drawn far away too
-- wide crowns need more room: share of accepted slots each species keeps
local KIND_KEEP: { [string]: number } = { spruce = 1, pine = 0.7, birch = 0.8, oak = 0.42 }

-- Ice moons and Titan-like worlds get no crystal pillars or rock spires (nothing like them forms
-- there); Io-like sulfur moons keep lava columns but no glowing vents
local FEATURES: { [string]: { string } } = {
	Desert = { "hoodoo" },
	Volcanic = { "basalt", "basalt", "vent" },
}
local SULFUR_FEATURES = { "basalt" }
-- Airless and hazy moons: share of flat 16-stud slots with a boulder (was 0.07), plus loose rubble
local MOON_PAL: { [string]: boolean } = { Barren = true, Ice = true, Volcanic = true, Hazy = true }
local MOON_OUTCROP_P = 0.28
local MOON_RUBBLE = 44 -- stones per 64-stud chunk, near only

local function sh(i: number, j: number, bs: number, k: number): number
	return hash2(i, j, bs + k * 1.37)
end

type TreePlan = { Kind: string, Scale: number, Variant: number, Yaw: number, Tint: Color3, Crown: number, Lean: number, LeanA: number, J1: number, J2: number, Rank: number }

-- The tree of slot (si, sj), if any. c = the slot's chosen column; mul scales the acceptance (1 = full
-- forest; < 1 keeps the same trees thinned out, by rank)
local function treePlan(body: any, c: Column, si: number, sj: number, seed: number, bs: number, mul: number): TreePlan?
	if c.Ocean then
		return nil
	end
	local h = sh(si, sj, bs, 1)
	if h >= TREE_P * mul then
		return nil
	end
	local d, e = forestCover(body, c, seed)
	local p = d * TREE_P
	if d < 0.02 then
		-- lone trees in open meadows
		p = if c.Biome == "Meadow" and c.Slope > 0.9 and e > 0.01 and e < 0.4 then 0.016 else 0
	end
	if h >= p * mul then
		return nil
	end
	local sp = math.noise(c.W1 / 150 + 7.3, c.W2 / 150, seed + 4.4) -- stands of one species
	local r2, r3, r4, r5 = sh(si, sj, bs, 2), sh(si, sj, bs, 3), sh(si, sj, bs, 4), sh(si, sj, bs, 5)
	local kind, crown, scale, lean
	if e > 0.44 then
		-- krummholz: wind-stunted spruce at the treeline
		kind, crown, lean = "spruce", 11, 0.08
		scale = math.clamp((0.53 - e) * 2.4 * (0.6 + r3 * 0.5) + 0.12, 0.14, 0.42)
	else
		-- altitude zones: broadleaf lowland, mixed, then montane spruce (Scots pine on dry, flat ground)
		local coniferW = smoothstep(0.1, 0.3, e + sp * 0.12)
		if c.Biome == "Highland" then
			coniferW = math.max(coniferW, 0.8)
		end
		if r2 < coniferW then
			if sp > 0.2 and e < 0.34 and c.Slope > 0.9 then
				kind, crown = "pine", 10
			else
				kind, crown = "spruce", 11
			end
		else
			-- birch pioneers on stand edges and in glades, oak in the stand cores
			if r5 < 0.15 + 0.45 * (1 - d) then
				kind, crown = "birch", 8
			else
				kind, crown = "oak", 15
			end
		end
		-- smaller at stand edges and higher up, with some young trees everywhere
		scale = (0.7 + r3 * 0.4) * (0.72 + 0.28 * d) * (1 - 0.35 * smoothstep(0.25, 0.44, e))
		if r4 < 0.12 then
			scale *= 0.45
		end
		lean = 0.035
	end
	if sh(si, sj, bs, 17) > (KIND_KEEP[kind] or 1) then
		return nil
	end
	return {
		Kind = kind,
		Scale = scale,
		Crown = crown,
		Variant = sh(si, sj, bs, 6),
		Yaw = sh(si, sj, bs, 7) * math.pi * 2,
		Tint = Color3.new(0.86 + sh(si, sj, bs, 8) * 0.14, 0.88 + sh(si, sj, bs, 9) * 0.12, 0.82 + sh(si, sj, bs, 10) * 0.18),
		Lean = lean * sh(si, sj, bs, 13),
		LeanA = sh(si, sj, bs, 14) * math.pi * 2,
		J1 = sh(si, sj, bs, 11) - 0.5,
		J2 = sh(si, sj, bs, 12) - 0.5,
		Rank = h / math.max(p, 1e-6),
	}
end

-- Placement frame: foot sunk by `sink`, jittered inside the slot, leaning, turned to its heading.
-- `normal` (optional) tilts the up axis toward the ground by `follow`.
local function slotCF(c: Column, centre: Vector3, sink: number, jit: number, j1: number, j2: number, lean: number, leanA: number, yaw: number, normal: Vector3?, follow: number): CFrame
	local up = c.Dir
	local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
	local right = ref:Cross(up).Unit
	local back = right:Cross(up).Unit
	local pos = centre + c.Rel - up * sink + (right * j1 + back * j2) * jit
	local up2 = up
	if normal and follow > 0 then
		up2 = up:Lerp(normal, follow).Unit
	end
	if lean > 0 then
		up2 = (up2 + (right * math.cos(leanA) + back * math.sin(leanA)) * lean).Unit
	end
	local r2 = ref:Cross(up2).Unit
	return CFrame.fromMatrix(pos, r2, up2, r2:Cross(up2).Unit) * CFrame.Angles(0, yaw, 0)
end

-- Far ground is drawn by PlanetQuadtreeRenderer tiles, not voxels. A tile's surface is the chord
-- between its vertices (~distance/9 apart out there) and land is dropped a little under its true
-- height, so on ridges and peaks the drawn ground lies well below the real one and trees placed on the
-- real height floated over far mountains. This estimates how far the drawn ground sits below the
-- true surface at this spot (from the camera distance at build time) so far objects sink to match.
local quadRenderer: any = nil
local quadRendererTried = false
local function drawnGroundDrop(body: any, bodyCF: CFrame, centre: Vector3, c: Column): number
	local cam = workspace.CurrentCamera
	if not cam then
		return 0
	end
	local d = (centre + c.Rel - cam.CFrame.Position).Magnitude
	if d < 700 then
		return 0 -- voxel ground there
	end
	-- exact: the radius the baked tile under this spot is drawn at
	if not quadRendererTried then
		quadRendererTried = true
		local m = script.Parent:FindFirstChild("PlanetQuadtreeRenderer")
		if m then
			local ok, mod = pcall(require, m)
			if ok and type(mod) == "table" and mod.DrawnRadius then
				quadRenderer = mod
			end
		end
	end
	if quadRenderer then
		local ok, r = pcall(quadRenderer.DrawnRadius, body.Id, bodyCF:VectorToObjectSpace(c.Dir))
		if ok and type(r) == "number" then
			return math.clamp(c.Rel.Magnitude - r, 0, 220)
		end
	end
	-- estimate when no tile is baked there yet
	local s = math.clamp(d / 9, 16, 450) -- tile vertex spacing at this range
	local h = c.Rel.Magnitude
	local a = sampleColumn(body, bodyCF, centre, c.W1 + s * 0.5, c.W2 + s * 0.35, 0)
	local b = sampleColumn(body, bodyCF, centre, c.W1 - s * 0.5, c.W2 - s * 0.35, 0)
	local chord = math.max(0, h - (a.Rel.Magnitude + b.Rel.Magnitude) * 0.5)
	local seaRef = if body.HasOcean then (body.OceanRadius or body.Radius) else body.Radius
	local landSink = math.min(s * 0.15, 30, math.max(h - seaRef - 3, 0) * 0.5)
	return math.min(chord + landSink, 160)
end

type RockPlan = { Kind: string, Size: Vector3, Variant: number, Yaw: number, Tint: Color3?, Sink: number, Follow: number, Lean: number, LeanA: number, J1: number, J2: number, Feature: boolean, Big: number }

-- The outcrop or landmark of 16-stud slot (ri, rj), if any
local function rockPlan(body: any, c: Column, ri: number, rj: number, seed: number, bs: number, green: boolean, palName: string, d: number): RockPlan?
	if c.Ocean or c.Biome == "Beach" then
		return nil
	end
	local h = sh(ri, rj, bs + 50, 1)
	local s = c.Slope
	local rocky = not green or c.Biome == "Rock" or c.Biome == "Highland" or c.Biome == "Snow"
	local moon = MOON_PAL[palName] == true and body.Archetype ~= "Volcanic"
	local pOut = (1 - smoothstep(0.7, 0.9, s)) * 0.45 + (if moon then MOON_OUTCROP_P elseif rocky then 0.07 else 0.01)
	local feats = if body.Archetype == "VolcanicSulfur" then SULFUR_FEATURES else FEATURES[palName]
	-- landmarks come in fields (hoodoo badlands, column flows, crystal beds), rare elsewhere
	local field = if feats then smoothstep(0.15, 0.45, math.noise(c.W1 / 520 + 3.1, c.W2 / 520, seed + 9.7)) else 0
	local pFeat = if feats then (0.004 + 0.05 * field) * smoothstep(0.8, 0.95, s) else 0
	local r2, r3, r4 = sh(ri, rj, bs + 50, 2), sh(ri, rj, bs + 50, 3), sh(ri, rj, bs + 50, 4)
	local base: any = {
		Variant = sh(ri, rj, bs + 50, 5),
		Yaw = sh(ri, rj, bs + 50, 6) * math.pi * 2,
		LeanA = sh(ri, rj, bs + 50, 7) * math.pi * 2,
		J1 = sh(ri, rj, bs + 50, 8) - 0.5,
		J2 = sh(ri, rj, bs + 50, 9) - 0.5,
	}
	if h < pFeat and feats then
		local kind = feats[math.clamp(math.floor(r2 * #feats) + 1, 1, #feats)]
		local k = 0.75 + r3 * 0.6
		base.Kind = kind
		base.Size = Vector3.new(k, k * (0.85 + r4 * 0.3), k)
		base.Tint = if kind == "spire" then vary(ROCK_TINT[palName] or ROCK_TINT.Barren, Random.new(math.floor(r4 * 1e6)), 0.12) else nil
		base.Sink = 0.6
		base.Follow = 0
		base.Lean = 0.03 * r3
		base.Feature = true
		base.Big = 20
		return base
	end
	if h >= pFeat + pOut then
		return nil
	end
	-- moons: mostly knee-high boulders, a few large ejecta blocks
	local big = if moon then 2.4 + r3 ^ 2.2 * (if s < 0.85 then 11 else 8) else 3 + r3 ^ 1.6 * (if s < 0.85 then 9 else 5)
	local r5, r6, r7, r8 = sh(ri, rj, bs + 50, 10), sh(ri, rj, bs + 50, 11), sh(ri, rj, bs + 50, 12), sh(ri, rj, bs + 50, 13)
	local sv = Vector3.new(big * (0.9 + r5 * 0.5), big * (0.7 + r6 * 0.5), big * (0.9 + r7 * 0.5))
	local kind = "rock"
	if green and d > 0.3 and r8 < 0.7 then
		kind = "mossrock"
	elseif palName == "Ice" and r8 < 0.85 then
		kind = "icerock"
	end
	base.Kind = kind
	base.Size = sv
	base.Tint = vary(ROCK_TINT[palName] or ROCK_TINT.Barren, Random.new(math.floor(r4 * 1e6)), 0.15)
	base.Sink = sv.Y * 0.32
	base.Follow = 0.6
	base.Lean = 0.25 * r2
	base.Feature = false
	base.Big = big
	return base
end

local function buildFlora(body: any, chunk: Chunk, cols: { { Column } }, centre: Vector3)
	if chunk.Trees then
		chunk.Trees:Destroy()
		chunk.Trees = nil
	end
	local palName = paletteFor(body.Archetype or "Terrestrial")
	local green = palName == "Terrestrial"
	-- this world type's own objects are built on first use (see FloraLibrary.Init)
	if Flora and Flora.EnsureGroup and palName ~= "Terrestrial" and palName ~= "Barren" then
		Flora.EnsureGroup(palName)
	end
	local seed = (body.Seed or 17) * 0.29
	local bs = (body.Seed or 17) * 0.61
	local rng = Random.new(math.floor(hash2(chunk.I, chunk.J, (body.Seed or 17) * 0.37) * 1e6))
	refreshStructureFilter()
	local folder = Instance.new("Folder")
	folder.Name = "Flora_" .. key(chunk.I, chunk.J)
	local placed: { { P: Vector3, R: number } } = {}
	local function free(p: Vector3, r: number): boolean
		for _, q in ipairs(placed) do
			if (q.P - p).Magnitude < q.R + r then
				return false
			end
		end
		return true
	end
	local function blocked(c: Column, r: number): boolean
		return nearPOI(body, c.Dir) or nearStructure(centre + c.Rel + c.Dir * 6, r + 4)
	end
	local function pick(): (Column, number, number)
		local a, b = rng:NextInteger(2, CELLS + 1), rng:NextInteger(2, CELLS + 1)
		return cols[a][b], a, b
	end
	local per = CHUNK // TREE_SLOT
	local voxPer = TREE_SLOT // VOX

	if green and Flora.Has("spruce") then
		-- 1. Trees, one per accepted 8-stud slot (shared with the distant rings)
		for a = 0, per - 1 do
			for b = 0, per - 1 do
				local si, sj = chunk.I * per + a, chunk.J * per + b
				local qa = math.floor(sh(si, sj, bs, 15) * voxPer)
				local qb = math.floor(sh(si, sj, bs, 16) * voxPer)
				local c = cols[a * voxPer + qa + 2][b * voxPer + qb + 2]
				local t = treePlan(body, c, si, sj, seed, bs, 1)
				if not t then
					continue
				end
				local r = t.Crown * t.Scale * 0.5
				if blocked(c, r) then
					continue
				end
				table.insert(placed, { P = c.Rel, R = r })
				local cf = slotCF(c, centre, 0.6, 3, t.J1, t.J2, t.Lean, t.LeanA, t.Yaw, nil, 0)
				Flora.Place(t.Kind, rng, cf, t.Scale, folder, { Collide = true, Tint = t.Tint, Variant = t.Variant })
			end
		end
	end

	-- 4. Outcrops and landmarks on every world, one per accepted 16-stud slot (shared with the
	-- distant ring), then scree below steep outcrops and mossy stones on the forest floor (near only)
	local rockTint = ROCK_TINT[palName] or ROCK_TINT.Barren
	local moonPal = MOON_PAL[palName] == true and body.Archetype ~= "Volcanic"
	local rper = CHUNK // ROCK_SLOT
	local rvox = ROCK_SLOT // VOX
	for a = 0, rper - 1 do
		for b = 0, rper - 1 do
			local ri, rj = chunk.I * rper + a, chunk.J * rper + b
			local qa = math.floor(sh(ri, rj, bs + 50, 15) * rvox)
			local qb = math.floor(sh(ri, rj, bs + 50, 16) * rvox)
			local ia, ib = a * rvox + qa + 2, b * rvox + qb + 2
			local c = cols[ia][ib]
			local d = if green then forestCover(body, c, seed) else 0
			local rp = rockPlan(body, c, ri, rj, seed, bs, green, palName, d)
			if not rp or not Flora.Has(rp.Kind) then
				continue
			end
			local r = rp.Big * 0.66
			if blocked(c, r) then
				continue
			end
			table.insert(placed, { P = c.Rel, R = r * 0.6 })
			local cf = slotCF(c, centre, rp.Sink, 3, rp.J1, rp.J2, rp.Lean, rp.LeanA, rp.Yaw, c.Normal, rp.Follow)
			if moonPal and not rp.Feature then
				cf = snapToVoxels(cf, c.Dir, rp.Sink)
			end
			Flora.Place(rp.Kind, rng, cf, rp.Size, folder, { Collide = true, Tint = rp.Tint, Variant = rp.Variant })
			-- scree below steep outcrops
			if not rp.Feature and c.Slope < 0.92 and rng:NextNumber() < 0.5 then
				for _ = 1, rng:NextInteger(2, 4) do
					local a2 = math.clamp(ia + rng:NextInteger(-2, 2), 2, CELLS + 1)
					local b2 = math.clamp(ib + rng:NextInteger(-2, 2), 2, CELLS + 1)
					local c2 = cols[a2][b2]
					if c2.Ocean then
						continue
					end
					local ss = 0.5 + rng:NextNumber() ^ 2 * 1.4
					local sv2 = Vector3.new(ss * (0.8 + rng:NextNumber() * 0.5), ss * (0.6 + rng:NextNumber() * 0.4), ss * (0.8 + rng:NextNumber() * 0.5))
					Flora.Place("rock", rng, groundCF(c2, centre, rng, sv2.Y * 0.25, 0.8, 0.4, 3), sv2, folder, { Collide = ss > 1, Tint = vary(rockTint, rng, 0.2) })
				end
			end
		end
	end
	if MOON_PAL[palName] and body.Archetype ~= "Volcanic" and Flora.Has("rock") then
		-- 5. Moon rubble: loose stones and pebbles everywhere, in clusters, ground-tinted
		local kindR = if palName == "Ice" and Flora.Has("icerock") then "icerock" else "rock"
		for _ = 1, MOON_RUBBLE do
			local c = pick()
			if c.Ocean or c.Slope < 0.6 then
				continue
			end
			-- clustered: denser where a slow noise field is high (ejecta blankets, rubble fans)
			local cl = math.noise(c.W1 / 90 + 5.2, c.W2 / 90, seed + 2.9)
			if rng:NextNumber() > 0.5 + cl * 0.9 then
				continue
			end
			local ss = 0.7 + rng:NextNumber() ^ 2 * 2.8
			if not free(c.Rel, ss * 0.6) then
				continue
			end
			local sv = Vector3.new(ss * (0.8 + rng:NextNumber() * 0.6), ss * (0.5 + rng:NextNumber() * 0.4), ss * (0.8 + rng:NextNumber() * 0.5))
			local tint = vary(rockTint, rng, 0.2)
			if palName == "Volcanic" and rng:NextNumber() < 0.25 then
				tint = tint:Lerp(Color3.fromRGB(196, 178, 104), 0.5) -- sulfur-crusted
			end
			local cf = snapToVoxels(groundCF(c, centre, rng, sv.Y * 0.3, 0.8, 0.4, 3), c.Dir, sv.Y * 0.3)
			Flora.Place(kindR, rng, cf, sv, folder, { Collide = ss > 1.2, Tint = tint })
		end
	end
	if green and Flora.Has("bush") then
		-- 2. Shrubs: mostly on stand edges and in glades (half shade), a few out in the meadows
		for _ = 1, 60 do
			local c = pick()
			local d, e = forestCover(body, c, seed)
			local pb = if d > 0.05 then 0.55 * math.max(1 - math.abs(d - 0.45) * 1.6, 0.1) elseif c.Biome == "Meadow" and c.Slope > 0.85 then 0.05 else 0
			if c.Ocean or e > 0.5 or rng:NextNumber() > pb then
				continue
			end
			local s = 0.7 + rng:NextNumber() * 0.7
			local r = 2.6 * s
			if not free(c.Rel, r) or blocked(c, r) then
				continue
			end
			table.insert(placed, { P = c.Rel, R = r })
			local tint = Color3.new(0.84 + rng:NextNumber() * 0.16, 0.86 + rng:NextNumber() * 0.14, 0.8 + rng:NextNumber() * 0.2)
			Flora.Place("bush", rng, groundCF(c, centre, rng, 0.5, 0.3, 0, 1.5), s, folder, { Tint = tint })
		end
		-- 3. Dead wood in closed forest: fallen logs lying with the slope, standing snags
		for _ = 1, 3 do
			local c = pick()
			local d = forestCover(body, c, seed)
			if d > 0.6 and rng:NextNumber() < 0.4 and free(c.Rel, 6) and not blocked(c, 8) then
				table.insert(placed, { P = c.Rel, R = 6 })
				if rng:NextNumber() < 0.65 then
					Flora.Place("log", rng, groundCF(c, centre, rng, 0.5, 1, 0, 0), 0.75 + rng:NextNumber() * 0.35, folder, { Collide = true })
				else
					Flora.Place("snag", rng, groundCF(c, centre, rng, 0.6, 0, 0.06, 1), 0.8 + rng:NextNumber() * 0.4, folder, { Collide = true })
				end
			end
		end
	end
	if green then
		for _ = 1, 10 do
			local c = pick()
			if c.Ocean or c.Biome == "Beach" then
				continue
			end
			local d = forestCover(body, c, seed)
			if d <= 0.35 or rng:NextNumber() > 0.3 then
				continue
			end
			local big = 1.4 + rng:NextNumber() ^ 1.5 * 3
			if not free(c.Rel, big) or blocked(c, big) then
				continue
			end
			table.insert(placed, { P = c.Rel, R = big })
			local sv = Vector3.new(big, big * (0.7 + rng:NextNumber() * 0.4), big * (0.85 + rng:NextNumber() * 0.3))
			Flora.Place("mossrock", rng, groundCF(c, centre, rng, sv.Y * 0.3, 0.7, 0.3, 1.5), sv, folder, { Collide = true, Tint = vary(rockTint, rng, 0.12) })
		end
	end
	folder.Parent = treeRoot
	chunk.Trees = folder
end

-- Distant forests ---------------------------------------------------------------------------------
-- The same slots as buildFlora, drawn with FloraLibrary's low-detail copies of the same models.
-- want 1: inner low-detail ring, every near tree; want 2: outer ring, the same trees thinned by rank;
-- both with the big outcrops and landmarks. want 3: simplest ring, every 4th slot, plus landmarks.
-- Beyond the voxel ring they stand on the mesh terrain.
local function buildFar(body: any, cell: FarCell, want: number): Folder?
	local bodyCF = activeCF :: CFrame
	local centre = bodyCF.Position
	local ring = math.max(math.abs(cell.I - (centreI :: number)), math.abs(cell.J - (centreJ :: number)))
	local onVoxels = voxOn and ring < RAD
	local off = if onVoxels then RAISE else 0
	local seed = (body.Seed or 17) * 0.29
	local bs = (body.Seed or 17) * 0.61
	local palName = paletteFor(body.Archetype or "Terrestrial")
	local green = palName == "Terrestrial"
	local level = if want == 3 or want == 4 then 2 else 1
	local mul = if want == 1 then 1 elseif want == 2 or want == 4 then FAR_THIN * FAR_DENSITY else math.min(L2_MUL * FAR_DENSITY, 1 / TREE_P)
	local sizeK = if want == 3 then 1.12 else 1.0
	local sink = if onVoxels then 0.8 else 2.5 -- the mesh terrain is coarser: keep feet in the ground
	local folder: Folder? = nil
	local function out(): Folder
		if not folder then
			folder = Instance.new("Folder")
			;(folder :: Folder).Name = "Far" .. want .. "_" .. key(cell.I, cell.J)
		end
		return folder :: Folder
	end
	local function column(w1: number, w2: number, withSlope: boolean): Column
		local c = sampleColumn(body, bodyCF, centre, w1, w2, off)
		if withSlope then
			local cu = sampleColumn(body, bodyCF, centre, w1 + VOX, w2, off)
			local cv = sampleColumn(body, bodyCF, centre, w1, w2 + VOX, off)
			local nn = (cu.Rel - c.Rel):Cross(cv.Rel - c.Rel)
			if nn.Magnitude > 1e-6 then
				local nu = nn.Unit
				if nu:Dot(c.Dir) < 0 then
					nu = -nu
				end
				c.Normal = nu
				c.Slope = math.abs(nu:Dot(c.Dir))
			end
		end
		return c
	end
	local per = CHUNK // TREE_SLOT
	local voxPer = TREE_SLOT // VOX
	if green and Flora.Has("spruce") then
		local step = if want == 3 then 2 else 1
		for a = 0, per - 1, step do
			for b = 0, per - 1, step do
				local si, sj = cell.I * per + a, cell.J * per + b
				if sh(si, sj, bs, 1) >= TREE_P * mul then
					continue -- cheap reject before sampling the ground
				end
				local qa = math.floor(sh(si, sj, bs, 15) * voxPer)
				local qb = math.floor(sh(si, sj, bs, 16) * voxPer)
				local w1 = si * TREE_SLOT + (qa + 0.5) * VOX
				local w2 = sj * TREE_SLOT + (qb + 0.5) * VOX
				local c = column(w1, w2, false)
				if not treePlan(body, c, si, sj, seed, bs, mul) then
					continue -- fails even on flat ground
				end
				c = column(w1, w2, true)
				local t = treePlan(body, c, si, sj, seed, bs, mul)
				if not t or nearPOI(body, c.Dir) then
					continue
				end
				local cf = slotCF(c, centre, sink + drawnGroundDrop(body, bodyCF, centre, c), 3, t.J1, t.J2, t.Lean, t.LeanA, t.Yaw, nil, 0)
				Flora.PlaceLod(t.Kind, level, nil :: any, cf, t.Scale * sizeK, out(), t.Tint, t.Variant)
			end
		end
	end
	-- big outcrops (rings 1 and 2) and landmarks (all rings)
	do
		local rper = CHUNK // ROCK_SLOT
		local rvox = ROCK_SLOT // VOX
		for a = 0, rper - 1 do
			for b = 0, rper - 1 do
				local ri, rj = cell.I * rper + a, cell.J * rper + b
				local qa = math.floor(sh(ri, rj, bs + 50, 15) * rvox)
				local qb = math.floor(sh(ri, rj, bs + 50, 16) * rvox)
				local w1 = ri * ROCK_SLOT + (qa + 0.5) * VOX
				local w2 = rj * ROCK_SLOT + (qb + 0.5) * VOX
				local c = column(w1, w2, true)
				local d = if green then forestCover(body, c, seed) else 0
				local rp = rockPlan(body, c, ri, rj, seed, bs, green, palName, d)
				if not rp or (want == 3 and not rp.Feature) or rp.Big < FAR_ROCK_MIN or nearPOI(body, c.Dir) then
					continue
				end
				local cf = slotCF(c, centre, rp.Sink + (sink - 0.8) + drawnGroundDrop(body, bodyCF, centre, c), 3, rp.J1, rp.J2, rp.Lean, rp.LeanA, rp.Yaw, c.Normal, rp.Follow)
				Flora.PlaceLod(rp.Kind, level, nil :: any, cf, rp.Size, out(), rp.Tint, rp.Variant)
			end
		end
	end
	return folder
end

-- Scaled space for the distant forest ---------------------------------------------------------------
-- PlanetQuadtreeRenderer draws ground more than ScaledSpace.NEAR_IDENTITY (1,500) studs from the camera
-- as a homothetic copy pulled toward the eye (depth squashed toward 2,500 studs). Trees at their true
-- spot out there would sit behind that ground and vanish, so every far tree / stand / landmark is drawn
-- the same way: at cam + (p - cam) * k with its size times k, k = TerrainDepth(d) / d from the object's
-- own centre (the tiles use their nearest point, so their k is never smaller: the ground stays behind
-- the trees). On screen nothing changes; only depth does. k = 1 inside 1,500 studs.
type ScaledEntry = { P: BasePart, CF: CFrame, S: Vector3, K: number, Cam: Vector3, Hid: boolean? }
local SS: any = nil
local scaled: { ScaledEntry } = {}
local scaledI = 1
local SCALE_BUDGET = 0.0015
local SCALE_BUDGET_MOVING = 0.0045
local lastScaledCam: Vector3? = nil
local bulkParts: { BasePart } = {}
local bulkCFs: { CFrame } = {}

local function scaledK(e: ScaledEntry, cam: Vector3): number
	local d = (e.CF.Position - cam).Magnitude
	if d <= SS.NEAR_IDENTITY then
		return 1
	end
	return SS.TerrainDepth(d) / d
end

-- registers the parts of a freshly built far folder (before it is parented) and places them for `cam`
local function registerScaled(folder: Instance, cam: Vector3)
	if not SS then
		return
	end
	for _, p in ipairs(folder:GetChildren()) do
		if p:IsA("BasePart") then
			local e: ScaledEntry = { P = p, CF = p.CFrame, S = p.Size, K = 1, Cam = cam }
			local k = scaledK(e, cam)
			if k < 1 then
				p.Size = e.S * k
				p.CFrame = SS.Place(cam, e.CF, k)
				e.K = k
			end
			table.insert(scaled, e)
		end
	end
end

-- Pulled toward the eye, a tree beyond the horizon would be drawn in front of the sea that really hides
-- it: hide anything whose sight line passes under sea level (a little margin keeps coast trees).
local function behindHorizon(p: Vector3, cam: Vector3, c: Vector3, rOcc: number): boolean
	local v = p - cam
	local vv = v:Dot(v)
	if vv < 1 then
		return false
	end
	local t = -(cam - c):Dot(v) / vv
	if t <= 0 or t >= 0.97 then
		return false
	end
	return (cam + v * t - c).Magnitude < rOcc
end

-- keeps the copies in step with the camera, a slice of the list per frame (dead parts are dropped)
local function stepScaled()
	local n = #scaled
	if not SS or n == 0 then
		return
	end
	local cam = (workspace.CurrentCamera :: Camera).CFrame.Position
	local bc = if activeCF then (activeCF :: CFrame).Position else nil
	local rOcc = if activeBody then ((activeBody.OceanRadius or activeBody.Radius) - 6) else 0
	local t0 = os.clock()
	-- while the camera moves every copy goes stale at once: give the pass more time then, so far
	-- trees keep up with the ground (each copy moves by (1 - k) of the camera's motion)
	local budget = SCALE_BUDGET
	if lastScaledCam and (cam - lastScaledCam).Magnitude > 0.5 then
		budget = SCALE_BUDGET_MOVING
	end
	lastScaledCam = cam
	table.clear(bulkParts)
	table.clear(bulkCFs)
	local visited = 0
	while visited < n do
		if scaledI > #scaled then
			scaledI = 1
		end
		local e = scaled[scaledI]
		if not e then
			break
		end
		visited += 1
		if e.P.Parent == nil then
			-- swap-remove; the entry moved into this slot is handled on a later visit
			scaled[scaledI] = scaled[#scaled]
			scaled[#scaled] = nil
		else
			local k = scaledK(e, cam)
			if k < 1 and bc then
				local hid = behindHorizon(e.CF.Position, cam, bc, rOcc)
				if hid ~= (e.Hid == true) then
					e.Hid = hid
					e.P.LocalTransparencyModifier = if hid then 1 else 0
				end
			elseif e.Hid then
				e.Hid = false
				e.P.LocalTransparencyModifier = 0
			end
			local kChanged = math.abs(k - e.K) > 2e-4
			if (k < 1 or e.K < 1) and (kChanged or (cam - e.Cam).Magnitude > 0.5) then
				if kChanged then
					e.P.Size = e.S * k
					e.K = k
				end
				e.Cam = cam
				table.insert(bulkParts, e.P)
				table.insert(bulkCFs, SS.Place(cam, e.CF, e.K))
			end
			scaledI += 1
		end
		if visited % 64 == 0 and os.clock() - t0 > budget then
			break
		end
	end
	if #bulkParts > 0 then
		workspace:BulkMoveTo(bulkParts, bulkCFs, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

-- Far tier block (BLOCK studs): one forest stand per accepted 64-stud spot, plus far landmarks.
-- Stands use the same forest cover, species zones and treeline as the near trees, so the far forest
-- has the same edges, clearings and colours; they lean half-way into the slope and their trunks reach
-- under the ground, so they sit on hillsides without floating.
local function buildBlock(body: any, blk: FarCell): Folder?
	local bodyCF = activeCF :: CFrame
	local centre = bodyCF.Position
	local seed = (body.Seed or 17) * 0.29
	local bs = (body.Seed or 17) * 0.61
	local palName = paletteFor(body.Archetype or "Terrestrial")
	local green = palName == "Terrestrial"
	local feats = if body.Archetype == "VolcanicSulfur" then SULFUR_FEATURES else FEATURES[palName]
	local useStands = green and Flora.StandsReady == true
	local folder: Folder? = nil
	local function out(): Folder
		if not folder then
			folder = Instance.new("Folder")
			;(folder :: Folder).Name = "Far5_" .. key(blk.I, blk.J)
		end
		return folder :: Folder
	end
	local function column(w1: number, w2: number, withSlope: boolean): Column
		local c = sampleColumn(body, bodyCF, centre, w1, w2, 0)
		if withSlope then
			local cu = sampleColumn(body, bodyCF, centre, w1 + 12, w2, 0)
			local cv = sampleColumn(body, bodyCF, centre, w1, w2 + 12, 0)
			local nn = (cu.Rel - c.Rel):Cross(cv.Rel - c.Rel)
			if nn.Magnitude > 1e-6 then
				local nu = nn.Unit
				if nu:Dot(c.Dir) < 0 then
					nu = -nu
				end
				c.Normal = nu
				c.Slope = math.abs(nu:Dot(c.Dir))
			end
		end
		return c
	end
	local n = BLOCK // STAND
	local TAU = math.pi * 2
	for a = 0, n - 1 do
		for b = 0, n - 1 do
			local si, sj = blk.I * n + a, blk.J * n + b
			local w1 = (si + 0.5 + (sh(si, sj, bs + 90, 1) - 0.5) * 0.4) * STAND
			local w2 = (sj + 0.5 + (sh(si, sj, bs + 90, 2) - 0.5) * 0.4) * STAND
			local c = column(w1, w2, false)
			if c.Ocean or c.Biome == "Beach" then
				continue
			end
			if useStands and forestCover(body, c, seed) > 0.06 then
				c = column(w1, w2, true)
				local d, e = forestCover(body, c, seed)
				if d > 0.06 and sh(si, sj, bs + 90, 3) < d * 1.5 and not nearPOI(body, c.Dir) then
					local group
					if e > 0.44 then
						group = "krummholz"
					else
						local sp = math.noise(c.W1 / 150 + 7.3, c.W2 / 150, seed + 4.4)
						local cw = smoothstep(0.1, 0.3, e + sp * 0.12)
						if c.Biome == "Highland" then
							cw = math.max(cw, 0.8)
						end
						group = if cw > 0.7 then "conifer" elseif cw < 0.3 then "broadleaf" else "mixed"
					end
					local sc = 0.85 + sh(si, sj, bs + 90, 4) * 0.3
					if group ~= "krummholz" then
						sc *= (0.8 + 0.2 * d) * (1 - 0.35 * smoothstep(0.25, 0.44, e))
					end
					local cf = slotCF(c, centre, 2.5 + drawnGroundDrop(body, bodyCF, centre, c), 0, 0, 0, 0, 0, sh(si, sj, bs + 90, 5) * TAU, c.Normal, 0.45)
					Flora.PlaceStand(group, d > 0.5, sh(si, sj, bs + 90, 6), cf, sc, out())
				end
			end
			if feats then
				-- landmarks: about as many per spot as its 16 near rock slots would hold
				local field = smoothstep(0.15, 0.45, math.noise(c.W1 / 520 + 3.1, c.W2 / 520, seed + 9.7))
				local cnt = math.floor(16 * (0.004 + 0.05 * field) + sh(si, sj, bs + 90, 7))
				for q = 1, math.min(cnt, 4) do
					local kind = feats[math.clamp(math.floor(sh(si, sj, bs + 93, q) * #feats) + 1, 1, #feats)]
					if not Flora.Has(kind) then
						continue
					end
					local o1 = (sh(si, sj, bs + 91, q) - 0.5) * STAND * 0.8
					local o2 = (sh(si, sj, bs + 92, q) - 0.5) * STAND * 0.8
					local cq = column(w1 + o1, w2 + o2, true)
					if cq.Ocean or cq.Slope < 0.8 or nearPOI(body, cq.Dir) then
						continue
					end
					local k = 0.75 + sh(si, sj, bs + 94, q) * 0.6
					local cf = slotCF(cq, centre, 2.5 + drawnGroundDrop(body, bodyCF, centre, cq), 0, 0, 0, 0, 0, sh(si, sj, bs + 95, q) * TAU, nil, 0)
					local tint = if kind == "spire" then (ROCK_TINT[palName] or ROCK_TINT.Barren) else nil
					Flora.PlaceLod(kind, 3, nil :: any, cf, Vector3.new(k, k * 0.95, k), out(), tint, sh(si, sj, bs + 96, q))
				end
			end
		end
	end
	return folder
end

local function farLevel(ring: number): number
	if ring <= TREE_RAD then
		return 0
	elseif ring <= FAR_DENSE_RING then
		return 1
	elseif ring <= FAR_L2_SPLIT then
		return 2
	elseif ring <= LOD1_RAD then
		return 4
	elseif ring <= LOD2_RAD then
		return 3
	end
	return -1
end

-- Keeps the distant rings and far blocks in step with the camera; builds under a frame budget,
-- nearest first. Nothing pops out: a cell keeps its old trees until the new level (or the full-detail
-- chunk) is there, chunk cells stay until the block over them has its stands, and a block's stands
-- stay until every chunk cell under it has its trees again. Chunks that will get full-detail trees get
-- low-detail stand-ins first, so the forest is there at once instead of appearing chunk by chunk.
local blocks: { [string]: FarCell } = {}
local blockFar: { [string]: boolean } = {}
local farScanKey: string? = nil
local farMore = true
local standCountSeen = 0
local CH_SCAN = LOD3_IN * 4 + 3 -- chunk rings that can lie in a near block

local function killCell(k: string)
	local fc = farCells[k]
	if fc then
		if fc.Folder then
			table.insert(treeKill, fc.Folder)
		end
		farCells[k] = nil
	end
end

local function stepFar(body: any, budget: number, alt: number)
	if not Flora or not Flora.LodReady or not farRoot then
		return
	end
	local ci, cj = centreI :: number, centreJ :: number
	if (Flora.StandCount or 0) ~= standCountSeen then
		-- more stand meshes finished baking (the mesh budget was full earlier): redraw the far blocks
		-- (each keeps its old content until the new one is built)
		standCountSeen = Flora.StandCount or 0
		for _, bc in pairs(blocks) do
			bc.Level = -1
		end
		farMore = true
	end
	local altQ = math.floor(math.max(alt, 0) / 48)
	local scanKey = ci .. "," .. cj .. "," .. altQ .. (if voxOn then "v" else "a")
	if scanKey == farScanKey and not farMore then
		return -- nothing changed since the last full pass
	end
	farScanKey, farMore = scanKey, false
	local altC = altQ * 48 / CHUNK
	local altB = altQ * 48 / BLOCK
	local cbi, cbj = ci // 4, cj // 4
	local todo = {}
	-- 1. far blocks (with a little hysteresis so hovering at a boundary does not thrash)
	table.clear(blockFar)
	for dbi = -LOD3_RAD, LOD3_RAD do
		for dbj = -LOD3_RAD, LOD3_RAD do
			local r = math.max(math.abs(dbi), math.abs(dbj))
			local k = key(cbi + dbi, cbj + dbj)
			local bc = blocks[k]
			local thr = if bc and bc.Level == 5 then LOD3_IN - 0.6 else LOD3_IN
			local far = math.sqrt(r * r + altB * altB) >= thr
			blockFar[k] = far
			if far then
				if not bc then
					bc = { I = cbi + dbi, J = cbj + dbj, Level = -1, Folder = nil, Want = 5 }
					blocks[k] = bc
				end
				if bc.Level ~= 5 then
					table.insert(todo, { C = bc, W = 5, D = (dbi * dbi + dbj * dbj) * 16, B = true })
				end
			end
		end
	end
	-- 2. chunk cells in the near blocks
	local pending: { [string]: boolean } = {}
	for di = -CH_SCAN, CH_SCAN do
		for dj = -CH_SCAN, CH_SCAN do
			local i, j = ci + di, cj + dj
			local bk = key(i // 4, j // 4)
			if blockFar[bk] ~= false then
				continue
			end
			local ring = math.max(math.abs(di), math.abs(dj))
			local want
			if voxOn and ring <= TREE_RAD then
				want = 0
			else
				want = farLevel(math.sqrt(ring * ring + altC * altC))
				if want == 0 then
					want = 1
				elseif want < 0 then
					want = 3 -- past the old outer ring but not yet in a far block
				end
			end
			local k = key(i, j)
			local fc = farCells[k]
			if want == 0 then
				local ch = chunks[k]
				local built = ch ~= nil and ch.Built
				if fc and fc.Folder then
					if built then
						-- full detail here: drop the stand-ins once the chunk's own trees exist
						table.insert(treeKill, fc.Folder)
						fc.Folder = nil
						fc.Level = 0
					else
						farMore = true
						pending[bk] = true
					end
				elseif built or (ch and ch.Trees) then
					if fc then
						fc.Level = 0
					end
				else
					-- low-detail stand-ins until the chunk's own trees are built
					farMore = true
					pending[bk] = true
					if not fc then
						fc = { I = i, J = j, Level = -1, Folder = nil, Want = 1 }
						farCells[k] = fc
					end
					if fc.Level ~= 1 then
						table.insert(todo, { C = fc, W = 1, D = di * di + dj * dj - 0.5, Stand = true })
					end
				end
			else
				if not fc then
					fc = { I = i, J = j, Level = -1, Folder = nil, Want = want }
					farCells[k] = fc
				end
				if fc.Level ~= want then
					table.insert(todo, { C = fc, W = want, D = di * di + dj * dj })
					pending[bk] = true
				end
			end
		end
	end
	-- 3. hand-overs and cells / blocks now out of range
	for k, fc in pairs(farCells) do
		local far = blockFar[key(fc.I // 4, fc.J // 4)]
		if far == nil then
			killCell(k) -- past every ring
		elseif far then
			local bc = blocks[key(fc.I // 4, fc.J // 4)]
			if not fc.Folder or (bc and bc.Level == 5) then
				killCell(k)
			else
				farMore = true -- keep until the stands over it are built
			end
		elseif math.max(math.abs(fc.I - ci), math.abs(fc.J - cj)) > CH_SCAN then
			killCell(k)
		end
	end
	for k, bc in pairs(blocks) do
		local far = blockFar[k]
		if far == nil or (far == false and not pending[k]) then
			if bc.Folder then
				table.insert(treeKill, bc.Folder)
			end
			blocks[k] = nil
		elseif far == false then
			farMore = true -- near again: keep the stands until the chunk cells under it are in
		end
	end
	if #todo == 0 then
		return
	end
	table.sort(todo, function(x, y)
		return x.D < y.D
	end)
	local t0 = os.clock()
	for _, item in ipairs(todo) do
		local fc = item.C
		local ok, res
		if item.B then
			ok, res = pcall(buildBlock, body, fc)
		else
			ok, res = pcall(buildFar, body, fc, item.W)
		end
		if fc.Folder then
			table.insert(treeKill, fc.Folder)
			fc.Folder = nil
		end
		if ok and res then
			registerScaled(res, (workspace.CurrentCamera :: Camera).CFrame.Position)
			-- perf: trees past ~900 studs (LOD2, thinned rings, stands) cast no shadows: at that range
			-- their shadows are sub-pixel but each part still costs a shadow-map draw
			if item.B or (item.W or 1) >= 2 then
				for _, d in ipairs(res:GetDescendants()) do
					if d:IsA("BasePart") then
						d.CastShadow = false
					end
				end
			end
			res.Parent = farRoot
			fc.Folder = res
			if not item.B and not item.Stand then
				-- a chunk just outside the full-detail ring keeps its trees for hysteresis; once the
				-- low-detail copies are in, drop them (both at once drew every tree twice, overlapping)
				local ch = chunks[key(fc.I, fc.J)]
				if ch and ch.Trees then
					table.insert(treeKill, ch.Trees)
					ch.Trees = nil
				end
			end
		elseif not ok then
			warn("[VoxelTerrain] far forest: " .. tostring(res))
		end
		fc.Level = item.W
		if item.B then
			farMore = true -- next pass drops the chunk cells this block now covers
		end
		if os.clock() - t0 > budget then
			farMore = true
			break
		end
	end
end

local function clearFar()
	for _, fc in pairs(farCells) do
		if fc.Folder then
			table.insert(treeKill, fc.Folder)
		end
	end
	for _, bc in pairs(blocks) do
		if bc.Folder then
			table.insert(treeKill, bc.Folder)
		end
	end
	table.clear(farCells)
	table.clear(blocks)
	farScanKey, farMore = nil, true
end

-- Boulders (terrain balls, half buried)
local function placeBoulders(body: any, chunk: Chunk, cols: { { Column } }, centre: Vector3)
	local rng = Random.new(math.floor(hash2(chunk.I + 0.5, chunk.J - 0.5, (body.Seed or 17) * 0.91) * 1e6))
	local pal = paletteFor(body.Archetype or "Terrestrial")
	local rocky = 0
	for a = 2, CELLS + 1, 3 do
		for b = 2, CELLS + 1, 3 do
			local c = cols[a][b]
			if not c.Ocean and (c.Slope < 0.86 or c.Biome == "Rock" or c.Biome == "Highland" or pal ~= "Terrestrial") then
				rocky += 1
			end
		end
	end
	local n = math.floor(rocky / 36 * 5 + rng:NextNumber() * 1.6)
	if floraReady then
		-- the mesh rocks carry most of the detail now
		n = math.floor(n * 0.5)
	end
	refreshStructureFilter()
	for _ = 1, n do
		local a = rng:NextInteger(4, CELLS - 1)
		local b = rng:NextInteger(4, CELLS - 1)
		local c = cols[a][b]
		if not c.Ocean and c.Biome ~= "Beach" and c.Biome ~= "Snow" and not nearPOI(body, c.Dir) then
			local r = 2.2 + rng:NextNumber() ^ 2 * 5.5
			if nearStructure(centre + c.Rel, r + 6) then
				continue
			end
			local mat = if pal == "Volcanic" then Mat.Basalt elseif rng:NextNumber() < 0.35 then Mat.Slate else Mat.Rock
			local up = c.Dir
			local p = centre + c.Rel - up * (r * 0.35)
			terrain:FillBall(p, r, mat)
			local side = up:Cross(Vector3.new(rng:NextNumber() - 0.5, rng:NextNumber() - 0.5, rng:NextNumber() - 0.5))
			if side.Magnitude > 1e-3 then
				terrain:FillBall(p + side.Unit * r * 0.7 - up * r * 0.15, r * 0.7, mat)
			end
		end
	end
end

-- Chunk write ------------------------------------------------------------------------------------

local function writeChunk(body: any, chunk: Chunk)
	local bodyCF = activeCF :: CFrame
	local centre = bodyCF.Position
	local cols = sampleChunk(body, bodyCF, centre, chunk.I, chunk.J, chunk.Edge)
	local arch = body.Archetype or "Terrestrial"
	local seed = (body.Seed or 17) * 0.173
	local cA = comp(centre, axisA)
	-- vertical extent (heights relative to centre along the axis)
	local hMin, hMax = math.huge, -math.huge
	for a = 2, CELLS + 1 do
		for b = 2, CELLS + 1 do
			local c = cols[a][b]
			hMin = math.min(hMin, c.Top)
			hMax = math.max(hMax, c.Top, c.Water or -math.huge)
		end
	end
	hMin -= SUB_DEPTH + 6
	hMax += 14 -- room for boulders
	local wLo, wHi
	if axisSign > 0 then
		wLo, wHi = cA + hMin, cA + hMax
	else
		wLo, wHi = cA - hMax, cA - hMin
	end
	wLo = math.floor(wLo / VOX) * VOX
	wHi = math.ceil(wHi / VOX) * VOX
	local nV = math.max((wHi - wLo) // VOX, 1)
	local lo1, lo2 = chunk.I * CHUNK, chunk.J * CHUNK
	local minV = fromAxes(lo1, lo2, wLo)
	local maxV = fromAxes(lo1 + CHUNK, lo2 + CHUNK, wHi)
	local region = Region3.new(minV, maxV):ExpandToGrid(VOX)
	local size = region.Size / VOX
	local nx, ny, nz = math.round(size.X), math.round(size.Y), math.round(size.Z)
	local mats = table.create(nx)
	local occ = table.create(nx)
	for x = 1, nx do
		local mx = table.create(ny)
		local ox = table.create(ny)
		for y = 1, ny do
			mx[y] = table.create(nz, Mat.Air)
			ox[y] = table.create(nz, 0)
		end
		mats[x] = mx
		occ[x] = ox
	end
	for a = 1, CELLS do
		local w1 = lo1 + (a - 0.5) * VOX
		for b = 1, CELLS do
			local w2 = lo2 + (b - 0.5) * VOX
			local c = cols[a + 1][b + 1]
			local surf, sub = surfaceMaterial(arch, c, w1, w2, seed)
			local top, water = c.Top, c.Water
			-- occupancy from the distance to the sloped surface (not the vertical distance), so steep
			-- faces get smooth partial voxels instead of 4-stud stair steps
			local occK = math.max(c.Slope, 0.3)
			for k = 1, nV do
				local wA = wLo + (k - 0.5) * VOX
				local hv = axisSign * (wA - cA)
				local fill = math.clamp((top - hv) * occK / VOX + 0.5, 0, 1)
				local m, o = Mat.Air, 0
				if fill > 0 then
					m = if top - hv > SUB_DEPTH then sub else surf
					o = fill
				end
				if water and fill < 0.5 then
					local wf = math.clamp((water - hv) / VOX + 0.5, 0, 1)
					if wf > 0 then
						m, o = Mat.Water, wf
					end
				end
				if o > 0 then
					local x, y, z
					if axisA == 1 then
						x, y, z = k, a, b
					elseif axisA == 2 then
						x, y, z = a, k, b
					else
						x, y, z = a, b, k
					end
					if x <= nx and y <= ny and z <= nz then
						mats[x][y][z] = m
						occ[x][y][z] = o
					end
				end
			end
		end
	end
	terrain:WriteVoxels(region, VOX, mats, occ)
	chunk.Region = region
	placeBoulders(body, chunk, cols, centre)
	local ring = math.max(math.abs(chunk.I - (centreI :: number)), math.abs(chunk.J - (centreJ :: number)))
	if ring <= TREE_RAD then
		if floraReady then
			buildFlora(body, chunk, cols, centre)
		else
			buildTrees(body, chunk, cols, centre)
		end
	elseif chunk.Trees then
		chunk.Trees:Destroy()
		chunk.Trees = nil
	end
	chunk.Built = true
end

-- Teardown queue: removing ~9k tree parts and every chunk's voxels in one frame froze the game for
-- ~0.4 s when climbing out of the active band. Work is spread over frames under a small budget.
local regionKill: { Region3 } = {}
local needFinalClear = false
local CLEAR_BUDGET = 0.0025

local function processTeardown()
	if #treeKill == 0 and #regionKill == 0 and not needFinalClear then
		return
	end
	local t0 = os.clock()
	while #treeKill > 0 do
		local f = table.remove(treeKill) :: Instance
		f:Destroy()
		if os.clock() - t0 > CLEAR_BUDGET then
			return
		end
	end
	while #regionKill > 0 do
		local r = table.remove(regionKill) :: Region3
		pcall(function()
			terrain:FillRegion(r, VOX, Mat.Air)
		end)
		if os.clock() - t0 > CLEAR_BUDGET then
			return
		end
	end
	if needFinalClear and not voxOn then
		-- catch boulder voxels that poke past a chunk's region (cheap once the terrain is nearly empty)
		needFinalClear = false
		pcall(function()
			terrain:Clear()
		end)
	end
end

local function clearChunk(chunk: Chunk)
	if chunk.Region then
		pcall(function()
			terrain:FillRegion(chunk.Region :: Region3, VOX, Mat.Air)
		end)
		chunk.Region = nil
	end
	if chunk.Trees then
		table.insert(treeKill, chunk.Trees)
		chunk.Trees = nil
	end
end

local function deactivate()
	if not active and next(chunks) == nil then
		return
	end
	generation += 1
	clearFar()
	for _, ch in pairs(chunks) do
		if ch.Trees then
			table.insert(treeKill, ch.Trees)
			ch.Trees = nil
		end
		if ch.Region then
			table.insert(regionKill, ch.Region)
			ch.Region = nil
		end
	end
	table.clear(chunks)
	needFinalClear = true
	if active then
		pcall(function()
			workspace.GlobalWind = Vector3.zero
		end)
	end
	active = false
	voxOn = false
	activeBody = nil
	activeCF = nil
	centreI, centreJ = nil, nil
	stats.Loaded, stats.Pending = 0, 0
	if propStreamer and propStreamer.SetSuppressed then
		propStreamer.SetSuppressed(false)
	end
end

-- Climbing past CLEAR_ALT: clear the voxel ground and the full-detail trees, keep the distant forest
-- (stepFar re-levels it for the height). Spread over frames by the teardown queue.
local function dropVoxels()
	if not voxOn then
		return
	end
	generation += 1
	for _, ch in pairs(chunks) do
		if ch.Trees then
			table.insert(treeKill, ch.Trees)
			ch.Trees = nil
		end
		if ch.Region then
			table.insert(regionKill, ch.Region)
			ch.Region = nil
		end
	end
	table.clear(chunks)
	needFinalClear = true
	voxOn = false
	stats.Loaded, stats.Pending = 0, 0
end

local function isLandable(body: any): boolean
	if type(body) ~= "table" or body.Kind == "Star" or body.IsStation == true then
		return false
	end
	if body.IsSpherical == false or body.IsLandable == false then
		return false
	end
	if body.Archetype == "GasGiant" or body.Archetype == "IceGiant" then
		return false
	end
	return typeof(body.Center) == "Vector3" and (body.Radius or 0) > 0
end

local function nearestBody(pos: Vector3): (any?, number)
	local best, bestD = nil, math.huge
	for _, body in pairs((registry and (registry.Bodies or registry.Planets)) or {}) do
		if isLandable(body) then
			local d = (pos - body.Center).Magnitude - body.Radius
			if d < bestD then
				best, bestD = body, d
			end
		end
	end
	return best, bestD
end

local function sameCF(a: CFrame, b: CFrame): boolean
	if (a.Position - b.Position).Magnitude > 0.02 then
		return false
	end
	return (a.LookVector - b.LookVector).Magnitude < 1e-5 and (a.UpVector - b.UpVector).Magnitude < 1e-5
end

local function chooseAxis(up: Vector3): (number, number)
	local ax, ay, az = math.abs(up.X), math.abs(up.Y), math.abs(up.Z)
	local a = if ay >= ax and ay >= az then 2 elseif ax >= az then 1 else 3
	return a, if comp(up, a) >= 0 then 1 else -1
end

local function setAxis(a: number, s: number)
	axisA, axisSign = a, s
	if a == 1 then
		axisH1, axisH2 = 2, 3
	elseif a == 2 then
		axisH1, axisH2 = 1, 3
	else
		axisH1, axisH2 = 1, 2
	end
end

-- Fast flyovers: voxels written ahead of a ship at hundreds of studs/s are gone again a second later
-- and only cost frame time (the mesh terrain is already there); build only when moving slowly.
local FAST_SPEED = 350
-- ships that landed after their chunk was built: rebuild those chunks so the trees and rocks under
-- the hull are left out (buildFlora already skips anything near PlayerShips)
local SHIP_CLEAR_R = 34
local lastShipScan = 0
local shipLandedAt: { [Instance]: Vector3 } = setmetatable({}, { __mode = "k" }) :: any
local lastStepPos: Vector3? = nil
local lastStepClock = 0

local function step()
	if not registry or not PM then
		return
	end
	processTeardown()
	if Flora and not floraReady and Flora.Ready then
		-- the 3D models finished building: redo the chunks that got the simple fallback trees
		floraReady = true
		for _, ch in pairs(chunks) do
			ch.Built = false
		end
	end
	local cam = workspace.CurrentCamera
	if not enabled or not cam then
		deactivate()
		return
	end
	local camPos = cam.CFrame.Position
	local body, rough = nearestBody(camPos)
	if not body or rough > FOREST_ALT + (body.MaxElevation or 0) then
		deactivate()
		return
	end
	local bodyCF = bodyCFOf(body)
	local now = os.clock()
	if not lastSeenCF or not sameCF(lastSeenCF, bodyCF) then
		lastSeenCF = bodyCF
		stableSince = now
		if active then
			deactivate() -- the body moved or turned in the world: voxels would no longer match
		end
		return
	end
	if now - stableSince < STABLE_TIME then
		return
	end
	local rel = camPos - bodyCF.Position
	local up = rel.Unit
	local surfR = PM.SampleSurface(body, bodyCF:VectorToObjectSpace(up), false)
	local alt = rel.Magnitude - surfR
	if alt > FOREST_ALT then
		deactivate()
		return
	end
	-- voxel ground (and full-detail trees) only low down; the distant forest stays up to FOREST_ALT
	local wantVox = if voxOn then alt <= CLEAR_ALT else alt <= ACTIVE_ALT
	if voxOn and not wantVox then
		dropVoxels()
	end
	local camSpeed = 0
	if lastStepPos and now > lastStepClock then
		camSpeed = (camPos - (lastStepPos :: Vector3)).Magnitude / (now - lastStepClock)
	end
	lastStepPos, lastStepClock = camPos, now
	local tooFast = camSpeed > FAST_SPEED
	if tooFast and (not active or activeBody ~= body) then
		return
	end
	-- grid axis, with hysteresis so walking across a cube-face diagonal does not thrash
	local a, s = chooseAxis(up)
	if active and activeBody == body then
		if a ~= axisA and math.abs(comp(up, a)) > math.abs(comp(up, axisA)) + 0.12 then
			deactivate()
			return
		end
	end
	if not active or activeBody ~= body then
		deactivate()
		-- pending air fills would erase the new chunks: finish them now (rare: re-entering the band)
		if #regionKill > 0 or needFinalClear then
			table.clear(regionKill)
			needFinalClear = false
			pcall(function()
				terrain:Clear()
			end)
		end
		active = true
		activeBody = body
		activeCF = bodyCF
		setAxis(a, s)
		applyPalette(body)
		-- a light breeze along the ground makes the grass blades sway
		local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
		local breeze = (ref:Cross(up).Unit * 0.8 + up:Cross(ref:Cross(up)).Unit * 0.6).Unit * 4
		pcall(function()
			workspace.GlobalWind = breeze
		end)
		-- for tools and tests: which body the voxels belong to, and its world placement
		terrain:SetAttribute("VoxelBodyId", body.Id)
		terrain:SetAttribute("VoxelBodyCF", bodyCF)
		if propStreamer and propStreamer.SetSuppressed then
			propStreamer.SetSuppressed(true)
		end
	end
	if wantVox and not voxOn then
		-- (re)entering the voxel band: finish pending air fills first, they would erase the new chunks
		if #regionKill > 0 or needFinalClear then
			table.clear(regionKill)
			needFinalClear = false
			pcall(function()
				terrain:Clear()
			end)
		end
		voxOn = true
	end
	local ci = math.floor(comp(camPos, axisH1) / CHUNK)
	local cj = math.floor(comp(camPos, axisH2) / CHUNK)
	if ci ~= centreI or cj ~= centreJ then
		centreI, centreJ = ci, cj
		for k, ch in pairs(chunks) do
			local ring = math.max(math.abs(ch.I - ci), math.abs(ch.J - cj))
			if ring > RAD then
				clearChunk(ch)
				chunks[k] = nil
			else
				local edge = ring == RAD
				if edge ~= ch.Edge then
					ch.Edge = edge
					ch.Built = false
				elseif ring <= TREE_RAD and not ch.Trees then
					ch.Built = false
				elseif ring > TREE_RAD + 1 and ch.Trees then
					table.insert(treeKill, ch.Trees)
					ch.Trees = nil
				end
			end
		end
	end
	if now - lastShipScan > 0.75 then
		lastShipScan = now
		local ships = workspace:FindFirstChild("PlayerShips")
		if ships then
			for _, sm in ipairs(ships:GetChildren()) do
				local root = if sm:IsA("Model") then (sm.PrimaryPart or sm:FindFirstChild("HullRoot")) else nil
				if root and root:IsA("BasePart") and sm:GetAttribute("ShipState") == "Landed" then
					local p = root.Position
					local last = shipLandedAt[sm]
					if not last or (last - p).Magnitude > 4 then
						shipLandedAt[sm] = p
						local w1, w2 = comp(p, axisH1), comp(p, axisH2)
						for i = math.floor((w1 - SHIP_CLEAR_R) / CHUNK), math.floor((w1 + SHIP_CLEAR_R) / CHUNK) do
							for j = math.floor((w2 - SHIP_CLEAR_R) / CHUNK), math.floor((w2 + SHIP_CLEAR_R) / CHUNK) do
								local ch = chunks[key(i, j)]
								if ch and ch.Built and ch.Trees then
									ch.Built = false
								end
							end
						end
					end
				else
					shipLandedAt[sm] = nil
				end
			end
		end
	end
	if tooFast or not voxOn then
		-- flying fast, or above the voxel band: only the distant forest is kept up to date
		stats.Pending = 0
		pcall(stepFar, body, FAR_BUDGET, alt)
		return
	end
	-- build queue: nearest rings first
	local todo = {}
	for di = -RAD, RAD do
		for dj = -RAD, RAD do
			local i, j = ci + di, cj + dj
			local k = key(i, j)
			local ch = chunks[k]
			local ring = math.max(math.abs(di), math.abs(dj))
			if not ch then
				ch = { I = i, J = j, Edge = ring == RAD, Region = nil, Trees = nil, Built = false }
				chunks[k] = ch
			end
			if not ch.Built then
				table.insert(todo, { Ch = ch, D = di * di + dj * dj })
			end
		end
	end
	table.sort(todo, function(x, y)
		return x.D < y.D
	end)
	stats.Pending = #todo
	local gen = generation
	local t0 = os.clock()
	-- distant forests: a little each frame while the ground loads, more once it is done
	pcall(stepFar, body, if #todo == 0 then FAR_BUDGET else 0.0008, alt)
	for _, item in ipairs(todo) do
		if generation ~= gen or not active then
			return
		end
		local ch = item.Ch
		if ch.Region then
			pcall(function()
				terrain:FillRegion(ch.Region :: Region3, VOX, Mat.Air)
			end)
		end
		local ok, err = pcall(writeChunk, body, ch)
		if not ok then
			warn("[VoxelTerrain] " .. tostring(err))
			ch.Built = true
		end
		stats.Pending -= 1
		if os.clock() - t0 > FRAME_BUDGET then
			break
		end
	end
	local n = 0
	for _, ch in pairs(chunks) do
		if ch.Built then
			n += 1
		end
	end
	stats.Loaded = n
end

-- Public API (kept compatible with the old shim) ------------------------------------------------

function SphericalVoxelTerrainStreamer.Init(deps: { [string]: any }?)
	local d = deps or {}
	registry = d.PlanetRegistry
	PM = d.SphericalPlanetMath
	local shared = game:GetService("ReplicatedStorage"):FindFirstChild("Shared")
	if not registry and shared then
		registry = require(shared:WaitForChild("PlanetRegistry") :: ModuleScript)
	end
	if not PM and shared then
		PM = require(shared:WaitForChild("SphericalPlanetMath") :: ModuleScript)
	end
	local floraMod = script.Parent:FindFirstChild("FloraLibrary")
	if floraMod and floraMod:IsA("ModuleScript") then
		local okF, mod = pcall(require, floraMod)
		if okF and mod then
			Flora = mod
			pcall(mod.Init)
		end
	end
	local ssMod = script.Parent:FindFirstChild("ScaledSpace")
	if ssMod and ssMod:IsA("ModuleScript") then
		local okS, mod = pcall(require, ssMod)
		if okS then
			SS = mod
		end
	end
	local propMod = script.Parent:FindFirstChild("SurfacePropStreamer")
	if propMod and propMod:IsA("ModuleScript") then
		local okP, mod = pcall(require, propMod)
		if okP then
			propStreamer = mod
		end
	end
	pcall(function()
		terrain:Clear()
	end)
	local old = workspace:FindFirstChild("ClientForest")
	if old then
		old:Destroy()
	end
	local f = Instance.new("Folder")
	f.Name = "ClientForest"
	f.Parent = workspace
	treeRoot = f
	local far = Instance.new("Folder")
	far.Name = "FarForest"
	far.Parent = f
	farRoot = far
	if registry and registry.SystemRegenerated and registry.SystemRegenerated.Event then
		registry.SystemRegenerated.Event:Connect(function()
			deactivate()
		end)
	end
	-- Test probe: samples the live body data (tools run in a separate VM with their own registry)
	local probe = Instance.new("BindableFunction")
	probe.Name = "VoxelProbe"
	probe.OnInvoke = function(bodyId: string, dirLocal: Vector3)
		local b = registry.GetBody and registry.GetBody(bodyId)
		if not b then
			return nil
		end
		local r, _, oc, raw, bi = PM.SampleSurface(b, dirLocal, false)
		return r, oc, raw, bi, bodyCFOf(b)
	end
	probe.Parent = treeRoot
	-- The far trees are copies scaled about the camera, like the far terrain tiles: place them in the
	-- same render step as the tiles (Camera + 2, after every camera script) instead of on Heartbeat,
	-- where they used the previous frame's camera and drifted off the ground while flying.
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep("VoxelFarScaledStep", Enum.RenderPriority.Camera.Value + 2, function()
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		local ok, err = pcall(stepScaled)
		if not ok then
			warn("[VoxelTerrain] scaled step: " .. tostring(err))
		end
	end)
	task.spawn(function()
		while true do
			RunService.Heartbeat:Wait()
			if lightingSvc:GetAttribute("GalaxyMapOpen") then
				task.wait(0.15)
				continue
			end
			local ok, err = pcall(step)
			if not ok then
				warn("[VoxelTerrain] " .. tostring(err))
				task.wait(1)
			end
		end
	end)
end

function SphericalVoxelTerrainStreamer.SetEnabled(on: boolean)
	enabled = on
	if not on then
		deactivate()
	end
end

function SphericalVoxelTerrainStreamer.IsEnabled(): boolean
	return enabled
end

function SphericalVoxelTerrainStreamer.ClearAll()
	deactivate()
end

function SphericalVoxelTerrainStreamer.ForceRebuild()
	deactivate()
end

function SphericalVoxelTerrainStreamer.IsActive(): boolean
	return active
end

function SphericalVoxelTerrainStreamer.GetStats(): { LoadedChunks: number, PendingQueue: number }
	return {
		LoadedChunks = stats.Loaded,
		PendingQueue = if active then stats.Pending else 0,
	}
end

function SphericalVoxelTerrainStreamer.PreloadAround(_worldPos: Vector3, onProgress: ((number, string) -> ())?)
	if onProgress then
		onProgress(1.0, "Ground terrain streams in around you")
	end
end

return SphericalVoxelTerrainStreamer

