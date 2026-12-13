--!strict
-- ReferenceFrameController.luau
-- Multiplayer-safe orbital reference frame engine.
-- Synchronizes deterministic Keplerian orbits from replicated epoch/seed/timeScale,
-- selects the active Dominant Reference Body (Hill-sphere hierarchy: Moons/Stations > Planets),
-- and computes exact per-frame rigid frame transport DeltaCF & orbital velocity.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local ReferenceFrameController = {}
local LocalPlayer = Players.LocalPlayer

local RENDER_BIND_NAME = "ReferenceFrameStep"
local MAX_SAFE_DELTA_POS = 600 -- Guard against huge single-frame jumps on teleport or system regen

local planetRegistry: any = nil
local orbitalMechanics: any = nil
local remotes: any = nil
local starshipController: any = nil
local testingModeController: any = nil

local initialized = false
local currentSeed: number = 4207
local currentEpoch: number = 0
local serverTimeScale: number = 1.0
local timeScaleOverride: number? = nil
local localTimeOffset: number = 0
local currentForcedStarClass: string? = nil
local currentSimTime: number = 0
local stepCounter: number = 0

local activeBody: any = nil
local activeDeltaCF: CFrame = CFrame.identity
local activeOrbitalVelocity: Vector3 = Vector3.zero
local activeBlendAlpha: number = 0

local prevBodyCFs: { [string]: CFrame } = {}
local bodyDeltaCFs: { [string]: CFrame } = {}

-- Floating origin
local Constants = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("AstrophysicsConstants"))
local RECENTER_DIST = Constants.FRAME_RECENTER_DIST
local LOCK_MARGIN = Constants.FRAME_BODY_LOCK_MARGIN
ReferenceFrameController.FrameShifted = Instance.new("BindableEvent") -- (transformFn, rotDelta, newSpec)
local frameShiftCount = 0
local frameReportRemote: RemoteEvent? = nil
local lastFrameReportKey = ""

local function smoothstep(t: number): number
	local c = math.clamp(t, 0, 1)
	return c * c * (3 - 2 * c)
end

local function normalizeStarClass(val: any): string?
	if type(val) == "string" and val ~= "" then
		return val
	end
	return nil
end

local function getActiveTimeScale(): number
	if timeScaleOverride ~= nil then
		return timeScaleOverride
	end
	return serverTimeScale
end

local function computeSimTime(): number
	local scale = getActiveTimeScale()
	if orbitalMechanics and orbitalMechanics.GetSimTime then
		return orbitalMechanics.GetSimTime(currentEpoch, scale, localTimeOffset)
	end
	return (workspace:GetServerTimeNow() - currentEpoch) * scale + localTimeOffset
end

local function resetFrameHistory()
	table.clear(prevBodyCFs)
	table.clear(bodyDeltaCFs)
	activeDeltaCF = CFrame.identity
	activeOrbitalVelocity = Vector3.zero
end

local function applySystemConfig(seed: number?, epoch: number?, timeScale: number?, forcedStarClass: any?)
	local seedChanged = false
	local classChanged = false

	if type(epoch) == "number" and epoch ~= currentEpoch then
		currentEpoch = epoch
		if timeScaleOverride == nil then
			localTimeOffset = 0
		end
	end

	if type(timeScale) == "number" and timeScale >= 0 then
		serverTimeScale = timeScale
	end

	local nextSeed = if type(seed) == "number" then seed else currentSeed
	local nextClass = if forcedStarClass ~= nil then normalizeStarClass(forcedStarClass) else currentForcedStarClass

	if nextSeed ~= currentSeed then
		currentSeed = nextSeed
		seedChanged = true
	end
	if nextClass ~= currentForcedStarClass then
		currentForcedStarClass = nextClass
		classChanged = true
	end

	if (seedChanged or classChanged) and planetRegistry and planetRegistry.RegenerateSystem then
		local regSeed = planetRegistry.Seed
		local regClass = if planetRegistry.Star then planetRegistry.Star.SpectralClass else nil
		local needsRegen = (regSeed ~= currentSeed)
			or (currentForcedStarClass ~= nil and regClass ~= currentForcedStarClass)
			or (classChanged and currentForcedStarClass == nil)
		if needsRegen then
			resetFrameHistory()
			planetRegistry.RegenerateSystem(currentSeed, currentForcedStarClass)
			currentSimTime = computeSimTime()
			if planetRegistry.StepOrbits then
				planetRegistry.StepOrbits(currentSimTime)
			end
		end
	end
end

local function readInitialAttributes()
	local attrSeed = ReplicatedStorage:GetAttribute("SystemSeed")
	local attrEpoch = ReplicatedStorage:GetAttribute("SystemEpoch")
	local attrScale = ReplicatedStorage:GetAttribute("OrbitTimeScale")
	local attrClass = ReplicatedStorage:GetAttribute("ForcedStarClass")

	if type(attrEpoch) == "number" then
		currentEpoch = attrEpoch
	elseif planetRegistry and type(planetRegistry.Epoch) == "number" and planetRegistry.Epoch > 0 then
		currentEpoch = planetRegistry.Epoch
	else
		currentEpoch = workspace:GetServerTimeNow()
	end

	if type(attrScale) == "number" then
		serverTimeScale = attrScale
	elseif planetRegistry and type(planetRegistry.TimeScale) == "number" then
		serverTimeScale = planetRegistry.TimeScale
	else
		serverTimeScale = 1.0
	end

	if type(attrSeed) == "number" then
		currentSeed = attrSeed
	elseif planetRegistry and type(planetRegistry.Seed) == "number" then
		currentSeed = planetRegistry.Seed
	end

	currentForcedStarClass = normalizeStarClass(attrClass)
end

local function getTrackingPosition(): Vector3?
	local camera = workspace.CurrentCamera
	if testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode() then
		return if camera then camera.CFrame.Position else nil
	end

	if starshipController and starshipController.IsPiloting and starshipController.IsPiloting() then
		local ship = starshipController.GetPilotedShip and starshipController.GetPilotedShip()
		if ship then
			local root = ship.PrimaryPart or ship:FindFirstChild("HullRoot")
			if root and root:IsA("BasePart") then
				return root.Position
			end
		end
	end

	local char = LocalPlayer and LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if hrp and hrp:IsA("BasePart") then
		return hrp.Position
	end

	return if camera then camera.CFrame.Position else nil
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

local function lockMarginFor(body: any): number
	return math.max(LOCK_MARGIN, (body.Radius or 0) * 0.35, ((body.OuterAtmosphere or 0) - (body.Radius or 0)) * 2.5)
end

-- Carries everything this client simulates (character, piloted ship, camera) into a new frame
local function carryLocalObjects(transform: (Vector3, Vector3?) -> (Vector3, Vector3?), rotDelta: CFrame, skipCharacter: boolean?)
	local function carryCF(cf: CFrame): CFrame
		local p = transform(cf.Position, nil)
		return CFrame.new(p) * rotDelta * cf.Rotation
	end
	local function carryModel(model: Model)
		local root = model.PrimaryPart or model:FindFirstChild("HumanoidRootPart") or model:FindFirstChild("HullRoot")
		local pivot = model:GetPivot()
		local vel: Vector3? = nil
		if root and root:IsA("BasePart") then
			vel = root.AssemblyLinearVelocity
		end
		local pNew, vNew = transform(pivot.Position, vel or Vector3.zero)
		model:PivotTo(CFrame.new(pNew) * rotDelta * pivot.Rotation)
		if root and root:IsA("BasePart") and vNew then
			root.AssemblyLinearVelocity = vNew
			root.AssemblyAngularVelocity = rotDelta:VectorToWorldSpace(root.AssemblyAngularVelocity)
		end
	end

	local ship = starshipController and starshipController.IsPiloting and starshipController.IsPiloting()
		and starshipController.GetPilotedShip and starshipController.GetPilotedShip()
	if typeof(ship) == "Instance" and ship:IsA("Model") then
		carryModel(ship)
	else
		ship = nil
	end
	local char = LocalPlayer and LocalPlayer.Character
	if char and not skipCharacter and (not ship or not char:IsDescendantOf(ship)) then
		local hrp = char:FindFirstChild("HumanoidRootPart")
		-- A seated pilot is welded to the ship and already moved with it
		local hum = char:FindFirstChildOfClass("Humanoid")
		-- The pilot is welded into the cockpit (no Seat): it is part of the ship's assembly, which was
		-- already carried. Carrying it again moved the whole ship a second time on every frame switch,
		-- so the frame flipped back and forth and the world jittered/teleported while flying out.
		local inShipAssembly = ship ~= nil and hrp ~= nil and hrp:IsA("BasePart")
			and (hrp :: BasePart).AssemblyRootPart ~= nil and ((hrp :: BasePart).AssemblyRootPart :: BasePart):IsDescendantOf(ship)
		if hrp and not inShipAssembly and not (hum and hum.SeatPart and ship and hum.SeatPart:IsDescendantOf(ship)) then
			carryModel(char)
		end
	end
	local camera = workspace.CurrentCamera
	if camera then
		camera.CFrame = carryCF(camera.CFrame)
		camera.Focus = carryCF(camera.Focus)
	end
end

local function specKey(spec: any): string
	local a = "I"
	if spec.Align then
		local u = (spec.Align :: CFrame).UpVector
		a = string.format("%.3f,%.3f,%.3f", u.X, u.Y, u.Z)
	end
	return string.format("%s|%s|%d|%d|%d|%s", tostring(spec.RefId), if spec.Rotating then "R" else "F",
		math.floor(spec.OffX), math.floor(spec.OffY), math.floor(spec.OffZ), a)
end

-- Frame axes whose +Y is the given direction (expressed in the base body / inertial axes)
local function alignFor(up: Vector3): CFrame?
	if up.Y > 0.99999 then
		return nil
	end
	return CFrame.fromRotationBetweenVectors(Vector3.yAxis, up)
end

local ALIGN_STEP_COS = math.cos(math.rad(3)) -- re-align world up after ~3 degrees of travel
local SERVER_ZONE_STUDS = 3000 -- around the Verdant spawn the client keeps the server's exact frame

local function reportFrameToServer()
	if not frameReportRemote then
		return
	end
	local spec = planetRegistry.Frame
	local key = specKey(spec)
	if key ~= lastFrameReportKey then
		lastFrameReportKey = key
		local remote = frameReportRemote :: RemoteEvent
		remote:FireServer(spec.RefId, spec.Rotating, spec.OffX, spec.OffY, spec.OffZ, spec.Align ~= nil)
	end
end

-- The server places characters (spawn, respawn) in its own frame; world-up alignment is only
-- allowed once our character has settled, so it can never be placed in a rotated frame.
local characterSince = math.huge
local function alignAllowed(): boolean
	local char = LocalPlayer and LocalPlayer.Character
	return char ~= nil and char:FindFirstChild("HumanoidRootPart") ~= nil and (os.clock() - characterSince) > 3
end

local function applyFrameSpec(spec: any, skipCharacter: boolean?)
	local transform, rotDelta = planetRegistry.SetFrame(spec)
	frameShiftCount += 1
	carryLocalObjects(transform, rotDelta, skipCharacter)
	-- Body motion history is meaningless across a frame change
	resetFrameHistory()
	ReferenceFrameController.FrameShifted:Fire(transform, rotDelta, spec)
	reportFrameToServer()
end

-- Decide which frame the client should be in and switch if needed
local function updateFloatingOrigin(refPos: Vector3)
	if not planetRegistry.SetFrame then
		return
	end
	local bodies = planetRegistry.Bodies
	local cur = planetRegistry.Frame

	-- 1) Body lock: nearest non-station body whose surface is within its lock margin
	local lockBody: any = nil
	local lockSurf = math.huge
	for _, body in pairs(bodies) do
		if not body.IsStation and typeof(body.Center) == "Vector3" then
			local margin = lockMarginFor(body)
			if cur.Rotating and cur.RefId == body.Id then
				margin *= 1.3 -- hysteresis
			end
			local surf = (refPos - body.Center).Magnitude - (body.Radius or 0)
			if surf < margin and surf < lockSurf then
				lockBody = body
				lockSurf = surf
			end
		end
	end

	if lockBody then
		-- Body-fixed frame whose world +Y follows the player's local up, so Roblox's sun (which is
		-- treated as night whenever its world Y < 0) lights the ground exactly when the real star is up.
		local sameBody = cur.Rotating and cur.RefId == lockBody.Id
		local upW = refPos - lockBody.Center
		local upBody = if upW.Magnitude > 1 then getBodyWorldCF(lockBody):VectorToObjectSpace(upW.Unit) else Vector3.yAxis
		local useIdentity = false
		if lockBody.Id == "verdant_prime" then
			local spawnDir: Vector3 = if typeof(lockBody.LocalSpawnDir) == "Vector3" then lockBody.LocalSpawnDir.Unit else Vector3.yAxis
			local zone = SERVER_ZONE_STUDS / math.max(lockBody.Radius or 1, 1)
			if sameBody and cur.Align == nil then
				zone *= 1.25
			end
			useIdentity = (not alignAllowed()) or math.acos(math.clamp(upBody:Dot(spawnDir), -1, 1)) < zone
		end
		local needSwitch = not sameBody
		local newAlign: CFrame? = if sameBody then cur.Align else nil
		if useIdentity then
			if cur.Align ~= nil then
				needSwitch = true
			end
			newAlign = nil
		else
			local curUp: Vector3? = if sameBody then (if cur.Align then (cur.Align :: CFrame).UpVector else Vector3.yAxis) else nil
			if curUp == nil or (curUp :: Vector3):Dot(upBody) < ALIGN_STEP_COS then
				needSwitch = true
				newAlign = alignFor(upBody)
			end
		end
		if needSwitch then
			applyFrameSpec({ RefId = lockBody.Id, Rotating = true, OffX = 0, OffY = 0, OffZ = 0, Align = newAlign })
		end
		return
	end

	-- 2) Free frame co-moving with the dominant body (Hill-sphere owner), or the star
	local dominant: any = nil
	local bestScore = math.huge
	for _, body in pairs(bodies) do
		if typeof(body.Center) == "Vector3" then
			local hill = math.max(body.HillRadius or 0, (body.Radius or 0) * 1.65)
			local d = (refPos - body.Center).Magnitude
			if d < hill then
				-- smallest Hill sphere containing us wins (moon inside planet's sphere)
				if hill < bestScore then
					bestScore = hill
					dominant = body
				end
			end
		end
	end
	local refId: string? = if dominant then dominant.Id else nil

	if (not cur.Rotating) and cur.RefId == refId then
		if refPos.Magnitude > RECENTER_DIST then
			-- Re-centre: the offset is the local position rotated back into inertial axes
			local d = if cur.Align then (cur.Align :: CFrame):VectorToWorldSpace(refPos) else refPos
			local nx, ny, nz = cur.OffX + d.X, cur.OffY + d.Y, cur.OffZ + d.Z
			local align: CFrame? = cur.Align
			local star = planetRegistry.Star
			if star and typeof(star.Center) == "Vector3" then
				local sd = star.Center - refPos
				if sd.Magnitude > 1 and sd.Unit.Y < 0.5 then
					local ix, iy, iz = planetRegistry.FrameToInertial(refPos)
					local v = Vector3.new(-ix, -iy, -iz)
					align = if v.Magnitude > 1 then alignFor(v.Unit) else nil
				end
			end
			applyFrameSpec({ RefId = refId, Rotating = false, OffX = nx, OffY = ny, OffZ = nz, Align = align })
		end
		return
	end

	-- Change of reference: new origin placed exactly on the tracked point (inertial doubles)
	local ix, iy, iz = planetRegistry.FrameToInertial(refPos)
	local rx, ry, rz = 0, 0, 0
	if dominant and dominant.KinematicState then
		local ks = dominant.KinematicState
		rx, ry, rz = ks.PX, ks.PY, ks.PZ
	end
	-- Free frames put the star straight "up" (+Y) so ships and planets in space are always sunlit
	-- by Roblox's directional light; the star sits at the inertial origin.
	local toStar = Vector3.new(-ix, -iy, -iz)
	local freeAlign = if toStar.Magnitude > 1 then alignFor(toStar.Unit) else nil
	applyFrameSpec({ RefId = refId, Rotating = false, OffX = ix - rx, OffY = iy - ry, OffZ = iz - rz, Align = freeAlign })
end

-- Warp drive: in a free frame the ship's own position stays put while the frame origin moves through
-- inertial space, so interplanetary speeds never put large velocities or coordinates into physics.
local warpVelocity = Vector3.zero -- current-frame axes, studs/s
local lastWarpClock = os.clock()
local warpWasActive = false

function ReferenceFrameController.SetWarpVelocity(v: Vector3)
	warpVelocity = v
end

function ReferenceFrameController.GetWarpSpeed(): number
	return warpVelocity.Magnitude
end

local function applyWarp()
	local now = os.clock()
	local dt = math.clamp(now - lastWarpClock, 0, 0.1)
	lastWarpClock = now
	local cur = planetRegistry.Frame
	local piloting = starshipController and starshipController.IsPiloting and starshipController.IsPiloting()
	if not piloting then
		warpVelocity = Vector3.zero
	end
	if cur.Rotating or warpVelocity.Magnitude < 1 then
		if warpWasActive then
			warpWasActive = false
			reportFrameToServer()
		end
		return
	end
	warpWasActive = true
	local d = warpVelocity * dt
	if cur.Align then
		d = (cur.Align :: CFrame):VectorToWorldSpace(d)
	end
	cur.OffX += d.X
	cur.OffY += d.Y
	cur.OffZ += d.Z
end

-- Server-placed static scenery (outposts, landing pads) lives in the server's frame (Verdant Prime,
-- body-fixed, no alignment). When this client uses another frame (world-up aligned after ~3000 studs
-- of travel, or a free frame in space), those parts would sit at the wrong place, e.g. the spawn
-- outpost hovering right above the player. They are re-placed locally: clientCF = M * serverCF.
local SERVER_SPEC = { RefId = "verdant_prime", Rotating = true, OffX = 0, OffY = 0, OffZ = 0 }
local staticParts: { BasePart } = {}
local staticServerCF: { CFrame } = {}
local staticIndex: { [BasePart]: number } = {}
local staticMoved: { CFrame } = {}
local lastStaticM: CFrame? = CFrame.identity
local staticWatching = false

local function addStatic(inst: Instance)
	if inst:IsA("BasePart") and not staticIndex[inst] then
		local part = inst :: BasePart
		local n = #staticParts + 1
		staticParts[n] = part
		staticServerCF[n] = part.CFrame -- as replicated: server coordinates
		staticIndex[part] = n
		lastStaticM = nil -- re-place everything on the next step
		-- the server moved it (new value replicated): take that as its server position
		part:GetPropertyChangedSignal("CFrame"):Connect(function()
			local i = staticIndex[part]
			if not i then
				return
			end
			local mine = staticMoved[i]
			local cf = part.CFrame
			if mine and (mine.Position - cf.Position).Magnitude < 0.05 then
				return -- our own re-placement
			end
			if lastStaticM and (lastStaticM :: CFrame) == CFrame.identity then
				staticServerCF[i] = cf
				return
			end
			staticServerCF[i] = cf
			lastStaticM = nil
		end)
	end
end

local function watchStatics()
	if staticWatching then
		return
	end
	local ss = workspace:FindFirstChild("SolarSystem")
	local pois = ss and ss:FindFirstChild("POIs")
	if not pois then
		return
	end
	staticWatching = true
	for _, d in ipairs(pois:GetDescendants()) do
		addStatic(d)
	end
	pois.DescendantAdded:Connect(addStatic)
	pois.DescendantRemoving:Connect(function(d)
		local i = staticIndex[d :: any]
		if i then
			local last = #staticParts
			local lp = staticParts[last]
			staticParts[i], staticServerCF[i] = lp, staticServerCF[last]
			staticIndex[lp] = i
			staticParts[last], staticServerCF[last] = nil, nil
			staticIndex[d :: any] = nil
		end
	end)
end

local function syncServerStatics()
	if not planetRegistry.EvaluateFrame or not planetRegistry.GetFrameState then
		return
	end
	watchStatics()
	if #staticParts == 0 then
		return
	end
	local cur = planetRegistry.Frame
	local M: CFrame
	if cur.Rotating and cur.RefId == "verdant_prime" and cur.Align == nil then
		M = CFrame.identity
	else
		local sx, sy, sz, _, _, _, sRot = planetRegistry.EvaluateFrame(SERVER_SPEC, planetRegistry.LastSimTime)
		local cx, cy, cz, _, _, _, cRot = planetRegistry.GetFrameState()
		local cInv = cRot:Inverse()
		M = CFrame.new(cInv:VectorToWorldSpace(Vector3.new(sx - cx, sy - cy, sz - cz))) * (cInv * sRot)
	end
	local L = lastStaticM
	if L and (M.Position - L.Position).Magnitude < 0.01 and (M.LookVector - L.LookVector).Magnitude < 1e-6 and (M.UpVector - L.UpVector).Magnitude < 1e-6 then
		return
	end
	lastStaticM = M
	local n = #staticParts
	for i = 1, n do
		staticMoved[i] = M * staticServerCF[i]
	end
	for i = n + 1, #staticMoved do
		staticMoved[i] = nil
	end
	workspace:BulkMoveTo(staticParts, staticMoved, Enum.BulkMoveMode.FireCFrameChanged)
end

local clientStationCopies: { [Model]: Model } = {}
local function syncClientStations()
	local ss = workspace:FindFirstChild("SolarSystem")
	local stations = ss and ss:FindFirstChild("Stations")
	for server, copy in pairs(clientStationCopies) do
		if not server.Parent or not stations or server.Parent ~= stations then
			copy:Destroy()
			clientStationCopies[server] = nil
		end
	end
	if not stations then
		return
	end
	for _, st in stations:GetChildren() do
		if st:IsA("Model") then
			local body = planetRegistry.Bodies and planetRegistry.Bodies[st.Name]
			if body and typeof(body.WorldCF) == "CFrame" then
				local copy = clientStationCopies[st]
				if not copy then
					copy = st:Clone()
					for _, d in copy:GetDescendants() do
						if d:IsA("LuaSourceContainer") then
							d:Destroy()
						elseif d:IsA("BasePart") then
							d.Anchored = true
						end
					end
					local folder = workspace:FindFirstChild("ClientStations")
					if not folder then
						folder = Instance.new("Folder")
						folder.Name = "ClientStations"
						folder.Parent = workspace
					end
					copy.Parent = folder
					clientStationCopies[st] = copy
					for _, d in st:GetDescendants() do
						if d:IsA("BasePart") then
							d.LocalTransparencyModifier = 1
							d.CanCollide = false
							d.CanQuery = false
							d.CanTouch = false
						elseif d:IsA("Decal") or d:IsA("Texture") then
							d.LocalTransparencyModifier = 1
						elseif d:IsA("Light") or d:IsA("ParticleEmitter") or d:IsA("Beam") or d:IsA("Trail") then
							d.Enabled = false
						end
					end
				end
				local target: CFrame = body.WorldCF
				local cur = copy:GetPivot()
				if (cur.Position - target.Position).Magnitude > 0.01 or cur.LookVector:Dot(target.LookVector) < 0.999999 then
					copy:PivotTo(target)
				end
			end
		end
	end
end

local function stepFrame()
	if not planetRegistry then
		return
	end

	stepCounter += 1
	currentSimTime = computeSimTime()
	applyWarp()

	if planetRegistry.StepOrbits then
		planetRegistry.StepOrbits(currentSimTime)
	end

	do
		local p = getTrackingPosition()
		if p then
			updateFloatingOrigin(p)
		end
	end
	pcall(syncServerStatics)
	-- Orbital stations are moved by the server in its own frame, which is not this client's frame
	-- beyond ~3000 studs from spawn or in space (the station then showed up thousands of studs away
	-- from its marker). Re-pivoting the server's model locally fought its replication every frame, so
	-- the client draws and collides with its own copy and hides the server's one.
	pcall(syncClientStations)

	local bodies = planetRegistry.Bodies or planetRegistry.Planets or {}

	-- Compute exact per-body rigid DeltaCF from previous frame before updating cache
	for id, body in pairs(bodies) do
		if type(body) == "table" and body.Kind ~= "Star" then
			local bodyId = body.Id or id
			local curCF = getBodyWorldCF(body)
			local prevCF = prevBodyCFs[bodyId]
			if prevCF then
				local dCF = curCF * prevCF:Inverse()
				if dCF.Position.Magnitude <= MAX_SAFE_DELTA_POS then
					bodyDeltaCFs[bodyId] = dCF
				else
					bodyDeltaCFs[bodyId] = CFrame.identity
				end
			else
				bodyDeltaCFs[bodyId] = CFrame.identity
			end
			prevBodyCFs[bodyId] = curCF
		end
	end

	local refPos = getTrackingPosition()
	if not refPos then
		activeBody = nil
		activeDeltaCF = CFrame.identity
		activeOrbitalVelocity = Vector3.zero
		activeBlendAlpha = 0
		return
	end

	-- Select Dominant Reference Body:
	-- Priority Tier 1: Child Moons & Stations inside their Hill/Gravity/Atmosphere sphere
	-- Priority Tier 2: Planets inside their Hill/Gravity/Atmosphere sphere
	local bestTier1: any = nil
	local bestTier1Surf = math.huge
	local bestTier1Dist = math.huge
	local bestTier1Influence = 1

	local bestTier2: any = nil
	local bestTier2Surf = math.huge
	local bestTier2Dist = math.huge
	local bestTier2Influence = 1

	for _, body in pairs(bodies) do
		if type(body) == "table" and body.Kind ~= "Star" and typeof(body.Center) == "Vector3" then
			local radius = body.Radius or 0
			local influence = math.max(
				body.HillRadius or 0,
				body.OuterAtmosphere or 0,
				body.GravityRadius or 0,
				radius * 1.65
			)
			if influence > 0 then
				local dist = (refPos - body.Center).Magnitude
				if dist <= influence then
					local surfDist = dist - radius
					local isChildBody = (body.Kind == "Moon") or (body.Kind == "Station") or (body.IsStation == true)
					if isChildBody then
						if surfDist < bestTier1Surf then
							bestTier1 = body
							bestTier1Surf = surfDist
							bestTier1Dist = dist
							bestTier1Influence = influence
						end
					else
						if surfDist < bestTier2Surf then
							bestTier2 = body
							bestTier2Surf = surfDist
							bestTier2Dist = dist
							bestTier2Influence = influence
						end
					end
				end
			end
		end
	end

	local chosenBody = bestTier1 or bestTier2
	local chosenDist = if bestTier1 then bestTier1Dist else bestTier2Dist
	local chosenInfluence = if bestTier1 then bestTier1Influence else bestTier2Influence

	if chosenBody then
		local radius = chosenBody.Radius or 0
		local innerFull = math.max(
			chosenBody.OuterAtmosphere or 0,
			chosenBody.GravityRadius or 0,
			radius * 1.4,
			chosenInfluence * 0.55
		)
		innerFull = math.min(innerFull, chosenInfluence * 0.92)

		local blendAlpha = 1.0
		if chosenDist > innerFull then
			local span = math.max(chosenInfluence - innerFull, 1)
			blendAlpha = smoothstep((chosenInfluence - chosenDist) / span)
		end

		local bodyId = chosenBody.Id
		activeBody = chosenBody
		activeBlendAlpha = blendAlpha
		activeOrbitalVelocity = if typeof(chosenBody.Velocity) == "Vector3" then chosenBody.Velocity else Vector3.zero
		activeDeltaCF = (bodyId and bodyDeltaCFs[bodyId]) or CFrame.identity
	else
		activeBody = nil
		activeBlendAlpha = 0
		activeOrbitalVelocity = Vector3.zero
		activeDeltaCF = CFrame.identity
	end
end

function ReferenceFrameController.GetFrameSpec(): any
	return planetRegistry and planetRegistry.Frame
end

function ReferenceFrameController.GetFrameShiftCount(): number
	return frameShiftCount
end

-- Testing / debug: force a frame (e.g. teleport the camera to another world)
function ReferenceFrameController.ForceFrame(spec: any)
	applyFrameSpec(spec)
end

function ReferenceFrameController.GetActiveBody(): any?
	return activeBody
end

function ReferenceFrameController.GetFrameDeltaCF(): CFrame
	return activeDeltaCF
end

function ReferenceFrameController.GetBodyDeltaCF(bodyId: string): CFrame
	return bodyDeltaCFs[bodyId] or CFrame.identity
end

function ReferenceFrameController.GetOrbitalVelocity(): Vector3
	return activeOrbitalVelocity
end

function ReferenceFrameController.GetFrameBlendAlpha(): number
	return activeBlendAlpha
end

function ReferenceFrameController.GetSimTime(): number
	return currentSimTime
end

function ReferenceFrameController.GetStepId(): number
	return stepCounter
end

function ReferenceFrameController.SetTimeScaleOverride(scale: number?)
	if scale == nil then
		timeScaleOverride = nil
		localTimeOffset = 0
		return
	end
	local clampedScale = math.max(0, scale)
	local nowSim = computeSimTime()
	local nowServer = workspace:GetServerTimeNow()
	timeScaleOverride = clampedScale
	localTimeOffset = nowSim - (nowServer - currentEpoch) * clampedScale
end

function ReferenceFrameController.GetTimeScale(): number
	return getActiveTimeScale()
end

function ReferenceFrameController.GetWorldToBodyLocal(body: any, pos: Vector3): Vector3
	if not body then
		return pos
	end
	return getBodyWorldCF(body):PointToObjectSpace(pos)
end

function ReferenceFrameController.GetBodyLocalToWorld(body: any, localPos: Vector3): Vector3
	if not body then
		return localPos
	end
	return getBodyWorldCF(body):PointToWorldSpace(localPos)
end

function ReferenceFrameController.SetStarshipController(controller: any)
	starshipController = controller
end

function ReferenceFrameController.SetTestingModeController(controller: any)
	testingModeController = controller
end

function ReferenceFrameController.Init(deps: any?)
	local d = deps or {}
	local sharedFolder = ReplicatedStorage:FindFirstChild("Shared")

	planetRegistry = d.PlanetRegistry
	if not planetRegistry and sharedFolder then
		local mod = sharedFolder:FindFirstChild("PlanetRegistry")
		if mod and mod:IsA("ModuleScript") then
			planetRegistry = require(mod)
		end
	end

	orbitalMechanics = d.OrbitalMechanics
	if not orbitalMechanics and sharedFolder then
		local mod = sharedFolder:FindFirstChild("OrbitalMechanics")
		if mod and mod:IsA("ModuleScript") then
			orbitalMechanics = require(mod)
		end
	end

	remotes = d.Remotes
	if not remotes and sharedFolder then
		local mod = sharedFolder:FindFirstChild("Remotes")
		if mod and mod:IsA("ModuleScript") then
			remotes = require(mod)
		end
	end

	if d.StarshipController then
		starshipController = d.StarshipController
	end
	if d.TestingModeController then
		testingModeController = d.TestingModeController
	end

	if initialized then
		return
	end
	initialized = true

	readInitialAttributes()

	if remotes and remotes.FrameReport then
		frameReportRemote = remotes.FrameReport
	end

	-- A (re)spawned character arrives in server coordinates: drop straight back into the server frame
	-- without carrying it, so it lands where the server put it.
	if LocalPlayer then
		if LocalPlayer.Character then
			characterSince = os.clock()
		end
		LocalPlayer.CharacterAdded:Connect(function()
			characterSince = os.clock()
			local cur = planetRegistry and planetRegistry.Frame
			if cur and planetRegistry.SetFrame and not (cur.Rotating and cur.RefId == "verdant_prime" and cur.Align == nil) then
				applyFrameSpec({ RefId = "verdant_prime", Rotating = true, OffX = 0, OffY = 0, OffZ = 0 }, true)
			end
		end)
	end

	-- Listen for authoritative ReplicatedStorage attribute updates
	ReplicatedStorage:GetAttributeChangedSignal("SystemSeed"):Connect(function()
		applySystemConfig(ReplicatedStorage:GetAttribute("SystemSeed") :: number?, nil, nil, nil)
	end)
	ReplicatedStorage:GetAttributeChangedSignal("SystemEpoch"):Connect(function()
		applySystemConfig(nil, ReplicatedStorage:GetAttribute("SystemEpoch") :: number?, nil, nil)
	end)
	ReplicatedStorage:GetAttributeChangedSignal("OrbitTimeScale"):Connect(function()
		applySystemConfig(nil, nil, ReplicatedStorage:GetAttribute("OrbitTimeScale") :: number?, nil)
	end)
	ReplicatedStorage:GetAttributeChangedSignal("ForcedStarClass"):Connect(function()
		local fc = ReplicatedStorage:GetAttribute("ForcedStarClass")
		applySystemConfig(nil, nil, nil, if fc == nil then "" else fc)
	end)

	-- Listen for SystemSync RemoteEvent from Server
	if remotes and remotes.SystemSync and remotes.SystemSync:IsA("RemoteEvent") then
		remotes.SystemSync.OnClientEvent:Connect(function(payload: any)
			if type(payload) ~= "table" then
				return
			end
			local fc = if payload.ForcedStarClass ~= nil then payload.ForcedStarClass else ""
			applySystemConfig(payload.Seed, payload.Epoch, payload.TimeScale, fc)
		end)
	end

	-- Clear frame history whenever the solar system is regenerated locally or remotely
	if planetRegistry and planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated.Event then
		planetRegistry.SystemRegenerated.Event:Connect(function()
			resetFrameHistory()
			if planetRegistry.Seed then
				currentSeed = planetRegistry.Seed
			end
			currentForcedStarClass = normalizeStarClass(planetRegistry.ForcedStarClass)
		end)
	end

	-- Perform an immediate initial orbit step so all subsequent controllers read valid body positions!
	stepFrame()

	-- Bind at RenderPriority.First so orbits & reference frames advance before every visual/physics step
	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BIND_NAME)
	end)
	RunService:BindToRenderStep(RENDER_BIND_NAME, Enum.RenderPriority.First.Value, function(_dt: number)
		stepFrame()
	end)
end

return ReferenceFrameController

