--!strict
-- SphericalCameraController.luau
-- Parallel-transported 360-degree spherical third-person camera with
-- per-frame ReferenceFrameController rotational transport (zero horizon spin on rotating worlds).

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local UserGameSettings = UserSettings():GetService("UserGameSettings")

local SphericalCameraController = {}
local LocalPlayer = Players.LocalPlayer

local RENDER_BIND_NAME = "SphericalCameraStep"
local MAX_SAFE_DELTA_POS = 400

local referenceFrameController: any = nil
local starshipController: any = nil
local gravityController: any = nil
local loadingController: any = nil
local testingModeController: any = nil
local actLook: InputAction? = nil
local actOrbitHold: InputAction? = nil
local actZoom: InputAction? = nil
local actMousePos: InputAction? = nil

local pendingLookDelta = Vector2.zero
local pendingZoom = 0
local lastDragPos: Vector2? = nil

local currentUp = Vector3.yAxis
local horizonBasis = CFrame.new() -- Parallel-transported tangent basis (UpVector == currentUp)
local yaw = 0
local pitch = math.rad(-14)
local zoomDist = 18
local minZoom = 9
local maxZoom = 34
local smoothedLookCF = CFrame.new()
local hasOrientedOnce = false
local initialized = false

local function fromToRotation(fromVec: Vector3, toVec: Vector3): CFrame
	if fromVec.Magnitude < 1e-5 or toVec.Magnitude < 1e-5 then
		return CFrame.identity
	end
	local f = fromVec.Unit
	local t = toVec.Unit
	local dot = math.clamp(f:Dot(t), -1, 1)
	if dot > 0.99999 then
		return CFrame.identity
	end
	if dot < -0.99999 then
		local ortho = if math.abs(f.X) < 0.9 then Vector3.xAxis else Vector3.yAxis
		local axis = f:Cross(ortho).Unit
		return CFrame.fromAxisAngle(axis, math.pi)
	end
	local axis = f:Cross(t).Unit
	local angle = math.acos(dot)
	return CFrame.fromAxisAngle(axis, angle)
end

local function buildBasisFromUp(upVec: Vector3): CFrame
	local u = if upVec.Magnitude > 1e-5 then upVec.Unit else Vector3.yAxis
	local refFwd = if math.abs(u:Dot(Vector3.new(0, 0, -1))) < 0.95 then Vector3.new(0, 0, -1) else Vector3.xAxis
	local right = refFwd:Cross(u).Unit
	local back = right:Cross(u).Unit
	return CFrame.fromMatrix(Vector3.zero, right, u, back)
end

function SphericalCameraController.GetCameraBasis(): (Vector3, Vector3)
	-- Returns tangent Forward and Right projected cleanly onto the current spherical horizon
	local camCF = smoothedLookCF
	local up = currentUp
	local fwd = camCF.LookVector - up * camCF.LookVector:Dot(up)
	if fwd.Magnitude < 1e-4 then
		fwd = horizonBasis.LookVector - up * horizonBasis.LookVector:Dot(up)
		if fwd.Magnitude < 1e-4 then
			local ref = if math.abs(up.X) < 0.9 then Vector3.xAxis else Vector3.zAxis
			fwd = up:Cross(ref).Unit
		else
			fwd = fwd.Unit
		end
	else
		fwd = fwd.Unit
	end
	local right = fwd:Cross(up).Unit
	return fwd, right
end

local camParams = RaycastParams.new()
camParams.FilterType = Enum.RaycastFilterType.Exclude
camParams.IgnoreWater = true
local camDist = -1 -- smoothed collision-limited camera distance (-1: not set yet)

-- Tree canopies and branches are visual-only meshes (no collision), so the pull-in below can't
-- catch them and a tree behind the player would fill the whole screen. Fade any foliage mesh
-- that sits between the camera and the character instead.
local FOLIAGE_FADE = 0.8
local fadedFoliage: { [BasePart]: boolean } = {}
local folderCentres = setmetatable({}, { __mode = "k" })
local nearFoliage: { BasePart } = {}
local lastFoliageGather = 0
local function clearFoliageFade()
	for p in pairs(fadedFoliage) do
		if p.Parent then
			p.LocalTransparencyModifier = 0
		end
	end
	table.clear(fadedFoliage)
end
local function foliageCentre(p: BasePart): Vector3
	local vc = p:GetAttribute("VisCentre")
	if typeof(vc) == "Vector3" then
		return p.CFrame:PointToWorldSpace(vc)
	end
	return p.Position
end
local function gatherFoliage(focus: Vector3, reach: number)
	table.clear(nearFoliage)
	-- Parked ships too: their parts don't block the camera, so right after stepping out the view
	-- often sat inside the hull. Fade the parts between the camera and the character instead.
	local ships = workspace:FindFirstChild("PlayerShips")
	if ships then
		for _, ship in ipairs(ships:GetChildren()) do
			if ship:IsA("Model") and (ship:GetPivot().Position - focus).Magnitude < reach + 40 then
				for _, p in ipairs(ship:GetDescendants()) do
					if p:IsA("BasePart") and p.Transparency < 1 then
						table.insert(nearFoliage, p)
					end
				end
			end
		end
	end
	local forest = workspace:FindFirstChild("ClientForest")
	if not forest then
		return
	end
	for _, f in ipairs(forest:GetChildren()) do
		if f:IsA("Folder") and string.sub(f.Name, 1, 6) == "Flora_" then
			local c = folderCentres[f]
			if not c then
				local first = f:FindFirstChildWhichIsA("BasePart")
				if first then
					c = first.Position
					folderCentres[f] = c
				end
			end
			if c and (c - focus).Magnitude < reach + 110 then
				for _, p in ipairs(f:GetChildren()) do
					if p:IsA("MeshPart") and (foliageCentre(p) - focus).Magnitude < reach + p.Size.Magnitude * 0.5 then
						table.insert(nearFoliage, p)
					end
				end
			end
		end
	end
end
local function updateFoliageFade(camPos: Vector3, focus: Vector3)
	local seg = focus - camPos
	local segLen = seg.Magnitude
	local now = os.clock()
	if now - lastFoliageGather > 0.25 then
		lastFoliageGather = now
		gatherFoliage(focus, segLen + 4)
	end
	if segLen < 1e-3 then
		clearFoliageFade()
		return
	end
	local dirU = seg / segLen
	local nowFaded: { [BasePart]: boolean } = {}
	for _, p in ipairs(nearFoliage) do
		if p.Parent then
			local rel = foliageCentre(p) - camPos
			local t = math.clamp(rel:Dot(dirU), 0, segLen)
			local s = p.Size
			local rad = (s.X + s.Y + s.Z) / 6
			if (rel - dirU * t).Magnitude < rad then
				nowFaded[p] = true
				if not fadedFoliage[p] then
					p.LocalTransparencyModifier = FOLIAGE_FADE
				end
			end
		end
	end
	for p in pairs(fadedFoliage) do
		if not nowFaded[p] and p.Parent then
			p.LocalTransparencyModifier = 0
		end
	end
	fadedFoliage = nowFaded
end
local function stepCamera(dt: number)
	-- Yield camera completely to LoadingController, TestingModeController, StarshipController, or ExternalCameraLock
	if workspace:GetAttribute("ExternalCameraLock") == true
		or (testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode())
		or (loadingController and loadingController.IsActive and loadingController.IsActive())
		or (starshipController and starshipController.IsPiloting and starshipController.IsPiloting())
	then
		pendingLookDelta = Vector2.zero
		pendingZoom = 0
		if next(fadedFoliage) then
			clearFoliageFade()
		end
		return
	end

	local camera = workspace.CurrentCamera
	local char = LocalPlayer and LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not camera or not hrp then
		return
	end

	local targetUp = Vector3.yAxis
	if gravityController then
		if gravityController.GetUpDirection then
			targetUp = gravityController.GetUpDirection()
		elseif gravityController.GetUpVector then
			targetUp = gravityController.GetUpVector()
		end
	end
	if targetUp.Magnitude < 1e-4 then
		targetUp = Vector3.yAxis
	else
		targetUp = targetUp.Unit
	end

	-- Snap horizon basis cleanly on first active frame so tilted/southern spawns never start inverted
	if not hasOrientedOnce then
		hasOrientedOnce = true
		currentUp = targetUp
		horizonBasis = buildBasisFromUp(targetUp)
	else
		-- Rigidly transport horizonBasis & currentUp by planetary axial rotation deltaCF.Rotation!
		if referenceFrameController and referenceFrameController.GetActiveBody then
			local activeBody = referenceFrameController.GetActiveBody()
			local blendAlpha = referenceFrameController.GetFrameBlendAlpha()
			if activeBody and blendAlpha >= 0.5 then
				local deltaCF: CFrame = referenceFrameController.GetFrameDeltaCF()
				if deltaCF.Position.Magnitude <= MAX_SAFE_DELTA_POS then
					local rotDelta = deltaCF.Rotation
					if not rotDelta:FuzzyEq(CFrame.identity, 1e-6) then
						horizonBasis = (rotDelta * horizonBasis).Rotation
						currentUp = rotDelta:VectorToWorldSpace(currentUp).Unit
					end
				end
			end
		end

		-- Smoothly parallel-transport horizonBasis from currentUp -> targetUp (no pole flips!)
		local rawBlend = currentUp:Lerp(targetUp, math.clamp(10 * dt, 0, 1))
		local blendedUp = if rawBlend.Magnitude > 1e-4 then rawBlend.Unit else targetUp
		local upRotDelta = fromToRotation(currentUp, blendedUp)
		horizonBasis = (upRotDelta * horizonBasis).Rotation
		currentUp = blendedUp
	end

	-- Read accumulated IAS CameraLook + MousePosition drag fallback while RMB held
	local orbitHeld = (actOrbitHold ~= nil) and (actOrbitHold:GetState() == true)
	local mouseDelta = pendingLookDelta
	pendingLookDelta = Vector2.zero

	if orbitHeld then
		if mouseDelta.Magnitude < 0.001 and actMousePos then
			local curMP = actMousePos:GetState()
			if typeof(curMP) == "Vector2" then
				if lastDragPos then
					mouseDelta = curMP - lastDragPos
				end
				lastDragPos = curMP
			end
		end
		if mouseDelta.Magnitude > 0.001 then
			local sens = 0.0020 * math.clamp(UserGameSettings.MouseSensitivity, 0.1, 4.0)
			local dx = math.clamp(mouseDelta.X, -120, 120)
			local dy = math.clamp(mouseDelta.Y, -120, 120)
			yaw -= dx * sens
			pitch = math.clamp(pitch - dy * sens, math.rad(-75), math.rad(75))
		end
	else
		-- Gamepad Thumbstick2 support when not holding RMB
		local stickVal = if actLook then actLook:GetState() else Vector2.zero
		if typeof(stickVal) == "Vector2" and stickVal.Magnitude > 0.14 and stickVal.Magnitude <= 1.05 then
			yaw -= stickVal.X * 2.5 * dt
			pitch = math.clamp(pitch + stickVal.Y * 2.1 * dt, math.rad(-75), math.rad(75))
		end
	end

	if math.abs(pendingZoom) > 0.01 then
		zoomDist = math.clamp(zoomDist - pendingZoom * 2.8, minZoom, maxZoom)
		pendingZoom = 0
	end

	local orbitRot = horizonBasis * CFrame.Angles(0, yaw, 0) * CFrame.Angles(pitch, 0, 0)
	local focusPos = hrp.Position + currentUp * 2.4
	local desiredCamPos = focusPos - orbitRot.LookVector * zoomDist

	-- Collision pullback so camera never clips inside terrain, trunks, rocks or outpost walls.
	-- A sphere cast (not a thin ray) keeps the near plane out of surfaces at grazing angles; the
	-- camera moves in at once when something blocks it and eases back out when it clears, instead
	-- of snapping in and out as trunks pass between you and the camera.
	camParams.FilterDescendantsInstances = { char }
	local dir = desiredCamPos - focusPos
	local want = dir.Magnitude
	if want > 1e-3 then
		local allowed = want
		local okC, hit = pcall(function()
			return workspace:Spherecast(focusPos, 0.6, dir, camParams)
		end)
		if okC and hit then
			allowed = math.max(hit.Distance - 0.15, 0.5)
		end
		if camDist < 0 or allowed < camDist then
			camDist = allowed
		else
			camDist += (allowed - camDist) * (1 - math.exp(-dt * 7))
		end
		desiredCamPos = focusPos + dir / want * camDist
	end

	updateFoliageFade(desiredCamPos, focusPos)
	local finalCF = CFrame.lookAt(desiredCamPos, focusPos, currentUp)
	smoothedLookCF = finalCF
	camera.CameraType = Enum.CameraType.Scriptable
	camera.CFrame = finalCF
end

function SphericalCameraController.Init(deps: any)
	camDist = -1
	referenceFrameController = deps.ReferenceFrameController
	starshipController = deps.StarshipController
	gravityController = deps.GravityController
	loadingController = deps.LoadingController
	testingModeController = deps.TestingModeController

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
	actLook = onFootCtx:FindFirstChild("CameraLook") :: InputAction?
	actOrbitHold = onFootCtx:FindFirstChild("CameraOrbitHold") :: InputAction?
	actZoom = onFootCtx:FindFirstChild("CameraZoom") :: InputAction?
	actMousePos = onFootCtx:FindFirstChild("MousePos") :: InputAction?

	if actOrbitHold then
		actOrbitHold.Pressed:Connect(function()
			if (testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode())
				or (starshipController and starshipController.IsPiloting and starshipController.IsPiloting())
			then
				return
			end
			UserInputService.MouseBehavior = Enum.MouseBehavior.LockCurrentPosition
			local mp = if actMousePos then actMousePos:GetState() else nil
			lastDragPos = if typeof(mp) == "Vector2" then mp else nil
		end)
		actOrbitHold.Released:Connect(function()
			if not (testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode()) then
				UserInputService.MouseBehavior = Enum.MouseBehavior.Default
			end
			lastDragPos = nil
		end)
	end

	if actLook then
		actLook.StateChanged:Connect(function(val: any)
			if typeof(val) == "Vector2" then
				pendingLookDelta += val
			end
		end)
	end

	if actZoom then
		actZoom.StateChanged:Connect(function(val: any)
			if type(val) == "number" then
				pendingZoom += val
			end
		end)
	end

	-- Bind at RenderPriority.Camera so ReferenceFrameStep (+0), GravityTransport (+5), and Collider (+6) have already run!
	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BIND_NAME)
	end)
	RunService:BindToRenderStep(RENDER_BIND_NAME, Enum.RenderPriority.Camera.Value, function(dt: number)
		stepCamera(dt)
	end)
end

return SphericalCameraController

