--!strict
-- LocalTerrainCollider.luau
-- Planet-local 11x11 (121) invisible terrain collision slab pool for ANY landable orbiting planet or moon.
-- Rebuilds local slab CFrames only when moving >= REBUILD_DIST in body-local space,
-- and rigidly transforms the slab pool into live body.WorldCF every frame via BulkMoveTo.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local LocalTerrainCollider = {}
local LocalPlayer = Players.LocalPlayer

local RENDER_BIND_NAME = "LocalTerrainColliderSync"
local GRID_N = 11 -- 11x11 = 121 thick overlapping slabs
local HALF_N = 5
local SLAB_THICK = 10.0
local REBUILD_DIST = 4.0
local PARK_CF = CFrame.new(0, -45000, 0)

local planetRegistry: any = nil
local planetMath: any = nil
local starshipController: any = nil
local testingModeController: any = nil

local colliderFolder: Folder? = nil
local poolParts: { BasePart } = {}
local localSlabCFs: { CFrame } = {}
local worldCFBuffer: { CFrame } = {}

local activeBody: any = nil
local activeBodyId: string? = nil
local lastLocalAnchorPos: Vector3? = nil
local currentSlabWidth: number = 7.4
local isParked = true
local initialized = false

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
	if body.IsSpherical == false then
		return false
	end
	if body.IsLandable == false then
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

local function parkPool()
	if isParked or #poolParts == 0 then
		return
	end
	local count = #poolParts
	for i = 1, count do
		worldCFBuffer[i] = PARK_CF
	end
	workspace:BulkMoveTo(poolParts, worldCFBuffer, Enum.BulkMoveMode.FireCFrameChanged)
	isParked = true
	activeBody = nil
	activeBodyId = nil
	lastLocalAnchorPos = nil
end

local function applyWorldTransform(body: any)
	if isParked or #poolParts == 0 or #localSlabCFs ~= #poolParts then
		return
	end
	local bodyCF = getBodyWorldCF(body)
	local count = #poolParts
	for i = 1, count do
		worldCFBuffer[i] = bodyCF * localSlabCFs[i]
	end
	workspace:BulkMoveTo(poolParts, worldCFBuffer, Enum.BulkMoveMode.FireCFrameChanged)
end

local function updateSlabSizes(width: number)
	if math.abs(width - currentSlabWidth) < 0.05 then
		return
	end
	currentSlabWidth = width
	local newSize = Vector3.new(width, SLAB_THICK, width)
	for _, part in ipairs(poolParts) do
		part.Size = newSize
	end
end

function LocalTerrainCollider.ForceUpdateAt(pos: Vector3)
	if not planetRegistry or not planetMath or #poolParts == 0 then
		return
	end

	local body, surfDist = findNearestLandableBody(pos)
	if not body then
		parkPool()
		return
	end

	local R = body.Radius or 980
	local maxAlt = math.max(480, R * 0.65)
	if surfDist > maxAlt then
		parkPool()
		return
	end

	local bodyCF = getBodyWorldCF(body)
	local localPos = bodyCF:PointToObjectSpace(pos)
	if localPos.Magnitude < 1 then
		return
	end

	local centerDir = localPos.Unit
	local right, forward = planetMath.GetTangentBasis(centerDir)

	-- Scale cell step gently for small moons (R ~ 160-340) vs full planets (R ~ 620-1250)
	local cellStep = math.clamp(R * 0.0085, 3.6, 6.0)
	local slabWidth = cellStep * 1.28
	updateSlabSizes(slabWidth)

	local normalEps = math.clamp(0.45 / math.max(R, 100), 0.0005, 0.0035)
	local idx = 1
	for iz = -HALF_N, HALF_N do
		for ix = -HALF_N, HALF_N do
			local sampleDir = (centerDir + right * (ix * cellStep / R) + forward * (iz * cellStep / R)).Unit
			local surfR, _, isOc, rawR = planetMath.SampleSurface(body, sampleDir)
			if isOc and typeof(rawR) == "number" then
				-- under the sea the floor is the seabed (same clamp as the voxel seabed), so you swim, not
				-- walk on the water
				surfR = rawR - 2.6 + 0.55
			elseif body.HasOcean and typeof(rawR) == "number" then
				-- low beach: the voxel sand slopes under the waterline (see SphericalVoxelTerrainStreamer)
				local elev = rawR - (body.OceanRadius or R)
				if elev < 3 then
					local t = math.clamp((elev - 0.4) / 2.6, 0, 1)
					local k = t * t * (3 - 2 * t)
					surfR = math.min(surfR, surfR + 1.5 * k - 2.6 * (1 - k) + 0.55)
				end
			end
			local normal = planetMath.SampleNormal(body, sampleDir, normalEps)
			local topPosLocal = sampleDir * (surfR - 0.55)
			local slabCenterLocal = topPosLocal - normal * (SLAB_THICK * 0.5)

			local tRight = right - normal * right:Dot(normal)
			if tRight.Magnitude < 1e-4 then
				tRight, _ = planetMath.GetTangentBasis(normal)
			else
				tRight = tRight.Unit
			end
			local tBack = tRight:Cross(normal).Unit

			local localCF = CFrame.fromMatrix(slabCenterLocal, tRight, normal, tBack)
			localSlabCFs[idx] = localCF
			worldCFBuffer[idx] = bodyCF * localCF
			idx += 1
		end
	end

	workspace:BulkMoveTo(poolParts, worldCFBuffer, Enum.BulkMoveMode.FireCFrameChanged)
	activeBody = body
	activeBodyId = body.Id
	lastLocalAnchorPos = localPos
	isParked = false
end

local function getTrackedWorldPosition(): Vector3?
	if starshipController and starshipController.IsPiloting and starshipController.IsPiloting() then
		local ship = starshipController.GetPilotedShip and starshipController.GetPilotedShip()
		local root = ship and (ship.PrimaryPart or ship:FindFirstChild("HullRoot"))
		if root and root:IsA("BasePart") then
			return root.Position
		end
	end
	local char = LocalPlayer and LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if hrp and hrp:IsA("BasePart") then
		return hrp.Position
	end
	return nil
end

local function stepCollider()
	if not planetRegistry or not planetMath or #poolParts == 0 then
		return
	end

	-- In TestingMode, keep existing slabs locked to moving body so anchored player doesn't float, without chasing free-cam
	if testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode() then
		if not isParked and activeBody then
			applyWorldTransform(activeBody)
		end
		return
	end

	local trackPos = getTrackedWorldPosition()
	if not trackPos then
		if not isParked and activeBody then
			applyWorldTransform(activeBody)
		end
		return
	end

	local body, surfDist = findNearestLandableBody(trackPos)
	if not body then
		parkPool()
		return
	end

	local R = body.Radius or 980
	local maxAlt = math.max(480, R * 0.65)
	if surfDist > maxAlt then
		parkPool()
		return
	end

	local bodyCF = getBodyWorldCF(body)
	local localPos = bodyCF:PointToObjectSpace(trackPos)

	if isParked
		or activeBodyId ~= body.Id
		or not lastLocalAnchorPos
		or (localPos - lastLocalAnchorPos).Magnitude >= REBUILD_DIST
	then
		LocalTerrainCollider.ForceUpdateAt(trackPos)
	else
		activeBody = body
		applyWorldTransform(body)
	end
end

function LocalTerrainCollider.RebuildForNewSystem()
	parkPool()
end

function LocalTerrainCollider.Init(deps: any)
	planetRegistry = deps.PlanetRegistry
	planetMath = deps.SphericalPlanetMath
	starshipController = deps.StarshipController
	testingModeController = deps.TestingModeController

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

	local old = workspace:FindFirstChild("ClientTerrainCollider")
	if old then
		old:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "ClientTerrainCollider"
	folder.Parent = workspace
	colliderFolder = folder

	table.clear(poolParts)
	table.clear(localSlabCFs)
	table.clear(worldCFBuffer)
	local total = GRID_N * GRID_N
	for i = 1, total do
		local p = Instance.new("Part")
		p.Name = "TerrainSlab_" .. i
		p.Size = Vector3.new(currentSlabWidth, SLAB_THICK, currentSlabWidth)
		p.Anchored = true
		p.CanCollide = true
		p.CanQuery = true
		p.CanTouch = true
		p.Transparency = 1
		p.CastShadow = false
		p.CFrame = PARK_CF
		p.Parent = folder
		poolParts[i] = p
		localSlabCFs[i] = CFrame.identity
		worldCFBuffer[i] = PARK_CF
	end

	if planetRegistry and planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated.Event then
		planetRegistry.SystemRegenerated.Event:Connect(function()
			parkPool()
		end)
	end

	-- Sync right after ReferenceFrameStep (+0) and SphericalGravityTransport (+5) so collision matches planet & player on the exact same frame!
	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BIND_NAME)
	end)
	RunService:BindToRenderStep(RENDER_BIND_NAME, Enum.RenderPriority.First.Value + 6, function(_dt: number)
		stepCollider()
	end)
end

return LocalTerrainCollider

