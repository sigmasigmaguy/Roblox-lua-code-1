--!strict
-- SphericalGravityController.luau
-- 360-degree spherical walking, jumping, orientation & animation controller
-- with multiplayer-safe rigid orbital/rotational reference-frame transport
-- and dynamic per-body surface gravity (moons feel genuinely low-G!).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local SphericalGravityController = {}
local LocalPlayer = Players.LocalPlayer

local TRANSPORT_BIND_NAME = "SphericalGravityTransport"
local WALK_SPEED = 24
local BASE_JUMP_IMPULSE = 54
local GRAV_EARTH = 196.2
local MAX_SAFE_TRANSPORT_DIST = 400

local planetRegistry: any = nil
local planetMath: any = nil
local referenceFrameController: any = nil
local starshipController: any = nil
local cameraController: any = nil
local localCollider: any = nil
local testingModeController: any = nil
local actMove: InputAction? = nil
local actJump: InputAction? = nil

local currentUp = Vector3.yAxis
local currentBody: any = nil
local currentGravAccel = GRAV_EARTH
local activeCM: ControllerManager? = nil
local activeGroundCtrl: GroundController? = nil
local activeAirCtrl: AirController? = nil
local activeSensor: ControllerPartSensor? = nil
local activeGravForce: VectorForce? = nil
local activeHumanoid: Humanoid? = nil
local activeRoot: BasePart? = nil
local isGrounded = false
local isDisabled = false
local lastJumpTime = 0
local initialized = false

-- Direct 360-degree Avatar Animation Driver (works when Humanoid.EvaluateStateMachine = false!)
local animTracks: { Idle: AnimationTrack?, Walk: AnimationTrack?, Jump: AnimationTrack?, Fall: AnimationTrack?, Swim: AnimationTrack?, SwimIdle: AnimationTrack? } = {
	Idle = nil,
	Walk = nil,
	Jump = nil,
	Fall = nil,
	Swim = nil,
	SwimIdle = nil,
}

-- Swimming in the live sea (OceanWaveRenderer draws the surface; Roblox's own water sits under it)
local oceanRenderer: any = nil
local oceanTried = false
local function getOcean(): any
	if not oceanTried then
		oceanTried = true
		local m = ReplicatedStorage:FindFirstChild("Client") and ReplicatedStorage.Client:FindFirstChild("OceanWaveRenderer")
		if m and m:IsA("ModuleScript") then
			local ok, r = pcall(require, m)
			if ok then
				oceanRenderer = r
			end
		end
	end
	return oceanRenderer
end
local SWIM_SPRING = 12 -- how firmly you ride the waves
local SWIM_DAMP = 13 -- about critically damped: follows the swell without bouncing
local SWIM_DEPTH = 1.1 -- root part this far under the surface: head and shoulders out
local swimming = false
local lastSpray = 0
-- diving: hold Left Ctrl (gamepad B) to swim down, Space to swim up; you float back up slowly
local DIVE_DOWN_SPEED = 9
local DIVE_UP_SPEED = 12
local DIVE_FLOAT_SPEED = 2.5
local diveDepth = 0
local lastDiveT = os.clock()
local UIS = game:GetService("UserInputService")
local currentAnimState = "None"

local R6_FALLBACK_ANIMS = {
	idle = "rbxassetid://180435571",
	walk = "rbxassetid://180426354",
	jump = "rbxassetid://125750702",
	fall = "rbxassetid://180436148",
	swim = "rbxassetid://180426354",
	swimidle = "rbxassetid://180435571",
}

local R15_FALLBACK_ANIMS = {
	idle = "rbxassetid://507766666",
	walk = "rbxassetid://507767714",
	jump = "rbxassetid://507765000",
	fall = "rbxassetid://507767968",
	swim = "rbxassetid://507784897",
	swimidle = "rbxassetid://481825862",
}

local function findAnimId(animateScript: Instance?, folderNames: { string }, fallbackId: string): string
	if animateScript then
		for _, fname in ipairs(folderNames) do
			local folder = animateScript:FindFirstChild(fname)
			if folder then
				local anim = folder:FindFirstChildOfClass("Animation")
				if anim and anim.AnimationId ~= "" then
					return anim.AnimationId
				end
			end
		end
	end
	return fallbackId
end

local function loadTrack(
	animator: Animator,
	animId: string,
	looped: boolean,
	priority: Enum.AnimationPriority
): AnimationTrack?
	local ok, track = pcall(function()
		local a = Instance.new("Animation")
		a.AnimationId = animId
		local t = animator:LoadAnimation(a)
		t.Looped = looped
		t.Priority = priority
		a:Destroy()
		return t
	end)
	return if ok then track else nil
end

local function setupAvatarAnimations(char: Model, hum: Humanoid)
	for _, t in pairs(animTracks) do
		if t then
			pcall(function()
				t:Stop(0)
				t:Destroy()
			end)
		end
	end
	animTracks.Idle = nil
	animTracks.Walk = nil
	animTracks.Jump = nil
	animTracks.Fall = nil
	animTracks.Swim = nil
	animTracks.SwimIdle = nil
	currentAnimState = "None"

	local animator = hum:FindFirstChildOfClass("Animator")
	if not animator then
		animator = Instance.new("Animator")
		animator.Parent = hum
	end

	local animateScript = char:FindFirstChild("Animate") or char:WaitForChild("Animate", 2)
	local fb = if hum.RigType == Enum.HumanoidRigType.R6 then R6_FALLBACK_ANIMS else R15_FALLBACK_ANIMS

	local idleId = findAnimId(animateScript, { "idle" }, fb.idle)
	local walkId = findAnimId(animateScript, { "run", "walk" }, fb.walk)
	local jumpId = findAnimId(animateScript, { "jump" }, fb.jump)
	local fallId = findAnimId(animateScript, { "fall" }, fb.fall)
	local swimId = findAnimId(animateScript, { "swim" }, fb.swim)
	local swimIdleId = findAnimId(animateScript, { "swimidle" }, fb.swimidle)

	if animateScript then
		animateScript:Destroy()
	end

	for _, existingTrack in ipairs(animator:GetPlayingAnimationTracks()) do
		pcall(function()
			existingTrack:Stop(0)
		end)
	end

	animTracks.Idle = loadTrack(animator, idleId, true, Enum.AnimationPriority.Core)
	animTracks.Walk = loadTrack(animator, walkId, true, Enum.AnimationPriority.Movement)
	animTracks.Jump = loadTrack(animator, jumpId, false, Enum.AnimationPriority.Action)
	animTracks.Fall = loadTrack(animator, fallId, true, Enum.AnimationPriority.Movement)
	animTracks.Swim = loadTrack(animator, swimId, true, Enum.AnimationPriority.Movement)
	animTracks.SwimIdle = loadTrack(animator, swimIdleId, true, Enum.AnimationPriority.Movement)

	if animTracks.Idle then
		animTracks.Idle:Play(0.1)
		currentAnimState = "Idle"
	end
end

local function setAnimState(newState: string, walkSpeedRatio: number?)
	if newState == "Walk" and animTracks.Walk and walkSpeedRatio then
		animTracks.Walk:AdjustSpeed(math.clamp(walkSpeedRatio, 0.55, 1.9))
	end
	if currentAnimState == newState then
		return
	end
	currentAnimState = newState

	local function toggle(track: AnimationTrack?, active: boolean, fade: number)
		if not track then
			return
		end
		if active then
			if not track.IsPlaying then
				track:Play(fade)
			end
		else
			if track.IsPlaying then
				track:Stop(fade)
			end
		end
	end

	toggle(animTracks.Idle, newState == "Idle", 0.18)
	toggle(animTracks.Walk, newState == "Walk", 0.14)
	toggle(animTracks.Fall, newState == "Fall", 0.18)
	toggle(animTracks.Swim, newState == "Swim", 0.25)
	toggle(animTracks.SwimIdle, newState == "SwimIdle", 0.25)
	if newState == "Jump" and animTracks.Jump then
		animTracks.Jump:Play(0.06)
	end
end

-- Walking every descendant each frame showed up in profiles; the mass only changes when parts are
-- added or removed, so it is recounted at most twice a second.
local massCacheChar: Model? = nil
local massCacheValue = 1
local massCacheT = -1
local function getCharacterMass(char: Model): number
	local now = os.clock()
	if char == massCacheChar and now - massCacheT < 0.5 then
		return massCacheValue
	end
	local total = 0
	for _, desc in char:GetDescendants() do
		if desc:IsA("BasePart") and not desc.Massless then
			total += desc:GetMass()
		end
	end
	massCacheChar, massCacheValue, massCacheT = char, math.max(total, 1), now
	return massCacheValue
end

local function isPaused(): boolean
	if isDisabled then
		return true
	end
	if starshipController and starshipController.IsPiloting and starshipController.IsPiloting() then
		return true
	end
	if testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode() then
		return true
	end
	return false
end

local function selectGravityBody(pos: Vector3): (any?, number)
	-- Prefer ReferenceFrameController's active body (which already prioritizes moons & stations inside parent Hill spheres)
	if referenceFrameController and referenceFrameController.GetActiveBody then
		local active = referenceFrameController.GetActiveBody()
		if active and typeof(active.Center) == "Vector3" then
			local dist = (pos - active.Center).Magnitude
			local gravRad = active.GravityRadius
				or active.OuterAtmosphere
				or active.HillRadius
				or ((active.Radius or 0) * 1.8)
			if dist <= gravRad then
				return active, dist - (active.Radius or 0)
			end
		end
	end

	if not planetRegistry then
		return nil, math.huge
	end

	local bodies = planetRegistry.Bodies or planetRegistry.Planets or {}
	local bestChild: any = nil
	local bestChildSurf = math.huge
	local bestPlanet: any = nil
	local bestPlanetSurf = math.huge

	for _, body in pairs(bodies) do
		if type(body) == "table" and body.Kind ~= "Star" and typeof(body.Center) == "Vector3" then
			local dist = (pos - body.Center).Magnitude
			local radius = body.Radius or 0
			local gravRad = body.GravityRadius or body.OuterAtmosphere or (radius * 1.8)
			if dist <= gravRad then
				local surfDist = dist - radius
				if body.Kind == "Moon" or body.Kind == "Station" or body.IsStation then
					if surfDist < bestChildSurf then
						bestChildSurf = surfDist
						bestChild = body
					end
				else
					if surfDist < bestPlanetSurf then
						bestPlanetSurf = surfDist
						bestPlanet = body
					end
				end
			end
		end
	end

	if bestChild then
		return bestChild, bestChildSurf
	end
	return bestPlanet, bestPlanetSurf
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

-- Anti-tunneling safety guard: if character HRP is somehow below planet/moon surface
-- (e.g. first frame after LoadingController release or fast fall), gently pop up to surfaceR + 3.5 along radialUp.
local function clampAboveTerrainSurface(hrp: BasePart, body: any)
	if not planetMath or type(body) ~= "table" then
		return
	end
	if body.Kind == "Star" or body.IsStation == true or body.IsSpherical == false or body.IsLandable == false then
		return
	end
	if typeof(body.Center) ~= "Vector3" then
		return
	end

	local offsetWorld = hrp.Position - body.Center
	local dist = offsetWorld.Magnitude
	if dist < 1 then
		return
	end

	local bodyCF = getBodyWorldCF(body)
	local localPos = bodyCF:PointToObjectSpace(hrp.Position)
	if localPos.Magnitude < 1 then
		return
	end
	local localDir = localPos.Unit

	local surfR, _, isOc = planetMath.SampleSurface(body, localDir)
	local rawR = if planetMath.SampleRawRadius then planetMath.SampleRawRadius(body, localDir) else surfR
	local minSurfaceR = math.max(surfR or 0, rawR or 0)
	if isOc and typeof(rawR) == "number" and typeof(surfR) == "number" then
		-- at sea the floor is the seabed: you sink into the water and swim, not stand on the surface
		minSurfaceR = rawR - 2.6 -- the voxel seabed is drawn 2.6 under the true seabed
	end
	if minSurfaceR <= 0 then
		return
	end

	-- Only intervene if HRP is below surface + 2.2 studs (standard standing HRP is ~3.0+ studs above ground)
	if dist < minSurfaceR + 2.2 then
		local radialUp = offsetWorld.Unit
		local safePos = body.Center + radialUp * (minSurfaceR + 3.5)
		hrp.CFrame = CFrame.new(safePos) * hrp.CFrame.Rotation

		-- Cancel any inward radial velocity so character lands softly instead of re-tunneling
		local vel = hrp.AssemblyLinearVelocity
		local radialSpeed = vel:Dot(radialUp)
		if radialSpeed < 0 then
			hrp.AssemblyLinearVelocity = vel - radialUp * radialSpeed
		end

		if localCollider and localCollider.ForceUpdateAt then
			localCollider.ForceUpdateAt(safePos)
		end
	end
end

local function applyRigidFrameTransport()
	if isPaused() or not referenceFrameController then
		return
	end
	local hrp = activeRoot
	if not hrp or not hrp.Parent or hrp.Anchored then
		return
	end

	local activeBody = referenceFrameController.GetActiveBody()
	if not activeBody then
		return
	end

	local blendAlpha = referenceFrameController.GetFrameBlendAlpha()
	local radius = activeBody.Radius or 0
	local rigidRadius = math.max(
		activeBody.OuterAtmosphere or 0,
		activeBody.GravityRadius or 0,
		radius * 1.65
	)
	local distToBody = if typeof(activeBody.Center) == "Vector3"
		then (hrp.Position - activeBody.Center).Magnitude
		else math.huge

	-- Apply rigid frame transport on EVERY frame while on-foot inside any body's OuterAtmosphere,
	-- GravityRadius, or inner reference frame — even while airborne/jumping, never only when grounded!
	if not isGrounded and blendAlpha < 0.25 and distToBody > rigidRadius then
		return
	end

	local deltaCF: CFrame = referenceFrameController.GetFrameDeltaCF()
	local posMag = deltaCF.Position.Magnitude
	if posMag > MAX_SAFE_TRANSPORT_DIST then
		return
	end

	local deltaRot = deltaCF.Rotation
	if posMag >= 1e-6 or not deltaRot:FuzzyEq(CFrame.identity, 1e-6) then
		-- Rigidly carry character with the orbiting & rotating body
		hrp.CFrame = deltaCF * hrp.CFrame

		-- Rotate planet-local velocity vector by axial spin step so walking & jump arcs co-rotate cleanly
		local vel = hrp.AssemblyLinearVelocity
		if vel.Magnitude > 1e-4 then
			hrp.AssemblyLinearVelocity = deltaRot:VectorToWorldSpace(vel)
		end

		-- Keep UpDirection & FacingDirection synchronized on the same frame before camera runs
		currentUp = deltaRot:VectorToWorldSpace(currentUp).Unit
		if activeCM then
			activeCM.UpDirection = currentUp
			local curFace = activeCM.FacingDirection
			if curFace.Magnitude > 0.05 then
				activeCM.FacingDirection = deltaRot:VectorToWorldSpace(curFace).Unit
			end
		end
	end

	-- Prevent any sub-surface fall-through right after transport
	clampAboveTerrainSurface(hrp, activeBody)
end

local function setupCharacter(char: Model)
	local hrp = char:WaitForChild("HumanoidRootPart", 10) :: BasePart?
	local hum = char:WaitForChild("Humanoid", 10) :: Humanoid?
	if not hrp or not hum then
		return
	end

	-- Force immediate local terrain collider under spawn point before disabling legacy state machine
	if localCollider and localCollider.ForceUpdateAt then
		localCollider.ForceUpdateAt(hrp.Position)
	end

	-- Disable legacy +Y-locked Humanoid state machine so ControllerManager owns true 360-degree radial orientation
	hum.EvaluateStateMachine = false

	for _, name in ipairs({
		"SphericalControllerManager",
		"SphericalGroundSensor",
		"SphericalGravityAttachment",
		"SphericalGravityForce",
	}) do
		local old = hrp:FindFirstChild(name) or char:FindFirstChild(name)
		if old then
			old:Destroy()
		end
	end

	local sensor = Instance.new("ControllerPartSensor")
	sensor.Name = "SphericalGroundSensor"
	sensor.SensorMode = Enum.SensorMode.Floor
	sensor.UpdateType = Enum.SensorUpdateType.Manual
	local legH = if hum.RigType == Enum.HumanoidRigType.R6 then 2.0 else math.max(hum.HipHeight, 1.8)
	sensor.SearchDistance = legH + (hrp.Size.Y * 0.5) + 1.5
	sensor.Parent = hrp

	local cm = Instance.new("ControllerManager")
	cm.Name = "SphericalControllerManager"
	cm.RootPart = hrp
	cm.GroundSensor = sensor
	cm.BaseMoveSpeed = WALK_SPEED
	cm.BaseTurnSpeed = 12
	cm.UpDirection = currentUp
	cm.FacingDirection = Vector3.new(0, 0, -1)
	cm.MovingDirection = Vector3.zero
	cm.Parent = char

	local gc = Instance.new("GroundController")
	gc.Name = "GroundController"
	gc.GroundOffset = legH + (hrp.Size.Y * 0.5)
	gc.BalanceMaxTorque = 100000
	gc.BalanceSpeed = 120
	gc.StandForce = 100000
	gc.StandSpeed = 50
	gc.Friction = 2.2
	gc.MoveSpeedFactor = 1.0
	gc.TurnSpeedFactor = 1.0
	gc.Parent = cm

	local ac = Instance.new("AirController")
	ac.Name = "AirController"
	ac.BalanceMaxTorque = 40000
	ac.BalanceSpeed = 40
	ac.MoveMaxForce = 4000
	ac.MoveSpeedFactor = 0.75
	ac.TurnSpeedFactor = 0.8
	ac.Parent = cm

	cm.ActiveController = gc

	local att = Instance.new("Attachment")
	att.Name = "SphericalGravityAttachment"
	att.Parent = hrp

	local vf = Instance.new("VectorForce")
	vf.Name = "SphericalGravityForce"
	vf.Attachment0 = att
	vf.RelativeTo = Enum.ActuatorRelativeTo.World
	vf.ApplyAtCenterOfMass = true
	vf.Force = Vector3.zero
	vf.Enabled = true
	vf.Parent = hrp

	activeRoot = hrp
	activeHumanoid = hum
	activeCM = cm
	activeGroundCtrl = gc
	activeAirCtrl = ac
	activeSensor = sensor
	activeGravForce = vf
	task.spawn(setupAvatarAnimations, char, hum)
end

function SphericalGravityController.SetDisabled(disabled: boolean)
	isDisabled = disabled
	if disabled then
		if activeGravForce then
			activeGravForce.Enabled = false
		end
		if activeCM then
			activeCM.ActiveController = nil
			activeCM.MovingDirection = Vector3.zero
		end
		setAnimState("Idle")
	else
		-- Immediately refresh terrain slabs & clamp above surface the instant LoadingController releases control!
		local hrp = activeRoot
		if hrp and hrp.Parent then
			local body = selectGravityBody(hrp.Position)
			if body then
				currentBody = body
				if body.IsSpherical and typeof(body.Center) == "Vector3" then
					local toPlayer = hrp.Position - body.Center
					if toPlayer.Magnitude > 1 then
						currentUp = toPlayer.Unit
					end
				elseif body.IsStation and typeof(body.WorldCF) == "CFrame" then
					currentUp = body.WorldCF.UpVector
				end
				clampAboveTerrainSurface(hrp, body)
			end
			if localCollider and localCollider.ForceUpdateAt then
				localCollider.ForceUpdateAt(hrp.Position)
			end
			if activeCM then
				activeCM.UpDirection = currentUp
				if activeGroundCtrl then
					activeCM.ActiveController = activeGroundCtrl
				end
			end
			if activeGravForce then
				activeGravForce.Enabled = true
			end
		end
	end
end

function SphericalGravityController.IsDisabled(): boolean
	return isDisabled
end

function SphericalGravityController.GetUpDirection(): Vector3
	return currentUp
end

function SphericalGravityController.GetUpVector(): Vector3
	return currentUp
end

function SphericalGravityController.IsGrounded(): boolean
	return isGrounded
end

function SphericalGravityController.GetCurrentPlanet(): any?
	return currentBody
end

function SphericalGravityController.GetCurrentBody(): any?
	return currentBody
end

function SphericalGravityController.GetSurfaceGravity(): number
	return currentGravAccel
end

function SphericalGravityController.Init(deps: any)
	planetRegistry = deps.PlanetRegistry
	planetMath = deps.SphericalPlanetMath
	referenceFrameController = deps.ReferenceFrameController
	starshipController = deps.StarshipController
	cameraController = deps.CameraController
	localCollider = deps.LocalTerrainCollider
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
	if not referenceFrameController and script.Parent then
		local mod = script.Parent:FindFirstChild("ReferenceFrameController")
		if mod and mod:IsA("ModuleScript") then
			referenceFrameController = require(mod)
		end
	end

	if initialized then
		return
	end
	initialized = true

	local onFootCtx = deps.Inputs:WaitForChild("OnFootContext")
	actMove = onFootCtx:FindFirstChild("Move") :: InputAction?
	actJump = onFootCtx:FindFirstChild("Jump") :: InputAction?

	if actJump then
		actJump.Pressed:Connect(function()
			if isPaused() then
				return
			end
			if not activeRoot or not isGrounded then
				return
			end
			if os.clock() - lastJumpTime < 0.25 then
				return
			end
			lastJumpTime = os.clock()
			if activeCM and activeAirCtrl then
				activeCM.ActiveController = activeAirCtrl
			end

			-- Dynamic jump impulse scaled gently with local surface gravity so low-G moons feel authentically bouncy!
			local gravRatio = math.clamp(currentGravAccel / GRAV_EARTH, 0.12, 2.0)
			local jumpSpeed = BASE_JUMP_IMPULSE * math.clamp(gravRatio ^ 0.18, 0.72, 1.15)
			local vel = activeRoot.AssemblyLinearVelocity
			local tangentVel = vel - currentUp * vel:Dot(currentUp)
			activeRoot.AssemblyLinearVelocity = tangentVel + currentUp * jumpSpeed
			isGrounded = false
			setAnimState("Jump")
		end)
	end

	LocalPlayer.CharacterAdded:Connect(function(char)
		task.spawn(setupCharacter, char)
	end)
	if LocalPlayer.Character then
		task.spawn(setupCharacter, LocalPlayer.Character)
	end

	-- Rigid orbital & rotational frame transport immediately after ReferenceFrameStep (+0), before Collider (+6) & Camera (+200)!
	pcall(function()
		RunService:UnbindFromRenderStep(TRANSPORT_BIND_NAME)
	end)
	RunService:BindToRenderStep(TRANSPORT_BIND_NAME, Enum.RenderPriority.First.Value + 5, function(_dt: number)
		applyRigidFrameTransport()
	end)

	RunService.Heartbeat:Connect(function()
		local char = LocalPlayer.Character
		local hrp = activeRoot
		local cm = activeCM
		local vf = activeGravForce
		if not char or not hrp or not hrp.Parent or not cm or not vf then
			return
		end

		if isPaused() then
			vf.Enabled = false
			cm.ActiveController = nil
			cm.MovingDirection = Vector3.zero
			setAnimState("Idle")
			return
		end

		-- Determine dominant gravity body & radial UpDirection
		local body, surfDist = selectGravityBody(hrp.Position)
		local targetUp = Vector3.yAxis
		local gravAccel = 0

		if body and body.IsSpherical and typeof(body.Center) == "Vector3" then
			currentBody = body
			clampAboveTerrainSurface(hrp, body)
			local toPlayer = hrp.Position - body.Center
			if toPlayer.Magnitude > 1 then
				targetUp = toPlayer.Unit
			end
			gravAccel = body.SurfaceGravity or GRAV_EARTH
		elseif body and body.IsStation and surfDist <= math.max(body.GravityRadius or 420, 320) then
			currentBody = body
			targetUp = if typeof(body.WorldCF) == "CFrame" then body.WorldCF.UpVector else Vector3.yAxis
			gravAccel = body.SurfaceGravity or 68.0
		else
			currentBody = nil
			targetUp = Vector3.yAxis
			gravAccel = 0 -- Zero-G deep space EVA
		end

		currentGravAccel = gravAccel
		currentUp = targetUp
		cm.UpDirection = currentUp

		-- Apply dynamic radial gravity force (cancel global -Y gravity, pull along -currentUp)
		local mass = getCharacterMass(char)
		local cancelWorldGravity = Vector3.new(0, mass * workspace.Gravity, 0)
		local radialPull = -currentUp * (mass * gravAccel)
		vf.Force = cancelWorldGravity + radialPull
		vf.Enabled = true

		-- Ground detection via radial downward raycast along -currentUp
		local legH = if activeHumanoid and activeHumanoid.RigType == Enum.HumanoidRigType.R6
			then 2.0
			else math.max((activeHumanoid and activeHumanoid.HipHeight) or 2.0, 1.8)
		local groundDist = legH + (hrp.Size.Y * 0.5) + 1.6
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = { char }
		local hit = workspace:Raycast(hrp.Position, -currentUp * groundDist, params)
		isGrounded = (hit ~= nil) and ((os.clock() - lastJumpTime) > 0.18)

		-- Swimming: ride the drawn waves (buoyancy spring toward the live surface) where the water is
		-- too deep to stand
		local wasSwimming = swimming
		swimming = false
		local ocean = if body and body.HasOcean and body.IsSpherical then getOcean() else nil
		if ocean and ocean.SampleHeight and typeof(body.Center) == "Vector3" then
			local okH, surfH, wdS = pcall(ocean.SampleHeight, hrp.Position)
			if okH and typeof(surfH) == "number" and typeof(wdS) == "number" and wdS > 0.3 then
				local hrpH = (hrp.Position - body.Center).Magnitude - (body.OceanRadius or body.Radius)
				local target = surfH - SWIM_DEPTH
				do
					local nowT = os.clock()
					local ddt = math.min(nowT - lastDiveT, 0.1)
					lastDiveT = nowT
					local down = UIS:IsKeyDown(Enum.KeyCode.LeftControl)
						or UIS:IsGamepadButtonDown(Enum.UserInputType.Gamepad1, Enum.KeyCode.ButtonB)
					local up = UIS:IsKeyDown(Enum.KeyCode.Space)
						or UIS:IsGamepadButtonDown(Enum.UserInputType.Gamepad1, Enum.KeyCode.ButtonA)
					if down and not UIS:GetFocusedTextBox() then
						diveDepth += DIVE_DOWN_SPEED * ddt
					elseif up then
						diveDepth -= DIVE_UP_SPEED * ddt
					else
						diveDepth -= DIVE_FLOAT_SPEED * ddt
					end
					-- never down into the seabed
					diveDepth = math.clamp(diveDepth, 0, math.max(wdS - 3.5, 0))
					target -= diveDepth
				end
				local standH = -(wdS + 2.6) + legH + hrp.Size.Y * 0.5 -- root height when standing on the (sunk) seabed
				if hrpH < surfH + 0.4 and standH < target + 0.2 then
					swimming = true
					local vr = hrp.AssemblyLinearVelocity:Dot(currentUp)
					local acc = gravAccel * 0.98 + SWIM_SPRING * (target - hrpH) * math.max(gravAccel / 35, 1) - SWIM_DAMP * vr
					vf.Force = cancelWorldGravity + radialPull + currentUp * (mass * math.max(acc, 0))
					isGrounded = false
					local surfacePos = body.Center + (hrp.Position - body.Center).Unit * ((body.OceanRadius or body.Radius) + surfH)
					if not wasSwimming and vr < -10 and ocean.Splash then
						pcall(ocean.Splash, surfacePos, currentUp, math.clamp(-vr / 60, 0.3, 1))
					end
					local v = hrp.AssemblyLinearVelocity
					local ts = (v - currentUp * v:Dot(currentUp)).Magnitude
					if ts > 4 and os.clock() - lastSpray > 0.22 and ocean.Splash then
						lastSpray = os.clock()
						pcall(ocean.Splash, surfacePos + v.Unit * 1.5, currentUp, math.clamp(ts / 60, 0.05, 0.35))
					end
				end
			end
		end

		if not swimming then
			diveDepth = 0
			lastDiveT = os.clock()
		end

		if activeSensor then
			activeSensor.SensedPart = if hit then hit.Instance else nil
			if hit then
				activeSensor.HitNormal = hit.Normal
				activeSensor.HitFrame = CFrame.new(hit.Position)
			end
		end

		if isGrounded and activeGroundCtrl then
			cm.ActiveController = activeGroundCtrl
		elseif activeAirCtrl then
			cm.ActiveController = activeAirCtrl
		end
		if activeAirCtrl then
			-- swimming: full steering in the water, slower than running
			activeAirCtrl.MoveSpeedFactor = if swimming then 0.55 else 1
		end

		-- Drive 360-degree walking, running, jumping, and falling animations directly
		local vel = hrp.AssemblyLinearVelocity
		local tangentSpeed = (vel - currentUp * vel:Dot(currentUp)).Magnitude
		if swimming then
			setAnimState(if tangentSpeed > 1.5 then "Swim" else "SwimIdle")
		elseif isGrounded then
			if tangentSpeed > 1.0 then
				setAnimState("Walk", tangentSpeed / 13.5)
			else
				setAnimState("Idle")
			end
		elseif (os.clock() - lastJumpTime) > 0.28 then
			setAnimState("Fall")
		end

		-- Project IAS Move input (Direction2D) onto local tangent plane from SphericalCameraController
		local moveInput = Vector2.zero
		if actMove then
			local state = actMove:GetState()
			if typeof(state) == "Vector2" then
				moveInput = state
			end
		end

		local worldMove = Vector3.zero
		if moveInput.Magnitude > 0.05 then
			local camFwd, camRight
			if cameraController and cameraController.GetCameraBasis then
				camFwd, camRight = cameraController.GetCameraBasis()
			else
				local cam = workspace.CurrentCamera
				local rawFwd = if cam then cam.CFrame.LookVector else Vector3.new(0, 0, -1)
				local projFwd = rawFwd - currentUp * rawFwd:Dot(currentUp)
				camFwd = if projFwd.Magnitude > 1e-4 then projFwd.Unit else Vector3.new(0, 0, -1)
				camRight = camFwd:Cross(currentUp).Unit
			end
			worldMove = camFwd * moveInput.Y + camRight * moveInput.X
			if worldMove.Magnitude > 1 then
				worldMove = worldMove.Unit
			end
		end

		cm.MovingDirection = worldMove
		if worldMove.Magnitude > 0.05 then
			cm.FacingDirection = worldMove.Unit
		elseif cm.FacingDirection:Dot(currentUp) > 0.9 or cm.FacingDirection.Magnitude < 0.1 then
			local fallbackFwd = Vector3.new(0, 0, -1)
			local proj = fallbackFwd - currentUp * fallbackFwd:Dot(currentUp)
			cm.FacingDirection = if proj.Magnitude > 0.01 then proj.Unit else Vector3.xAxis
		end
	end)
end

return SphericalGravityController

