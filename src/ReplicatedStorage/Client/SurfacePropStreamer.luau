--!strict
-- SurfacePropStreamer.luau
-- Planet-local biome & archetype surface prop streamer for ANY landable orbiting planet or moon.
-- Generates trees/flora, desert mesas, volcanic lava vents & basalt spires, cryogenic crystal ice,
-- crater boulders, sulfur fumaroles, and hydrocarbon rocks in planet-local cube-face cells,
-- then transforms them rigidly with body.WorldCF every frame via BulkMoveTo.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local SurfacePropStreamer = {}

local RENDER_BIND_NAME = "SurfacePropStreamerSync"
local MAX_ALTITUDE = 820
local REBUILD_DIST = 26
local POOL_COUNT = 121 -- 11x11 cells on moons (30-stud cells); planets use the inner 7x7
local MOON_CELL = 30
local MOON_GRID_HALF = 5
-- Airless and hazy moons get dense, ground-tinted rock fields instead of the old ornament props
local MOON_ARCH: { [string]: boolean } = {
	Barren = true,
	CrateredRocky = true,
	CapturedIrregular = true,
	VolcanicSulfur = true,
	CryovolcanicIcy = true,
	Cryogenic = true,
	HazyAtmospheric = true,
}
local PARK_CF = CFrame.new(0, -46000, 0)
local PI_OVER_4 = math.pi * 0.25

type PropSlot = {
	Trunk: Part,
	Top: Part,
	Active: boolean,
	LocalTrunkCF: CFrame,
	LocalTopCF: CFrame,
}

local planetRegistry: any = nil
local planetMath: any = nil
local propFolder: Folder? = nil
local pool: { PropSlot } = {}
local bulkParts: { BasePart } = {}
local bulkCFs: { CFrame } = {}

local activeBody: any = nil
local activeBodyId: string? = nil
local lastLocalAnchorPos: Vector3? = nil
local isParked = true
local isEnabled = true
local isSuppressed = false -- set by SphericalVoxelTerrainStreamer while its forests are shown
local initialized = false

local function hash3(x: number, y: number, z: number): number
	local h = math.sin(x * 127.1 + y * 311.7 + z * 74.7) * 43758.5453
	return h - math.floor(h)
end

local function getBodyWorldCF(body: any): CFrame
	if typeof(body.WorldCF) == "CFrame" then
		return body.WorldCF
	end
	if typeof(body.Center) == "Vector3" then
		return CFrame.new(body.Center)
	end
	return CFrame.identity
end

local function isLandableSphericalBody(body: any): boolean
	if type(body) ~= "table" then
		return false
	end
	if body.Kind == "Star" or body.IsStation == true then
		return false
	end
	if body.IsSpherical == false or body.IsLandable == false then
		return false
	end
	return typeof(body.Center) == "Vector3" and (body.Radius or 0) > 0
end

local function findNearestLandableBody(pos: Vector3): (any?, number)
	if not planetRegistry then
		return nil, math.huge
	end
	local bodies = planetRegistry.Bodies or planetRegistry.Planets or {}
	local bestBody: any = nil
	local bestSurfDist = math.huge
	for _, body in pairs(bodies) do
		if isLandableSphericalBody(body) then
			local surfDist = (pos - body.Center).Magnitude - (body.Radius or 0)
			if surfDist < bestSurfDist then
				bestSurfDist = surfDist
				bestBody = body
			end
		end
	end
	return bestBody, bestSurfDist
end

local function parkAll()
	if isParked or #pool == 0 then
		return
	end
	local idx = 1
	for _, slot in ipairs(pool) do
		slot.Active = false
		bulkParts[idx] = slot.Trunk
		bulkCFs[idx] = PARK_CF
		idx += 1
		bulkParts[idx] = slot.Top
		bulkCFs[idx] = PARK_CF
		idx += 1
	end
	workspace:BulkMoveTo(bulkParts, bulkCFs, Enum.BulkMoveMode.FireCFrameChanged)
	isParked = true
	activeBody = nil
	activeBodyId = nil
	lastLocalAnchorPos = nil
end

local function applyWorldTransform(body: any)
	if isParked or #pool == 0 then
		return
	end
	local bodyCF = getBodyWorldCF(body)
	local idx = 1
	for _, slot in ipairs(pool) do
		if slot.Active then
			bulkParts[idx] = slot.Trunk
			bulkCFs[idx] = bodyCF * slot.LocalTrunkCF
			idx += 1
			bulkParts[idx] = slot.Top
			bulkCFs[idx] = bodyCF * slot.LocalTopCF
			idx += 1
		else
			bulkParts[idx] = slot.Trunk
			bulkCFs[idx] = PARK_CF
			idx += 1
			bulkParts[idx] = slot.Top
			bulkCFs[idx] = PARK_CF
			idx += 1
		end
	end
	workspace:BulkMoveTo(bulkParts, bulkCFs, Enum.BulkMoveMode.FireCFrameChanged)
end

-- Project any planet-local unit direction onto its dominant cube face (1..6) and equal-angle (u, v) in [-1, 1]
local function unitDirToFaceUV(dir: Vector3): (number, number, number)
	local ax, ay, az = math.abs(dir.X), math.abs(dir.Y), math.abs(dir.Z)
	local faceIdx = 1
	if ay >= ax and ay >= az then
		faceIdx = if dir.Y >= 0 then 1 else 2
	elseif ax >= ay and ax >= az then
		faceIdx = if dir.X >= 0 then 3 else 4
	else
		faceIdx = if dir.Z >= 0 then 5 else 6
	end
	local face = planetMath.Faces[faceIdx]
	local dN = math.max(1e-4, dir:Dot(face.Normal))
	local tu = dir:Dot(face.Right) / dN
	local tv = dir:Dot(face.Up) / dN
	local u = math.clamp(math.atan(tu) / PI_OVER_4, -1, 1)
	local v = math.clamp(math.atan(tv) / PI_OVER_4, -1, 1)
	return faceIdx, u, v
end

local function shadeCol(c: Color3, k: number): Color3
	return Color3.new(math.clamp(c.R * k, 0, 1), math.clamp(c.G * k, 0, 1), math.clamp(c.B * k, 0, 1))
end

-- One realistic moon rock. Returns the local CFrame (base on the ground, partly buried).
local function styleMoonRock(
	part: Part,
	archetype: string,
	groundCol: Color3,
	baseCF: CFrame,
	size: number,
	ha: number,
	hb: number,
	hc: number
): CFrame
	part.Transparency = 0
	local tilt = 0.55
	local sink = 0.28
	if archetype == "VolcanicSulfur" then
		-- Io: dark silicate lava blocks and slabs; some carry a pale sulfur-frost crust
		part.Shape = Enum.PartType.Block
		part.Size = Vector3.new(size * (0.9 + ha * 0.7), size * (0.4 + hb * 0.35), size * (0.8 + hc * 0.5))
		if hc > 0.72 then
			part.Material = Enum.Material.Sandstone
			part.Color = groundCol:Lerp(Color3.fromRGB(206, 190, 118), 0.45)
		else
			part.Material = Enum.Material.Basalt
			part.Color = shadeCol(groundCol, 0.42):Lerp(Color3.fromRGB(44, 38, 32), 0.45)
		end
	elseif archetype == "CryovolcanicIcy" or archetype == "Cryogenic" then
		-- Europa: broken, tilted water-ice plates and blocks, a few soft frost mounds
		if hc > 0.8 then
			part.Shape = Enum.PartType.Ball
			part.Size = Vector3.new(size * 1.6, size * 0.45, size * (1.2 + ha * 0.5))
			part.Material = Enum.Material.Snow
			part.Color = groundCol:Lerp(Color3.fromRGB(236, 240, 244), 0.5)
			sink = 0.32
			tilt = 0.15
		else
			part.Shape = Enum.PartType.Block
			part.Size = Vector3.new(size * (1.1 + ha * 0.9), size * (0.28 + hb * 0.3), size * (0.8 + hc * 0.7))
			part.Material = Enum.Material.Glacier
			part.Color = groundCol:Lerp(Color3.fromRGB(222, 232, 238), 0.25)
			tilt = 0.9
		end
	elseif archetype == "HazyAtmospheric" then
		-- Titan: rounded water-ice cobbles like the Huygens landing site, rolled by methane rivers
		part.Shape = Enum.PartType.Ball
		part.Size = Vector3.new(size * (0.9 + ha * 0.35), size * (0.55 + hb * 0.25), size * (0.85 + hc * 0.35))
		part.Material = Enum.Material.Slate
		part.Color = groundCol:Lerp(Color3.fromRGB(150, 128, 98), 0.35)
		sink = 0.2
		tilt = 0.2
	else
		-- Cratered moons: angular ejecta boulders in the ground's own colour
		part.Shape = Enum.PartType.Block
		part.Size = Vector3.new(size * (0.8 + ha * 0.5), size * (0.55 + hb * 0.4), size * (0.7 + hc * 0.5))
		part.Material = Enum.Material.Rock
		part.Color = shadeCol(groundCol, 0.78 + hb * 0.35)
	end
	part.CastShadow = size > 1.6
	return baseCF
		* CFrame.Angles(0, hb * math.pi * 2, 0)
		* CFrame.new(0, part.Size.Y * sink, 0)
		* CFrame.Angles((ha - 0.5) * tilt, 0, (hc - 0.5) * tilt)
end

local function stylePropSlot(
	slot: PropSlot,
	archetype: string,
	biomeId: string,
	baseCF: CFrame,
	h1: number,
	h2: number,
	h3: number
)
	slot.Trunk.CastShadow = true
	slot.Top.CastShadow = true
	if archetype == "Volcanic" or biomeId == "Lava" then
		-- Dark basalt spires & glowing orange-red lava vents
		local h = 9 + h2 * 13
		slot.Trunk.Shape = Enum.PartType.Block
		slot.Trunk.Size = Vector3.new(3.5 + h1 * 3.0, h, 3.5 + h3 * 3.0)
		slot.Trunk.Color = Color3.fromRGB(32, 30, 34)
		slot.Trunk.Material = Enum.Material.Basalt
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Ball
		local glowW = 3.2 + h3 * 3.4
		slot.Top.Size = Vector3.new(glowW, glowW * 0.55, glowW)
		slot.Top.Color = if h3 > 0.55 then Color3.fromRGB(255, 96, 24) else Color3.fromRGB(255, 148, 36)
		slot.Top.Material = Enum.Material.Neon
		slot.Top.Transparency = if h3 > 0.35 then 0.08 else 1

		slot.LocalTrunkCF = baseCF * CFrame.new(0, h * 0.38, 0) * CFrame.Angles((h1 - 0.5) * 0.32, 0, (h2 - 0.5) * 0.32)
		slot.LocalTopCF = baseCF * CFrame.new(0, 0.8 + h1 * 1.4, 0)
	elseif archetype == "VolcanicSulfur" then
		-- Dark caldera rock mounds + glowing yellow-lime sulfur fumaroles
		local h = 6 + h2 * 9
		slot.Trunk.Shape = Enum.PartType.Cylinder
		slot.Trunk.Size = Vector3.new(h, 4.5 + h1 * 3.5, 4.5 + h1 * 3.5)
		slot.Trunk.Color = Color3.fromRGB(78, 72, 46)
		slot.Trunk.Material = Enum.Material.Rock
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Ball
		local ventW = 3.4 + h3 * 3.2
		slot.Top.Size = Vector3.new(ventW, ventW * 0.7, ventW)
		slot.Top.Color = Color3.fromRGB(228, 242, 68)
		slot.Top.Material = Enum.Material.Neon
		slot.Top.Transparency = if h3 > 0.42 then 0.14 else 0.85

		slot.LocalTrunkCF = baseCF * CFrame.new(0, h * 0.36, 0) * CFrame.Angles(0, 0, math.rad(90))
		slot.LocalTopCF = baseCF * CFrame.new(0, h * 0.74, 0)
	elseif archetype == "Cryogenic" or archetype == "CryovolcanicIcy" or biomeId == "Snow" or biomeId == "Ice" then
		-- Crystal ice formations & frosted snow drifts (with subtle cryo-vents on CryovolcanicIcy)
		local h = 8 + h2 * 13
		slot.Trunk.Shape = Enum.PartType.Block
		slot.Trunk.Size = Vector3.new(2.8 + h1 * 2.4, h, 2.8 + h1 * 2.4)
		slot.Trunk.Color = if archetype == "CryovolcanicIcy"
			then Color3.fromRGB(142, 224, 255)
			else Color3.fromRGB(174, 232, 255)
		slot.Trunk.Material = Enum.Material.Ice
		slot.Trunk.Transparency = 0.22

		slot.Top.Shape = Enum.PartType.Ball
		if archetype == "CryovolcanicIcy" and h3 > 0.62 then
			slot.Top.Size = Vector3.new(3.2, 2.2, 3.2)
			slot.Top.Color = Color3.fromRGB(110, 242, 255)
			slot.Top.Material = Enum.Material.Neon
			slot.Top.Transparency = 0.18
			slot.LocalTopCF = baseCF * CFrame.new(0, 1.4, 0)
		else
			slot.Top.Size = Vector3.new(6.8 + h1 * 3.0, 3.4, 6.8 + h2 * 3.0)
			slot.Top.Color = Color3.fromRGB(234, 244, 252)
			slot.Top.Material = Enum.Material.Snow
			slot.Top.Transparency = 0
			slot.LocalTopCF = baseCF * CFrame.new(0, 0.9, 0)
		end
		slot.LocalTrunkCF = baseCF * CFrame.new(0, h * 0.40, 0) * CFrame.Angles((h1 - 0.5) * 0.40, 0, (h2 - 0.5) * 0.40)
	elseif archetype == "Desert" or biomeId == "Desert" then
		-- Layered sandstone mesas & wind-carved rock spires
		local h = 9 + h2 * 15
		slot.Trunk.Shape = Enum.PartType.Block
		slot.Trunk.Size = Vector3.new(4.2 + h1 * 4.0, h, 4.2 + h3 * 4.0)
		slot.Trunk.Color = Color3.fromRGB(182, 114, 72)
		slot.Trunk.Material = Enum.Material.Sandstone
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Block
		slot.Top.Size = Vector3.new(7.5 + h1 * 4.5, 2.6 + h2 * 1.8, 7.5 + h3 * 4.5)
		slot.Top.Color = Color3.fromRGB(164, 98, 62)
		slot.Top.Material = Enum.Material.Sandstone
		slot.Top.Transparency = 0

		slot.LocalTrunkCF = baseCF * CFrame.new(0, h * 0.40, 0) * CFrame.Angles((h1 - 0.5) * 0.16, 0, (h2 - 0.5) * 0.16)
		slot.LocalTopCF = baseCF * CFrame.new(0, h * 0.82, 0)
	elseif archetype == "HazyAtmospheric" then
		-- Dark organic hydrocarbon boulders & waxy amber methane ice pillars
		local h = 7 + h2 * 10
		slot.Trunk.Shape = Enum.PartType.Ball
		slot.Trunk.Size = Vector3.new(5.5 + h1 * 4.5, h * 0.65, 5.5 + h3 * 4.5)
		slot.Trunk.Color = Color3.fromRGB(78, 58, 42)
		slot.Trunk.Material = Enum.Material.Slate
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Block
		slot.Top.Size = Vector3.new(2.4 + h1 * 1.8, h * 0.9, 2.4 + h2 * 1.8)
		slot.Top.Color = Color3.fromRGB(196, 138, 68)
		slot.Top.Material = Enum.Material.SmoothPlastic
		slot.Top.Transparency = 0.18

		slot.LocalTrunkCF = baseCF * CFrame.new(0, h * 0.22, 0)
		slot.LocalTopCF = baseCF * CFrame.new(2.2, h * 0.45, 1.4) * CFrame.Angles((h1 - 0.5) * 0.3, 0, (h2 - 0.5) * 0.3)
	elseif archetype == "Barren" or archetype == "CrateredRocky" or archetype == "CapturedIrregular" then
		-- Angular regolith crater boulders & metallic ore outcrops
		local s = 4.2 + h2 * 6.5
		slot.Trunk.Shape = Enum.PartType.Block
		slot.Trunk.Size = Vector3.new(s, s * (0.55 + h1 * 0.35), s * (0.75 + h3 * 0.4))
		slot.Trunk.Color = Color3.fromRGB(118, 120, 124)
		slot.Trunk.Material = Enum.Material.Rock
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Ball
		slot.Top.Size = Vector3.new(s * 0.55, s * 0.42, s * 0.5)
		slot.Top.Color = Color3.fromRGB(92, 96, 102)
		slot.Top.Material = Enum.Material.Slate
		slot.Top.Transparency = if h3 > 0.45 then 0 else 1

		slot.LocalTrunkCF = baseCF * CFrame.new(0, s * 0.24, 0) * CFrame.Angles((h1 - 0.5) * 0.4, h2 * math.pi, (h3 - 0.5) * 0.4)
		slot.LocalTopCF = baseCF * CFrame.new(s * 0.48, s * 0.16, s * 0.22)
	elseif (archetype == "Terrestrial" or archetype == "SuperEarth")
		and (biomeId == "Forest" or biomeId == "Meadow" or biomeId == "Grass")
	then
		-- Lush planetary trees & alien SuperEarth flora
		local h = 11 + h2 * 12
		local trunkR = 1.4 + h1 * 1.1
		slot.Trunk.Shape = Enum.PartType.Cylinder
		slot.Trunk.Size = Vector3.new(h, trunkR, trunkR)
		slot.Trunk.Color = if archetype == "SuperEarth"
			then Color3.fromRGB(72, 54, 62)
			else Color3.fromRGB(84, 62, 48)
		slot.Trunk.Material = Enum.Material.Wood
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Ball
		local canopyW = 9 + h3 * 8.5
		slot.Top.Size = Vector3.new(canopyW, canopyW * 0.65, canopyW)
		if archetype == "SuperEarth" then
			slot.Top.Color = if h3 > 0.62 then Color3.fromRGB(216, 134, 64) else Color3.fromRGB(42, 156, 142)
		else
			slot.Top.Color = if biomeId == "Forest"
				then Color3.fromRGB(36, 114, 64)
				elseif h3 > 0.72 then Color3.fromRGB(218, 148, 68)
				else Color3.fromRGB(64, 152, 84)
		end
		slot.Top.Material = Enum.Material.LeafyGrass
		slot.Top.Transparency = 0

		slot.LocalTrunkCF = baseCF * CFrame.new(0, h * 0.45, 0) * CFrame.Angles(0, 0, math.rad(90))
		slot.LocalTopCF = baseCF * CFrame.new(0, h * 0.90, 0)
	elseif archetype == "Oceanic" then
		-- Coastal basalt stacks + glowing bioluminescent shore crystals
		local h = 7 + h2 * 10
		slot.Trunk.Shape = Enum.PartType.Block
		slot.Trunk.Size = Vector3.new(4.2 + h1 * 2.8, h, 4.2 + h3 * 2.8)
		slot.Trunk.Color = Color3.fromRGB(66, 78, 84)
		slot.Trunk.Material = Enum.Material.Basalt
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Ball
		slot.Top.Size = Vector3.new(2.4, 2.4, 2.4)
		slot.Top.Color = Color3.fromRGB(58, 236, 212)
		slot.Top.Material = Enum.Material.Neon
		slot.Top.Transparency = if h3 > 0.52 then 0.12 else 1

		slot.LocalTrunkCF = baseCF * CFrame.new(0, h * 0.36, 0) * CFrame.Angles((h1 - 0.5) * 0.25, 0, (h2 - 0.5) * 0.25)
		slot.LocalTopCF = baseCF * CFrame.new(2.4, 1.4, 0)
	else
		-- Highland boulders + occasional glowing mineral crystal
		local s = 4.6 + h2 * 5.8
		slot.Trunk.Shape = Enum.PartType.Ball
		slot.Trunk.Size = Vector3.new(s, s * 0.65, s * 0.9)
		slot.Trunk.Color = Color3.fromRGB(98, 102, 104)
		slot.Trunk.Material = Enum.Material.Rock
		slot.Trunk.Transparency = 0

		slot.Top.Shape = Enum.PartType.Ball
		slot.Top.Size = Vector3.new(1.8, 1.8, 1.8)
		slot.Top.Color = Color3.fromRGB(82, 245, 205)
		slot.Top.Material = Enum.Material.Neon
		slot.Top.Transparency = if h3 > 0.65 then 0.12 else 1

		slot.LocalTrunkCF = baseCF * CFrame.new(0, s * 0.22, 0)
		slot.LocalTopCF = baseCF * CFrame.new(s * 0.45, 1.2, 0)
	end
end

function SurfacePropStreamer.SetEnabled(enabled: boolean)
	isEnabled = enabled
	if not enabled then
		parkAll()
	else
		lastLocalAnchorPos = nil
	end
end

function SurfacePropStreamer.IsEnabled(): boolean
	return isEnabled
end

-- Hide the low-detail props while the voxel terrain streamer draws its own trees and boulders
function SurfacePropStreamer.SetSuppressed(on: boolean)
	if on == isSuppressed then
		return
	end
	isSuppressed = on
	if on then
		parkAll()
	else
		lastLocalAnchorPos = nil
	end
end

function SurfacePropStreamer.RebuildForNewSystem()
	parkAll()
end

function SurfacePropStreamer.ForceUpdateAt(pos: Vector3)
	if not isEnabled or isSuppressed or not planetRegistry or not planetMath or #pool == 0 then
		parkAll()
		return
	end

	local body, surfDist = findNearestLandableBody(pos)
	if not body then
		parkAll()
		return
	end

	local R = body.Radius or 980
	local maxAlt = math.min(MAX_ALTITUDE, math.max(360, R * 0.85))
	if surfDist > maxAlt then
		parkAll()
		return
	end

	local bodyCF = getBodyWorldCF(body)
	local localPos = bodyCF:PointToObjectSpace(pos)
	if localPos.Magnitude < 1 then
		return
	end
	local centerDir = localPos.Unit

	local archetype = body.Archetype or "Terrestrial"
	local isMoonField = MOON_ARCH[archetype] == true
	local cellsPerFace = if isMoonField
		then math.clamp(math.floor((R * 1.57) / MOON_CELL), 16, 1600)
		else math.clamp(math.floor((R * 1.57) / 42), 16, 96)
	local faceIdx, cu, cv = unitDirToFaceUV(centerDir)
	local cellStepUV = 2 / cellsPerFace
	local baseIU = math.floor((cu + 1) / cellStepUV)
	local baseIV = math.floor((cv + 1) / cellStepUV)

	local bodySeed = (body.Seed or 17) * 0.13
	local isVerdant = (body.Id == "verdant_prime")
	local spawnDir = (typeof(body.LocalSpawnDir) == "Vector3" and body.LocalSpawnDir.Unit) or Vector3.yAxis
	local normalEps = math.clamp(0.55 / math.max(R, 100), 0.0006, 0.004)

	local slotIdx = 1
	local gridHalf = if isMoonField then MOON_GRID_HALF else 3 -- 11x11 on moons, 7x7 elsewhere

	for dv = -gridHalf, gridHalf do
		for du = -gridHalf, gridHalf do
			if slotIdx > POOL_COUNT then
				break
			end
			local iu = baseIU + du
			local iv = baseIV + dv
			if iu >= 0 and iu < cellsPerFace and iv >= 0 and iv < cellsPerFace then
				local h1 = hash3(faceIdx * 37 + iu + bodySeed, iv * 13 + 5, faceIdx * 7)
				local h2 = hash3(iu * 19 + 3, faceIdx * 29 + iv + bodySeed, iu - iv)
				local h3 = hash3(iu * 11 - iv * 7, faceIdx * 41, iu + iv * 3 + bodySeed)

				local u = -1 + (iu + 0.15 + h1 * 0.70) * cellStepUV
				local v = -1 + (iv + 0.15 + h2 * 0.70) * cellStepUV
				local sampleDir = planetMath.CubeFaceUVToUnitDir(faceIdx, u, v)

				local clearPOI = true
				if isVerdant then
					local northDist = (sampleDir - spawnDir).Magnitude * R
					local eqDist = (sampleDir - Vector3.xAxis).Magnitude * R
					if northDist <= 54 or eqDist <= 38 then
						clearPOI = false
					end
				end

				if isMoonField then
					-- Two rocks per cell, each placed on its own ground sample: one main boulder
					-- (mostly small, rarely big) and one piece of rubble
					local surfR, groundCol, isOcean = planetMath.SampleSurface(body, sampleDir)
					if not isOcean then
						local normal = planetMath.SampleNormal(body, sampleDir, normalEps)
						if normal:Dot(sampleDir) >= 0.6 then
							local gc = if typeof(groundCol) == "Color3" then groundCol else Color3.fromRGB(110, 106, 100)
							local tRight, tFwd = planetMath.GetTangentBasis(normal)
							local baseCF = CFrame.fromMatrix(sampleDir * surfR, tRight, normal, -tFwd)
							local big = if h3 > 0.94 then 6 + (h3 - 0.94) * 140 else 0
							local size = 1.1 + (h2 ^ 2.6) * 7.5 + big
							local slot = pool[slotIdx]
							slot.Active = true
							slot.LocalTrunkCF = styleMoonRock(slot.Trunk, archetype, gc, baseCF, size, h1, h2, h3)

							local h4 = hash3(iu * 5 + 17, iv * 23 - 11 + bodySeed, faceIdx * 3 + 1)
							local h5 = hash3(iv * 31 + 2, iu * 7 + bodySeed, faceIdx * 13 - 4)
							local u2 = -1 + (iu + 0.1 + h4 * 0.8) * cellStepUV
							local v2 = -1 + (iv + 0.1 + h5 * 0.8) * cellStepUV
							local dir2 = planetMath.CubeFaceUVToUnitDir(faceIdx, u2, v2)
							local r2, c2, ocean2 = planetMath.SampleSurface(body, dir2)
							if not ocean2 then
								local n2 = planetMath.SampleNormal(body, dir2, normalEps)
								local a2, b2 = planetMath.GetTangentBasis(n2)
								local cf2 = CFrame.fromMatrix(dir2 * r2, a2, n2, -b2)
								local gc2 = if typeof(c2) == "Color3" then c2 else gc
								slot.LocalTopCF = styleMoonRock(slot.Top, archetype, gc2, cf2, 0.7 + (h4 ^ 2) * 3.2, h5, h4, h1)
							else
								slot.Top.Transparency = 1
								slot.LocalTopCF = baseCF
							end
							slotIdx += 1
						end
					end
				elseif clearPOI and h3 > 0.26 then
					local surfR, _, isOcean, _, biomeId = planetMath.SampleSurface(body, sampleDir)
					if not isOcean then
						local normal = planetMath.SampleNormal(body, sampleDir, normalEps)
						if normal:Dot(sampleDir) >= 0.74 then
							local surfPosLocal = sampleDir * surfR
							local tRight, tFwd = planetMath.GetTangentBasis(normal)
							local baseCF = CFrame.fromMatrix(surfPosLocal, tRight, normal, -tFwd)
								* CFrame.Angles(0, h1 * math.pi * 2, 0)

							local slot = pool[slotIdx]
							slot.Active = true
							stylePropSlot(slot, archetype, biomeId or "Rock", baseCF, h1, h2, h3)
							slotIdx += 1
						end
					end
				end
			end
		end
	end

	for i = slotIdx, POOL_COUNT do
		pool[i].Active = false
	end

	activeBody = body
	activeBodyId = body.Id
	lastLocalAnchorPos = localPos
	isParked = false
	applyWorldTransform(body)
end

local function stepProps()
	if isSuppressed then
		parkAll()
		return
	end
	if not isEnabled or not planetRegistry or not planetMath or #pool == 0 then
		return
	end
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local pos = cam.CFrame.Position
	local body, surfDist = findNearestLandableBody(pos)
	if not body then
		parkAll()
		return
	end

	local R = body.Radius or 980
	local maxAlt = math.min(MAX_ALTITUDE, math.max(360, R * 0.85))
	if surfDist > maxAlt then
		parkAll()
		return
	end

	local bodyCF = getBodyWorldCF(body)
	local localPos = bodyCF:PointToObjectSpace(pos)

	if isParked
		or activeBodyId ~= body.Id
		or not lastLocalAnchorPos
		or (localPos - lastLocalAnchorPos).Magnitude >= REBUILD_DIST
	then
		SurfacePropStreamer.ForceUpdateAt(pos)
	else
		activeBody = body
		applyWorldTransform(body)
	end
end

function SurfacePropStreamer.Init(deps: any)
	planetRegistry = deps.PlanetRegistry
	planetMath = deps.SphericalPlanetMath

	local sharedFolder = ReplicatedStorage:FindFirstChild("Shared")
	if not planetRegistry and sharedFolder then
		local mod = sharedFolder:FindFirstChild("PlanetRegistry")
		if mod and mod:IsA("ModuleScript") then
			planetRegistry = require(mod)
		end
	end
	if not planetMath and sharedFolder then
		local mod = sharedFolder:FindFirstChild("SphericalPlanetMath")
		if mod and mod:IsA("ModuleScript") then
			planetMath = require(mod)
		end
	end

	if initialized then
		return
	end
	initialized = true

	local old = workspace:FindFirstChild("ClientSurfaceProps")
	if old then
		old:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "ClientSurfaceProps"
	folder.Parent = workspace
	propFolder = folder

	table.clear(pool)
	table.clear(bulkParts)
	table.clear(bulkCFs)
	for i = 1, POOL_COUNT do
		local trunk = Instance.new("Part")
		trunk.Name = "PropTrunk_" .. i
		trunk.Anchored = true
		trunk.CanCollide = true
		trunk.CastShadow = true
		trunk.TopSurface = Enum.SurfaceType.Smooth
		trunk.BottomSurface = Enum.SurfaceType.Smooth
		trunk.CFrame = PARK_CF
		trunk.Parent = folder

		local top = Instance.new("Part")
		top.Name = "PropTop_" .. i
		top.Anchored = true
		top.CanCollide = false
		top.CastShadow = true
		top.TopSurface = Enum.SurfaceType.Smooth
		top.BottomSurface = Enum.SurfaceType.Smooth
		top.CFrame = PARK_CF
		top.Parent = folder

		pool[i] = {
			Trunk = trunk,
			Top = top,
			Active = false,
			LocalTrunkCF = CFrame.identity,
			LocalTopCF = CFrame.identity,
		}
	end

	if planetRegistry and planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated.Event then
		planetRegistry.SystemRegenerated.Event:Connect(function()
			parkAll()
		end)
	end

	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BIND_NAME)
	end)
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep(RENDER_BIND_NAME, Enum.RenderPriority.First.Value + 8, function(_dt: number)
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		stepProps()
	end)
end

return SurfacePropStreamer

