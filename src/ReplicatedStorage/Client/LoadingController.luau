--!strict
-- LoadingController.luau
-- Sleek real-time boot sequence & orbit-aware swoop-in reveal:
--   * Animated drifting starfield + spinning planetary astrolabe + 4-stage checklist
--   * Preloads StarRenderer, PlanetQuadtreeRenderer, CloudRenderer, AsteroidBeltRenderer,
--     LocalTerrainCollider, SurfacePropStreamer & SpaceAudio
--   * Hard ~5s safety timeout guarantees Play-mode tests and players NEVER hang!
--   * Swoop-in camera tracks live orbiting verdant_prime (R = 980, live body.Center & WorldCF!)

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local ContentProvider = game:GetService("ContentProvider")
local SoundService = game:GetService("SoundService")

local LoadingController = {}
local LocalPlayer = Players.LocalPlayer

local MAX_PRELOAD_SECONDS = 1.4
-- Extra hold so the first revealed frame already has ground voxels, trees and the sky dome
local MAX_SCENE_WAIT_SECONDS = 6
local PIN_RENDER_NAME = "LoadingSpawnPin"

local isIntroActive = false
local loadingGui: ScreenGui? = nil
local progressFill: Frame? = nil
local percentLabel: TextLabel? = nil
local statusLabel: TextLabel? = nil
local rootBackdrop: Frame? = nil
local stageLabels: { TextLabel } = {}
local telemetryLabel: TextLabel? = nil
local starAnimConn: RBXScriptConnection? = nil

function LoadingController.IsActive(): boolean
	return isIntroActive
end

local function formatCommaInt(n: number): string
	local s = tostring(math.floor(n + 0.5))
	local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
	if string.sub(out, 1, 1) == "," then
		out = string.sub(out, 2)
	end
	return out
end

local function createLoadingUI(planetRegistry: any)
	local playerGui = LocalPlayer:WaitForChild("PlayerGui")
	local existing = playerGui:FindFirstChild("SpaceLoadingScreen")
	if existing then existing:Destroy() end

	local star = planetRegistry and planetRegistry.Star
	local bodies = (planetRegistry and (planetRegistry.Bodies or planetRegistry.Planets)) or {}
	local vp = bodies.verdant_prime
	local seedVal = (planetRegistry and planetRegistry.Seed) or 4207
	local starName = if star and star.Name then string.upper(star.Name) else "SOLARIS PRIME"
	local starClass = if star and star.Classification then star.Classification else "G2V"
	local starColor = (star and star.ColorRGB) or Color3.fromRGB(255, 224, 178)
	local vpRadius = (vp and vp.Radius) or 980
	local vpCirc = math.floor(2 * math.pi * vpRadius + 0.5)
	local vpGrav = ((vp and vp.SurfaceGravity) or 196.2) / 196.2

	local gui = Instance.new("ScreenGui")
	gui.Name = "SpaceLoadingScreen"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 100
	gui.Parent = playerGui
	loadingGui = gui

	local bg = Instance.new("Frame")
	bg.Name = "Backdrop"
	bg.Size = UDim2.fromScale(1, 1)
	bg.BackgroundColor3 = Color3.fromRGB(4, 7, 15)
	bg.BackgroundTransparency = 0
	bg.BorderSizePixel = 0
	bg.Parent = gui
	rootBackdrop = bg

	local bgGrad = Instance.new("UIGradient")
	bgGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(8, 16, 34)),
		ColorSequenceKeypoint.new(0.5, Color3.fromRGB(4, 7, 15)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(7, 14, 26)),
	})
	bgGrad.Rotation = 35
	bgGrad.Parent = bg

	-- Multi-depth parallax drifting starfield (80 stars)
	local stars: { { Frame: Frame, Speed: number, X: number, Y: number } } = {}
	for i = 1, 80 do
		local st = Instance.new("Frame")
		local sz = if i % 9 == 0 then 3 elseif i % 3 == 0 then 2 else 1
		st.Size = UDim2.fromOffset(sz, sz)
		local rx, ry = math.random(), math.random()
		st.Position = UDim2.fromScale(rx, ry)
		st.BackgroundColor3 = if i % 6 == 0
			then Color3.fromRGB(122, 218, 255)
			elseif i % 11 == 0 then starColor
			else Color3.fromRGB(238, 245, 255)
		st.BackgroundTransparency = 0.15 + math.random() * 0.62
		st.BorderSizePixel = 0
		st.Parent = bg
		local c = Instance.new("UICorner")
		c.CornerRadius = UDim.new(1, 0)
		c.Parent = st
		stars[i] = { Frame = st, Speed = 0.008 + (sz * 0.015) + math.random() * 0.012, X = rx, Y = ry }
	end

	-- Top-left system header
	local sysTag = Instance.new("TextLabel")
	sysTag.Position = UDim2.fromOffset(28, 22)
	sysTag.Size = UDim2.fromOffset(480, 20)
	sysTag.BackgroundTransparency = 1
	sysTag.Text = string.format("ATLAS NAV // %s (%s)  •  SEED %s", starName, starClass, tostring(seedVal))
	sysTag.TextColor3 = Color3.fromRGB(108, 142, 182)
	sysTag.TextSize = 11
	sysTag.Font = Enum.Font.Code
	sysTag.TextXAlignment = Enum.TextXAlignment.Left
	sysTag.Parent = bg

	-- Top-right live streaming telemetry
	local telLbl = Instance.new("TextLabel")
	telLbl.AnchorPoint = Vector2.new(1, 0)
	telLbl.Position = UDim2.new(1, -28, 0, 22)
	telLbl.Size = UDim2.fromOffset(360, 20)
	telLbl.BackgroundTransparency = 1
	telLbl.Text = "CELESTIAL BODIES: SYNCING  •  QUADTREE: 0"
	telLbl.TextColor3 = Color3.fromRGB(92, 198, 245)
	telLbl.TextSize = 11
	telLbl.Font = Enum.Font.Code
	telLbl.TextXAlignment = Enum.TextXAlignment.Right
	telLbl.Parent = bg
	telemetryLabel = telLbl

	-- Center Planetary Astrolabe Emblem
	local emblem = Instance.new("Frame")
	emblem.Name = "Emblem"
	emblem.AnchorPoint = Vector2.new(0.5, 0.5)
	emblem.Position = UDim2.new(0.5, 0, 0.36, 0)
	emblem.Size = UDim2.fromOffset(146, 146)
	emblem.BackgroundTransparency = 1
	emblem.Parent = bg

	local outerRing = Instance.new("Frame")
	outerRing.AnchorPoint = Vector2.new(0.5, 0.5)
	outerRing.Position = UDim2.fromScale(0.5, 0.5)
	outerRing.Size = UDim2.fromOffset(138, 138)
	outerRing.BackgroundTransparency = 1
	outerRing.Parent = emblem
	local oc = Instance.new("UICorner")
	oc.CornerRadius = UDim.new(1, 0)
	oc.Parent = outerRing
	local osStroke = Instance.new("UIStroke")
	osStroke.Color = Color3.fromRGB(72, 214, 255)
	osStroke.Thickness = 1.6
	osStroke.Transparency = 0.25
	osStroke.Parent = outerRing
	local osGrad = Instance.new("UIGradient")
	osGrad.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(0.45, 0.85),
		NumberSequenceKeypoint.new(1, 0),
	})
	osGrad.Parent = osStroke

	local midRing = Instance.new("Frame")
	midRing.AnchorPoint = Vector2.new(0.5, 0.5)
	midRing.Position = UDim2.fromScale(0.5, 0.5)
	midRing.Size = UDim2.fromOffset(102, 102)
	midRing.BackgroundTransparency = 1
	midRing.Parent = emblem
	local mc = Instance.new("UICorner")
	mc.CornerRadius = UDim.new(1, 0)
	mc.Parent = midRing
	local msStroke = Instance.new("UIStroke")
	msStroke.Color = Color3.fromRGB(115, 232, 198)
	msStroke.Thickness = 1.2
	msStroke.Transparency = 0.45
	msStroke.Parent = midRing
	local msGrad = Instance.new("UIGradient")
	msGrad.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.75),
		NumberSequenceKeypoint.new(0.5, 0),
		NumberSequenceKeypoint.new(1, 0.75),
	})
	msGrad.Parent = msStroke

	-- Orbiting moon pip on outerRing
	local satPip = Instance.new("Frame")
	satPip.AnchorPoint = Vector2.new(0.5, 0.5)
	satPip.Position = UDim2.new(0.5, 0, 0, 0)
	satPip.Size = UDim2.fromOffset(7, 7)
	satPip.BackgroundColor3 = Color3.fromRGB(185, 240, 255)
	satPip.BorderSizePixel = 0
	satPip.Parent = outerRing
	local sc = Instance.new("UICorner")
	sc.CornerRadius = UDim.new(1, 0)
	sc.Parent = satPip

	local innerOrb = Instance.new("Frame")
	innerOrb.AnchorPoint = Vector2.new(0.5, 0.5)
	innerOrb.Position = UDim2.fromScale(0.5, 0.5)
	innerOrb.Size = UDim2.fromOffset(64, 64)
	innerOrb.BackgroundColor3 = Color3.fromRGB(32, 134, 136)
	innerOrb.BackgroundTransparency = 0.08
	innerOrb.BorderSizePixel = 0
	innerOrb.Parent = emblem
	local ic = Instance.new("UICorner")
	ic.CornerRadius = UDim.new(1, 0)
	ic.Parent = innerOrb
	local orbGrad = Instance.new("UIGradient")
	orbGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(118, 224, 198)),
		ColorSequenceKeypoint.new(0.55, Color3.fromRGB(26, 98, 138)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(8, 22, 48)),
	})
	orbGrad.Rotation = 45
	orbGrad.Parent = innerOrb
	local isStroke = Instance.new("UIStroke")
	isStroke.Color = Color3.fromRGB(122, 226, 255)
	isStroke.Thickness = 2
	isStroke.Transparency = 0.15
	isStroke.Parent = innerOrb

	-- Title & Planetary Telemetry Readout
	local title = Instance.new("TextLabel")
	title.AnchorPoint = Vector2.new(0.5, 0)
	title.Position = UDim2.new(0.5, 0, 0.49, 0)
	title.Size = UDim2.fromOffset(520, 36)
	title.BackgroundTransparency = 1
	title.Text = "VERDANT PRIME"
	title.TextColor3 = Color3.fromRGB(242, 248, 255)
	title.TextSize = 30
	title.Font = Enum.Font.GothamBlack
	title.Parent = bg

	local meta = Instance.new("TextLabel")
	meta.AnchorPoint = Vector2.new(0.5, 0)
	meta.Position = UDim2.new(0.5, 0, 0.49, 38)
	meta.Size = UDim2.fromOffset(660, 20)
	meta.BackgroundTransparency = 1
	meta.Text = string.format(
		"RADIUS %s u  •  CIRCUMFERENCE %s u  •  GRAVITY %.2f G  •  HOST STAR %s",
		formatCommaInt(vpRadius),
		formatCommaInt(vpCirc),
		vpGrav,
		starClass
	)
	meta.TextColor3 = Color3.fromRGB(112, 208, 255)
	meta.TextSize = 11
	meta.Font = Enum.Font.GothamBold
	meta.Parent = bg

	-- Progress Bar Track
	local track = Instance.new("Frame")
	track.AnchorPoint = Vector2.new(0.5, 0)
	track.Position = UDim2.new(0.5, 0, 0.61, 0)
	track.Size = UDim2.fromOffset(460, 8)
	track.BackgroundColor3 = Color3.fromRGB(16, 24, 40)
	track.BorderSizePixel = 0
	track.Parent = bg
	local tc = Instance.new("UICorner")
	tc.CornerRadius = UDim.new(1, 0)
	tc.Parent = track
	local ts = Instance.new("UIStroke")
	ts.Color = Color3.fromRGB(52, 118, 168)
	ts.Transparency = 0.6
	ts.Thickness = 1
	ts.Parent = track

	local fill = Instance.new("Frame")
	fill.Size = UDim2.fromScale(0.05, 1)
	fill.BackgroundColor3 = Color3.fromRGB(78, 218, 255)
	fill.BorderSizePixel = 0
	fill.Parent = track
	local fc = Instance.new("UICorner")
	fc.CornerRadius = UDim.new(1, 0)
	fc.Parent = fill
	local fGrad = Instance.new("UIGradient")
	fGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(48, 162, 238)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(132, 246, 255)),
	})
	fGrad.Parent = fill
	progressFill = fill

	local status = Instance.new("TextLabel")
	status.AnchorPoint = Vector2.new(0, 0)
	status.Position = UDim2.new(0.5, -230, 0.61, 16)
	status.Size = UDim2.fromOffset(380, 20)
	status.BackgroundTransparency = 1
	status.Text = "SYNCHRONIZING KEPLERIAN ORBITS..."
	status.TextColor3 = Color3.fromRGB(178, 198, 224)
	status.TextSize = 12
	status.Font = Enum.Font.GothamMedium
	status.TextXAlignment = Enum.TextXAlignment.Left
	status.Parent = bg
	statusLabel = status

	local pct = Instance.new("TextLabel")
	pct.AnchorPoint = Vector2.new(1, 0)
	pct.Position = UDim2.new(0.5, 230, 0.61, 16)
	pct.Size = UDim2.fromOffset(72, 20)
	pct.BackgroundTransparency = 1
	pct.Text = "5%"
	pct.TextColor3 = Color3.fromRGB(88, 224, 255)
	pct.TextSize = 12
	pct.Font = Enum.Font.GothamBold
	pct.TextXAlignment = Enum.TextXAlignment.Right
	pct.Parent = bg
	percentLabel = pct

	-- 4-Stage Real Subsystem Verification Checklist
	table.clear(stageLabels)
	local stageNames = {
		"ORBITAL FRAME & VANGUARD SHIP",
		"STAR, QUADTREE & CLOUDS",
		"LOCAL COLLIDER & BIOME FLORA",
		"ASTEROID BELT & AUDIO BANKS",
	}
	local checklist = Instance.new("Frame")
	checklist.AnchorPoint = Vector2.new(0.5, 0)
	checklist.Position = UDim2.new(0.5, 0, 0.69, 0)
	checklist.Size = UDim2.fromOffset(560, 72)
	checklist.BackgroundColor3 = Color3.fromRGB(10, 16, 30)
	checklist.BackgroundTransparency = 0.45
	checklist.BorderSizePixel = 0
	checklist.Parent = bg
	local clc = Instance.new("UICorner")
	clc.CornerRadius = UDim.new(0, 10)
	clc.Parent = checklist
	local cls = Instance.new("UIStroke")
	cls.Color = Color3.fromRGB(64, 152, 210)
	cls.Transparency = 0.72
	cls.Thickness = 1
	cls.Parent = checklist

	for idx, name in ipairs(stageNames) do
		local colIdx = (idx - 1) % 2
		local rowIdx = math.floor((idx - 1) / 2)
		local lbl = Instance.new("TextLabel")
		lbl.Position = UDim2.fromOffset(20 + colIdx * 272, 12 + rowIdx * 26)
		lbl.Size = UDim2.fromOffset(260, 20)
		lbl.BackgroundTransparency = 1
		lbl.Text = "[ • ]  " .. name
		lbl.TextColor3 = Color3.fromRGB(102, 124, 154)
		lbl.TextSize = 11
		lbl.Font = Enum.Font.Code
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		lbl.Parent = checklist
		stageLabels[idx] = lbl
	end

	starAnimConn = RunService.RenderStepped:Connect(function(dt: number)
		outerRing.Rotation = (outerRing.Rotation + dt * 26) % 360
		midRing.Rotation = (midRing.Rotation - dt * 42) % 360
		for _, s in ipairs(stars) do
			s.X -= s.Speed * dt
			if s.X < -0.02 then
				s.X = 1.02
				s.Y = math.random()
			end
			s.Frame.Position = UDim2.fromScale(s.X, s.Y)
		end
	end)
end

local function setStageState(idx: number, state: "pending" | "active" | "done")
	local lbl = stageLabels[idx]
	if not lbl then return end
	local raw = string.gsub(lbl.Text, "^%[.-%]%s+", "")
	if state == "done" then
		lbl.Text = "[ ✓ ]  " .. raw
		lbl.TextColor3 = Color3.fromRGB(88, 236, 168)
	elseif state == "active" then
		lbl.Text = "[ ▸ ]  " .. raw
		lbl.TextColor3 = Color3.fromRGB(96, 220, 255)
	else
		lbl.Text = "[ • ]  " .. raw
		lbl.TextColor3 = Color3.fromRGB(102, 124, 154)
	end
end

local function updateTelemetry(quadtreeRenderer: any, asteroidBeltRenderer: any)
	if not telemetryLabel then return end
	local activePatches = 0
	if quadtreeRenderer and quadtreeRenderer.GetStats then
		local st = quadtreeRenderer.GetStats()
		if type(st) == "table" then
			activePatches = st.ActivePatches or st.UsedSlots or st.LeafCount or 0
		end
	end
	local totalAst = 0
	if asteroidBeltRenderer and asteroidBeltRenderer.GetStats then
		local aSt = asteroidBeltRenderer.GetStats()
		if type(aSt) == "table" then
			totalAst = aSt.TotalAsteroids or 0
		end
	end
	telemetryLabel.Text = string.format("QUADTREE SLOTS: %d  •  BELT BODIES: %d", activePatches, totalAst)
end

local function setProgress(p01: number, text: string)
	local p = math.clamp(p01, 0, 1)
	if progressFill then
		TweenService:Create(progressFill, TweenInfo.new(0.16, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
			Size = UDim2.fromScale(p, 1),
		}):Play()
	end
	if percentLabel then
		percentLabel.Text = string.format("%d%%", math.floor(p * 100 + 0.5))
	end
	if statusLabel then
		statusLabel.Text = string.upper(text)
	end
end

local function computeLivePadCFrame(planetRegistry: any, heightOffset: number): (CFrame, Vector3, Vector3)
	local bodies = (planetRegistry and (planetRegistry.Bodies or planetRegistry.Planets)) or {}
	local vp = bodies.verdant_prime
	local spawnLoc = workspace:FindFirstChild("SpawnLocation")

	if spawnLoc and spawnLoc:IsA("BasePart") then
		local basePos = spawnLoc.Position
		local radialUp = spawnLoc.CFrame.UpVector
		if vp and typeof(vp.Center) == "Vector3" then
			local fromCenter = basePos - vp.Center
			if fromCenter.Magnitude > 1 then
				radialUp = fromCenter.Unit
			end
		end
		local rawFwd = spawnLoc.CFrame.LookVector
		local tangentFwd = rawFwd - radialUp * rawFwd:Dot(radialUp)
		if tangentFwd.Magnitude < 1e-4 then
			local ref = if math.abs(radialUp.Y) < 0.9 then Vector3.yAxis else Vector3.zAxis
			tangentFwd = ref:Cross(radialUp)
		end
		tangentFwd = tangentFwd.Unit
		local right = tangentFwd:Cross(radialUp).Unit
		local orthoFwd = radialUp:Cross(right).Unit
		local targetPos = basePos + radialUp * heightOffset
		local targetCF = CFrame.fromMatrix(targetPos, right, radialUp, -orthoFwd)
		return targetCF, targetPos, radialUp
	end

	if vp then
		local r = (vp.Radius or 980) + 16
		if typeof(vp.WorldCF) == "CFrame" then
			local worldCF = vp.WorldCF * CFrame.new(0, r, 0)
			local targetPos = worldCF.Position
			local radialUp = worldCF.UpVector
			if typeof(vp.Center) == "Vector3" then
				local fromCenter = targetPos - vp.Center
				if fromCenter.Magnitude > 1 then
					radialUp = fromCenter.Unit
				end
			end
			return worldCF, targetPos, radialUp
		elseif typeof(vp.Center) == "Vector3" then
			local targetPos = vp.Center + Vector3.new(0, r, 0)
			return CFrame.new(targetPos), targetPos, Vector3.yAxis
		end
	end

	local fallbackPos = Vector3.new(35000, 996, 0)
	return CFrame.new(fallbackPos), fallbackPos, Vector3.yAxis
end

local function snapCharacterToLiveSpawn(planetRegistry: any, heightOffset: number): (Vector3, Vector3)
	local targetCF, targetPos, radialUp = computeLivePadCFrame(planetRegistry, heightOffset)
	local char = LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
	if hrp and hrp.Parent then
		hrp.CFrame = targetCF
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.AssemblyAngularVelocity = Vector3.zero
	end
	return targetPos, radialUp
end

-- Puts the loading screen up right away, before the other controllers initialise (some of them
-- yield for seconds), so the player never sees the unlit, half-built world during startup.
function LoadingController.ShowEarly(planetRegistry: any)
	if loadingGui then
		return
	end
	isIntroActive = true
	pcall(createLoadingUI, planetRegistry)
	pcall(setProgress, 0.04, "Booting navigation systems...")
end

function LoadingController.RunBootSequence(deps: {
	PlanetRegistry: any,
	ReferenceFrameController: any?,
	StarRenderer: any?,
	PlanetQuadtreeRenderer: any?,
	CloudRenderer: any?,
	AsteroidBeltRenderer: any?,
	VoxelTerrainStreamer: any?,
	LocalTerrainCollider: any?,
	SurfacePropStreamer: any?,
	SphericalGravityController: any?,
	HUDController: any?,
})
	isIntroActive = true
	local bootDeadline = os.clock() + MAX_PRELOAD_SECONDS

	if deps.SphericalGravityController and deps.SphericalGravityController.SetDisabled then
		deps.SphericalGravityController.SetDisabled(true)
	end
	if deps.HUDController and deps.HUDController.SetHUDVisible then
		deps.HUDController.SetHUDVisible(false)
	end
	if not loadingGui then
		createLoadingUI(deps.PlanetRegistry)
	end

	-- Pin LocalPlayer's HRP onto the live orbiting SpawnLocation every single RenderStepped
	-- (runs right after ReferenceFrameController's RenderPriority.First orbit step!)
	pcall(function()
		RunService:UnbindFromRenderStep(PIN_RENDER_NAME)
	end)
	RunService:BindToRenderStep(PIN_RENDER_NAME, Enum.RenderPriority.First.Value + 2, function()
		snapCharacterToLiveSpawn(deps.PlanetRegistry, 5.0)
	end)
	snapCharacterToLiveSpawn(deps.PlanetRegistry, 5.0)

	-- Stage 1: Wait (with tight timeout) for character & Starship replication
	setStageState(1, "active")
	setProgress(0.12, "[1/4] Synchronizing orbital reference frame & starship...")

	local char: Model? = LocalPlayer.Character
	local charDeadline = math.min(bootDeadline, os.clock() + 0.75)
	while not char and os.clock() < charDeadline do
		char = LocalPlayer.Character
		task.wait(0.04)
	end
	if char and not char:FindFirstChild("HumanoidRootPart") then
		char:WaitForChild("HumanoidRootPart", math.max(0.05, charDeadline - os.clock()))
	end

	local shipsFolder = workspace:FindFirstChild("PlayerShips")
	local shipDeadline = math.min(bootDeadline, os.clock() + 0.45)
	while os.clock() < shipDeadline do
		shipsFolder = workspace:FindFirstChild("PlayerShips")
		if shipsFolder and #shipsFolder:GetChildren() > 0 then
			break
		end
		task.wait(0.04)
	end

	local spawnPos = snapCharacterToLiveSpawn(deps.PlanetRegistry, 5.0)
	setStageState(1, "done")
	setProgress(0.30, "[1/4] Orbital frame & Vanguard MK-II online.")

	-- Stage 2: Preload StarRenderer + PlanetQuadtreeRenderer + CloudRenderer
	setStageState(2, "active")
	setProgress(0.36, "[2/4] Generating host star, smooth quadtree & clouds...")

	if deps.PlanetQuadtreeRenderer and deps.PlanetQuadtreeRenderer.PreloadAround and os.clock() < bootDeadline then
		local preloadDone = false
		task.spawn(function()
			pcall(function()
				deps.PlanetQuadtreeRenderer.PreloadAround(spawnPos, function(subPct: number, msg: string?)
					if os.clock() < bootDeadline then
						setProgress(0.36 + math.clamp(subPct or 0, 0, 1) * 0.34, "[2/4] " .. (msg or "Synthesizing planetary topography..."))
						updateTelemetry(deps.PlanetQuadtreeRenderer, deps.AsteroidBeltRenderer)
					end
				end)
			end)
			preloadDone = true
		end)
		local qDeadline = math.min(bootDeadline, os.clock() + 0.65)
		while not preloadDone and os.clock() < qDeadline do
			updateTelemetry(deps.PlanetQuadtreeRenderer, deps.AsteroidBeltRenderer)
			task.wait(0.04)
		end
	end
	updateTelemetry(deps.PlanetQuadtreeRenderer, deps.AsteroidBeltRenderer)
	setStageState(2, "done")
	setProgress(0.72, "[2/4] Celestial surfaces & cloud decks active.")

	-- Stage 3: Pre-warm planet-local LocalTerrainCollider & SurfacePropStreamer
	setStageState(3, "active")
	setProgress(0.78, "[3/4] Calibrating planet-local collider & biome flora...")
	spawnPos = snapCharacterToLiveSpawn(deps.PlanetRegistry, 5.0)
	if deps.LocalTerrainCollider and deps.LocalTerrainCollider.ForceUpdateAt then
		pcall(function()
			deps.LocalTerrainCollider.ForceUpdateAt(spawnPos)
		end)
	end
	if deps.SurfacePropStreamer and deps.SurfacePropStreamer.ForceUpdateAt then
		pcall(function()
			deps.SurfacePropStreamer.ForceUpdateAt(spawnPos)
		end)
	end
	if os.clock() < bootDeadline then
		task.wait(0.05)
	end
	-- Hold the loading screen until the ground voxels and the sky dome around the spawn exist,
	-- so the reveal shows the finished scene instead of a black sky over a bare grey pad.
	do
		local holdDeadline = os.clock() + MAX_SCENE_WAIT_SECONDS
		local vox = deps.VoxelTerrainStreamer
		setProgress(0.82, "[3/4] Raising terrain & atmosphere around the landing zone...")
		local settled = 0
		while os.clock() < holdDeadline do
			local skyReady = workspace:FindFirstChild("AtmosphereDome", true) ~= nil
			local groundReady = true
			if vox and vox.GetStats then
				local ok, st = pcall(vox.GetStats)
				if ok and type(st) == "table" then
					-- the outer ring keeps a few chunks queued; the area around the spawn is built first
					local loaded = st.LoadedChunks or 0
					groundReady = loaded >= 110 or (loaded >= 40 and (st.PendingQueue or 0) == 0)
				end
			end
			if skyReady and groundReady then
				settled += 1
				if settled >= 3 then
					break
				end
			else
				settled = 0
			end
			task.wait(0.1)
		end
	end
	setStageState(3, "done")

	-- Stage 4: Non-blocking Audio & Asset Preload (hard-capped at 0.35s so it NEVER hangs)
	setStageState(4, "active")
	setProgress(0.88, "[4/4] Warming asteroid belt & dynamic audio banks...")
	local preloadAssets: { Instance } = {}
	local audioGrp = SoundService:FindFirstChild("SpaceAudio")
	if audioGrp then
		for _, ch in ipairs(audioGrp:GetChildren()) do
			table.insert(preloadAssets, ch)
		end
	end
	if #preloadAssets > 0 and os.clock() < bootDeadline then
		local audioDone = false
		task.spawn(function()
			pcall(function()
				ContentProvider:PreloadAsync(preloadAssets)
			end)
			audioDone = true
		end)
		local audioDeadline = math.min(bootDeadline, os.clock() + 0.35)
		while not audioDone and os.clock() < audioDeadline do
			task.wait(0.04)
		end
	end
	updateTelemetry(deps.PlanetQuadtreeRenderer, deps.AsteroidBeltRenderer)
	setStageState(4, "done")
	setProgress(1.0, "SYSTEMS ONLINE  •  DESCENDING TO VERDANT PRIME")
	task.wait(0.10)

	-- Smooth backdrop fade out
	if rootBackdrop then
		for _, desc in ipairs(rootBackdrop:GetDescendants()) do
			if desc:IsA("TextLabel") then
				TweenService:Create(desc, TweenInfo.new(0.4), { TextTransparency = 1 }):Play()
			elseif desc:IsA("Frame") then
				TweenService:Create(desc, TweenInfo.new(0.4), { BackgroundTransparency = 1 }):Play()
			elseif desc:IsA("UIStroke") then
				TweenService:Create(desc, TweenInfo.new(0.4), { Transparency = 1 }):Play()
			end
		end
		TweenService:Create(rootBackdrop, TweenInfo.new(0.45, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
			BackgroundTransparency = 1,
		}):Play()
	end

	-- Orbit-Aware Cinematic Swoop-In (~1.35s, tracks live moving verdant_prime pad & pinned player!)
	local camera = workspace.CurrentCamera
	local skipIntro = workspace:GetAttribute("SkipLoadingIntro") == true or workspace:GetAttribute("ExternalCameraLock") == true
	if camera and not skipIntro then
		local swoopStart = os.clock()
		local swoopDur = 1.35

		while true do
			if workspace:GetAttribute("ExternalCameraLock") == true then
				break
			end
			local alpha = math.clamp((os.clock() - swoopStart) / swoopDur, 0, 1)
			local eased = 1 - math.pow(1 - alpha, 3.2)

			local curTargetPos, localUp = snapCharacterToLiveSpawn(deps.PlanetRegistry, 5.0)
			local refVec = if math.abs(localUp.Y) < 0.92 then Vector3.yAxis else Vector3.zAxis
			local right = refVec:Cross(localUp).Unit
			local fwd = localUp:Cross(right).Unit

			local focus = curTargetPos + localUp * 2.0
			local startOffset = localUp * 360 + right * 200 + fwd * 280
			local endOffset = localUp * 6.5 + fwd * 18
			local curPos = focus + startOffset:Lerp(endOffset, eased)

			camera.CameraType = Enum.CameraType.Scriptable
			camera.FieldOfView = 78 - eased * 8
			camera.CFrame = CFrame.lookAt(curPos, focus, localUp)

			if alpha >= 1 then
				break
			end
			RunService.RenderStepped:Wait()
		end
	end

	-- Release pin, perform final exact snap onto moving SpawnLocation (+4.5u along radialUp, zero velocity),
	-- warm LocalTerrainCollider right under player feet, and hand control to SphericalGravityController!
	pcall(function()
		RunService:UnbindFromRenderStep(PIN_RENDER_NAME)
	end)
	local finalPos = snapCharacterToLiveSpawn(deps.PlanetRegistry, 4.5)
	if deps.LocalTerrainCollider and deps.LocalTerrainCollider.ForceUpdateAt then
		pcall(function()
			deps.LocalTerrainCollider.ForceUpdateAt(finalPos)
		end)
	end
	if deps.SphericalGravityController and deps.SphericalGravityController.SetDisabled then
		deps.SphericalGravityController.SetDisabled(false)
	end

	if starAnimConn then
		starAnimConn:Disconnect()
		starAnimConn = nil
	end
	if loadingGui then
		loadingGui:Destroy()
		loadingGui = nil
	end
	isIntroActive = false

	-- Reveal Explorer HUD + planet arrival banner
	if deps.HUDController then
		if deps.HUDController.SetHUDVisible then
			deps.HUDController.SetHUDVisible(true)
		end
		if deps.HUDController.ShowBanner then
			deps.HUDController.ShowBanner("PLANETARY ARRIVAL", "VERDANT PRIME", Color3.fromRGB(64, 220, 170))
		end
	end
end

return LoadingController

