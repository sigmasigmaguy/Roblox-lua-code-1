--!strict
-- GalaxyMapController.luau
-- 30,000-Star Real-Time 3D Procedural Galaxy Map + Realistic Fiery Star Photospheres + Fog-of-War.
--   * Projects all 30,000 seeded stars into a live EditableImage 3D starfield canvas
--   * Renders nearby hero stars as realistic fiery plasma balls (baked solar granulation + limb darkening + corona)
--   * Starts zoomed in on the player's current star
--   * Strictly hides all planetary bodies & stats for unexplored stars until explored

local AssetService = game:GetService("AssetService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local sharedFolder = ReplicatedStorage:WaitForChild("Shared")
local GalaxyGenerator = require(sharedFolder:WaitForChild("GalaxyGenerator"))

local GalaxyMapController = {}
local LocalPlayer = Players.LocalPlayer

-- Palette matching HUDController
local COLOR_BG = Color3.fromRGB(10, 14, 24)
local COLOR_BG_DEEP = Color3.fromRGB(3, 5, 11)
local COLOR_BG_ALT = Color3.fromRGB(16, 22, 36)
local COLOR_CARD = Color3.fromRGB(14, 20, 34)
local COLOR_ACCENT = Color3.fromRGB(72, 214, 255)
local COLOR_GOLD = Color3.fromRGB(255, 206, 92)
local COLOR_TEXT = Color3.fromRGB(238, 244, 255)
local COLOR_MUTED = Color3.fromRGB(152, 168, 196)
local COLOR_SUCCESS = Color3.fromRGB(88, 232, 164)
local COLOR_PULSE = Color3.fromRGB(255, 148, 66)
local COLOR_LOCKED = Color3.fromRGB(255, 128, 92)

local SPECTRAL_COLORS: { [string]: Color3 } = {
	ALL = COLOR_ACCENT,
	O = Color3.fromRGB(145, 185, 255),
	B = Color3.fromRGB(175, 210, 255),
	A = Color3.fromRGB(232, 242, 255),
	F = Color3.fromRGB(255, 246, 218),
	G = Color3.fromRGB(255, 224, 152),
	K = Color3.fromRGB(255, 182, 108),
	M = Color3.fromRGB(255, 122, 82),
}
local CLASS_STR_TO_IDX: { [string]: number } = { O = 1, B = 2, A = 3, F = 4, G = 5, K = 6, M = 7 }

-- Dependencies
local planetRegistry: any = nil
local audioController: any = nil
local loadingController: any = nil
local testingModeController: any = nil

-- State
local isInitialized = false
local isOpen = false
local galaxyData: GalaxyGenerator.GalaxyData? = nil
local selectedStarIndex = 1
local hoveredStarIndex: number? = nil
local selectedPlanetId: string? = nil
local activeFilter: string = "ALL"

-- 3D Orbit Camera State (starts ZOOMED IN on current star!)
local camYaw = 0.52
local camPitch = 0.24
local camZoom = 185
local camFocus = Vector3.new(3400, 48, -5200)

local targetYaw = 0.52
local targetPitch = 0.24
local targetZoom = 185
local targetFocus = Vector3.new(3400, 48, -5200)

local isDragging = false
local dragMovedPx = 0
local lastMousePos = Vector2.zero
local savedMouseBehavior: Enum.MouseBehavior? = nil
local savedMouseIconEnabled: boolean? = nil

-- Procedural Baked EditableImage Assets (pinned at module scope!)
local CANVAS_W = 960
local CANVAS_H = 540
local galaxyCanvasEI: EditableImage? = nil
local galaxyCanvasBuf: buffer? = nil
local galaxyClearBuf: buffer? = nil
local fieryPhotosphereEI: EditableImage? = nil
local fieryCoronaEI: EditableImage? = nil
local photosphereContent: Content? = nil
local coronaContent: Content? = nil

-- UI References
local screenGui: ScreenGui? = nil
local hudButton: TextButton? = nil
local hudButtonStroke: UIStroke? = nil
local hudIconOrbit: Frame? = nil
local mapRoot: Frame? = nil
local viewportCanvas: Frame? = nil
local starfieldImage: ImageLabel? = nil
local routesLayer: Frame? = nil
local heroStarsLayer: Frame? = nil
local overlayLayer: Frame? = nil
local hoverTooltip: Frame? = nil
local hoverTitle: TextLabel? = nil
local hoverSub: TextLabel? = nil
local currentBeaconLabel: Frame? = nil
local selectedReticle: Frame? = nil
local selectedReticleRing: UIStroke? = nil
local selectedReticleTag: TextLabel? = nil

-- Inspector UI refs
local inspectorPanel: Frame? = nil
local inspectorStroke: UIStroke? = nil
local starOrbCorona: ImageLabel? = nil
local starOrbBody: ImageLabel? = nil
local starNameLabel: TextLabel? = nil
local starClassBadge: TextLabel? = nil
local starClassBadgeStroke: UIStroke? = nil
local starStatusPill: TextLabel? = nil
local starSectorLabel: TextLabel? = nil
local statTempVal: TextLabel? = nil
local statMassVal: TextLabel? = nil
local statLumVal: TextLabel? = nil
local statHzVal: TextLabel? = nil
local orreryBar: Frame? = nil
local planetsHeaderLabel: TextLabel? = nil
local planetsScroll: ScrollingFrame? = nil
local filterButtons: { [string]: TextButton } = {}

-- Pooled Hero Fiery Star Slots (recycled dynamically for the ~80 nearest stars to camera focus!)
local MAX_HERO_SLOTS = 80
local MAX_ROUTE_SLOTS = 64

type HeroSlot = {
	StarIndex: number,
	Container: Frame,
	Corona: ImageLabel,
	Photosphere: ImageLabel,
	FlareH: Frame,
	HitBtn: TextButton,
}

local heroSlots: { HeroSlot } = {}
local routeSlots: { Frame } = {}
local activeHeroIndices: { number } = {}
local lastHeroQueryPos = Vector3.new(1e9, 1e9, 1e9)
local lastHeroQueryZoom = -1

local renderConn: RBXScriptConnection? = nil
local hudVisibilityConn: RBXScriptConnection? = nil

-- Cached camera basis for click-picking across all 30,000 stars
local lastCamPos = Vector3.zero
local lastRight = Vector3.xAxis
local lastUp = Vector3.yAxis
local lastForward = -Vector3.zAxis
local lastCenterX = 500
local lastCenterY = 300
local lastFocal = 500

local function addCorner(parent: GuiObject, radius: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius)
	c.Parent = parent
end

local function addStroke(parent: GuiObject, color: Color3, transparency: number, thickness: number?): UIStroke
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Transparency = transparency
	s.Thickness = thickness or 1
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = parent
	return s
end

local function formatTemp(tempK: number): string
	local rounded = math.floor(tempK + 0.5)
	local s = tostring(rounded)
	if #s > 3 then
		return string.sub(s, 1, #s - 3) .. "," .. string.sub(s, #s - 2) .. " K"
	end
	return s .. " K"
end

local function playSfx(methodName: string)
	if audioController and type(audioController[methodName]) == "function" then
		pcall(audioController[methodName])
	end
end

-- =============================================================================
-- BAKE REALISTIC FIERY STAR PHOTOSPHERE & PLASMA CORONA SPRITES (128x128)
-- =============================================================================
local function ensureBakedSprites()
	if not galaxyCanvasEI then
		local ok, ei = pcall(function()
			return AssetService:CreateEditableImage({ Size = Vector2.new(CANVAS_W, CANVAS_H) })
		end)
		if ok and ei then
			galaxyCanvasEI = ei
			local byteLen = CANVAS_W * CANVAS_H * 4
			galaxyCanvasBuf = buffer.create(byteLen)
			local cBuf = buffer.create(byteLen)
			for off = 0, byteLen - 4, 4 do
				buffer.writeu8(cBuf, off, 3)
				buffer.writeu8(cBuf, off + 1, 5)
				buffer.writeu8(cBuf, off + 2, 11)
				buffer.writeu8(cBuf, off + 3, 255)
			end
			galaxyClearBuf = cBuf
		end
	end

	-- 1. High-Res Fiery Solar Photosphere (256x256: boiling granulation + dark cool sunspots + bright plasma ridges + Eddington limb darkening)
	if not fieryPhotosphereEI then
		local sz = 256
		local ok, ei = pcall(function()
			return AssetService:CreateEditableImage({ Size = Vector2.new(sz, sz) })
		end)
		if ok and ei then
			local buf = buffer.create(sz * sz * 4)
			local half = (sz - 1) * 0.5
			for y = 0, sz - 1 do
				local ny = (y - half) / half
				for x = 0, sz - 1 do
					local nx = (x - half) / half
					local r2 = nx * nx + ny * ny
					local off = (y * sz + x) * 4
					if r2 <= 1.0 then
						local r = math.sqrt(r2)
						local nz = math.sqrt(math.max(0, 1.0 - r2)) -- cos(theta) = mu for Eddington limb darkening

						-- Domain-warped 3D spherical convective plasma cells
						local warp = math.noise(nx * 3.1 + 4.7, ny * 3.1 - 2.2, nz * 3.1 + 1.5) * 0.45
						local wx, wy, wz = nx + warp * 0.35, ny - warp * 0.25, nz + warp * 0.30
						local n1 = math.noise(wx * 5.6 + 1.1, wy * 5.6 - 0.7, wz * 5.6 + 2.3)
						local n2 = math.noise(wx * 12.5 - 3.4, wy * 12.5 + 2.1, wz * 12.5 - 1.2)
						local n3 = math.noise(nx * 25.0 + 5.0, ny * 25.0 - 4.0, nz * 25.0 + 0.5)

						-- Ridged fiery filaments (bright boiling granules + crisp dark intergranular lanes)
						local granule = math.clamp(0.62 + n1 * 0.38 + n2 * 0.26 + n3 * 0.14, 0.14, 1.25)
						local filament = 1.0 - math.abs(math.noise(wx * 8.2 + n1 * 0.85, wy * 8.2 + n2 * 0.85, wz * 8.2))
						local hotRidge = (filament ^ 2.3) * 0.56

						-- Distinct cool magnetic sunspots (dark umbra + fibrous penumbra) so bright stars still show cool spots!
						local latBand = math.exp(-(((math.abs(ny) - 0.26) / 0.32) ^ 2))
						local spotN = math.noise(nx * 3.8 + 14.2, ny * 3.8 - 6.1, nz * 3.8 + 9.4) * 0.72
							+ math.noise(nx * 9.5 - 2.7, ny * 9.5 + 8.3, nz * 9.5) * 0.28
						local spotVal = spotN * (0.55 + 0.65 * latBand)
						local spotMask = 1.0
						if spotVal > 0.29 then
							local excess = spotVal - 0.29
							if excess > 0.095 then
								-- Deep cool umbra
								local uDepth = math.clamp((excess - 0.095) / 0.12, 0, 1)
								spotMask = 0.34 - uDepth * 0.18
							else
								-- Striated cool penumbra
								local pFrac = excess / 0.095
								local stria = 0.5 + 0.5 * math.noise(nx * 28.0, ny * 28.0, nz * 28.0)
								spotMask = (0.86 - 0.50 * pFrac) * (0.84 + 0.30 * stria)
							end
						end

						local plasma = math.clamp((granule * 0.66 + hotRidge) * spotMask, 0.10, 1.32)

						-- Quadratic Eddington limb darkening: fiery bright core -> rich warm limb
						local om = 1.0 - nz
						local limb = math.clamp(1.0 - 0.42 * om - 0.26 * om * om, 0.24, 1.0)
						-- Fiery chromosphere rim glow right at the edge
						local rimFire = math.exp(-(((r - 0.945) / 0.065) ^ 2)) * 0.44

						-- Keep bright regions vivid without washing out cool spots to flat white
						local intensity = math.clamp(plasma * limb + rimFire, 0.08, 1.18)
						local cr = math.clamp(intensity * 1.16, 0, 1)
						local cg = math.clamp((intensity ^ 1.34) * 1.06, 0, 1)
						local cb = math.clamp((intensity ^ 1.88) * 0.96, 0, 1)

						-- Smooth anti-aliased fiery edge
						local edgeAlpha = math.clamp((1.0 - r) / 0.055, 0, 1)
						buffer.writeu8(buf, off, math.floor(cr * 255))
						buffer.writeu8(buf, off + 1, math.floor(cg * 255))
						buffer.writeu8(buf, off + 2, math.floor(cb * 255))
						buffer.writeu8(buf, off + 3, math.floor(edgeAlpha * 255))
					else
						buffer.writeu8(buf, off, 0)
						buffer.writeu8(buf, off + 1, 0)
						buffer.writeu8(buf, off + 2, 0)
						buffer.writeu8(buf, off + 3, 0)
					end
				end
			end
			ei:WritePixelsBuffer(Vector2.zero, Vector2.new(sz, sz), buf)
			fieryPhotosphereEI = ei
			photosphereContent = Content.fromObject(ei)
		end
	end

	-- 2. High-Res Radial Fiery Plasma Corona with Solar Streamers (256x256)
	if not fieryCoronaEI then
		local sz = 256
		local ok, ei = pcall(function()
			return AssetService:CreateEditableImage({ Size = Vector2.new(sz, sz) })
		end)
		if ok and ei then
			local buf = buffer.create(sz * sz * 4)
			local half = (sz - 1) * 0.5
			for y = 0, sz - 1 do
				local ny = (y - half) / half
				for x = 0, sz - 1 do
					local nx = (x - half) / half
					local r = math.sqrt(nx * nx + ny * ny)
					local off = (y * sz + x) * 4
					if r <= 1.0 then
						local ang = math.atan2(ny, nx)
						-- Rich fiery coronal plasma streamers & fine flare wisps radiating outward
						local s1 = math.noise(math.cos(ang) * 2.8, math.sin(ang) * 2.8, r * 1.9) * 0.5 + 0.5
						local s2 = math.noise(math.cos(ang) * 7.5 + 4.1, math.sin(ang) * 7.5, r * 1.2) * 0.5 + 0.5
						local streamer = 0.62 + 0.28 * s1 + 0.16 * s2
						local falloff = math.exp(-r * 3.1) * (1.0 - r) * streamer
						local a = math.clamp(falloff * 1.95, 0, 1)
						local whiten = math.exp(-r * 4.4)
						buffer.writeu8(buf, off, math.floor((0.94 + 0.06 * whiten) * 255))
						buffer.writeu8(buf, off + 1, math.floor((0.80 + 0.20 * whiten) * 255))
						buffer.writeu8(buf, off + 2, math.floor((0.64 + 0.36 * whiten) * 255))
						buffer.writeu8(buf, off + 3, math.floor(a * 255))
					else
						buffer.writeu8(buf, off, 0)
						buffer.writeu8(buf, off + 1, 0)
						buffer.writeu8(buf, off + 2, 0)
						buffer.writeu8(buf, off + 3, 0)
					end
				end
			end
			ei:WritePixelsBuffer(Vector2.zero, Vector2.new(sz, sz), buf)
			fieryCoronaEI = ei
			coronaContent = Content.fromObject(ei)
		end
	end
end

local selectStar: (index: number, focusCamera: boolean) -> ()

-- =============================================================================
-- INSPECTOR PANEL (STRICT FOG-OF-WAR FOR UNEXPLORED SYSTEMS!)
-- =============================================================================
local function rebuildInspector(starNode: GalaxyGenerator.GalaxyStarNode)
	local star = starNode.Star
	local starCol = star.ColorRGB or COLOR_GOLD
	local coronaCol = star.CoronaColorRGB or starCol
	local isExplored = starNode.IsExplored or starNode.IsCurrent

	if inspectorStroke then
		inspectorStroke.Color = starCol:Lerp(COLOR_ACCENT, 0.3)
	end
	if starOrbCorona then
		starOrbCorona.ImageColor3 = coronaCol
	end
	if starOrbBody then
		starOrbBody.ImageColor3 = starCol
	end
	if starNameLabel then
		starNameLabel.Text = string.upper(starNode.Name)
	end
	if starClassBadge then
		starClassBadge.Text = star.Classification or (star.SpectralClass .. "V")
		starClassBadge.TextColor3 = starCol
	end
	if starClassBadgeStroke then
		starClassBadgeStroke.Color = starCol
	end
	if starStatusPill then
		if starNode.IsCurrent then
			starStatusPill.Text = "★ CURRENT SYSTEM"
			starStatusPill.TextColor3 = COLOR_GOLD
			starStatusPill.BackgroundColor3 = Color3.fromRGB(48, 38, 16)
		elseif isExplored then
			starStatusPill.Text = string.format("EXPLORED  •  %.1f LY", starNode.DistanceFromCurrentLY)
			starStatusPill.TextColor3 = COLOR_SUCCESS
			starStatusPill.BackgroundColor3 = Color3.fromRGB(14, 42, 34)
		else
			starStatusPill.Text = string.format("UNCHARTED  •  %.1f LY", starNode.DistanceFromCurrentLY)
			starStatusPill.TextColor3 = COLOR_LOCKED
			starStatusPill.BackgroundColor3 = Color3.fromRGB(46, 22, 18)
		end
	end
	if starSectorLabel then
		starSectorLabel.Text = string.format("SECTOR %s  •  SEED #%d", starNode.SectorTag, starNode.Seed)
	end

	-- Host star spectroscopic telemetry (always visible via long-range telescope)
	if statTempVal then
		statTempVal.Text = formatTemp(star.TemperatureK or 5780)
	end
	if statMassVal then
		statMassVal.Text = string.format("%.2f M☉", star.MassSolar or 1.0)
	end
	if statLumVal then
		local lum = star.LuminositySolar or 1.0
		if lum >= 100 then
			statLumVal.Text = string.format("%.0f L☉", lum)
		elseif lum >= 10 then
			statLumVal.Text = string.format("%.1f L☉", lum)
		else
			statLumVal.Text = string.format("%.2f L☉", lum)
		end
	end
	if statHzVal then
		statHzVal.Text = string.format("%.2f–%.2f AU", star.HZInnerAU or 0.95, star.HZOuterAU or 1.37)
	end

	-- Clear orrery & planets list
	if orreryBar then
		for _, ch in ipairs(orreryBar:GetChildren()) do
			if ch.Name == "OrreryItem" then
				ch:Destroy()
			end
		end
	end
	if planetsScroll then
		for _, ch in ipairs(planetsScroll:GetChildren()) do
			if ch:IsA("GuiObject") then
				ch:Destroy()
			end
		end
	end

	-- =========================================================================
	-- UNEXPLORED STAR: HIDE ALL PLANETS & STATS (FOG OF WAR)
	-- =========================================================================
	if not isExplored then
		if orreryBar then
			local lockedOrr = Instance.new("TextLabel")
			lockedOrr.Name = "OrreryItem"
			lockedOrr.Size = UDim2.fromScale(1, 1)
			lockedOrr.BackgroundTransparency = 1
			lockedOrr.Text = "ORBITAL SURVEY UNAVAILABLE  •  EXPLORE SYSTEM TO CHART"
			lockedOrr.TextColor3 = COLOR_LOCKED
			lockedOrr.TextSize = 9
			lockedOrr.Font = Enum.Font.Code
			lockedOrr.ZIndex = 4
			lockedOrr.Parent = orreryBar
		end

		if planetsHeaderLabel then
			planetsHeaderLabel.Text = "PLANETARY BODIES  (UNEXPLORED)"
			planetsHeaderLabel.TextColor3 = COLOR_LOCKED
		end

		if planetsScroll then
			local lockCard = Instance.new("Frame")
			lockCard.Name = "UnexploredNotice"
			lockCard.Size = UDim2.new(1, -6, 0, 148)
			lockCard.BackgroundColor3 = Color3.fromRGB(20, 14, 22)
			lockCard.BackgroundTransparency = 0.14
			lockCard.LayoutOrder = 1
			lockCard.Parent = planetsScroll
			addCorner(lockCard, 10)
			addStroke(lockCard, COLOR_LOCKED, 0.48, 1)

			local badge = Instance.new("TextLabel")
			badge.Position = UDim2.fromOffset(14, 14)
			badge.Size = UDim2.new(1, -28, 0, 20)
			badge.BackgroundTransparency = 1
			badge.Text = "◈  PLANETARY DATA ENCRYPTED / UNCHARTED"
			badge.TextColor3 = COLOR_LOCKED
			badge.TextSize = 12
			badge.Font = Enum.Font.GothamBold
			badge.TextXAlignment = Enum.TextXAlignment.Left
			badge.Parent = lockCard

			local body = Instance.new("TextLabel")
			body.Position = UDim2.fromOffset(14, 40)
			body.Size = UDim2.new(1, -28, 0, 56)
			body.BackgroundTransparency = 1
			body.Text = "Long-range astrometry confirms a " .. (star.Classification or "main-sequence") .. " host star, but orbiting worlds cannot be resolved from " .. string.format("%.1f LY", starNode.DistanceFromCurrentLY) .. " away.\n\nExplore this star system to reveal its planets, moons, and surface telemetry."
			body.TextColor3 = COLOR_MUTED
			body.TextSize = 11
			body.Font = Enum.Font.Gotham
			body.TextWrapped = true
			body.TextXAlignment = Enum.TextXAlignment.Left
			body.TextYAlignment = Enum.TextYAlignment.Top
			body.Parent = lockCard

			local statusStrip = Instance.new("TextLabel")
			statusStrip.Position = UDim2.fromOffset(14, 114)
			statusStrip.Size = UDim2.new(1, -28, 0, 22)
			statusStrip.BackgroundColor3 = COLOR_BG
			statusStrip.BackgroundTransparency = 0.25
			statusStrip.Text = "ORBITAL SIGNALS:  [ UNKNOWN ]   •   WORLDS:  [ ? ]"
			statusStrip.TextColor3 = Color3.fromRGB(210, 155, 130)
			statusStrip.TextSize = 10
			statusStrip.Font = Enum.Font.Code
			statusStrip.Parent = lockCard
			addCorner(statusStrip, 6)
		end
		return
	end

	-- =========================================================================
	-- EXPLORED STAR (CURRENT SYSTEM): SHOW FULL PLANETS & STATS
	-- =========================================================================
	local summary = GalaxyGenerator.GetSystemForStar(starNode, planetRegistry)

	if orreryBar then
		local miniStar = Instance.new("ImageLabel")
		miniStar.Name = "OrreryItem"
		miniStar.AnchorPoint = Vector2.new(0.5, 0.5)
		miniStar.Position = UDim2.new(0, 18, 0.5, 0)
		miniStar.Size = UDim2.fromOffset(22, 22)
		miniStar.BackgroundTransparency = 1
		if photosphereContent then
			miniStar.ImageContent = photosphereContent
		end
		miniStar.ImageColor3 = starCol
		miniStar.ZIndex = 3
		miniStar.Parent = orreryBar

		local pCount = #summary.Planets
		for i, p in ipairs(summary.Planets) do
			local frac = if pCount <= 1 then 0.5 else (i / (pCount + 0.5))
			local xPos = 40 + frac * 306
			local orbSz = if p.Archetype == "GasGiant" then 14 elseif p.Archetype == "IceGiant" then 12 else 9
			local isSel = (selectedPlanetId == p.Id)

			local orbBtn = Instance.new("TextButton")
			orbBtn.Name = "OrreryItem"
			orbBtn.Text = ""
			orbBtn.AutoButtonColor = false
			orbBtn.AnchorPoint = Vector2.new(0.5, 0.5)
			orbBtn.Position = UDim2.new(0, xPos, 0.5, 0)
			orbBtn.Size = UDim2.fromOffset(orbSz, orbSz)
			orbBtn.BackgroundColor3 = p.BiomeColor
			orbBtn.BorderSizePixel = 0
			orbBtn.ZIndex = 4
			orbBtn.Parent = orreryBar
			addCorner(orbBtn, orbSz)
			addStroke(orbBtn, if isSel then COLOR_GOLD else p.AtmosphereColor, if isSel then 0.0 else 0.45, if isSel then 2 else 1)

			if p.HasRings then
				local ring = Instance.new("Frame")
				ring.AnchorPoint = Vector2.new(0.5, 0.5)
				ring.Position = UDim2.fromScale(0.5, 0.5)
				ring.Size = UDim2.fromOffset(orbSz + 10, 2)
				ring.Rotation = -22
				ring.BackgroundColor3 = p.RingColor or Color3.fromRGB(220, 200, 170)
				ring.BackgroundTransparency = 0.2
				ring.BorderSizePixel = 0
				ring.ZIndex = 5
				ring.Parent = orbBtn
			end

			orbBtn.MouseButton1Click:Connect(function()
				playSfx("PlayUIClick")
				selectedPlanetId = if selectedPlanetId == p.Id then nil else p.Id
				rebuildInspector(starNode)
			end)
		end
	end

	if planetsHeaderLabel then
		local stationTxt = if summary.HasStation then "  •  1 STATION" else ""
		planetsHeaderLabel.TextColor3 = COLOR_ACCENT
		planetsHeaderLabel.Text = string.format(
			"PLANETARY BODIES  (%d WORLDS  •  %d MOONS%s)",
			#summary.Planets,
			summary.TotalMoons,
			stationTxt
		)
	end

	if planetsScroll then
		for i, p in ipairs(summary.Planets) do
			local isExpanded = (selectedPlanetId == p.Id)
			local cardH = if isExpanded then 108 else 64

			local card = Instance.new("TextButton")
			card.Name = "Planet_" .. p.Id
			card.Text = ""
			card.AutoButtonColor = false
			card.Size = UDim2.new(1, -6, 0, cardH)
			card.BackgroundColor3 = if isExpanded then Color3.fromRGB(20, 30, 48) else COLOR_CARD
			card.BackgroundTransparency = if isExpanded then 0.08 else 0.18
			card.LayoutOrder = i
			card.Parent = planetsScroll
			addCorner(card, 9)
			local cStroke = addStroke(card, if isExpanded then COLOR_ACCENT else p.BiomeColor, if isExpanded then 0.25 else 0.72, 1)

			local iconWrap = Instance.new("Frame")
			iconWrap.Position = UDim2.fromOffset(12, 14)
			iconWrap.Size = UDim2.fromOffset(34, 34)
			iconWrap.BackgroundTransparency = 1
			iconWrap.Parent = card

			local atmoGlow = Instance.new("Frame")
			atmoGlow.AnchorPoint = Vector2.new(0.5, 0.5)
			atmoGlow.Position = UDim2.fromScale(0.5, 0.5)
			atmoGlow.Size = UDim2.fromOffset(32, 32)
			atmoGlow.BackgroundColor3 = p.AtmosphereColor
			atmoGlow.BackgroundTransparency = 0.72
			atmoGlow.BorderSizePixel = 0
			atmoGlow.Parent = iconWrap
			addCorner(atmoGlow, 16)

			local sphereSz = if p.Archetype == "GasGiant" then 26 elseif p.Archetype == "IceGiant" then 24 else 20
			local sphere = Instance.new("Frame")
			sphere.AnchorPoint = Vector2.new(0.5, 0.5)
			sphere.Position = UDim2.fromScale(0.5, 0.5)
			sphere.Size = UDim2.fromOffset(sphereSz, sphereSz)
			sphere.BackgroundColor3 = p.BiomeColor
			sphere.BorderSizePixel = 0
			sphere.ZIndex = 2
			sphere.Parent = iconWrap
			addCorner(sphere, sphereSz)

			local grad = Instance.new("UIGradient")
			grad.Rotation = 35
			grad.Color = ColorSequence.new({
				ColorSequenceKeypoint.new(0, Color3.new(1, 1, 1)),
				ColorSequenceKeypoint.new(0.65, Color3.fromRGB(205, 215, 225)),
				ColorSequenceKeypoint.new(1, Color3.fromRGB(45, 52, 68)),
			})
			grad.Parent = sphere

			if p.HasRings then
				local ring = Instance.new("Frame")
				ring.AnchorPoint = Vector2.new(0.5, 0.5)
				ring.Position = UDim2.fromScale(0.5, 0.5)
				ring.Size = UDim2.fromOffset(36, 3)
				ring.Rotation = -20
				ring.BackgroundColor3 = p.RingColor or Color3.fromRGB(224, 198, 158)
				ring.BackgroundTransparency = 0.2
				ring.BorderSizePixel = 0
				ring.ZIndex = 3
				ring.Parent = iconWrap
				addCorner(ring, 2)
			end

			local pName = Instance.new("TextLabel")
			pName.Position = UDim2.fromOffset(56, 8)
			pName.Size = UDim2.new(1, -152, 0, 18)
			pName.BackgroundTransparency = 1
			pName.Text = string.upper(p.Name)
			pName.TextColor3 = COLOR_TEXT
			pName.TextSize = 13
			pName.Font = Enum.Font.GothamBold
			pName.TextXAlignment = Enum.TextXAlignment.Left
			pName.TextTruncate = Enum.TextTruncate.AtEnd
			pName.Parent = card

			local archPill = Instance.new("TextLabel")
			archPill.AnchorPoint = Vector2.new(1, 0)
			archPill.Position = UDim2.new(1, -10, 0, 8)
			archPill.Size = UDim2.fromOffset(88, 18)
			archPill.BackgroundColor3 = COLOR_BG
			archPill.BackgroundTransparency = 0.25
			archPill.Text = string.upper(p.Archetype)
			archPill.TextColor3 = p.BiomeColor
			archPill.TextSize = 9
			archPill.Font = Enum.Font.GothamBold
			archPill.Parent = card
			addCorner(archPill, 5)
			addStroke(archPill, p.BiomeColor, 0.65, 1)

			local moonTxt = if p.MoonCount == 1 then "1 MOON" elseif p.MoonCount > 1 then (tostring(p.MoonCount) .. " MOONS") else "NO MOONS"
			local meta = Instance.new("TextLabel")
			meta.Position = UDim2.fromOffset(56, 27)
			meta.Size = UDim2.new(1, -66, 0, 14)
			meta.BackgroundTransparency = 1
			meta.Text = string.format("%s  •  %.2f G  •  %.2f AU  •  %s", formatTemp(p.SurfaceTempK), p.GravityG, p.OrbitAU, moonTxt)
			meta.TextColor3 = COLOR_MUTED
			meta.TextSize = 10
			meta.Font = Enum.Font.Code
			meta.TextXAlignment = Enum.TextXAlignment.Left
			meta.TextTruncate = Enum.TextTruncate.AtEnd
			meta.Parent = card

			local tags = {}
			if p.IsLandable then table.insert(tags, "LANDABLE") else table.insert(tags, "NON-LANDABLE") end
			if p.HasOcean then table.insert(tags, "OCEAN") end
			if p.HasRings then table.insert(tags, "RINGED") end
			local tagLbl = Instance.new("TextLabel")
			tagLbl.Position = UDim2.fromOffset(56, 43)
			tagLbl.Size = UDim2.new(1, -66, 0, 14)
			tagLbl.BackgroundTransparency = 1
			tagLbl.Text = table.concat(tags, "  •  ")
			tagLbl.TextColor3 = if p.IsLandable then COLOR_SUCCESS else COLOR_PULSE
			tagLbl.TextSize = 9
			tagLbl.Font = Enum.Font.GothamBold
			tagLbl.TextXAlignment = Enum.TextXAlignment.Left
			tagLbl.Parent = card

			if isExpanded then
				local detailText = p.Description
				if #p.MoonNames > 0 then
					detailText ..= "\nMoons: " .. table.concat(p.MoonNames, ", ")
				end
				local descLbl = Instance.new("TextLabel")
				descLbl.Position = UDim2.fromOffset(12, 62)
				descLbl.Size = UDim2.new(1, -24, 0, 40)
				descLbl.BackgroundTransparency = 1
				descLbl.Text = detailText
				descLbl.TextColor3 = Color3.fromRGB(205, 218, 240)
				descLbl.TextSize = 10
				descLbl.Font = Enum.Font.Gotham
				descLbl.TextWrapped = true
				descLbl.TextXAlignment = Enum.TextXAlignment.Left
				descLbl.TextYAlignment = Enum.TextYAlignment.Top
				descLbl.Parent = card
			end

			card.MouseEnter:Connect(function()
				playSfx("PlayUIHover")
				cStroke.Transparency = 0.2
			end)
			card.MouseLeave:Connect(function()
				cStroke.Transparency = if isExpanded then 0.25 else 0.72
			end)
			card.MouseButton1Click:Connect(function()
				playSfx("PlayUIClick")
				selectedPlanetId = if selectedPlanetId == p.Id then nil else p.Id
				rebuildInspector(starNode)
			end)
		end
	end
end

selectStar = function(index: number, focusCamera: boolean)
	local node = GalaxyGenerator.GetStarNode(index, planetRegistry)
	if not node then
		return
	end
	selectedStarIndex = index
	selectedPlanetId = nil
	if focusCamera then
		targetFocus = node.Position
		if targetZoom > 340 then
			targetZoom = 210
		end
	end
	lastHeroQueryPos = Vector3.new(1e9, 1e9, 1e9) -- force immediate hero star refresh around newly selected star
	rebuildInspector(node)
end

local function updateFilterStyles()
	for key, btn in pairs(filterButtons) do
		local active = (key == activeFilter)
		local col = SPECTRAL_COLORS[key] or COLOR_ACCENT
		btn.BackgroundColor3 = if active then col else COLOR_BG_ALT
		btn.BackgroundTransparency = if active then 0.12 else 0.3
		btn.TextColor3 = if active then Color3.fromRGB(8, 12, 22) else col
	end
end

local function buildHeroPools()
	if not heroStarsLayer or not routesLayer then
		return
	end
	heroStarsLayer:ClearAllChildren()
	routesLayer:ClearAllChildren()
	table.clear(heroSlots)
	table.clear(routeSlots)

	for i = 1, MAX_ROUTE_SLOTS do
		local line = Instance.new("Frame")
		line.Name = "Route_" .. tostring(i)
		line.AnchorPoint = Vector2.new(0.5, 0.5)
		line.BackgroundColor3 = COLOR_ACCENT
		line.BackgroundTransparency = 0.85
		line.BorderSizePixel = 0
		line.Visible = false
		line.ZIndex = 2
		line.Parent = routesLayer
		routeSlots[i] = line
	end

	for i = 1, MAX_HERO_SLOTS do
		local container = Instance.new("Frame")
		container.Name = "HeroStar_" .. tostring(i)
		container.AnchorPoint = Vector2.new(0.5, 0.5)
		container.Size = UDim2.fromOffset(32, 32)
		container.BackgroundTransparency = 1
		container.Visible = false
		container.ZIndex = 10
		container.Parent = heroStarsLayer

		local corona = Instance.new("ImageLabel")
		corona.Name = "Corona"
		corona.AnchorPoint = Vector2.new(0.5, 0.5)
		corona.Position = UDim2.fromScale(0.5, 0.5)
		corona.Size = UDim2.fromOffset(48, 48)
		corona.BackgroundTransparency = 1
		if coronaContent then
			corona.ImageContent = coronaContent
		end
		corona.ImageTransparency = 0.15
		corona.ZIndex = 1
		corona.Parent = container

		local flareH = Instance.new("Frame")
		flareH.Name = "FlareH"
		flareH.AnchorPoint = Vector2.new(0.5, 0.5)
		flareH.Position = UDim2.fromScale(0.5, 0.5)
		flareH.Size = UDim2.fromOffset(44, 2)
		flareH.BackgroundTransparency = 0.55
		flareH.BorderSizePixel = 0
		flareH.ZIndex = 2
		flareH.Parent = container
		addCorner(flareH, 2)

		local photo = Instance.new("ImageLabel")
		photo.Name = "Photosphere"
		photo.AnchorPoint = Vector2.new(0.5, 0.5)
		photo.Position = UDim2.fromScale(0.5, 0.5)
		photo.Size = UDim2.fromOffset(18, 18)
		photo.BackgroundTransparency = 1
		if photosphereContent then
			photo.ImageContent = photosphereContent
		end
		photo.ZIndex = 3
		photo.Parent = container

		local hitBtn = Instance.new("TextButton")
		hitBtn.Name = "Hit"
		hitBtn.Text = ""
		hitBtn.AutoButtonColor = false
		hitBtn.AnchorPoint = Vector2.new(0.5, 0.5)
		hitBtn.Position = UDim2.fromScale(0.5, 0.5)
		hitBtn.Size = UDim2.fromOffset(28, 28)
		hitBtn.BackgroundTransparency = 1
		hitBtn.ZIndex = 5
		hitBtn.Parent = container

		local slot: HeroSlot = {
			StarIndex = 0,
			Container = container,
			Corona = corona,
			Photosphere = photo,
			FlareH = flareH,
			HitBtn = hitBtn,
		}

		hitBtn.MouseEnter:Connect(function()
			if slot.StarIndex > 0 then
				hoveredStarIndex = slot.StarIndex
				playSfx("PlayUIHover")
			end
		end)
		hitBtn.MouseLeave:Connect(function()
			if hoveredStarIndex == slot.StarIndex then
				hoveredStarIndex = nil
			end
		end)
		hitBtn.MouseButton1Click:Connect(function()
			if slot.StarIndex > 0 then
				playSfx("PlayUIClick")
				selectStar(slot.StarIndex, true)
			end
		end)

		heroSlots[i] = slot
	end
end

-- Project all 30,000 stars directly into the 480x270 EditableImage buffer!
local lastCanvasRedraw = 0
local twinkleLUT: { [number]: number } = table.create(97)
local function render30kStarfieldCanvas(
	g: GalaxyGenerator.GalaxyData,
	camPos: Vector3,
	right: Vector3,
	up: Vector3,
	forward: Vector3,
	centerXNorm: number,
	centerYNorm: number,
	focalNorm: number
)
	if not galaxyCanvasEI or not galaxyCanvasBuf then
		return
	end
	local buf = galaxyCanvasBuf
	local w = CANVAS_W
	local h = CANVAS_H
	local byteLen = w * h * 4

	-- Fast native C memcpy clear to deep cosmic void (3, 5, 11, 255)
	if galaxyClearBuf then
		buffer.copy(buf, 0, galaxyClearBuf, 0, byteLen)
	else
		buffer.fill(buf, 0, 0, byteLen)
		for off = 3, byteLen - 1, 4 do
			buffer.writeu8(buf, off, 255)
		end
	end

	local cx = camPos.X
	local cy = camPos.Y
	local cz = camPos.Z
	local rx, ry, rz = right.X, right.Y, right.Z
	local ux, uy, uz = up.X, up.Y, up.Z
	local fx, fy, fz = forward.X, forward.Y, forward.Z

	local halfW = w * centerXNorm
	local halfH = h * centerYNorm
	local focal = math.min(w, h) * focalNorm

	local posX, posY, posZ = g.PosX, g.PosY, g.PosZ
	local colR, colG, colB = g.ColR, g.ColG, g.ColB
	local classIdx = g.ClassIdx
	local filterIdx = CLASS_STR_TO_IDX[activeFilter] or 0
	local count = g.Count

	local tTwinkle = os.clock()
	for k = 0, 96 do
		twinkleLUT[k] = 0.88 + 0.22 * math.sin(tTwinkle * 2.4 + k * 0.65)
	end
	for i = 1, count do
		local dx = posX[i] - cx
		local dy = posY[i] - cy
		local dz = posZ[i] - cz
		local z = dx * fx + dy * fy + dz * fz
		if z > 40 then
			local invZ = focal / z
			local sx = math.floor(halfW + (dx * rx + dy * ry + dz * rz) * invZ)
			if sx >= 1 and sx < w - 1 then
				local sy = math.floor(halfH - (dx * ux + dy * uy + dz * uz) * invZ)
				if sy >= 1 and sy < h - 1 then
					local dim = if (filterIdx == 0 or classIdx[i] == filterIdx) then 1.0 else 0.14
					local shimmer = twinkleLUT[i % 97]
					local distFade = math.clamp(2850 / (z + 520), 0.34, 1.15) * dim * shimmer
					local ar = math.floor(colR[i] * distFade * 220)
					local ag = math.floor(colG[i] * distFade * 220)
					local ab = math.floor(colB[i] * distFade * 232)

					local off = (sy * w + sx) * 4
					local nr = buffer.readu8(buf, off) + ar
					local ng = buffer.readu8(buf, off + 1) + ag
					local nb = buffer.readu8(buf, off + 2) + ab
					buffer.writeu8(buf, off, if nr > 255 then 255 else nr)
					buffer.writeu8(buf, off + 1, if ng > 255 then 255 else ng)
					buffer.writeu8(buf, off + 2, if nb > 255 then 255 else nb)

					-- Soft 4-neighbor additive halo on closer/brighter stars so spiral arms & core glow warmly
					if distFade > 0.42 then
						local hr = math.floor(ar * 0.28)
						local hg = math.floor(ag * 0.28)
						local hb = math.floor(ab * 0.31)
						local offL = off - 4
						buffer.writeu8(buf, offL, math.min(255, buffer.readu8(buf, offL) + hr))
						buffer.writeu8(buf, offL + 1, math.min(255, buffer.readu8(buf, offL + 1) + hg))
						buffer.writeu8(buf, offL + 2, math.min(255, buffer.readu8(buf, offL + 2) + hb))
						local offR = off + 4
						buffer.writeu8(buf, offR, math.min(255, buffer.readu8(buf, offR) + hr))
						buffer.writeu8(buf, offR + 1, math.min(255, buffer.readu8(buf, offR + 1) + hg))
						buffer.writeu8(buf, offR + 2, math.min(255, buffer.readu8(buf, offR + 2) + hb))
						local rowBytes = w * 4
						local offU = off - rowBytes
						buffer.writeu8(buf, offU, math.min(255, buffer.readu8(buf, offU) + hr))
						buffer.writeu8(buf, offU + 1, math.min(255, buffer.readu8(buf, offU + 1) + hg))
						buffer.writeu8(buf, offU + 2, math.min(255, buffer.readu8(buf, offU + 2) + hb))
						local offD = off + rowBytes
						buffer.writeu8(buf, offD, math.min(255, buffer.readu8(buf, offD) + hr))
						buffer.writeu8(buf, offD + 1, math.min(255, buffer.readu8(buf, offD + 1) + hg))
						buffer.writeu8(buf, offD + 2, math.min(255, buffer.readu8(buf, offD + 2) + hb))
					end
				end
			end
		end
	end

	galaxyCanvasEI:WritePixelsBuffer(Vector2.zero, Vector2.new(w, h), buf)
end

-- Pick nearest star across ALL 30,000 stars when clicking on the canvas
local function pickAnyStarAtScreenPos(clickX: number, clickY: number): number?
	local g = galaxyData
	if not g then
		return nil
	end
	local cx, cy, cz = lastCamPos.X, lastCamPos.Y, lastCamPos.Z
	local rx, ry, rz = lastRight.X, lastRight.Y, lastRight.Z
	local ux, uy, uz = lastUp.X, lastUp.Y, lastUp.Z
	local fx, fy, fz = lastForward.X, lastForward.Y, lastForward.Z
	local posX, posY, posZ = g.PosX, g.PosY, g.PosZ
	local classIdx = g.ClassIdx
	local filterIdx = CLASS_STR_TO_IDX[activeFilter] or 0

	local bestIdx: number? = nil
	local bestScore = 22 * 22 -- 22px click radius

	for i = 1, g.Count do
		if filterIdx == 0 or classIdx[i] == filterIdx then
			local dx = posX[i] - cx
			local dy = posY[i] - cy
			local dz = posZ[i] - cz
			local z = dx * fx + dy * fy + dz * fz
			if z > 20 then
				local invZ = lastFocal / z
				local sx = lastCenterX + (dx * rx + dy * ry + dz * rz) * invZ
				local px = sx - clickX
				if px > -22 and px < 22 then
					local sy = lastCenterY - (dx * ux + dy * uy + dz * uz) * invZ
					local py = sy - clickY
					local d2 = px * px + py * py
					if d2 < bestScore then
						bestScore = d2
						bestIdx = i
					end
				end
			end
		end
	end
	return bestIdx
end

local function stepGalaxyRender(dt: number)
	if not isOpen or not galaxyData or not viewportCanvas then
		return
	end
	local g = galaxyData
	local vp = viewportCanvas.AbsoluteSize
	if vp.X < 10 or vp.Y < 10 then
		return
	end

	-- Smooth damped 3D orbit camera
	local alpha = 1 - math.exp(-math.min(dt, 0.05) * 8.5)
	if not isDragging then
		targetYaw += dt * 0.012
	end
	camYaw += (targetYaw - camYaw) * alpha
	camPitch += (targetPitch - camPitch) * alpha
	camZoom += (targetZoom - camZoom) * alpha
	camFocus = camFocus:Lerp(targetFocus, alpha)

	local cp, sp = math.cos(camPitch), math.sin(camPitch)
	local cy, sy = math.cos(camYaw), math.sin(camYaw)
	local offsetDir = Vector3.new(cp * sy, sp, cp * cy)
	local camPos = camFocus + offsetDir * camZoom
	local forward = (camFocus - camPos).Unit
	local right = forward:Cross(Vector3.yAxis)
	right = if right.Magnitude < 1e-4 then Vector3.xAxis else right.Unit
	local up = right:Cross(forward).Unit

	local centerXNorm = (vp.X - 370) / (2 * vp.X)
	local centerYNorm = 0.52
	local focalNorm = 0.92
	local centerX = vp.X * centerXNorm
	local centerY = vp.Y * centerYNorm
	local focal = math.min(vp.X, vp.Y) * focalNorm

	lastCamPos, lastRight, lastUp, lastForward = camPos, right, up, forward
	lastCenterX, lastCenterY, lastFocal = centerX, centerY, focal

	-- 1. Project all 30,000 stars into the crisp 960x540 EditableImage background canvas
	-- Cap GPU buffer uploads (~22 Hz while dragging/zooming, ~8 Hz during gentle idle orbit)
	-- while hero star orbs, reticles & hyper-routes animate at full frame rate on top!
	local nowCanvas = os.clock()
	local camMovingFast = isDragging or math.abs(targetZoom - camZoom) > 1.5 or (targetFocus - camFocus).Magnitude > 1.5
	local minInterval = if camMovingFast then 0.045 else 0.12
	if (nowCanvas - lastCanvasRedraw) >= minInterval then
		lastCanvasRedraw = nowCanvas
		render30kStarfieldCanvas(g, camPos, right, up, forward, centerXNorm, centerYNorm, focalNorm)
	end

	-- 2. Refresh nearest hero star pool whenever camera focus or zoom shifts noticeably
	if (camFocus - lastHeroQueryPos).Magnitude > 30 or math.abs(camZoom - lastHeroQueryZoom) > 60 then
		lastHeroQueryPos = camFocus
		lastHeroQueryZoom = camZoom
		local queryR = math.clamp(camZoom * 1.45, 220, 1200)
		activeHeroIndices = GalaxyGenerator.QueryNearbyStars(camFocus, queryR, MAX_HERO_SLOTS - 2, planetRegistry)

		-- Always guarantee current star & selected star are in the hero fiery star pool
		local hasCur, hasSel = false, false
		for _, idx in ipairs(activeHeroIndices) do
			if idx == g.CurrentIndex then hasCur = true end
			if idx == selectedStarIndex then hasSel = true end
		end
		if not hasCur then table.insert(activeHeroIndices, 1, g.CurrentIndex) end
		if not hasSel then table.insert(activeHeroIndices, 1, selectedStarIndex) end
	end

	local tNow = os.clock()
	local filterIdx = CLASS_STR_TO_IDX[activeFilter] or 0

	-- Slowly rotate & breathe inspector fiery star orb for live boiling-sun feel
	local orbPulse = 0.5 + 0.5 * (math.sin(tNow * 1.4) * 0.6 + math.sin(tNow * 3.1 + 0.8) * 0.4)
	if starOrbBody then
		starOrbBody.Rotation = (tNow * 6) % 360
	end
	if starOrbCorona then
		starOrbCorona.Rotation = -(tNow * 3.5) % 360
		starOrbCorona.ImageTransparency = 0.04 + (1 - orbPulse) * 0.14
	end

	-- 3. Project Hero Fiery Star Balls (3-tier distance LOD: far=canvas dot, mid=crisp image, close=full fiery detail)
	local heroScreenX: { [number]: number } = {}
	local heroScreenY: { [number]: number } = {}
	local heroPhotoSz: { [number]: number } = {}
	local heroVis: { [number]: boolean } = {}

	local slotCount = math.min(#activeHeroIndices, MAX_HERO_SLOTS)
	for s = 1, MAX_HERO_SLOTS do
		local slot = heroSlots[s]
		if s <= slotCount then
			local idx = activeHeroIndices[s]
			slot.StarIndex = idx
			local rel = Vector3.new(g.PosX[idx] - camPos.X, g.PosY[idx] - camPos.Y, g.PosZ[idx] - camPos.Z)
			local z = rel:Dot(forward)
			if z > 15 then
				local scale = focal / z
				local sx = centerX + rel:Dot(right) * scale
				local sy = centerY - rel:Dot(up) * scale
				local onScreen = sx >= -60 and sx <= vp.X + 60 and sy >= -60 and sy <= vp.Y + 60
				heroScreenX[idx] = sx
				heroScreenY[idx] = sy
				heroVis[idx] = onScreen

				if onScreen then
					local isCurrent = (idx == g.CurrentIndex)
					local isSelected = (idx == selectedStarIndex)
					local isHovered = (idx == hoveredStarIndex)
					local matchesFilter = (filterIdx == 0) or (g.ClassIdx[idx] == filterIdx)

					local sCol = Color3.new(g.ColR[idx], g.ColG[idx], g.ColB[idx])
					-- Scale fiery ball size strictly with camera distance (selected/current stay same size as other stars when zooming out!)
					local depthScale = math.clamp(210 / z, 0.14, 3.2)
					local lumBoost = math.clamp(math.log10(math.max(g.Lum[idx], 0.02) + 1.0) * 0.28 + 0.85, 0.72, 1.55)
					local baseSize = 18 * depthScale * lumBoost
					if isHovered then baseSize *= 1.08 end

					-- Alive multi-harmonic fiery dimming & brightening per star (preserves cool spots inside sprite!)
					local phase = (idx % 127) * 0.47
					local aliveWave = math.sin(tNow * 1.25 + phase) * 0.55 + math.sin(tNow * 2.95 + phase * 1.7) * 0.45
					local bodyPulse = 1 + aliveWave * 0.045
					local corPulse = 1 + aliveWave * 0.11

					-- Brighten star tint smoothly without clipping out the dark cool sunspots in the 256px sprite
					local brightTint = sCol:Lerp(Color3.new(1, 1, 1), 0.16 + 0.10 * (aliveWave * 0.5 + 0.5))
					local coronaTint = sCol:Lerp(Color3.new(1, 0.96, 0.88), 0.22 + 0.12 * (aliveWave * 0.5 + 0.5))

					local photoSz = math.clamp(math.floor(baseSize * bodyPulse + 0.5), 4, 82)
					heroPhotoSz[idx] = photoSz
					local coronaSz = math.clamp(math.floor(photoSz * 3.05 * corPulse), 12, 224)

					slot.Container.Visible = true
					slot.Container.Position = UDim2.fromOffset(sx, sy)
					slot.Photosphere.Size = UDim2.fromOffset(photoSz, photoSz)
					slot.Photosphere.ImageColor3 = brightTint
					slot.Photosphere.Rotation = ((tNow * (if isSelected then 8 else 2.5)) + idx * 17) % 360

					slot.Corona.Size = UDim2.fromOffset(coronaSz, coronaSz)
					slot.Corona.ImageColor3 = coronaTint
					slot.Corona.Rotation = (-(tNow * 2.2) + idx * 31) % 360

					local showFlare = (isSelected or isCurrent or photoSz >= 16) and matchesFilter
					slot.FlareH.Visible = showFlare
					if showFlare then
						slot.FlareH.Size = UDim2.fromOffset(math.floor(photoSz * 3.3 * corPulse), 2)
						slot.FlareH.BackgroundColor3 = sCol:Lerp(Color3.new(1, 1, 1), 0.55)
					end

					if matchesFilter then
						slot.Photosphere.ImageTransparency = 0
						local baseCorTrans = if (isSelected or isCurrent) then 0.02 else 0.12
						slot.Corona.ImageTransparency = math.clamp(baseCorTrans + (0.5 - aliveWave * 0.5) * 0.16, 0.01, 0.34)
					else
						slot.Photosphere.ImageTransparency = 0.82
						slot.Corona.ImageTransparency = 0.92
					end

					slot.HitBtn.Size = UDim2.fromOffset(math.max(26, photoSz + 8), math.max(26, photoSz + 8))

					local zIdx = math.clamp(math.floor(1800 - z * 0.25), 10, 1750)
					if isSelected then zIdx = 1990 end
					if isCurrent then zIdx = 1985 end
					slot.Container.ZIndex = zIdx
				else
					slot.Container.Visible = false
				end
			else
				slot.Container.Visible = false
			end
		else
			slot.StarIndex = 0
			slot.Container.Visible = false
		end
	end

	-- 4. Local Hyper-Route Filaments between nearest hero stars around selected/home star
	local routeCursor = 0
	if camZoom < 900 then
		local maxLinkLY = 135
		local maxLinkSq = maxLinkLY * maxLinkLY
		local checkCount = math.min(slotCount, 28)
		for a = 1, checkCount do
			local ia = activeHeroIndices[a]
			if heroVis[ia] then
				local ax, ay = heroScreenX[ia], heroScreenY[ia]
				for b = a + 1, checkCount do
					if routeCursor >= MAX_ROUTE_SLOTS then break end
					local ib = activeHeroIndices[b]
					if heroVis[ib] then
						local ddx = g.PosX[ib] - g.PosX[ia]
						local ddy = g.PosY[ib] - g.PosY[ia]
						local ddz = g.PosZ[ib] - g.PosZ[ia]
						if (ddx * ddx + ddy * ddy + ddz * ddz) <= maxLinkSq then
							local bx, by = heroScreenX[ib], heroScreenY[ib]
							local sdx, sdy = bx - ax, by - ay
							local len = math.sqrt(sdx * sdx + sdy * sdy)
							if len > 10 and len < 560 then
								routeCursor += 1
								local line = routeSlots[routeCursor]
								local isSel = (ia == selectedStarIndex or ib == selectedStarIndex)
								local isCur = (ia == g.CurrentIndex or ib == g.CurrentIndex)
								line.Visible = true
								line.Position = UDim2.fromOffset((ax + bx) * 0.5, (ay + by) * 0.5)
								line.Size = UDim2.fromOffset(len, if isSel then 2 else 1)
								line.Rotation = math.deg(math.atan2(sdy, sdx))
								if isSel then
									line.BackgroundColor3 = COLOR_ACCENT
									line.BackgroundTransparency = 0.35
								elseif isCur then
									line.BackgroundColor3 = COLOR_GOLD
									line.BackgroundTransparency = 0.55
								else
									line.BackgroundColor3 = Color3.fromRGB(115, 165, 220)
									line.BackgroundTransparency = 0.86
								end
							end
						end
					end
				end
			end
		end
	end
	for r = routeCursor + 1, MAX_ROUTE_SLOTS do
		routeSlots[r].Visible = false
	end

	-- 5. Current Starting Star Beacon ("★ YOU ARE HERE")
	if currentBeaconLabel then
		local cIdx = g.CurrentIndex
		if heroVis[cIdx] then
			currentBeaconLabel.Visible = true
			currentBeaconLabel.Position = UDim2.fromOffset(heroScreenX[cIdx], heroScreenY[cIdx] - 40)
		else
			currentBeaconLabel.Visible = false
		end
	end

	-- 6. Selected Star Target Reticle (scales proportionally with star screen size when zooming out!)
	if selectedReticle then
		if heroVis[selectedStarIndex] then
			local selNode = GalaxyGenerator.GetStarNode(selectedStarIndex, planetRegistry)
			local pulse = 1 + math.sin(tNow * 4.2) * 0.06
			local selPhoto = heroPhotoSz[selectedStarIndex] or 16
			local sz = math.floor(math.clamp(selPhoto * 2.1, 18, 68) * pulse)
			selectedReticle.Visible = true
			selectedReticle.Position = UDim2.fromOffset(heroScreenX[selectedStarIndex], heroScreenY[selectedStarIndex])
			selectedReticle.Size = UDim2.fromOffset(sz, sz)
			if selectedReticleRing and selNode then
				selectedReticleRing.Color = if selNode.IsCurrent then COLOR_GOLD elseif selNode.IsExplored then COLOR_SUCCESS else COLOR_ACCENT
			end
			if selectedReticleTag and selNode then
				if selNode.IsCurrent then
					selectedReticleTag.Text = string.upper(selNode.Name) .. "  •  ORIGIN"
					selectedReticleTag.TextColor3 = COLOR_GOLD
				else
					selectedReticleTag.Text = string.format("%s  •  %.1f LY  •  UNEXPLORED", string.upper(selNode.Name), selNode.DistanceFromCurrentLY)
					selectedReticleTag.TextColor3 = COLOR_ACCENT
				end
			end
		else
			selectedReticle.Visible = false
		end
	end

	-- 7. Hover Tooltip
	if hoverTooltip then
		if hoveredStarIndex and hoveredStarIndex ~= selectedStarIndex and heroVis[hoveredStarIndex] then
			local hNode = GalaxyGenerator.GetStarNode(hoveredStarIndex, planetRegistry)
			if hNode then
				hoverTooltip.Visible = true
				hoverTooltip.Position = UDim2.fromOffset(heroScreenX[hoveredStarIndex] + 22, heroScreenY[hoveredStarIndex] - 20)
				if hoverTitle then
					hoverTitle.Text = string.upper(hNode.Name)
					hoverTitle.TextColor3 = hNode.Star.ColorRGB or COLOR_TEXT
				end
				if hoverSub then
					local statusTxt = if hNode.IsCurrent then "CURRENT SYSTEM" elseif hNode.IsExplored then string.format("%.1f LY  •  EXPLORED", hNode.DistanceFromCurrentLY) else string.format("%.1f LY  •  UNEXPLORED", hNode.DistanceFromCurrentLY)
					hoverSub.Text = string.format("%s  •  %s", hNode.Star.Classification, statusTxt)
				end
			end
		else
			hoverTooltip.Visible = false
		end
	end
end

local function buildUI()
	ensureBakedSprites()

	local playerGui = LocalPlayer:WaitForChild("PlayerGui")
	local existing = playerGui:FindFirstChild("GalaxyMapGui")
	if existing then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "GalaxyMapGui"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.DisplayOrder = 200
	gui.Parent = playerGui
	screenGui = gui

	-- =========================================================================
	-- 1. CINEMATIC HUD BUTTON (Top-Left below Roblox CoreGui)
	-- =========================================================================
	local btn = Instance.new("TextButton")
	btn.Name = "GalaxyMapButton"
	btn.Text = ""
	btn.AutoButtonColor = false
	btn.Position = UDim2.new(0, 22, 0, 74)
	btn.Size = UDim2.fromOffset(212, 44)
	btn.BackgroundColor3 = COLOR_BG
	btn.BackgroundTransparency = 0.42
	btn.ZIndex = 10
	btn.Parent = gui
	addCorner(btn, 10)
	local bStroke = addStroke(btn, COLOR_TEXT, 0.84, 1)
	hudButton = btn
	hudButtonStroke = bStroke

	local btnGrad = Instance.new("UIGradient")
	btnGrad.Rotation = 15
	btnGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(22, 34, 58)),
		ColorSequenceKeypoint.new(0.55, Color3.fromRGB(10, 16, 28)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(14, 24, 42)),
	})
	btnGrad.Parent = btn

	local leftBar = Instance.new("Frame")
	leftBar.Position = UDim2.new(0, 0, 0, 8)
	leftBar.Size = UDim2.fromOffset(3, 30)
	leftBar.BackgroundColor3 = COLOR_ACCENT
	leftBar.BorderSizePixel = 0
	leftBar.Parent = btn
	addCorner(leftBar, 2)

	local iconBox = Instance.new("Frame")
	iconBox.AnchorPoint = Vector2.new(0, 0.5)
	iconBox.Position = UDim2.new(0, 12, 0.5, 0)
	iconBox.Size = UDim2.fromOffset(28, 28)
	iconBox.BackgroundColor3 = Color3.fromRGB(12, 22, 40)
	iconBox.BackgroundTransparency = 0.25
	iconBox.Parent = btn
	addCorner(iconBox, 14)
	addStroke(iconBox, COLOR_ACCENT, 0.55, 1)

	local iconOrbit = Instance.new("Frame")
	iconOrbit.AnchorPoint = Vector2.new(0.5, 0.5)
	iconOrbit.Position = UDim2.fromScale(0.5, 0.5)
	iconOrbit.Size = UDim2.fromOffset(22, 22)
	iconOrbit.BackgroundTransparency = 1
	iconOrbit.Parent = iconBox
	hudIconOrbit = iconOrbit

	local coreDot = Instance.new("Frame")
	coreDot.AnchorPoint = Vector2.new(0.5, 0.5)
	coreDot.Position = UDim2.fromScale(0.5, 0.5)
	coreDot.Size = UDim2.fromOffset(6, 6)
	coreDot.BackgroundColor3 = COLOR_GOLD
	coreDot.BorderSizePixel = 0
	coreDot.Parent = iconOrbit
	addCorner(coreDot, 3)

	for _, ad in ipairs({
		{ x = 0.22, y = 0.30, c = COLOR_ACCENT, s = 3 },
		{ x = 0.78, y = 0.70, c = COLOR_ACCENT, s = 3 },
		{ x = 0.74, y = 0.24, c = Color3.fromRGB(200, 145, 255), s = 3 },
		{ x = 0.26, y = 0.76, c = Color3.fromRGB(200, 145, 255), s = 3 },
	}) do
		local d = Instance.new("Frame")
		d.AnchorPoint = Vector2.new(0.5, 0.5)
		d.Position = UDim2.fromScale(ad.x, ad.y)
		d.Size = UDim2.fromOffset(ad.s, ad.s)
		d.BackgroundColor3 = ad.c
		d.BorderSizePixel = 0
		d.Parent = iconOrbit
		addCorner(d, ad.s)
	end

	local btnTitle = Instance.new("TextLabel")
	btnTitle.Position = UDim2.fromOffset(48, 7)
	btnTitle.Size = UDim2.fromOffset(122, 17)
	btnTitle.BackgroundTransparency = 1
	btnTitle.Text = "GALAXY MAP"
	btnTitle.TextColor3 = COLOR_TEXT
	btnTitle.TextSize = 13
	btnTitle.Font = Enum.Font.GothamBold
	btnTitle.TextXAlignment = Enum.TextXAlignment.Left
	btnTitle.Parent = btn

	local btnSub = Instance.new("TextLabel")
	btnSub.Position = UDim2.fromOffset(48, 24)
	btnSub.Size = UDim2.fromOffset(132, 14)
	btnSub.BackgroundTransparency = 1
	btnSub.Text = "EUCLID-IV • 30,000 STARS"
	btnSub.TextColor3 = COLOR_ACCENT
	btnSub.TextSize = 9
	btnSub.Font = Enum.Font.Code
	btnSub.TextXAlignment = Enum.TextXAlignment.Left
	btnSub.Parent = btn

	local keyCap = Instance.new("TextLabel")
	keyCap.AnchorPoint = Vector2.new(1, 0.5)
	keyCap.Position = UDim2.new(1, -10, 0.5, 0)
	keyCap.Size = UDim2.fromOffset(22, 22)
	keyCap.BackgroundColor3 = COLOR_BG_ALT
	keyCap.BackgroundTransparency = 0.1
	keyCap.Text = "M"
	keyCap.TextColor3 = COLOR_ACCENT
	keyCap.TextSize = 11
	keyCap.Font = Enum.Font.GothamBold
	keyCap.Parent = btn
	addCorner(keyCap, 5)
	addStroke(keyCap, COLOR_ACCENT, 0.45, 1)

	btn.MouseEnter:Connect(function()
		playSfx("PlayUIHover")
		TweenService:Create(bStroke, TweenInfo.new(0.18), { Transparency = 0.08, Color = COLOR_GOLD }):Play()
		TweenService:Create(btn, TweenInfo.new(0.18), { BackgroundTransparency = 0.04 }):Play()
		if hudIconOrbit then
			TweenService:Create(hudIconOrbit, TweenInfo.new(0.45, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Rotation = hudIconOrbit.Rotation + 90 }):Play()
		end
	end)
	btn.MouseLeave:Connect(function()
		TweenService:Create(bStroke, TweenInfo.new(0.18), { Transparency = 0.45, Color = COLOR_ACCENT }):Play()
		TweenService:Create(btn, TweenInfo.new(0.18), { BackgroundTransparency = 0.14 }):Play()
	end)
	btn.MouseButton1Click:Connect(function()
		GalaxyMapController.Toggle()
	end)

	-- =========================================================================
	-- 2. FULL-SCREEN 30,000-STAR GALAXY MAP OVERLAY
	-- =========================================================================
	local root = Instance.new("Frame")
	root.Name = "GalaxyMapOverlay"
	root.Size = UDim2.fromScale(1, 1)
	root.BackgroundColor3 = COLOR_BG_DEEP
	root.BackgroundTransparency = 0
	root.Visible = false
	root.ZIndex = 20
	root.Parent = gui
	mapRoot = root

	local dragCatcher = Instance.new("TextButton")
	dragCatcher.Name = "DragCatcher"
	dragCatcher.Text = ""
	dragCatcher.AutoButtonColor = false
	dragCatcher.Modal = true
	dragCatcher.Size = UDim2.fromScale(1, 1)
	dragCatcher.BackgroundTransparency = 1
	dragCatcher.ZIndex = 1
	dragCatcher.Parent = root

	local canvas = Instance.new("Frame")
	canvas.Name = "ViewportCanvas"
	canvas.Size = UDim2.fromScale(1, 1)
	canvas.BackgroundTransparency = 1
	canvas.ClipsDescendants = true
	canvas.ZIndex = 2
	canvas.Parent = root
	viewportCanvas = canvas

	-- Live 30,000-Star 3D Projected EditableImage Layer
	local sfImg = Instance.new("ImageLabel")
	sfImg.Name = "Starfield30K"
	sfImg.Size = UDim2.fromScale(1, 1)
	sfImg.BackgroundTransparency = 1
	sfImg.ScaleType = Enum.ScaleType.Stretch
	if galaxyCanvasEI then
		sfImg.ImageContent = Content.fromObject(galaxyCanvasEI)
	end
	sfImg.ZIndex = 1
	sfImg.Parent = canvas
	starfieldImage = sfImg

	local rLayer = Instance.new("Frame")
	rLayer.Name = "RoutesLayer"
	rLayer.Size = UDim2.fromScale(1, 1)
	rLayer.BackgroundTransparency = 1
	rLayer.ZIndex = 2
	rLayer.Parent = canvas
	routesLayer = rLayer

	local hLayer = Instance.new("Frame")
	hLayer.Name = "HeroStarsLayer"
	hLayer.Size = UDim2.fromScale(1, 1)
	hLayer.BackgroundTransparency = 1
	hLayer.ZIndex = 3
	hLayer.Parent = canvas
	heroStarsLayer = hLayer

	local oLayer = Instance.new("Frame")
	oLayer.Name = "OverlayLayer"
	oLayer.Size = UDim2.fromScale(1, 1)
	oLayer.BackgroundTransparency = 1
	oLayer.ZIndex = 4
	oLayer.Parent = canvas
	overlayLayer = oLayer

	-- Current Star "YOU ARE HERE" Beacon
	local beacon = Instance.new("Frame")
	beacon.Name = "CurrentStarBeacon"
	beacon.AnchorPoint = Vector2.new(0.5, 1)
	beacon.Size = UDim2.fromOffset(144, 20)
	beacon.BackgroundColor3 = Color3.fromRGB(36, 28, 12)
	beacon.BackgroundTransparency = 0.14
	beacon.ZIndex = 20
	beacon.Parent = oLayer
	addCorner(beacon, 5)
	addStroke(beacon, COLOR_GOLD, 0.25, 1)
	currentBeaconLabel = beacon

	local beaconLbl = Instance.new("TextLabel")
	beaconLbl.Size = UDim2.fromScale(1, 1)
	beaconLbl.BackgroundTransparency = 1
	beaconLbl.Text = "★ YOU ARE HERE"
	beaconLbl.TextColor3 = COLOR_GOLD
	beaconLbl.TextSize = 10
	beaconLbl.Font = Enum.Font.GothamBold
	beaconLbl.Parent = beacon

	-- Selected Star Target Reticle
	local reticle = Instance.new("Frame")
	reticle.Name = "SelectedReticle"
	reticle.AnchorPoint = Vector2.new(0.5, 0.5)
	reticle.Size = UDim2.fromOffset(66, 66)
	reticle.BackgroundTransparency = 1
	reticle.ZIndex = 22
	reticle.Parent = oLayer
	addCorner(reticle, 999)
	selectedReticleRing = addStroke(reticle, COLOR_ACCENT, 0.12, 2)
	selectedReticle = reticle

	local retTag = Instance.new("TextLabel")
	retTag.Name = "ReticleTag"
	retTag.AnchorPoint = Vector2.new(0.5, 0)
	retTag.Position = UDim2.new(0.5, 0, 1, 6)
	retTag.Size = UDim2.fromOffset(290, 16)
	retTag.BackgroundTransparency = 1
	retTag.Text = ""
	retTag.TextColor3 = COLOR_ACCENT
	retTag.TextStrokeTransparency = 0.35
	retTag.TextSize = 11
	retTag.Font = Enum.Font.GothamBold
	retTag.Parent = reticle
	selectedReticleTag = retTag

	-- Hover Tooltip
	local tip = Instance.new("Frame")
	tip.Name = "HoverTooltip"
	tip.Size = UDim2.fromOffset(220, 42)
	tip.BackgroundColor3 = COLOR_BG
	tip.BackgroundTransparency = 0.12
	tip.Visible = false
	tip.ZIndex = 30
	tip.Parent = oLayer
	addCorner(tip, 7)
	addStroke(tip, COLOR_ACCENT, 0.4, 1)
	hoverTooltip = tip

	local hTitle = Instance.new("TextLabel")
	hTitle.Position = UDim2.fromOffset(10, 5)
	hTitle.Size = UDim2.new(1, -20, 0, 16)
	hTitle.BackgroundTransparency = 1
	hTitle.Text = ""
	hTitle.TextColor3 = COLOR_TEXT
	hTitle.TextSize = 12
	hTitle.Font = Enum.Font.GothamBold
	hTitle.TextXAlignment = Enum.TextXAlignment.Left
	hTitle.Parent = tip
	hoverTitle = hTitle

	local hSub = Instance.new("TextLabel")
	hSub.Position = UDim2.fromOffset(10, 22)
	hSub.Size = UDim2.new(1, -20, 0, 14)
	hSub.BackgroundTransparency = 1
	hSub.Text = ""
	hSub.TextColor3 = COLOR_MUTED
	hSub.TextSize = 9
	hSub.Font = Enum.Font.Code
	hSub.TextXAlignment = Enum.TextXAlignment.Left
	hSub.Parent = tip
	hoverSub = hSub

	-- =========================================================================
	-- 3. TOP NAVIGATION & SPECTRAL FILTER BAR
	-- =========================================================================
	local topNav = Instance.new("Frame")
	topNav.Name = "TopNav"
	topNav.Position = UDim2.new(0, 18, 0, 16)
	topNav.Size = UDim2.new(1, -36, 0, 52)
	topNav.BackgroundColor3 = COLOR_BG
	topNav.BackgroundTransparency = 0.14
	topNav.ZIndex = 10
	topNav.Parent = root
	addCorner(topNav, 12)
	addStroke(topNav, COLOR_ACCENT, 0.62, 1)

	local navTitle = Instance.new("TextLabel")
	navTitle.Position = UDim2.fromOffset(18, 7)
	navTitle.Size = UDim2.fromOffset(250, 20)
	navTitle.BackgroundTransparency = 1
	navTitle.Text = "GALACTIC CHART"
	navTitle.TextColor3 = COLOR_TEXT
	navTitle.TextSize = 16
	navTitle.Font = Enum.Font.GothamBlack
	navTitle.TextXAlignment = Enum.TextXAlignment.Left
	navTitle.Parent = topNav

	local navSub = Instance.new("TextLabel")
	navSub.Position = UDim2.fromOffset(18, 28)
	navSub.Size = UDim2.fromOffset(300, 14)
	navSub.BackgroundTransparency = 1
	navSub.Text = string.format("%s  •  SEED #%d  •  30,000 STARS", GalaxyGenerator.GALAXY_NAME, GalaxyGenerator.GALAXY_SEED)
	navSub.TextColor3 = COLOR_ACCENT
	navSub.TextSize = 10
	navSub.Font = Enum.Font.Code
	navSub.TextXAlignment = Enum.TextXAlignment.Left
	navSub.Parent = topNav

	local filterRow = Instance.new("Frame")
	filterRow.Name = "SpectralFilters"
	filterRow.AnchorPoint = Vector2.new(0.5, 0.5)
	filterRow.Position = UDim2.new(0.49, 0, 0.5, 0)
	filterRow.Size = UDim2.fromOffset(316, 28)
	filterRow.BackgroundTransparency = 1
	filterRow.Parent = topNav

	local fLayout = Instance.new("UIListLayout")
	fLayout.FillDirection = Enum.FillDirection.Horizontal
	fLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	fLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	fLayout.Padding = UDim.new(0, 5)
	fLayout.SortOrder = Enum.SortOrder.LayoutOrder
	fLayout.Parent = filterRow

	local filterOrder = { "ALL", "O", "B", "A", "F", "G", "K", "M" }
	for idx, key in ipairs(filterOrder) do
		local col = SPECTRAL_COLORS[key] or COLOR_ACCENT
		local fBtn = Instance.new("TextButton")
		fBtn.Name = "Filter_" .. key
		fBtn.LayoutOrder = idx
		fBtn.AutoButtonColor = false
		fBtn.Size = UDim2.fromOffset(if key == "ALL" then 44 else 30, 26)
		fBtn.BackgroundColor3 = COLOR_BG_ALT
		fBtn.BackgroundTransparency = 0.25
		fBtn.Text = key
		fBtn.TextColor3 = col
		fBtn.TextSize = 11
		fBtn.Font = Enum.Font.GothamBold
		fBtn.Parent = filterRow
		addCorner(fBtn, 6)
		addStroke(fBtn, col, 0.5, 1)

		filterButtons[key] = fBtn
		fBtn.MouseButton1Click:Connect(function()
			playSfx("PlayUIClick")
			activeFilter = key
			updateFilterStyles()
		end)
	end
	updateFilterStyles()

	local function makeNavBtn(name: string, label: string, xOff: number, width: number, accent: Color3, onClick: () -> ())
		local b = Instance.new("TextButton")
		b.Name = name
		b.AutoButtonColor = false
		b.AnchorPoint = Vector2.new(1, 0.5)
		b.Position = UDim2.new(1, xOff, 0.5, 0)
		b.Size = UDim2.fromOffset(width, 30)
		b.BackgroundColor3 = COLOR_BG_ALT
		b.BackgroundTransparency = 0.16
		b.Text = label
		b.TextColor3 = accent
		b.TextSize = 11
		b.Font = Enum.Font.GothamBold
		b.Parent = topNav
		addCorner(b, 7)
		local st = addStroke(b, accent, 0.45, 1)

		b.MouseEnter:Connect(function()
			playSfx("PlayUIHover")
			st.Transparency = 0.1
		end)
		b.MouseLeave:Connect(function()
			st.Transparency = 0.45
		end)
		b.MouseButton1Click:Connect(function()
			playSfx("PlayUIClick")
			onClick()
		end)
	end

	makeNavBtn("CloseBtn", "CLOSE [ESC]", -12, 98, Color3.fromRGB(255, 112, 104), function()
		GalaxyMapController.Close()
	end)
	makeNavBtn("OverviewBtn", "GALAXY VIEW", -118, 104, COLOR_ACCENT, function()
		GalaxyMapController.SetOverviewMode()
	end)
	makeNavBtn("HomeBtn", "★ HOME STAR", -230, 108, COLOR_GOLD, function()
		if galaxyData then
			selectStar(galaxyData.CurrentIndex, true)
			targetZoom = 185
		end
	end)

	-- =========================================================================
	-- 4. RIGHT-SIDE STAR & PLANETARY SYSTEM INSPECTOR
	-- =========================================================================
	local panel = Instance.new("Frame")
	panel.Name = "StarInspectorPanel"
	panel.AnchorPoint = Vector2.new(1, 0)
	panel.Position = UDim2.new(1, -18, 0, 80)
	panel.Size = UDim2.new(0, 386, 1, -98)
	panel.BackgroundColor3 = COLOR_BG
	panel.BackgroundTransparency = 0.08
	panel.ZIndex = 12
	panel.Parent = root
	addCorner(panel, 14)
	inspectorStroke = addStroke(panel, COLOR_ACCENT, 0.4, 1.4)
	inspectorPanel = panel

	local headerBox = Instance.new("Frame")
	headerBox.Position = UDim2.fromOffset(14, 14)
	headerBox.Size = UDim2.new(1, -28, 0, 78)
	headerBox.BackgroundColor3 = COLOR_BG_ALT
	headerBox.BackgroundTransparency = 0.25
	headerBox.Parent = panel
	addCorner(headerBox, 10)
	addStroke(headerBox, COLOR_ACCENT, 0.78, 1)

	-- Fiery Animated Star Preview Orb
	local orbWrap = Instance.new("Frame")
	orbWrap.AnchorPoint = Vector2.new(0, 0.5)
	orbWrap.Position = UDim2.new(0, 10, 0.5, 0)
	orbWrap.Size = UDim2.fromOffset(62, 62)
	orbWrap.BackgroundTransparency = 1
	orbWrap.Parent = headerBox

	local orbCor = Instance.new("ImageLabel")
	orbCor.AnchorPoint = Vector2.new(0.5, 0.5)
	orbCor.Position = UDim2.fromScale(0.5, 0.5)
	orbCor.Size = UDim2.fromOffset(74, 74)
	orbCor.BackgroundTransparency = 1
	if coronaContent then orbCor.ImageContent = coronaContent end
	orbCor.ImageColor3 = COLOR_GOLD
	orbCor.ImageTransparency = 0.12
	orbCor.Parent = orbWrap
	starOrbCorona = orbCor

	local orbBody = Instance.new("ImageLabel")
	orbBody.AnchorPoint = Vector2.new(0.5, 0.5)
	orbBody.Position = UDim2.fromScale(0.5, 0.5)
	orbBody.Size = UDim2.fromOffset(42, 42)
	orbBody.BackgroundTransparency = 1
	if photosphereContent then orbBody.ImageContent = photosphereContent end
	orbBody.ImageColor3 = COLOR_GOLD
	orbBody.ZIndex = 2
	orbBody.Parent = orbWrap
	starOrbBody = orbBody

	local sName = Instance.new("TextLabel")
	sName.Position = UDim2.fromOffset(78, 9)
	sName.Size = UDim2.new(1, -142, 0, 22)
	sName.BackgroundTransparency = 1
	sName.Text = "SOLARIS PRIME"
	sName.TextColor3 = COLOR_TEXT
	sName.TextSize = 17
	sName.Font = Enum.Font.GothamBlack
	sName.TextXAlignment = Enum.TextXAlignment.Left
	sName.TextTruncate = Enum.TextTruncate.AtEnd
	sName.Parent = headerBox
	starNameLabel = sName

	local sClass = Instance.new("TextLabel")
	sClass.AnchorPoint = Vector2.new(1, 0)
	sClass.Position = UDim2.new(1, -10, 0, 10)
	sClass.Size = UDim2.fromOffset(50, 20)
	sClass.BackgroundColor3 = COLOR_BG
	sClass.BackgroundTransparency = 0.15
	sClass.Text = "G2V"
	sClass.TextColor3 = COLOR_GOLD
	sClass.TextSize = 11
	sClass.Font = Enum.Font.GothamBold
	sClass.Parent = headerBox
	addCorner(sClass, 5)
	starClassBadgeStroke = addStroke(sClass, COLOR_GOLD, 0.35, 1)
	starClassBadge = sClass

	local sStatus = Instance.new("TextLabel")
	sStatus.Position = UDim2.fromOffset(78, 35)
	sStatus.Size = UDim2.fromOffset(162, 18)
	sStatus.BackgroundColor3 = Color3.fromRGB(48, 38, 16)
	sStatus.BackgroundTransparency = 0.15
	sStatus.Text = "★ CURRENT SYSTEM"
	sStatus.TextColor3 = COLOR_GOLD
	sStatus.TextSize = 10
	sStatus.Font = Enum.Font.GothamBold
	sStatus.Parent = headerBox
	addCorner(sStatus, 5)
	starStatusPill = sStatus

	local sSector = Instance.new("TextLabel")
	sSector.Position = UDim2.fromOffset(78, 57)
	sSector.Size = UDim2.new(1, -88, 0, 14)
	sSector.BackgroundTransparency = 1
	sSector.Text = "SECTOR ORION-01  •  SEED #4207"
	sSector.TextColor3 = COLOR_MUTED
	sSector.TextSize = 9
	sSector.Font = Enum.Font.Code
	sSector.TextXAlignment = Enum.TextXAlignment.Left
	sSector.Parent = headerBox
	starSectorLabel = sSector

	-- 4-Stat Astrophysics Strip
	local statsRow = Instance.new("Frame")
	statsRow.Position = UDim2.fromOffset(14, 100)
	statsRow.Size = UDim2.new(1, -28, 0, 44)
	statsRow.BackgroundTransparency = 1
	statsRow.Parent = panel

	local sGrid = Instance.new("UIGridLayout")
	sGrid.CellSize = UDim2.new(0.25, -4, 1, 0)
	sGrid.CellPadding = UDim2.fromOffset(5, 0)
	sGrid.Parent = statsRow

	local function makeStatTile(title: string): TextLabel
		local tile = Instance.new("Frame")
		tile.BackgroundColor3 = COLOR_BG_ALT
		tile.BackgroundTransparency = 0.25
		tile.Parent = statsRow
		addCorner(tile, 7)
		addStroke(tile, COLOR_ACCENT, 0.82, 1)

		local tLbl = Instance.new("TextLabel")
		tLbl.Position = UDim2.fromOffset(0, 5)
		tLbl.Size = UDim2.new(1, 0, 0, 12)
		tLbl.BackgroundTransparency = 1
		tLbl.Text = title
		tLbl.TextColor3 = COLOR_MUTED
		tLbl.TextSize = 9
		tLbl.Font = Enum.Font.GothamBold
		tLbl.Parent = tile

		local vLbl = Instance.new("TextLabel")
		vLbl.Position = UDim2.fromOffset(2, 20)
		vLbl.Size = UDim2.new(1, -4, 0, 18)
		vLbl.BackgroundTransparency = 1
		vLbl.Text = "-"
		vLbl.TextColor3 = COLOR_TEXT
		vLbl.TextSize = 11
		vLbl.Font = Enum.Font.Code
		vLbl.TextTruncate = Enum.TextTruncate.AtEnd
		vLbl.Parent = tile
		return vLbl
	end

	statTempVal = makeStatTile("TEMP")
	statMassVal = makeStatTile("MASS")
	statLumVal = makeStatTile("LUM")
	statHzVal = makeStatTile("HABITABLE")

	-- Mini System Orrery Strip
	local orrery = Instance.new("Frame")
	orrery.Name = "SystemOrrery"
	orrery.Position = UDim2.fromOffset(14, 152)
	orrery.Size = UDim2.new(1, -28, 0, 38)
	orrery.BackgroundColor3 = Color3.fromRGB(8, 12, 22)
	orrery.BackgroundTransparency = 0.15
	orrery.ClipsDescendants = true
	orrery.Parent = panel
	addCorner(orrery, 8)
	addStroke(orrery, COLOR_ACCENT, 0.78, 1)
	orreryBar = orrery

	local orbitAxis = Instance.new("Frame")
	orbitAxis.Name = "OrbitAxis"
	orbitAxis.AnchorPoint = Vector2.new(0, 0.5)
	orbitAxis.Position = UDim2.new(0, 24, 0.5, 0)
	orbitAxis.Size = UDim2.new(1, -36, 0, 1)
	orbitAxis.BackgroundColor3 = COLOR_ACCENT
	orbitAxis.BackgroundTransparency = 0.72
	orbitAxis.BorderSizePixel = 0
	orbitAxis.ZIndex = 1
	orbitAxis.Parent = orrery

	local pHead = Instance.new("TextLabel")
	pHead.Position = UDim2.fromOffset(16, 198)
	pHead.Size = UDim2.new(1, -32, 0, 18)
	pHead.BackgroundTransparency = 1
	pHead.Text = "PLANETARY BODIES"
	pHead.TextColor3 = COLOR_ACCENT
	pHead.TextSize = 11
	pHead.Font = Enum.Font.GothamBold
	pHead.TextXAlignment = Enum.TextXAlignment.Left
	pHead.Parent = panel
	planetsHeaderLabel = pHead

	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "PlanetsList"
	scroll.Position = UDim2.fromOffset(14, 220)
	scroll.Size = UDim2.new(1, -28, 1, -262)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 4
	scroll.ScrollBarImageColor3 = COLOR_ACCENT
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.fromOffset(0, 0)
	scroll.Parent = panel
	planetsScroll = scroll

	local pLayout = Instance.new("UIListLayout")
	pLayout.Padding = UDim.new(0, 7)
	pLayout.SortOrder = Enum.SortOrder.LayoutOrder
	pLayout.Parent = scroll

	local footer = Instance.new("Frame")
	footer.AnchorPoint = Vector2.new(0, 1)
	footer.Position = UDim2.new(0, 14, 1, -12)
	footer.Size = UDim2.new(1, -28, 0, 24)
	footer.BackgroundColor3 = COLOR_BG_ALT
	footer.BackgroundTransparency = 0.35
	footer.Parent = panel
	addCorner(footer, 6)

	local footerLbl = Instance.new("TextLabel")
	footerLbl.Size = UDim2.fromScale(1, 1)
	footerLbl.BackgroundTransparency = 1
	footerLbl.Text = "EXPLORATION CHART  •  UNVISITED WORLDS REMAIN HIDDEN"
	footerLbl.TextColor3 = COLOR_MUTED
	footerLbl.TextSize = 9
	footerLbl.Font = Enum.Font.Code
	footerLbl.Parent = footer

	-- =========================================================================
	-- 5. BOTTOM-LEFT ZOOM & CONTROLS BAR
	-- =========================================================================
	local controlsBar = Instance.new("Frame")
	controlsBar.Name = "ControlsBar"
	controlsBar.AnchorPoint = Vector2.new(0, 1)
	controlsBar.Position = UDim2.new(0, 18, 1, -18)
	controlsBar.Size = UDim2.fromOffset(476, 34)
	controlsBar.BackgroundColor3 = COLOR_BG
	controlsBar.BackgroundTransparency = 0.18
	controlsBar.ZIndex = 12
	controlsBar.Parent = root
	addCorner(controlsBar, 9)
	addStroke(controlsBar, COLOR_ACCENT, 0.72, 1)

	local ctrlText = Instance.new("TextLabel")
	ctrlText.Position = UDim2.fromOffset(12, 0)
	ctrlText.Size = UDim2.new(1, -92, 1, 0)
	ctrlText.BackgroundTransparency = 1
	ctrlText.Text = "DRAG: ORBIT  •  SCROLL: ZOOM  •  CLICK ANY STAR  •  M / ESC: CLOSE"
	ctrlText.TextColor3 = COLOR_MUTED
	ctrlText.TextSize = 10
	ctrlText.Font = Enum.Font.Code
	ctrlText.TextXAlignment = Enum.TextXAlignment.Left
	ctrlText.Parent = controlsBar

	local function makeZoomBtn(text: string, xOff: number, factor: number)
		local zb = Instance.new("TextButton")
		zb.AutoButtonColor = false
		zb.AnchorPoint = Vector2.new(1, 0.5)
		zb.Position = UDim2.new(1, xOff, 0.5, 0)
		zb.Size = UDim2.fromOffset(26, 22)
		zb.BackgroundColor3 = COLOR_BG_ALT
		zb.Text = text
		zb.TextColor3 = COLOR_ACCENT
		zb.TextSize = 14
		zb.Font = Enum.Font.GothamBold
		zb.Parent = controlsBar
		addCorner(zb, 5)
		addStroke(zb, COLOR_ACCENT, 0.5, 1)
		zb.MouseButton1Click:Connect(function()
			playSfx("PlayUIClick")
			targetZoom = math.clamp(targetZoom * factor, 85, 22000)
		end)
	end
	makeZoomBtn("+", -38, 0.65)
	makeZoomBtn("-", -8, 1.55)

	-- =========================================================================
	-- 6. MOUSE ORBIT, ZOOM & 30,000-STAR CLICK PICKING
	-- =========================================================================
	dragCatcher.InputBegan:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.MouseButton2 then
			isDragging = true
			dragMovedPx = 0
			lastMousePos = Vector2.new(input.Position.X, input.Position.Y)
		end
	end)

	UserInputService.InputEnded:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			if isDragging and dragMovedPx < 6 and isOpen then
				-- Short click on the 30,000-star canvas -> pick nearest star across the whole galaxy!
				local picked = pickAnyStarAtScreenPos(input.Position.X, input.Position.Y)
				if picked then
					playSfx("PlayUIClick")
					selectStar(picked, true)
				end
			end
			isDragging = false
		elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
			isDragging = false
		end
	end)

	UserInputService.InputChanged:Connect(function(input: InputObject)
		if not isOpen then
			return
		end
		if input.UserInputType == Enum.UserInputType.MouseMovement and isDragging then
			local cur = Vector2.new(input.Position.X, input.Position.Y)
			local delta = cur - lastMousePos
			lastMousePos = cur
			dragMovedPx += delta.Magnitude
			targetYaw -= delta.X * 0.0052
			targetPitch = math.clamp(targetPitch + delta.Y * 0.0042, -1.25, 1.32)
		elseif input.UserInputType == Enum.UserInputType.MouseWheel then
			local mPos = UserInputService:GetMouseLocation()
			if inspectorPanel then
				local pPos = inspectorPanel.AbsolutePosition
				local pSize = inspectorPanel.AbsoluteSize
				if mPos.X >= pPos.X and mPos.X <= pPos.X + pSize.X and mPos.Y >= pPos.Y and mPos.Y <= pPos.Y + pSize.Y then
					return
				end
			end
			-- Smooth logarithmic zoom from 85 LY (right beside a star) to 22,000 LY (whole 30k-star spiral!)
			local factor = if input.Position.Z > 0 then 0.78 else 1.28
			targetZoom = math.clamp(targetZoom * factor, 85, 22000)
		end
	end)

	UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
		if gameProcessed and not isOpen then
			return
		end
		if UserInputService:GetFocusedTextBox() then
			return
		end
		if input.KeyCode == Enum.KeyCode.M then
			GalaxyMapController.Toggle()
		elseif input.KeyCode == Enum.KeyCode.Escape and isOpen then
			GalaxyMapController.Close()
		elseif input.KeyCode == Enum.KeyCode.H and isOpen and galaxyData then
			playSfx("PlayUIClick")
			selectStar(galaxyData.CurrentIndex, true)
			targetZoom = 185
		end
	end)

	buildHeroPools()
end

function GalaxyMapController.SetOverviewMode()
	targetFocus = Vector3.zero
	targetZoom = 16500
	targetPitch = 0.76
end

function GalaxyMapController.SelectStarByIndex(index: number)
	if not galaxyData then
		galaxyData = GalaxyGenerator.GetGalaxy(planetRegistry)
	end
	selectStar(index, true)
end

function GalaxyMapController.Open()
	if isOpen then
		return
	end
	isOpen = true
	lastCanvasRedraw = 0
	game:GetService("Lighting"):SetAttribute("GalaxyMapOpen", true)
	playSfx("PlayMapOpen")

	galaxyData = GalaxyGenerator.GetGalaxy(planetRegistry)
	local home = GalaxyGenerator.GetStarNode(galaxyData.CurrentIndex, planetRegistry)
	if home then
		selectedStarIndex = home.Index
		camFocus = home.Position
		targetFocus = home.Position
		-- Look from just behind your starting star inward toward the blazing Galactic Core!
		local awayFromCore = Vector3.new(home.Position.X, 0, home.Position.Z)
		if awayFromCore.Magnitude > 1 then
			local baseYaw = math.atan2(awayFromCore.X, awayFromCore.Z)
			camYaw = baseYaw + 0.14
			targetYaw = baseYaw + 0.14
		end
		camPitch = 0.22
		targetPitch = 0.22
		-- Start ZOOMED IN right on your current fiery star!
		camZoom = 310
		targetZoom = 180
		lastHeroQueryPos = Vector3.new(1e9, 1e9, 1e9)
		rebuildInspector(home)
	end

	savedMouseBehavior = UserInputService.MouseBehavior
	savedMouseIconEnabled = UserInputService.MouseIconEnabled
	UserInputService.MouseBehavior = Enum.MouseBehavior.Default
	UserInputService.MouseIconEnabled = true

	if mapRoot then
		mapRoot.Visible = true
		mapRoot.BackgroundTransparency = 0.4
		TweenService:Create(mapRoot, TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
			BackgroundTransparency = 0,
		}):Play()
	end
	if hudButton then
		hudButton.Visible = false
	end

	if not renderConn then
		renderConn = RunService.RenderStepped:Connect(stepGalaxyRender)
	end
end

function GalaxyMapController.Close()
	if not isOpen then
		return
	end
	isOpen = false
	game:GetService("Lighting"):SetAttribute("GalaxyMapOpen", false)
	isDragging = false
	hoveredStarIndex = nil
	playSfx("PlayUIClick")

	if renderConn then
		renderConn:Disconnect()
		renderConn = nil
	end
	if mapRoot then
		mapRoot.Visible = false
	end
	if savedMouseBehavior ~= nil then
		UserInputService.MouseBehavior = savedMouseBehavior
		savedMouseBehavior = nil
	end
	if savedMouseIconEnabled ~= nil then
		UserInputService.MouseIconEnabled = savedMouseIconEnabled
		savedMouseIconEnabled = nil
	end
end

function GalaxyMapController.Toggle()
	if isOpen then
		GalaxyMapController.Close()
	else
		GalaxyMapController.Open()
	end
end

function GalaxyMapController.IsOpen(): boolean
	return isOpen
end

function GalaxyMapController.RebuildForNewSystem()
	GalaxyGenerator.ClearCache()
	galaxyData = GalaxyGenerator.GetGalaxy(planetRegistry)
	lastHeroQueryPos = Vector3.new(1e9, 1e9, 1e9)
	if isOpen and galaxyData then
		selectStar(galaxyData.CurrentIndex, false)
	end
end

function GalaxyMapController.Init(deps: {
	PlanetRegistry: any,
	AudioController: any?,
	LoadingController: any?,
	TestingModeController: any?,
})
	if isInitialized then
		return
	end
	isInitialized = true
	planetRegistry = deps.PlanetRegistry
	audioController = deps.AudioController
	loadingController = deps.LoadingController
	testingModeController = deps.TestingModeController

	buildUI()

	hudVisibilityConn = RunService.Heartbeat:Connect(function()
		if not hudButton then
			return
		end
		local loading = loadingController and loadingController.IsActive and loadingController.IsActive()
		local testing = testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode()
		hudButton.Visible = (not isOpen) and (not loading) and (not testing)
	end)
end

return GalaxyMapController

