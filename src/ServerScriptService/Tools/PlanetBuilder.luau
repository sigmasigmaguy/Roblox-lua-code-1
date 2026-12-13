--!strict
local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local PlanetRegistry = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("PlanetRegistry"))

local PlanetBuilder = {}

local VOXEL_RES = 4
local CHUNK_VOXELS = 32

local function smoothstep(edge0: number, edge1: number, x: number): number
	local t = math.clamp((x - edge0) / (edge1 - edge0), 0, 1)
	return t * t * (3 - 2 * t)
end

local function fbm(x: number, z: number, seed: number): number
	local n1 = math.noise(x * 0.0042, z * 0.0042, seed)
	local n2 = math.noise(x * 0.011, z * 0.011, seed + 19.3) * 0.45
	local n3 = math.noise(x * 0.026, z * 0.026, seed + 47.7) * 0.2
	return n1 + n2 + n3
end

local function ridgedNoise(x: number, z: number, seed: number): number
	local n = math.noise(x * 0.0065, z * 0.0065, seed)
	return 1 - math.abs(n)
end

function PlanetBuilder.SampleSurface(planetId: string, worldX: number, worldZ: number): (number, Enum.Material, number?)
	local planet = PlanetRegistry.Planets[planetId]
	assert(planet, "Unknown planetId: " .. tostring(planetId))

	local lx = worldX - planet.Center.X
	local lz = worldZ - planet.Center.Z
	local dist = math.sqrt(lx * lx + lz * lz)
	local radius = planet.PlayableRadius

	local edgeFade = 1 - smoothstep(radius * 0.74, radius * 0.98, dist)

	if planetId == "verdant_prime" then
		local baseH = planet.SurfaceY
		local n = fbm(lx, lz, 11.4)
		local hills = n * 42

		local lakeDx = lx - 175
		local lakeDz = lz - 135
		local lakeDist = math.sqrt(lakeDx * lakeDx + lakeDz * lakeDz)
		local lakeFactor = 1 - smoothstep(45, 145, lakeDist)
		local rawH = baseH + hills - lakeFactor * 34

		local plateauBlend = smoothstep(66, 128, dist)
		local h = baseH + (rawH - baseH) * plateauBlend
		h = (planet.Center.Y - 26) + (h - (planet.Center.Y - 26)) * edgeFade

		local waterY = 410
		local mat = Enum.Material.Grass
		if h <= waterY + 3 then
			mat = Enum.Material.Sand
		elseif h > baseH + 26 then
			mat = Enum.Material.Rock
		elseif math.noise(lx * 0.02, lz * 0.02, 77.1) > 0.15 then
			mat = Enum.Material.LeafyGrass
		end

		return h, mat, waterY
	elseif planetId == "pyroclast_iv" then
		local baseH = planet.SurfaceY
		local n = fbm(lx, lz, 103.7)
		local ridge = ridgedNoise(lx, lz, 211.2)
		local mountains = n * 34 + (ridge * ridge) * 48 - 16

		local calDx = lx + 155
		local calDz = lz - 125
		local calDist = math.sqrt(calDx * calDx + calDz * calDz)
		local calRim = math.exp(-((calDist - 120) ^ 2) / 1400) * 38
		local calBowl = (1 - smoothstep(35, 115, calDist)) * 42

		local rawH = baseH + mountains + calRim - calBowl
		local plateauBlend = smoothstep(62, 118, dist)
		local h = baseH + (rawH - baseH) * plateauBlend
		h = (planet.Center.Y - 28) + (h - (planet.Center.Y - 28)) * edgeFade

		local mat = Enum.Material.Basalt
		if h < planet.Center.Y + 6 then
			mat = Enum.Material.CrackedLava
		elseif h > baseH + 28 then
			mat = Enum.Material.Rock
		elseif math.noise(lx * 0.025, lz * 0.025, 305.5) > 0.25 then
			mat = Enum.Material.Slate
		end

		return h, mat, nil
	elseif planetId == "cryo_7" then
		local baseH = planet.SurfaceY
		local n = fbm(lx, lz, 409.1)
		local canyonBand = math.abs(math.noise(lx * 0.0055, lz * 0.0055, 512.8))
		local canyonCarve = (1 - smoothstep(0.05, 0.24, canyonBand)) * 34
		local peaks = math.max(0, n) * 58

		local rawH = baseH + peaks + n * 18 - canyonCarve
		local plateauBlend = smoothstep(62, 118, dist)
		local h = baseH + (rawH - baseH) * plateauBlend
		h = (planet.Center.Y - 26) + (h - (planet.Center.Y - 26)) * edgeFade

		local mat = Enum.Material.Snow
		if h < baseH - 12 then
			mat = Enum.Material.Ice
		elseif h < baseH - 2 or canyonCarve > 10 then
			mat = Enum.Material.Glacier
		end

		return h, mat, nil
	end

	return planet.SurfaceY, Enum.Material.Rock, nil
end

local function makePart(props: { [string]: any }, parent: Instance): Part
	local p = Instance.new("Part")
	p.Anchored = true
	p.CanCollide = true
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	for k, v in pairs(props) do
		local _p: any = p; _p[k] = v
	end
	p.Parent = parent
	return p
end

local function sculptPlanetTerrain(planetId: string)
	local planet = PlanetRegistry.Planets[planetId]
	if not planet or planet.IsStation then
		return
	end

	local terrain = workspace.Terrain
	local cx, cy, cz = planet.Center.X, planet.Center.Y, planet.Center.Z
	local r = planet.PlayableRadius

	local minWorldX = math.floor((cx - r) / VOXEL_RES) * VOXEL_RES
	local maxWorldX = math.ceil((cx + r) / VOXEL_RES) * VOXEL_RES
	local minWorldZ = math.floor((cz - r) / VOXEL_RES) * VOXEL_RES
	local maxWorldZ = math.ceil((cz + r) / VOXEL_RES) * VOXEL_RES
	local minWorldY = math.floor((cy - 36) / VOXEL_RES) * VOXEL_RES
	local maxWorldY = math.ceil((cy + 100) / VOXEL_RES) * VOXEL_RES

	local sizeY = math.round((maxWorldY - minWorldY) / VOXEL_RES)
	local chunkStuds = CHUNK_VOXELS * VOXEL_RES
	local chunksWritten = 0

	local subsurfaceMat = Enum.Material.Rock
	if planetId == "pyroclast_iv" then
		subsurfaceMat = Enum.Material.Basalt
	elseif planetId == "cryo_7" then
		subsurfaceMat = Enum.Material.Glacier
	end

	for x0 = minWorldX, maxWorldX - VOXEL_RES, chunkStuds do
		local x1 = math.min(x0 + chunkStuds, maxWorldX)
		local sizeX = math.round((x1 - x0) / VOXEL_RES)

		for z0 = minWorldZ, maxWorldZ - VOXEL_RES, chunkStuds do
			local z1 = math.min(z0 + chunkStuds, maxWorldZ)
			local sizeZ = math.round((z1 - z0) / VOXEL_RES)

			local nearestX = math.clamp(cx, x0, x1)
			local nearestZ = math.clamp(cz, z0, z1)
			local dx = nearestX - cx
			local dz = nearestZ - cz
			if (dx * dx + dz * dz) <= (r + 12) * (r + 12) then
				local materials = table.create(sizeX)
				local occupancy = table.create(sizeX)
				local _m: any = materials; _m.Size = Vector3.new(sizeX, sizeY, sizeZ)
				local _o: any = occupancy; _o.Size = Vector3.new(sizeX, sizeY, sizeZ)

				for ix = 1, sizeX do
					local matX = table.create(sizeY)
					local occX = table.create(sizeY)
					for iy = 1, sizeY do
						matX[iy] = table.create(sizeZ, Enum.Material.Air)
						occX[iy] = table.create(sizeZ, 0)
					end
					materials[ix] = matX
					occupancy[ix] = occX
				end

				for ix = 1, sizeX do
					local wx = x0 + (ix - 0.5) * VOXEL_RES
					local matX = materials[ix]
					local occX = occupancy[ix]

					for iz = 1, sizeZ do
						local wz = z0 + (iz - 0.5) * VOXEL_RES
						local lx = wx - cx
						local lz = wz - cz
						local radialDist = math.sqrt(lx * lx + lz * lz)

						if radialDist <= r then
							local surfaceH, topMat, waterY = PlanetBuilder.SampleSurface(planetId, wx, wz)
							local bottomH = math.max(minWorldY + 4, surfaceH - 26)

							for iy = 1, sizeY do
								local voxelBottom = minWorldY + (iy - 1) * VOXEL_RES
								local voxelTop = voxelBottom + VOXEL_RES

								if voxelTop <= bottomH then
									continue
								elseif voxelBottom < surfaceH then
									local occ = math.clamp((surfaceH - voxelBottom) / VOXEL_RES, 0, 1)
									if voxelBottom < bottomH then
										occ = math.min(occ, math.clamp((voxelTop - bottomH) / VOXEL_RES, 0, 1))
									end
									if occ > 0.01 then
										occX[iy][iz] = occ
										if surfaceH - voxelBottom <= 8 then
											matX[iy][iz] = topMat
										else
											matX[iy][iz] = subsurfaceMat
										end
									end
								elseif waterY and voxelBottom < waterY and radialDist < r * 0.72 then
									local wOcc = math.clamp((waterY - voxelBottom) / VOXEL_RES, 0, 1)
									if wOcc > 0.01 then
										occX[iy][iz] = wOcc
										matX[iy][iz] = Enum.Material.Water
									end
								end
							end
						end
					end
				end

				local region = Region3.new(Vector3.new(x0, minWorldY, z0), Vector3.new(x1, maxWorldY, z1))
				terrain:WriteVoxels(region, VOXEL_RES, materials, occupancy)

				chunksWritten += 1
				if chunksWritten % 2 == 0 then
					task.wait()
				end
			end
		end
	end
end

local function buildOrbitalShells(shellsFolder: Folder)
	for _, planetId in ipairs(PlanetRegistry.Order) do
		local planet = PlanetRegistry.Planets[planetId]
		if planet and not planet.IsStation then
			local model = Instance.new("Model")
			model.Name = planetId
			model.ModelStreamingMode = Enum.ModelStreamingMode.Persistent
			model.Parent = shellsFolder

			local coreDiameter = planet.PlayableRadius * 2.15
			local atmoDiameter = planet.PlayableRadius * 2.42

			local core = makePart({
				Name = "CoreSphere",
				Shape = Enum.PartType.Ball,
				Size = Vector3.new(coreDiameter, coreDiameter, coreDiameter),
				CFrame = CFrame.new(planet.Center),
				Color = planet.BiomeColor,
				Material = Enum.Material.SmoothPlastic,
				CanCollide = false,
				CastShadow = false,
				Transparency = 0,
			}, model)
			core:SetAttribute("BaseTransparency", 0)

			local atmo = makePart({
				Name = "AtmosphereShell",
				Shape = Enum.PartType.Ball,
				Size = Vector3.new(atmoDiameter, atmoDiameter, atmoDiameter),
				CFrame = CFrame.new(planet.Center),
				Color = planet.Atmosphere.Color,
				Material = Enum.Material.Neon,
				CanCollide = false,
				CastShadow = false,
				Transparency = 0.68,
			}, model)
			atmo:SetAttribute("BaseTransparency", 0.68)

			if planetId == "cryo_7" then
				local ringSegments = 20
				local ringRadius = planet.PlayableRadius * 1.65
				local tilt = CFrame.new(planet.Center) * CFrame.Angles(math.rad(18), 0, math.rad(-22))
				for i = 1, ringSegments do
					local angle = (i / ringSegments) * math.pi * 2
					local segCF = tilt * CFrame.Angles(0, angle, 0) * CFrame.new(0, 0, ringRadius)
					local seg = makePart({
						Name = "OrbitalRing_" .. tostring(i),
						Size = Vector3.new(ringRadius * 0.34, 8, 95),
						CFrame = segCF,
						Color = Color3.fromRGB(178, 230, 255),
						Material = Enum.Material.Neon,
						CanCollide = false,
						CastShadow = false,
						Transparency = 0.55,
					}, model)
					seg:SetAttribute("BaseTransparency", 0.55)
				end
			end

			model.PrimaryPart = core
		end
	end
end

local function buildAegisStation(stationsFolder: Folder): Model
	local station = PlanetRegistry.Planets.aegis_station
	local center = station.Center
	local deckY = station.SurfaceY

	local model = Instance.new("Model")
	model.Name = "aegis_station"
	model.ModelStreamingMode = Enum.ModelStreamingMode.Persistent
	model.Parent = stationsFolder

	local deck = makePart({ Name = "LandingDeck", Size = Vector3.new(130, 6, 130), CFrame = CFrame.new(center.X, deckY - 3, center.Z), Color = Color3.fromRGB(46, 54, 70), Material = Enum.Material.Metal }, model)
	makePart({ Name = "StationKeel", Size = Vector3.new(86, 26, 86), CFrame = CFrame.new(center.X, deckY - 19, center.Z), Color = Color3.fromRGB(32, 38, 52), Material = Enum.Material.DiamondPlate }, model)

	for _, offset in ipairs({ -46, 46 }) do
		makePart({ Name = "RunwayStrip", Size = Vector3.new(3, 0.5, 108), CFrame = CFrame.new(center.X + offset, deckY + 0.25, center.Z), Color = Color3.fromRGB(70, 210, 255), Material = Enum.Material.Neon, CanCollide = false }, model)
	end

	makePart({ Name = "PadCenterGlow", Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.4, 34, 34), CFrame = CFrame.new(center.X, deckY + 0.2, center.Z) * CFrame.Angles(0, 0, math.rad(90)), Color = Color3.fromRGB(80, 195, 255), Material = Enum.Material.Neon, Transparency = 0.35, CanCollide = false }, model)
	makePart({ Name = "CommandTower", Size = Vector3.new(44, 54, 24), CFrame = CFrame.new(center.X, deckY + 27, center.Z - 50), Color = Color3.fromRGB(58, 68, 88), Material = Enum.Material.Metal }, model)
	makePart({ Name = "ObservationGlass", Size = Vector3.new(38, 14, 2), CFrame = CFrame.new(center.X, deckY + 38, center.Z - 37.5), Color = Color3.fromRGB(115, 215, 255), Material = Enum.Material.Neon, Transparency = 0.25 }, model)

	local spire = makePart({ Name = "BeaconSpire", Shape = Enum.PartType.Cylinder, Size = Vector3.new(120, 6, 6), CFrame = CFrame.new(center.X, deckY + 114, center.Z - 50) * CFrame.Angles(0, 0, math.rad(90)), Color = Color3.fromRGB(90, 195, 255), Material = Enum.Material.Neon, CanCollide = false }, model)
	local spireLight = Instance.new("PointLight")
	spireLight.Color = Color3.fromRGB(90, 195, 255)
	spireLight.Range = 60
	spireLight.Brightness = 2
	spireLight.Parent = spire

	local ringConfigs = {
		{ ZOffset = 105, Radius = 96, Color = Color3.fromRGB(70, 200, 255) },
		{ ZOffset = 165, Radius = 112, Color = Color3.fromRGB(120, 165, 255) },
	}
	for rIdx, rCfg in ipairs(ringConfigs) do
		local segments = 18
		for i = 1, segments do
			local angle = (i / segments) * math.pi * 2
			local segCF = CFrame.new(center.X, deckY + 24, center.Z + rCfg.ZOffset) * CFrame.Angles(0, 0, angle) * CFrame.new(rCfg.Radius, 0, 0)
			makePart({ Name = string.format("DockingRing_%d_%d", rIdx, i), Size = Vector3.new(6, (2 * math.pi * rCfg.Radius / segments) * 0.92, 6), CFrame = segCF, Color = rCfg.Color, Material = Enum.Material.Neon, CanCollide = false }, model)
		end
	end

	model.PrimaryPart = deck
	return model
end

local function tagScannablePOI(model: Model, poiId: string, displayName: string, category: string, rewardUnits: number, planetId: string)
	model:SetAttribute("POIId", poiId)
	model:SetAttribute("DisplayName", displayName)
	model:SetAttribute("Category", category)
	model:SetAttribute("RewardUnits", rewardUnits)
	model:SetAttribute("PlanetId", planetId)
	CollectionService:AddTag(model, "ScannablePOI")
end

local function buildOutpostPad(parent: Folder, pos: Vector3, accent: Color3, poiId: string, displayName: string, reward: number, planetId: string): Model
	local model = Instance.new("Model")
	model.Name = poiId
	model.Parent = parent

	local pad = makePart({ Name = "LandingPad", Shape = Enum.PartType.Cylinder, Size = Vector3.new(1.5, 58, 58), CFrame = CFrame.new(pos.X, pos.Y + 0.25, pos.Z) * CFrame.Angles(0, 0, math.rad(90)), Color = Color3.fromRGB(54, 62, 74), Material = Enum.Material.Metal }, model)
	makePart({ Name = "PadGlowRing", Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.3, 46, 46), CFrame = CFrame.new(pos.X, pos.Y + 1.05, pos.Z) * CFrame.Angles(0, 0, math.rad(90)), Color = accent, Material = Enum.Material.Neon, Transparency = 0.35, CanCollide = false }, model)

	for _, corner in ipairs({ Vector3.new(24, 0, 24), Vector3.new(-24, 0, 24), Vector3.new(24, 0, -24), Vector3.new(-24, 0, -24) }) do
		makePart({ Name = "PylonBase", Size = Vector3.new(2.5, 6, 2.5), CFrame = CFrame.new(pos + corner + Vector3.new(0, 3, 0)), Color = Color3.fromRGB(68, 76, 88), Material = Enum.Material.Metal }, model)
		makePart({ Name = "PylonLight", Size = Vector3.new(1.8, 2, 1.8), CFrame = CFrame.new(pos + corner + Vector3.new(0, 7, 0)), Color = accent, Material = Enum.Material.Neon }, model)
	end

	makePart({ Name = "ShelterBody", Size = Vector3.new(14, 8, 10), CFrame = CFrame.new(pos + Vector3.new(-32, 4, -8)), Color = Color3.fromRGB(215, 222, 232), Material = Enum.Material.SmoothPlastic }, model)
	makePart({ Name = "ShelterWindow", Size = Vector3.new(1, 3.5, 7), CFrame = CFrame.new(pos + Vector3.new(-24.8, 4.8, -8)), Color = accent, Material = Enum.Material.Neon, Transparency = 0.2 }, model)
	makePart({ Name = "CommAntenna", Size = Vector3.new(0.8, 18, 0.8), CFrame = CFrame.new(pos + Vector3.new(-35, 16, -8)), Color = Color3.fromRGB(160, 170, 185), Material = Enum.Material.Metal }, model)
	makePart({ Name = "BeaconTip", Shape = Enum.PartType.Ball, Size = Vector3.new(2.6, 2.6, 2.6), CFrame = CFrame.new(pos + Vector3.new(-35, 25.5, -8)), Color = accent, Material = Enum.Material.Neon, CanCollide = false }, model)

	model.PrimaryPart = pad
	tagScannablePOI(model, poiId, displayName, "Outpost", reward, planetId)
	return model
end

local function buildAncientMonolith(parent: Folder, pos: Vector3, accent: Color3, poiId: string, displayName: string, reward: number, planetId: string): Model
	local model = Instance.new("Model")
	model.Name = poiId
	model.Parent = parent

	local plinth = makePart({ Name = "Plinth", Size = Vector3.new(18, 3, 18), CFrame = CFrame.new(pos + Vector3.new(0, 1, 0)), Color = Color3.fromRGB(36, 40, 48), Material = Enum.Material.Slate }, model)
	makePart({ Name = "Obelisk", Size = Vector3.new(6, 28, 4), CFrame = CFrame.new(pos + Vector3.new(0, 16, 0)), Color = Color3.fromRGB(24, 28, 36), Material = Enum.Material.Basalt }, model)
	makePart({ Name = "RuneCore", Size = Vector3.new(1.2, 22, 4.4), CFrame = CFrame.new(pos + Vector3.new(0, 16, 0)), Color = accent, Material = Enum.Material.Neon }, model)
	local orb = makePart({ Name = "FloatingOrb", Shape = Enum.PartType.Ball, Size = Vector3.new(5, 5, 5), CFrame = CFrame.new(pos + Vector3.new(0, 34, 0)), Color = accent, Material = Enum.Material.Neon, CanCollide = false }, model)
	local light = Instance.new("PointLight")
	light.Color = accent
	light.Range = 36
	light.Brightness = 2
	light.Parent = orb

	model.PrimaryPart = plinth
	tagScannablePOI(model, poiId, displayName, "Ancient", reward, planetId)
	return model
end

local function buildCrashedProbe(parent: Folder, pos: Vector3, accent: Color3, poiId: string, displayName: string, reward: number, planetId: string): Model
	local model = Instance.new("Model")
	model.Name = poiId
	model.Parent = parent

	local hull = makePart({ Name = "ProbeHull", Shape = Enum.PartType.Ball, Size = Vector3.new(9, 9, 9), CFrame = CFrame.new(pos + Vector3.new(0, 3.5, 0)) * CFrame.Angles(math.rad(24), math.rad(15), math.rad(-18)), Color = Color3.fromRGB(185, 192, 202), Material = Enum.Material.Metal }, model)
	makePart({ Name = "SolarWingA", Size = Vector3.new(14, 0.5, 4), CFrame = hull.CFrame * CFrame.new(9, 1, 0) * CFrame.Angles(0, 0, math.rad(-14)), Color = Color3.fromRGB(32, 58, 108), Material = Enum.Material.Glass }, model)
	makePart({ Name = "SolarWingB", Size = Vector3.new(10, 0.5, 4), CFrame = hull.CFrame * CFrame.new(-8, -1, 2) * CFrame.Angles(math.rad(18), 0, math.rad(28)), Color = Color3.fromRGB(32, 58, 108), Material = Enum.Material.Glass }, model)
	makePart({ Name = "DistressBeacon", Shape = Enum.PartType.Ball, Size = Vector3.new(2, 2, 2), CFrame = hull.CFrame * CFrame.new(0, 5.2, 0), Color = accent, Material = Enum.Material.Neon, CanCollide = false }, model)

	model.PrimaryPart = hull
	tagScannablePOI(model, poiId, displayName, "Wreckage", reward, planetId)
	return model
end

local function buildCrystalCluster(parent: Folder, pos: Vector3, accent: Color3, poiId: string, displayName: string, reward: number, planetId: string): Model
	local model = Instance.new("Model")
	model.Name = poiId
	model.Parent = parent

	local mainCrystal = makePart({ Name = "CrystalMain", Size = Vector3.new(3.6, 15, 3.6), CFrame = CFrame.new(pos + Vector3.new(0, 6.5, 0)) * CFrame.Angles(math.rad(8), math.rad(20), math.rad(-6)), Color = accent, Material = Enum.Material.Neon, Transparency = 0.15 }, model)
	local shards = {
		{ Offset = Vector3.new(3.5, 4.5, 2), Size = Vector3.new(2.4, 10, 2.4), Rot = Vector3.new(18, 40, -24) },
		{ Offset = Vector3.new(-3.2, 4, 1.8), Size = Vector3.new(2.2, 9, 2.2), Rot = Vector3.new(-16, 10, 22) },
		{ Offset = Vector3.new(0.8, 3.5, -3.4), Size = Vector3.new(2.0, 8, 2.0), Rot = Vector3.new(-22, 70, -10) },
		{ Offset = Vector3.new(-2.4, 2.5, -2.2), Size = Vector3.new(1.8, 6.5, 1.8), Rot = Vector3.new(25, -30, 28) },
	}
	for i, s in ipairs(shards) do
		makePart({ Name = "CrystalShard_" .. tostring(i), Size = s.Size, CFrame = CFrame.new(pos + s.Offset) * CFrame.Angles(math.rad(s.Rot.X), math.rad(s.Rot.Y), math.rad(s.Rot.Z)), Color = accent, Material = Enum.Material.Neon, Transparency = 0.2 }, model)
	end

	model.PrimaryPart = mainCrystal
	tagScannablePOI(model, poiId, displayName, "Mineral", reward, planetId)
	return model
end

local function buildAllPOIs(poisFolder: Folder): { string }
	local poiIds: { string } = {}

	local planetConfigs = {
		{
			Id = "verdant_prime", Accent = Color3.fromRGB(64, 240, 195),
			OutpostName = "Verdant Landing Outpost", MonolithName = "Emerald Monolith", ProbeName = "Survey Probe MK-IV", CrystalName = "Aether Crystal Cluster",
			Offsets = { Monolith = Vector2.new(125, -95), Probe = Vector2.new(-145, 110), Crystal = Vector2.new(78, 86) },
			Rewards = { Outpost = 150, Monolith = 250, Probe = 175, Crystal = 200 },
		},
		{
			Id = "pyroclast_iv", Accent = Color3.fromRGB(255, 122, 54),
			OutpostName = "Pyroclast Thermal Outpost", MonolithName = "Obsidian Spire", ProbeName = "Magma Telemetry Probe", CrystalName = "Ignis Quartz Formation",
			Offsets = { Monolith = Vector2.new(135, 95), Probe = Vector2.new(-130, -110), Crystal = Vector2.new(82, -88) },
			Rewards = { Outpost = 200, Monolith = 300, Probe = 225, Crystal = 250 },
		},
		{
			Id = "cryo_7", Accent = Color3.fromRGB(130, 228, 255),
			OutpostName = "Cryo-7 Research Pad", MonolithName = "Glacial Relic", ProbeName = "Orbital Relay Wreck", CrystalName = "Cryo-Lattice Cluster",
			Offsets = { Monolith = Vector2.new(-125, -105), Probe = Vector2.new(140, -90), Crystal = Vector2.new(-80, 92) },
			Rewards = { Outpost = 200, Monolith = 300, Probe = 225, Crystal = 250 },
		},
	}

	for _, cfg in ipairs(planetConfigs) do
		local planet = PlanetRegistry.Planets[cfg.Id]
		local cx, cz = planet.Center.X, planet.Center.Z

		local outpostPos = Vector3.new(cx, planet.SurfaceY, cz)
		local outpostId = cfg.Id .. "_outpost"
		buildOutpostPad(poisFolder, outpostPos, cfg.Accent, outpostId, cfg.OutpostName, cfg.Rewards.Outpost, cfg.Id)
		table.insert(poiIds, outpostId)

		local mx, mz = cx + cfg.Offsets.Monolith.X, cz + cfg.Offsets.Monolith.Y
		local my = PlanetBuilder.SampleSurface(cfg.Id, mx, mz)
		local monolithId = cfg.Id .. "_monolith"
		buildAncientMonolith(poisFolder, Vector3.new(mx, my, mz), cfg.Accent, monolithId, cfg.MonolithName, cfg.Rewards.Monolith, cfg.Id)
		table.insert(poiIds, monolithId)

		local px, pz = cx + cfg.Offsets.Probe.X, cz + cfg.Offsets.Probe.Y
		local py = PlanetBuilder.SampleSurface(cfg.Id, px, pz)
		local probeId = cfg.Id .. "_probe"
		buildCrashedProbe(poisFolder, Vector3.new(px, py, pz), Color3.fromRGB(255, 178, 64), probeId, cfg.ProbeName, cfg.Rewards.Probe, cfg.Id)
		table.insert(poiIds, probeId)

		local crx, crz = cx + cfg.Offsets.Crystal.X, cz + cfg.Offsets.Crystal.Y
		local cry = PlanetBuilder.SampleSurface(cfg.Id, crx, crz)
		local crystalId = cfg.Id .. "_crystals"
		buildCrystalCluster(poisFolder, Vector3.new(crx, cry, crz), cfg.Accent, crystalId, cfg.CrystalName, cfg.Rewards.Crystal, cfg.Id)
		table.insert(poiIds, crystalId)
	end

	local station = PlanetRegistry.Planets.aegis_station
	local stationBeaconModel = Instance.new("Model")
	stationBeaconModel.Name = "aegis_station_beacon"
	stationBeaconModel.Parent = poisFolder
	local terminal = makePart({ Name = "NavigationTerminal", Size = Vector3.new(6, 10, 4), CFrame = CFrame.new(station.Center.X, station.SurfaceY + 5, station.Center.Z - 26), Color = Color3.fromRGB(70, 200, 255), Material = Enum.Material.Neon }, stationBeaconModel)
	stationBeaconModel.PrimaryPart = terminal
	tagScannablePOI(stationBeaconModel, "aegis_station_beacon", "Aegis Docking Beacon", "Station", 300, "aegis_station")
	table.insert(poiIds, "aegis_station_beacon")

	return poiIds
end

local function positionSpawnLocation()
	local verdant = PlanetRegistry.Planets.verdant_prime
	local spawnLoc = workspace:FindFirstChildOfClass("SpawnLocation")
	if not spawnLoc then
		spawnLoc = Instance.new("SpawnLocation")
		spawnLoc.Name = "SpawnLocation"
		spawnLoc.Parent = workspace
	end
	assert(spawnLoc)
	spawnLoc.Anchored = true
	spawnLoc.CanCollide = false
	spawnLoc.Transparency = 1
	spawnLoc.Size = Vector3.new(8, 1, 8)
	spawnLoc.CFrame = CFrame.new(verdant.SpawnPosition)
	spawnLoc.Neutral = true
	spawnLoc.Enabled = true
	spawnLoc.Duration = 0
	local decal = spawnLoc:FindFirstChildOfClass("Decal")
	if decal then
		decal:Destroy()
	end
end

function PlanetBuilder.BuildAll(): { POIIds: { string }, SpawnPosition: Vector3 }
	workspace.Terrain:Clear()
	local oldSolar = workspace:FindFirstChild("SolarSystem")
	if oldSolar then
		oldSolar:Destroy()
	end

	local solarFolder = Instance.new("Folder")
	solarFolder.Name = "SolarSystem"
	solarFolder.Parent = workspace

	local shellsFolder = Instance.new("Folder")
	shellsFolder.Name = "OrbitalShells"
	shellsFolder.Parent = solarFolder

	local stationsFolder = Instance.new("Folder")
	stationsFolder.Name = "Stations"
	stationsFolder.Parent = solarFolder

	local poisFolder = Instance.new("Folder")
	poisFolder.Name = "POIs"
	poisFolder.Parent = solarFolder

	sculptPlanetTerrain("verdant_prime")
	sculptPlanetTerrain("pyroclast_iv")
	sculptPlanetTerrain("cryo_7")

	buildOrbitalShells(shellsFolder)
	buildAegisStation(stationsFolder)
	local poiIds = buildAllPOIs(poisFolder)
	positionSpawnLocation()

	return {
		POIIds = poiIds,
		SpawnPosition = PlanetRegistry.Planets.verdant_prime.SpawnPosition,
	}
end

return PlanetBuilder

