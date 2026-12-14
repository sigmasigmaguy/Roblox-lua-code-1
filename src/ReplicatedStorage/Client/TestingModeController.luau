--!strict
-- TestingModeController.luau
-- Solar System & Astrophysics Showcase Console + Director Camera (Orbit / Free-Fly):
--   * Toggle via F2, F4 (GlobalContext.ToggleTestingMode), or Top-Right Pill
--   * Real-Time Star Spectral Class Switcher (O, B, A, F, G, K, M)
--   * Procedural System Seed Randomizer + Default (4207) Reset
--   * Orbital Time-Warp (0x Pause, 1x, 10x, 50x, 200x, 1000x)
--   * Live Moving-Body Teleport / Orbit Switcher for Host Star, ALL Planets, Moons, Asteroid Belt & Aegis Station
--   * Cloud / Asteroid Belt / Quadtree / LOD / Halo / Props toggles + Live Astrophysics Telemetry Card

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")
local UserInputService = game:GetService("UserInputService")
local UserGameSettings = UserSettings():GetService("UserGameSettings")

local TestingModeController = {}
local LocalPlayer = Players.LocalPlayer

local ALLOW_TESTING_MODE = true

local COLOR_BG = Color3.fromRGB(10, 14, 24)
local COLOR_BG_ALT = Color3.fromRGB(16, 22, 38)
local COLOR_ACCENT = Color3.fromRGB(72, 214, 255)
local COLOR_GOLD = Color3.fromRGB(255, 198, 76)
local COLOR_GREEN = Color3.fromRGB(82, 232, 162)
local COLOR_TEXT = Color3.fromRGB(238, 244, 255)
local COLOR_MUTED = Color3.fromRGB(148, 168, 198)

local SPECTRAL_CLASSES: { { Class: string, Color: Color3 } } = {
	{ Class = "O", Color = Color3.fromRGB(140, 185, 255) },
	{ Class = "B", Color = Color3.fromRGB(165, 208, 255) },
	{ Class = "A", Color = Color3.fromRGB(220, 235, 255) },
	{ Class = "F", Color = Color3.fromRGB(255, 248, 228) },
	{ Class = "G", Color = Color3.fromRGB(255, 224, 148) },
	{ Class = "K", Color = Color3.fromRGB(255, 174, 102) },
	{ Class = "M", Color = Color3.fromRGB(255, 108, 78) },
}

local TIME_WARP_SCALES = { 0, 1, 10, 50, 200, 1000 }
local ASTEROID_BELT_ID = "__asteroid_belt__"

local isTestingMode = false
local camMode: "Orbit" | "FreeFly" = "Orbit"
local selectedBodyId = "verdant_prime"
local flySpeed = 400
local currentTimeWarp = 1
local atmoOverride: "Auto" | "Space" | "Planet" = "Auto"
local timeOverride: number? = nil

-- Orbit camera state
local orbitYaw = math.rad(25)
local orbitPitch = math.rad(22)
local orbitDist = 2800

-- Free-fly camera state
local freePos = Vector3.new(35000, 1400, 2400)
local freeYaw = 0
local freePitch = 0
local prevTrackedCenter: Vector3? = nil

-- Dependencies
local remotes: any = nil
local planetRegistry: any = nil
local planetMath: any = nil
local atmosphericScattering: any = nil
local referenceFrameController: any = nil
local starRenderer: any = nil
local quadtreeRenderer: any = nil
local cloudRenderer: any = nil
local asteroidBeltRenderer: any = nil
local voxelStreamer: any = nil
local propStreamer: any = nil
local hudController: any = nil
local atmosphereController: any = nil
local loadingController: any = nil
local localCollider: any = nil
local starshipController: any = nil

-- Input contexts & actions
local onFootCtx: InputContext? = nil
local shipCtx: InputContext? = nil
local directorCtx: InputContext? = nil
local actMove: InputAction? = nil
local actElev: InputAction? = nil
local actBoost: InputAction? = nil
local actLook: InputAction? = nil
local actOrbitHold: InputAction? = nil
local actZoom: InputAction? = nil
local actMousePos: InputAction? = nil
local pendingLookDelta = Vector2.zero
local pendingZoom = 0
local lastDragPos: Vector2? = nil

-- UI refs
local modeBtn: TextButton? = nil
local modeStroke: UIStroke? = nil
local inspectorDrawer: Frame? = nil
local telemetryCard: Frame? = nil
local telemetryText: TextLabel? = nil
local starReadoutLabel: TextLabel? = nil
local bodyListFrame: Frame? = nil

local starClassBtns: { [string]: TextButton } = {}
local warpBtns: { [number]: TextButton } = {}
local cameraModeBtns: { [string]: TextButton } = {}
local speedBtns: { [number]: TextButton } = {}
local bodyBtns: { [string]: TextButton } = {}
local toggleBtns: { [string]: TextButton } = {}
local atmoBtns: { [string]: TextButton } = {}
local timeBtns: { [string]: TextButton } = {}

local fpsAccum = 0
local fpsFrames = 0
local currentFps = 60

local function addCorner(inst: GuiObject, r: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r)
	c.Parent = inst
end

local function addStroke(inst: GuiObject, col: Color3, trans: number, thick: number?): UIStroke
	local s = Instance.new("UIStroke")
	s.Color = col
	s.Transparency = trans
	s.Thickness = thick or 1
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = inst
	return s
end

local function stylePillBtn(btn: TextButton, active: boolean, activeCol: Color3)
	btn.BackgroundColor3 = if active then activeCol else COLOR_BG_ALT
	btn.BackgroundTransparency = if active then 0.14 else 0.16
	btn.TextColor3 = if active then Color3.fromRGB(8, 14, 24) else COLOR_TEXT
end

local function getBodiesTable(): { [string]: any }
	if not planetRegistry then return {} end
	return planetRegistry.Bodies or planetRegistry.Planets or {}
end

local function getBeltCenterAndRadius(): (Vector3, number)
	local beltCfg = planetRegistry and planetRegistry.AsteroidBeltConfig
	local innerR = (beltCfg and (beltCfg.InnerRadius or beltCfg.MinRadius)) or 47000
	local outerR = (beltCfg and (beltCfg.OuterRadius or beltCfg.MaxRadius)) or 53500
	local midR = (innerR + outerR) * 0.5
	local starCenter = (planetRegistry and planetRegistry.Star and planetRegistry.Star.Center) or Vector3.zero
	return starCenter + Vector3.new(midR, 0, 0), 120
end

local function getSelectedTarget(): (any?, Vector3, number, boolean)
	if selectedBodyId == ASTEROID_BELT_ID then
		local pos, r = getBeltCenterAndRadius()
		return {
			Id = ASTEROID_BELT_ID,
			Name = "Main Asteroid Belt",
			Archetype = "Keplerian Belt",
			Kind = "Belt",
			Center = pos,
			Radius = r,
			IsSpherical = false,
			IsLandable = false,
			Velocity = Vector3.zero,
			WorldCF = CFrame.new(pos),
		}, pos, r, false
	end

	local star = planetRegistry and planetRegistry.Star
	if star and (selectedBodyId == star.Id or selectedBodyId == "solaris_prime" or selectedBodyId == "__host_star__") then
		local pos = star.Center or Vector3.zero
		local r = star.RadiusStuds or 5500
		return {
			Id = star.Id or "solaris_prime",
			Name = star.Name or "Solaris Prime",
			Archetype = star.Classification or "Star",
			Kind = "Star",
			Center = pos,
			Radius = r,
			IsSpherical = true,
			IsLandable = false,
			Velocity = Vector3.zero,
			WorldCF = CFrame.new(pos),
			StarData = star,
		}, pos, r, true
	end

	local bodies = getBodiesTable()
	local body = bodies[selectedBodyId] or bodies.verdant_prime
	if body then
		local pos = if typeof(body.Center) == "Vector3" then body.Center else Vector3.zero
		local r = body.Radius or 980
		return body, pos, r, false
	end

	return nil, Vector3.zero, 980, false
end

local function getStarDirectionFrom(pos: Vector3): Vector3
	if starRenderer and starRenderer.GetStarDirectionFrom then
		local ok, dir = pcall(function()
			return starRenderer.GetStarDirectionFrom(pos)
		end)
		if ok and typeof(dir) == "Vector3" and dir.Magnitude > 0.01 then
			return dir.Unit
		end
	end
	local starCenter = (planetRegistry and planetRegistry.Star and planetRegistry.Star.Center) or Vector3.zero
	local toStar = starCenter - pos
	if toStar.Magnitude > 1 then
		return toStar.Unit
	end
	return Vector3.new(0.6, 0.4, -0.6).Unit
end

local function syncFreeFlyFromCamera()
	local cam = workspace.CurrentCamera
	if not cam then return end
	freePos = cam.CFrame.Position
	local look = cam.CFrame.LookVector
	freeYaw = math.atan2(-look.X, -look.Z)
	freePitch = math.asin(math.clamp(look.Y, -0.99, 0.99))
end

local function syncOrbitFromPosition(pos: Vector3)
	local _, center, radius, _ = getSelectedTarget()
	local offset = pos - center
	local d = math.max(radius + 18, offset.Magnitude)
	local dir = if offset.Magnitude > 0.01 then offset.Unit else Vector3.new(0, 0.3, 1).Unit
	orbitDist = d
	orbitPitch = math.asin(math.clamp(dir.Y, -0.98, 0.98))
	orbitYaw = math.atan2(dir.X, dir.Z)
end

local function setCameraPreset(pos: Vector3, lookAt: Vector3, mode: "Orbit" | "FreeFly"?)
	local cam = workspace.CurrentCamera
	if not cam then return end
	cam.CameraType = Enum.CameraType.Scriptable
	cam.FieldOfView = 58
	cam.CFrame = CFrame.lookAt(pos, lookAt, Vector3.yAxis)
	if mode then
		camMode = mode
	end
	syncOrbitFromPosition(pos)
	syncFreeFlyFromCamera()
	local _, center, _, _ = getSelectedTarget()
	prevTrackedCenter = center
	for k, b in pairs(cameraModeBtns) do
		stylePillBtn(b, k == camMode, COLOR_ACCENT)
	end
end

local function frameSelectedBody()
	local body, center, radius, isStar = getSelectedTarget()
	if not body then return end

	if selectedBodyId == ASTEROID_BELT_ID then
		setCameraPreset(center + Vector3.new(260, 120, 420), center, "FreeFly")
		return
	end

	if isStar then
		local dist = math.clamp(radius * 2.4, 9000, 24000)
		setCameraPreset(center + Vector3.new(dist * 0.85, dist * 0.32, dist * 0.42), center, "Orbit")
		return
	end

	if body.IsStation or body.Kind == "Station" then
		setCameraPreset(center + Vector3.new(220, 110, 280), center, "Orbit")
		return
	end

	-- Position camera on the sunlit side slightly off-axis so atmosphere limb + terminator pop!
	local toStar = getStarDirectionFrom(center)
	local side = toStar:Cross(Vector3.yAxis)
	if side.Magnitude < 0.05 then
		side = Vector3.xAxis
	else
		side = side.Unit
	end
	local viewDir = (toStar * 0.68 + side * 0.62 + Vector3.yAxis * 0.38).Unit
	local dist = math.max(radius * 2.85, radius + 340)
	setCameraPreset(center + viewDir * dist, center, "Orbit")
end

local function refreshAllButtonStyles()
	local star = planetRegistry and planetRegistry.Star
	local curStarClass = if star then star.SpectralClass else "G"
	for _, spec in ipairs(SPECTRAL_CLASSES) do
		local btn = starClassBtns[spec.Class]
		if btn then
			stylePillBtn(btn, spec.Class == curStarClass, spec.Color)
		end
	end

	if starReadoutLabel and planetRegistry then
		local sName = if star and star.Name then string.upper(star.Name) else "SOLARIS PRIME"
		local sCls = if star and star.Classification then star.Classification else curStarClass
		local sTemp = math.floor(((star and star.TemperatureK) or 5778) + 0.5)
		starReadoutLabel.Text = string.format("%s  •  %s  •  %d K  •  SEED %s", sName, sCls, sTemp, tostring(planetRegistry.Seed or 4207))
		if star and star.ColorRGB then
			starReadoutLabel.TextColor3 = star.ColorRGB
		end
	end

	for _, sc in ipairs(TIME_WARP_SCALES) do
		local btn = warpBtns[sc]
		if btn then
			stylePillBtn(btn, currentTimeWarp == sc, if sc == 0 then COLOR_GOLD else COLOR_ACCENT)
		end
	end

	for k, b in pairs(cameraModeBtns) do
		stylePillBtn(b, k == camMode, COLOR_ACCENT)
	end
	for spd, b in pairs(speedBtns) do
		stylePillBtn(b, spd == flySpeed, COLOR_ACCENT)
	end
	for pid, b in pairs(bodyBtns) do
		stylePillBtn(b, pid == selectedBodyId, COLOR_GOLD)
	end

	local opts = if quadtreeRenderer and quadtreeRenderer.GetDebugOptions then quadtreeRenderer.GetDebugOptions() else {}
	for k, b in pairs(toggleBtns) do
		if k == "ShowClouds" then
			local on = if cloudRenderer and cloudRenderer.IsEnabled then cloudRenderer.IsEnabled() else true
			stylePillBtn(b, on, COLOR_GREEN)
		elseif k == "ShowAsteroids" then
			local on = if asteroidBeltRenderer and asteroidBeltRenderer.IsEnabled then asteroidBeltRenderer.IsEnabled() else true
			stylePillBtn(b, on, COLOR_GREEN)
		elseif k == "ShowProps" then
			local on = if propStreamer and propStreamer.IsEnabled then propStreamer.IsEnabled() else true
			stylePillBtn(b, on, COLOR_GREEN)
		else
			local on = opts[k] == true
			stylePillBtn(b, on, if k == "ColorByLODDepth" or k == "FreezeLOD" then COLOR_GOLD else COLOR_GREEN)
		end
	end

	for k, b in pairs(atmoBtns) do
		stylePillBtn(b, k == atmoOverride, COLOR_ACCENT)
	end
	for k, b in pairs(timeBtns) do
		local isCur = (k == "Auto" and timeOverride == nil)
			or (k == "Day" and timeOverride == 14.5)
			or (k == "Sunset" and timeOverride == 18.1)
			or (k == "Night" and timeOverride == 2.0)
		stylePillBtn(b, isCur, COLOR_GOLD)
	end
end

local function triggerSystemRegenerate(newSeed: number, forcedStarClass: string?)
	if not planetRegistry then return end
	if planetRegistry.RegenerateSystem then
		pcall(function()
			planetRegistry.RegenerateSystem(newSeed, forcedStarClass)
		end)
	end
	if remotes and remotes.SystemSync then
		pcall(function()
			remotes.SystemSync:FireServer({
				Action = "Regenerate",
				Seed = newSeed,
				ForcedStarClass = forcedStarClass or "",
			})
		end)
	end
	refreshAllButtonStyles()
end

function TestingModeController.SetStarClass(spectralClass: string)
	local seed = (planetRegistry and planetRegistry.Seed) or 4207
	triggerSystemRegenerate(seed, spectralClass)
end

function TestingModeController.RandomizeSeed()
	local newSeed = math.random(1000, 99999)
	triggerSystemRegenerate(newSeed, nil)
end

function TestingModeController.ResetDefaultSeed()
	triggerSystemRegenerate(4207, nil)
end

function TestingModeController.SetTimeWarp(scale: number)
	currentTimeWarp = scale
	if referenceFrameController and referenceFrameController.SetTimeScaleOverride then
		referenceFrameController.SetTimeScaleOverride(scale)
	end
	refreshAllButtonStyles()
end

function TestingModeController.SelectBody(bodyId: string)
	selectedBodyId = bodyId
	frameSelectedBody()
	refreshAllButtonStyles()
end

function TestingModeController.IsTestingMode(): boolean
	return isTestingMode
end

function TestingModeController.GetAtmosphereOverride(): ("Auto" | "Space" | "Planet", number?)
	return atmoOverride, timeOverride
end

function TestingModeController.SetTestingMode(enabled: boolean)
	if not ALLOW_TESTING_MODE then return end
	if isTestingMode == enabled then return end
	isTestingMode = enabled

	local char = LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?

	if isTestingMode then
		if hrp then
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.AssemblyAngularVelocity = Vector3.zero
			hrp.Anchored = true
		end
		if onFootCtx then onFootCtx.Enabled = false end
		if shipCtx then shipCtx.Enabled = false end
		if directorCtx then directorCtx.Enabled = true end
		if hudController and hudController.SetHUDVisible then
			hudController.SetHUDVisible(false)
		end

		frameSelectedBody()
	else
		if directorCtx then directorCtx.Enabled = false end
		local piloting = starshipController and starshipController.IsPiloting and starshipController.IsPiloting()
		if piloting then
			if shipCtx then shipCtx.Enabled = true end
		else
			if onFootCtx then onFootCtx.Enabled = true end
		end
		atmoOverride = "Auto"
		timeOverride = nil
		if hrp and not piloting then
			hrp.Anchored = false
			hrp.AssemblyLinearVelocity = Vector3.zero
		end
		if localCollider and hrp then
			localCollider.ForceUpdateAt(hrp.Position)
		end
		if hudController and hudController.SetHUDVisible then
			hudController.SetHUDVisible(true)
		end
		local cam = workspace.CurrentCamera
		if cam then cam.FieldOfView = 70 end
	end

	if modeBtn then
		modeBtn.Text = if isTestingMode then "DIRECTOR [F2]" else "F2"
		modeBtn.Size = if isTestingMode then UDim2.fromOffset(124, 34) else UDim2.fromOffset(36, 34)
		modeBtn.BackgroundTransparency = if isTestingMode then 0.2 else 0.56
		modeBtn.TextColor3 = if isTestingMode then COLOR_GOLD else COLOR_MUTED
	end
	if modeStroke then
		modeStroke.Color = if isTestingMode then COLOR_GOLD else COLOR_TEXT
		modeStroke.Transparency = if isTestingMode then 0.42 else 0.86
	end
	if inspectorDrawer then inspectorDrawer.Visible = isTestingMode end
	if telemetryCard then telemetryCard.Visible = isTestingMode end
	refreshAllButtonStyles()
end

local function dropPlayerUnderCamera()
	local cam = workspace.CurrentCamera
	local body, center, radius, isStar = getSelectedTarget()
	local char = LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not cam or not body or not hrp then return end

	-- Don't drop onto non-landable stars/gas giants/belt — default back to verdant_prime!
	if isStar or selectedBodyId == ASTEROID_BELT_ID or body.IsLandable == false then
		local bodies = getBodiesTable()
		body = bodies.verdant_prime
		if not body then return end
		center = body.Center or Vector3.zero
		radius = body.Radius or 980
	end

	local targetPos: Vector3
	local targetUp: Vector3
	if body.IsSpherical and planetMath then
		local worldOffset = cam.CFrame.Position - center
		local worldDir = if worldOffset.Magnitude > 1 then worldOffset.Unit else Vector3.yAxis
		local worldCF = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(center)
		local localDir = worldCF:VectorToObjectSpace(worldDir).Unit
		local surfR = radius
		local ok, visR = pcall(function()
			return planetMath.SampleSurface(body, localDir, false)
		end)
		if ok and type(visR) == "number" then
			surfR = visR
		end
		targetPos = worldCF:PointToWorldSpace(localDir * (surfR + 5.5))
		targetUp = worldCF:VectorToWorldSpace(localDir).Unit
	else
		local worldCF = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(center)
		targetPos = worldCF:PointToWorldSpace(Vector3.new(0, 12, 0))
		targetUp = worldCF.UpVector
	end

	local right, fwd = if planetMath and planetMath.GetTangentBasis
		then planetMath.GetTangentBasis(targetUp)
		else Vector3.xAxis, Vector3.zAxis
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.CFrame = CFrame.fromMatrix(targetPos, right, targetUp, -fwd)
	if localCollider and localCollider.ForceUpdateAt then
		localCollider.ForceUpdateAt(targetPos)
	end
	if propStreamer and propStreamer.ForceUpdateAt then
		propStreamer.ForceUpdateAt(targetPos)
	end
	TestingModeController.SetTestingMode(false)
end

local function makePillButton(parent: Instance, text: string, onClick: () -> ()): TextButton
	local b = Instance.new("TextButton")
	b.BackgroundColor3 = COLOR_BG_ALT
	b.BackgroundTransparency = 0.16
	b.Text = text
	b.TextColor3 = COLOR_TEXT
	b.TextSize = 11
	b.Font = Enum.Font.GothamBold
	b.TextTruncate = Enum.TextTruncate.AtEnd
	b.AutoButtonColor = true
	b.Parent = parent
	addCorner(b, 6)
	addStroke(b, COLOR_ACCENT, 0.72, 1)
	b.MouseButton1Click:Connect(onClick)
	return b
end

local function rebuildBodySwitcherButtons()
	if not bodyListFrame then return end
	for _, ch in ipairs(bodyListFrame:GetChildren()) do
		if ch:IsA("TextButton") then
			ch:Destroy()
		end
	end
	table.clear(bodyBtns)

	local orderIdx = 0
	local function addBodyBtn(id: string, label: string)
		orderIdx += 1
		local btn = makePillButton(bodyListFrame :: Frame, label, function()
			TestingModeController.SelectBody(id)
		end)
		btn.Size = UDim2.new(1, 0, 0, 24)
		btn.LayoutOrder = orderIdx
		btn.TextXAlignment = Enum.TextXAlignment.Left
		local pad = Instance.new("UIPadding")
		pad.PaddingLeft = UDim.new(0, 8)
		pad.PaddingRight = UDim.new(0, 6)
		pad.Parent = btn
		bodyBtns[id] = btn
	end

	-- 1. Host Star
	local star = planetRegistry and planetRegistry.Star
	if star then
		local sId = star.Id or "solaris_prime"
		addBodyBtn(sId, string.format("★ %s (%s)", star.Name or "Solaris Prime", star.Classification or "Star"))
	end

	-- 2. Every Body in PlanetRegistry.Order (Planets, Moons, Stations)
	local bodies = getBodiesTable()
	local order = (planetRegistry and planetRegistry.Order) or {}
	for _, pid in ipairs(order) do
		local b = bodies[pid]
		if type(b) == "table" and b.Kind ~= "Star" then
			local kind = b.Kind or (if b.IsStation then "Station" else "Planet")
			local prefix = if kind == "Moon" then "   ☾ " elseif kind == "Station" then "   ◈ " else "● "
			local tag = b.Archetype or kind
			addBodyBtn(pid, string.format("%s%s  [%s]", prefix, b.Name or pid, tag))
		end
	end

	-- 3. Main Asteroid Belt
	addBodyBtn(ASTEROID_BELT_ID, "☄ Main Asteroid Belt")

	-- Ensure selectedBodyId still exists after seed change
	if selectedBodyId ~= ASTEROID_BELT_ID and not bodyBtns[selectedBodyId] then
		selectedBodyId = if bodies.verdant_prime then "verdant_prime" else (order[1] or (star and star.Id) or "verdant_prime")
	end

	refreshAllButtonStyles()
end

local function buildUI()
	if not ALLOW_TESTING_MODE then return end
	local playerGui = LocalPlayer:WaitForChild("PlayerGui")
	local old = playerGui:FindFirstChild("TestingModeUI")
	if old then old:Destroy() end

	local gui = Instance.new("ScreenGui")
	gui.Name = "TestingModeUI"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 50
	gui.Parent = playerGui

	-- 1. Subtle Top-Right Director Toggle Pill (unobtrusive in gameplay; expands when active)
	local pill = Instance.new("TextButton")
	pill.Name = "ModeToggleButton"
	pill.AnchorPoint = Vector2.new(1, 0)
	pill.Position = UDim2.new(1, -18, 0, 18)
	pill.Size = UDim2.fromOffset(36, 34)
	pill.BackgroundColor3 = COLOR_BG
	pill.BackgroundTransparency = 0.56
	pill.Text = "F2"
	pill.TextColor3 = COLOR_MUTED
	pill.TextSize = 11
	pill.Font = Enum.Font.GothamBold
	pill.AutoButtonColor = true
	pill.Parent = gui
	addCorner(pill, 10)
	modeStroke = addStroke(pill, COLOR_TEXT, 0.86, 1)
	modeBtn = pill

	pill.MouseButton1Click:Connect(function()
		TestingModeController.SetTestingMode(not isTestingMode)
	end)

	-- 2. Left-Side Solar System & Astrophysics Showcase Console
	local drawer = Instance.new("Frame")
	drawer.Name = "InspectorDrawer"
	drawer.Position = UDim2.new(0, 14, 0, 14)
	drawer.Size = UDim2.new(0, 292, 1, -28)
	drawer.BackgroundColor3 = COLOR_BG
	drawer.BackgroundTransparency = 0.12
	drawer.Visible = false
	drawer.Parent = gui
	addCorner(drawer, 12)
	addStroke(drawer, COLOR_GOLD, 0.45, 1.2)
	inspectorDrawer = drawer

	local header = Instance.new("TextLabel")
	header.Position = UDim2.fromOffset(14, 10)
	header.Size = UDim2.new(1, -28, 0, 20)
	header.BackgroundTransparency = 1
	header.Text = "SOLAR SYSTEM DIRECTOR"
	header.TextColor3 = COLOR_GOLD
	header.TextSize = 14
	header.Font = Enum.Font.GothamBlack
	header.TextXAlignment = Enum.TextXAlignment.Left
	header.Parent = drawer

	local sub = Instance.new("TextLabel")
	sub.Position = UDim2.fromOffset(14, 30)
	sub.Size = UDim2.new(1, -28, 0, 14)
	sub.BackgroundTransparency = 1
	sub.Text = "RMB Drag: Orbit/Look • Wheel: Zoom • WASD/QE: Fly"
	sub.TextColor3 = COLOR_MUTED
	sub.TextSize = 10
	sub.Font = Enum.Font.GothamMedium
	sub.TextXAlignment = Enum.TextXAlignment.Left
	sub.Parent = drawer

	local scroll = Instance.new("ScrollingFrame")
	scroll.Position = UDim2.fromOffset(10, 50)
	scroll.Size = UDim2.new(1, -20, 1, -60)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 4
	scroll.ScrollBarImageColor3 = COLOR_ACCENT
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.fromOffset(0, 0)
	scroll.Parent = drawer

	local list = Instance.new("UIListLayout")
	list.FillDirection = Enum.FillDirection.Vertical
	list.Padding = UDim.new(0, 6)
	list.SortOrder = Enum.SortOrder.LayoutOrder
	list.Parent = scroll

	local order = 0
	local function nextOrder(): number
		order += 1
		return order
	end

	local function addSectionTitle(txt: string)
		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -4, 0, 16)
		lbl.BackgroundTransparency = 1
		lbl.Text = txt
		lbl.TextColor3 = COLOR_ACCENT
		lbl.TextSize = 10
		lbl.Font = Enum.Font.GothamBold
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.LayoutOrder = nextOrder()
		lbl.Parent = scroll
	end

	local function addButtonRow(cols: number, height: number?): Frame
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, -4, 0, height or 26)
		row.BackgroundTransparency = 1
		row.LayoutOrder = nextOrder()
		row.Parent = scroll
		local gl = Instance.new("UIGridLayout")
		gl.CellSize = UDim2.new(1 / cols, -4, 1, 0)
		gl.CellPadding = UDim2.fromOffset(4, 4)
		gl.SortOrder = Enum.SortOrder.LayoutOrder
		gl.Parent = row
		return row
	end

	-- Section 1: Star Spectral Class Switcher (O, B, A, F, G, K, M)
	addSectionTitle("HOST STAR SPECTRAL CLASS")
	local starInfo = Instance.new("TextLabel")
	starInfo.Size = UDim2.new(1, -4, 0, 15)
	starInfo.BackgroundTransparency = 1
	starInfo.Text = "SOLARIS PRIME • G2V • 5,780 K • SEED 4207"
	starInfo.TextColor3 = COLOR_GOLD
	starInfo.TextSize = 10
	starInfo.Font = Enum.Font.Code
	starInfo.TextXAlignment = Enum.TextXAlignment.Left
	starInfo.LayoutOrder = nextOrder()
	starInfo.Parent = scroll
	starReadoutLabel = starInfo

	local starRow = addButtonRow(7, 26)
	for _, spec in ipairs(SPECTRAL_CLASSES) do
		local cls = spec.Class
		local btn = makePillButton(starRow, cls, function()
			TestingModeController.SetStarClass(cls)
		end)
		starClassBtns[cls] = btn
	end

	-- Section 2: System Seed Randomizer
	local seedRow = addButtonRow(2, 26)
	makePillButton(seedRow, "New System Seed", function()
		TestingModeController.RandomizeSeed()
	end)
	makePillButton(seedRow, "Default (4207)", function()
		TestingModeController.ResetDefaultSeed()
	end)

	-- Section 3: Orbital Time-Warp
	addSectionTitle("ORBITAL TIME-WARP")
	local warpRow = addButtonRow(#TIME_WARP_SCALES, 24)
	for _, sc in ipairs(TIME_WARP_SCALES) do
		local label = if sc == 0 then "0x" elseif sc >= 1000 then "1kx" else (tostring(sc) .. "x")
		local btn = makePillButton(warpRow, label, function()
			TestingModeController.SetTimeWarp(sc)
		end)
		btn.TextSize = 10
		warpBtns[sc] = btn
	end

	-- Section 4: Camera Mode & Speed
	addSectionTitle("CAMERA MODE & SPEED")
	local camRow = addButtonRow(2, 26)
	cameraModeBtns.Orbit = makePillButton(camRow, "Orbit Body", function()
		camMode = "Orbit"
		local cam = workspace.CurrentCamera
		if cam then syncOrbitFromPosition(cam.CFrame.Position) end
		refreshAllButtonStyles()
	end)
	cameraModeBtns.FreeFly = makePillButton(camRow, "Free-Fly", function()
		camMode = "FreeFly"
		syncFreeFlyFromCamera()
		refreshAllButtonStyles()
	end)

	local spdRow = addButtonRow(4, 24)
	for _, spd in ipairs({ 60, 400, 1500, 5000 }) do
		local label = if spd >= 1000 then string.format("%.1fk", spd / 1000) else tostring(spd)
		speedBtns[spd] = makePillButton(spdRow, label, function()
			flySpeed = spd
			refreshAllButtonStyles()
		end)
	end

	-- Section 5: Quick Teleport / Orbit Camera Body Switcher (Dynamic!)
	addSectionTitle("TELEPORT / ORBIT CELESTIAL BODY")
	local bList = Instance.new("Frame")
	bList.Name = "BodyList"
	bList.Size = UDim2.new(1, -4, 0, 0)
	bList.AutomaticSize = Enum.AutomaticSize.Y
	bList.BackgroundTransparency = 1
	bList.LayoutOrder = nextOrder()
	bList.Parent = scroll
	local bLayout = Instance.new("UIListLayout")
	bLayout.FillDirection = Enum.FillDirection.Vertical
	bLayout.Padding = UDim.new(0, 4)
	bLayout.SortOrder = Enum.SortOrder.LayoutOrder
	bLayout.Parent = bList
	bodyListFrame = bList

	-- Section 6: Star-Relative View Presets
	addSectionTitle("VIEW PRESETS")
	local preRow1 = addButtonRow(2, 24)
	makePillButton(preRow1, "Full Orbit Day", function()
		frameSelectedBody()
	end)
	makePillButton(preRow1, "Terminator / Sunset", function()
		local body, center, radius, _ = getSelectedTarget()
		if not body then return end
		local toStar = getStarDirectionFrom(center)
		local side = toStar:Cross(Vector3.yAxis)
		if side.Magnitude < 0.05 then side = Vector3.xAxis else side = side.Unit end
		local viewDir = (side * 0.92 - toStar * 0.22 + Vector3.yAxis * 0.25).Unit
		setCameraPreset(center + viewDir * math.max(radius * 2.55, radius + 300), center, "Orbit")
	end)
	local preRow2 = addButtonRow(2, 24)
	makePillButton(preRow2, "Low Orbit Skim", function()
		local body, center, radius, _ = getSelectedTarget()
		if not body then return end
		local toStar = getStarDirectionFrom(center)
		local side = toStar:Cross(Vector3.yAxis)
		if side.Magnitude < 0.05 then side = Vector3.xAxis else side = side.Unit end
		local upDir = (Vector3.yAxis * 0.72 + toStar * 0.65).Unit
		local pos = center + upDir * (radius * 1.24)
		local look = center + (upDir * 0.6 + side * 0.8).Unit * radius
		setCameraPreset(pos, look, "FreeFly")
	end)
	makePillButton(preRow2, "Surface Outpost", function()
		local body, center, radius, isStar = getSelectedTarget()
		if not body or isStar then return end
		local worldCF = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(center)
		local localDir = (body.LocalSpawnDir or Vector3.yAxis).Unit
		local surfR = radius + 8
		if body.IsSpherical and planetMath then
			local ok, visR = pcall(function() return planetMath.SampleSurface(body, localDir, false) end)
			if ok and type(visR) == "number" then surfR = visR + 4 end
		end
		local sp = worldCF:PointToWorldSpace(localDir * surfR)
		local up = worldCF:VectorToWorldSpace(localDir).Unit
		local right = worldCF.RightVector
		local fwd = worldCF.LookVector
		setCameraPreset(sp + up * 26 + right * 34 + fwd * 44, sp, "FreeFly")
	end)
	local preRow3 = addButtonRow(2, 24)
	makePillButton(preRow3, "Equator (90°)", function()
		local body, center, radius, isStar = getSelectedTarget()
		if not body or isStar or not body.IsSpherical then return end
		local worldCF = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(center)
		local eqPos = worldCF:PointToWorldSpace(Vector3.xAxis * (radius + 45))
		local up = worldCF.RightVector
		setCameraPreset(eqPos + up * 40 + worldCF.LookVector * 65, eqPos - up * 25, "FreeFly")
	end)
	makePillButton(preRow3, "South Glacier", function()
		local body, center, radius, isStar = getSelectedTarget()
		if not body or isStar or not body.IsSpherical then return end
		local worldCF = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(center)
		local spPos = worldCF:PointToWorldSpace(-Vector3.yAxis * (radius + 55))
		setCameraPreset(spPos - worldCF.UpVector * 45 + worldCF.RightVector * 70, spPos + worldCF.UpVector * 20, "FreeFly")
	end)

	-- Section 7: Render & LOD Toggles
	addSectionTitle("RENDER & LOD LAYERS")
	local layerDefs = {
		{ Key = "ShowClouds", Label = "Clouds" },
		{ Key = "ShowAsteroids", Label = "Asteroid Belt" },
		{ Key = "ShowQuadtree", Label = "Quadtree Mesh" },
		{ Key = "ColorByLODDepth", Label = "LOD Colors" },
		{ Key = "ShowOrbitalShell", Label = "Orbital Globes" },
		{ Key = "ShowHalo", Label = "Atmo Shells" },
		{ Key = "ShowProps", Label = "Surface Props" },
		{ Key = "FreezeLOD", Label = "Freeze LOD" },
	}
	for i = 1, #layerDefs, 2 do
		local cols = if (i + 1) <= #layerDefs then 2 else 1
		local r = addButtonRow(cols, 24)
		for j = 0, cols - 1 do
			local def = layerDefs[i + j]
			toggleBtns[def.Key] = makePillButton(r, def.Label, function()
				if def.Key == "ShowClouds" then
					if cloudRenderer and cloudRenderer.SetEnabled and cloudRenderer.IsEnabled then
						cloudRenderer.SetEnabled(not cloudRenderer.IsEnabled())
					end
				elseif def.Key == "ShowAsteroids" then
					if asteroidBeltRenderer and asteroidBeltRenderer.SetEnabled and asteroidBeltRenderer.IsEnabled then
						asteroidBeltRenderer.SetEnabled(not asteroidBeltRenderer.IsEnabled())
					end
				elseif def.Key == "ShowProps" then
					if propStreamer and propStreamer.SetEnabled and propStreamer.IsEnabled then
						propStreamer.SetEnabled(not propStreamer.IsEnabled())
					end
				elseif quadtreeRenderer and quadtreeRenderer.GetDebugOptions and quadtreeRenderer.SetDebugOptions then
					local cur = quadtreeRenderer.GetDebugOptions()
					quadtreeRenderer.SetDebugOptions({ [def.Key] = not cur[def.Key] })
				end
				refreshAllButtonStyles()
			end)
		end
	end

	-- Section 8: Atmosphere & Sun Time Overrides
	addSectionTitle("ATMOSPHERE & SOLAR OVERRIDE")
	local atmoRow = addButtonRow(3, 24)
	for _, mode in ipairs({ "Auto", "Space", "Planet" }) do
		atmoBtns[mode] = makePillButton(atmoRow, mode, function()
			atmoOverride = mode :: any
			refreshAllButtonStyles()
		end)
	end
	local timeRow = addButtonRow(4, 24)
	local timeDefs = {
		{ Key = "Auto", Val = nil },
		{ Key = "Day", Val = 14.5 },
		{ Key = "Sunset", Val = 18.1 },
		{ Key = "Night", Val = 2.0 },
	}
	for _, td in ipairs(timeDefs) do
		timeBtns[td.Key] = makePillButton(timeRow, td.Key, function()
			timeOverride = td.Val
			refreshAllButtonStyles()
		end)
	end

	-- Section 9: Actions
	addSectionTitle("ACTIONS")
	local actRow = addButtonRow(1, 28)
	local dropBtn = makePillButton(actRow, "DROP PLAYER HERE & PLAY", dropPlayerUnderCamera)
	dropBtn.BackgroundColor3 = COLOR_GREEN
	dropBtn.TextColor3 = Color3.fromRGB(8, 16, 22)

	local rebRow = addButtonRow(1, 24)
	makePillButton(rebRow, "Rebuild Celestial Renderers", function()
		if quadtreeRenderer and quadtreeRenderer.ForceRebuildAll then quadtreeRenderer.ForceRebuildAll() end
		if voxelStreamer and voxelStreamer.ClearAll then voxelStreamer.ClearAll() end
	end)

	-- 3. Bottom-Right Expanded Astrophysics & Engine Telemetry Card
	local tel = Instance.new("Frame")
	tel.Name = "TelemetryCard"
	tel.AnchorPoint = Vector2.new(1, 1)
	tel.Position = UDim2.new(1, -18, 1, -18)
	tel.Size = UDim2.fromOffset(312, 128)
	tel.BackgroundColor3 = COLOR_BG
	tel.BackgroundTransparency = 0.14
	tel.Visible = false
	tel.Parent = gui
	addCorner(tel, 10)
	addStroke(tel, COLOR_ACCENT, 0.52, 1)
	telemetryCard = tel

	local telLbl = Instance.new("TextLabel")
	telLbl.Position = UDim2.fromOffset(10, 8)
	telLbl.Size = UDim2.new(1, -20, 1, -16)
	telLbl.BackgroundTransparency = 1
	telLbl.Text = "ASTROPHYSICS TELEMETRY"
	telLbl.TextColor3 = COLOR_TEXT
	telLbl.TextSize = 11
	telLbl.Font = Enum.Font.Code
	telLbl.TextXAlignment = Enum.TextXAlignment.Left
	telLbl.TextYAlignment = Enum.TextYAlignment.Top
	telLbl.Parent = tel
	telemetryText = telLbl

	rebuildBodySwitcherButtons()
	refreshAllButtonStyles()
end

function TestingModeController.RebuildForNewSystem()
	rebuildBodySwitcherButtons()
	if isTestingMode then
		frameSelectedBody()
	end
end

function TestingModeController.Init(deps: {
	Inputs: Instance,
	Remotes: any?,
	PlanetRegistry: any,
	SphericalPlanetMath: any,
	AtmosphericScattering: any?,
	ReferenceFrameController: any?,
	StarRenderer: any?,
	PlanetQuadtreeRenderer: any,
	CloudRenderer: any?,
	AsteroidBeltRenderer: any?,
	VoxelTerrainStreamer: any?,
	SurfacePropStreamer: any,
	HUDController: any,
	AtmosphereController: any,
	LoadingController: any,
	LocalTerrainCollider: any,
	StarshipController: any?,
})
	if not ALLOW_TESTING_MODE then return end
	remotes = deps.Remotes
	planetRegistry = deps.PlanetRegistry
	planetMath = deps.SphericalPlanetMath
	atmosphericScattering = deps.AtmosphericScattering
	referenceFrameController = deps.ReferenceFrameController
	-- The director camera keeps world-space state (fly position, yaw/pitch, orbit direction). Carry it
	-- through floating-origin / world-up re-alignments, otherwise the view teleports or snaps round
	-- every few degrees of travel while flying toward a planet (the "weird, choppy" approach).
	if referenceFrameController and referenceFrameController.FrameShifted and not TestingModeController._frameShiftConn then
		TestingModeController._frameShiftConn = referenceFrameController.FrameShifted.Event:Connect(function(transform, rotDelta)
			local okP, p = pcall(transform, freePos, nil)
			if okP and typeof(p) == "Vector3" then
				freePos = p
			end
			if typeof(rotDelta) == "CFrame" then
				local look = rotDelta:VectorToWorldSpace((CFrame.Angles(0, freeYaw, 0) * CFrame.Angles(freePitch, 0, 0)).LookVector)
				freePitch = math.clamp(math.asin(math.clamp(look.Y, -1, 1)), math.rad(-86), math.rad(86))
				freeYaw = math.atan2(-look.X, -look.Z)
				local cosP = math.cos(orbitPitch)
				local dir = rotDelta:VectorToWorldSpace(Vector3.new(cosP * math.sin(orbitYaw), math.sin(orbitPitch), cosP * math.cos(orbitYaw)))
				orbitPitch = math.clamp(math.asin(math.clamp(dir.Y, -1, 1)), math.rad(-86), math.rad(86))
				orbitYaw = math.atan2(dir.X, dir.Z)
			end
			-- the tracked body's centre jumps with the frame: not a motion to follow
			prevTrackedCenter = nil
		end)
	end
	starRenderer = deps.StarRenderer
	quadtreeRenderer = deps.PlanetQuadtreeRenderer
	cloudRenderer = deps.CloudRenderer
	asteroidBeltRenderer = deps.AsteroidBeltRenderer
	voxelStreamer = deps.VoxelTerrainStreamer
	propStreamer = deps.SurfacePropStreamer
	hudController = deps.HUDController
	atmosphereController = deps.AtmosphereController
	loadingController = deps.LoadingController
	localCollider = deps.LocalTerrainCollider
	starshipController = deps.StarshipController

	onFootCtx = deps.Inputs:FindFirstChild("OnFootContext") :: InputContext?
	shipCtx = deps.Inputs:FindFirstChild("StarshipContext") :: InputContext?
	directorCtx = deps.Inputs:FindFirstChild("DirectorContext") :: InputContext?

	-- Bind IAS GlobalContext.ToggleTestingMode (F4)
	local globalCtx = deps.Inputs:FindFirstChild("GlobalContext")
	local actToggle = globalCtx and globalCtx:FindFirstChild("ToggleTestingMode") :: InputAction?
	if actToggle then
		actToggle.Pressed:Connect(function()
			if loadingController and loadingController.IsActive() then return end
			TestingModeController.SetTestingMode(not isTestingMode)
		end)
	end

	-- Also bind F2 key directly for convenience
	UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
		if gameProcessed then return end
		if input.KeyCode == Enum.KeyCode.F2 then
			if loadingController and loadingController.IsActive() then return end
			TestingModeController.SetTestingMode(not isTestingMode)
		end
	end)

	if directorCtx then
		actMove = directorCtx:FindFirstChild("Move") :: InputAction?
		actElev = directorCtx:FindFirstChild("Elevate") :: InputAction?
		actBoost = directorCtx:FindFirstChild("Boost") :: InputAction?
		actLook = directorCtx:FindFirstChild("Look") :: InputAction?
		actOrbitHold = directorCtx:FindFirstChild("OrbitHold") :: InputAction?
		actZoom = directorCtx:FindFirstChild("Zoom") :: InputAction?
		actMousePos = directorCtx:FindFirstChild("MousePos") :: InputAction?

		if actOrbitHold then
			actOrbitHold.Pressed:Connect(function()
				if not isTestingMode then return end
				UserInputService.MouseBehavior = Enum.MouseBehavior.LockCurrentPosition
				local mp = if actMousePos then actMousePos:GetState() else nil
				lastDragPos = if typeof(mp) == "Vector2" then mp else nil
			end)
			actOrbitHold.Released:Connect(function()
				UserInputService.MouseBehavior = Enum.MouseBehavior.Default
				lastDragPos = nil
			end)
		end
		if actLook then
			actLook.StateChanged:Connect(function(val: any)
				if isTestingMode and typeof(val) == "Vector2" then
					pendingLookDelta += val
				end
			end)
		end
		if actZoom then
			actZoom.StateChanged:Connect(function(val: any)
				if isTestingMode and type(val) == "number" then
					pendingZoom += val
				end
			end)
		end
	end

	buildUI()

	RunService.RenderStepped:Connect(function(dt: number)
		fpsAccum += dt
		fpsFrames += 1
		if fpsAccum >= 0.4 then
			currentFps = math.floor(fpsFrames / fpsAccum + 0.5)
			fpsAccum = 0
			fpsFrames = 0
		end

		if not isTestingMode then return end
		if workspace:GetAttribute("ExternalCameraLock") == true then return end

		local cam = workspace.CurrentCamera
		local body, center, radius, isStar = getSelectedTarget()
		if not cam or not body then return end

		-- Track live moving body translation so FreeFly rides seamlessly with orbiting worlds!
		local bodyDelta = Vector3.zero
		if prevTrackedCenter then
			local diff = center - prevTrackedCenter
			if diff.Magnitude < 2000 then
				bodyDelta = diff
			end
		end
		prevTrackedCenter = center

		local lookHeld = (actOrbitHold ~= nil) and (actOrbitHold:GetState() == true)
		local lookDelta = pendingLookDelta
		pendingLookDelta = Vector2.zero
		if lookHeld and lookDelta.Magnitude < 0.001 and actMousePos then
			local curMP = actMousePos:GetState()
			if typeof(curMP) == "Vector2" then
				if lastDragPos then
					lookDelta = curMP - lastDragPos
				end
				lastDragPos = curMP
			end
		end
		local zoomVal = pendingZoom
		pendingZoom = 0

		local sens = 0.0020 * math.clamp(UserGameSettings.MouseSensitivity, 0.1, 4.0)
		if camMode == "Orbit" then
			if lookHeld and typeof(lookDelta) == "Vector2" then
				local dx = math.clamp(lookDelta.X, -120, 120)
				local dy = math.clamp(lookDelta.Y, -120, 120)
				orbitYaw -= dx * sens
				orbitPitch = math.clamp(orbitPitch + dy * sens, math.rad(-86), math.rad(86))
			end
			local minR = radius + (if isStar then 1200 else 18)
			local maxR = math.max(radius * 12, 48000)
			local altAbove = math.max(20, orbitDist - radius)
			if type(zoomVal) == "number" and math.abs(zoomVal) > 0.01 then
				local step = math.max(16, altAbove * 0.18)
				orbitDist = math.clamp(orbitDist - zoomVal * step, minR, maxR)
			end
			local moveVec = if actMove then actMove:GetState() else Vector2.zero
			if typeof(moveVec) == "Vector2" and moveVec.Magnitude > 0.05 then
				local step = math.max(35, altAbove * 1.1) * dt
				orbitDist = math.clamp(orbitDist - moveVec.Y * step, minR, maxR)
				orbitYaw += moveVec.X * 1.1 * dt
			end

			local cosP = math.cos(orbitPitch)
			local dir = Vector3.new(cosP * math.sin(orbitYaw), math.sin(orbitPitch), cosP * math.cos(orbitYaw))
			local camPos = center + dir * orbitDist
			cam.CameraType = Enum.CameraType.Scriptable
			cam.CFrame = CFrame.lookAt(camPos, center, Vector3.yAxis)
		else
			-- Free-Fly Spectator Camera (carries along with active orbiting body!)
			freePos += bodyDelta
			if lookHeld and typeof(lookDelta) == "Vector2" then
				local dx = math.clamp(lookDelta.X, -120, 120)
				local dy = math.clamp(lookDelta.Y, -120, 120)
				freeYaw -= dx * sens
				freePitch = math.clamp(freePitch - dy * sens, math.rad(-86), math.rad(86))
			end
			local rot = CFrame.Angles(0, freeYaw, 0) * CFrame.Angles(freePitch, 0, 0)
			local boostMult = if (actBoost and actBoost:GetState() == true) then 3.5 else 1.0
			local spd = flySpeed * boostMult

			local moveVec = if actMove then actMove:GetState() else Vector2.zero
			local elevVal = if actElev then actElev:GetState() else 0
			local delta = Vector3.zero
			if typeof(moveVec) == "Vector2" then
				delta += rot.LookVector * moveVec.Y + rot.RightVector * moveVec.X
			end
			if type(elevVal) == "number" then
				delta += Vector3.yAxis * elevVal
			end
			if type(zoomVal) == "number" and math.abs(zoomVal) > 0.01 then
				freePos += rot.LookVector * (zoomVal * spd * 0.25)
			end
			if delta.Magnitude > 0.01 then
				freePos += delta.Unit * spd * dt
			end

			cam.CameraType = Enum.CameraType.Scriptable
			cam.CFrame = CFrame.new(freePos) * rot
		end

		-- Update Expanded Live Astrophysics & Engine Telemetry Readout
		if telemetryText then
			local camPos = cam.CFrame.Position
			local toCam = camPos - center
			local alt = math.max(0, toCam.Magnitude - radius)
			local orbSpeed = if typeof(body.Velocity) == "Vector3" then body.Velocity.Magnitude else 0

			-- True solar zenith angle at camera's sub-satellite point
			local localUp = if toCam.Magnitude > 1 then toCam.Unit else Vector3.yAxis
			local toStar = getStarDirectionFrom(camPos)
			local cosZ = math.clamp(localUp:Dot(toStar), -1, 1)
			local zenithDeg = math.deg(math.acos(cosZ))
			local phaseTag = if cosZ > 0.15 then "DAY" elseif cosZ > -0.15 then "TWILIGHT" else "NIGHT"

			-- Biome sampling in planet-local space
			local biomeName = if isStar then "Photosphere" else "Space"
			if not isStar and body.IsSpherical and planetMath and toCam.Magnitude > 1 then
				local worldCF = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(center)
				local localDir = worldCF:VectorToObjectSpace(toCam).Unit
				local ok, _, _, _, _, bId = pcall(function()
					return planetMath.SampleSurface(body, localDir, false)
				end)
				if ok and type(bId) == "string" then
					biomeName = bId
				end
			end

			-- Live Sky RGB from AtmosphereController (physically coupled) or Lighting.Atmosphere
			local skyCol: Color3
			if atmosphereController and atmosphereController.GetSkyRGB then
				local okSky, sCol = pcall(function()
					return atmosphereController.GetSkyRGB()
				end)
				if okSky and typeof(sCol) == "Color3" then
					skyCol = sCol
				else
					local atmoObj = Lighting:FindFirstChildOfClass("Atmosphere")
					skyCol = if atmoObj then atmoObj.Color else Lighting.Ambient
				end
			else
				local atmoObj = Lighting:FindFirstChildOfClass("Atmosphere")
				skyCol = if atmoObj then atmoObj.Color else Lighting.Ambient
			end
			local sr, sg, sb = math.floor(skyCol.R * 255 + 0.5), math.floor(skyCol.G * 255 + 0.5), math.floor(skyCol.B * 255 + 0.5)

			-- EditableMesh & Asteroid stats
			local emUsed, emMax = 0, 48
			if quadtreeRenderer and quadtreeRenderer.GetStats then
				local qSt = quadtreeRenderer.GetStats()
				if type(qSt) == "table" then
					emUsed = qSt.ActivePatches or qSt.UsedSlots or qSt.ActiveSlots or qSt.LeafCount or 0
					emMax = qSt.MaxSlots or qSt.PoolSize or 48
				end
			end
			local astStreamed, astTotal = 0, 0
			if asteroidBeltRenderer and asteroidBeltRenderer.GetStats then
				local aSt = asteroidBeltRenderer.GetStats()
				if type(aSt) == "table" then
					astStreamed = aSt.StreamedCount or 0
					astTotal = aSt.TotalAsteroids or 0
				end
			end

			local star = planetRegistry and planetRegistry.Star
			local starCls = if star and star.Classification then star.Classification else "G2V"
			local starTemp = math.floor(((star and star.TemperatureK) or 5778) + 0.5)

			telemetryText.Text = string.format(
				"FPS: %d  |  BODY: %s (%s)\nSTAR: %s %dK  |  WARP: %dx  |  ORB: %d u/s\nALT: %d u  |  ZENITH: %.1f° (%s)\nSKY RGB: (%d,%d,%d)  |  BIOME: %s\nEM SLOTS: %d/%d  |  ASTEROIDS: %d/%d",
				currentFps,
				tostring(body.Name or body.Id),
				tostring(body.Archetype or body.Kind or ""),
				starCls,
				starTemp,
				currentTimeWarp,
				math.floor(orbSpeed + 0.5),
				math.floor(alt + 0.5),
				zenithDeg,
				phaseTag,
				sr,
				sg,
				sb,
				biomeName,
				emUsed,
				emMax,
				astStreamed,
				astTotal
			)
		end
	end)
end

return TestingModeController

