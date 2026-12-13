--!strict
-- SolarSystemService.luau
-- Authoritative server orbital coordinator:
-- 1. Manages ReplicatedStorage attributes (SystemSeed, SystemEpoch, OrbitTimeScale, ForcedStarClass)
--    and Remotes.SystemSync for deterministic Client/Server Keplerian orbits & live regeneration.
-- 2. Cleans up legacy static Workspace.SolarSystem.SpaceProps (SystemSun & static AsteroidBelt).
-- 3. Welds & moves aegis_station, Workspace.SpawnLocation, and all ScannablePOIs rigidly with
--    their orbiting & rotating parent bodies every Heartbeat (ModelStreamingMode = Persistent).
-- 4. Provides moving-frame planet-local FindSafeLandingCFrame, GetRadialUp, and GetSpawnCFrame.

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared", 15)
local Constants = require(Shared:WaitForChild("AstrophysicsConstants"))
local OrbitalMechanics = require(Shared:WaitForChild("OrbitalMechanics"))
local PlanetRegistry = require(Shared:WaitForChild("PlanetRegistry"))
local SphericalPlanetMath = require(Shared:WaitForChild("SphericalPlanetMath"))
local Remotes = require(Shared:WaitForChild("Remotes"))

local DEFAULT_LANDING_OFFSET_Y = 4.5
local DEFAULT_MAX_RAYCAST_DEPTH = 220

-- Canonical planet-local unit directions for Verdant Prime's landmark POIs (dynamically sampled at body.Radius)
local KNOWN_VP_POI_DIRS: { [string]: Vector3 } = {
	verdant_prime_outpost = Vector3.new(0, 1, 0),
	verdant_prime_monolith = Vector3.new(0.085, 0.994, -0.068).Unit,
	verdant_prime_probe = Vector3.new(-0.095, 0.992, 0.082).Unit,
	verdant_prime_crystals = Vector3.new(0.062, 0.996, 0.062).Unit,
	verdant_prime_equator_monolith = Vector3.new(1, 0, 0),
}

export type TrackedPOI = {
	POIId: string,
	DisplayName: string,
	Category: string,
	RewardUnits: number,
	PlanetId: string,
	Instance: Instance,
	LocalCF: CFrame?,
	GetPosition: () -> Vector3,
}

local SolarSystemService = {}

local poisById: { [string]: TrackedPOI } = {}
local aegisStationModel: Model? = nil
local aegisInitialCF: CFrame? = nil
local spawnLocationPart: BasePart? = nil
local spawnLocalCF: CFrame = CFrame.new(0, 833.5, 22)

local systemSeed: number = Constants.DEFAULT_SYSTEM_SEED
local systemEpoch: number = 0
local orbitTimeScale: number = Constants.DEFAULT_ORBIT_TIME_SCALE
local forcedStarClass: string = ""
local pausedSimTime: number? = nil
local initialized = false

local function getInstancePosition(inst: Instance): Vector3
	if inst:IsA("Model") then
		return inst:GetPivot().Position
	elseif inst:IsA("BasePart") then
		return inst.Position
	end
	return Vector3.zero
end

local function buildAlignedCFrame(pos: Vector3, upNormal: Vector3, desiredForward: Vector3?): CFrame
	local up = upNormal.Unit
	local fwd = desiredForward
	if typeof(fwd) ~= "Vector3" or fwd.Magnitude < 0.01 then
		fwd = Vector3.new(0, 0, -1)
	end
	fwd = (fwd :: Vector3) - up * (fwd :: Vector3):Dot(up)
	if fwd.Magnitude < 0.01 then
		local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
		fwd = ref:Cross(up)
	end
	fwd = fwd.Unit
	local right = fwd:Cross(up).Unit
	return CFrame.fromMatrix(pos, right, up, -fwd)
end

-- Prepares a Model or BasePart for rigid orbital transport under StreamingEnabled
local function prepareRigidMovingInstance(inst: Instance)
	if inst:IsA("Model") then
		inst.ModelStreamingMode = Enum.ModelStreamingMode.Persistent
		local primary = inst.PrimaryPart
		if not primary then
			local bestPart: BasePart? = nil
			local bestVol = -1
			for _, desc in ipairs(inst:GetDescendants()) do
				if desc:IsA("BasePart") then
					local vol = desc.Size.X * desc.Size.Y * desc.Size.Z
					if vol > bestVol then
						bestVol = vol
						bestPart = desc
					end
				end
			end
			if bestPart then
				inst.PrimaryPart = bestPart
				primary = bestPart
			end
		end
		if primary then
			primary.Anchored = true
			for _, desc in ipairs(inst:GetDescendants()) do
				if desc:IsA("BasePart") and desc ~= primary then
					-- Avoid duplicate welds if already rigged
					local alreadyWelded = false
					for _, child in ipairs(desc:GetChildren()) do
						if child:IsA("WeldConstraint") and (child.Part0 == primary or child.Part1 == primary) then
							alreadyWelded = true
							break
						end
					end
					if not alreadyWelded then
						local weld = Instance.new("WeldConstraint")
						weld.Name = "OrbitalRigWeld"
						weld.Part0 = primary
						weld.Part1 = desc
						weld.Parent = desc
					end
					desc.Anchored = false
					desc.Massless = true
				end
			end
		end
	elseif inst:IsA("BasePart") then
		inst.Anchored = true
	end
end

-- Computes how far below the pivot a model/part extends along its local Y axis so it rests flush on terrain
local function computePivotBottomHeight(inst: Instance): number
	if inst:IsA("Model") then
		local pivot = inst:GetPivot()
		local bboxCF, bboxSize = inst:GetBoundingBox()
		local relCF = pivot:ToObjectSpace(bboxCF)
		local lowestY = relCF.Position.Y - bboxSize.Y * 0.5
		return math.max(-lowestY, 0)
	elseif inst:IsA("BasePart") then
		return inst.Size.Y * 0.5
	end
	return 0
end

local function computePOILocalCF(poi: TrackedPOI)
	local inst = poi.Instance
	local body = PlanetRegistry.GetBody(poi.PlanetId)
	if not body then
		return
	end

	if poi.PlanetId == "aegis_station" then
		-- Preserve exact deck-relative position captured before aegis_station moved into orbit
		if aegisInitialCF then
			local curPivot = if inst:IsA("Model") then inst:GetPivot() elseif inst:IsA("BasePart") then inst.CFrame else CFrame.identity
			poi.LocalCF = aegisInitialCF:ToObjectSpace(curPivot)
		else
			poi.LocalCF = CFrame.new(0, 6, -40)
		end
		return
	end

	if body.IsSpherical then
		local localDir = KNOWN_VP_POI_DIRS[poi.POIId]
		if not localDir then
			local curPos = getInstancePosition(inst)
			local offset = curPos - body.Center
			localDir = if offset.Magnitude > 1 then offset.Unit else Vector3.yAxis
		end

		local surfR = SphericalPlanetMath.SampleSurface(body, localDir)
		local _, tangentFwd = SphericalPlanetMath.GetTangentBasis(localDir)
		local pivot = if inst:IsA("Model") then inst:GetPivot() elseif inst:IsA("BasePart") then inst.CFrame else CFrame.identity
		-- Keep the instance's authored orientation relative to its local up (e.g. the outpost's pivot is
		-- the landing-pad cylinder whose axis is X): captured once, from the authored placement.
		if not poi.RotOffset then
			local off0 = pivot.Position - body.Center
			local up0 = if off0.Magnitude > 1 then off0.Unit else localDir
			local _, fwd0 = SphericalPlanetMath.GetTangentBasis(up0)
			poi.RotOffset = (buildAlignedCFrame(Vector3.zero, up0, fwd0):Inverse() * pivot).Rotation
		end
		local rotOffset: CFrame = poi.RotOffset
		-- Lowest extent below the pivot measured along the up axis of the aligned frame
		local bottomH = 0
		if inst:IsA("Model") then
			local bboxCF, bboxSize = inst:GetBoundingBox()
			local upW = (pivot * rotOffset:Inverse()).UpVector
			local half = math.abs(bboxCF.RightVector:Dot(upW)) * bboxSize.X * 0.5
				+ math.abs(bboxCF.UpVector:Dot(upW)) * bboxSize.Y * 0.5
				+ math.abs(bboxCF.LookVector:Dot(upW)) * bboxSize.Z * 0.5
			local centreUp = (bboxCF.Position - pivot.Position):Dot(upW)
			bottomH = math.max(half - centreUp, 0)
		else
			bottomH = computePivotBottomHeight(inst)
		end
		-- Gentle 0.25u sink prevents floating corners on sloped terrain while keeping pads flush
		local sink = if poi.POIId == "verdant_prime_outpost" then 0.10 else 0.35
		local localPos = localDir * (surfR + math.max(bottomH - sink, 0))
		poi.LocalCF = buildAlignedCFrame(localPos, localDir, tangentFwd) * rotOffset
	end
end

local function registerPOIInstance(inst: Instance)
	local poiIdAttr = inst:GetAttribute("POIId")
	local poiId = if type(poiIdAttr) == "string" and #poiIdAttr > 0 then poiIdAttr else inst.Name
	local displayAttr = inst:GetAttribute("DisplayName")
	local displayName = if type(displayAttr) == "string" and #displayAttr > 0 then displayAttr else inst.Name
	local catAttr = inst:GetAttribute("Category")
	local category = if type(catAttr) == "string" and #catAttr > 0 then catAttr else "Landmark"
	local rewardAttr = inst:GetAttribute("RewardUnits")
	local rewardUnits = if type(rewardAttr) == "number" and rewardAttr > 0 then rewardAttr else 150
	local planetIdAttr = inst:GetAttribute("PlanetId")
	local planetId: string
	if type(planetIdAttr) == "string" and #planetIdAttr > 0 then
		planetId = planetIdAttr
	elseif string.find(string.lower(poiId), "aegis") then
		planetId = "aegis_station"
	else
		planetId = "verdant_prime"
	end

	prepareRigidMovingInstance(inst)

	local poi: TrackedPOI = {
		POIId = poiId,
		DisplayName = displayName,
		Category = category,
		RewardUnits = rewardUnits,
		PlanetId = planetId,
		Instance = inst,
		LocalCF = nil,
		GetPosition = function()
			return getInstancePosition(inst)
		end,
	}

	computePOILocalCF(poi)
	poisById[poiId] = poi

	-- Immediately snap to live orbiting body position
	local body = PlanetRegistry.GetBody(planetId)
	if body and poi.LocalCF then
		local worldCF = body.WorldCF * poi.LocalCF
		if inst:IsA("Model") then
			inst:PivotTo(worldCF)
		elseif inst:IsA("BasePart") then
			inst.CFrame = worldCF
		end
	end
end

local function unregisterPOIInstance(inst: Instance)
	local poiId = inst:GetAttribute("POIId")
	if type(poiId) == "string" and poisById[poiId] and poisById[poiId].Instance == inst then
		poisById[poiId] = nil
		return
	end
	for id, data in pairs(poisById) do
		if data.Instance == inst then
			poisById[id] = nil
			break
		end
	end
end

local function cleanupLegacySpaceProps()
	local solarFolder = workspace:FindFirstChild("SolarSystem")
	if not solarFolder then
		return
	end
	local spaceProps = solarFolder:FindFirstChild("SpaceProps")
	if spaceProps then
		local oldSun = spaceProps:FindFirstChild("SystemSun")
		if oldSun then
			oldSun:Destroy()
		end
		local oldBelt = spaceProps:FindFirstChild("AsteroidBelt")
		if oldBelt then
			oldBelt:Destroy()
		end
	end
end

local function updateReplicatedAttributes()
	ReplicatedStorage:SetAttribute("SystemSeed", systemSeed)
	ReplicatedStorage:SetAttribute("SystemEpoch", systemEpoch)
	ReplicatedStorage:SetAttribute("OrbitTimeScale", orbitTimeScale)
	ReplicatedStorage:SetAttribute("ForcedStarClass", forcedStarClass)
end

local function recomputeSpawnLocalCF()
	local vp = PlanetRegistry.GetPlanet("verdant_prime")
	local plateauR = if vp then (vp.StarterPlateauRadius or vp.Radius) else 832
	spawnLocalCF = CFrame.new(0, plateauR + 1.5, 22)
end

local aegisLastPivot: CFrame? = nil
local function syncWorldObjectsToOrbits()
	-- 1. Move Aegis Orbital Station rigidly with its Keplerian orbit
	local aegisBody = PlanetRegistry.GetBody("aegis_station")
	if aegisBody and aegisStationModel and aegisStationModel.Parent and aegisLastPivot ~= aegisBody.WorldCF then
		aegisStationModel:PivotTo(aegisBody.WorldCF)
		aegisLastPivot = aegisBody.WorldCF
	end

	-- 2. Move all tracked POIs rigidly with their parent bodies
	for _, poi in pairs(poisById) do
		local inst = poi.Instance
		if inst and inst.Parent and poi.LocalCF then
			local body = PlanetRegistry.GetBody(poi.PlanetId)
			if body then
				local worldCF = body.WorldCF * poi.LocalCF
				-- POIs on the frame body sit still in the world: re-pivoting an unchanged model every
				-- Heartbeat walked all its parts for nothing (the top server cost in profiles)
				-- (compared with a tolerance: the body frame is recomputed every step and wobbles in the last
				-- float bits, which re-sent every POI to every client each Heartbeat and overwrote the
				-- client-side re-placement used when a client's frame is aligned to its own up)
				local last = poi.LastWorldCF
				if last and inst == poi.LastInst and (last.Position - worldCF.Position).Magnitude < 0.02
					and (last.LookVector - worldCF.LookVector).Magnitude < 1e-5 and (last.UpVector - worldCF.UpVector).Magnitude < 1e-5 then
					continue
				end
				poi.LastWorldCF = worldCF
				poi.LastInst = inst
				if inst:IsA("Model") then
					inst:PivotTo(worldCF)
				elseif inst:IsA("BasePart") then
					inst.CFrame = worldCF
				end
			end
		end
	end

	-- 3. Keep Workspace.SpawnLocation anchored to Verdant Prime's live North Outpost pad
	local vp = PlanetRegistry.GetPlanet("verdant_prime")
	if vp and spawnLocationPart and spawnLocationPart.Parent then
		spawnLocationPart.CFrame = vp.WorldCF * spawnLocalCF
	end
end

local function canPlayerModifySystem(player: Player): boolean
	if RunService:IsStudio() then
		return true
	end
	if game.CreatorId == 0 or player.UserId == game.CreatorId then
		return true
	end
	if workspace:GetAttribute("AllowSystemRegen") == true then
		return true
	end
	return false
end

function SolarSystemService.GetSimTime(): number
	if pausedSimTime ~= nil then
		return pausedSimTime
	end
	return OrbitalMechanics.GetSimTime(systemEpoch, orbitTimeScale)
end

function SolarSystemService.GetSyncPayload(): { [string]: any }
	return {
		Seed = systemSeed,
		Epoch = systemEpoch,
		TimeScale = orbitTimeScale,
		ForcedStarClass = forcedStarClass,
		SimTime = SolarSystemService.GetSimTime(),
	}
end

function SolarSystemService.SetOrbitTimeScale(newScale: number)
	local clamped = math.clamp(tonumber(newScale) or 1.0, 0, 2000)
	local now = workspace:GetServerTimeNow()
	local currentSim = SolarSystemService.GetSimTime()

	orbitTimeScale = clamped
	if clamped <= 1e-5 then
		pausedSimTime = currentSim
	else
		pausedSimTime = nil
		-- Shift epoch continuously so orbital positions never jump when changing time scale!
		systemEpoch = now - (currentSim / clamped)
	end

	PlanetRegistry.SetOrbitClock(systemEpoch, orbitTimeScale)
	updateReplicatedAttributes()
	Remotes.SystemSync:FireAllClients(SolarSystemService.GetSyncPayload())
end

function SolarSystemService.RegenerateSystem(newSeed: number, newForcedStarClass: string?)
	local cleanSeed = math.floor(tonumber(newSeed) or Constants.DEFAULT_SYSTEM_SEED)
	local cleanClass = ""
	if type(newForcedStarClass) == "string" and #newForcedStarClass > 0 then
		cleanClass = string.upper(string.sub(newForcedStarClass, 1, 1))
	end

	systemSeed = cleanSeed
	forcedStarClass = cleanClass
	PlanetRegistry.RegenerateSystem(systemSeed, if #forcedStarClass > 0 then forcedStarClass else nil)
	PlanetRegistry.StepOrbits(SolarSystemService.GetSimTime())

	recomputeSpawnLocalCF()
	for _, poi in pairs(poisById) do
		if poi.PlanetId ~= "aegis_station" then
			computePOILocalCF(poi)
		end
	end
	syncWorldObjectsToOrbits()

	updateReplicatedAttributes()
	Remotes.SystemSync:FireAllClients(SolarSystemService.GetSyncPayload())
end

function SolarSystemService.OnPlayerAdded(player: Player)
	player:SetAttribute("FrameRefId", "verdant_prime")
	player:SetAttribute("FrameRotating", true)
	player:SetAttribute("InServerFrame", true)
	Remotes.SystemSync:FireClient(player, SolarSystemService.GetSyncPayload())
end

function SolarSystemService.Init()
	if initialized then
		return
	end
	initialized = true

	-- 1. Establish authoritative epoch & seed attributes on ReplicatedStorage
	local existingSeed = ReplicatedStorage:GetAttribute("SystemSeed")
	if type(existingSeed) == "number" then
		systemSeed = math.floor(existingSeed)
	end
	local existingClass = ReplicatedStorage:GetAttribute("ForcedStarClass")
	if type(existingClass) == "string" then
		forcedStarClass = existingClass
	end

	systemEpoch = workspace:GetServerTimeNow()
	orbitTimeScale = Constants.DEFAULT_ORBIT_TIME_SCALE
	pausedSimTime = nil

	PlanetRegistry.SetOrbitClock(systemEpoch, orbitTimeScale)
	if systemSeed ~= PlanetRegistry.Seed or (#forcedStarClass > 0) then
		PlanetRegistry.RegenerateSystem(systemSeed, if #forcedStarClass > 0 then forcedStarClass else nil)
	end
	PlanetRegistry.StepOrbits(0)
	updateReplicatedAttributes()

	-- 2. Remove legacy static sun & static asteroid belt
	cleanupLegacySpaceProps()

	-- 3. Capture & rig Aegis Orbital Station BEFORE moving it into orbit
	local solarFolder = workspace:FindFirstChild("SolarSystem")
	local stationsFolder = if solarFolder then solarFolder:FindFirstChild("Stations") else nil
	local aegis = if stationsFolder then stationsFolder:FindFirstChild("aegis_station") else nil
	if aegis and aegis:IsA("Model") then
		aegisInitialCF = aegis:GetPivot()
		prepareRigidMovingInstance(aegis)
		aegisStationModel = aegis
	end

	-- 4. Locate & prepare Workspace.SpawnLocation
	local spawnLoc = workspace:FindFirstChild("SpawnLocation")
	if spawnLoc and spawnLoc:IsA("BasePart") then
		spawnLoc.Anchored = true
		spawnLocationPart = spawnLoc
	end
	recomputeSpawnLocalCF()

	-- 5. Rig all ScannablePOIs into planet-local / deck-local coordinates
	for _, inst in ipairs(CollectionService:GetTagged("ScannablePOI")) do
		registerPOIInstance(inst)
	end
	CollectionService:GetInstanceAddedSignal("ScannablePOI"):Connect(registerPOIInstance)
	CollectionService:GetInstanceRemovedSignal("ScannablePOI"):Connect(unregisterPOIInstance)

	-- 6. Initial snap of station, POIs, and SpawnLocation to live t=0 orbital positions
	syncWorldObjectsToOrbits()

	-- 7. Listen to SystemSync requests from clients (Studio / TestingMode seed, star class, time-warp)
	Remotes.SystemSync.OnServerEvent:Connect(function(player: Player, payload: any)
		if type(payload) ~= "table" then
			return
		end
		local action = payload.Action
		if action == "RequestSync" then
			Remotes.SystemSync:FireClient(player, SolarSystemService.GetSyncPayload())
		elseif action == "Regenerate" then
			if not canPlayerModifySystem(player) then
				return
			end
			local nextSeed = if type(payload.Seed) == "number" then payload.Seed else systemSeed
			local nextClass = if type(payload.ForcedStarClass) == "string" then payload.ForcedStarClass else ""
			SolarSystemService.RegenerateSystem(nextSeed, nextClass)
		elseif action == "SetTimeScale" then
			if not canPlayerModifySystem(player) then
				return
			end
			if type(payload.TimeScale) == "number" then
				SolarSystemService.SetOrbitTimeScale(payload.TimeScale)
			end
		end
	end)

	-- 7b. Floating origin: each client reports the frame its coordinates are in. The server itself always
	-- simulates in the Verdant Prime body frame (PlanetRegistry default). Other clients read these
	-- attributes to place or hide players who are in a different frame.
	if Remotes.FrameReport then
		Remotes.FrameReport.OnServerEvent:Connect(function(player: Player, refId: any, rotating: any, ox: any, oy: any, oz: any, aligned: any)
			if refId ~= nil and (type(refId) ~= "string" or PlanetRegistry.GetBody(refId) == nil) then
				return
			end
			local function num(v: any): number
				return if type(v) == "number" and v == v and math.abs(v) < 1e10 then v else 0
			end
			player:SetAttribute("FrameRefId", refId or "")
			player:SetAttribute("FrameRotating", rotating == true)
			player:SetAttribute("FrameOffX", num(ox))
			player:SetAttribute("FrameOffY", num(oy))
			player:SetAttribute("FrameOffZ", num(oz))
			player:SetAttribute("FrameAligned", aligned == true)
			player:SetAttribute("InServerFrame", rotating == true and refId == "verdant_prime" and aligned ~= true)
		end)
	end

	-- 8. Step orbits & rigidly transport station, POIs, and SpawnLocation every Heartbeat
	RunService.Heartbeat:Connect(function()
		local simTime = SolarSystemService.GetSimTime()
		PlanetRegistry.StepOrbits(simTime)
		syncWorldObjectsToOrbits()
	end)

	-- Sync any players already connected
	for _, player in ipairs(Players:GetPlayers()) do
		SolarSystemService.OnPlayerAdded(player)
	end
end

-- ============================================================================
-- PUBLIC QUERY & LANDING API (100% Backward Compatible + Moving-Frame Ready)
-- ============================================================================

function SolarSystemService.GetStar(): any
	return PlanetRegistry.Star
end

function SolarSystemService.GetPlanet(id: string): any
	return PlanetRegistry.GetPlanet(id)
end

function SolarSystemService.GetBody(id: string): any
	return PlanetRegistry.GetBody(id)
end

function SolarSystemService.GetAllPlanets(): { [string]: any }
	return PlanetRegistry.Bodies
end

function SolarSystemService.GetAllBodies(): { [string]: any }
	return PlanetRegistry.Bodies
end

function SolarSystemService.GetNearestPlanet(pos: Vector3): (any, number)
	return PlanetRegistry.GetNearestPlanet(pos)
end

function SolarSystemService.GetNearestBody(pos: Vector3, includeStar: boolean?): (any, number)
	return PlanetRegistry.GetNearestBody(pos, includeStar)
end

function SolarSystemService.GetRadialUp(pos: Vector3): (Vector3, any)
	local body = PlanetRegistry.GetNearestPlanet(pos)
	if body and body.IsSpherical then
		local toPos = pos - body.Center
		local gravR = body.GravityRadius or (body.Radius + 500)
		if toPos.Magnitude <= gravR and toPos.Magnitude > 1 then
			return toPos.Unit, body
		end
	elseif body and body.IsStation then
		local dist = (pos - body.Center).Magnitude
		if dist <= (body.GravityRadius or 420) then
			return body.WorldCF.UpVector, body
		end
	end
	return Vector3.yAxis, body
end

-- Returns live (worldCF, bodyId, localCF) on Verdant Prime's North Outpost plateau
function SolarSystemService.GetSpawnCFrame(localOffset: Vector3?): (CFrame, string, CFrame)
	local vp = PlanetRegistry.GetPlanet("verdant_prime")
	if not vp then
		local cf = CFrame.new(0, 1000, 0)
		return cf, "verdant_prime", cf
	end
	local plateauR = vp.StarterPlateauRadius or vp.Radius
	local off = localOffset or Vector3.new(0, 0, 22)
	local localPos = Vector3.new(off.X, plateauR + 1.5 + off.Y, off.Z)
	local localDir = localPos.Unit
	local surfR = SphericalPlanetMath.SampleSurface(vp, localDir)
	local groundedPos = localDir * (surfR + 1.5 + off.Y)
	local localCF = buildAlignedCFrame(groundedPos, localDir, Vector3.new(0, 0, -1))
	return vp.WorldCF * localCF, vp.Id, localCF
end

function SolarSystemService.GetPOI(poiId: string): TrackedPOI?
	return poisById[poiId]
end

function SolarSystemService.GetAllPOIs(): { [string]: TrackedPOI }
	return poisById
end

-- Finds a safe landing CFrame in moving planet-local coordinates for ANY solid planet, moon, or station!
-- Returns (worldCF?, rayHit?, bodyId?, localCF?)
function SolarSystemService.FindSafeLandingCFrame(
	pos: Vector3,
	ignoreInstances: { Instance }?,
	maxDepth: number?,
	landingOffsetY: number?,
	desiredForward: Vector3?
): (CFrame?, RaycastResult?, string?, CFrame?)
	local depth = maxDepth or DEFAULT_MAX_RAYCAST_DEPTH
	local offsetY = landingOffsetY or DEFAULT_LANDING_OFFSET_Y
	local body = PlanetRegistry.GetNearestPlanet(pos)
	if not body then
		return nil, nil, nil, nil
	end
	if body.IsLandable == false then
		return nil, nil, nil, nil
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.IgnoreWater = true
	local filterList: { Instance } = {}
	if type(ignoreInstances) == "table" then
		for _, inst in ipairs(ignoreInstances) do
			table.insert(filterList, inst)
		end
	end
	local playerShips = workspace:FindFirstChild("PlayerShips")
	if playerShips then
		table.insert(filterList, playerShips)
	end
	params.FilterDescendantsInstances = filterList

	local bodyCF: CFrame = body.WorldCF or CFrame.new(body.Center)

	-- 1. Spherical Solid Planet or Moon (planet-local sampling & radial structure raycast)
	if body.IsSpherical then
		local localPos = bodyCF:PointToObjectSpace(pos)
		local dist = localPos.Magnitude
		if dist < 1 then
			return nil, nil, nil, nil
		end
		local localDir = localPos.Unit
		local worldUp = bodyCF:VectorToWorldSpace(localDir).Unit

		-- Check radial raycast for solid structures (Outpost Landing Pad, monolith plinths, etc.)
		local rayOrigin = pos + worldUp * 16
		local rayHit = workspace:Raycast(rayOrigin, -worldUp * (depth + 16), params)
		if rayHit and rayHit.Normal:Dot(worldUp) >= 0.70 then
			local landingPos = rayHit.Position + rayHit.Normal.Unit * offsetY
			local worldCF = buildAlignedCFrame(landingPos, rayHit.Normal, desiredForward)
			local localCF = bodyCF:ToObjectSpace(worldCF)
			return worldCF, rayHit, body.Id, localCF
		end

		-- Query exact deterministic planet-local procedural terrain
		local surfR, _, isOcean = SphericalPlanetMath.SampleSurface(body, localDir)
		if isOcean then
			return nil, nil, nil, nil
		end
		local alt = dist - surfR
		if alt > depth or alt < -45 then
			return nil, nil, nil, nil
		end

		local localNormal = SphericalPlanetMath.SampleNormal(body, localDir, 0.002)
		if localNormal:Dot(localDir) < 0.68 then
			return nil, nil, nil, nil
		end

		local worldSurfPos = bodyCF:PointToWorldSpace(localDir * surfR)
		local worldNormal = bodyCF:VectorToWorldSpace(localNormal).Unit
		local landingPos = worldSurfPos + worldNormal * offsetY
		local worldCF = buildAlignedCFrame(landingPos, worldNormal, desiredForward)
		local localCF = bodyCF:ToObjectSpace(worldCF)
		return worldCF, nil, body.Id, localCF
	end

	-- 2. Orbital Station / Deck Landing (raycast along station's live -UpVector)
	local deckUp = bodyCF.UpVector
	local result = workspace:Raycast(pos + deckUp * 14, -deckUp * (depth + 14), params)
	if not result or result.Normal:Dot(deckUp) < 0.65 then
		return nil, result, nil, nil
	end
	local landingPos = result.Position + result.Normal.Unit * offsetY
	local worldCF = buildAlignedCFrame(landingPos, result.Normal, desiredForward)
	local localCF = bodyCF:ToObjectSpace(worldCF)
	return worldCF, result, body.Id, localCF
end

return SolarSystemService

