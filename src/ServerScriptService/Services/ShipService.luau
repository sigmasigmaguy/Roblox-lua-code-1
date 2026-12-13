--!strict
-- ShipService: Multiplayer-safe starship lifecycle, moving/orbiting planet & station
-- landing/takeoff transport, gear/ramp/pulse/telemetry replication, and boarding.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

local ProfileService = require(script.Parent:WaitForChild("ProfileService") :: ModuleScript)
local SolarSystemService = require(script.Parent:WaitForChild("SolarSystemService") :: ModuleScript)

local ShipService = {}

local shipsFolder: Folder? = nil
local shipsByUserId: { [number]: Model } = {}
local slotIndexByUserId: { [number]: number } = {}
local occupiedSlots: { [number]: boolean } = {}
local seatWeldsByUserId: { [number]: WeldConstraint } = {}
local savedCollisionsByUserId: { [number]: { [BasePart]: boolean } } = {}
local landingInProgress: { [number]: boolean } = {}
local landedBodyIdByUserId: { [number]: string? } = {}
local landedLocalCFByUserId: { [number]: CFrame? } = {}

local planetRegistry: any = nil
local orbitalMechanics: any = nil

local shipConfig: { [string]: any } = {
	MaxLandingAltitude = 240,
	LandingOffsetY = 5.2,
	BoardRange = 28,
	TakeoffHeight = 24,
	TakeoffDuration = 0.9,
	LandingDuration = 1.45,
	RecallForwardOffset = 30,
	ExitOffset = Vector3.new(11, 2.5, 0),
}

local initialized = false

local function loadSharedModules()
	local sharedFolder = ReplicatedStorage:WaitForChild("Shared", 15)
	if not sharedFolder then
		return
	end
	local cfgModule = sharedFolder:FindFirstChild("ShipConfig") or sharedFolder:WaitForChild("ShipConfig", 10)
	if cfgModule and cfgModule:IsA("ModuleScript") then
		local ok, cfg = pcall(require, cfgModule)
		if ok and type(cfg) == "table" then
			for k, v in pairs(cfg) do
				shipConfig[k] = v
			end
		end
	end
	local regMod = sharedFolder:FindFirstChild("PlanetRegistry")
	if regMod and regMod:IsA("ModuleScript") then
		local ok, reg = pcall(require, regMod)
		if ok and type(reg) == "table" then
			planetRegistry = reg
		end
	end
	local orbMod = sharedFolder:FindFirstChild("OrbitalMechanics")
	if orbMod and orbMod:IsA("ModuleScript") then
		local ok, orb = pcall(require, orbMod)
		if ok and type(orb) == "table" then
			orbitalMechanics = orb
		end
	end
end

local function getShipActionRemote(): RemoteEvent?
	local sharedFolder = ReplicatedStorage:FindFirstChild("Shared")
	if sharedFolder then
		local remotesModule = sharedFolder:FindFirstChild("Remotes")
		if remotesModule and remotesModule:IsA("ModuleScript") then
			local ok, remotes = pcall(require, remotesModule)
			if ok and type(remotes) == "table" and remotes.ShipAction then
				return remotes.ShipAction
			end
		end
	end
	local remotesFolder = ReplicatedStorage:WaitForChild("Remotes", 15)
	local rem = remotesFolder and remotesFolder:WaitForChild("ShipAction", 15)
	return if rem and rem:IsA("RemoteEvent") then rem else nil
end

local function getHullRoot(ship: Model?): BasePart?
	if not ship then
		return nil
	end
	if ship.PrimaryPart then
		return ship.PrimaryPart
	end
	local hull = ship:FindFirstChild("HullRoot", true)
	if hull and hull:IsA("BasePart") then
		ship.PrimaryPart = hull
		return hull
	end
	return nil
end

local function getPilotAnchor(ship: Model): BasePart?
	local anchor = ship:FindFirstChild("PilotAnchor", true)
	if anchor and anchor:IsA("BasePart") then
		return anchor
	end
	return getHullRoot(ship)
end

local function getBodyById(bodyId: string?): any
	if not bodyId or #bodyId == 0 then
		return nil
	end
	local body = SolarSystemService.GetPlanet(bodyId)
	if body then
		return body
	end
	if planetRegistry and type(planetRegistry.GetBody) == "function" then
		return planetRegistry.GetBody(bodyId)
	end
	return nil
end

local function getBodyWorldCF(body: any): CFrame
	if not body then
		return CFrame.new()
	end
	if typeof(body.WorldCF) == "CFrame" then
		return body.WorldCF
	end
	if typeof(body.Center) == "Vector3" then
		return CFrame.new(body.Center)
	end
	return CFrame.new()
end

local function getBodyVelocity(body: any, worldPos: Vector3?): Vector3
	if not body then
		return Vector3.zero
	end
	if worldPos and orbitalMechanics and type(orbitalMechanics.GetSurfacePointVelocity) == "function" and body.KinematicState then
		local ok, vel = pcall(orbitalMechanics.GetSurfacePointVelocity, body.KinematicState, worldPos)
		if ok and typeof(vel) == "Vector3" then
			return vel
		end
	end
	if typeof(body.Velocity) == "Vector3" then
		return body.Velocity
	end
	return Vector3.zero
end

local function setFlightConstraintsEnabled(ship: Model, enabled: boolean)
	for _, desc in ship:GetDescendants() do
		if desc:IsA("LinearVelocity") or desc:IsA("AlignOrientation") or desc:IsA("VectorForce") then
			desc.Enabled = enabled
		end
	end
end

local function allocateSlot(userId: number): number
	if slotIndexByUserId[userId] then
		return slotIndexByUserId[userId]
	end
	local idx = 1
	while occupiedSlots[idx] do
		idx += 1
	end
	occupiedSlots[idx] = true
	slotIndexByUserId[userId] = idx
	return idx
end

local function releaseSlot(userId: number)
	local idx = slotIndexByUserId[userId]
	if idx then
		occupiedSlots[idx] = nil
		slotIndexByUserId[userId] = nil
	end
end

local function buildAlignedCFrame(pos: Vector3, upDir: Vector3, desiredForward: Vector3): CFrame
	local up = if upDir.Magnitude > 1e-4 then upDir.Unit else Vector3.yAxis
	local fwd = desiredForward - up * desiredForward:Dot(up)
	if fwd.Magnitude < 1e-3 then
		local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
		fwd = ref:Cross(up)
	end
	fwd = fwd.Unit
	local right = fwd:Cross(up).Unit
	return CFrame.fromMatrix(pos, right, up, -fwd)
end

local function computeInitialSpawnPlacement(slotIndex: number): (CFrame, string?, CFrame?)
	local vp = getBodyById("verdant_prime")
	local offsetY = shipConfig.LandingOffsetY or 5.2

	if not vp then
		return CFrame.new(0, 50, 0), nil, nil
	end

	local bodyCF = getBodyWorldCF(vp)
	local baseRadius = vp.StarterPlateauRadius or vp.Radius or 832

	-- Derive exact tangent frame from live SpawnLocation on verdant_prime so the ship
	-- always parks ~28 studs away in clear view at a heroic 3/4 angle facing the pad.
	local spawnWorldCF: CFrame
	if type(SolarSystemService.GetSpawnCFrame) == "function" then
		local scf = SolarSystemService.GetSpawnCFrame()
		spawnWorldCF = scf
	else
		spawnWorldCF = bodyCF * CFrame.new(0, baseRadius + 1.5, 22)
	end

	local spawnRight = spawnWorldCF.RightVector
	local spawnFwd = spawnWorldCF.LookVector
	local spawnUp = spawnWorldCF.UpVector

	local worldCandidate: Vector3
	local worldFwd: Vector3
	if slotIndex == 1 then
		-- Parked on the outpost landing pad, ~30 studs ahead of the pilot. The old spot
		-- (right * 24) put half the hull inside the outpost shelter.
		worldCandidate = spawnWorldCF.Position + spawnFwd * 30 + spawnUp * 26
		-- Heroic 3/4 angle facing back toward the arriving pilot
		worldFwd = (-spawnFwd * 0.8 + spawnRight * 0.6).Unit
	else
		local idx = slotIndex - 2
		local angle = (idx % 8) * (math.pi / 4)
		local ring = math.floor(idx / 8)
		local ringR = 52 + ring * 26
		local radialOff = (spawnRight * math.cos(angle) + spawnFwd * math.sin(angle)) * ringR
		worldCandidate = spawnWorldCF.Position + radialOff + spawnUp * 26
		worldFwd = (-radialOff).Unit
	end

	local safeCF, _, hitBodyId, hitLocalCF = SolarSystemService.FindSafeLandingCFrame(
		worldCandidate,
		nil,
		180,
		offsetY,
		worldFwd
	)

	if safeCF then
		local resolvedBodyId = hitBodyId or vp.Id or "verdant_prime"
		local resolvedBody = getBodyById(resolvedBodyId) or vp
		local resolvedLocalCF = hitLocalCF or getBodyWorldCF(resolvedBody):ToObjectSpace(safeCF)
		return safeCF, resolvedBodyId, resolvedLocalCF
	end

	local localCand = bodyCF:PointToObjectSpace(worldCandidate)
	local fallbackLocalDir = localCand.Unit
	local fallbackLocalPos = fallbackLocalDir * (baseRadius + offsetY + 1.5)
	local fallbackLocalFwd = bodyCF:VectorToObjectSpace(worldFwd)
	local fallbackLocalCF = buildAlignedCFrame(fallbackLocalPos, fallbackLocalDir, fallbackLocalFwd)
	return bodyCF * fallbackLocalCF, vp.Id or "verdant_prime", fallbackLocalCF
end

-- Clients re-place server-moved (anchored) ships from a body id + body-local CFrame, because a
-- client's floating-origin frame can differ from the server's (world-up aligned far from spawn,
-- moon / planet frames, free space). Raw world coordinates only agree near the spawn.
local function publishBodyLocal(ship: Model, bodyId: string?, localCF: CFrame?)
	if bodyId and localCF then
		ship:SetAttribute("SrvBodyId", bodyId)
		ship:SetAttribute("SrvLocalCF", localCF)
	else
		ship:SetAttribute("SrvBodyId", "")
	end
end

-- A client tells the server where something of its own is (ship, character) as body + body-local
-- CFrame; this turns that into the server's world frame. Returns nil if the payload is unusable.
local function clientBodyLocalToWorld(payload: any): (CFrame?, any)
	if type(payload) ~= "table" or type(payload.BodyId) ~= "string" or typeof(payload.LocalCF) ~= "CFrame" then
		return nil, nil
	end
	local p = (payload.LocalCF :: CFrame).Position
	if p ~= p or p.Magnitude > 1e7 then
		return nil, nil
	end
	local body = getBodyById(payload.BodyId)
	if not body then
		return nil, nil
	end
	return getBodyWorldCF(body) * payload.LocalCF, body
end

-- Live server-frame CFrame of a landed ship, from its body lock (the replicated pivot of a ship
-- on a moving body is only refreshed ~10x a second).
local function landedShipCF(userId: number, ship: Model): CFrame
	local body = getBodyById(landedBodyIdByUserId[userId])
	local localCF = landedLocalCFByUserId[userId]
	if body and localCF then
		return getBodyWorldCF(body) * localCF
	end
	return ship:GetPivot()
end

local function lockShipToBody(userId: number, ship: Model, bodyId: string?, localCF: CFrame?)
	landedBodyIdByUserId[userId] = bodyId
	landedLocalCFByUserId[userId] = localCF
	ship:SetAttribute("LandedBodyId", bodyId or "")
	publishBodyLocal(ship, bodyId, localCF)
end

local function syncShipState(player: Player, ship: Model)
	local state = ship:GetAttribute("ShipState") or "Landed"
	local pilotId = ship:GetAttribute("PilotUserId") or 0
	ProfileService.SyncToClient(player, {
		ShipState = state,
		IsPiloting = (pilotId == player.UserId),
	})
end

local function restoreCharacterFromCockpit(player: Player)
	local userId = player.UserId
	local weld = seatWeldsByUserId[userId]
	if weld then
		weld:Destroy()
		seatWeldsByUserId[userId] = nil
	end
	local character = player.Character
	if character then
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if humanoid then
			humanoid.PlatformStand = false
		end
		local saved = savedCollisionsByUserId[userId]
		if saved then
			for part, origCollide in pairs(saved) do
				if part and part.Parent then
					part.CanCollide = origCollide
				end
			end
		else
			for _, desc in character:GetDescendants() do
				if desc:IsA("BasePart") and desc.Name ~= "HumanoidRootPart" then
					desc.CanCollide = true
				end
			end
		end
	end
	savedCollisionsByUserId[userId] = nil
end

local function easeOutQuad(t: number): number
	local inv = 1 - math.clamp(t, 0, 1)
	return 1 - inv * inv
end

function ShipService.GetPlayerShip(player: Player): Model?
	return shipsByUserId[player.UserId]
end

function ShipService.HandleBoard(player: Player, ship: Model, payload: any)
	if ship:GetAttribute("OwnerUserId") ~= player.UserId then
		return
	end
	if (ship:GetAttribute("PilotUserId") or 0) ~= 0 then
		return
	end
	local character = player.Character
	if not character then
		return
	end
	local hrp = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not hrp or not hrp:IsA("BasePart") or not humanoid or humanoid.Health <= 0 then
		return
	end
	local hull = getHullRoot(ship)
	local anchor = getPilotAnchor(ship)
	if not hull or not anchor then
		return
	end
	local maxRange = (shipConfig.BoardRange or 28) + 10
	local clientHrpCF = clientBodyLocalToWorld(payload)
	local hrpPos = if clientHrpCF then clientHrpCF.Position else hrp.Position
	if (hrpPos - landedShipCF(player.UserId, ship).Position).Magnitude > maxRange then
		return
	end

	local savedCollisions: { [BasePart]: boolean } = {}
	for _, desc in character:GetDescendants() do
		if desc:IsA("BasePart") then
			savedCollisions[desc] = desc.CanCollide
			desc.CanCollide = false
		end
	end
	savedCollisionsByUserId[player.UserId] = savedCollisions
	humanoid.PlatformStand = true
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero
	hrp.CFrame = anchor.CFrame

	local weld = Instance.new("WeldConstraint")
	weld.Name = "PilotSeatWeld"
	weld.Part0 = anchor
	weld.Part1 = hrp
	weld.Parent = anchor
	seatWeldsByUserId[player.UserId] = weld

	if not hull.Anchored then
		pcall(function()
			hull:SetNetworkOwner(player)
		end)
	end

	ship:SetAttribute("PilotUserId", player.UserId)
	ship:SetAttribute("RampOpen", false)
	local prompt = hull:FindFirstChildOfClass("ProximityPrompt")
	if prompt then
		prompt.Enabled = false
	end
	syncShipState(player, ship)
end

-- Moving-frame smooth vertical liftoff along live radialUp relative to orbiting body.WorldCF
function ShipService.HandleTakeoff(player: Player, ship: Model)
	local userId = player.UserId
	if ship:GetAttribute("PilotUserId") ~= userId then
		return
	end
	if landingInProgress[userId] then
		return
	end
	if ship:GetAttribute("ShipState") == "Flying" then
		return
	end
	local hull = getHullRoot(ship)
	if not hull then
		return
	end

	landingInProgress[userId] = true
	ship:SetAttribute("ShipState", "TakingOff")
	ship:SetAttribute("RampOpen", false)
	syncShipState(player, ship)

	local bodyId = landedBodyIdByUserId[userId]
	local body = getBodyById(bodyId)
	if not body then
		local nearest = SolarSystemService.GetNearestPlanet(hull.Position)
		body = nearest
		bodyId = if nearest then nearest.Id else nil
	end

	local liftDist = shipConfig.TakeoffHeight or 24
	local duration = shipConfig.TakeoffDuration or 0.9
	local bodyCF0 = getBodyWorldCF(body)
	local startLocalCF = landedLocalCFByUserId[userId] or bodyCF0:ToObjectSpace(ship:GetPivot())

	local localUp: Vector3
	if body and body.IsSpherical and startLocalCF.Position.Magnitude > 1 then
		localUp = startLocalCF.Position.Unit
	else
		localUp = Vector3.yAxis
	end

	local elapsed = 0
	local lastWorldCF = ship:GetPivot()
	while elapsed < duration do
		local dt = RunService.Heartbeat:Wait()
		if not ship.Parent or ship:GetAttribute("PilotUserId") ~= userId then
			landingInProgress[userId] = nil
			return
		end
		elapsed += dt
		local alpha = easeOutQuad(elapsed / duration)
		local curLocalCF = startLocalCF + localUp * (liftDist * alpha)
		local curWorldCF = if body then (getBodyWorldCF(body) * curLocalCF) else curLocalCF
		ship:PivotTo(curWorldCF)
		if body then
			publishBodyLocal(ship, bodyId, curLocalCF)
		end
		lastWorldCF = curWorldCF
	end

	landingInProgress[userId] = nil
	if not ship.Parent or ship:GetAttribute("PilotUserId") ~= userId then
		return
	end

	-- Clear landed lock and inherit live orbital velocity so ship rises smoothly in planet rest frame
	lockShipToBody(userId, ship, nil, nil)

	local bodyVel = getBodyVelocity(body, lastWorldCF.Position)
	ship:PivotTo(lastWorldCF)
	hull.Anchored = false
	hull.AssemblyLinearVelocity = bodyVel
	hull.AssemblyAngularVelocity = Vector3.zero

	local safeMass = hull.AssemblyMass
	if safeMass ~= safeMass or safeMass == math.huge or safeMass <= 0 then
		safeMass = hull:GetMass()
	end
	for _, desc in ship:GetDescendants() do
		if desc:IsA("AlignOrientation") then
			desc.CFrame = lastWorldCF.Rotation
		elseif desc:IsA("LinearVelocity") then
			desc.VectorVelocity = bodyVel
		elseif desc:IsA("VectorForce") then
			desc.Force = Vector3.new(0, safeMass * workspace.Gravity, 0)
		end
	end

	pcall(function()
		hull:SetNetworkOwner(player)
	end)
	setFlightConstraintsEnabled(ship, true)
	ship:SetAttribute("ShipState", "Flying")
	ship:SetAttribute("PulseActive", false)
	syncShipState(player, ship)
end

-- Body-local interpolated landing onto any orbiting planet, moon, or moving station
function ShipService.HandleLand(player: Player, ship: Model, _payload: any): boolean
	local userId = player.UserId
	if ship:GetAttribute("PilotUserId") ~= userId then
		return false
	end
	if landingInProgress[userId] then
		return false
	end
	if ship:GetAttribute("ShipState") ~= "Flying" then
		return true
	end
	local hull = getHullRoot(ship)
	if not hull then
		return false
	end

	-- Where the ship is, from the pilot's client (body-local, frame independent). The replicated hull
	-- position is in the client's floating-origin frame, which only matches the server's near spawn.
	local shipWorldCF: CFrame = clientBodyLocalToWorld(_payload) or ship:GetPivot()
	local probePos = shipWorldCF.Position
	local maxAlt = shipConfig.MaxLandingAltitude or 240
	local offsetY = shipConfig.LandingOffsetY or 5.2
	local ignoreList: { Instance } = { ship }
	if player.Character then
		table.insert(ignoreList, player.Character)
	end

	local finalWorldCF, _, hitBodyId, hitLocalCF = SolarSystemService.FindSafeLandingCFrame(
		probePos,
		ignoreList,
		maxAlt,
		offsetY,
		shipWorldCF.LookVector
	)
	if not finalWorldCF then
		return false
	end

	local body = getBodyById(hitBodyId)
	if not body then
		local nearest = SolarSystemService.GetNearestPlanet(finalWorldCF.Position)
		body = nearest
		hitBodyId = if nearest then nearest.Id else nil
	end

	-- Reject landing on non-landable bodies (GasGiant / IceGiant / Star)
	if body and body.IsLandable == false then
		return false
	end

	local bodyCF0 = getBodyWorldCF(body)
	local startLocalCF = if body then bodyCF0:ToObjectSpace(shipWorldCF) else shipWorldCF
	local targetLocalCF = hitLocalCF or (if body then bodyCF0:ToObjectSpace(finalWorldCF) else finalWorldCF)

	landingInProgress[userId] = true
	ship:SetAttribute("ShipState", "Landing")
	ship:SetAttribute("GearDeployed", true)
	ship:SetAttribute("PulseActive", false)
	setFlightConstraintsEnabled(ship, false)
	hull.AssemblyLinearVelocity = Vector3.zero
	hull.AssemblyAngularVelocity = Vector3.zero
	hull.Anchored = true
	syncShipState(player, ship)

	local dist = (targetLocalCF.Position - startLocalCF.Position).Magnitude
	local maxDur = shipConfig.LandingDuration or 1.45
	local duration = math.clamp(dist / 70, 0.45, maxDur)

	local elapsed = 0
	while elapsed < duration do
		local dt = RunService.Heartbeat:Wait()
		if not ship.Parent then
			landingInProgress[userId] = nil
			return false
		end
		elapsed += dt
		local alpha = easeOutQuad(elapsed / duration)
		local curLocalCF = startLocalCF:Lerp(targetLocalCF, alpha)
		local curWorldCF = if body then (getBodyWorldCF(body) * curLocalCF) else curLocalCF
		ship:PivotTo(curWorldCF)
		if body then
			publishBodyLocal(ship, hitBodyId, curLocalCF)
		end
	end

	if ship.Parent then
		local lockedWorldCF = if body then (getBodyWorldCF(body) * targetLocalCF) else targetLocalCF
		ship:PivotTo(lockedWorldCF)
		lockShipToBody(userId, ship, hitBodyId, targetLocalCF)
		ship:SetAttribute("ShipState", "Landed")
		ship:SetAttribute("GearDeployed", true)
		ship:SetAttribute("PulseActive", false)
		ship:SetAttribute("Throttle01", 0)
		if body and body.Id then
			ProfileService.SetLastPlanet(player, body.Id)
		end
		syncShipState(player, ship)
	end

	landingInProgress[userId] = nil
	return true
end

function ShipService.HandleExit(player: Player, ship: Model, payload: any)
	local userId = player.UserId
	if ship:GetAttribute("PilotUserId") ~= userId then
		return
	end
	if landingInProgress[userId] then
		return
	end
	if ship:GetAttribute("ShipState") == "Flying" then
		if not ShipService.HandleLand(player, ship, payload) then
			return
		end
	end

	local hull = getHullRoot(ship)
	restoreCharacterFromCockpit(player)

	if hull then
		setFlightConstraintsEnabled(ship, false)
		hull.Anchored = true
		local character = player.Character
		local hrp = character and character:FindFirstChild("HumanoidRootPart")
		if hrp and hrp:IsA("BasePart") then
			local exitOff = if typeof(shipConfig.ExitOffset) == "Vector3" then shipConfig.ExitOffset else Vector3.new(11, 2.5, 0)
			local hullCF = landedShipCF(userId, ship)
			local sidePos = (hullCF * CFrame.new(exitOff)).Position
			local ignoreList: { Instance } = { ship }
			if character then
				table.insert(ignoreList, character)
			end
			-- face the ship after stepping out: the follow camera then sits on the far side of the
			-- character instead of inside the hull (ship parts don't block the camera)
			local faceShip = hullCF.Position - sidePos
			local safeGroundCF = SolarSystemService.FindSafeLandingCFrame(sidePos, ignoreList, 80, 4.5, if faceShip.Magnitude > 0.1 then faceShip.Unit else hullCF.LookVector)
			local exitCF = safeGroundCF or (hullCF * CFrame.new(exitOff))
			hrp.CFrame = exitCF
			-- tell the client where that is relative to the body, so it can place its own character
			local exitBody = getBodyById(landedBodyIdByUserId[userId])
			if exitBody then
				ship:SetAttribute("ExitBodyId", exitBody.Id)
				ship:SetAttribute("ExitLocalCF", getBodyWorldCF(exitBody):ToObjectSpace(exitCF))
				ship:SetAttribute("ExitSeq", (ship:GetAttribute("ExitSeq") or 0) + 1)
			end
			-- On-foot characters ride moving bodies via rigid deltaCF transport in SphericalGravityController
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.AssemblyAngularVelocity = Vector3.zero
		end
		local prompt = hull:FindFirstChildOfClass("ProximityPrompt")
		if prompt then
			prompt.Enabled = true
		end
	end

	ship:SetAttribute("PilotUserId", 0)
	ship:SetAttribute("ShipState", "Landed")
	ship:SetAttribute("PulseActive", false)
	ship:SetAttribute("Throttle01", 0)
	syncShipState(player, ship)
end

function ShipService.HandleRecall(player: Player, ship: Model, payload: any)
	local userId = player.UserId
	if ship:GetAttribute("OwnerUserId") ~= userId then
		return
	end
	if (ship:GetAttribute("PilotUserId") or 0) ~= 0 then
		return
	end
	if landingInProgress[userId] then
		return
	end
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	local hull = getHullRoot(ship)
	if not hrp or not hrp:IsA("BasePart") or not hull then
		return
	end

	-- the character's position from its own client (body-local), see clientBodyLocalToWorld
	local hrpCF: CFrame = clientBodyLocalToWorld(payload) or hrp.CFrame
	local radialUp, nearestBody = SolarSystemService.GetRadialUp(hrpCF.Position)
	local offsetY = shipConfig.LandingOffsetY or 5.2
	local ignoreList: { Instance } = { ship }
	if character then
		table.insert(ignoreList, character)
	end

	local fwd = hrpCF.LookVector - radialUp * hrpCF.LookVector:Dot(radialUp)
	if fwd.Magnitude < 0.01 then
		fwd = Vector3.new(0, 0, -1)
	else
		fwd = fwd.Unit
	end
	local recallDist = shipConfig.RecallForwardOffset or 30

	local landingCF: CFrame? = nil
	local hitBodyId: string? = nil
	local hitLocalCF: CFrame? = nil

	for _, deg in { 0, 45, -45, 90, -90, 180 } do
		local dir = (CFrame.fromAxisAngle(radialUp, math.rad(deg)):VectorToWorldSpace(fwd)) * recallDist
		local probe = hrpCF.Position + dir + radialUp * 26
		local found, _, bId, locCF = SolarSystemService.FindSafeLandingCFrame(probe, ignoreList, 160, offsetY, fwd)
		if found then
			landingCF = found
			hitBodyId = bId
			hitLocalCF = locCF
			break
		end
	end

	if not landingCF then
		landingCF = buildAlignedCFrame(hrpCF.Position + fwd * recallDist + radialUp * offsetY, radialUp, fwd)
	end

	local body = getBodyById(hitBodyId) or nearestBody
	local resolvedId = if body then body.Id else nil
	local resolvedLocal = hitLocalCF or (if body then getBodyWorldCF(body):ToObjectSpace(landingCF :: CFrame) else nil)

	setFlightConstraintsEnabled(ship, false)
	hull.AssemblyLinearVelocity = Vector3.zero
	hull.AssemblyAngularVelocity = Vector3.zero
	hull.Anchored = true
	ship:PivotTo(landingCF :: CFrame)
	lockShipToBody(userId, ship, resolvedId, resolvedLocal)
	ship:SetAttribute("ShipState", "Landed")
	ship:SetAttribute("GearDeployed", true)
	ship:SetAttribute("PulseActive", false)
	ship:SetAttribute("Throttle01", 0)
	syncShipState(player, ship)
end

local function ensureShipTemplate(): Model?
	local assetsFolder = ReplicatedStorage:FindFirstChild("Assets")
	local template = assetsFolder and assetsFolder:FindFirstChild("StarterStarship")
	if template and template:IsA("Model") then
		return template
	end
	-- Safety runtime fallback: build Vanguard MK-II on demand if not pre-installed
	local toolsFolder = ServerScriptService:FindFirstChild("Tools")
	local builderMod = toolsFolder and toolsFolder:FindFirstChild("ShipModelBuilder")
	if builderMod and builderMod:IsA("ModuleScript") then
		local ok, builder = pcall(require, builderMod)
		if ok and type(builder) == "table" and type(builder.BuildAndInstall) == "function" then
			return builder.BuildAndInstall()
		end
	end
	assetsFolder = ReplicatedStorage:WaitForChild("Assets", 15)
	template = assetsFolder and assetsFolder:WaitForChild("StarterStarship", 15)
	return if template and template:IsA("Model") then template else nil
end

function ShipService.SpawnShipForPlayer(player: Player): Model?
	local existing = shipsByUserId[player.UserId]
	if existing and existing.Parent then
		return existing
	end
	local template = ensureShipTemplate()
	if not template then
		return nil
	end

	local ship = template:Clone()
	ship.Name = player.Name .. "_Starship"
	ship.ModelStreamingMode = Enum.ModelStreamingMode.Persistent
	ship:SetAttribute("OwnerUserId", player.UserId)
	ship:SetAttribute("ShipState", "Landed")
	ship:SetAttribute("PilotUserId", 0)
	ship:SetAttribute("PulseActive", false)
	ship:SetAttribute("GearDeployed", true)
	ship:SetAttribute("RampOpen", false)
	ship:SetAttribute("Throttle01", 0)

	local hull = getHullRoot(ship)
	if hull then
		hull.Anchored = true
		setFlightConstraintsEnabled(ship, false)
		local prompt = hull:FindFirstChildOfClass("ProximityPrompt")
		if prompt then
			prompt.Enabled = true
			-- Boarding through the prompt is sent by the client (StarshipController) with its
			-- body-local position: the server's own view of the character is in the client's frame,
			-- which differs from the server frame away from spawn, so a server-side Triggered
			-- handler rejected boarding on moons/planets and far from spawn.
		end
	end

	local slotIndex = allocateSlot(player.UserId)
	local spawnCF, bodyId, localCF = computeInitialSpawnPlacement(slotIndex)
	ship:PivotTo(spawnCF)
	lockShipToBody(player.UserId, ship, bodyId, localCF)
	ship.Parent = shipsFolder
	shipsByUserId[player.UserId] = ship
	syncShipState(player, ship)
	return ship
end

function ShipService.OnPlayerAdded(player: Player)
	ShipService.SpawnShipForPlayer(player)
	player.CharacterAdded:Connect(function(character: Model)
		local humanoid = character:WaitForChild("Humanoid", 10)
		if humanoid and humanoid:IsA("Humanoid") then
			humanoid.Died:Connect(function()
				local ship = shipsByUserId[player.UserId]
				if ship and ship:GetAttribute("PilotUserId") == player.UserId then
					restoreCharacterFromCockpit(player)
					local hull = getHullRoot(ship)
					if hull then
						setFlightConstraintsEnabled(ship, false)
						hull.Anchored = true
						local prompt = hull:FindFirstChildOfClass("ProximityPrompt")
						if prompt then
							prompt.Enabled = true
						end
					end
					ship:SetAttribute("PilotUserId", 0)
					ship:SetAttribute("ShipState", "Landed")
					ship:SetAttribute("GearDeployed", true)
					ship:SetAttribute("PulseActive", false)
					ship:SetAttribute("Throttle01", 0)
				end
			end)
		end
	end)
end

function ShipService.OnPlayerRemoving(player: Player)
	local userId = player.UserId
	restoreCharacterFromCockpit(player)
	landingInProgress[userId] = nil
	landedBodyIdByUserId[userId] = nil
	landedLocalCFByUserId[userId] = nil
	local ship = shipsByUserId[userId]
	if ship then
		ship:Destroy()
		shipsByUserId[userId] = nil
	end
	releaseSlot(userId)
end

function ShipService.Init()
	if initialized then
		return
	end
	initialized = true
	loadSharedModules()

	local existingFolder = workspace:FindFirstChild("PlayerShips")
	if existingFolder and existingFolder:IsA("Folder") then
		shipsFolder = existingFolder
	else
		local folder = Instance.new("Folder")
		folder.Name = "PlayerShips"
		folder.Parent = workspace
		shipsFolder = folder
	end

	-- Rigidly move all Landed ships with their orbiting/rotating body
	local lastLandedSync: { [Model]: number } = setmetatable({}, { __mode = "k" }) :: any
	RunService.Heartbeat:Connect(function()
		for userId, ship in pairs(shipsByUserId) do
			if ship.Parent and not landingInProgress[userId] and ship:GetAttribute("ShipState") == "Landed" then
				local bodyId = landedBodyIdByUserId[userId]
				local localCF = landedLocalCFByUserId[userId]
				if bodyId and localCF then
					local body = getBodyById(bodyId)
					if body then
						-- Clients place landed ships themselves from SrvBodyId/SrvLocalCF, and every server
						-- write replicates and overrides that placement until their next frame (the ship
						-- flickered to server coordinates, breaking walking on it and range checks). Server
						-- logic reads landedShipCF(), so only ships on the server's own base body (static
						-- in its frame) are kept in sync here, and only when they actually moved.
						local now = os.clock()
						if bodyId == "verdant_prime" and now - (lastLandedSync[ship] or 0) >= 0.1 then
							local target = getBodyWorldCF(body) * localCF
							local cur = ship:GetPivot()
							if (cur.Position - target.Position).Magnitude > 0.05 or cur.LookVector:Dot(target.LookVector) < 0.999999 then
								lastLandedSync[ship] = now
								ship:PivotTo(target)
							end
						end
					end
				end
			end
		end
	end)

	-- Re-anchor landed ships safely if star system is regenerated in TestingMode
	if planetRegistry and planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated:IsA("BindableEvent") then
		planetRegistry.SystemRegenerated.Event:Connect(function()
			for userId, ship in pairs(shipsByUserId) do
				if ship.Parent and ship:GetAttribute("ShipState") == "Landed" then
					local bodyId = landedBodyIdByUserId[userId]
					if not bodyId or not getBodyById(bodyId) then
						local slotIdx = slotIndexByUserId[userId] or 1
						local newCF, newBodyId, newLocalCF = computeInitialSpawnPlacement(slotIdx)
						ship:PivotTo(newCF)
						lockShipToBody(userId, ship, newBodyId, newLocalCF)
					end
				end
			end
		end)
	end

	local shipActionRemote = getShipActionRemote()
	if not shipActionRemote then
		return
	end

	shipActionRemote.OnServerEvent:Connect(function(player: Player, action: any, payload: any)
		if type(action) ~= "string" then
			return
		end
		local ship = shipsByUserId[player.UserId]
		if not ship or not ship.Parent then
			return
		end

		if action == "Board" then
			ShipService.HandleBoard(player, ship, payload)
		elseif action == "Takeoff" then
			ShipService.HandleTakeoff(player, ship)
		elseif action == "Land" then
			ShipService.HandleLand(player, ship, payload)
		elseif action == "Exit" then
			ShipService.HandleExit(player, ship, payload)
		elseif action == "Recall" or action == "Summon" then
			ShipService.HandleRecall(player, ship, payload)
		elseif action == "PulseState" or action == "Pulse" then
			if ship:GetAttribute("PilotUserId") == player.UserId and ship:GetAttribute("ShipState") == "Flying" then
				ship:SetAttribute("PulseActive", payload == true)
			end
		elseif action == "ToggleGear" then
			if ship:GetAttribute("PilotUserId") == player.UserId then
				local state = ship:GetAttribute("ShipState")
				if state == "Flying" then
					local nextVal = if type(payload) == "boolean"
						then payload
						else not (ship:GetAttribute("GearDeployed") == true)
					ship:SetAttribute("GearDeployed", nextVal)
				elseif state == "Landed" then
					ship:SetAttribute("GearDeployed", true)
				end
			end
		elseif action == "ToggleRamp" then
			if ship:GetAttribute("OwnerUserId") == player.UserId and ship:GetAttribute("ShipState") == "Landed" then
				local nextVal = if type(payload) == "boolean"
					then payload
					else not (ship:GetAttribute("RampOpen") == true)
				ship:SetAttribute("RampOpen", nextVal)
			end
		elseif action == "ThrottleSync" then
			if ship:GetAttribute("PilotUserId") == player.UserId and type(payload) == "number" then
				ship:SetAttribute("Throttle01", math.clamp(payload, 0, 1))
			end
		end
	end)
end

return ShipService

