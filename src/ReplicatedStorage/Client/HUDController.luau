--!strict
-- HUDController.luau
-- Realistic Space Exploration & Flight HUD:
--   * Explorer Bar with Host Star Spectral Class/Temperature badge & Reference Frame readout
--   * Upgraded Flight Telemetry (Velocity, Altitude, State, Landing Gear [G], Hull Heat Gauge, Orbital Frame)
--   * Live Solar System Viewport Waypoints & Compact Orbital Mini-Radar tracking moving bodies
--   * Upgraded Analysis Visor TargetCard with multi-line astrophysical scan data
--   * Context-aware IAS InputActionLabel Hint Bars (OnFoot, Visor, Starship)

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")

local HUDController = {}
local LocalPlayer = Players.LocalPlayer

local COLOR_BG = Color3.fromRGB(10, 14, 24)
local COLOR_BG_ALT = Color3.fromRGB(16, 22, 36)
local COLOR_ACCENT = Color3.fromRGB(72, 214, 255)
local COLOR_GOLD = Color3.fromRGB(255, 206, 92)
local COLOR_TEXT = Color3.fromRGB(238, 244, 255)
local COLOR_MUTED = Color3.fromRGB(152, 168, 196)
local COLOR_PULSE = Color3.fromRGB(255, 148, 66)
local COLOR_SUCCESS = Color3.fromRGB(88, 232, 164)
local COLOR_DANGER = Color3.fromRGB(255, 84, 72)

-- Dependencies
local planetRegistry: any = nil
local referenceFrameController: any = nil

-- Core HUD refs
local screenGui: ScreenGui? = nil
local locationTitleLabel: TextLabel? = nil
local locationSubLabel: TextLabel? = nil
local locationAccentBar: Frame? = nil
local unitsValueLabel: TextLabel? = nil
local discoveriesValueLabel: TextLabel? = nil

-- Host Star & Reference Frame strip (optional F3 telemetry overlay, hidden by default)
local starStripFrame: Frame? = nil
local starDot: Frame? = nil
local starBadgeLabel: TextLabel? = nil
local frameBadgeLabel: TextLabel? = nil
local showTelemetryStrip = false

-- Banner & Toasts
local bannerFrame: Frame? = nil
local bannerHeaderLabel: TextLabel? = nil
local bannerTitleLabel: TextLabel? = nil
local bannerLine: Frame? = nil
local bannerToken = 0
local toastContainer: Frame? = nil

-- Flight Telemetry
local flightPanel: Frame? = nil
local speedValueLabel: TextLabel? = nil
local altitudeValueLabel: TextLabel? = nil
local shipStateLabel: TextLabel? = nil
local shipStateStroke: UIStroke? = nil
local landingStatusLabel: TextLabel? = nil
local gearStatusLabel: TextLabel? = nil
local gearStatusStroke: UIStroke? = nil
local flightFrameLabel: TextLabel? = nil
local heatContainer: Frame? = nil
local heatFill: Frame? = nil
local heatValueLabel: TextLabel? = nil

-- Reticle, Vignette, Streaming
local streamingPill: Frame? = nil
local streamingLabel: TextLabel? = nil
local reticleContainer: Frame? = nil
local reticlePip: Frame? = nil
local pulseVignette: Frame? = nil

-- Analysis Visor
local visorOverlay: Frame? = nil
local visorTargetFrame: Frame? = nil
local visorTargetName: TextLabel? = nil
local visorTargetMeta: TextLabel? = nil
local visorDetail1: TextLabel? = nil
local visorDetail2: TextLabel? = nil
local visorProgressTrack: Frame? = nil
local visorProgressFill: Frame? = nil
local visorProgressPct: TextLabel? = nil

-- Hint Bars
local hintsOnFoot: Frame? = nil
local hintsVisor: Frame? = nil
local hintsStarship: Frame? = nil

-- Live Solar System Waypoints & Mini-Radar
local waypointLayer: Frame? = nil
local radarPanel: Frame? = nil
local radarScope: Frame? = nil
local radarTitleLabel: TextLabel? = nil
local radarShipDot: Frame? = nil

type WaypointEntry = {
	Id: string,
	IsStar: boolean,
	Frame: Frame,
	Diamond: Frame,
	NameLabel: TextLabel,
	DistLabel: TextLabel,
}
type RadarDotEntry = {
	Id: string,
	IsStar: boolean,
	Dot: Frame,
	BaseSize: number,
}

local waypointEntries: { WaypointEntry } = {}
local radarDots: { RadarDotEntry } = {}

local isPilotingState = false
local isVisorState = false
local hudVisibleState = true
local lastStarRefresh = 0
local lastExtraFrameName: string? = nil
local lastExtraOrbitalSpeed: number? = nil

local profileState = {
	Units = 500,
	DiscoveredPlanets = {} :: { [string]: boolean },
	DiscoveredPOIs = {} :: { [string]: boolean },
}

local function addCorner(parent: GuiObject, radius: number)
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, radius)
	corner.Parent = parent
end

local function addStroke(parent: GuiObject, color: Color3, transparency: number, thickness: number?): UIStroke
	local stroke = Instance.new("UIStroke")
	stroke.Color = color
	stroke.Transparency = transparency
	stroke.Thickness = thickness or 1
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Parent = parent
	return stroke
end

local function countMapEntries(tbl: any): number
	if type(tbl) ~= "table" then return 0 end
	local count = 0
	for _, v in tbl do
		if v then count += 1 end
	end
	return count
end

local function formatDistance(dist: number): string
	if dist >= 10000 then
		return string.format("%.1fk u", dist / 1000)
	elseif dist >= 1000 then
		return string.format("%.2fk u", dist / 1000)
	end
	return string.format("%d u", math.floor(dist + 0.5))
end

local function formatTempK(tempK: number): string
	local rounded = math.floor(tempK + 0.5)
	local s = tostring(rounded)
	if #s > 3 then
		return string.sub(s, 1, #s - 3) .. "," .. string.sub(s, #s - 2) .. " K"
	end
	return s .. " K"
end

local function refreshHintsVisibility()
	if hintsOnFoot then hintsOnFoot.Visible = (not isPilotingState) and (not isVisorState) end
	if hintsVisor then hintsVisor.Visible = (not isPilotingState) and isVisorState end
	if hintsStarship then hintsStarship.Visible = isPilotingState end
end

local KEY_DISPLAY_OVERRIDES: { [string]: string } = {
	MouseLeftButton = "LMB",
	MouseRightButton = "RMB",
	MouseMiddleButton = "MMB",
	LeftShift = "SHIFT",
	RightShift = "SHIFT",
	Space = "SPACE",
	ButtonA = "A",
	ButtonB = "B",
	ButtonX = "X",
	ButtonY = "Y",
	ButtonL1 = "LB",
	ButtonR1 = "RB",
	ButtonL2 = "LT",
	ButtonR2 = "RT",
	DPadDown = "D-DOWN",
	DPadUp = "D-UP",
	DPadLeft = "D-LEFT",
	DPadRight = "D-RIGHT",
}

local function formatBindingText(binding: InputBinding?): string
	if not binding then
		return ""
	end
	if type(binding.DisplayName) == "string" and binding.DisplayName ~= "" then
		return binding.DisplayName
	end
	if binding.KeyCode ~= Enum.KeyCode.None then
		local name = binding.KeyCode.Name
		return KEY_DISPLAY_OVERRIDES[name] or name
	end
	if binding.Up ~= Enum.KeyCode.None and binding.Down ~= Enum.KeyCode.None then
		local u = KEY_DISPLAY_OVERRIDES[binding.Up.Name] or binding.Up.Name
		local d = KEY_DISPLAY_OVERRIDES[binding.Down.Name] or binding.Down.Name
		return u .. "/" .. d
	end
	return ""
end

local function resolveActionDisplayText(action: InputAction?, fallbackKey: string?): string
	if not action then
		return fallbackKey or "?"
	end
	local pb = action.PreferredBinding
	local txt = formatBindingText(pb)
	if txt ~= "" then
		return txt
	end
	for _, child in action:GetChildren() do
		if child:IsA("InputBinding") then
			local fallbackTxt = formatBindingText(child)
			if fallbackTxt ~= "" then
				return fallbackTxt
			end
		end
	end
	return fallbackKey or action.Name
end

local function createHintChip(parent: Instance, action: InputAction?, labelText: string, layoutOrder: number, fallbackKey: string?)
	local chip = Instance.new("Frame")
	chip.Name = "Hint_" .. labelText
	chip.AutomaticSize = Enum.AutomaticSize.X
	chip.Size = UDim2.fromOffset(0, 26)
	chip.BackgroundColor3 = COLOR_BG
	chip.BackgroundTransparency = 0.52
	chip.LayoutOrder = layoutOrder
	chip.Parent = parent
	addCorner(chip, 13)
	addStroke(chip, COLOR_TEXT, 0.88, 1)

	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 6)
	pad.PaddingRight = UDim.new(0, 10)
	pad.Parent = chip

	local layout = Instance.new("UIListLayout")
	layout.FillDirection = Enum.FillDirection.Horizontal
	layout.VerticalAlignment = Enum.VerticalAlignment.Center
	layout.Padding = UDim.new(0, 6)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Parent = chip

	local badge = Instance.new("Frame")
	badge.Name = "KeyBadge"
	badge.Size = UDim2.fromOffset(20, 18)
	badge.AutomaticSize = Enum.AutomaticSize.X
	badge.BackgroundColor3 = COLOR_TEXT
	badge.BackgroundTransparency = 0.88
	badge.LayoutOrder = 1
	badge.Parent = chip
	addCorner(badge, 9)

	local badgePad = Instance.new("UIPadding")
	badgePad.PaddingLeft = UDim.new(0, 6)
	badgePad.PaddingRight = UDim.new(0, 6)
	badgePad.Parent = badge

	local actionLabel: any = nil
	if action then
		local ok, lbl = pcall(function()
			local inst = Instance.new("InputActionLabel")
			inst.Name = "ActionGlyph"
			inst.Size = UDim2.fromScale(1, 1)
			inst.BackgroundTransparency = 1
			inst.TextColor3 = COLOR_ACCENT
			inst.TextSize = 12
			inst.FontFace = Font.fromEnum(Enum.Font.GothamBold)
			inst.TextXAlignment = Enum.TextXAlignment.Center
			inst.TextYAlignment = Enum.TextYAlignment.Center
			inst.ImageColor3 = COLOR_ACCENT
			inst.InputAction = action
			inst.Parent = badge
			return inst
		end)
		if ok and lbl then
			actionLabel = lbl
		end
	end

	local keyText = Instance.new("TextLabel")
	keyText.Name = "KeyText"
	keyText.Size = UDim2.fromOffset(16, 20)
	keyText.AutomaticSize = Enum.AutomaticSize.X
	keyText.BackgroundTransparency = 1
	keyText.Text = resolveActionDisplayText(action, fallbackKey)
	keyText.TextColor3 = COLOR_ACCENT
	keyText.TextSize = 12
	keyText.Font = Enum.Font.GothamBold
	keyText.TextXAlignment = Enum.TextXAlignment.Center
	keyText.TextYAlignment = Enum.TextYAlignment.Center
	keyText.Parent = badge

	local function syncBadgeDisplay()
		local hasNative = false
		if actionLabel then
			local rt = actionLabel.ResolvedText
			local ri = actionLabel.ResolvedImageContent
			local hasText = type(rt) == "string" and rt ~= ""
			local hasImg = ri ~= nil and tostring(ri) ~= "Content{SourceType=None}" and tostring(ri) ~= ""
			hasNative = hasText or hasImg
			actionLabel.Visible = hasNative
		end
		keyText.Visible = not hasNative
		if not hasNative then
			keyText.Text = resolveActionDisplayText(action, fallbackKey)
		end
	end

	syncBadgeDisplay()
	if action then
		action:GetPropertyChangedSignal("PreferredBinding"):Connect(syncBadgeDisplay)
	end
	if actionLabel then
		pcall(function()
			actionLabel:GetPropertyChangedSignal("ResolvedText"):Connect(syncBadgeDisplay)
		end)
		pcall(function()
			actionLabel:GetPropertyChangedSignal("ResolvedImageContent"):Connect(syncBadgeDisplay)
		end)
	end

	local desc = Instance.new("TextLabel")
	desc.Name = "Label"
	desc.AutomaticSize = Enum.AutomaticSize.X
	desc.Size = UDim2.fromOffset(0, 18)
	desc.BackgroundTransparency = 1
	desc.Text = labelText
	desc.TextColor3 = COLOR_MUTED
	desc.TextSize = 11
	desc.Font = Enum.Font.GothamMedium
	desc.LayoutOrder = 2
	desc.Parent = chip
end

local function createHintBar(parent: Instance, name: string): Frame
	local bar = Instance.new("Frame")
	bar.Name = name
	bar.AnchorPoint = Vector2.new(0.5, 1)
	bar.Position = UDim2.new(0.5, 0, 1, -14)
	bar.Size = UDim2.fromOffset(0, 34)
	bar.AutomaticSize = Enum.AutomaticSize.X
	bar.BackgroundTransparency = 1
	bar.Visible = false
	bar.Parent = parent

	local layout = Instance.new("UIListLayout")
	layout.FillDirection = Enum.FillDirection.Horizontal
	layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	layout.VerticalAlignment = Enum.VerticalAlignment.Center
	layout.Padding = UDim.new(0, 7)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Parent = bar
	return bar
end

local function getBodyAccentColor(body: any, isStar: boolean): Color3
	if isStar then
		return (body and body.ColorRGB) or COLOR_GOLD
	end
	if body.IsStation or body.Kind == "Station" then
		return COLOR_ACCENT
	end
	if body.Kind == "Moon" then
		return Color3.fromRGB(196, 212, 232)
	end
	return body.BiomeColor or COLOR_ACCENT
end

local function rebuildSystemMarkers()
	if waypointLayer then
		waypointLayer:ClearAllChildren()
	end
	table.clear(waypointEntries)

	if radarScope then
		for _, child in ipairs(radarScope:GetChildren()) do
			if child.Name == "BodyDot" then
				child:Destroy()
			end
		end
	end
	table.clear(radarDots)

	if not planetRegistry then
		return
	end

	local function addBodyMarker(id: string, displayName: string, accent: Color3, isStar: boolean, kind: string)
		if waypointLayer then
			local wp = Instance.new("Frame")
			wp.Name = "WP_" .. id
			wp.AnchorPoint = Vector2.new(0.5, 0.5)
			wp.Size = UDim2.fromOffset(110, 34)
			wp.BackgroundTransparency = 1
			wp.Visible = false
			wp.Parent = waypointLayer

			local sz = if isStar then 10 elseif kind == "Planet" then 8 elseif kind == "Station" then 7 else 6
			local diamond = Instance.new("Frame")
			diamond.Name = "Marker"
			diamond.AnchorPoint = Vector2.new(0.5, 0.5)
			diamond.Position = UDim2.new(0.5, 0, 0, 7)
			diamond.Size = UDim2.fromOffset(sz, sz)
			diamond.Rotation = if kind == "Station" or isStar then 45 else 0
			diamond.BackgroundColor3 = accent
			diamond.BackgroundTransparency = if isStar then 0.05 else 0.15
			diamond.BorderSizePixel = 0
			diamond.Parent = wp
			if kind ~= "Station" and not isStar then
				addCorner(diamond, sz)
			end
			addStroke(diamond, Color3.new(1, 1, 1), 0.45, 1)

			local nLbl = Instance.new("TextLabel")
			nLbl.Name = "NameLabel"
			nLbl.Position = UDim2.fromOffset(0, 14)
			nLbl.Size = UDim2.new(1, 0, 0, 11)
			nLbl.BackgroundTransparency = 1
			nLbl.Text = string.upper(displayName)
			nLbl.TextColor3 = accent
			nLbl.TextStrokeTransparency = 0.45
			nLbl.TextSize = if kind == "Moon" then 9 else 10
			nLbl.Font = Enum.Font.GothamBold
			nLbl.TextXAlignment = Enum.TextXAlignment.Center
			nLbl.Parent = wp

			local dLbl = Instance.new("TextLabel")
			dLbl.Name = "DistLabel"
			dLbl.Position = UDim2.fromOffset(0, 24)
			dLbl.Size = UDim2.new(1, 0, 0, 10)
			dLbl.BackgroundTransparency = 1
			dLbl.Text = ""
			dLbl.TextColor3 = COLOR_MUTED
			dLbl.TextStrokeTransparency = 0.5
			dLbl.TextSize = 9
			dLbl.Font = Enum.Font.Code
			dLbl.TextXAlignment = Enum.TextXAlignment.Center
			dLbl.Parent = wp

			table.insert(waypointEntries, {
				Id = id,
				IsStar = isStar,
				Frame = wp,
				Diamond = diamond,
				NameLabel = nLbl,
				DistLabel = dLbl,
			})
		end

		if radarScope then
			local dotSz = if isStar then 10 elseif kind == "Planet" then 6 elseif kind == "Station" then 5 else 4
			local dot = Instance.new("Frame")
			dot.Name = "BodyDot"
			dot.AnchorPoint = Vector2.new(0.5, 0.5)
			dot.Position = UDim2.fromScale(0.5, 0.5)
			dot.Size = UDim2.fromOffset(dotSz, dotSz)
			dot.BackgroundColor3 = accent
			dot.BorderSizePixel = 0
			dot.ZIndex = if isStar then 4 elseif kind == "Planet" then 3 else 2
			dot.Parent = radarScope
			addCorner(dot, dotSz)

			table.insert(radarDots, {
				Id = id,
				IsStar = isStar,
				Dot = dot,
				BaseSize = dotSz,
			})
		end
	end

	local star = planetRegistry.Star
	if star then
		addBodyMarker(star.Id or "solaris_prime", star.Name or "SOLARIS", getBodyAccentColor(star, true), true, "Star")
	end

	local bodies = planetRegistry.Bodies or planetRegistry.Planets or {}
	local order = planetRegistry.Order
	if type(order) == "table" then
		for _, id in ipairs(order) do
			local b = bodies[id]
			if type(b) == "table" and b.Kind ~= "Star" then
				local kind = b.Kind or (if b.IsStation then "Station" else "Planet")
				addBodyMarker(id, b.Name or id, getBodyAccentColor(b, false), false, kind)
			end
		end
	else
		for id, b in pairs(bodies) do
			if type(b) == "table" and b.Kind ~= "Star" then
				local kind = b.Kind or (if b.IsStation then "Station" else "Planet")
				addBodyMarker(id, b.Name or id, getBodyAccentColor(b, false), false, kind)
			end
		end
	end
end

local function refreshStarAndFrameHeader()
	if not planetRegistry then
		return
	end
	local star = planetRegistry.Star
	if star and starBadgeLabel then
		local cls = star.Classification or (star.SpectralClass or "G")
		local name = string.upper(star.Name or "SOLARIS PRIME")
		local tempStr = formatTempK(star.TemperatureK or 5778)
		starBadgeLabel.Text = string.format("%s  •  %s  •  %s", name, cls, tempStr)
		local sCol = star.ColorRGB or COLOR_GOLD
		if starDot then
			starDot.BackgroundColor3 = sCol
		end
	end

	local frameName = lastExtraFrameName
	local orbSpeed = lastExtraOrbitalSpeed
	if referenceFrameController then
		local activeBody = referenceFrameController.GetActiveBody and referenceFrameController.GetActiveBody()
		if activeBody then
			frameName = activeBody.Name or activeBody.Id
			local vel = referenceFrameController.GetOrbitalVelocity and referenceFrameController.GetOrbitalVelocity()
			if typeof(vel) == "Vector3" then
				orbSpeed = vel.Magnitude
			elseif typeof(activeBody.Velocity) == "Vector3" then
				orbSpeed = activeBody.Velocity.Magnitude
			end
		elseif not frameName then
			frameName = "HELIOCENTRIC"
			orbSpeed = 0
		end
	end

	if frameBadgeLabel then
		if frameName and frameName ~= "HELIOCENTRIC" then
			frameBadgeLabel.Text = string.format("REF: %s  •  ORB %d u/s", string.upper(frameName), math.floor((orbSpeed or 0) + 0.5))
		else
			frameBadgeLabel.Text = "REF: DEEP SPACE  •  HELIOCENTRIC"
		end
	end
end

local function updateWaypointsAndRadar()
	if not hudVisibleState or not planetRegistry then
		return
	end
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local camPos = cam.CFrame.Position
	local bodies = planetRegistry.Bodies or planetRegistry.Planets or {}
	local star = planetRegistry.Star

	-- Show 3D viewport waypoints when piloting or in deep space; hide in visor or when too close to a body
	local showWaypoints = isPilotingState and not isVisorState
	if not showWaypoints and referenceFrameController and referenceFrameController.GetActiveBody then
		local ab = referenceFrameController.GetActiveBody()
		if ab == nil then
			showWaypoints = not isVisorState
		end
	end

	if waypointLayer then
		waypointLayer.Visible = showWaypoints
	end

	if showWaypoints then
		local vpSize = cam.ViewportSize
		for _, entry in ipairs(waypointEntries) do
			local targetPos: Vector3? = nil
			local targetRadius = 200
			local kind = "Planet"
			if entry.IsStar and star then
				targetPos = star.Center or Vector3.zero
				targetRadius = star.RadiusStuds or 5500
				kind = "Star"
			else
				local b = bodies[entry.Id]
				if b and typeof(b.Center) == "Vector3" then
					targetPos = b.Center
					targetRadius = b.Radius or 500
					kind = b.Kind or (if b.IsStation then "Station" else "Planet")
				end
			end

			if targetPos then
				local dist = (targetPos - camPos).Magnitude
				-- Hide body we are currently inside/on top of, and distant moons to prevent clutter
				local tooClose = (not entry.IsStar) and (dist < targetRadius * 1.45)
				local moonTooFar = (kind == "Moon") and (dist > 18000)
				if tooClose or moonTooFar then
					entry.Frame.Visible = false
				else
					local screenPt, onScreen = cam:WorldToViewportPoint(targetPos)
					if onScreen and screenPt.Z > 0 and screenPt.X >= 24 and screenPt.X <= vpSize.X - 24 and screenPt.Y >= 86 and screenPt.Y <= vpSize.Y - 120 then
						entry.Frame.Visible = true
						entry.Frame.Position = UDim2.fromOffset(screenPt.X, screenPt.Y)
						entry.DistLabel.Text = formatDistance(dist)
					else
						entry.Frame.Visible = false
					end
				end
			else
				entry.Frame.Visible = false
			end
		end
	end

	-- Update compact Orbital Mini-Radar when piloting
	if radarPanel then
		radarPanel.Visible = isPilotingState and not isVisorState
	end
	if isPilotingState and radarScope then
		local maxOrbitR = 98000
		local scopeHalf = 58
		local starCenter = (star and star.Center) or Vector3.zero

		for _, rd in ipairs(radarDots) do
			if rd.IsStar then
				rd.Dot.Visible = true
				rd.Dot.Position = UDim2.fromScale(0.5, 0.5)
			else
				local b = bodies[rd.Id]
				if b and typeof(b.Center) == "Vector3" then
					local rel = b.Center - starCenter
					local kind = b.Kind or (if b.IsStation then "Station" else "Planet")
					if kind == "Moon" or kind == "Station" then
						-- Show moons/station when within 16,000u of player
						rd.Dot.Visible = (b.Center - camPos).Magnitude < 16000
					else
						rd.Dot.Visible = true
					end
					if rd.Dot.Visible then
						local nx = math.clamp(rel.X / maxOrbitR, -0.96, 0.96)
						local nz = math.clamp(rel.Z / maxOrbitR, -0.96, 0.96)
						rd.Dot.Position = UDim2.new(0.5, nx * scopeHalf, 0.5, nz * scopeHalf)
					end
				else
					rd.Dot.Visible = false
				end
			end
		end

		if radarShipDot then
			local relShip = camPos - starCenter
			local sx = math.clamp(relShip.X / maxOrbitR, -0.96, 0.96)
			local sz = math.clamp(relShip.Z / maxOrbitR, -0.96, 0.96)
			radarShipDot.Position = UDim2.new(0.5, sx * scopeHalf, 0.5, sz * scopeHalf)
		end

		if radarTitleLabel and star then
			radarTitleLabel.Text = string.format("SYS RADAR  •  %s", star.Classification or "G2V")
		end
	end
end

local function buildUI(inputsFolder: Instance?)
	local playerGui = LocalPlayer:WaitForChild("PlayerGui")
	local existing = playerGui:FindFirstChild("SpaceHUD")
	if existing then existing:Destroy() end

	local gui = Instance.new("ScreenGui")
	gui.Name = "SpaceHUD"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.DisplayOrder = 10
	gui.Parent = playerGui
	screenGui = gui

	-- 0. Live Solar System 3D Waypoint Layer (behind main HUD chrome)
	local wpLayer = Instance.new("Frame")
	wpLayer.Name = "SolarWaypoints"
	wpLayer.Size = UDim2.fromScale(1, 1)
	wpLayer.BackgroundTransparency = 1
	wpLayer.Visible = false
	wpLayer.ZIndex = 1
	wpLayer.Parent = gui
	waypointLayer = wpLayer

	-- 1. Top-Left Minimal Location Plate (clean, airy, zero debug clutter)
	local topBar = Instance.new("Frame")
	topBar.Name = "ExplorerBar"
	topBar.AnchorPoint = Vector2.new(0, 0)
	topBar.Position = UDim2.new(0, 22, 0, 18)
	topBar.Size = UDim2.fromOffset(252, 46)
	topBar.BackgroundColor3 = COLOR_BG
	topBar.BackgroundTransparency = 0.46
	topBar.ZIndex = 5
	topBar.Parent = gui
	addCorner(topBar, 10)
	addStroke(topBar, COLOR_TEXT, 0.88, 1)

	local accentBar = Instance.new("Frame")
	accentBar.Name = "AccentLine"
	accentBar.Position = UDim2.new(0, 12, 0, 10)
	accentBar.Size = UDim2.fromOffset(3, 26)
	accentBar.BackgroundColor3 = COLOR_ACCENT
	accentBar.BorderSizePixel = 0
	accentBar.Parent = topBar
	addCorner(accentBar, 2)
	locationAccentBar = accentBar

	local locTitle = Instance.new("TextLabel")
	locTitle.Name = "LocationName"
	locTitle.Position = UDim2.fromOffset(24, 6)
	locTitle.Size = UDim2.fromOffset(216, 20)
	locTitle.BackgroundTransparency = 1
	locTitle.Text = "VERDANT PRIME"
	locTitle.TextColor3 = COLOR_TEXT
	locTitle.TextSize = 15
	locTitle.Font = Enum.Font.GothamBold
	locTitle.TextXAlignment = Enum.TextXAlignment.Left
	locTitle.TextTruncate = Enum.TextTruncate.AtEnd
	locTitle.Parent = topBar
	locationTitleLabel = locTitle

	local locSub = Instance.new("TextLabel")
	locSub.Name = "LocationSub"
	locSub.Position = UDim2.fromOffset(24, 26)
	locSub.Size = UDim2.fromOffset(216, 14)
	locSub.BackgroundTransparency = 1
	locSub.Text = "TERRESTRIAL SURFACE"
	locSub.TextColor3 = COLOR_MUTED
	locSub.TextSize = 10
	locSub.Font = Enum.Font.GothamMedium
	locSub.TextXAlignment = Enum.TextXAlignment.Left
	locSub.TextTruncate = Enum.TextTruncate.AtEnd
	locSub.Parent = topBar
	locationSubLabel = locSub

	-- 1A. Top-Right Compact Explorer Status Pill (tucked neatly left of subtle F2 icon)
	local statusPill = Instance.new("Frame")
	statusPill.Name = "ExplorerStatusPill"
	statusPill.AnchorPoint = Vector2.new(1, 0)
	statusPill.Position = UDim2.new(1, -62, 0, 18)
	statusPill.Size = UDim2.fromOffset(196, 34)
	statusPill.BackgroundColor3 = COLOR_BG
	statusPill.BackgroundTransparency = 0.46
	statusPill.ZIndex = 5
	statusPill.Parent = gui
	addCorner(statusPill, 10)
	addStroke(statusPill, COLOR_TEXT, 0.88, 1)

	local unitsLbl = Instance.new("TextLabel")
	unitsLbl.Name = "UnitsValue"
	unitsLbl.Position = UDim2.fromOffset(12, 0)
	unitsLbl.Size = UDim2.fromOffset(82, 34)
	unitsLbl.BackgroundTransparency = 1
	unitsLbl.Text = "500 u"
	unitsLbl.TextColor3 = COLOR_GOLD
	unitsLbl.TextSize = 13
	unitsLbl.Font = Enum.Font.GothamBold
	unitsLbl.TextXAlignment = Enum.TextXAlignment.Left
	unitsLbl.Parent = statusPill
	unitsValueLabel = unitsLbl

	local statusDiv = Instance.new("Frame")
	statusDiv.AnchorPoint = Vector2.new(0.5, 0.5)
	statusDiv.Position = UDim2.new(0.5, 2, 0.5, 0)
	statusDiv.Size = UDim2.fromOffset(1, 16)
	statusDiv.BackgroundColor3 = COLOR_TEXT
	statusDiv.BackgroundTransparency = 0.85
	statusDiv.BorderSizePixel = 0
	statusDiv.Parent = statusPill

	local discLbl = Instance.new("TextLabel")
	discLbl.Name = "DiscoveriesValue"
	discLbl.AnchorPoint = Vector2.new(1, 0)
	discLbl.Position = UDim2.new(1, -12, 0, 0)
	discLbl.Size = UDim2.fromOffset(84, 34)
	discLbl.BackgroundTransparency = 1
	discLbl.Text = "0 SCANS"
	discLbl.TextColor3 = COLOR_ACCENT
	discLbl.TextSize = 12
	discLbl.Font = Enum.Font.GothamBold
	discLbl.TextXAlignment = Enum.TextXAlignment.Right
	discLbl.Parent = statusPill
	discoveriesValueLabel = discLbl

	-- 1B. Optional Telemetry Sub-Strip (hidden by default; toggle with F3)
	local starStrip = Instance.new("Frame")
	starStrip.Name = "StarTelemetryStrip"
	starStrip.AnchorPoint = Vector2.new(0.5, 0)
	starStrip.Position = UDim2.new(0.5, 0, 0, 18)
	starStrip.Size = UDim2.fromOffset(440, 26)
	starStrip.BackgroundColor3 = COLOR_BG
	starStrip.BackgroundTransparency = 0.42
	starStrip.Visible = showTelemetryStrip
	starStrip.ZIndex = 5
	starStrip.Parent = gui
	addCorner(starStrip, 8)
	addStroke(starStrip, COLOR_TEXT, 0.86, 1)
	starStripFrame = starStrip

	local sDot = Instance.new("Frame")
	sDot.Name = "StarColorDot"
	sDot.AnchorPoint = Vector2.new(0, 0.5)
	sDot.Position = UDim2.new(0, 10, 0.5, 0)
	sDot.Size = UDim2.fromOffset(8, 8)
	sDot.BackgroundColor3 = COLOR_GOLD
	sDot.BorderSizePixel = 0
	sDot.Parent = starStrip
	addCorner(sDot, 4)
	starDot = sDot

	local sBadge = Instance.new("TextLabel")
	sBadge.Name = "StarBadge"
	sBadge.Position = UDim2.fromOffset(24, 0)
	sBadge.Size = UDim2.fromOffset(250, 24)
	sBadge.BackgroundTransparency = 1
	sBadge.Text = "SOLARIS PRIME  •  G2V  •  5,780 K"
	sBadge.TextColor3 = COLOR_TEXT
	sBadge.TextSize = 10
	sBadge.Font = Enum.Font.GothamBold
	sBadge.TextXAlignment = Enum.TextXAlignment.Left
	sBadge.TextTruncate = Enum.TextTruncate.AtEnd
	sBadge.Parent = starStrip
	starBadgeLabel = sBadge

	local fBadge = Instance.new("TextLabel")
	fBadge.Name = "FrameBadge"
	fBadge.AnchorPoint = Vector2.new(1, 0)
	fBadge.Position = UDim2.new(1, -12, 0, 0)
	fBadge.Size = UDim2.fromOffset(265, 24)
	fBadge.BackgroundTransparency = 1
	fBadge.Text = "REF: VERDANT PRIME  •  ORB 86 u/s"
	fBadge.TextColor3 = COLOR_ACCENT
	fBadge.TextSize = 10
	fBadge.Font = Enum.Font.Code
	fBadge.TextXAlignment = Enum.TextXAlignment.Right
	fBadge.TextTruncate = Enum.TextTruncate.AtEnd
	fBadge.Parent = starStrip
	frameBadgeLabel = fBadge

	-- 2. Planet Arrival Banner
	local banner = Instance.new("Frame")
	banner.Name = "PlanetBanner"
	banner.AnchorPoint = Vector2.new(0.5, 0)
	banner.Position = UDim2.new(0.5, 0, 0, 104)
	banner.Size = UDim2.fromOffset(440, 74)
	banner.BackgroundColor3 = COLOR_BG
	banner.BackgroundTransparency = 1
	banner.Visible = false
	banner.ZIndex = 6
	banner.Parent = gui
	addCorner(banner, 10)
	bannerFrame = banner

	local bHeader = Instance.new("TextLabel")
	bHeader.Name = "Header"
	bHeader.Position = UDim2.fromOffset(0, 8)
	bHeader.Size = UDim2.new(1, 0, 0, 18)
	bHeader.BackgroundTransparency = 1
	bHeader.Text = "ENTERING ATMOSPHERE"
	bHeader.TextColor3 = COLOR_ACCENT
	bHeader.TextTransparency = 1
	bHeader.TextSize = 12
	bHeader.Font = Enum.Font.GothamBold
	bHeader.Parent = banner
	bannerHeaderLabel = bHeader

	local bTitle = Instance.new("TextLabel")
	bTitle.Name = "Title"
	bTitle.Position = UDim2.fromOffset(0, 26)
	bTitle.Size = UDim2.new(1, 0, 0, 34)
	bTitle.BackgroundTransparency = 1
	bTitle.Text = "VERDANT PRIME"
	bTitle.TextColor3 = COLOR_TEXT
	bTitle.TextTransparency = 1
	bTitle.TextSize = 26
	bTitle.Font = Enum.Font.GothamBlack
	bTitle.Parent = banner
	bannerTitleLabel = bTitle

	local bLine = Instance.new("Frame")
	bLine.Name = "AccentBar"
	bLine.AnchorPoint = Vector2.new(0.5, 1)
	bLine.Position = UDim2.new(0.5, 0, 1, -4)
	bLine.Size = UDim2.fromOffset(220, 2)
	bLine.BackgroundColor3 = COLOR_ACCENT
	bLine.BackgroundTransparency = 1
	bLine.BorderSizePixel = 0
	bLine.Parent = banner
	bannerLine = bLine

	-- 3. Toast Stack
	local toasts = Instance.new("Frame")
	toasts.Name = "ToastStack"
	toasts.AnchorPoint = Vector2.new(1, 0)
	toasts.Position = UDim2.new(1, -20, 0, 84)
	toasts.Size = UDim2.fromOffset(310, 280)
	toasts.BackgroundTransparency = 1
	toasts.ZIndex = 7
	toasts.Parent = gui
	toastContainer = toasts

	local toastLayout = Instance.new("UIListLayout")
	toastLayout.FillDirection = Enum.FillDirection.Vertical
	toastLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
	toastLayout.VerticalAlignment = Enum.VerticalAlignment.Top
	toastLayout.Padding = UDim.new(0, 8)
	toastLayout.Parent = toasts

	-- 4. Pulse Drive Screen Vignette
	local pVig = Instance.new("Frame")
	pVig.Name = "PulseVignette"
	pVig.Size = UDim2.fromScale(1, 1)
	pVig.BackgroundTransparency = 1
	pVig.Visible = false
	pVig.Parent = gui
	addStroke(pVig, COLOR_PULSE, 0.35, 6)
	pulseVignette = pVig

	-- 5. Sleek Starship Flight Instrument Bar (minimal, airy, context-sensitive)
	local fPanel = Instance.new("Frame")
	fPanel.Name = "FlightTelemetry"
	fPanel.AnchorPoint = Vector2.new(0.5, 1)
	fPanel.Position = UDim2.new(0.5, 0, 1, -50)
	fPanel.Size = UDim2.fromOffset(386, 62)
	fPanel.BackgroundColor3 = COLOR_BG
	fPanel.BackgroundTransparency = 0.42
	fPanel.Visible = false
	fPanel.ZIndex = 5
	fPanel.Parent = gui
	addCorner(fPanel, 12)
	addStroke(fPanel, COLOR_TEXT, 0.86, 1)
	flightPanel = fPanel

	local spdLbl = Instance.new("TextLabel")
	spdLbl.Name = "SpeedValue"
	spdLbl.Position = UDim2.fromOffset(18, 10)
	spdLbl.Size = UDim2.fromOffset(110, 24)
	spdLbl.BackgroundTransparency = 1
	spdLbl.Text = "0 u/s"
	spdLbl.TextColor3 = COLOR_TEXT
	spdLbl.TextSize = 19
	spdLbl.Font = Enum.Font.GothamBold
	spdLbl.TextXAlignment = Enum.TextXAlignment.Left
	spdLbl.Parent = fPanel
	speedValueLabel = spdLbl

	local spdCap = Instance.new("TextLabel")
	spdCap.Position = UDim2.fromOffset(18, 35)
	spdCap.Size = UDim2.fromOffset(110, 14)
	spdCap.BackgroundTransparency = 1
	spdCap.Text = "VELOCITY"
	spdCap.TextColor3 = COLOR_MUTED
	spdCap.TextSize = 9
	spdCap.Font = Enum.Font.GothamMedium
	spdCap.TextXAlignment = Enum.TextXAlignment.Left
	spdCap.Parent = fPanel

	local altLbl = Instance.new("TextLabel")
	altLbl.Name = "AltitudeValue"
	altLbl.AnchorPoint = Vector2.new(1, 0)
	altLbl.Position = UDim2.new(1, -18, 0, 10)
	altLbl.Size = UDim2.fromOffset(110, 24)
	altLbl.BackgroundTransparency = 1
	altLbl.Text = "0 u"
	altLbl.TextColor3 = COLOR_TEXT
	altLbl.TextSize = 19
	altLbl.Font = Enum.Font.GothamBold
	altLbl.TextXAlignment = Enum.TextXAlignment.Right
	altLbl.Parent = fPanel
	altitudeValueLabel = altLbl

	local altCap = Instance.new("TextLabel")
	altCap.AnchorPoint = Vector2.new(1, 0)
	altCap.Position = UDim2.new(1, -18, 0, 35)
	altCap.Size = UDim2.fromOffset(110, 14)
	altCap.BackgroundTransparency = 1
	altCap.Text = "ALTITUDE"
	altCap.TextColor3 = COLOR_MUTED
	altCap.TextSize = 9
	altCap.Font = Enum.Font.GothamMedium
	altCap.TextXAlignment = Enum.TextXAlignment.Right
	altCap.Parent = fPanel

	local stateBadge = Instance.new("TextLabel")
	stateBadge.Name = "ShipStateBadge"
	stateBadge.AnchorPoint = Vector2.new(0.5, 0)
	stateBadge.Position = UDim2.new(0.5, 0, 0, 10)
	stateBadge.Size = UDim2.fromOffset(118, 22)
	stateBadge.BackgroundColor3 = COLOR_BG_ALT
	stateBadge.BackgroundTransparency = 0.45
	stateBadge.Text = "LANDED"
	stateBadge.TextColor3 = COLOR_ACCENT
	stateBadge.TextSize = 11
	stateBadge.Font = Enum.Font.GothamBold
	stateBadge.Parent = fPanel
	addCorner(stateBadge, 11)
	shipStateStroke = addStroke(stateBadge, COLOR_ACCENT, 0.72, 1)
	shipStateLabel = stateBadge

	local landLbl = Instance.new("TextLabel")
	landLbl.Name = "LandingStatus"
	landLbl.AnchorPoint = Vector2.new(0.5, 0)
	landLbl.Position = UDim2.new(0.5, 0, 0, 35)
	landLbl.Size = UDim2.fromOffset(140, 14)
	landLbl.BackgroundTransparency = 1
	landLbl.Text = ""
	landLbl.TextColor3 = COLOR_SUCCESS
	landLbl.TextSize = 9
	landLbl.Font = Enum.Font.GothamMedium
	landLbl.Parent = fPanel
	landingStatusLabel = landLbl

	-- Subtle Gear tag tucked cleanly above-left of flight bar (only when deployed or toggling)
	local gearLbl = Instance.new("TextLabel")
	gearLbl.Name = "GearStatus"
	gearLbl.AnchorPoint = Vector2.new(0.5, 1)
	gearLbl.Position = UDim2.new(0.5, 0, 0, -6)
	gearLbl.Size = UDim2.fromOffset(96, 18)
	gearLbl.BackgroundColor3 = COLOR_BG
	gearLbl.BackgroundTransparency = 0.55
	gearLbl.Text = "GEAR DOWN"
	gearLbl.TextColor3 = COLOR_SUCCESS
	gearLbl.TextSize = 9
	gearLbl.Font = Enum.Font.GothamBold
	gearLbl.Parent = fPanel
	addCorner(gearLbl, 9)
	gearStatusStroke = addStroke(gearLbl, COLOR_SUCCESS, 0.75, 1)
	gearStatusLabel = gearLbl

	-- Context-sensitive Atmospheric Hull Heat Bar (hidden unless hull is actually heating up!)
	local hCont = Instance.new("Frame")
	hCont.Name = "HeatGauge"
	hCont.AnchorPoint = Vector2.new(0.5, 1)
	hCont.Position = UDim2.new(0.5, 0, 0, -28)
	hCont.Size = UDim2.fromOffset(200, 20)
	hCont.BackgroundColor3 = COLOR_BG
	hCont.BackgroundTransparency = 0.32
	hCont.Visible = false
	hCont.Parent = fPanel
	addCorner(hCont, 10)
	addStroke(hCont, COLOR_PULSE, 0.58, 1)
	heatContainer = hCont

	local hTrack = Instance.new("Frame")
	hTrack.Position = UDim2.fromOffset(48, 6)
	hTrack.Size = UDim2.new(1, -90, 0, 8)
	hTrack.BackgroundColor3 = Color3.fromRGB(24, 30, 44)
	hTrack.BorderSizePixel = 0
	hTrack.Parent = hCont
	addCorner(hTrack, 4)

	local hFill = Instance.new("Frame")
	hFill.Name = "HeatFill"
	hFill.Size = UDim2.fromScale(0, 1)
	hFill.BackgroundColor3 = COLOR_ACCENT
	hFill.BorderSizePixel = 0
	hFill.Parent = hTrack
	addCorner(hFill, 4)
	heatFill = hFill

	local hCap = Instance.new("TextLabel")
	hCap.Position = UDim2.fromOffset(10, 0)
	hCap.Size = UDim2.fromOffset(36, 20)
	hCap.BackgroundTransparency = 1
	hCap.Text = "HEAT"
	hCap.TextColor3 = COLOR_PULSE
	hCap.TextSize = 9
	hCap.Font = Enum.Font.GothamBold
	hCap.TextXAlignment = Enum.TextXAlignment.Left
	hCap.Parent = hCont

	local hVal = Instance.new("TextLabel")
	hVal.Name = "HeatValue"
	hVal.AnchorPoint = Vector2.new(1, 0)
	hVal.Position = UDim2.new(1, -8, 0, 0)
	hVal.Size = UDim2.fromOffset(34, 20)
	hVal.BackgroundTransparency = 1
	hVal.Text = "0%"
	hVal.TextColor3 = COLOR_MUTED
	hVal.TextSize = 9
	hVal.Font = Enum.Font.GothamBold
	hVal.TextXAlignment = Enum.TextXAlignment.Right
	hVal.Parent = hCont
	heatValueLabel = hVal

	flightFrameLabel = nil

	-- 5B. Sleek Floating Circular Orbital Scope (bottom-left, visible in flight, zero outer box clutter)
	local rPanel = Instance.new("Frame")
	rPanel.Name = "OrbitalMiniRadar"
	rPanel.AnchorPoint = Vector2.new(0, 1)
	rPanel.Position = UDim2.new(0, 22, 1, -50)
	rPanel.Size = UDim2.fromOffset(124, 124)
	rPanel.BackgroundTransparency = 1
	rPanel.Visible = false
	rPanel.ZIndex = 5
	rPanel.Parent = gui
	radarPanel = rPanel
	radarTitleLabel = nil

	local rScope = Instance.new("Frame")
	rScope.Name = "Scope"
	rScope.AnchorPoint = Vector2.new(0.5, 0.5)
	rScope.Position = UDim2.fromScale(0.5, 0.5)
	rScope.Size = UDim2.fromOffset(122, 122)
	rScope.BackgroundColor3 = Color3.fromRGB(8, 12, 20)
	rScope.BackgroundTransparency = 0.42
	rScope.ClipsDescendants = true
	rScope.Parent = rPanel
	addCorner(rScope, 61)
	addStroke(rScope, COLOR_TEXT, 0.84, 1)
	radarScope = rScope

	-- Subtle orbital range rings inside radar scope
	for _, ratio in ipairs({ 0.36, 0.68 }) do
		local ring = Instance.new("Frame")
		ring.AnchorPoint = Vector2.new(0.5, 0.5)
		ring.Position = UDim2.fromScale(0.5, 0.5)
		ring.Size = UDim2.fromScale(ratio, ratio)
		ring.BackgroundTransparency = 1
		ring.ZIndex = 1
		ring.Parent = rScope
		addCorner(ring, 65)
		addStroke(ring, COLOR_ACCENT, 0.85, 1)
	end

	local shipMarker = Instance.new("Frame")
	shipMarker.Name = "PlayerShipDot"
	shipMarker.AnchorPoint = Vector2.new(0.5, 0.5)
	shipMarker.Position = UDim2.fromScale(0.5, 0.5)
	shipMarker.Size = UDim2.fromOffset(7, 7)
	shipMarker.Rotation = 45
	shipMarker.BackgroundColor3 = COLOR_SUCCESS
	shipMarker.BorderSizePixel = 0
	shipMarker.ZIndex = 5
	shipMarker.Parent = rScope
	addStroke(shipMarker, Color3.new(1, 1, 1), 0.25, 1)
	radarShipDot = shipMarker

	-- 6. Steering Reticle
	local retCont = Instance.new("Frame")
	retCont.Name = "SteeringReticle"
	retCont.AnchorPoint = Vector2.new(0.5, 0.5)
	retCont.Position = UDim2.fromScale(0.5, 0.5)
	retCont.Size = UDim2.fromOffset(160, 160)
	retCont.BackgroundTransparency = 1
	retCont.Visible = false
	retCont.Parent = gui
	reticleContainer = retCont

	local centerRing = Instance.new("Frame")
	centerRing.Name = "CenterRing"
	centerRing.AnchorPoint = Vector2.new(0.5, 0.5)
	centerRing.Position = UDim2.fromScale(0.5, 0.5)
	centerRing.Size = UDim2.fromOffset(36, 36)
	centerRing.BackgroundTransparency = 1
	centerRing.Parent = retCont
	addCorner(centerRing, 18)
	addStroke(centerRing, COLOR_ACCENT, 0.55, 1.5)

	local centerDot = Instance.new("Frame")
	centerDot.AnchorPoint = Vector2.new(0.5, 0.5)
	centerDot.Position = UDim2.fromScale(0.5, 0.5)
	centerDot.Size = UDim2.fromOffset(4, 4)
	centerDot.BackgroundColor3 = COLOR_ACCENT
	centerDot.BackgroundTransparency = 0.3
	centerDot.BorderSizePixel = 0
	centerDot.Parent = retCont
	addCorner(centerDot, 2)

	local pip = Instance.new("Frame")
	pip.Name = "SteerPip"
	pip.AnchorPoint = Vector2.new(0.5, 0.5)
	pip.Position = UDim2.fromScale(0.5, 0.5)
	pip.Size = UDim2.fromOffset(12, 12)
	pip.BackgroundColor3 = COLOR_TEXT
	pip.BackgroundTransparency = 0.15
	pip.BorderSizePixel = 0
	pip.Parent = retCont
	addCorner(pip, 6)
	addStroke(pip, COLOR_ACCENT, 0.2, 1.5)
	reticlePip = pip

	-- 7. Upgraded Analysis Visor Overlay & Astrophysical Target Card
	local visor = Instance.new("Frame")
	visor.Name = "AnalysisVisor"
	visor.Size = UDim2.fromScale(1, 1)
	visor.BackgroundColor3 = Color3.fromRGB(14, 52, 72)
	visor.BackgroundTransparency = 0.85
	visor.Visible = false
	visor.ZIndex = 4
	visor.Parent = gui
	visorOverlay = visor

	local visorRing = Instance.new("Frame")
	visorRing.Name = "VisorReticle"
	visorRing.AnchorPoint = Vector2.new(0.5, 0.5)
	visorRing.Position = UDim2.fromScale(0.5, 0.5)
	visorRing.Size = UDim2.fromOffset(96, 96)
	visorRing.BackgroundTransparency = 1
	visorRing.Parent = visor
	addCorner(visorRing, 48)
	addStroke(visorRing, COLOR_ACCENT, 0.25, 2)

	local visorDot = Instance.new("Frame")
	visorDot.AnchorPoint = Vector2.new(0.5, 0.5)
	visorDot.Position = UDim2.fromScale(0.5, 0.5)
	visorDot.Size = UDim2.fromOffset(6, 6)
	visorDot.BackgroundColor3 = COLOR_ACCENT
	visorDot.BorderSizePixel = 0
	visorDot.Parent = visor
	addCorner(visorDot, 3)

	local vTarget = Instance.new("Frame")
	vTarget.Name = "TargetCard"
	vTarget.AnchorPoint = Vector2.new(0.5, 0)
	vTarget.Position = UDim2.new(0.5, 0, 0.5, 64)
	vTarget.Size = UDim2.fromOffset(360, 124)
	vTarget.BackgroundColor3 = COLOR_BG
	vTarget.BackgroundTransparency = 0.16
	vTarget.Visible = false
	vTarget.Parent = visor
	addCorner(vTarget, 10)
	addStroke(vTarget, COLOR_ACCENT, 0.42, 1.2)
	visorTargetFrame = vTarget

	local vName = Instance.new("TextLabel")
	vName.Name = "TargetName"
	vName.Position = UDim2.fromOffset(14, 8)
	vName.Size = UDim2.new(1, -28, 0, 22)
	vName.BackgroundTransparency = 1
	vName.Text = "ANCIENT MONOLITH"
	vName.TextColor3 = COLOR_TEXT
	vName.TextSize = 15
	vName.Font = Enum.Font.GothamBold
	vName.TextXAlignment = Enum.TextXAlignment.Left
	vName.TextTruncate = Enum.TextTruncate.AtEnd
	vName.Parent = vTarget
	visorTargetName = vName

	local vMeta = Instance.new("TextLabel")
	vMeta.Name = "TargetMeta"
	vMeta.Position = UDim2.fromOffset(14, 30)
	vMeta.Size = UDim2.new(1, -28, 0, 16)
	vMeta.BackgroundTransparency = 1
	vMeta.Text = "RELIC  •  45 u  •  +150 u"
	vMeta.TextColor3 = COLOR_GOLD
	vMeta.TextSize = 11
	vMeta.Font = Enum.Font.GothamBold
	vMeta.TextXAlignment = Enum.TextXAlignment.Left
	vMeta.TextTruncate = Enum.TextTruncate.AtEnd
	vMeta.Parent = vTarget
	visorTargetMeta = vMeta

	local vDet1 = Instance.new("TextLabel")
	vDet1.Name = "DetailLine1"
	vDet1.Position = UDim2.fromOffset(14, 49)
	vDet1.Size = UDim2.new(1, -28, 0, 15)
	vDet1.BackgroundTransparency = 1
	vDet1.Text = ""
	vDet1.TextColor3 = COLOR_TEXT
	vDet1.TextSize = 10
	vDet1.Font = Enum.Font.Code
	vDet1.TextXAlignment = Enum.TextXAlignment.Left
	vDet1.TextTruncate = Enum.TextTruncate.AtEnd
	vDet1.Parent = vTarget
	visorDetail1 = vDet1

	local vDet2 = Instance.new("TextLabel")
	vDet2.Name = "DetailLine2"
	vDet2.Position = UDim2.fromOffset(14, 65)
	vDet2.Size = UDim2.new(1, -28, 0, 15)
	vDet2.BackgroundTransparency = 1
	vDet2.Text = ""
	vDet2.TextColor3 = COLOR_MUTED
	vDet2.TextSize = 10
	vDet2.Font = Enum.Font.Code
	vDet2.TextXAlignment = Enum.TextXAlignment.Left
	vDet2.TextTruncate = Enum.TextTruncate.AtEnd
	vDet2.Parent = vTarget
	visorDetail2 = vDet2

	local progTrack = Instance.new("Frame")
	progTrack.Name = "ProgressTrack"
	progTrack.Position = UDim2.fromOffset(14, 92)
	progTrack.Size = UDim2.new(1, -76, 0, 12)
	progTrack.BackgroundColor3 = COLOR_BG_ALT
	progTrack.BorderSizePixel = 0
	progTrack.Parent = vTarget
	addCorner(progTrack, 6)
	visorProgressTrack = progTrack

	local progFill = Instance.new("Frame")
	progFill.Name = "ProgressFill"
	progFill.Size = UDim2.fromScale(0, 1)
	progFill.BackgroundColor3 = COLOR_ACCENT
	progFill.BorderSizePixel = 0
	progFill.Parent = progTrack
	addCorner(progFill, 6)
	visorProgressFill = progFill

	local progPct = Instance.new("TextLabel")
	progPct.Name = "ProgressPct"
	progPct.AnchorPoint = Vector2.new(1, 0)
	progPct.Position = UDim2.new(1, -14, 0, 88)
	progPct.Size = UDim2.fromOffset(48, 20)
	progPct.BackgroundTransparency = 1
	progPct.Text = "0%"
	progPct.TextColor3 = COLOR_ACCENT
	progPct.TextSize = 12
	progPct.Font = Enum.Font.GothamBold
	progPct.TextXAlignment = Enum.TextXAlignment.Right
	progPct.Parent = vTarget
	visorProgressPct = progPct

	-- 8. Context-Aware IAS Control Legend Bars
	local onFootCtx = inputsFolder and inputsFolder:FindFirstChild("OnFootContext")
	local shipCtx = inputsFolder and inputsFolder:FindFirstChild("StarshipContext")

	local barOnFoot = createHintBar(gui, "HintsOnFoot")
	hintsOnFoot = barOnFoot
	createHintChip(barOnFoot, onFootCtx and onFootCtx:FindFirstChild("Interact") :: InputAction?, "Board", 1, "E")
	-- Only offer "Board" when the player is actually close enough to board their ship.
	task.spawn(function()
		local boardChip = barOnFoot:WaitForChild("Hint_Board", 5)
		local plrs = game:GetService("Players")
		while boardChip and boardChip.Parent do
			local show = false
			local lp = plrs.LocalPlayer
			local char = lp and lp.Character
			local root = char and char:FindFirstChild("HumanoidRootPart")
			local ships = workspace:FindFirstChild("PlayerShips")
			if root and ships then
				for _, sh in ipairs(ships:GetChildren()) do
					if sh:GetAttribute("OwnerUserId") == lp.UserId and (sh:GetAttribute("PilotUserId") or 0) == 0 then
						local okP, piv = pcall(function() return sh:GetPivot().Position end)
						if okP and (piv - root.Position).Magnitude <= 36 then
							show = true
						end
					end
				end
			end
			boardChip.Visible = show
			task.wait(0.3)
		end
	end)
	createHintChip(barOnFoot, onFootCtx and onFootCtx:FindFirstChild("ToggleVisor") :: InputAction?, "Visor", 2, "F")
	createHintChip(barOnFoot, onFootCtx and onFootCtx:FindFirstChild("RecallShip") :: InputAction?, "Recall Ship", 3, "X")

	local barVisor = createHintBar(gui, "HintsVisor")
	hintsVisor = barVisor
	createHintChip(barVisor, onFootCtx and onFootCtx:FindFirstChild("ScanTarget") :: InputAction?, "Hold Scan", 1, "LMB")
	createHintChip(barVisor, onFootCtx and onFootCtx:FindFirstChild("ToggleVisor") :: InputAction?, "Close Visor", 2, "F")

	local barShip = createHintBar(gui, "HintsStarship")
	hintsStarship = barShip
	createHintChip(barShip, shipCtx and shipCtx:FindFirstChild("Throttle") :: InputAction?, "Thrust", 1, "W/S")
	createHintChip(barShip, shipCtx and shipCtx:FindFirstChild("PulseDrive") :: InputAction?, "Pulse", 2, "SHIFT")
	createHintChip(barShip, shipCtx and shipCtx:FindFirstChild("ToggleGear") :: InputAction?, "Gear", 3, "G")
	createHintChip(barShip, shipCtx and shipCtx:FindFirstChild("LandOrTakeoff") :: InputAction?, "Land / Take off", 4, "F")
	createHintChip(barShip, shipCtx and shipCtx:FindFirstChild("OrbitalScan") :: InputAction?, "Scan", 5, "C")
	createHintChip(barShip, shipCtx and shipCtx:FindFirstChild("ToggleCamera") :: InputAction?, "Camera", 6, "V")
	createHintChip(barShip, shipCtx and shipCtx:FindFirstChild("ExitShip") :: InputAction?, "Exit", 7, "E")

	-- 9. Streaming Indicator Pill
	local sPill = Instance.new("Frame")
	sPill.Name = "StreamingIndicator"
	sPill.AnchorPoint = Vector2.new(0, 1)
	sPill.Position = UDim2.new(0, 18, 1, -16)
	sPill.Size = UDim2.fromOffset(186, 26)
	sPill.BackgroundColor3 = COLOR_BG
	sPill.BackgroundTransparency = 0.25
	sPill.Visible = false
	sPill.Parent = gui
	addCorner(sPill, 8)
	addStroke(sPill, COLOR_ACCENT, 0.6, 1)
	streamingPill = sPill

	local sDot2 = Instance.new("Frame")
	sDot2.AnchorPoint = Vector2.new(0, 0.5)
	sDot2.Position = UDim2.new(0, 10, 0.5, 0)
	sDot2.Size = UDim2.fromOffset(7, 7)
	sDot2.BackgroundColor3 = COLOR_ACCENT
	sDot2.BorderSizePixel = 0
	sDot2.Parent = sPill
	addCorner(sDot2, 4)

	local sLbl = Instance.new("TextLabel")
	sLbl.Position = UDim2.fromOffset(24, 0)
	sLbl.Size = UDim2.new(1, -30, 1, 0)
	sLbl.BackgroundTransparency = 1
	sLbl.Text = "STREAMING TOPOGRAPHY"
	sLbl.TextColor3 = COLOR_MUTED
	sLbl.TextSize = 10
	sLbl.Font = Enum.Font.GothamBold
	sLbl.TextXAlignment = Enum.TextXAlignment.Left
	sLbl.Parent = sPill
	streamingLabel = sLbl

	refreshHintsVisibility()
	rebuildSystemMarkers()
	refreshStarAndFrameHeader()
end

function HUDController.Init(deps: { Inputs: Instance?, Remotes: any, PlanetRegistry: any?, ReferenceFrameController: any? })
	planetRegistry = deps.PlanetRegistry
	referenceFrameController = deps.ReferenceFrameController
	buildUI(deps.Inputs)

	local remotes = deps.Remotes
	if remotes and remotes.ProfileSync then
		remotes.ProfileSync.OnClientEvent:Connect(function(payload: any)
			if type(payload) ~= "table" then return end
			HUDController.UpdateProfile(payload)
			if type(payload.Toast) == "table" then
				local t = payload.Toast
				local title = if t.Kind == "FirstDiscovery" then "FIRST DISCOVERY" else (t.Title or "TRANSMISSION")
				local msg = t.Message or string.format("%s discovered %s!", t.DiscovererName or "Explorer", t.TargetName or t.TargetId or "Unknown")
				HUDController.ShowToast(title, msg, if t.Kind == "FirstDiscovery" then COLOR_GOLD else COLOR_ACCENT)
			elseif type(payload.Toast) == "string" and payload.Toast ~= "" then
				HUDController.ShowToast(payload.ToastTitle or "TRANSMISSION", payload.Toast, COLOR_ACCENT)
			end
		end)
	end

	UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
		if gameProcessed then return end
		if input.KeyCode == Enum.KeyCode.F3 then
			showTelemetryStrip = not showTelemetryStrip
			if starStripFrame then
				starStripFrame.Visible = showTelemetryStrip
			end
		end
	end)

	local lightingSvc = game:GetService("Lighting")
	RunService.RenderStepped:Connect(function()
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		updateWaypointsAndRadar()
		local now = os.clock()
		if now - lastStarRefresh >= 0.25 then
			lastStarRefresh = now
			if showTelemetryStrip then
				refreshStarAndFrameHeader()
			end
		end
	end)
end

function HUDController.RebuildForNewSystem()
	rebuildSystemMarkers()
	refreshStarAndFrameHeader()
end

function HUDController.UpdateProfile(data: any)
	if type(data) ~= "table" then return end
	if type(data.Units) == "number" then profileState.Units = data.Units end
	if type(data.DiscoveredPlanets) == "table" then profileState.DiscoveredPlanets = data.DiscoveredPlanets end
	if type(data.DiscoveredPOIs) == "table" then profileState.DiscoveredPOIs = data.DiscoveredPOIs end
	if unitsValueLabel then unitsValueLabel.Text = string.format("%d u", math.floor(profileState.Units)) end
	if discoveriesValueLabel then
		local total = countMapEntries(profileState.DiscoveredPlanets) + countMapEntries(profileState.DiscoveredPOIs)
		discoveriesValueLabel.Text = string.format("%d SCANS", total)
	end
end

function HUDController.IsDiscovered(kind: string, id: string): boolean
	if kind == "POI" then
		return profileState.DiscoveredPOIs[id] == true
	end
	return profileState.DiscoveredPlanets[id] == true or profileState.DiscoveredPOIs[id] == true
end

function HUDController.SetLocation(name: string, subtext: string?, accentColor: Color3?)
	if locationTitleLabel then locationTitleLabel.Text = string.upper(name) end
	if locationSubLabel and subtext then locationSubLabel.Text = string.upper(subtext) end
	if locationAccentBar and accentColor then locationAccentBar.BackgroundColor3 = accentColor end
end

function HUDController.ShowBanner(headerText: string, titleText: string, accentColor: Color3?)
	if not bannerFrame or not bannerHeaderLabel or not bannerTitleLabel or not bannerLine then return end
	bannerToken += 1
	local myToken = bannerToken
	local col = accentColor or COLOR_ACCENT
	bannerHeaderLabel.Text = string.upper(headerText)
	bannerHeaderLabel.TextColor3 = col
	bannerTitleLabel.Text = string.upper(titleText)
	bannerLine.BackgroundColor3 = col
	bannerFrame.Visible = true
	local fadeIn = TweenInfo.new(0.35, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	TweenService:Create(bannerFrame, fadeIn, { BackgroundTransparency = 0.25 }):Play()
	TweenService:Create(bannerHeaderLabel, fadeIn, { TextTransparency = 0 }):Play()
	TweenService:Create(bannerTitleLabel, fadeIn, { TextTransparency = 0 }):Play()
	TweenService:Create(bannerLine, fadeIn, { BackgroundTransparency = 0 }):Play()
	task.delay(3.0, function()
		if myToken ~= bannerToken or not bannerFrame then return end
		local fadeOut = TweenInfo.new(0.55, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
		TweenService:Create(bannerFrame, fadeOut, { BackgroundTransparency = 1 }):Play()
		TweenService:Create(bannerHeaderLabel :: TextLabel, fadeOut, { TextTransparency = 1 }):Play()
		TweenService:Create(bannerTitleLabel :: TextLabel, fadeOut, { TextTransparency = 1 }):Play()
		TweenService:Create(bannerLine :: Frame, fadeOut, { BackgroundTransparency = 1 }):Play()
		task.delay(0.6, function()
			if myToken == bannerToken and bannerFrame then bannerFrame.Visible = false end
		end)
	end)
end

function HUDController.ShowToast(title: string, body: string, accentColor: Color3?)
	if not toastContainer then return end
	local col = accentColor or COLOR_ACCENT
	local card = Instance.new("Frame")
	card.Name = "ToastCard"
	card.Size = UDim2.fromOffset(300, 56)
	card.BackgroundColor3 = COLOR_BG
	card.BackgroundTransparency = 0.16
	card.Parent = toastContainer
	addCorner(card, 10)
	addStroke(card, col, 0.35, 1.2)

	local strip = Instance.new("Frame")
	strip.Position = UDim2.fromOffset(8, 10)
	strip.Size = UDim2.fromOffset(3, 36)
	strip.BackgroundColor3 = col
	strip.BorderSizePixel = 0
	strip.Parent = card
	addCorner(strip, 2)

	local tLbl = Instance.new("TextLabel")
	tLbl.Position = UDim2.fromOffset(18, 7)
	tLbl.Size = UDim2.new(1, -26, 0, 18)
	tLbl.BackgroundTransparency = 1
	tLbl.Text = string.upper(title)
	tLbl.TextColor3 = col
	tLbl.TextSize = 11
	tLbl.Font = Enum.Font.GothamBold
	tLbl.TextXAlignment = Enum.TextXAlignment.Left
	tLbl.Parent = card

	local bLbl = Instance.new("TextLabel")
	bLbl.Position = UDim2.fromOffset(18, 25)
	bLbl.Size = UDim2.new(1, -26, 0, 24)
	bLbl.BackgroundTransparency = 1
	bLbl.Text = body
	bLbl.TextColor3 = COLOR_TEXT
	bLbl.TextSize = 12
	bLbl.Font = Enum.Font.GothamMedium
	bLbl.TextXAlignment = Enum.TextXAlignment.Left
	bLbl.TextTruncate = Enum.TextTruncate.AtEnd
	bLbl.Parent = card

	task.delay(4.2, function()
		if not card.Parent then return end
		local out = TweenInfo.new(0.4, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
		TweenService:Create(card, out, { BackgroundTransparency = 1 }):Play()
		TweenService:Create(tLbl, out, { TextTransparency = 1 }):Play()
		TweenService:Create(bLbl, out, { TextTransparency = 1 }):Play()
		TweenService:Create(strip, out, { BackgroundTransparency = 1 }):Play()
		task.delay(0.45, function() if card.Parent then card:Destroy() end end)
	end)
end

function HUDController.SetPiloting(isPiloting: boolean)
	isPilotingState = isPiloting
	if flightPanel then flightPanel.Visible = isPiloting end
	if reticleContainer then reticleContainer.Visible = isPiloting end
	if radarPanel then radarPanel.Visible = isPiloting and not isVisorState end
	if pulseVignette and not isPiloting then pulseVignette.Visible = false end
	refreshHintsVisibility()
end

function HUDController.UpdateFlightTelemetry(
	speed: number,
	altitude: number,
	shipState: string,
	isPulse: boolean,
	steerOffset: Vector2?,
	landingClear: boolean?,
	extra: {
		GearDeployed: boolean?,
		Heat01: number?,
		FrameName: string?,
		OrbitalSpeed: number?,
		StarClass: string?,
	}?
)
	if speedValueLabel then speedValueLabel.Text = string.format("%d u/s", math.floor(speed + 0.5)) end
	if altitudeValueLabel then altitudeValueLabel.Text = formatDistance(math.max(0, altitude)) end

	if shipStateLabel then
		local display = "LANDED"
		local col = COLOR_MUTED
		if shipState == "TakingOff" then
			display = "LIFTOFF"
			col = COLOR_GOLD
		elseif shipState == "Flying" then
			if isPulse then
				display = "PULSE DRIVE"
				col = COLOR_PULSE
			else
				display = "FLIGHT"
				col = COLOR_ACCENT
			end
		end
		shipStateLabel.Text = display
		shipStateLabel.TextColor3 = col
		if shipStateStroke then shipStateStroke.Color = col end
	end

	if landingStatusLabel then
		if shipState == "Flying" then
			if landingClear then
				landingStatusLabel.Text = "LANDING CLEAR [F]"
				landingStatusLabel.TextColor3 = COLOR_SUCCESS
			else
				landingStatusLabel.Text = "AIRBORNE"
				landingStatusLabel.TextColor3 = COLOR_MUTED
			end
		else
			landingStatusLabel.Text = "SURFACE LOCKED"
			landingStatusLabel.TextColor3 = COLOR_ACCENT
		end
	end

	-- Extra extended telemetry (gear & context-sensitive atmospheric hull heat)
	local gearDown = if extra and extra.GearDeployed ~= nil then extra.GearDeployed else (shipState == "Landed")
	if gearStatusLabel then
		gearStatusLabel.Visible = gearDown or (shipState ~= "Flying")
		gearStatusLabel.Text = if gearDown then "GEAR DOWN" else "GEAR UP"
		gearStatusLabel.TextColor3 = if gearDown then COLOR_SUCCESS else COLOR_MUTED
		if gearStatusStroke then
			gearStatusStroke.Color = if gearDown then COLOR_SUCCESS else COLOR_TEXT
			gearStatusStroke.Transparency = if gearDown then 0.68 else 0.85
		end
	end

	local heat01 = math.clamp(if extra and type(extra.Heat01) == "number" then extra.Heat01 else 0, 0, 1)
	if heatContainer then
		heatContainer.Visible = heat01 > 0.02
	end
	if heatFill and heatValueLabel then
		heatFill.Size = UDim2.fromScale(heat01, 1)
		local hCol = if heat01 >= 0.72 then COLOR_DANGER elseif heat01 >= 0.35 then COLOR_PULSE elseif heat01 >= 0.1 then COLOR_GOLD else COLOR_ACCENT
		heatFill.BackgroundColor3 = hCol
		heatValueLabel.Text = string.format("%d%%", math.floor(heat01 * 100 + 0.5))
		heatValueLabel.TextColor3 = if heat01 >= 0.35 then hCol else COLOR_MUTED
	end

	if extra then
		if extra.FrameName then
			lastExtraFrameName = extra.FrameName
		end
		if type(extra.OrbitalSpeed) == "number" then
			lastExtraOrbitalSpeed = extra.OrbitalSpeed
		end
	end

	if flightFrameLabel then
		local fName = (extra and extra.FrameName) or lastExtraFrameName
		local orbSpd = (extra and extra.OrbitalSpeed) or lastExtraOrbitalSpeed or 0
		if fName and fName ~= "" and fName ~= "HELIOCENTRIC" then
			flightFrameLabel.Text = string.format("%s • %du/s", string.upper(string.sub(fName, 1, 9)), math.floor(orbSpd + 0.5))
		else
			flightFrameLabel.Text = "DEEP SPACE"
		end
	end

	if pulseVignette then pulseVignette.Visible = isPilotingState and isPulse end
	if reticlePip and steerOffset then
		reticlePip.Position = UDim2.new(0.5, math.clamp(steerOffset.X, -1, 1) * 64, 0.5, math.clamp(steerOffset.Y, -1, 1) * 64)
	end
end

function HUDController.SetVisorActive(isActive: boolean)
	isVisorState = isActive
	-- StarRenderer / CameraOpticsController read this: the visor acts as a solar filter
	game:GetService("Lighting"):SetAttribute("StarVisor", isActive)
	if visorOverlay then visorOverlay.Visible = isActive end
	if not isActive and visorTargetFrame then visorTargetFrame.Visible = false end
	refreshHintsVisibility()
end

function HUDController.UpdateVisorTarget(targetInfo: any, progress01: number)
	if not visorTargetFrame then return end
	if not targetInfo then
		visorTargetFrame.Visible = false
		return
	end
	visorTargetFrame.Visible = true
	local hasDetails = (type(targetInfo.DetailLine1) == "string" and targetInfo.DetailLine1 ~= "")
		or (type(targetInfo.DetailLine2) == "string" and targetInfo.DetailLine2 ~= "")

	visorTargetFrame.Size = if hasDetails then UDim2.fromOffset(368, 122) else UDim2.fromOffset(300, 86)
	if visorProgressTrack then
		visorProgressTrack.Position = if hasDetails then UDim2.fromOffset(14, 92) else UDim2.fromOffset(14, 56)
	end
	if visorProgressPct then
		visorProgressPct.Position = if hasDetails then UDim2.new(1, -14, 0, 88) else UDim2.new(1, -14, 0, 52)
	end

	if visorTargetName then
		visorTargetName.Text = string.upper(tostring(targetInfo.Name or "UNKNOWN"))
	end
	if visorTargetMeta then
		local statusText = if targetInfo.AlreadyDiscovered
			then "CATALOGED"
			else string.format("+%d u", tonumber(targetInfo.RewardUnits) or 150)
		local distStr = formatDistance(tonumber(targetInfo.Distance) or 0)
		visorTargetMeta.Text = string.format("%s  •  %s  •  %s", string.upper(tostring(targetInfo.Category or "TARGET")), distStr, statusText)
		visorTargetMeta.TextColor3 = if targetInfo.AlreadyDiscovered then COLOR_SUCCESS else COLOR_GOLD
	end

	if visorDetail1 then
		visorDetail1.Visible = hasDetails
		visorDetail1.Text = if type(targetInfo.DetailLine1) == "string" then targetInfo.DetailLine1 else ""
	end
	if visorDetail2 then
		visorDetail2.Visible = hasDetails
		visorDetail2.Text = if type(targetInfo.DetailLine2) == "string" then targetInfo.DetailLine2 else ""
	end

	local pct = math.clamp(progress01, 0, 1)
	if visorProgressFill then
		visorProgressFill.Size = UDim2.fromScale(if targetInfo.AlreadyDiscovered then 1 else pct, 1)
		visorProgressFill.BackgroundColor3 = if targetInfo.AlreadyDiscovered then COLOR_SUCCESS else COLOR_ACCENT
	end
	if visorProgressPct then
		visorProgressPct.Text = if targetInfo.AlreadyDiscovered then "DONE" else string.format("%d%%", math.floor(pct * 100 + 0.5))
		visorProgressPct.TextColor3 = if targetInfo.AlreadyDiscovered then COLOR_SUCCESS else COLOR_ACCENT
	end
end

function HUDController.SetHUDVisible(visible: boolean)
	hudVisibleState = visible
	if screenGui then
		screenGui.Enabled = visible
	end
end

function HUDController.SetStreamingActive(active: boolean, queueCount: number?)
	if streamingPill then
		streamingPill.Visible = active
	end
	if streamingLabel and active and queueCount then
		streamingLabel.Text = string.format("STREAMING SECTORS (%d)", queueCount)
	end
end

return HUDController

