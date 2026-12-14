--!strict
-- CameraOpticsController.luau
-- Physically Grounded Interstellar / NASA IMAX Onscreen Camera Optics & Eye-Adaptation System.
-- Features:
--   * Asymmetric logarithmic luminance eye/camera auto-exposure adaptation (fast pupil constriction
--     tauBright = 0.42s, slow dark adaptation tauDark = 2.2s) composed smoothly via AtmosphereController.
--   * 5-ray 3D occlusion cone sampling toward the Host Star (terrain, mountains, stations & ship hulls
--     smoothly block glare without binary popping).
--   * Color-coupled onscreen veiling glare + 6-point rotating aperture starburst, wide anamorphic
--     horizontal streak with spectral fringe, and 7 physically placed opposite-axis hexagonal bokeh
--     lens ghosts (ONLY 3 tiny reused EditableImages + clean Frame/UICorner/UIGradient fallback).
--   * Smooth off-screen edge pre-glow, solar-eclipse Diamond-Ring burst (eclipseFactor in [0.02, 0.18]),
--     subtle IMAX lens vignette, and close-range solar thermal peripheral radiance (< 3.5 * R_star).

local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local CameraOpticsController = {}
local LocalPlayer = Players.LocalPlayer

local RENDER_BIND_NAME = "CameraOpticsStep"

-- Adaptation time constants (seconds): fast iris/pupil close, slow dark adaptation
local TAU_BRIGHT = 0.42
local TAU_DARK = 2.20
local AU_REF_STUDS = 1500000 -- AstrophysicsConstants.AU_REF_STUDS (was 42000 from the old compact scale: irradiance was stuck at its floor)

-- Texture dimensions (3 tiny reused EditableImages, zero leaks)
local GLARE_SIZE = 256
-- the star's disc radius in glare-texture units (0..1 = centre..edge). The glare layer is sized from the
-- disc's real on-screen size every frame so the flare hugs the limb and scales with the star's arc.
local GLARE_DISC_R = 0.075
local STREAK_W = 256
local STREAK_H = 64
local BOKEH_SIZE = 96

-- 7 physically placed opposite-axis lens ghosts: screenCenter + (starPos - screenCenter) * t
type GhostSpec = {
	T: number,
	Scale: number,
	Alpha: number,
	Tint: Color3,
	RotOffset: number,
}

local GHOST_SPECS: { GhostSpec } = {
	{ T = 0.62,  Scale = 0.055, Alpha = 0.24, Tint = Color3.fromRGB(165, 232, 255), RotOffset = 8 },   -- subtle cyan
	{ T = 0.28,  Scale = 0.088, Alpha = 0.18, Tint = Color3.fromRGB(142, 245, 198), RotOffset = 22 },  -- emerald coating
	{ T = -0.18, Scale = 0.068, Alpha = 0.26, Tint = Color3.fromRGB(255, 224, 152), RotOffset = -14 }, -- warm gold
	{ T = -0.46, Scale = 0.125, Alpha = 0.20, Tint = Color3.fromRGB(242, 158, 228), RotOffset = 31 },  -- soft magenta
	{ T = -0.78, Scale = 0.082, Alpha = 0.24, Tint = Color3.fromRGB(178, 152, 255), RotOffset = -27 }, -- violet dispersion
	{ T = -1.12, Scale = 0.165, Alpha = 0.15, Tint = Color3.fromRGB(132, 218, 245), RotOffset = 15 },  -- wide cyan halo
	{ T = -1.42, Scale = 0.105, Alpha = 0.17, Tint = Color3.fromRGB(255, 196, 138), RotOffset = -19 }, -- outer warm amber
}

-- 5-ray occlusion cone offsets (radians in camera right/up basis)
local OCCLUSION_OFFSETS: { { number } } = {
	{ 0.0, 0.0 },
	{ 0.012, 0.0 },
	{ -0.012, 0.0 },
	{ 0.0, 0.012 },
	{ 0.0, -0.012 },
}

-- Dependencies
local planetRegistry: any = nil
local starRenderer: any = nil
local atmosphereController: any = nil
local atmosphericScattering: any = nil
local referenceFrameController: any = nil
local loadingController: any = nil
local meshFactory: any = nil

-- Retained procedural optical textures (created once, reused forever)
local glareEI: EditableImage? = nil
local streakEI: EditableImage? = nil
local bokehEI: EditableImage? = nil

-- Lighting & UI instances
local opticsCC: ColorCorrectionEffect? = nil
local opticsGui: ScreenGui? = nil
local glareLayer: GuiObject? = nil
local coreFill: Frame? = nil
local streakLayer: GuiObject? = nil
local edgeGlowLayer: GuiObject? = nil
local ghostLayers: { GuiObject } = {}
local vignetteEdges: { Frame } = {}
local thermalEdges: { Frame } = {}

-- Cached raycast params
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = true
local lastFilterRefresh = 0

-- Live optical & adaptation state
local adaptedLogLum = 0.0
local smoothedOcclusionVis = 1.0
local bootFade = 0.0
local animTime = 0.0
local initialized = false

-- Exported state cache for CameraOpticsController.GetState()
local currentExposureOffset = 0.0
local currentAdaptedLuminance = 1.0
local currentStarVisibility = 0.0
-- Live weather: thick cloud hides the sun, so its lens flare goes too (WeatherController.GetLight)
local wxCtl: any = nil
local function weatherSunK(): number
	if wxCtl == nil then
		local m = script.Parent:FindFirstChild("WeatherController")
		local ok, r = false, nil
		if m then
			ok, r = pcall(require, m)
		end
		wxCtl = if ok then r else false
	end
	if wxCtl and wxCtl.GetLight then
		local ok, k = pcall(wxCtl.GetLight)
		if ok and type(k) == "number" then
			return math.clamp(k, 0, 1)
		end
	end
	return 1
end
local currentGlareIntensity = 0.0
local currentEffectiveColor = Color3.fromRGB(255, 246, 228)

local function safeRequire(folderName: string, modName: string): any
	local folder = ReplicatedStorage:FindFirstChild(folderName)
	if not folder then
		return nil
	end
	local mod = folder:FindFirstChild(modName)
	if not mod or not mod:IsA("ModuleScript") then
		return nil
	end
	local ok, res = pcall(require, mod)
	return if ok then res else nil
end

local function clamp01(x: number): number
	return if x < 0 then 0 elseif x > 1 then 1 else x
end

local function lerpNum(a: number, b: number, t: number): number
	return a + (b - a) * t
end

local function smoothstep(edge0: number, edge1: number, x: number): number
	if edge1 == edge0 then
		return if x >= edge1 then 1 else 0
	end
	local t = clamp01((x - edge0) / (edge1 - edge0))
	return t * t * (3 - 2 * t)
end

local function normalizeChromaticity(c: Color3): Color3
	local m = math.max(c.R, c.G, c.B, 0.001)
	return Color3.new(clamp01(c.R / m), clamp01(c.G / m), clamp01(c.B / m))
end

local function setGuiTransparency(obj: GuiObject, transparency: number)
	local t = clamp01(transparency)
	if obj:IsA("ImageLabel") then
		obj.ImageTransparency = t
	elseif obj:IsA("Frame") then
		obj.BackgroundTransparency = t
	end
end

local function setGuiColor(obj: GuiObject, color: Color3)
	if obj:IsA("ImageLabel") then
		obj.ImageColor3 = color
	elseif obj:IsA("Frame") then
		obj.BackgroundColor3 = color
	end
end

-- 1. Bake 128x128 Veiling Glare + 6-Point Aperture Starburst
local function bakeGlareTexture(ei: EditableImage): boolean
	local buf = buffer.create(GLARE_SIZE * GLARE_SIZE * 4)
	local half = (GLARE_SIZE - 1) * 0.5
	local invHalf = 1 / half

	-- 3 diffraction axes separated by 60 deg -> 6 crisp aperture spikes
	local axes = {
		{ 1.0, 0.0 },
		{ 0.5, 0.86602540378 },
		{ -0.5, 0.86602540378 },
	}

	for iy = 0, GLARE_SIZE - 1 do
		local dy = (iy - half) * invHalf
		local dy2 = dy * dy
		local rowOff = iy * GLARE_SIZE
		for ix = 0, GLARE_SIZE - 1 do
			local dx = (ix - half) * invHalf
			local r2 = dx * dx + dy2
			local off = (rowOff + ix) * 4

			if r2 >= 1.0 then
				buffer.writeu8(buf, off, 0)
				buffer.writeu8(buf, off + 1, 0)
				buffer.writeu8(buf, off + 2, 0)
				buffer.writeu8(buf, off + 3, 0)
			else
				local r = math.sqrt(r2)
				-- everything is measured from the limb (e = distance outside the disc), so the flare fits
				-- the disc whatever its size on screen
				local D = GLARE_DISC_R
				local e = math.max(r - D, 0)
				local ang = math.atan2(dy, dx)
				local ca, sa = math.cos(ang), math.sin(ang)
				-- bright rim of scattered light hugging the limb, then a soft veiling halo
				local rim = math.exp(-e * 34) * 0.95
				local veil = 0.42 / (1.0 + math.pow(e * 6.0, 2.1))
				-- ciliary corona: the eye's fine radial streaks round a blinding light (jittered, uneven)
				local n1 = math.noise(ca * 26, sa * 26, 3.7) * 0.5 + 0.5
				local n2 = math.noise(ca * 61, sa * 61, 9.1) * 0.5 + 0.5
				local cil = (n1 * n1 * 0.7 + n2 * n2 * n2 * 0.6) * math.exp(-e * 5.2) * smoothstep(0, 0.04, e) * 0.42
				-- 6 thin diffraction spikes from the limb (narrow, fading out), plus 6 faint secondary ones
				local spikeSum, spike2 = 0.0, 0.0
				for i = 1, 3 do
					local ax = axes[i][1]
					local ay = axes[i][2]
					local perp = math.abs(dx * ay - dy * ax)
					local width = D * 0.16 + e * 0.012
					spikeSum += math.exp(-(perp / width) ^ 2) + 0.35 * math.exp(-(perp / (width * 3.5)) ^ 2)
					-- secondary set rotated 30 deg
					local bx = ax * 0.86602540378 - ay * 0.5
					local by = ax * 0.5 + ay * 0.86602540378
					local perp2 = math.abs(dx * by - dy * bx)
					spike2 += math.exp(-(perp2 / (width * 0.8)) ^ 2)
				end
				local spikes = math.min(spikeSum, 1.6) * math.exp(-e * 2.4) * 0.62
					+ math.min(spike2, 1) * math.exp(-e * 7.5) * 0.22

				local edgeCut = smoothstep(1.0, 0.7, r)
				local alpha = clamp01((rim + veil + cil + spikes) * edgeCut)
				-- over the disc itself the overlay is thin, so the real white disc shows through as the core
				-- the outer third of the disc (its limb-darkened, dimmer edge) stays fully covered, or it shows
				-- as a dark ring between the core and the flare (looked like a black hole in space)
				alpha = math.max(alpha, rim) * (0.35 + 0.65 * smoothstep(D * 0.25, D * 0.7, r))

				buffer.writeu8(buf, off, 255)
				buffer.writeu8(buf, off + 1, 255)
				buffer.writeu8(buf, off + 2, 255)
				buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
			end
		end
	end

	local ok = pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(GLARE_SIZE, GLARE_SIZE), buf)
	end)
	return ok
end

-- 2. Bake 256x64 Anamorphic Horizontal Lens Streak with subtle spectral chromatic fringe
local function bakeStreakTexture(ei: EditableImage): boolean
	local buf = buffer.create(STREAK_W * STREAK_H * 4)
	local halfW = (STREAK_W - 1) * 0.5
	local halfH = (STREAK_H - 1) * 0.5
	local invHalfW = 1 / halfW
	local invHalfH = 1 / halfH

	for iy = 0, STREAK_H - 1 do
		local dy = (iy - halfH) * invHalfH
		local ady = math.abs(dy)
		-- Crisp hot horizontal core + silky vertical anamorphic bloom
		local vCore = math.exp(-math.pow(ady / 0.11, 1.65))
		local vHalo = math.exp(-math.pow(ady / 0.42, 2.0)) * 0.36
		local vCut = smoothstep(1.0, 0.70, ady)
		local vProf = (vCore + vHalo) * vCut
		local rowOff = iy * STREAK_W

		for ix = 0, STREAK_W - 1 do
			local dx = (ix - halfW) * invHalfW
			local adx = math.abs(dx)
			local off = (rowOff + ix) * 4

			if adx >= 1.0 or vProf <= 1e-4 then
				buffer.writeu8(buf, off, 0)
				buffer.writeu8(buf, off + 1, 0)
				buffer.writeu8(buf, off + 2, 0)
				buffer.writeu8(buf, off + 3, 0)
			else
				local hFalloff = 1.0 / (1.0 + math.pow(adx * 3.4, 2.0))
				local hCore = math.exp(-adx * 5.2) * 0.55
				local hCut = smoothstep(1.0, 0.78, adx)
				local alpha = clamp01((hFalloff * 0.78 + hCore) * vProf * hCut)

				-- Subtle anamorphic lens-coating dispersion: neutral white core -> cool cyan-blue outer wings
				local wingT = smoothstep(0.14, 0.72, adx)
				local cr = lerpNum(1.0, 0.78, wingT)
				local cg = lerpNum(1.0, 0.92, wingT)
				local cb = 1.0

				buffer.writeu8(buf, off, math.floor(cr * 255))
				buffer.writeu8(buf, off + 1, math.floor(cg * 255))
				buffer.writeu8(buf, off + 2, math.floor(cb * 255))
				buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
			end
		end
	end

	local ok = pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(STREAK_W, STREAK_H), buf)
	end)
	return ok
end

-- 3. Bake 96x96 Hexagonal Aperture Bokeh Ring & Soft Chromatic Disc
local function bakeBokehTexture(ei: EditableImage): boolean
	local buf = buffer.create(BOKEH_SIZE * BOKEH_SIZE * 4)
	local half = (BOKEH_SIZE - 1) * 0.5
	local invHalf = 1 / half

	for iy = 0, BOKEH_SIZE - 1 do
		local dy = (iy - half) * invHalf
		local ady = math.abs(dy)
		local rowOff = iy * BOKEH_SIZE

		for ix = 0, BOKEH_SIZE - 1 do
			local dx = (ix - half) * invHalf
			local adx = math.abs(dx)
			local off = (rowOff + ix) * 4

			-- Regular hexagon distance metric (flat-top orientation)
			local hexD = math.max(adx * 0.8660254 + ady * 0.5, ady)

			if hexD >= 0.94 then
				buffer.writeu8(buf, off, 0)
				buffer.writeu8(buf, off + 1, 0)
				buffer.writeu8(buf, off + 2, 0)
				buffer.writeu8(buf, off + 3, 0)
			else
				-- Soft translucent inner disc + bright caustic aperture edge ring
				local fill = (1.0 - smoothstep(0.72, 0.86, hexD)) * (0.28 + 0.16 * hexD)
				local ring = math.exp(-math.pow((hexD - 0.74) / 0.085, 2.0)) * 0.72
				local softGlow = math.exp(-math.pow(hexD / 0.52, 2.0)) * 0.24
				local outerCut = smoothstep(0.94, 0.80, hexD)
				local alpha = clamp01((fill + ring + softGlow) * outerCut)

				-- Subtle radial chromatic aberration across bokeh ring
				local rimT = smoothstep(0.55, 0.82, hexD)
				local cr = lerpNum(1.0, 0.90, rimT)
				local cg = lerpNum(0.98, 1.0, rimT)
				local cb = lerpNum(0.94, 1.0, rimT)

				buffer.writeu8(buf, off, math.floor(cr * 255))
				buffer.writeu8(buf, off + 1, math.floor(cg * 255))
				buffer.writeu8(buf, off + 2, math.floor(cb * 255))
				buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
			end
		end
	end

	local ok = pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(BOKEH_SIZE, BOKEH_SIZE), buf)
	end)
	return ok
end

local function createFallbackDisc(name: string, parent: Instance, zIndex: number): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.AnchorPoint = Vector2.new(0.5, 0.5)
	f.BackgroundColor3 = Color3.new(1, 1, 1)
	f.BackgroundTransparency = 1
	f.BorderSizePixel = 0
	f.Active = false
	f.Selectable = false
	f.ZIndex = zIndex
	f.Parent = parent

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(1, 0)
	corner.Parent = f

	local grad = Instance.new("UIGradient")
	grad.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.1),
		NumberSequenceKeypoint.new(0.5, 0.55),
		NumberSequenceKeypoint.new(1, 1.0),
	})
	grad.Parent = f
	return f
end

local function createOpticalImageLayer(name: string, parent: Instance, ei: EditableImage?, zIndex: number): GuiObject
	if ei then
		local img = Instance.new("ImageLabel")
		img.Name = name
		img.AnchorPoint = Vector2.new(0.5, 0.5)
		img.BackgroundTransparency = 1
		img.BorderSizePixel = 0
		img.ImageColor3 = Color3.new(1, 1, 1)
		img.ImageTransparency = 1
		img.ScaleType = Enum.ScaleType.Stretch
		img.Active = false
		img.Selectable = false
		img.ZIndex = zIndex
		local ok = pcall(function()
			img.ImageContent = Content.fromObject(ei)
		end)
		if ok then
			img.Parent = parent
			return img
		end
		img:Destroy()
	end
	return createFallbackDisc(name, parent, zIndex)
end

local function createEdgeGradientFrame(
	name: string,
	parent: Instance,
	pos: UDim2,
	size: UDim2,
	rotDeg: number,
	color: Color3,
	zIndex: number
): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.Position = pos
	f.Size = size
	f.BackgroundColor3 = color
	f.BackgroundTransparency = 1
	f.BorderSizePixel = 0
	f.Active = false
	f.Selectable = false
	f.ZIndex = zIndex
	f.Parent = parent

	local grad = Instance.new("UIGradient")
	grad.Rotation = rotDeg
	grad.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.0),
		NumberSequenceKeypoint.new(0.45, 0.62),
		NumberSequenceKeypoint.new(1, 1.0),
	})
	grad.Parent = f
	return f
end

local function ensureOpticsInstances()
	-- Dedicated ColorCorrectionEffect for physical glare contrast & spectral highlight tinting
	local cc = Lighting:FindFirstChild("OpticsColorCorrection") :: ColorCorrectionEffect?
	if not cc then
		cc = Instance.new("ColorCorrectionEffect")
		cc.Name = "OpticsColorCorrection"
		cc.Brightness = 0
		cc.Contrast = 0
		cc.Saturation = 0
		cc.TintColor = Color3.new(1, 1, 1)
		cc.Enabled = true
		cc.Parent = Lighting
	end
	opticsCC = cc

	-- Create & bake the 3 tiny reused EditableImages once
	if meshFactory and meshFactory.CreateEditableImageSafe then
		if not glareEI then
			local ei = meshFactory.CreateEditableImageSafe(GLARE_SIZE, GLARE_SIZE)
			if ei and bakeGlareTexture(ei) then
				glareEI = ei
			elseif ei then
				pcall(function() ei:Destroy() end)
			end
		end
		if not streakEI then
			local ei = meshFactory.CreateEditableImageSafe(STREAK_W, STREAK_H)
			if ei and bakeStreakTexture(ei) then
				streakEI = ei
			elseif ei then
				pcall(function() ei:Destroy() end)
			end
		end
		if not bokehEI then
			local ei = meshFactory.CreateEditableImageSafe(BOKEH_SIZE, BOKEH_SIZE)
			if ei and bakeBokehTexture(ei) then
				bokehEI = ei
			elseif ei then
				pcall(function() ei:Destroy() end)
			end
		end
	end

	-- ScreenGui overlay inside PlayerGui
	local playerGui = LocalPlayer and LocalPlayer:FindFirstChildOfClass("PlayerGui")
	if not playerGui and LocalPlayer then
		playerGui = LocalPlayer:WaitForChild("PlayerGui", 5) :: PlayerGui?
	end
	if not playerGui then
		return
	end

	local existing = playerGui:FindFirstChild("CameraOpticsOverlay")
	if existing then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "CameraOpticsOverlay"
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 4
	gui.ResetOnSpawn = false
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui
	opticsGui = gui

	-- Subtle optical lens vignette (4 soft dark screen-edge gradients)
	table.clear(vignetteEdges)
	vignetteEdges[1] = createEdgeGradientFrame("VignetteTop", gui, UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.22), 90, Color3.fromRGB(4, 6, 12), 1)
	vignetteEdges[2] = createEdgeGradientFrame("VignetteBottom", gui, UDim2.fromScale(0, 0.78), UDim2.fromScale(1, 0.22), 270, Color3.fromRGB(4, 6, 12), 1)
	vignetteEdges[3] = createEdgeGradientFrame("VignetteLeft", gui, UDim2.fromScale(0, 0), UDim2.fromScale(0.16, 1), 0, Color3.fromRGB(4, 6, 12), 1)
	vignetteEdges[4] = createEdgeGradientFrame("VignetteRight", gui, UDim2.fromScale(0.84, 0), UDim2.fromScale(0.16, 1), 180, Color3.fromRGB(4, 6, 12), 1)

	-- Close-range solar peripheral thermal radiance (4 soft star-colored edge gradients)
	table.clear(thermalEdges)
	thermalEdges[1] = createEdgeGradientFrame("ThermalTop", gui, UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.26), 90, Color3.fromRGB(255, 210, 140), 2)
	thermalEdges[2] = createEdgeGradientFrame("ThermalBottom", gui, UDim2.fromScale(0, 0.74), UDim2.fromScale(1, 0.26), 270, Color3.fromRGB(255, 210, 140), 2)
	thermalEdges[3] = createEdgeGradientFrame("ThermalLeft", gui, UDim2.fromScale(0, 0), UDim2.fromScale(0.20, 1), 0, Color3.fromRGB(255, 210, 140), 2)
	thermalEdges[4] = createEdgeGradientFrame("ThermalRight", gui, UDim2.fromScale(0.80, 0), UDim2.fromScale(0.20, 1), 180, Color3.fromRGB(255, 210, 140), 2)

	-- Off-screen edge pre-glow veiling layer
	edgeGlowLayer = createOpticalImageLayer("EdgePreGlow", gui, glareEI, 3)

	-- 7 opposite-axis hexagonal bokeh ghosts
	table.clear(ghostLayers)
	for i = 1, #GHOST_SPECS do
		ghostLayers[i] = createOpticalImageLayer("LensGhost_" .. i, gui, bokehEI, 4)
	end

	-- Primary veiling glare + 6-point starburst & anamorphic horizontal streak
	do
		local f = Instance.new("Frame")
		f.Name = "StarCoreFill"
		f.AnchorPoint = Vector2.new(0.5, 0.5)
		f.BackgroundColor3 = Color3.new(1, 1, 1)
		f.BackgroundTransparency = 1
		f.BorderSizePixel = 0
		f.ZIndex = 5
		f.Visible = false
		local c = Instance.new("UICorner")
		c.CornerRadius = UDim.new(0.5, 0)
		c.Parent = f
		f.Parent = gui
		coreFill = f
	end
	glareLayer = createOpticalImageLayer("StarVeilingGlare", gui, glareEI, 5)
	streakLayer = createOpticalImageLayer("AnamorphicStreak", gui, streakEI, 6)
end

-- Refresh raycast exclude list periodically so mountains, terrain, stations & ship wings occlude glare
-- while ClientStar, ClientClouds, LocalPlayer character, and transparent atmosphere shells are ignored.
local function refreshOcclusionFilter(now: number)
	if (now - lastFilterRefresh) < 0.45 then
		return
	end
	lastFilterRefresh = now

	local exclude: { Instance } = {}
	local clientStar = workspace:FindFirstChild("ClientStar")
	if clientStar then
		exclude[#exclude + 1] = clientStar
	end
	local clientClouds = workspace:FindFirstChild("ClientClouds")
	if clientClouds then
		exclude[#exclude + 1] = clientClouds
	end
	if LocalPlayer and LocalPlayer.Character then
		exclude[#exclude + 1] = LocalPlayer.Character
	end

	-- Exclude atmospheric shells inside ClientPlanets (opaque planet globes remain occluders!)
	local clientPlanets = workspace:FindFirstChild("ClientPlanets")
	if clientPlanets then
		for _, desc in ipairs(clientPlanets:GetDescendants()) do
			if desc:IsA("BasePart") then
				local n = desc.Name
				if desc.Transparency > 0.35
					or string.find(n, "Atmo", 1, true)
					or string.find(n, "Shell", 1, true)
					or string.find(n, "Limb", 1, true)
				then
					exclude[#exclude + 1] = desc
				end
			end
		end
	end

	rayParams.FilterDescendantsInstances = exclude
end

-- Smooth 5-ray cone occlusion check toward the Host Star
local function sample5RayOcclusion(camPos: Vector3, toStarDir: Vector3, rightVec: Vector3, upVec: Vector3, maxDist: number): number
	local rayDist = math.clamp(maxDist, 10, 14500)
	local clearCount = 0
	for i = 1, #OCCLUSION_OFFSETS do
		local off = OCCLUSION_OFFSETS[i]
		local dir = (toStarDir + rightVec * off[1] + upVec * off[2]).Unit
		local hit = workspace:Raycast(camPos, dir * rayDist, rayParams)
		if not hit then
			clearCount += 1
		end
	end
	return clearCount / #OCCLUSION_OFFSETS
end

local function hideAllOverlays()
	if glareLayer then
		glareLayer.Visible = false
	end
	if coreFill then
		coreFill.Visible = false
	end
	if streakLayer then
		streakLayer.Visible = false
	end
	if edgeGlowLayer then
		edgeGlowLayer.Visible = false
	end
	for _, g in ipairs(ghostLayers) do
		g.Visible = false
	end
	for _, v in ipairs(vignetteEdges) do
		v.BackgroundTransparency = 1
	end
	for _, t in ipairs(thermalEdges) do
		t.BackgroundTransparency = 1
	end
end

local function stepOptics(dt: number)
	local clampedDt = math.clamp(dt, 1 / 240, 0.15)
	animTime += clampedDt

	-- Respect LoadingController: smoothly hide while loading screen is active, then fade in after boot
	local isLoading = false
	if loadingController and loadingController.IsActive then
		local ok, active = pcall(loadingController.IsActive)
		if ok and active == true then
			isLoading = true
		end
	end

	if isLoading then
		bootFade = math.max(0, bootFade - clampedDt * 4.0)
	else
		bootFade = math.min(1, bootFade + clampedDt * 1.35)
	end

	if bootFade <= 0.001 then
		hideAllOverlays()
		currentExposureOffset = 0
		currentGlareIntensity = 0
		if atmosphereController then
			if atmosphereController.SetOpticsExposureOffset then
				atmosphereController.SetOpticsExposureOffset(0)
			end
			if atmosphereController.SetOpticsBloomBoost then
				atmosphereController.SetOpticsBloomBoost(0, 0)
			end
		end
		if opticsCC then
			opticsCC.Brightness = 0
			opticsCC.Contrast = 0
			opticsCC.Saturation = 0
			opticsCC.TintColor = Color3.new(1, 1, 1)
		end
		return
	end

	local cam = workspace.CurrentCamera
	if not cam or not planetRegistry then
		return
	end

	local star = planetRegistry.Star
	if not star then
		return
	end

	local camCF = cam.CFrame
	local camPos = camCF.Position
	local camLook = camCF.LookVector
	local camRight = camCF.RightVector
	local camUp = camCF.UpVector
	local viewSize = cam.ViewportSize
	local viewW = math.max(viewSize.X, 1)
	local viewH = math.max(viewSize.Y, 1)
	local minDim = math.min(viewW, viewH)

	-- 1. Host Star geometry, irradiance & direction
	local starCenter: Vector3 = if typeof(star.Center) == "Vector3" then star.Center else Vector3.zero
	local starRadius: number = math.max(star.RadiusStuds or 5500, 500)
	local toStarVec = starCenter - camPos
	local starDist = math.max(toStarVec.Magnitude, starRadius * 1.02)
	local toStarDir: Vector3
	if starRenderer and starRenderer.GetStarDirectionFrom then
		toStarDir = starRenderer.GetStarDirectionFrom(camPos)
	else
		toStarDir = toStarVec / starDist
	end

	local viewDot = math.clamp(camLook:Dot(toStarDir), -1, 1)
	local lumSolar = math.max(star.LuminositySolar or 1.0, 0.02)
	local invSq = math.pow((star.AUToStuds or AU_REF_STUDS) / starDist, 2.0) -- (1 AU / d)^2 in the star's own AU
	-- Graceful perceptual compression of inverse-square irradiance so inner & outer orbits both feel real
	local irradiance = math.clamp(math.pow(invSq, 0.55) * math.pow(lumSolar, 0.28), 0.24, 6.5)

	-- 2. Eclipse + 5-ray 3D occlusion + atmospheric horizon visibility
	local eclipseFactor = 1.0
	if starRenderer and starRenderer.GetEclipseFactor then
		eclipseFactor = clamp01(starRenderer.GetEclipseFactor())
	end

	refreshOcclusionFilter(animTime)
	local rawOccVis = 0.0
	if viewDot > -0.15 and eclipseFactor > 0.005 then
		local occDist = math.max(starDist - starRadius * 1.05, 50)
		rawOccVis = sample5RayOcclusion(camPos, toStarDir, camRight, camUp, occDist)
	end
	local occAlpha = 1.0 - math.exp(-clampedDt / 0.065)
	smoothedOcclusionVis += (rawOccVis - smoothedOcclusionVis) * occAlpha

	-- 3. Live atmosphere & sunset spectral coupling
	local atmoAlpha = 0.0
	local nearestBody: any = nil
	local nearestSurfDist = math.huge
	local cosZ = 0.5
	local dayFactor = 0.0
	local twilightFactor = 0.0

	if atmosphereController and atmosphereController.GetCurrentBlend then
		local b, d, a = atmosphereController.GetCurrentBlend()
		nearestBody = b
		nearestSurfDist = d or math.huge
		atmoAlpha = clamp01(a or 0)
	end
	if atmosphereController and atmosphereController.GetSolarZenithCos then
		cosZ = math.clamp(atmosphereController.GetSolarZenithCos(), -1, 1)
	end

	-- Deep-space intrinsic star spectral color
	local starMainCol: Color3 = if typeof(star.ColorRGB) == "Color3" then star.ColorRGB else Color3.fromRGB(255, 246, 228)
	local starCoreCol: Color3 = if typeof(star.CoreColorRGB) == "Color3" then star.CoreColorRGB else starMainCol
	local starCoronaCol: Color3 = if typeof(star.CoronaColorRGB) == "Color3" then star.CoronaColorRGB else starMainCol
	local spaceEffectiveCol = normalizeChromaticity(starCoreCol:Lerp(starMainCol, 0.58):Lerp(starCoronaCol, 0.18))

	local effectiveColor = spaceEffectiveCol
	local horizonFade = 1.0

	if atmoAlpha > 0.001 then
		local sample: any = nil
		if atmosphericScattering and atmosphericScattering.EvaluateAtSurface
			and nearestBody and nearestBody.AtmosphereParams and nearestBody.AtmosphereParams.HasAtmosphere
		then
			local atmoHeight = math.max((nearestBody.OuterAtmosphere or 0) - (nearestBody.Radius or 0), 1)
			local alt01 = clamp01(math.max(nearestSurfDist, 0) / atmoHeight)
			sample = atmosphericScattering.EvaluateAtSurface(star, nearestBody.AtmosphereParams, cosZ, viewDot, alt01)
		elseif atmosphereController and atmosphereController.GetCurrentSample then
			sample = atmosphereController.GetCurrentSample()
		end

		if sample then
			dayFactor = clamp01(sample.DayFactor or 0.5)
			twilightFactor = clamp01(sample.TwilightFactor or 0)
			local rawDirect: Color3 = sample.DirectSunRGB or starMainCol
			local rawSunset: Color3 = sample.SunsetHorizonRGB or rawDirect
			local normDirect = normalizeChromaticity(rawDirect)
			local normSunset = normalizeChromaticity(rawSunset)
			local atmoCol = normDirect:Lerp(normSunset, clamp01(twilightFactor * 0.78 + 0.12))
			effectiveColor = spaceEffectiveCol:Lerp(atmoCol, atmoAlpha)
		else
			dayFactor = smoothstep(-0.14, 0.24, cosZ)
			twilightFactor = math.exp(-math.pow((cosZ - 0.02) / 0.22, 2))
		end

		-- horizon dip with altitude (same as StarRenderer); terrain itself is caught by the occlusion rays
		local dipS = 0
		if nearestBody and nearestBody.Radius and nearestSurfDist < math.huge then
			dipS = math.min(math.sqrt(2 * math.max(nearestSurfDist, 0) / math.max(nearestBody.Radius, 1)), 0.5)
		end
		local horizonVis = smoothstep(-0.065, 0.045, cosZ + dipS)
		horizonFade = lerpNum(1.0, horizonVis, atmoAlpha)
	end

	local starVisibility = clamp01(eclipseFactor * smoothedOcclusionVis * horizonFade * weatherSunK() ^ 1.5)
	currentStarVisibility = starVisibility
	currentEffectiveColor = effectiveColor

	-- Diamond-ring solar eclipse burst when eclipseFactor is in [0.02, 0.18]
	local diamondRing = 0.0
	if eclipseFactor >= 0.02 and eclipseFactor <= 0.18 then
		local phase = (eclipseFactor - 0.02) / 0.16
		diamondRing = math.pow(math.sin(phase * math.pi), 1.35) * smoothedOcclusionVis * horizonFade
	end

	-- 4. Realistic Asymmetric Eye / Camera Auto-Exposure Adaptation
	local directLook = smoothstep(0.45, 0.996, viewDot)
	local wideLook = smoothstep(0.08, 0.96, viewDot)

	-- Base ambient luminance: dark deep space/nightside (~0.19) vs sunlit planetary dayside (~1.18)
	local spaceBaseLum = 0.20
	local atmoBaseLum = lerpNum(0.16, 1.18, dayFactor) + twilightFactor * 0.22
	local ambientLum = lerpNum(spaceBaseLum, atmoBaseLum, atmoAlpha) * lerpNum(0.32, 1.0, eclipseFactor)

	-- Blazing star contribution into camera lens / pupil
	-- analysis visor = solar filter: far less light into the eye, little glare
	local visorK = if game:GetService("Lighting"):GetAttribute("StarVisor") == true then 0.3 else 1.0
	local starLumContrib = (starVisibility + diamondRing * 0.55)
		* irradiance * 0.35 * visorK -- 0.35: a G star at 1 AU adapts the eye as before; nearer/brighter stars more
		* (math.pow(directLook, 2.2) * 4.4 + math.pow(wideLook, 1.6) * 1.05)
		* lerpNum(1.0, 0.76, atmoAlpha * (1.0 - twilightFactor * 0.45))

	local targetLuminance = math.max(0.08, ambientLum + starLumContrib)
	local targetLogLum = math.log(targetLuminance, 2)

	-- Asymmetric adaptation: fast pupil constriction (0.42s), slow dark adaptation (2.2s)
	local tau = if targetLogLum > adaptedLogLum then TAU_BRIGHT else TAU_DARK
	local adaptAlpha = 1.0 - math.exp(-clampedDt / tau)
	adaptedLogLum += (targetLogLum - adaptedLogLum) * adaptAlpha
	local adaptedLuminance = math.pow(2, adaptedLogLum)

	-- Map adapted log luminance -> smooth exposureOffset in [-1.45, +0.55]
	-- Deep space dark-adapted (logLum ~ -2.3) -> +0.42..+0.55 EV (faint stars & Milky Way brighten!)
	-- Staring into blazing star (logLum ~ +2.6) -> -1.35..-1.45 EV (authentic blinding silhouette contrast!)
	local rawExposureOffset = math.clamp(-0.54 * adaptedLogLum - 0.12, -1.45, 0.55)
	local finalExposureOffset = rawExposureOffset * bootFade
	currentExposureOffset = finalExposureOffset
	currentAdaptedLuminance = adaptedLuminance

	-- Overall optical glare strength
	local glareStrength = clamp01(
		(starVisibility * (0.28 + 0.72 * math.pow(wideLook, 1.25)) * math.clamp(irradiance * 0.72, 0.35, 1.65)
			+ diamondRing * 0.95)
		* bootFade * visorK
	)
	currentGlareIntensity = glareStrength

	-- Compose smoothly with AtmosphereController (zero tug-of-war!)
	if atmosphereController then
		if atmosphereController.SetOpticsExposureOffset then
			atmosphereController.SetOpticsExposureOffset(finalExposureOffset)
		end
		if atmosphereController.SetOpticsBloomBoost then
			local bloomBoost = (glareStrength * 0.7 + diamondRing * 0.32) * bootFade
			local threshDelta = -(glareStrength * 0.32 + diamondRing * 0.14) * bootFade
			atmosphereController.SetOpticsBloomBoost(bloomBoost, threshDelta)
		end
	end

	-- Subtle physical glare contrast & Host Star spectral highlight tint on OpticsColorCorrection
	if opticsCC then
		local glareFocus = clamp01((directLook * 0.75 + wideLook * 0.25) * glareStrength)
		opticsCC.Contrast = glareFocus * 0.095
		opticsCC.Brightness = -glareFocus * 0.045 + math.max(finalExposureOffset, 0) * 0.03
		opticsCC.Saturation = -glareFocus * 0.065
		opticsCC.TintColor = Color3.new(1, 1, 1):Lerp(effectiveColor, glareFocus * 0.14)
	end

	-- 5. Screen-Space Projection for Glare, Anamorphic Streak, 7 Lens Ghosts & Off-Screen Edge Pre-Glow
	local virtualStarPos = camPos + toStarDir * 1000
	local vp, inFront = cam:WorldToViewportPoint(virtualStarPos)
	local sx = vp.X
	local sy = vp.Y

	local marginX = viewW * 0.25
	local marginY = viewH * 0.25
	local onScreen = inFront and (sx >= 0 and sx <= viewW and sy >= 0 and sy <= viewH)
	local nearScreen = inFront
		and (viewDot > 0.35)
		and (sx >= -marginX and sx <= viewW + marginX and sy >= -marginY and sy <= viewH + marginY)

	-- Camera roll angle for gentle 6-point aperture starburst rotation
	local camRollDeg = math.deg(math.atan2(camRight.Y, camUp.Y))

	-- Close-range boost when approaching star (< 3.5 * R_star)
	local closeRatio = starDist / starRadius
	local thermalFactor = smoothstep(3.5, 1.35, closeRatio) * bootFade

	-- 5A. Primary Veiling Glare + 6-Point Aperture Starburst
	if glareLayer then
		if onScreen and glareStrength > 0.01 then
			local centerDistNorm = Vector2.new((sx - viewW * 0.5) / viewW, (sy - viewH * 0.5) / viewH).Magnitude
			local centerWeight = 1.0 - smoothstep(0.42, 0.72, centerDistNorm) * 0.35
			-- in vacuum nothing scatters the light away: the unfiltered star is a blinding white flare
			-- (it read as a dim grey smudge over black space)
			local vac = (1 - atmoAlpha) * visorK
			-- sized from the disc's on-screen radius so the flare fits the limb and follows the star's arc
			local discPx = minDim * 0.02
			if starRenderer and starRenderer.GetApparentAngularRadius then
				local angR = starRenderer.GetApparentAngularRadius()
				local tanHalf = math.tan(math.rad(cam.FieldOfView) * 0.5)
				discPx = math.tan(math.min(angR, 1.2)) / math.max(tanHalf, 1e-3) * viewH * 0.5
			end
			-- exact fit: any extra scale here put the texture's thin centre outside the real disc, leaving a
			-- dark ring ("black hole") round the core in space
			local glarePx = math.clamp(2 * discPx / GLARE_DISC_R, minDim * 0.06, minDim * 5)
			glareLayer.Visible = true
			glareLayer.Position = UDim2.fromOffset(sx, sy)
			glareLayer.Size = UDim2.fromOffset(glarePx, glarePx)
			glareLayer.Rotation = camRollDeg * 0.45 + 15
			setGuiColor(glareLayer, effectiveColor:Lerp(Color3.new(1, 1, 1), 0.28 + diamondRing * 0.35 + 0.3 * vac))
			local visAlpha = clamp01((0.18 + 0.68 * glareStrength + diamondRing * 0.45) * centerWeight * (1 + 0.5 * vac))
			setGuiTransparency(glareLayer, 1.0 - visAlpha)
			-- in vacuum the core is pure white anyway: a white fill under the flare closes any sliver
			-- between the 3D disc and the overlay (a frame of lag, limb darkening)
			if coreFill then
				local fillA = vac * visAlpha
				coreFill.Visible = fillA > 0.02
				coreFill.Position = UDim2.fromOffset(sx, sy)
				coreFill.Size = UDim2.fromOffset(discPx * 2.1, discPx * 2.1)
				coreFill.BackgroundTransparency = 1 - fillA
			end
		else
			glareLayer.Visible = false
			if coreFill then
				coreFill.Visible = false
			end
		end
	end

	-- 5B. Wide Anamorphic Horizontal Lens Streak (Interstellar / NASA IMAX)
	if streakLayer then
		if onScreen and glareStrength > 0.015 then
			local streakW = viewW * (0.46 + 0.44 * glareStrength + diamondRing * 0.48)
			local discPx2 = minDim * 0.02
			if starRenderer and starRenderer.GetApparentAngularRadius then
				discPx2 = math.tan(math.min(starRenderer.GetApparentAngularRadius(), 1.2)) / math.max(math.tan(math.rad(cam.FieldOfView) * 0.5), 1e-3) * viewH * 0.5
			end
			local streakH = math.clamp(discPx2 * (1.6 + 0.8 * glareStrength + diamondRing), 3, minDim * 0.2)
			streakLayer.Visible = true
			streakLayer.Position = UDim2.fromOffset(sx, sy)
			streakLayer.Size = UDim2.fromOffset(streakW, streakH)
			streakLayer.Rotation = camRollDeg * 0.18
			setGuiColor(streakLayer, effectiveColor:Lerp(Color3.new(1, 1, 1), 0.22 + diamondRing * 0.38))
			local streakAlpha = clamp01((0.16 + 0.64 * glareStrength + diamondRing * 0.42) * (1 + 0.3 * (1 - atmoAlpha) * visorK))
			setGuiTransparency(streakLayer, 1.0 - streakAlpha)
		else
			streakLayer.Visible = false
		end
	end

	-- 5C. Smooth Off-Screen Edge Pre-Glow (within ~25% margin outside viewport, viewDot > 0.35)
	if edgeGlowLayer then
		if nearScreen and not onScreen and glareStrength > 0.01 then
			local clampedX = math.clamp(sx, 0, viewW)
			local clampedY = math.clamp(sy, 0, viewH)
			local outDistX = math.max(0, -sx, sx - viewW) / math.max(marginX, 1)
			local outDistY = math.max(0, -sy, sy - viewH) / math.max(marginY, 1)
			local outDist = math.sqrt(outDistX * outDistX + outDistY * outDistY)
			local edgeFalloff = (1.0 - smoothstep(0.0, 1.05, outDist)) * smoothstep(0.35, 0.85, viewDot)

			if edgeFalloff > 0.01 then
				local glowPx = minDim * (0.62 + 0.28 * glareStrength)
				edgeGlowLayer.Visible = true
				edgeGlowLayer.Position = UDim2.fromOffset(clampedX, clampedY)
				edgeGlowLayer.Size = UDim2.fromOffset(glowPx, glowPx)
				edgeGlowLayer.Rotation = camRollDeg * 0.25
				setGuiColor(edgeGlowLayer, effectiveColor:Lerp(Color3.new(1, 1, 1), 0.18))
				setGuiTransparency(edgeGlowLayer, 1.0 - clamp01(edgeFalloff * glareStrength * 0.56))
			else
				edgeGlowLayer.Visible = false
			end
		else
			edgeGlowLayer.Visible = false
		end
	end

	-- 5D. 7 Physically Placed Opposite-Axis Hexagonal Bokeh Lens Ghosts
	local showGhosts = onScreen and (glareStrength > 0.025)
	local centerX = viewW * 0.5
	local centerY = viewH * 0.5
	local dxStar = sx - centerX
	local dyStar = sy - centerY
	-- Ghosts intensify slightly when star is off-axis from center (real optical internal reflections)
	local offAxisNorm = Vector2.new(dxStar / viewW, dyStar / viewH).Magnitude
	local ghostAxisBoost = 0.65 + 0.55 * smoothstep(0.04, 0.38, offAxisNorm)

	for i = 1, #GHOST_SPECS do
		local layer = ghostLayers[i]
		if layer then
			if showGhosts then
				local spec = GHOST_SPECS[i]
				local gx = centerX + dxStar * spec.T
				local gy = centerY + dyStar * spec.T
				local sizePx = minDim * spec.Scale * (0.85 + 0.30 * glareStrength)
				layer.Visible = true
				layer.Position = UDim2.fromOffset(gx, gy)
				layer.Size = UDim2.fromOffset(sizePx, sizePx)
				layer.Rotation = camRollDeg * 0.35 + spec.RotOffset

				-- Blend optical coating dispersion tint with Host Star's live spectral color!
				local ghostCol = spec.Tint:Lerp(effectiveColor, 0.52)
				setGuiColor(layer, ghostCol)
				local gAlpha = clamp01(spec.Alpha * glareStrength * ghostAxisBoost * (1.0 + diamondRing * 0.45))
				setGuiTransparency(layer, 1.0 - gAlpha)
			else
				layer.Visible = false
			end
		end
	end

	-- 5E. Subtle IMAX Optical Lens Vignette + Close-Range Solar Thermal Peripheral Radiance
	local vignetteOpacity = (0.14 + glareStrength * 0.08) * bootFade
	local vigTrans = 1.0 - clamp01(vignetteOpacity)
	for _, vFrame in ipairs(vignetteEdges) do
		vFrame.BackgroundTransparency = vigTrans
	end

	if thermalFactor > 0.005 then
		local shimmer = 0.88 + 0.12 * math.sin(animTime * 3.8)
		local thermCol = effectiveColor:Lerp(starCoronaCol, 0.35)
		local thermAlpha = clamp01(thermalFactor * 0.36 * shimmer * (0.55 + 0.45 * math.max(viewDot, 0)))
		local thermTrans = 1.0 - thermAlpha
		for _, tFrame in ipairs(thermalEdges) do
			tFrame.BackgroundColor3 = thermCol
			tFrame.BackgroundTransparency = thermTrans
		end
	else
		for _, tFrame in ipairs(thermalEdges) do
			tFrame.BackgroundTransparency = 1
		end
	end
end

function CameraOpticsController.GetState(): {
	ExposureOffset: number,
	AdaptedLuminance: number,
	StarVisibility: number,
	GlareIntensity: number,
	EffectiveColor: Color3,
}
	return {
		ExposureOffset = currentExposureOffset,
		AdaptedLuminance = currentAdaptedLuminance,
		StarVisibility = currentStarVisibility,
		GlareIntensity = currentGlareIntensity,
		EffectiveColor = currentEffectiveColor,
	}
end

function CameraOpticsController.RebuildForNewSystem()
	-- Force immediate raycast exclude refresh for newly spawned planets/star
	lastFilterRefresh = 0
end

function CameraOpticsController.Init(deps: { [string]: any }?)
	local d = deps or {}
	planetRegistry = d.PlanetRegistry or safeRequire("Shared", "PlanetRegistry")
	starRenderer = d.StarRenderer or safeRequire("Client", "StarRenderer")
	atmosphereController = d.AtmosphereController or safeRequire("Client", "AtmosphereController")
	atmosphericScattering = d.AtmosphericScattering or safeRequire("Shared", "AtmosphericScattering")
	referenceFrameController = d.ReferenceFrameController or safeRequire("Client", "ReferenceFrameController")
	loadingController = d.LoadingController or safeRequire("Client", "LoadingController")
	meshFactory = d.CelestialMeshFactory or safeRequire("Client", "CelestialMeshFactory")

	ensureOpticsInstances()

	if initialized then
		return
	end
	initialized = true

	-- Bind after Camera priority so onscreen lens flare & ghosts lock 100% cleanly to the final camera CFrame
	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BIND_NAME)
	end)
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep(RENDER_BIND_NAME, Enum.RenderPriority.Camera.Value + 20, function(dt: number)
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		stepOptics(dt)
	end)
end

return CameraOpticsController

