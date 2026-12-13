--!strict
-- StarshipController: Vanguard MK-II orbital Hill-sphere flight physics, zero-drift hover,
-- atmospheric drag & re-entry heating, full articulated animations (retractable landing gear,
-- canopy, ramp, gimbaled nozzles, layered plasma plumes, 8 directional RCS pods, aviation
-- double-flash strobes, nightside floodlights, animated flight sticks, 4 live cockpit MFDs
-- including artificial horizon), 1P cockpit G-force lag / 3P chase camera, and remote
-- multiplayer ship animation sync.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local StarshipController = {}
local LocalPlayer = Players.LocalPlayer

-- Injected dependencies
local shipConfig: any = {}
local remotes: any = nil
local planetRegistry: any = nil
local referenceFrameController: any = nil
local hudController: any = nil
local atmosphereController: any = nil
local audioController: any = nil
local planetMath: any = nil
local quadtreeRenderer: any = nil
local cloudRenderer: any = nil
local onPilotChangedCallback: ((boolean) -> ())? = nil

-- IAS contexts & actions
local onFootContext: InputContext? = nil
local starshipContext: InputContext? = nil
local actInteract: InputAction? = nil
local actRecallShip: InputAction? = nil
local actThrottle: InputAction? = nil
local actRoll: InputAction? = nil
local actSteerCursor: InputAction? = nil
local actSteerStick: InputAction? = nil
local actPulseDrive: InputAction? = nil
local actLandOrTakeoff: InputAction? = nil
local actExitShip: InputAction? = nil
local actToggleCamera: InputAction? = nil
local actToggleGear: InputAction? = nil
local actToggleRamp: InputAction? = nil

-- Ship tracking & cached per-ship animation rigs
type PlumeRig = {
	Part: BasePart,
	Weld: Weld?,
	BaseC0: CFrame,
	BaseSize: Vector3,
	Light: PointLight?,
	Trail: Trail?,
	Sparks: ParticleEmitter?,
}

type StrobeRig = {
	Part: BasePart,
	Light: PointLight?,
	BaseColor: Color3,
}

type ShipRig = {
	Hull: BasePart?,
	CanopyWeld: Weld?,
	CanopyBaseC0: CFrame,
	RampWeld: Weld?,
	RampBaseC0: CFrame,
	GearFront: Weld?,
	GearFrontBaseC0: CFrame,
	GearRearLeft: Weld?,
	GearRearLeftBaseC0: CFrame,
	GearRearRight: Weld?,
	GearRearRightBaseC0: CFrame,
	GimbalLeft: Weld?,
	GimbalLeftBaseC0: CFrame,
	GimbalRight: Weld?,
	GimbalRightBaseC0: CFrame,
	StickLeft: Weld?,
	StickLeftBaseC0: CFrame,
	StickRight: Weld?,
	StickRightBaseC0: CFrame,
	PlumeLeft: PlumeRig?,
	PlumeRight: PlumeRig?,
	PlumeCenter: PlumeRig?,
	CoreLeft: PlumeRig?,
	CoreRight: PlumeRig?,
	CoreCenter: PlumeRig?,
	RCS: { [string]: ParticleEmitter },
	StrobePort: StrobeRig?,
	StrobeStarboard: StrobeRig?,
	StrobeTail: StrobeRig?,
	BeaconBelly: StrobeRig?,
	SpotLights: { SpotLight },
	ReentryPart: BasePart?,
	ReentryPlume: ParticleEmitter?,
	ReentrySparks: ParticleEmitter?,
	ReentryLight: PointLight?,
	-- Smoothed per-ship animation states
	CanopyAlpha: number,
	RampAlpha: number,
	GearAlpha: number,
	GimbalPitch: number,
	GimbalYaw: number,
	StickPitch: number,
	StickRoll: number,
	StickThrottle: number,
	HeatVis: number,
	ThrottleVis: number,
	WasCanopyOpen: boolean,
	WasGearDeployed: boolean,
}

local ownedShip: Model? = nil
local pilotedShip: Model? = nil
local trackedShipConns: { [Model]: { RBXScriptConnection } } = {}
local shipRigs: { [Model]: ShipRig } = {}

-- Local flight state
local currentSpeed = 0
local prevSpeed = 0
local targetOrientation = CFrame.new()
local orientationInitialized = false
local isPulseRequested = false
local lastPulseSent = false
-- Warp: interplanetary drive layered on top of Pulse. Speed is proportional to the distance to the
-- nearest surface (a natural exponential approach), capped, and only outside body-locked frames.
local WARP_MAX = 250000
local WARP_GAIN = 0.5 -- 1/s : warp speed = WARP_GAIN * clearance
local warpSpeed = 0
local lastThrottleSent = -1
local lastThrottleSyncTime = 0
local lastSteerOffset = Vector2.zero
local lastThrottleInput = 0
local lastRollInput = 0
local isFirstPerson = false
local visualBankAngle = 0
local landingClear = false
local lastLandingCheck = 0
local lastKnownShipState = "Landed"
local localHeat01 = 0
local manualGearOverride = false
local gearAutoDeployed = false

-- Camera & VFX state
local camPos = Vector3.zero
local camLook = Vector3.zero
local camInitialized = false
local camHullPrev: Vector3? = nil
local currentFov = 70
local cockpitLagOffset = Vector3.zero
local warpFieldPart: Part? = nil
local warpEmitter: ParticleEmitter? = nil
local cloudMistPart: Part? = nil
local cloudMistEmitter: ParticleEmitter? = nil

local function getHullRoot(ship: Model?): BasePart?
	if not ship then
		return nil
	end
	return ship.PrimaryPart or (ship:FindFirstChild("HullRoot") :: BasePart?)
end

local function getShipState(ship: Model?): string
	if not ship then
		return "Landed"
	end
	local s = ship:GetAttribute("ShipState")
	return if type(s) == "string" then s else "Landed"
end

local function getJointBaseC0(joint: Weld?, fallback: CFrame): CFrame
	if not joint then
		return fallback
	end
	local attr = joint:GetAttribute("BaseC0")
	if typeof(attr) == "CFrame" then
		return attr
	end
	joint:SetAttribute("BaseC0", joint.C0)
	return joint.C0
end

local function buildPlumeRig(part: Instance?): PlumeRig?
	if not part or not part:IsA("BasePart") then
		return nil
	end
	local w = part:FindFirstChildOfClass("Weld")
	local baseSizeAttr = part:GetAttribute("BasePlumeSize")
	local baseSize = if typeof(baseSizeAttr) == "Vector3" then baseSizeAttr else part.Size
	return {
		Part = part,
		Weld = w,
		BaseC0 = getJointBaseC0(w, if w then w.C0 else CFrame.new()),
		BaseSize = baseSize,
		Light = part:FindFirstChildOfClass("PointLight"),
		Trail = part:FindFirstChildOfClass("Trail"),
		Sparks = part:FindFirstChildOfClass("ParticleEmitter"),
	}
end

local function buildStrobeRig(part: Instance?): StrobeRig?
	if not part or not part:IsA("BasePart") then
		return nil
	end
	return {
		Part = part,
		Light = part:FindFirstChildOfClass("PointLight"),
		BaseColor = part.Color,
	}
end

local function getOrBuildRig(ship: Model): ShipRig
	local existing = shipRigs[ship]
	if existing then
		return existing
	end

	local canopyPivot = ship:FindFirstChild("CanopyPivot")
	local canopyWeld = canopyPivot and canopyPivot:FindFirstChild("CanopyHingeWeld") :: Weld?

	local rampPivot = ship:FindFirstChild("RampPivot")
	local rampWeld = rampPivot and rampPivot:FindFirstChild("RampHingeWeld") :: Weld?

	local gearFolder = ship:FindFirstChild("LandingGear")
	local gearFront = gearFolder and gearFolder:FindFirstChild("GearJoint_Front", true) :: Weld?
	local gearRL = gearFolder and gearFolder:FindFirstChild("GearJoint_RearLeft", true) :: Weld?
	local gearRR = gearFolder and gearFolder:FindFirstChild("GearJoint_RearRight", true) :: Weld?

	local enginesFolder = ship:FindFirstChild("Engines")
	local gimbalL = enginesFolder and enginesFolder:FindFirstChild("GimbalJoint_Left", true) :: Weld?
	local gimbalR = enginesFolder and enginesFolder:FindFirstChild("GimbalJoint_Right", true) :: Weld?

	local cockpitFolder = ship:FindFirstChild("CockpitDetails")
	local stickL = cockpitFolder and cockpitFolder:FindFirstChild("StickJoint_Left", true) :: Weld?
	local stickR = cockpitFolder and cockpitFolder:FindFirstChild("StickJoint_Right", true) :: Weld?

	local rcsMap: { [string]: ParticleEmitter } = {}
	local rcsFolder = ship:FindFirstChild("RCS")
	if rcsFolder then
		for _, pod in rcsFolder:GetChildren() do
			local emitter = pod:FindFirstChild("RCSPuff")
			if emitter and emitter:IsA("ParticleEmitter") then
				rcsMap[pod.Name] = emitter
			end
		end
	end

	local navFolder = ship:FindFirstChild("NavLights")
	local spotPart = ship:FindFirstChild("LandingSpotlightPart")
	local spotLights: { SpotLight } = {}
	if spotPart then
		for _, child in spotPart:GetChildren() do
			if child:IsA("SpotLight") then
				table.insert(spotLights, child)
			end
		end
	end

	local reentryPart = ship:FindFirstChild("ReentryNosePart")
	local rPart = if reentryPart and reentryPart:IsA("BasePart") then reentryPart else nil

	local initialGear = ship:GetAttribute("GearDeployed") ~= false
	local rig: ShipRig = {
		Hull = getHullRoot(ship),
		CanopyWeld = canopyWeld,
		CanopyBaseC0 = getJointBaseC0(canopyWeld, CFrame.new(0, 1.85, -6.15)),
		RampWeld = rampWeld,
		RampBaseC0 = getJointBaseC0(rampWeld, CFrame.new(0, -1.25, 5.2)),
		GearFront = gearFront,
		GearFrontBaseC0 = getJointBaseC0(gearFront, CFrame.new(0, -1.32, -6.8)),
		GearRearLeft = gearRL,
		GearRearLeftBaseC0 = getJointBaseC0(gearRL, CFrame.new(-4.75, -1.22, 3.65)),
		GearRearRight = gearRR,
		GearRearRightBaseC0 = getJointBaseC0(gearRR, CFrame.new(4.75, -1.22, 3.65)),
		GimbalLeft = gimbalL,
		GimbalLeftBaseC0 = getJointBaseC0(gimbalL, CFrame.new(-2.35, 0.08, 8.65)),
		GimbalRight = gimbalR,
		GimbalRightBaseC0 = getJointBaseC0(gimbalR, CFrame.new(2.35, 0.08, 8.65)),
		StickLeft = stickL,
		StickLeftBaseC0 = getJointBaseC0(stickL, CFrame.new(-0.98, 1.28, -2.72)),
		StickRight = stickR,
		StickRightBaseC0 = getJointBaseC0(stickR, CFrame.new(0.98, 1.28, -2.72)),
		PlumeLeft = buildPlumeRig(enginesFolder and enginesFolder:FindFirstChild("EnginePlume_Left", true)),
		PlumeRight = buildPlumeRig(enginesFolder and enginesFolder:FindFirstChild("EnginePlume_Right", true)),
		PlumeCenter = buildPlumeRig(enginesFolder and enginesFolder:FindFirstChild("EnginePlume_Center", true)),
		CoreLeft = buildPlumeRig(enginesFolder and enginesFolder:FindFirstChild("PlumeCore_Left", true)),
		CoreRight = buildPlumeRig(enginesFolder and enginesFolder:FindFirstChild("PlumeCore_Right", true)),
		CoreCenter = buildPlumeRig(enginesFolder and enginesFolder:FindFirstChild("PlumeCore_Center", true)),
		RCS = rcsMap,
		StrobePort = buildStrobeRig(navFolder and navFolder:FindFirstChild("StrobePort")),
		StrobeStarboard = buildStrobeRig(navFolder and navFolder:FindFirstChild("StrobeStarboard")),
		StrobeTail = buildStrobeRig(navFolder and navFolder:FindFirstChild("StrobeTail")),
		BeaconBelly = buildStrobeRig(navFolder and navFolder:FindFirstChild("BeaconBelly")),
		SpotLights = spotLights,
		ReentryPart = rPart,
		ReentryPlume = rPart and rPart:FindFirstChild("ReentryPlume") :: ParticleEmitter?,
		ReentrySparks = rPart and rPart:FindFirstChild("ReentrySparks") :: ParticleEmitter?,
		ReentryLight = rPart and rPart:FindFirstChild("ReentryLight") :: PointLight?,
		CanopyAlpha = 0,
		RampAlpha = 0,
		GearAlpha = if initialGear then 1 else 0,
		GimbalPitch = 0,
		GimbalYaw = 0,
		StickPitch = 0,
		StickRoll = 0,
		StickThrottle = 0,
		HeatVis = 0,
		ThrottleVis = 0,
		WasCanopyOpen = false,
		WasGearDeployed = initialGear,
	}

	shipRigs[ship] = rig
	return rig
end

local function setLocalCharacterHidden(hidden: boolean)
	local char = LocalPlayer.Character
	if not char then
		return
	end
	local mod = if hidden then 1 else 0
	for _, desc in char:GetDescendants() do
		if desc:IsA("BasePart") or desc:IsA("Decal") then
			(desc :: any).LocalTransparencyModifier = mod
		end
	end
end

local function ensureWarpField()
	if warpFieldPart and warpFieldPart.Parent then
		return
	end
	local p = Instance.new("Part")
	p.Name = "ClientPulseWarpField"
	p.Size = Vector3.new(44, 28, 4)
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.Transparency = 1
	p.Parent = workspace

	local pe = Instance.new("ParticleEmitter")
	pe.Name = "StarStreaks"
	pe.EmissionDirection = Enum.NormalId.Back
	pe.Color = ColorSequence.new(Color3.fromRGB(220, 245, 255), Color3.fromRGB(80, 195, 255))
	pe.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.28),
		NumberSequenceKeypoint.new(1, 0.05),
	})
	pe.Squash = NumberSequence.new(-3.0)
	pe.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.08),
		NumberSequenceKeypoint.new(1, 1),
	})
	pe.Lifetime = NumberRange.new(0.24, 0.44)
	pe.Speed = NumberRange.new(150, 260)
	pe.Rate = 125
	pe.LightEmission = 1
	pe.Enabled = false
	pe.Parent = p

	warpFieldPart = p
	warpEmitter = pe

	-- Fallback cloud mist if CloudRenderer is unavailable
	local cm = Instance.new("Part")
	cm.Name = "ClientCloudPassMist"
	cm.Size = Vector3.new(34, 20, 4)
	cm.Anchored = true
	cm.CanCollide = false
	cm.CanQuery = false
	cm.CanTouch = false
	cm.Transparency = 1
	cm.Parent = workspace

	local cpe = Instance.new("ParticleEmitter")
	cpe.Name = "CloudMist"
	cpe.EmissionDirection = Enum.NormalId.Back
	cpe.Color = ColorSequence.new(Color3.fromRGB(240, 248, 255))
	cpe.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 7.5),
		NumberSequenceKeypoint.new(1, 14.0),
	})
	cpe.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1),
		NumberSequenceKeypoint.new(0.3, 0.72),
		NumberSequenceKeypoint.new(1, 1),
	})
	cpe.Lifetime = NumberRange.new(0.35, 0.65)
	cpe.Speed = NumberRange.new(65, 120)
	cpe.Rate = 45
	cpe.Enabled = false
	cpe.Parent = cm
	cloudMistPart = cm
	cloudMistEmitter = cpe
end

local function getNearestBody(pos: Vector3): any
	if atmosphereController and atmosphereController.GetNearestPlanet then
		local b = atmosphereController.GetNearestPlanet(pos)
		if b then
			return b
		end
	end
	if planetRegistry and planetRegistry.GetNearestPlanet then
		local b = planetRegistry.GetNearestPlanet(pos)
		if b then
			return b
		end
	end
	return nil
end

local function worldOffsetToBodyLocalDir(body: any, worldOffset: Vector3): Vector3
	if worldOffset.Magnitude < 1e-4 then
		return Vector3.yAxis
	end
	if body and typeof(body.WorldCF) == "CFrame" then
		return body.WorldCF:VectorToObjectSpace(worldOffset).Unit
	end
	return worldOffset.Unit
end

local function getLocalRadialUp(pos: Vector3): Vector3
	local body = getNearestBody(pos)
	if body and typeof(body.Center) == "Vector3" then
		if body.IsSpherical then
			local d = pos - body.Center
			local gravR = body.GravityRadius or body.HillRadius or ((body.Radius or 980) * 3.5)
			if d.Magnitude > 1 and d.Magnitude <= gravR then
				return d.Unit
			end
		elseif typeof(body.WorldCF) == "CFrame" and (pos - body.Center).Magnitude <= (body.GravityRadius or 650) then
			return body.WorldCF.UpVector
		end
	end
	return Vector3.yAxis
end

-- The server works in its own floating-origin frame (Verdant Prime, unaligned); this client's
-- frame differs away from the spawn (world-up aligned, moon/planet frames, free space). Positions
-- that cross the network therefore go as body id + body-local CFrame, which both sides agree on.
local function bodyLocalPayload(cf: CFrame, into: { [string]: any }?): { [string]: any }
	local t = into or {}
	local body = getNearestBody(cf.Position)
	if body and type(body.Id) == "string" and typeof(body.WorldCF) == "CFrame" then
		t.BodyId = body.Id
		t.LocalCF = (body.WorldCF :: CFrame):ToObjectSpace(cf)
	end
	return t
end

local function clientBodyCF(bodyId: any): CFrame?
	if type(bodyId) ~= "string" or bodyId == "" or not planetRegistry or not planetRegistry.GetBody then
		return nil
	end
	local body = planetRegistry.GetBody(bodyId)
	if body and typeof(body.WorldCF) == "CFrame" then
		return body.WorldCF
	end
	return nil
end

-- Ships the server moves (landed, landing, taking off, recalled) are re-placed here from their
-- body-local CFrame so they sit in the right place in this client's frame. Without this, away from
-- the spawn a landed ship showed up displaced or tilted, and landing on moons failed.
local srvPlacedCache: { [Model]: CFrame } = setmetatable({}, { __mode = "k" }) :: any
local function placeServerMovedShip(ship: Model): boolean
	local bodyCF = clientBodyCF(ship:GetAttribute("SrvBodyId"))
	local localCF = ship:GetAttribute("SrvLocalCF")
	if not bodyCF or typeof(localCF) ~= "CFrame" then
		return false
	end
	local target = bodyCF * localCF
	srvPlacedCache[ship] = target
	local cur = ship:GetPivot()
	if (cur.Position - target.Position).Magnitude > 0.02
		or cur.LookVector:Dot(target.LookVector) < 0.99999
		or cur.UpVector:Dot(target.UpVector) < 0.99999
	then
		ship:PivotTo(target)
	end
	return true
end

local function estimateAltitudeAndBody(pos: Vector3): (number, string, any)
	local body = getNearestBody(pos)
	if body and typeof(body.Center) == "Vector3" then
		if body.IsSpherical then
			local toPos = pos - body.Center
			local dist = toPos.Magnitude
			local radius = body.Radius or 980
			local surfR = radius
			if planetMath and dist > 1 and body.Kind ~= "Star" then
				local localDir = worldOffsetToBodyLocalDir(body, toPos)
				local sampledR = planetMath.SampleSurface(body, localDir)
				if type(sampledR) == "number" then
					surfR = sampledR
				end
			end
			local outer = body.OuterAtmosphere or body.HillRadius or (radius * 2.5)
			if dist < outer then
				return math.max(0, dist - surfR), body.Name or body.Id or "Planet", body
			end
			return math.max(0, dist - radius), "DEEP SPACE", body
		else
			local distToCenter = (pos - body.Center).Magnitude
			if distToCenter < (body.GravityRadius or 650) then
				local bodyCF = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(body.Center)
				local localPos = bodyCF:PointToObjectSpace(pos)
				return math.max(0, localPos.Y), body.Name or "Station", body
			end
			return distToCenter, "DEEP SPACE", body
		end
	end
	return math.max(0, pos.Y), "DEEP SPACE", nil
end

local function computeAirDensity(body: any, altitude: number, atmoAlpha: number): number
	if not body or body.IsStation then
		return 0
	end
	local ap = body.AtmosphereParams
	if ap and ap.HasAtmosphere == false then
		return 0
	end
	if atmoAlpha <= 0.01 then
		return 0
	end
	local pressure = if ap and type(ap.SurfacePressureAtm) == "number" then ap.SurfacePressureAtm else 1.0
	local atmoH = if ap and type(ap.AtmoHeightStuds) == "number" and ap.AtmoHeightStuds > 10 then ap.AtmoHeightStuds else 340
	local altNorm = math.clamp(altitude / atmoH, 0, 2)
	local expDensity = math.exp(-altNorm * 2.4)
	return math.clamp(pressure, 0.05, 3.0) * expDensity * atmoAlpha
end

-- Dynamic engine plume scaling & plasma tinting
local function applyPlumeVisual(plume: PlumeRig?, intensity01: number, isPulse: boolean, isCenter: boolean)
	if not plume then
		return
	end
	local active = if isCenter then isPulse else (intensity01 > 0.03 or isPulse)
	-- An idle plume is invisible (transparent, no light, no trail or sparks). Resizing it and moving its
	-- weld every frame anyway re-solved the whole ship assembly each frame: settle it once, then skip.
	local pa = plume :: any
	if not active then
		if pa.IdleSettled then
			return
		end
		pa.IdleSettled = true
	else
		pa.IdleSettled = false
	end
	local scaleZ = if isCenter
		then (if isPulse then 1.45 + 0.15 * math.sin(os.clock() * 28) else 0.15)
		else (0.28 + intensity01 * 1.15 + (if isPulse then 0.85 else 0) + 0.06 * math.sin(os.clock() * 24))
	local scaleXY = if isCenter
		then (if isPulse then 1.18 else 0.4)
		else (0.62 + intensity01 * 0.42 + (if isPulse then 0.22 else 0))

	local newSize = Vector3.new(plume.BaseSize.X * scaleXY, plume.BaseSize.Y * scaleXY, plume.BaseSize.Z * scaleZ)
	plume.Part.Size = newSize
	if plume.Weld then
		local zShift = (newSize.Z - plume.BaseSize.Z) * 0.5
		plume.Weld.C0 = plume.BaseC0 * CFrame.new(0, 0, zShift)
	end

	if active then
		local targetTrans = if isCenter
			then 0.18
			elseif isPulse then 0.14
			else math.clamp(0.82 - intensity01 * 0.62, 0.18, 0.82)
		plume.Part.Transparency = targetTrans
		plume.Part.Color = if isPulse
			then Color3.fromRGB(165, 238, 255)
			else Color3.fromRGB(58, 196, 255):Lerp(Color3.fromRGB(142, 234, 255), intensity01)
	else
		plume.Part.Transparency = 1
	end

	if plume.Light then
		plume.Light.Brightness = if not active then 0 elseif isPulse then 4.2 else (0.5 + intensity01 * 2.4)
	end
	if plume.Trail then
		plume.Trail.Enabled = if isCenter then isPulse else (intensity01 > 0.08 or isPulse)
		plume.Trail.Lifetime = if isPulse then 1.25 else (0.22 + intensity01 * 0.52)
	end
	if plume.Sparks then
		plume.Sparks.Enabled = if isCenter then isPulse else (intensity01 > 0.12 or isPulse)
		plume.Sparks.Rate = if isPulse then 95 else math.floor(14 + intensity01 * 52)
	end
end

-- Update ALL articulated animations on ANY ship (both local piloted ship & remote multiplayer ships!)
local function updateShipAnimations(
	ship: Model,
	dt: number,
	isLocalPiloted: boolean,
	steerInput: Vector2,
	rollInput: number,
	throttle01: number,
	isPulse: boolean,
	heat01: number,
	altitude: number,
	atmoAlpha: number,
	isNightside: boolean
): boolean
	local rig = getOrBuildRig(ship)
	local state = getShipState(ship)
	local pilotId = ship:GetAttribute("PilotUserId") or 0
	local isEmptyLanded = (pilotId == 0) and (state == "Landed")

	-- 1. Articulated Glass Canopy
	local wantCanopyOpen = isEmptyLanded
	if isLocalPiloted == false and ship == ownedShip and wantCanopyOpen ~= rig.WasCanopyOpen then
		rig.WasCanopyOpen = wantCanopyOpen
		if audioController and audioController.PlayCanopyMove then
			audioController.PlayCanopyMove(wantCanopyOpen)
		end
	elseif isLocalPiloted and rig.WasCanopyOpen then
		rig.WasCanopyOpen = false
		if audioController and audioController.PlayCanopyMove then
			audioController.PlayCanopyMove(false)
		end
	end
	local canopyTarget = if wantCanopyOpen then 1 else 0
	rig.CanopyAlpha += (canopyTarget - rig.CanopyAlpha) * math.clamp((shipConfig.CanopyAnimSpeed or 4.8) * dt, 0, 1)
	-- joint writes only when the pose actually changes (each C0 write re-solves the ship assembly)
	local ra = rig :: any
	if rig.CanopyWeld and math.abs(rig.CanopyAlpha - (ra.LastCanopyW or -1)) > 1e-4 then
		ra.LastCanopyW = rig.CanopyAlpha
		rig.CanopyWeld.C0 = rig.CanopyBaseC0 * CFrame.Angles(math.rad(-42 * rig.CanopyAlpha), 0, 0)
	end

	-- 2. Articulated Rear Boarding Ramp
	local rampAttr = ship:GetAttribute("RampOpen") == true
	local wantRampOpen = (state == "Landed") and (isEmptyLanded or rampAttr)
	local rampTarget = if wantRampOpen then 1 else 0
	rig.RampAlpha += (rampTarget - rig.RampAlpha) * math.clamp((shipConfig.RampAnimSpeed or 4.5) * dt, 0, 1)
	if rig.RampWeld and math.abs(rig.RampAlpha - (ra.LastRampW or -1)) > 1e-4 then
		ra.LastRampW = rig.RampAlpha
		rig.RampWeld.C0 = rig.RampBaseC0 * CFrame.Angles(math.rad(38 * rig.RampAlpha), 0, 0)
	end

	-- 3. Articulated 3-Point Retractable Landing Gear
	local wantGearDeployed = (state == "Landed")
		or (state == "Landing")
		or (ship:GetAttribute("GearDeployed") == true)
	if isLocalPiloted and wantGearDeployed ~= rig.WasGearDeployed then
		rig.WasGearDeployed = wantGearDeployed
		if audioController and audioController.PlayGearToggle then
			audioController.PlayGearToggle(wantGearDeployed)
		end
	end
	local gearTarget = if wantGearDeployed then 1 else 0
	rig.GearAlpha += (gearTarget - rig.GearAlpha) * math.clamp((shipConfig.GearAnimSpeed or 4.2) * dt, 0, 1)
	local retractAmt = 1 - rig.GearAlpha
	if math.abs(rig.GearAlpha - (ra.LastGearW or -1)) > 1e-4 then
		ra.LastGearW = rig.GearAlpha
		if rig.GearFront then
			rig.GearFront.C0 = rig.GearFrontBaseC0 * CFrame.Angles(math.rad(-88 * retractAmt), 0, 0)
		end
		if rig.GearRearLeft then
			rig.GearRearLeft.C0 = rig.GearRearLeftBaseC0 * CFrame.Angles(0, 0, math.rad(86 * retractAmt))
		end
		if rig.GearRearRight then
			rig.GearRearRight.C0 = rig.GearRearRightBaseC0 * CFrame.Angles(0, 0, math.rad(-86 * retractAmt))
		end
	end

	-- 4. Main Engine Gimbal Vectoring + Dynamic Layered Plasma Plumes
	local maxGimbal = math.rad(shipConfig.GimbalMaxAngleDeg or 18)
	local targetGimbalPitch = if state == "Flying" then math.clamp(steerInput.Y, -1, 1) * maxGimbal else 0
	local targetGimbalYaw = if state == "Flying" then math.clamp(steerInput.X, -1, 1) * maxGimbal else 0
	rig.GimbalPitch += (targetGimbalPitch - rig.GimbalPitch) * math.clamp(12 * dt, 0, 1)
	rig.GimbalYaw += (targetGimbalYaw - rig.GimbalYaw) * math.clamp(12 * dt, 0, 1)

	local diffRoll = if state == "Flying" then math.clamp(rollInput, -1, 1) * math.rad(6) else 0
	local gimbalKey = Vector3.new(rig.GimbalPitch, rig.GimbalYaw, diffRoll)
	if ra.LastGimbalW == nil or (gimbalKey - ra.LastGimbalW).Magnitude > 1e-5 then
		ra.LastGimbalW = gimbalKey
		if rig.GimbalLeft then
			rig.GimbalLeft.C0 = rig.GimbalLeftBaseC0 * CFrame.Angles(rig.GimbalPitch + diffRoll, rig.GimbalYaw, 0)
		end
		if rig.GimbalRight then
			rig.GimbalRight.C0 = rig.GimbalRightBaseC0 * CFrame.Angles(rig.GimbalPitch - diffRoll, rig.GimbalYaw, 0)
		end
	end

	local targetThr = if state == "TakingOff"
		then 0.82
		elseif state == "Landing" then 0.36
		elseif state == "Flying" then math.clamp(throttle01, 0, 1)
		else 0
	rig.ThrottleVis += (targetThr - rig.ThrottleVis) * math.clamp(10 * dt, 0, 1)

	local pulseVis = (state == "Flying") and isPulse
	applyPlumeVisual(rig.PlumeLeft, rig.ThrottleVis, pulseVis, false)
	applyPlumeVisual(rig.PlumeRight, rig.ThrottleVis, pulseVis, false)
	applyPlumeVisual(rig.PlumeCenter, rig.ThrottleVis, pulseVis, true)
	applyPlumeVisual(rig.CoreLeft, rig.ThrottleVis, pulseVis, false)
	applyPlumeVisual(rig.CoreRight, rig.ThrottleVis, pulseVis, false)
	applyPlumeVisual(rig.CoreCenter, rig.ThrottleVis, pulseVis, true)

	-- 5. Directional RCS Nitrogen Puffs (8 thrusters)
	local rcsFiring = false
	if isLocalPiloted and state == "Flying" then
		local pUp = steerInput.Y < -0.14    -- Nose pitches up
		local pDown = steerInput.Y > 0.14   -- Nose pitches down
		local yRight = steerInput.X > 0.14  -- Nose yaws right
		local yLeft = steerInput.X < -0.14  -- Nose yaws left
		local rRight = rollInput > 0.12     -- Roll right
		local rLeft = rollInput < -0.12     -- Roll left

		local fireMap: { [string]: boolean } = {
			RCS_NoseDown = pUp,
			RCS_NoseUp = pDown,
			RCS_NoseLeft = yRight,
			RCS_NoseRight = yLeft,
			RCS_WingLeftUp = pUp or rLeft,
			RCS_WingRightUp = pUp or rRight,
			RCS_WingLeftDown = pDown or rRight,
			RCS_WingRightDown = pDown or rLeft,
		}
		for podName, emitter in pairs(rig.RCS) do
			local on = fireMap[podName] == true
			emitter.Enabled = on
			if on then
				rcsFiring = true
			end
		end
	else
		for _, emitter in pairs(rig.RCS) do
			emitter.Enabled = false
		end
	end

	-- 6. Aviation Double-Flash Navigation Strobes & Landing Floodlights
	local period = shipConfig.StrobePeriod or 1.6
	local phase = (os.clock() % period)
	local doubleFlash = (phase < 0.075) or (phase >= 0.16 and phase < 0.235)
	local beaconPulse = (phase >= 0.80 and phase < 0.96)

	local function applyStrobe(st: StrobeRig?, lit: boolean, dimAlpha: number)
		if not st then
			return
		end
		st.Part.Color = if lit then st.BaseColor else st.BaseColor:Lerp(Color3.fromRGB(24, 28, 34), dimAlpha)
		if st.Light then
			st.Light.Brightness = if lit then 3.2 else 0.25
		end
	end
	applyStrobe(rig.StrobePort, doubleFlash, 0.55)
	applyStrobe(rig.StrobeStarboard, doubleFlash, 0.55)
	applyStrobe(rig.StrobeTail, doubleFlash, 0.75)
	applyStrobe(rig.BeaconBelly, beaconPulse, 0.72)

	local wantSpots = (state == "Landed" and pilotId ~= 0)
		or (state == "Landing")
		or (state == "TakingOff")
		or (state == "Flying" and (atmoAlpha > 0.35 or altitude < 240))
	local spotBright = if isNightside then 6.2 else 3.8
	for _, spot in rig.SpotLights do
		spot.Enabled = wantSpots
		spot.Brightness = spotBright
	end

	-- 7. Atmospheric Re-Entry Plasma Shield
	rig.HeatVis += (heat01 - rig.HeatVis) * math.clamp(8 * dt, 0, 1)
	local heatThresh = shipConfig.ReentryHeatThreshold or 0.16
	local showReentry = rig.HeatVis > heatThresh
	if rig.ReentryPart then
		if showReentry then
			local intensity = math.clamp((rig.HeatVis - heatThresh) / (1 - heatThresh), 0, 1)
			rig.ReentryPart.Transparency = math.clamp(0.92 - intensity * 0.62, 0.28, 0.92)
			rig.ReentryPart.Color = Color3.fromRGB(255, 108, 28):Lerp(Color3.fromRGB(255, 224, 150), intensity * 0.75)
			if rig.ReentryLight then
				rig.ReentryLight.Brightness = intensity * 5.2
			end
			if rig.ReentryPlume then
				rig.ReentryPlume.Enabled = true
				rig.ReentryPlume.Rate = math.floor(25 + intensity * 85)
			end
			if rig.ReentrySparks then
				rig.ReentrySparks.Enabled = true
				rig.ReentrySparks.Rate = math.floor(15 + intensity * 65)
			end
		else
			rig.ReentryPart.Transparency = 1
			if rig.ReentryLight then
				rig.ReentryLight.Brightness = 0
			end
			if rig.ReentryPlume then
				rig.ReentryPlume.Enabled = false
			end
			if rig.ReentrySparks then
				rig.ReentrySparks.Enabled = false
			end
		end
	end

	-- 8. Animated Cockpit Flight Sticks
	local maxStick = math.rad(shipConfig.StickMaxAngleDeg or 22)
	local sPitchTarget = if isLocalPiloted and state == "Flying" then math.clamp(steerInput.Y, -1, 1) * maxStick else 0
	local sRollTarget = if isLocalPiloted and state == "Flying" then math.clamp(steerInput.X + rollInput * 0.5, -1, 1) * maxStick else 0
	local sThrTarget = if isLocalPiloted and state == "Flying" then math.clamp(lastThrottleInput, -1, 1) * math.rad(24) else 0
	rig.StickPitch += (sPitchTarget - rig.StickPitch) * math.clamp(14 * dt, 0, 1)
	rig.StickRoll += (sRollTarget - rig.StickRoll) * math.clamp(14 * dt, 0, 1)
	rig.StickThrottle += (sThrTarget - rig.StickThrottle) * math.clamp(12 * dt, 0, 1)

	if rig.StickLeft then
		rig.StickLeft.C0 = rig.StickLeftBaseC0 * CFrame.Angles(-rig.StickThrottle, 0, 0)
	end
	if rig.StickRight then
		rig.StickRight.C0 = rig.StickRightBaseC0 * CFrame.Angles(-rig.StickPitch, 0, -rig.StickRoll)
	end

	return rcsFiring
end

-- Update all 4 live SurfaceGui cockpit HUD displays (including moving artificial horizon!)
local function updateCockpitScreens(
	ship: Model,
	relSpeed: number,
	orbitalSpeed: number,
	altitude: number,
	headingDeg: number,
	planetName: string,
	frameName: string,
	state: string,
	isPulse: boolean,
	gearDeployed: boolean,
	heat01: number,
	rcsActive: boolean,
	hullCF: CFrame,
	radialUp: Vector3
)
	local details = ship:FindFirstChild("CockpitDetails")
	if not details then
		return
	end

	-- 1. TelemetryScreen
	local tel = details:FindFirstChild("TelemetryScreen")
	if tel then
		local sp = tel:FindFirstChild("SpeedText", true) :: TextLabel?
		local al = tel:FindFirstChild("AltText", true) :: TextLabel?
		local orb = tel:FindFirstChild("OrbitalText", true) :: TextLabel?
		local ht = tel:FindFirstChild("HeatText", true) :: TextLabel?
		if sp then
			sp.Text = string.format("%d u/s", math.floor(relSpeed + 0.5))
		end
		if al then
			al.Text = string.format("ALT %d u | HDG %03d", math.max(0, math.floor(altitude + 0.5)), headingDeg)
		end
		if orb then
			orb.Text = string.format("ORB %d u/s | %s", math.floor(orbitalSpeed + 0.5), string.upper(string.sub(frameName, 1, 10)))
		end
		if ht then
			local pct = math.floor(heat01 * 100 + 0.5)
			if heat01 >= 0.72 then
				ht.Text = string.format("THERMAL WARN %d%%", pct)
				ht.TextColor3 = Color3.fromRGB(255, 86, 72)
			elseif heat01 >= 0.20 then
				ht.Text = string.format("RE-ENTRY HEAT %d%%", pct)
				ht.TextColor3 = Color3.fromRGB(255, 184, 72)
			else
				ht.Text = "HULL TEMP NOMINAL"
				ht.TextColor3 = Color3.fromRGB(92, 238, 168)
			end
		end
	end

	-- 2. NavScreen
	local nav = details:FindFirstChild("NavScreen")
	if nav then
		local pl = nav:FindFirstChild("PlanetText", true) :: TextLabel?
		local ld = nav:FindFirstChild("LandingText", true) :: TextLabel?
		local gr = nav:FindFirstChild("GearText", true) :: TextLabel?
		local st = nav:FindFirstChild("StarText", true) :: TextLabel?
		if pl then
			pl.Text = string.upper(planetName)
		end
		if ld then
			if state == "Landed" then
				ld.Text = "DOCKED / LANDED"
				ld.TextColor3 = Color3.fromRGB(165, 195, 225)
			elseif state == "Landing" then
				ld.Text = "AUTO TOUCHDOWN"
				ld.TextColor3 = Color3.fromRGB(96, 226, 255)
			elseif landingClear then
				ld.Text = "LANDING CLEAR [F]"
				ld.TextColor3 = Color3.fromRGB(88, 236, 168)
			else
				ld.Text = "AIRBORNE"
				ld.TextColor3 = Color3.fromRGB(255, 206, 92)
			end
		end
		if gr then
			gr.Text = if gearDeployed then "GEAR: DEPLOYED [G]" else "GEAR: RETRACTED [G]"
			gr.TextColor3 = if gearDeployed then Color3.fromRGB(90, 236, 168) else Color3.fromRGB(150, 190, 225)
		end
		if st and planetRegistry and planetRegistry.Star then
			local star = planetRegistry.Star
			st.Text = string.format("STAR: %s (%dK)", star.Classification or "G2V", math.floor(star.TemperatureK or 5780))
		end
	end

	-- 3. SystemsScreen
	local sys = details:FindFirstChild("SystemsScreen")
	if sys then
		local st = sys:FindFirstChild("StateText", true) :: TextLabel?
		local pu = sys:FindFirstChild("PulseText", true) :: TextLabel?
		local rcs = sys:FindFirstChild("RcsText", true) :: TextLabel?
		if st then
			if state == "TakingOff" then
				st.Text = "LIFTOFF THRUST"
			elseif state == "Landing" then
				st.Text = "LANDING SEQ"
			elseif state == "Flying" then
				st.Text = if isPulse then "PULSE DRIVE" elseif relSpeed < 4 then "STATION KEEP" else "FLIGHT ACTIVE"
			else
				st.Text = "STANDBY"
			end
		end
		if pu then
			pu.Text = if isPulse then "PULSE: ENGAGED" else "PULSE: READY"
			pu.TextColor3 = if isPulse then Color3.fromRGB(140, 244, 255) else Color3.fromRGB(96, 208, 240)
		end
		if rcs then
			rcs.Text = string.format("RCS: %s | REF: %s", if rcsActive then "FIRING" else "IDLE", string.upper(string.sub(frameName, 1, 8)))
		end
	end

	-- 4. HorizonScreen (Moving Artificial Horizon Pitch & Roll Indicator)
	local hor = details:FindFirstChild("HorizonScreen")
	if hor then
		local pivotFrame = hor:FindFirstChild("HorizonPivot", true) :: Frame?
		local prText = hor:FindFirstChild("PitchRollText", true) :: TextLabel?
		local look = hullCF.LookVector
		local right = hullCF.RightVector
		local up = hullCF.UpVector
		local refUp = if radialUp.Magnitude > 0.01 then radialUp.Unit else Vector3.yAxis

		local pitchRad = math.asin(math.clamp(look:Dot(refUp), -1, 1))
		local rollRad = math.atan2(right:Dot(refUp), up:Dot(refUp))
		local pitchDeg = math.deg(pitchRad)
		local rollDeg = math.deg(rollRad)

		if pivotFrame then
			pivotFrame.Rotation = -rollDeg
			local pitchShift = math.clamp(pitchDeg / 90, -0.42, 0.42)
			pivotFrame.Position = UDim2.fromScale(0.5, 0.5 + pitchShift)
		end
		if prText then
			prText.Text = string.format("P %+03d°  R %+03d°", math.floor(pitchDeg + 0.5), math.floor(rollDeg + 0.5))
		end
	end
end

local function disableFlightConstraints(ship: Model?)
	local root = getHullRoot(ship)
	if not root then
		return
	end
	local lv = root:FindFirstChildOfClass("LinearVelocity")
	local ao = root:FindFirstChildOfClass("AlignOrientation")
	local vf = root:FindFirstChildOfClass("VectorForce")
	if lv then
		lv.VectorVelocity = Vector3.zero
		lv.Enabled = false
	end
	if ao then
		ao.Enabled = false
	end
	if vf then
		vf.Enabled = false
	end
end

local function toggleLandingGear()
	if not pilotedShip or not remotes or not remotes.ShipAction then
		return
	end
	local state = getShipState(pilotedShip)
	if state ~= "Flying" then
		return
	end
	manualGearOverride = true
	local nextState = not (pilotedShip:GetAttribute("GearDeployed") == true)
	remotes.ShipAction:FireServer("ToggleGear", nextState)
	if hudController and hudController.ShowToast then
		hudController.ShowToast(
			"LANDING GEAR",
			if nextState then "Deploying Landing Gear..." else "Retracting Landing Gear...",
			Color3.fromRGB(88, 224, 255)
		)
	end
end

local function applyPilotingMode(ship: Model?)
	local wasPiloting = pilotedShip ~= nil
	local nowPiloting = ship ~= nil
	pilotedShip = ship

	if nowPiloting then
		if onFootContext then
			onFootContext.Enabled = false
		end
		if starshipContext then
			starshipContext.Enabled = true
		end
		if hudController then
			hudController.SetPiloting(true)
		end
		if atmosphereController then
			atmosphereController.SetPiloting(true)
		end
		if onPilotChangedCallback then
			onPilotChangedCallback(true)
		end
		setLocalCharacterHidden(isFirstPerson)

		local root = getHullRoot(ship)
		if root then
			targetOrientation = root.CFrame.Rotation
			orientationInitialized = true
			local camera = workspace.CurrentCamera
			if camera and workspace:GetAttribute("ExternalCameraLock") ~= true then
				camera.CameraType = Enum.CameraType.Scriptable
				camPos = (root.CFrame * CFrame.new(0, 8, 25)).Position
				camLook = root.Position + root.CFrame.LookVector * 30
				camInitialized = true
			end
		end
	else
		if wasPiloting then
			currentSpeed = 0
			prevSpeed = 0
			localHeat01 = 0
			isPulseRequested = false
			orientationInitialized = false
			camInitialized = false
			isFirstPerson = false
			manualGearOverride = false
			gearAutoDeployed = false
			cockpitLagOffset = Vector3.zero
			setLocalCharacterHidden(false)
			if warpEmitter then
				warpEmitter.Enabled = false
			end
			if cloudMistEmitter then
				cloudMistEmitter.Enabled = false
			end
			if quadtreeRenderer then
				quadtreeRenderer.SetVelocityHint(Vector3.zero)
			end
			if audioController then
				audioController.UpdateFlightAudio(false, 0, false, 0, 0, 0, false)
			end
			if lastPulseSent and remotes and remotes.ShipAction then
				lastPulseSent = false
				remotes.ShipAction:FireServer("PulseState", false)
			end
		end
		if starshipContext then
			starshipContext.Enabled = false
		end
		if onFootContext then
			onFootContext.Enabled = true
		end
		if hudController then
			hudController.SetPiloting(false)
		end
		if atmosphereController then
			atmosphereController.SetPiloting(false)
		end
		if onPilotChangedCallback then
			onPilotChangedCallback(false)
		end
		local camera = workspace.CurrentCamera
		if camera and workspace:GetAttribute("ExternalCameraLock") ~= true then
			camera.CameraType = Enum.CameraType.Custom
			camera.FieldOfView = 70
			currentFov = 70
			local char = LocalPlayer.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			if hum then
				camera.CameraSubject = hum
			end
		end
	end
end

local function evaluateShip(ship: Model)
	if ship:GetAttribute("OwnerUserId") == LocalPlayer.UserId then
		ownedShip = ship
	end
	if ship:GetAttribute("PilotUserId") == LocalPlayer.UserId then
		if pilotedShip ~= ship then
			applyPilotingMode(ship)
		end
	elseif pilotedShip == ship then
		disableFlightConstraints(ship)
		applyPilotingMode(nil)
	end

	if pilotedShip == ship then
		local state = getShipState(ship)
		if state ~= lastKnownShipState then
			if state == "TakingOff" then
				manualGearOverride = false
				gearAutoDeployed = false
				if audioController then
					audioController.PlayTakeoff()
				end
			elseif state == "Flying" and lastKnownShipState == "TakingOff" then
				local cf = srvPlacedCache[ship]
				local root = getHullRoot(ship)
				if cf and root then
					ship:PivotTo(cf)
					root.AssemblyLinearVelocity = Vector3.zero
					root.AssemblyAngularVelocity = Vector3.zero
					for _, d in ship:GetDescendants() do
						if d:IsA("AlignOrientation") then
							d.CFrame = cf.Rotation
						elseif d:IsA("LinearVelocity") then
							d.VectorVelocity = Vector3.zero
						end
					end
				end
			elseif state == "Landed" and (lastKnownShipState == "Flying" or lastKnownShipState == "Landing") then
				manualGearOverride = false
				gearAutoDeployed = false
				if audioController then
					audioController.PlayLand()
				end
			end
			lastKnownShipState = state
		end

		if state == "Flying" then
			local root = getHullRoot(ship)
			if root then
				targetOrientation = root.CFrame.Rotation
				orientationInitialized = true
			end
		elseif state == "Landed" then
			currentSpeed = 0
			localHeat01 = 0
			disableFlightConstraints(ship)
		end
	end
end

local function trackShip(inst: Instance)
	if not inst:IsA("Model") or trackedShipConns[inst] then
		return
	end
	trackedShipConns[inst] = {
		inst:GetAttributeChangedSignal("OwnerUserId"):Connect(function()
			evaluateShip(inst)
		end),
		inst:GetAttributeChangedSignal("PilotUserId"):Connect(function()
			evaluateShip(inst)
		end),
		inst:GetAttributeChangedSignal("ShipState"):Connect(function()
			if getShipState(inst) ~= "Flying" or srvPlacedCache[inst] then
				placeServerMovedShip(inst)
			end
			evaluateShip(inst)
		end),
		inst:GetAttributeChangedSignal("ExitSeq"):Connect(function()
			if inst:GetAttribute("OwnerUserId") ~= LocalPlayer.UserId then
				return
			end
			local function placeChar()
				local bodyCF = clientBodyCF(inst:GetAttribute("ExitBodyId"))
				local localCF = inst:GetAttribute("ExitLocalCF")
				local char = LocalPlayer.Character
				local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
				if bodyCF and typeof(localCF) == "CFrame" and hrp then
					hrp.CFrame = bodyCF * localCF
					hrp.AssemblyLinearVelocity = Vector3.zero
					hrp.AssemblyAngularVelocity = Vector3.zero
				end
			end
			placeChar()
			task.defer(placeChar)
			task.delay(0.1, placeChar)
		end),
	}
	getOrBuildRig(inst)
	evaluateShip(inst)
end

local function untrackShip(inst: Instance)
	if not inst:IsA("Model") then
		return
	end
	local conns = trackedShipConns[inst]
	if conns then
		for _, c in conns do
			c:Disconnect()
		end
		trackedShipConns[inst] = nil
	end
	shipRigs[inst] = nil
	if ownedShip == inst then
		ownedShip = nil
	end
	if pilotedShip == inst then
		applyPilotingMode(nil)
	end
end

local function watchPlayerShipsFolder()
	task.spawn(function()
		local folder = workspace:WaitForChild("PlayerShips", 30)
		if not folder then
			return
		end
		for _, child in folder:GetChildren() do
			trackShip(child)
		end
		folder.ChildAdded:Connect(trackShip)
		folder.ChildRemoved:Connect(untrackShip)
	end)
end

local function computeSteerOffset(): Vector2
	local camera = workspace.CurrentCamera
	local offset = Vector2.zero
	if actSteerCursor and camera then
		local cursorPos = actSteerCursor:GetState()
		if typeof(cursorPos) == "Vector2" and (cursorPos.X > 1 or cursorPos.Y > 1) then
			local vp = camera.ViewportSize
			if vp.X > 1 and vp.Y > 1 then
				local raw = Vector2.new(
					math.clamp(((cursorPos.X / vp.X) - 0.5) * 2, -1, 1),
					math.clamp(((cursorPos.Y / vp.Y) - 0.5) * 2, -1, 1)
				)
				local mag = raw.Magnitude
				local deadzone = shipConfig.SteerDeadzone or 0.08
				if mag > deadzone then
					local scaled = (mag - deadzone) / (1 - deadzone)
					offset = raw.Unit * (scaled * scaled)
				end
			end
		end
	end
	if actSteerStick then
		local stick = actSteerStick:GetState()
		if typeof(stick) == "Vector2" and stick.Magnitude > 0.12 then
			offset = Vector2.new(stick.X, -stick.Y)
		end
	end
	return offset
end

function StarshipController.IsPiloting(): boolean
	return pilotedShip ~= nil
end

function StarshipController.GetPilotedShip(): Model?
	return pilotedShip
end

function StarshipController.IsFirstPerson(): boolean
	return isFirstPerson
end

function StarshipController.SetFirstPerson(fp: boolean)
	isFirstPerson = fp
	if pilotedShip then
		setLocalCharacterHidden(fp)
	end
end

function StarshipController.SetOnPilotChanged(cb: (boolean) -> ())
	onPilotChangedCallback = cb
end

function StarshipController.Init(deps: any)
	shipConfig = deps.ShipConfig or {}
	remotes = deps.Remotes
	planetRegistry = deps.PlanetRegistry
	referenceFrameController = deps.ReferenceFrameController
	-- The chase camera keeps world-space state (camPos/camLook) between frames; carry it through
	-- floating-origin / world-up re-alignments or it is left hundreds of studs behind (inside the planet).
	if referenceFrameController and referenceFrameController.FrameShifted and not StarshipController._frameShiftConn then
		StarshipController._frameShiftConn = referenceFrameController.FrameShifted.Event:Connect(function(transform, rotDelta)
			-- the attitude hold target is a world-space orientation too: turn it with the frame
			if typeof(rotDelta) == "CFrame" then
				targetOrientation = (rotDelta * targetOrientation).Rotation
			end
			if camInitialized and typeof(camPos) == "Vector3" and typeof(camLook) == "Vector3" then
				local okP, p = pcall(transform, camPos, nil)
				local okL, l = pcall(transform, camLook, nil)
				if okP and okL and typeof(p) == "Vector3" and typeof(l) == "Vector3" then
					camPos, camLook = p, l
					if typeof(camHullPrev) == "Vector3" then
						local okH, h = pcall(transform, camHullPrev, nil)
						camHullPrev = if okH and typeof(h) == "Vector3" then h else nil
					end
				else
					camInitialized = false
				end
			end
		end)
	end
	hudController = deps.HUDController
	atmosphereController = deps.AtmosphereController
	audioController = deps.AudioController
	planetMath = deps.SphericalPlanetMath
	quadtreeRenderer = deps.PlanetQuadtreeRenderer
	cloudRenderer = deps.CloudRenderer

	ensureWarpField()

	local inputs = deps.Inputs
	local onFootCtx = inputs:WaitForChild("OnFootContext") :: InputContext
	local starshipCtx = inputs:WaitForChild("StarshipContext") :: InputContext
	onFootContext = onFootCtx
	starshipContext = starshipCtx

	local interactAct = onFootCtx:WaitForChild("Interact") :: InputAction
	local recallAct = onFootCtx:WaitForChild("RecallShip") :: InputAction
	local throttleAct = starshipCtx:WaitForChild("Throttle") :: InputAction
	local rollAct = starshipCtx:WaitForChild("Roll") :: InputAction
	local steerCursorAct = starshipCtx:WaitForChild("SteerCursor") :: InputAction
	local steerStickAct = starshipCtx:WaitForChild("SteerStick") :: InputAction
	local pulseAct = starshipCtx:WaitForChild("PulseDrive") :: InputAction
	local landTakeoffAct = starshipCtx:WaitForChild("LandOrTakeoff") :: InputAction
	local exitAct = starshipCtx:WaitForChild("ExitShip") :: InputAction

	actInteract = interactAct
	actRecallShip = recallAct
	actThrottle = throttleAct
	actRoll = rollAct
	actSteerCursor = steerCursorAct
	actSteerStick = steerStickAct
	actPulseDrive = pulseAct
	actLandOrTakeoff = landTakeoffAct
	actExitShip = exitAct
	actToggleCamera = starshipCtx:FindFirstChild("ToggleCamera") :: InputAction?
	actToggleGear = starshipCtx:FindFirstChild("ToggleGear") :: InputAction?
	actToggleRamp = starshipCtx:FindFirstChild("ToggleRamp") :: InputAction?

	onFootCtx.Enabled = true
	starshipCtx.Enabled = false

	local function tryBoard()
		if pilotedShip then
			return
		end
		local char = LocalPlayer.Character
		local charRoot = char and (char:FindFirstChild("HumanoidRootPart") :: BasePart?)
		local ship = ownedShip
		local hull = getHullRoot(ship)
		if not charRoot or not ship or not hull then
			return
		end
		if getShipState(ship) ~= "Flying" then
			placeServerMovedShip(ship) -- a fresh server write may have moved it this frame
		end
		if (charRoot.Position - hull.Position).Magnitude <= (shipConfig.BoardRange or 28) + 6 then
			if remotes and remotes.ShipAction then
				remotes.ShipAction:FireServer("Board", bodyLocalPayload(charRoot.CFrame, { Ship = ship }))
			end
		end
	end
	interactAct.Pressed:Connect(tryBoard)
	-- The ship's ProximityPrompt (E / tap on touch) boards through the same client path
	game:GetService("ProximityPromptService").PromptTriggered:Connect(function(prompt: ProximityPrompt, plr: Player)
		if plr == LocalPlayer and ownedShip and prompt:IsDescendantOf(ownedShip) then
			tryBoard()
		end
	end)

	recallAct.Pressed:Connect(function()
		if pilotedShip then
			return
		end
		if remotes and remotes.ShipAction then
			local char = LocalPlayer.Character
			local charRoot = char and (char:FindFirstChild("HumanoidRootPart") :: BasePart?)
			remotes.ShipAction:FireServer("Recall", if charRoot then bodyLocalPayload(charRoot.CFrame) else nil)
			if hudController then
				hudController.ShowToast("STARSHIP", "Summoning Vanguard MK-II to your position...", Color3.fromRGB(72, 214, 255))
			end
		end
	end)

	pulseAct.Pressed:Connect(function()
		isPulseRequested = true
	end)
	pulseAct.Released:Connect(function()
		isPulseRequested = false
	end)

	if actToggleCamera then
		actToggleCamera.Pressed:Connect(function()
			if not pilotedShip then
				return
			end
			isFirstPerson = not isFirstPerson
			setLocalCharacterHidden(isFirstPerson)
			if hudController then
				hudController.ShowToast(
					"CAMERA",
					if isFirstPerson then "1st-Person Cockpit View" else "3rd-Person Chase View",
					Color3.fromRGB(72, 214, 255)
				)
			end
		end)
	end

	if actToggleGear then
		actToggleGear.Pressed:Connect(toggleLandingGear)
	else
		-- Safe keyboard G fallback if ToggleGear IAS action is not yet authored
		UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
			if gameProcessed or not pilotedShip then
				return
			end
			if input.KeyCode == Enum.KeyCode.G then
				toggleLandingGear()
			end
		end)
	end

	if actToggleRamp then
		actToggleRamp.Pressed:Connect(function()
			if pilotedShip and remotes and remotes.ShipAction then
				remotes.ShipAction:FireServer("ToggleRamp")
			end
		end)
	end

	landTakeoffAct.Pressed:Connect(function()
		if not pilotedShip or not remotes or not remotes.ShipAction then
			return
		end
		local state = getShipState(pilotedShip)
		if state == "Landed" then
			remotes.ShipAction:FireServer("Takeoff")
		elseif state == "Flying" then
			local hull = getHullRoot(pilotedShip)
			local payload: { [string]: any } = {}
			if hull then
				local radialUp = getLocalRadialUp(hull.Position)
				local params = RaycastParams.new()
				params.FilterType = Enum.RaycastFilterType.Exclude
				local filter: { Instance } = { pilotedShip }
				if LocalPlayer.Character then
					table.insert(filter, LocalPlayer.Character)
				end
				params.FilterDescendantsInstances = filter
				local result = workspace:Raycast(hull.Position, -radialUp * (shipConfig.MaxLandingAltitude or 240), params)
				if result then
					payload.Position = result.Position
					payload.Normal = result.Normal
				end
			end
			bodyLocalPayload(pilotedShip:GetPivot(), payload)
			remotes.ShipAction:FireServer("Land", payload)
		end
	end)

	exitAct.Pressed:Connect(function()
		if pilotedShip and remotes and remotes.ShipAction then
			remotes.ShipAction:FireServer("Exit", bodyLocalPayload(pilotedShip:GetPivot()))
		end
	end)

	watchPlayerShipsFolder()
	-- Keep server-moved ships (landed / landing / taking off) in the right place in this client's frame
	local function placeAllServerMovedShips()
		for ship in pairs(trackedShipConns) do
			if ship.Parent and getShipState(ship) ~= "Flying" then
				placeServerMovedShip(ship)
			end
		end
	end
	RunService:BindToRenderStep("ShipFramePlacement", Enum.RenderPriority.Camera.Value - 5, placeAllServerMovedShips)
	-- and before physics, so the character collides with (and can walk on) the ship where it is drawn
	RunService.PreSimulation:Connect(placeAllServerMovedShips)

	RunService.Heartbeat:Connect(function(dt: number)
		local safeDt = math.min(dt, 0.1)

		-- Animate ALL nearby remote multiplayer ships cleanly via replicated attributes
		for shipModel, _ in pairs(trackedShipConns) do
			if shipModel.Parent and shipModel ~= pilotedShip then
				local remoteThr = shipModel:GetAttribute("Throttle01")
				local remoteThrNum = if type(remoteThr) == "number" then remoteThr else 0
				local remotePulse = shipModel:GetAttribute("PulseActive") == true
				updateShipAnimations(shipModel, safeDt, false, Vector2.zero, 0, remoteThrNum, remotePulse, 0, 500, 0, false)
			end
		end

		local ship = pilotedShip
		local hull = getHullRoot(ship)
		if not ship or not hull then
			return
		end

		local state = getShipState(ship)
		local altitude, _, nearBody = estimateAltitudeAndBody(hull.Position)
		local atmoAlpha = 0
		if atmosphereController and atmosphereController.GetCurrentBlend then
			local _, _, blend = atmosphereController.GetCurrentBlend()
			atmoAlpha = blend or 0
		end
		local radialUp = getLocalRadialUp(hull.Position)
		local starPos = if planetRegistry and planetRegistry.Star and typeof(planetRegistry.Star.Center) == "Vector3"
			then planetRegistry.Star.Center
			else Vector3.zero
		local toStar = starPos - hull.Position
		local isNightside = if toStar.Magnitude > 1 then (radialUp:Dot(toStar.Unit) < 0.12) else false

		if state == "TakingOff" or state == "Landing" then
			local thr = if state == "TakingOff" then 0.85 else 0.35
			updateShipAnimations(ship, safeDt, true, Vector2.zero, 0, thr, false, 0, altitude, atmoAlpha, isNightside)
			if audioController then
				audioController.UpdateFlightAudio(true, if state == "TakingOff" then 170 else 65, false, 0, atmoAlpha, thr, false)
			end
			return
		end

		if state ~= "Flying" then
			currentSpeed = 0
			prevSpeed = 0
			localHeat01 = math.max(0, localHeat01 - safeDt * 1.5)
			lastSteerOffset = Vector2.zero
			lastThrottleInput = 0
			lastRollInput = 0
			landingClear = false
			if warpEmitter then
				warpEmitter.Enabled = false
			end
			if cloudMistEmitter then
				cloudMistEmitter.Enabled = false
			end
			if quadtreeRenderer then
				quadtreeRenderer.SetVelocityHint(Vector3.zero)
			end
			updateShipAnimations(ship, safeDt, true, Vector2.zero, 0, 0, false, localHeat01, altitude, atmoAlpha, isNightside)
			if audioController then
				audioController.UpdateFlightAudio(true, 0, false, 0, atmoAlpha, 0, false)
			end
			if lastPulseSent and remotes and remotes.ShipAction then
				lastPulseSent = false
				remotes.ShipAction:FireServer("PulseState", false)
			end
			return
		end

		if not orientationInitialized then
			targetOrientation = hull.CFrame.Rotation
			orientationInitialized = true
		end

		local lv = hull:FindFirstChildOfClass("LinearVelocity")
		local ao = hull:FindFirstChildOfClass("AlignOrientation")
		local vf = hull:FindFirstChildOfClass("VectorForce")
		if vf then
			vf.RelativeTo = Enum.ActuatorRelativeTo.World
			local m = hull.AssemblyMass
			if m ~= m or m == math.huge or m <= 0 then
				m = hull:GetMass()
			end
			vf.Force = Vector3.new(0, m * workspace.Gravity, 0)
			vf.Enabled = true
		end

		-- Read IAS flight controls
		local throttleRaw = actThrottle and actThrottle:GetState()
		local throttle = if type(throttleRaw) == "number" then math.clamp(throttleRaw, -1, 1) else 0
		local rollRaw = actRoll and actRoll:GetState()
		local rollInput = if type(rollRaw) == "number" then math.clamp(rollRaw, -1, 1) else 0
		local pulseActive = ((actPulseDrive and actPulseDrive:GetState() == true) or isPulseRequested) and throttle >= -0.1

		lastThrottleInput = throttle
		lastRollInput = rollInput

		if pulseActive ~= lastPulseSent and remotes and remotes.ShipAction then
			lastPulseSent = pulseActive
			remotes.ShipAction:FireServer("PulseState", pulseActive)
		end

		local steerOffset = computeSteerOffset()
		lastSteerOffset = steerOffset
		local pitchYawRate = shipConfig.PitchYawRate or 1.65
		local rollRate = shipConfig.RollRate or 2.25
		targetOrientation = targetOrientation
			* CFrame.Angles(-steerOffset.Y * pitchYawRate * safeDt, -steerOffset.X * pitchYawRate * safeDt, -rollInput * rollRate * safeDt)

		-- Smooth banking into turns
		local desiredBank = -steerOffset.X * math.rad(22)
		visualBankAngle += (desiredBank - visualBankAngle) * math.clamp(6 * safeDt, 0, 1)

		-- Gentle atmospheric auto-leveling toward live radialUp
		if atmoAlpha > 0.35 and math.abs(rollInput) < 0.05 then
			local look = targetOrientation.LookVector
			if math.abs(look:Dot(radialUp)) < 0.94 then
				local leveled = CFrame.lookAt(Vector3.zero, look, radialUp)
				targetOrientation = targetOrientation:Lerp(
					leveled,
					math.clamp((shipConfig.AutoLevelStrength or 2.4) * atmoAlpha * safeDt, 0, 1)
				)
			end
		end

		if ao then
			ao.CFrame = targetOrientation * CFrame.Angles(0, 0, visualBankAngle)
			ao.Enabled = true
		end

		-- Zero idle drift + atmospheric drag
		local atmoMax = shipConfig.AtmoMaxSpeed or 240
		local spaceMax = shipConfig.SpaceMaxSpeed or 680
		local pulseMax = shipConfig.PulseSpeed or 3200
		local reverseMax = shipConfig.ReverseMaxSpeed or 95
		local cruiseMax = spaceMax + (atmoMax - spaceMax) * atmoAlpha

		local desiredSpeed = 0 -- Zero idle drift! Station-keep hover at 0 throttle
		if pulseActive then
			desiredSpeed = if atmoAlpha > 0.65 then (atmoMax * 2.15) else pulseMax
		elseif throttle > 0.02 then
			desiredSpeed = throttle * cruiseMax
		elseif throttle < -0.02 then
			desiredSpeed = throttle * reverseMax
		end

		prevSpeed = currentSpeed
		local speedDiff = desiredSpeed - currentSpeed
		local rate = if pulseActive
			then (shipConfig.PulseAccelRate or 1250)
			elseif speedDiff >= 0 then (shipConfig.AccelRate or 240)
			else (shipConfig.DecelRate or 195)
		local maxStep = rate * safeDt
		if math.abs(speedDiff) <= maxStep then
			currentSpeed = desiredSpeed
		else
			currentSpeed += math.sign(speedDiff) * maxStep
		end

		-- Realistic atmospheric drag + aerodynamic heating (airDensity * speed^2)
		local airDensity = computeAirDensity(nearBody, altitude, atmoAlpha)
		if airDensity > 0.01 and not pulseActive then
			local dragDecel = (shipConfig.AtmoDragCoeff or 0.0012) * airDensity * currentSpeed * math.abs(currentSpeed)
			currentSpeed -= dragDecel * safeDt
		end

		local speedRef = shipConfig.ReentrySpeedRef or 175
		-- Heating only from speed above normal atmospheric cruise (it used to hit 100% and tint the whole
		-- view orange at ordinary full throttle near the ground); pulse/re-entry speeds still heat up fully.
		local heatExcess = math.max(0, math.abs(currentSpeed) - atmoMax * 1.15)
		local heatRaw = airDensity * ((heatExcess / speedRef) ^ 2) * 0.65
		local targetHeat = math.clamp(heatRaw, 0, 1)
		local heatRate = if targetHeat > localHeat01 then (shipConfig.ReentryHeatRiseRate or 1.85) else (shipConfig.ReentryHeatCoolRate or 1.15)
		localHeat01 += (targetHeat - localHeat01) * math.clamp(heatRate * safeDt, 0, 1)
		if localHeat01 > 0.78 and audioController and audioController.PlayWarningBeep then
			audioController.PlayWarningBeep()
		end

		-- Warp drive (moves the floating origin, see ReferenceFrameController.SetWarpVelocity)
		do
			local frame = planetRegistry and planetRegistry.Frame
			local canWarp = pulseActive and frame ~= nil and not frame.Rotating and atmoAlpha < 0.05
				and currentSpeed >= pulseMax * 0.9
			local target = 0
			if canWarp then
				local pos = hull.Position
				local clearance = math.huge
				for _, b in pairs(planetRegistry.Bodies or {}) do
					if typeof(b.Center) == "Vector3" then
						local top = math.max(b.OuterAtmosphere or 0, b.Radius or 0)
						clearance = math.min(clearance, (pos - b.Center).Magnitude - top)
					end
				end
				local st = planetRegistry.Star
				if st and typeof(st.Center) == "Vector3" then
					clearance = math.min(clearance, (pos - st.Center).Magnitude - (st.RadiusStuds or 0) * 2)
				end
				target = math.clamp(WARP_GAIN * math.max(clearance, 0), 0, WARP_MAX)
			end
			-- spool up gently, drop out fast
			local rateUp = math.clamp(0.9 * safeDt, 0, 1)
			local rateDown = math.clamp(4 * safeDt, 0, 1)
			warpSpeed += (target - warpSpeed) * (if target > warpSpeed then rateUp else rateDown)
			if warpSpeed < 50 and target == 0 then
				warpSpeed = 0
			end
			if referenceFrameController and referenceFrameController.SetWarpVelocity then
				referenceFrameController.SetWarpVelocity(hull.CFrame.LookVector * warpSpeed)
			end
		end

		-- Hill-sphere orbital velocity inheritance: targetWorldVel = orbitalVel * frameAlpha + shipRelVel
		local orbitalVel = Vector3.zero
		local frameAlpha = 0
		if referenceFrameController then
			if referenceFrameController.GetOrbitalVelocity then
				orbitalVel = referenceFrameController.GetOrbitalVelocity() or Vector3.zero
			end
			if referenceFrameController.GetFrameBlendAlpha then
				frameAlpha = referenceFrameController.GetFrameBlendAlpha() or 0
			end
		end

		local shipRelVel = hull.CFrame.LookVector * currentSpeed
		local targetWorldVel = orbitalVel * frameAlpha + shipRelVel

		-- Terrain guard: at flight speed the local terrain collider cannot stop the hull, so the ship
		-- used to dive straight through the planet (black sky, olive haze, no ground). Limit the speed
		-- toward the surface by the remaining clearance (slow approaches/landings are untouched) and
		-- lift the hull back out if it ever ends up below ground.
		if nearBody and nearBody.IsSpherical and planetMath and nearBody.Kind ~= "Star"
			and typeof(nearBody.Center) == "Vector3" and altitude < 600 then
			local toP = hull.Position - nearBody.Center
			local dist = toP.Magnitude
			if dist > 1 then
				local upDir = toP / dist
				local okS, sR, _, isOc = pcall(planetMath.SampleSurface, nearBody, worldOffsetToBodyLocalDir(nearBody, toP))
				if okS and type(sR) == "number" then
					if isOc and nearBody.HasOcean and type(nearBody.OceanRadius) == "number" then
						sR = math.max(sR, nearBody.OceanRadius)
					end
					local clearance = dist - sR - 4
					local vRad = targetWorldVel:Dot(upDir)
					if clearance < -2 then
						targetWorldVel += upDir * (math.max(0, -vRad) + math.clamp(-clearance * 3, 20, 250))
					elseif vRad < 0 then
						local maxIn = math.max(clearance * 2.5, 30)
						if -vRad > maxIn then
							targetWorldVel += upDir * (-vRad - maxIn)
						end
					end
				end
			end
		end

		if lv then
			lv.VectorVelocity = targetWorldVel
			lv.Enabled = true
		end
		if quadtreeRenderer then
			quadtreeRenderer.SetVelocityHint(targetWorldVel)
		end

		-- Auto-deploy / auto-retract landing gear when approaching or climbing away from landable surface
		if not manualGearOverride and remotes and remotes.ShipAction then
			local autoAlt = shipConfig.GearAutoDeployAltitude or 140
			local autoSpd = shipConfig.GearAutoDeployMaxSpeed or 165
			local isLandableNear = nearBody == nil or nearBody.IsLandable ~= false
			local curGear = ship:GetAttribute("GearDeployed") == true

			if isLandableNear and altitude < autoAlt and math.abs(currentSpeed) < autoSpd then
				if not curGear then
					gearAutoDeployed = true
					remotes.ShipAction:FireServer("ToggleGear", true)
				end
			elseif altitude > (autoAlt + 45) and curGear then
				gearAutoDeployed = false
				remotes.ShipAction:FireServer("ToggleGear", false)
			end
		end

		-- Lightweight remote throttle sync (6 Hz max) for multiplayer ship plumes
		local thrVisNorm = math.clamp(math.abs(currentSpeed) / math.max(atmoMax, 1), 0, 1)
		local now = os.clock()
		if remotes and remotes.ShipAction and (now - lastThrottleSyncTime >= 0.16) and math.abs(thrVisNorm - lastThrottleSent) > 0.08 then
			lastThrottleSyncTime = now
			lastThrottleSent = thrVisNorm
			remotes.ShipAction:FireServer("ThrottleSync", thrVisNorm)
		end

		-- Animate local ship full articulated rig
		local rcsFiring = updateShipAnimations(
			ship,
			safeDt,
			true,
			steerOffset,
			rollInput,
			thrVisNorm,
			pulseActive,
			localHeat01,
			altitude,
			atmoAlpha,
			isNightside
		)
		if rcsFiring and audioController and audioController.PlayRCSBurst then
			audioController.PlayRCSBurst()
		end

		-- Periodic landing clearance check in planet-local coordinates
		if now - lastLandingCheck >= 0.15 then
			lastLandingCheck = now
			if nearBody and nearBody.IsLandable == false then
				landingClear = false
			else
				local params = RaycastParams.new()
				params.FilterType = Enum.RaycastFilterType.Exclude
				local filter: { Instance } = { ship }
				if LocalPlayer.Character then
					table.insert(filter, LocalPlayer.Character)
				end
				params.FilterDescendantsInstances = filter
				local maxAlt = shipConfig.MaxLandingAltitude or 240
				local hit = workspace:Raycast(hull.Position, -radialUp * maxAlt, params)
				if hit and hit.Normal:Dot(radialUp) >= 0.72 then
					landingClear = true
				elseif nearBody and nearBody.IsSpherical and planetMath then
					local toP = hull.Position - nearBody.Center
					local localDir = worldOffsetToBodyLocalDir(nearBody, toP)
					local sR, _, isOcean = planetMath.SampleSurface(nearBody, localDir)
					local localNorm = planetMath.SampleNormal(nearBody, localDir, 0.0005)
					landingClear = (not isOcean) and ((toP.Magnitude - sR) <= maxAlt) and (localNorm:Dot(localDir) >= 0.72)
				else
					landingClear = false
				end
			end
		end

		if audioController then
			audioController.UpdateFlightAudio(true, math.abs(currentSpeed), pulseActive, localHeat01, atmoAlpha, thrVisNorm, rcsFiring)
		end
	end)

	RunService.RenderStepped:Connect(function(dt: number)
		local ship = pilotedShip
		local hull = getHullRoot(ship)
		local camera = workspace.CurrentCamera
		if not ship or not hull or not camera then
			return
		end

		-- Respect TestingMode / external camera locks
		if workspace:GetAttribute("ExternalCameraLock") == true then
			return
		end

		local safeDt = math.min(dt, 0.1)
		local state = getShipState(ship)
		local isFlying = state == "Flying"
		local pulseActive = isFlying and lastPulseSent
		local heatThresh = shipConfig.ReentryHeatThreshold or 0.16
		local isReentry = isFlying and (localHeat01 > heatThresh)
		local radialUp = getLocalRadialUp(hull.Position)

		-- Dynamic camera vibration in Pulse Drive or Re-Entry heating
		local shakeAmt = if pulseActive then 0.24 elseif isReentry then (0.08 + localHeat01 * 0.22) else 0
		local shakeOffset = if shakeAmt > 0
			then Vector3.new((math.random() - 0.5) * shakeAmt, (math.random() - 0.5) * shakeAmt, 0)
			else Vector3.zero

		camera.CameraType = Enum.CameraType.Scriptable
		if isFirstPerson then
			local anchor = ship:FindFirstChild("CockpitCameraAnchor") :: BasePart?
			local baseCF = if anchor then anchor.CFrame else (hull.CFrame * CFrame.new(0, 2.28, -1.78))
			-- Subtle cockpit G-force inertial head lag on pitch/yaw/acceleration
			local accelZ = math.clamp((currentSpeed - prevSpeed) / math.max(safeDt, 0.016) / 600, -1, 1)
			local gLagScale = shipConfig.CockpitGForceLag or 0.32
			local targetLag = Vector3.new(-lastSteerOffset.X * 0.22, lastSteerOffset.Y * 0.16, accelZ * 0.24) * gLagScale
			cockpitLagOffset = cockpitLagOffset:Lerp(targetLag, math.clamp(9 * safeDt, 0, 1))
			camera.CFrame = baseCF * CFrame.new(cockpitLagOffset + shakeOffset * 0.32)
		else
			local baseOffset = if typeof(shipConfig.CameraOffset) == "Vector3" then shipConfig.CameraOffset else Vector3.new(0, 9.5, 29)
			local camOffset = if pulseActive
				then Vector3.new(baseOffset.X, baseOffset.Y + 1.4, baseOffset.Z + 6.5)
				else baseOffset
			local desiredPos = (hull.CFrame * CFrame.new(camOffset)).Position
			local desiredLook = hull.Position
				+ hull.CFrame.LookVector * (shipConfig.CameraLookAhead or 28)
				+ hull.CFrame.UpVector * 1.6
			local stiffness = shipConfig.CameraStiffness or 8.5
			if not camInitialized or (camPos - desiredPos).Magnitude > 600 then
				camPos = desiredPos
				camLook = desiredLook
				camInitialized = true
			else
				-- Smooth the camera relative to the hull (turns and offset changes stay soft), so it no longer
				-- trails hundreds of studs behind at pulse speed and the ship stays in frame.
				local hp = hull.Position
				local moved = if typeof(camHullPrev) == "Vector3" then hp - camHullPrev else Vector3.zero
				camPos = (camPos + moved):Lerp(desiredPos, 1 - math.exp(-stiffness * safeDt))
				camLook = (camLook + moved):Lerp(desiredLook, 1 - math.exp(-(stiffness + 4) * safeDt))
			end
			camHullPrev = hull.Position
			local camUp = hull.CFrame.UpVector:Lerp(radialUp, 0.52)
			if camUp.Magnitude < 0.01 then
				camUp = hull.CFrame.UpVector
			else
				camUp = camUp.Unit
			end
			camera.CFrame = CFrame.lookAt(camPos + shakeOffset, camLook, camUp)
		end

		local baseFov = if isFirstPerson then 76 else (shipConfig.CameraBaseFOV or 70)
		local pulseFov = if isFirstPerson then 98 else (shipConfig.CameraPulseFOV or 98)
		local speedRatio = math.clamp(math.abs(currentSpeed) / math.max(shipConfig.SpaceMaxSpeed or 680, 1), 0, 1)
		local targetFov = if pulseActive then pulseFov else (baseFov + speedRatio * 9)
		currentFov += (targetFov - currentFov) * math.clamp(6 * safeDt, 0, 1)
		camera.FieldOfView = currentFov

		-- Star-streak warp field ahead of camera during Pulse Drive
		if warpFieldPart and warpEmitter then
			warpEmitter.Enabled = pulseActive
			if pulseActive then
				warpFieldPart.CFrame = camera.CFrame * CFrame.new(0, 0, -55)
			end
		end

		-- Volumetric cloud pass particles (delegated to CloudRenderer when available!)
		local altitude, planetName, nearBody = estimateAltitudeAndBody(hull.Position)
		if cloudRenderer and cloudRenderer.UpdateCloudPass then
			cloudRenderer.UpdateCloudPass(hull.Position, math.abs(currentSpeed), camera.CFrame)
			if cloudMistEmitter then
				cloudMistEmitter.Enabled = false
			end
		elseif cloudMistPart and cloudMistEmitter and nearBody and nearBody.AtmosphereParams then
			local ap = nearBody.AtmosphereParams
			local cBase = ap.CloudBaseOffset or 76
			local cTop = ap.CloudTopOffset or 114
			local inCloudBand = isFlying and ap.HasAtmosphere and (ap.CloudCoverage or 0) > 0.05
				and altitude > (cBase - 24) and altitude < (cTop + 28)
				and math.abs(currentSpeed) > 45
			cloudMistEmitter.Enabled = inCloudBand
			if inCloudBand then
				cloudMistPart.CFrame = camera.CFrame * CFrame.new(0, 0, -32)
			end
		elseif cloudMistEmitter then
			cloudMistEmitter.Enabled = false
		end

		-- Frame & telemetry readouts
		local activeBody = if referenceFrameController and referenceFrameController.GetActiveBody
			then referenceFrameController.GetActiveBody()
			else nil
		local frameName = if activeBody then (activeBody.Name or activeBody.Id or "ORBIT") else "HELIOCENTRIC"
		local orbitalVel = if referenceFrameController and referenceFrameController.GetOrbitalVelocity
			then (referenceFrameController.GetOrbitalVelocity() or Vector3.zero)
			else Vector3.zero
		local orbitalSpeed = orbitalVel.Magnitude
		local relSpeed = if isFlying then math.abs(currentSpeed) else 0
		local gearDeployed = ship:GetAttribute("GearDeployed") ~= false

		local look = hull.CFrame.LookVector
		local headingDeg = math.floor((math.deg(math.atan2(look.X, -look.Z)) + 360) % 360)
		local rcsActive = isFlying and (lastSteerOffset.Magnitude > 0.14 or math.abs(lastRollInput) > 0.12)

		updateCockpitScreens(
			ship,
			relSpeed,
			orbitalSpeed,
			altitude,
			headingDeg,
			planetName,
			frameName,
			state,
			pulseActive,
			gearDeployed,
			localHeat01,
			rcsActive,
			hull.CFrame,
			radialUp
		)

		if hudController and hudController.UpdateFlightTelemetry then
			local starClass = if planetRegistry and planetRegistry.Star then planetRegistry.Star.Classification else nil
			hudController.UpdateFlightTelemetry(relSpeed, altitude, state, pulseActive, lastSteerOffset, landingClear, {
				GearDeployed = gearDeployed,
				Heat01 = localHeat01,
				FrameName = frameName,
				OrbitalSpeed = orbitalSpeed,
				StarClass = starClass,
			})
		end
	end)
end

return StarshipController

