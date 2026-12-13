--!strict
-- ShipModelBuilder: Procedural 140+ part aerospace-grade "Vanguard MK-II" starship builder.
-- Exposes BuildShipModel() and BuildAndInstall() for Edit-time and runtime use.
-- Every animated joint uses a Weld with its initial BaseC0 attribute stored cleanly;
-- every sub-assembly part is rigidly welded to its assembly pivot root and Massless = true.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ShipModelBuilder = {}

-- Material & Color Palette (Aerospace Ceramic + Gunmetal Titanium + Cobalt-Cyan)
local COL_CERAMIC = Color3.fromRGB(234, 239, 246)
local COL_CERAMIC_WARM = Color3.fromRGB(214, 221, 232)
local COL_TITANIUM = Color3.fromRGB(56, 64, 78)
local COL_TITANIUM_DARK = Color3.fromRGB(36, 42, 52)
local COL_HEATSHIELD = Color3.fromRGB(24, 28, 34)
local COL_ACCENT_CYAN = Color3.fromRGB(30, 178, 242)
local COL_NEON_CYAN = Color3.fromRGB(82, 228, 255)
local COL_NEON_CORE = Color3.fromRGB(220, 248, 255)
local COL_GOLD_FOIL = Color3.fromRGB(204, 162, 72)
local COL_CHROME = Color3.fromRGB(188, 198, 210)
local COL_GLASS = Color3.fromRGB(132, 212, 255)
local COL_INTERIOR = Color3.fromRGB(30, 35, 44)
local COL_SEAT = Color3.fromRGB(44, 50, 62)
local COL_SEAT_TRIM = Color3.fromRGB(28, 146, 204)
local COL_STROBE_RED = Color3.fromRGB(255, 58, 58)
local COL_STROBE_GREEN = Color3.fromRGB(64, 255, 132)
local COL_STROBE_WHITE = Color3.fromRGB(245, 250, 255)
local COL_REENTRY = Color3.fromRGB(255, 122, 42)

local function createRigidWeld(part0: BasePart, part1: BasePart, parent: Instance?, name: string?): Weld
	local w = Instance.new("Weld")
	w.Name = name or (part1.Name .. "_Weld")
	w.Part0 = part0
	w.Part1 = part1
	local relCF = part0.CFrame:ToObjectSpace(part1.CFrame)
	w.C0 = relCF
	w.C1 = CFrame.new()
	w:SetAttribute("BaseC0", relCF)
	w.Parent = parent or part1
	return w
end

local function makePart(props: {
	Name: string,
	ClassName: string?,
	Shape: Enum.PartType?,
	Size: Vector3,
	CFrame: CFrame,
	Color: Color3?,
	Material: Enum.Material?,
	Transparency: number?,
	Reflectance: number?,
	CanCollide: boolean?,
	CastShadow: boolean?,
	Massless: boolean?,
	Parent: Instance,
	WeldTo: BasePart?,
}): BasePart
	local cls = props.ClassName or "Part"
	local p: BasePart
	if cls == "WedgePart" then
		p = Instance.new("WedgePart")
	else
		local bp = Instance.new("Part")
		if props.Shape then
			bp.Shape = props.Shape
		end
		p = bp
	end
	p.Name = props.Name
	p.Size = props.Size
	p.CFrame = props.CFrame
	p.Color = props.Color or COL_CERAMIC
	p.Material = props.Material or Enum.Material.SmoothPlastic
	p.Transparency = props.Transparency or 0
	p.Reflectance = props.Reflectance or 0
	p.Anchored = false
	p.CanCollide = props.CanCollide == true
	p.CanQuery = props.CanCollide == true
	p.CanTouch = false
	p.Massless = if props.Massless ~= nil then props.Massless else true
	p.CastShadow = if props.CastShadow ~= nil then props.CastShadow else true
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	p.Parent = props.Parent
	if props.WeldTo then
		createRigidWeld(props.WeldTo, p, p)
	end
	return p
end

local function makePivot(name: string, cf: CFrame, parent: Instance, hullRoot: BasePart, jointName: string, jointParent: Instance?): (BasePart, Weld)
	local piv = makePart({
		Name = name,
		Size = Vector3.new(0.4, 0.4, 0.4),
		CFrame = cf,
		Transparency = 1,
		CanCollide = false,
		CastShadow = false,
		Massless = true,
		Parent = parent,
	})
	local joint = createRigidWeld(hullRoot, piv, jointParent or piv, jointName)
	return piv, joint
end

local function makeScreenText(
	parent: Instance,
	name: string,
	text: string,
	pos: UDim2,
	size: UDim2,
	color: Color3,
	font: Enum.Font,
	alignX: Enum.TextXAlignment?
): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.Name = name
	lbl.Text = text
	lbl.Position = pos
	lbl.Size = size
	lbl.BackgroundTransparency = 1
	lbl.TextColor3 = color
	lbl.Font = font
	lbl.TextScaled = true
	lbl.TextXAlignment = alignX or Enum.TextXAlignment.Left
	lbl.TextYAlignment = Enum.TextYAlignment.Center
	lbl.Parent = parent
	return lbl
end

local function createMFDGui(screenPart: BasePart, titleText: string, accentColor: Color3): Frame
	local gui = Instance.new("SurfaceGui")
	gui.Name = "DisplayGui"
	gui.Face = Enum.NormalId.Back
	gui.CanvasSize = Vector2.new(320, 200)
	gui.LightInfluence = 0
	gui.Brightness = 1.65
	gui.PixelsPerStud = 64
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.Parent = screenPart

	local bg = Instance.new("Frame")
	bg.Name = "Backdrop"
	bg.Size = UDim2.fromScale(1, 1)
	bg.BackgroundColor3 = Color3.fromRGB(6, 14, 24)
	bg.BorderSizePixel = 0
	bg.Parent = gui

	local stroke = Instance.new("UIStroke")
	stroke.Color = accentColor
	stroke.Thickness = 3
	stroke.Transparency = 0.25
	stroke.Parent = bg

	local header = Instance.new("Frame")
	header.Name = "Header"
	header.Size = UDim2.new(1, 0, 0, 26)
	header.BackgroundColor3 = accentColor
	header.BackgroundTransparency = 0.8
	header.BorderSizePixel = 0
	header.Parent = bg

	makeScreenText(header, "Title", titleText, UDim2.new(0, 10, 0, 2), UDim2.new(1, -20, 1, -4), accentColor, Enum.Font.Code, Enum.TextXAlignment.Left)
	return bg
end

local function buildHullAndWings(model: Model, hullRoot: BasePart)
	local hullVisuals = Instance.new("Folder")
	hullVisuals.Name = "HullVisuals"
	hullVisuals.Parent = model

	-- Central structural fuselage core & sleek stepped upper deck
	makePart({ Name = "FuselageCoreMain", Size = Vector3.new(5.6, 2.2, 11.4), CFrame = CFrame.new(0, -0.1, 1.2), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "FuselageAftDeck", Size = Vector3.new(4.8, 1.35, 6.2), CFrame = CFrame.new(0, 1.35, 3.6), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "FuselageRearBulkhead", Size = Vector3.new(5.8, 2.5, 1.6), CFrame = CFrame.new(0, 0.1, 7.2), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "FuselageMidSeamLeft", Size = Vector3.new(0.18, 0.28, 11.2), CFrame = CFrame.new(-2.85, 0.45, 0.8), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "FuselageMidSeamRight", Size = Vector3.new(0.18, 0.28, 11.2), CFrame = CFrame.new(2.85, 0.45, 0.8), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })

	-- Tapered multi-faceted aerodynamic nose cone
	makePart({ Name = "NoseUpper", ClassName = "WedgePart", Size = Vector3.new(4.2, 1.65, 7.6), CFrame = CFrame.new(0, 0.92, -9.8), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "NoseLower", ClassName = "WedgePart", Size = Vector3.new(4.0, 1.35, 7.6), CFrame = CFrame.new(0, -0.58, -9.8) * CFrame.Angles(0, 0, math.pi), Color = COL_HEATSHIELD, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "NoseMidCore", Size = Vector3.new(4.3, 0.9, 5.2), CFrame = CFrame.new(0, 0.05, -7.2), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "NoseTipCap", Shape = Enum.PartType.Ball, Size = Vector3.new(1.5, 0.85, 2.6), CFrame = CFrame.new(0, 0.05, -13.6), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "NoseSensorDome", Shape = Enum.PartType.Ball, Size = Vector3.new(0.9, 0.45, 0.9), CFrame = CFrame.new(0, -0.82, -11.4), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "NoseStripeCenter", ClassName = "WedgePart", Size = Vector3.new(0.75, 1.70, 7.2), CFrame = CFrame.new(0, 0.96, -9.7), Color = COL_ACCENT_CYAN, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })

	-- Port & Starboard aerodynamic chines, intake scoops & energy trim
	for _, side in { -1, 1 } do
		local tag = if side < 0 then "Left" else "Right"
		local zRot = if side < 0 then math.rad(90) else math.rad(-90)

		makePart({ Name = "NoseChine_" .. tag, ClassName = "WedgePart", Size = Vector3.new(0.95, 1.6, 6.8), CFrame = CFrame.new(side * 2.55, 0.02, -8.5) * CFrame.Angles(0, 0, zRot), Color = COL_CERAMIC_WARM, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "SideFairing_" .. tag, Size = Vector3.new(1.35, 1.65, 10.6), CFrame = CFrame.new(side * 3.25, -0.05, 0.6) * CFrame.Angles(0, 0, side * math.rad(-14)), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "FuselageAccent_" .. tag, Size = Vector3.new(0.18, 0.36, 9.8), CFrame = CFrame.new(side * 3.92, 0.15, 0.8), Color = COL_ACCENT_CYAN, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "IntakeHousing_" .. tag, Size = Vector3.new(1.65, 1.3, 4.6), CFrame = CFrame.new(side * 3.7, -0.55, -2.4), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "IntakeLip_" .. tag, Size = Vector3.new(1.75, 1.38, 0.45), CFrame = CFrame.new(side * 3.7, -0.55, -4.65), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "IntakeGlow_" .. tag, Size = Vector3.new(1.25, 0.72, 0.25), CFrame = CFrame.new(side * 3.7, -0.55, -4.35), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = hullVisuals, WeldTo = hullRoot })
	end

	-- Belly titanium-carbon heat-shield tile array (8 segmented thermal tiles + central keel)
	makePart({ Name = "BellyKeelSpine", Size = Vector3.new(1.4, 0.35, 12.6), CFrame = CFrame.new(0, -1.42, -0.2), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	for i = 1, 4 do
		local zPos = -5.4 + (i - 1) * 3.1
		makePart({ Name = "HeatShieldTile_L" .. tostring(i), Size = Vector3.new(2.2, 0.28, 2.85), CFrame = CFrame.new(-1.85, -1.36, zPos) * CFrame.Angles(0, 0, math.rad(6)), Color = COL_HEATSHIELD, Material = Enum.Material.DiamondPlate, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "HeatShieldTile_R" .. tostring(i), Size = Vector3.new(2.2, 0.28, 2.85), CFrame = CFrame.new(1.85, -1.36, zPos) * CFrame.Angles(0, 0, math.rad(-6)), Color = COL_HEATSHIELD, Material = Enum.Material.DiamondPlate, Parent = hullVisuals, WeldTo = hullRoot })
	end

	-- Dorsal spine, thermal radiator fins, docking collar, sensor array & twin canted tail fins
	makePart({ Name = "DorsalSpineFront", ClassName = "WedgePart", Size = Vector3.new(1.85, 1.15, 3.8), CFrame = CFrame.new(0, 2.32, 1.8), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "DorsalSpineMain", Size = Vector3.new(1.85, 0.92, 4.6), CFrame = CFrame.new(0, 2.25, 5.4), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "DockingCollarRing", Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.32, 2.3, 2.3), CFrame = CFrame.new(0, 2.08, 3.4) * CFrame.Angles(0, 0, math.rad(90)), Color = COL_GOLD_FOIL, Material = Enum.Material.Foil, Parent = hullVisuals, WeldTo = hullRoot })
	makePart({ Name = "CommsBladeAntenna", ClassName = "WedgePart", Size = Vector3.new(0.14, 1.35, 1.15), CFrame = CFrame.new(0, 3.32, 2.6), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })

	-- 4 Dorsal radiator thermal louvers
	for i = 1, 4 do
		local zPos = 4.1 + (i - 1) * 0.85
		makePart({ Name = "RadiatorFin_" .. tostring(i), Size = Vector3.new(2.35, 0.14, 0.52), CFrame = CFrame.new(0, 2.75, zPos) * CFrame.Angles(math.rad(-22), 0, 0), Color = COL_GOLD_FOIL, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
	end

	-- Twin canted vertical stabilizers
	for _, side in { -1, 1 } do
		local tag = if side < 0 then "Left" else "Right"
		local cant = side * math.rad(-24)
		makePart({ Name = "TailFin_" .. tag, ClassName = "WedgePart", Size = Vector3.new(0.36, 3.2, 4.4), CFrame = CFrame.new(side * 2.9, 2.45, 5.6) * CFrame.Angles(0, 0, cant), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "TailFinCap_" .. tag, Size = Vector3.new(0.42, 0.35, 1.8), CFrame = CFrame.new(side * 3.55, 3.92, 6.75) * CFrame.Angles(0, 0, cant), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = hullVisuals, WeldTo = hullRoot })
		makePart({ Name = "TailFinStripe_" .. tag, Size = Vector3.new(0.42, 2.1, 0.65), CFrame = CFrame.new(side * 3.05, 2.65, 6.95) * CFrame.Angles(0, 0, cant), Color = COL_ACCENT_CYAN, Material = Enum.Material.SmoothPlastic, Parent = hullVisuals, WeldTo = hullRoot })
	end

	-- Swept Delta Wings, Winglets & Ventral Nacelles
	local wingsFolder = Instance.new("Folder")
	wingsFolder.Name = "Wings"
	wingsFolder.Parent = model

	for _, side in { -1, 1 } do
		local tag = if side < 0 then "Left" else "Right"
		local zRot = if side < 0 then math.rad(90) else math.rad(-90)

		makePart({ Name = "WingRootStrake_" .. tag, ClassName = "WedgePart", Size = Vector3.new(0.72, 2.4, 8.6), CFrame = CFrame.new(side * 4.5, -0.35, 1.4) * CFrame.Angles(0, 0, zRot), Color = COL_CERAMIC_WARM, Material = Enum.Material.SmoothPlastic, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingInnerPanel_" .. tag, Size = Vector3.new(3.4, 0.56, 6.2), CFrame = CFrame.new(side * 5.6, -0.42, 3.2) * CFrame.Angles(0, 0, side * math.rad(-4)), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingOuterSweep_" .. tag, ClassName = "WedgePart", Size = Vector3.new(0.46, 5.8, 6.6), CFrame = CFrame.new(side * 9.5, -0.58, 3.8) * CFrame.Angles(0, 0, zRot + side * math.rad(-5)), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingLeadingArm_" .. tag, Size = Vector3.new(0.45, 0.34, 7.6), CFrame = CFrame.new(side * 8.4, -0.46, 2.5) * CFrame.Angles(0, side * math.rad(-41), 0), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingTrailingFlap_" .. tag, Size = Vector3.new(5.6, 0.24, 1.0), CFrame = CFrame.new(side * 7.8, -0.58, 7.05) * CFrame.Angles(0, 0, side * math.rad(-4)), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingCyanStripe_" .. tag, Size = Vector3.new(4.8, 0.14, 0.85), CFrame = CFrame.new(side * 7.4, -0.22, 4.9) * CFrame.Angles(0, side * math.rad(-18), side * math.rad(-4)), Color = COL_ACCENT_CYAN, Material = Enum.Material.SmoothPlastic, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingGlowStrip_" .. tag, Size = Vector3.new(3.6, 0.12, 0.22), CFrame = CFrame.new(side * 7.2, -0.18, 5.6) * CFrame.Angles(0, side * math.rad(-18), side * math.rad(-4)), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingDarkPanel_" .. tag, Size = Vector3.new(2.2, 0.60, 3.2), CFrame = CFrame.new(side * 5.8, -0.44, 4.2) * CFrame.Angles(0, 0, side * math.rad(-4)), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = wingsFolder, WeldTo = hullRoot })

		-- Sculpted upper & lower wingtip winglets
		makePart({ Name = "WingletUpper_" .. tag, ClassName = "WedgePart", Size = Vector3.new(0.28, 2.15, 2.8), CFrame = CFrame.new(side * 12.45, 0.35, 5.85) * CFrame.Angles(0, 0, side * math.rad(-16)), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingletLower_" .. tag, ClassName = "WedgePart", Size = Vector3.new(0.24, 1.05, 2.2), CFrame = CFrame.new(side * 12.35, -1.22, 6.0) * CFrame.Angles(0, 0, math.pi + side * math.rad(14)), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = wingsFolder, WeldTo = hullRoot })

		-- Twin Ventral Wing-Root Intake Nacelles
		makePart({ Name = "WingVentralNacelle_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(5.6, 1.45, 1.45), CFrame = CFrame.new(side * 5.4, -1.12, 2.4) * CFrame.Angles(0, math.rad(90), 0), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingNacelleRing_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.35, 1.56, 1.56), CFrame = CFrame.new(side * 5.4, -1.12, -0.35) * CFrame.Angles(0, math.rad(90), 0), Color = COL_CERAMIC, Material = Enum.Material.SmoothPlastic, Parent = wingsFolder, WeldTo = hullRoot })
		makePart({ Name = "WingNacelleCore_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.22, 0.96, 0.96), CFrame = CFrame.new(side * 5.4, -1.12, -0.22) * CFrame.Angles(0, math.rad(90), 0), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = wingsFolder, WeldTo = hullRoot })
	end
end

local function buildCockpitAndCanopy(model: Model, hullRoot: BasePart)
	-- Functional Anchors
	makePart({ Name = "PilotAnchor", Size = Vector3.new(1.4, 1.4, 1.4), CFrame = CFrame.new(0, 1.18, -1.85), Transparency = 1, CastShadow = false, Parent = model, WeldTo = hullRoot })
	makePart({ Name = "CockpitCameraAnchor", Size = Vector3.new(0.5, 0.5, 0.5), CFrame = CFrame.new(0, 2.28, -1.78), Transparency = 1, CastShadow = false, Parent = model, WeldTo = hullRoot })

	-- Articulated Glass Canopy (CanopyPivot / CanopyHingeWeld)
	local canopyPivot, _ = makePivot("CanopyPivot", CFrame.new(0, 1.85, -6.15), model, hullRoot, "CanopyHingeWeld")

	local canopyParts = Instance.new("Folder")
	canopyParts.Name = "CanopyAssembly"
	canopyParts.Parent = canopyPivot

	-- Sculpted framed glass canopy
	makePart({ Name = "CanopyFrameFront", Size = Vector3.new(2.9, 0.22, 0.35), CFrame = CFrame.new(0, 1.88, -6.0), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = canopyParts, WeldTo = canopyPivot })
	makePart({ Name = "CanopyFrameArch", Size = Vector3.new(3.15, 0.24, 0.32), CFrame = CFrame.new(0, 3.12, -2.5), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = canopyParts, WeldTo = canopyPivot })
	makePart({ Name = "CanopyFrameRear", Size = Vector3.new(3.0, 0.38, 0.45), CFrame = CFrame.new(0, 2.55, 0.45), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = canopyParts, WeldTo = canopyPivot })
	makePart({ Name = "CanopyGlassFront", Size = Vector3.new(2.72, 0.14, 3.85), CFrame = CFrame.new(0, 2.52, -4.25) * CFrame.Angles(math.rad(19), 0, 0), Color = COL_GLASS, Material = Enum.Material.Glass, Transparency = 0.54, Reflectance = 0.24, CastShadow = false, Parent = canopyParts, WeldTo = canopyPivot })
	makePart({ Name = "CanopyGlassTop", Size = Vector3.new(2.86, 0.14, 3.05), CFrame = CFrame.new(0, 2.95, -1.0) * CFrame.Angles(math.rad(-10), 0, 0), Color = COL_GLASS, Material = Enum.Material.Glass, Transparency = 0.54, Reflectance = 0.24, CastShadow = false, Parent = canopyParts, WeldTo = canopyPivot })
	for _, side in { -1, 1 } do
		local tag = if side < 0 then "Left" else "Right"
		makePart({ Name = "CanopyFrameRail_" .. tag, Size = Vector3.new(0.20, 0.22, 6.45), CFrame = CFrame.new(side * 1.65, 1.75, -2.8), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = canopyParts, WeldTo = canopyPivot })
		makePart({ Name = "CanopyGlassSide_" .. tag, Size = Vector3.new(0.12, 1.25, 5.7), CFrame = CFrame.new(side * 1.56, 2.38, -2.75) * CFrame.Angles(0, 0, side * math.rad(14)), Color = COL_GLASS, Material = Enum.Material.Glass, Transparency = 0.56, Reflectance = 0.22, CastShadow = false, Parent = canopyParts, WeldTo = canopyPivot })
		makePart({ Name = "CanopyAccentTrim_" .. tag, Size = Vector3.new(0.16, 0.12, 6.2), CFrame = CFrame.new(side * 1.74, 1.70, -2.8), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = canopyParts, WeldTo = canopyPivot })
	end

	-- Detailed Cockpit Interior + 4 Live SurfaceGui HUD Screens + Animated Dual Sticks
	local cockpit = Instance.new("Folder")
	cockpit.Name = "CockpitDetails"
	cockpit.Parent = model

	-- Interior tub & ambient trim
	makePart({ Name = "CockpitFloor", Size = Vector3.new(3.2, 0.26, 6.0), CFrame = CFrame.new(0, 0.58, -2.9), Color = COL_INTERIOR, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = hullRoot })
	makePart({ Name = "CockpitBulkheadRear", Size = Vector3.new(3.2, 1.85, 0.35), CFrame = CFrame.new(0, 1.48, 0.12), Color = COL_INTERIOR, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = hullRoot })
	for _, side in { -1, 1 } do
		local tag = if side < 0 then "Left" else "Right"
		makePart({ Name = "CockpitWall_" .. tag, Size = Vector3.new(0.24, 1.25, 6.0), CFrame = CFrame.new(side * 1.55, 1.18, -2.9), Color = COL_INTERIOR, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = hullRoot })
		makePart({ Name = "CockpitFloorStrip_" .. tag, Size = Vector3.new(0.10, 0.08, 4.8), CFrame = CFrame.new(side * 1.35, 0.74, -2.8), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = cockpit, WeldTo = hullRoot })
	end

	-- Sculpted pilot bucket seat
	makePart({ Name = "SeatBase", Size = Vector3.new(1.55, 0.30, 1.55), CFrame = CFrame.new(0, 0.86, -1.85), Color = COL_SEAT, Material = Enum.Material.Fabric, Parent = cockpit, WeldTo = hullRoot })
	makePart({ Name = "SeatBackrest", Size = Vector3.new(1.42, 1.65, 0.28), CFrame = CFrame.new(0, 1.62, -1.15) * CFrame.Angles(math.rad(-12), 0, 0), Color = COL_SEAT, Material = Enum.Material.Fabric, Parent = cockpit, WeldTo = hullRoot })
	makePart({ Name = "SeatHeadrest", Size = Vector3.new(0.95, 0.56, 0.26), CFrame = CFrame.new(0, 2.52, -0.96) * CFrame.Angles(math.rad(-6), 0, 0), Color = COL_SEAT_TRIM, Material = Enum.Material.SmoothPlastic, Parent = cockpit, WeldTo = hullRoot })
	for _, side in { -1, 1 } do
		local tag = if side < 0 then "Left" else "Right"
		makePart({ Name = "SeatBolster_" .. tag, Size = Vector3.new(0.22, 1.45, 0.42), CFrame = CFrame.new(side * 0.76, 1.55, -1.25) * CFrame.Angles(math.rad(-12), 0, 0), Color = COL_TITANIUM_DARK, Material = Enum.Material.SmoothPlastic, Parent = cockpit, WeldTo = hullRoot })
		makePart({ Name = "Armrest_" .. tag, Size = Vector3.new(0.26, 0.16, 1.55), CFrame = CFrame.new(side * 0.96, 1.24, -1.95), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = hullRoot })
	end

	-- Glare-shield dash, consoles & glowing switches
	makePart({ Name = "DashMain", Size = Vector3.new(3.0, 0.82, 1.35), CFrame = CFrame.new(0, 1.35, -4.45), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = hullRoot })
	makePart({ Name = "DashCoaming", Size = Vector3.new(3.15, 0.18, 1.45), CFrame = CFrame.new(0, 1.82, -4.55) * CFrame.Angles(math.rad(6), 0, 0), Color = COL_INTERIOR, Material = Enum.Material.SmoothPlastic, Parent = cockpit, WeldTo = hullRoot })
	makePart({ Name = "ConsoleSideLeft", Size = Vector3.new(0.42, 0.45, 2.2), CFrame = CFrame.new(-1.25, 1.05, -2.75), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = hullRoot })
	makePart({ Name = "ConsoleSideRight", Size = Vector3.new(0.42, 0.45, 2.2), CFrame = CFrame.new(1.25, 1.05, -2.75), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = hullRoot })

	local switchColors = {
		Color3.fromRGB(64, 240, 160),
		Color3.fromRGB(80, 218, 255),
		Color3.fromRGB(255, 194, 72),
		Color3.fromRGB(80, 218, 255),
	}
	for i = 1, 4 do
		makePart({ Name = "ConsoleSwitch_L" .. tostring(i), Size = Vector3.new(0.14, 0.08, 0.18), CFrame = CFrame.new(-1.22, 1.30, -3.45 + (i - 1) * 0.35), Color = switchColors[i], Material = Enum.Material.Neon, CastShadow = false, Parent = cockpit, WeldTo = hullRoot })
		makePart({ Name = "ConsoleSwitch_R" .. tostring(i), Size = Vector3.new(0.14, 0.08, 0.18), CFrame = CFrame.new(1.22, 1.30, -3.45 + (i - 1) * 0.35), Color = switchColors[5 - i], Material = Enum.Material.Neon, CastShadow = false, Parent = cockpit, WeldTo = hullRoot })
	end

	-- Animated Dual Flight Sticks (CockpitDetails/StickJoint_Left & StickJoint_Right)
	local stickPivotL, _ = makePivot("StickRoot_Left", CFrame.new(-0.98, 1.28, -2.72), cockpit, hullRoot, "StickJoint_Left", cockpit)
	makePart({ Name = "StickShaft_Left", Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.55, 0.10, 0.10), CFrame = CFrame.new(-0.98, 1.54, -2.72) * CFrame.Angles(0, 0, math.rad(90)), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = stickPivotL })
	makePart({ Name = "StickGrip_Left", Size = Vector3.new(0.28, 0.18, 0.34), CFrame = CFrame.new(-0.98, 1.82, -2.72), Color = COL_TITANIUM_DARK, Material = Enum.Material.SmoothPlastic, Parent = cockpit, WeldTo = stickPivotL })
	makePart({ Name = "StickTip_Left", Size = Vector3.new(0.16, 0.08, 0.10), CFrame = CFrame.new(-0.98, 1.92, -2.72), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = cockpit, WeldTo = stickPivotL })

	local stickPivotR, _ = makePivot("StickRoot_Right", CFrame.new(0.98, 1.28, -2.72), cockpit, hullRoot, "StickJoint_Right", cockpit)
	makePart({ Name = "StickShaft_Right", Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.58, 0.10, 0.10), CFrame = CFrame.new(0.98, 1.56, -2.72) * CFrame.Angles(0, 0, math.rad(90)), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = cockpit, WeldTo = stickPivotR })
	makePart({ Name = "StickGrip_Right", Size = Vector3.new(0.18, 0.36, 0.22), CFrame = CFrame.new(0.98, 1.88, -2.72), Color = COL_TITANIUM_DARK, Material = Enum.Material.SmoothPlastic, Parent = cockpit, WeldTo = stickPivotR })
	makePart({ Name = "StickTip_Right", Size = Vector3.new(0.12, 0.10, 0.12), CFrame = CFrame.new(0.98, 2.08, -2.74), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = cockpit, WeldTo = stickPivotR })

	-- 4 Live SurfaceGui Cockpit HUD Displays (TelemetryScreen, NavScreen, SystemsScreen, HorizonScreen)
	-- 1. TelemetryScreen (Left MFD)
	local telScreen = makePart({
		Name = "TelemetryScreen",
		Size = Vector3.new(0.92, 0.56, 0.08),
		CFrame = CFrame.new(-0.96, 1.54, -3.72) * CFrame.Angles(math.rad(-14), math.rad(16), 0),
		Color = Color3.fromRGB(10, 18, 28),
		Material = Enum.Material.SmoothPlastic,
		CastShadow = false,
		Parent = cockpit,
		WeldTo = hullRoot,
	})
	local telBg = createMFDGui(telScreen, "FLIGHT TELEMETRY", Color3.fromRGB(76, 224, 255))
	makeScreenText(telBg, "SpeedText", "0 u/s", UDim2.new(0, 12, 0, 34), UDim2.new(1, -24, 0, 52), Color3.fromRGB(235, 248, 255), Enum.Font.Code)
	makeScreenText(telBg, "AltText", "ALT 0 u | HDG 000", UDim2.new(0, 12, 0, 92), UDim2.new(1, -24, 0, 32), Color3.fromRGB(130, 215, 255), Enum.Font.Code)
	makeScreenText(telBg, "OrbitalText", "ORB 0 u/s", UDim2.new(0, 12, 0, 128), UDim2.new(1, -24, 0, 28), Color3.fromRGB(170, 200, 230), Enum.Font.Code)
	makeScreenText(telBg, "HeatText", "HULL TEMP NOMINAL", UDim2.new(0, 12, 0, 160), UDim2.new(1, -24, 0, 28), Color3.fromRGB(92, 238, 168), Enum.Font.Code)

	-- 2. HorizonScreen (Center Primary Artificial Horizon MFD)
	local horScreen = makePart({
		Name = "HorizonScreen",
		Size = Vector3.new(1.06, 0.62, 0.08),
		CFrame = CFrame.new(0, 1.62, -3.86) * CFrame.Angles(math.rad(-12), 0, 0),
		Color = Color3.fromRGB(10, 18, 28),
		Material = Enum.Material.SmoothPlastic,
		CastShadow = false,
		Parent = cockpit,
		WeldTo = hullRoot,
	})
	local horBg = createMFDGui(horScreen, "ATTITUDE / HORIZON", Color3.fromRGB(88, 236, 188))
	local clip = Instance.new("Frame")
	clip.Name = "HorizonClip"
	clip.Position = UDim2.new(0, 8, 0, 30)
	clip.Size = UDim2.new(1, -16, 1, -38)
	clip.BackgroundColor3 = Color3.fromRGB(8, 16, 26)
	clip.BorderSizePixel = 0
	clip.ClipsDescendants = true
	clip.Parent = horBg

	local pivotFrame = Instance.new("Frame")
	pivotFrame.Name = "HorizonPivot"
	pivotFrame.AnchorPoint = Vector2.new(0.5, 0.5)
	pivotFrame.Position = UDim2.fromScale(0.5, 0.5)
	pivotFrame.Size = UDim2.fromScale(2.4, 3.2)
	pivotFrame.BackgroundTransparency = 1
	pivotFrame.Parent = clip

	local skyHalf = Instance.new("Frame")
	skyHalf.Name = "SkyHalf"
	skyHalf.Size = UDim2.fromScale(1, 0.5)
	skyHalf.BackgroundColor3 = Color3.fromRGB(18, 76, 142)
	skyHalf.BorderSizePixel = 0
	skyHalf.Parent = pivotFrame

	local groundHalf = Instance.new("Frame")
	groundHalf.Name = "GroundHalf"
	groundHalf.Position = UDim2.fromScale(0, 0.5)
	groundHalf.Size = UDim2.fromScale(1, 0.5)
	groundHalf.BackgroundColor3 = Color3.fromRGB(86, 52, 28)
	groundHalf.BorderSizePixel = 0
	groundHalf.Parent = pivotFrame

	local horLine = Instance.new("Frame")
	horLine.Name = "HorizonLine"
	horLine.AnchorPoint = Vector2.new(0.5, 0.5)
	horLine.Position = UDim2.fromScale(0.5, 0.5)
	horLine.Size = UDim2.new(1, 0, 0, 4)
	horLine.BackgroundColor3 = Color3.fromRGB(110, 248, 255)
	horLine.BorderSizePixel = 0
	horLine.Parent = pivotFrame

	for _, deg in { -20, -10, 10, 20 } do
		local tick = Instance.new("Frame")
		tick.Name = "PitchTick_" .. tostring(deg)
		tick.AnchorPoint = Vector2.new(0.5, 0.5)
		tick.Position = UDim2.new(0.5, 0, 0.5 - (deg / 180), 0)
		tick.Size = UDim2.new(0.18, 0, 0, 2)
		tick.BackgroundColor3 = Color3.fromRGB(205, 245, 255)
		tick.BackgroundTransparency = 0.25
		tick.BorderSizePixel = 0
		tick.Parent = pivotFrame
	end

	-- Fixed aircraft wings center reticle
	local reticle = Instance.new("Frame")
	reticle.Name = "AircraftRef"
	reticle.AnchorPoint = Vector2.new(0.5, 0.5)
	reticle.Position = UDim2.fromScale(0.5, 0.5)
	reticle.Size = UDim2.new(0, 96, 0, 4)
	reticle.BackgroundColor3 = Color3.fromRGB(255, 224, 96)
	reticle.BorderSizePixel = 0
	reticle.ZIndex = 4
	reticle.Parent = clip

	local pitchLbl = makeScreenText(clip, "PitchRollText", "P +00°  R +00°", UDim2.new(0, 6, 1, -24), UDim2.new(1, -12, 0, 22), Color3.fromRGB(230, 248, 255), Enum.Font.Code, Enum.TextXAlignment.Center)
	pitchLbl.ZIndex = 5

	-- 3. NavScreen (Right MFD)
	local navScreen = makePart({
		Name = "NavScreen",
		Size = Vector3.new(0.92, 0.56, 0.08),
		CFrame = CFrame.new(0.96, 1.54, -3.72) * CFrame.Angles(math.rad(-14), math.rad(-16), 0),
		Color = Color3.fromRGB(10, 18, 28),
		Material = Enum.Material.SmoothPlastic,
		CastShadow = false,
		Parent = cockpit,
		WeldTo = hullRoot,
	})
	local navBg = createMFDGui(navScreen, "ASTRO NAVIGATION", Color3.fromRGB(102, 210, 255))
	makeScreenText(navBg, "PlanetText", "VERDANT PRIME", UDim2.new(0, 12, 0, 36), UDim2.new(1, -24, 0, 38), Color3.fromRGB(235, 248, 255), Enum.Font.Code)
	makeScreenText(navBg, "LandingText", "DOCKED / LANDED", UDim2.new(0, 12, 0, 82), UDim2.new(1, -24, 0, 32), Color3.fromRGB(165, 195, 225), Enum.Font.Code)
	makeScreenText(navBg, "GearText", "GEAR: DEPLOYED", UDim2.new(0, 12, 0, 122), UDim2.new(1, -24, 0, 28), Color3.fromRGB(90, 236, 168), Enum.Font.Code)
	makeScreenText(navBg, "StarText", "STAR: G2V", UDim2.new(0, 12, 0, 156), UDim2.new(1, -24, 0, 28), Color3.fromRGB(255, 220, 130), Enum.Font.Code)

	-- 4. SystemsScreen (Lower Center Status MFD)
	local sysScreen = makePart({
		Name = "SystemsScreen",
		Size = Vector3.new(0.96, 0.36, 0.08),
		CFrame = CFrame.new(0, 1.12, -3.78) * CFrame.Angles(math.rad(-26), 0, 0),
		Color = Color3.fromRGB(10, 18, 28),
		Material = Enum.Material.SmoothPlastic,
		CastShadow = false,
		Parent = cockpit,
		WeldTo = hullRoot,
	})
	local sysBg = createMFDGui(sysScreen, "VANGUARD SYSTEMS", Color3.fromRGB(255, 196, 86))
	makeScreenText(sysBg, "StateText", "STANDBY", UDim2.new(0, 12, 0, 34), UDim2.new(1, -24, 0, 48), Color3.fromRGB(245, 250, 255), Enum.Font.Code)
	makeScreenText(sysBg, "PulseText", "PULSE: READY", UDim2.new(0, 12, 0, 92), UDim2.new(1, -24, 0, 36), Color3.fromRGB(96, 224, 255), Enum.Font.Code)
	makeScreenText(sysBg, "RcsText", "RCS: STANDBY | REF: LOCAL", UDim2.new(0, 12, 0, 138), UDim2.new(1, -24, 0, 36), Color3.fromRGB(170, 210, 235), Enum.Font.Code)
end

local function buildBoardingRamp(model: Model, hullRoot: BasePart)
	-- Articulated Rear Boarding Ramp (RampPivot / RampHingeWeld)
	local rampPivot, _ = makePivot("RampPivot", CFrame.new(0, -1.25, 5.2), model, hullRoot, "RampHingeWeld")

	local rampAsm = Instance.new("Folder")
	rampAsm.Name = "RampAssembly"
	rampAsm.Parent = rampPivot

	makePart({ Name = "RampDeck", Size = Vector3.new(3.2, 0.24, 5.2), CFrame = CFrame.new(0, -1.32, 7.8), Color = COL_TITANIUM, Material = Enum.Material.DiamondPlate, Parent = rampAsm, WeldTo = rampPivot })
	makePart({ Name = "RampRailLeft", Size = Vector3.new(0.18, 0.38, 5.1), CFrame = CFrame.new(-1.55, -1.08, 7.8), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = rampAsm, WeldTo = rampPivot })
	makePart({ Name = "RampRailRight", Size = Vector3.new(0.18, 0.38, 5.1), CFrame = CFrame.new(1.55, -1.08, 7.8), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = rampAsm, WeldTo = rampPivot })
	makePart({ Name = "RampStripLightLeft", Size = Vector3.new(0.08, 0.08, 4.6), CFrame = CFrame.new(-1.38, -1.16, 7.8), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = rampAsm, WeldTo = rampPivot })
	makePart({ Name = "RampStripLightRight", Size = Vector3.new(0.08, 0.08, 4.6), CFrame = CFrame.new(1.38, -1.16, 7.8), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = rampAsm, WeldTo = rampPivot })
	for i = 1, 3 do
		makePart({ Name = "RampTread_" .. tostring(i), Size = Vector3.new(2.7, 0.08, 0.28), CFrame = CFrame.new(0, -1.18, 6.2 + (i - 1) * 1.45), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = rampAsm, WeldTo = rampPivot })
	end
	makePart({ Name = "AirlockInnerGlow", Size = Vector3.new(2.4, 1.2, 0.18), CFrame = CFrame.new(0, -0.45, 5.15), Color = Color3.fromRGB(165, 232, 255), Material = Enum.Material.Neon, Transparency = 0.25, CastShadow = false, Parent = model, WeldTo = hullRoot })
end

local function buildLandingGear(model: Model, hullRoot: BasePart)
	-- Articulated 3-Point Retractable Landing Gear
	-- Footpad bottoms sit flush at Y = -5.18 (matching ShipConfig.LandingOffsetY = 5.2)
	local gearFolder = Instance.new("Folder")
	gearFolder.Name = "LandingGear"
	gearFolder.Parent = model

	-- 1. Front Nose Landing Gear (LandingGear/GearJoint_Front)
	local frontPivot, _ = makePivot("GearRoot_Front", CFrame.new(0, -1.32, -6.8), gearFolder, hullRoot, "GearJoint_Front", gearFolder)
	makePart({ Name = "GearHousing_Front", Size = Vector3.new(0.85, 0.65, 0.95), CFrame = CFrame.new(0, -1.65, -6.8), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = gearFolder, WeldTo = frontPivot })
	makePart({ Name = "GearUpperStrut_Front", Shape = Enum.PartType.Cylinder, Size = Vector3.new(2.1, 0.42, 0.42), CFrame = CFrame.new(0, -2.55, -6.92) * CFrame.Angles(math.rad(-6), 0, math.rad(90)), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = gearFolder, WeldTo = frontPivot })
	makePart({ Name = "GearOleoPiston_Front", Shape = Enum.PartType.Cylinder, Size = Vector3.new(1.55, 0.26, 0.26), CFrame = CFrame.new(0, -4.08, -7.08) * CFrame.Angles(math.rad(-6), 0, math.rad(90)), Color = COL_CHROME, Material = Enum.Material.Metal, Reflectance = 0.35, Parent = gearFolder, WeldTo = frontPivot })
	makePart({ Name = "GearTorqueLink_Front", Size = Vector3.new(0.18, 0.85, 0.32), CFrame = CFrame.new(0, -3.55, -6.74) * CFrame.Angles(math.rad(16), 0, 0), Color = COL_GOLD_FOIL, Material = Enum.Material.Metal, Parent = gearFolder, WeldTo = frontPivot })
	makePart({ Name = "GearDragBrace_Front", Size = Vector3.new(0.22, 1.9, 0.22), CFrame = CFrame.new(0, -2.45, -6.12) * CFrame.Angles(math.rad(-34), 0, 0), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = gearFolder, WeldTo = frontPivot })
	makePart({ Name = "GearFootpad_Front", Size = Vector3.new(1.75, 0.34, 2.25), CFrame = CFrame.new(0, -5.01, -7.15), Color = COL_TITANIUM_DARK, Material = Enum.Material.DiamondPlate, Parent = gearFolder, WeldTo = frontPivot })
	makePart({ Name = "GearPadTrim_Front", Size = Vector3.new(1.85, 0.14, 2.35), CFrame = CFrame.new(0, -4.84, -7.15), Color = COL_ACCENT_CYAN, Material = Enum.Material.SmoothPlastic, Parent = gearFolder, WeldTo = frontPivot })

	-- 2 & 3. Rear Port & Starboard Main Landing Gear (GearJoint_RearLeft, GearJoint_RearRight)
	for _, side in { -1, 1 } do
		local tag = if side < 0 then "RearLeft" else "RearRight"
		local pivotPos = Vector3.new(side * 4.75, -1.22, 3.65)
		local pivot, _ = makePivot("GearRoot_" .. tag, CFrame.new(pivotPos), gearFolder, hullRoot, "GearJoint_" .. tag, gearFolder)

		local splay = side * math.rad(-14)
		makePart({ Name = "GearTrunnion_" .. tag, Size = Vector3.new(0.95, 0.65, 1.15), CFrame = CFrame.new(side * 4.75, -1.52, 3.65), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = gearFolder, WeldTo = pivot })
		makePart({ Name = "GearUpperStrut_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(2.25, 0.46, 0.46), CFrame = CFrame.new(side * 5.05, -2.55, 3.72) * CFrame.Angles(0, 0, math.rad(90) + splay), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = gearFolder, WeldTo = pivot })
		makePart({ Name = "GearOleoPiston_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(1.6, 0.30, 0.30), CFrame = CFrame.new(side * 5.42, -4.08, 3.80) * CFrame.Angles(0, 0, math.rad(90) + splay), Color = COL_CHROME, Material = Enum.Material.Metal, Reflectance = 0.35, Parent = gearFolder, WeldTo = pivot })
		makePart({ Name = "GearHydroCyl_" .. tag, Size = Vector3.new(0.22, 1.85, 0.22), CFrame = CFrame.new(side * 4.35, -2.65, 3.65) * CFrame.Angles(0, 0, side * math.rad(28)), Color = COL_GOLD_FOIL, Material = Enum.Material.Metal, Parent = gearFolder, WeldTo = pivot })
		makePart({ Name = "GearFootpad_" .. tag, Size = Vector3.new(2.05, 0.36, 2.65), CFrame = CFrame.new(side * 5.65, -5.00, 3.85), Color = COL_TITANIUM_DARK, Material = Enum.Material.DiamondPlate, Parent = gearFolder, WeldTo = pivot })
		makePart({ Name = "GearPadTrim_" .. tag, Size = Vector3.new(2.15, 0.14, 2.75), CFrame = CFrame.new(side * 5.65, -4.82, 3.85), Color = COL_ACCENT_CYAN, Material = Enum.Material.SmoothPlastic, Parent = gearFolder, WeldTo = pivot })
	end
end

local function attachEnginePlumeEffects(plume: BasePart, isCenter: boolean)
	local light = Instance.new("PointLight")
	light.Name = "PlumeLight"
	light.Color = if isCenter then Color3.fromRGB(115, 228, 255) else Color3.fromRGB(72, 206, 255)
	light.Brightness = 0
	light.Range = if isCenter then 28 else 22
	light.Shadows = false
	light.Parent = plume

	local att0 = Instance.new("Attachment")
	att0.Name = "TrailTop"
	att0.Position = Vector3.new(0, plume.Size.Y * 0.35, 0)
	att0.Parent = plume

	local att1 = Instance.new("Attachment")
	att1.Name = "TrailBottom"
	att1.Position = Vector3.new(0, -plume.Size.Y * 0.35, 0)
	att1.Parent = plume

	local trail = Instance.new("Trail")
	trail.Name = "EngineTrail"
	trail.Attachment0 = att0
	trail.Attachment1 = att1
	trail.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(220, 248, 255)),
		ColorSequenceKeypoint.new(0.25, Color3.fromRGB(70, 212, 255)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(28, 92, 220)),
	})
	trail.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.18),
		NumberSequenceKeypoint.new(0.5, 0.52),
		NumberSequenceKeypoint.new(1, 1),
	})
	trail.WidthScale = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1.0),
		NumberSequenceKeypoint.new(1, 0.08),
	})
	trail.LightEmission = 1
	trail.Lifetime = 0.45
	trail.MinLength = 0.2
	trail.Enabled = false
	trail.Parent = plume

	local sparks = Instance.new("ParticleEmitter")
	sparks.Name = if isCenter then "PulseSparks" else "AfterburnerSparks"
	sparks.EmissionDirection = Enum.NormalId.Back
	sparks.Color = ColorSequence.new(Color3.fromRGB(220, 250, 255), Color3.fromRGB(52, 185, 255))
	sparks.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, if isCenter then 0.55 else 0.38),
		NumberSequenceKeypoint.new(1, 0.04),
	})
	sparks.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.1),
		NumberSequenceKeypoint.new(1, 1),
	})
	sparks.Lifetime = NumberRange.new(0.18, 0.42)
	sparks.Speed = NumberRange.new(28, 56)
	sparks.SpreadAngle = Vector2.new(10, 10)
	sparks.LightEmission = 1
	sparks.Rate = 0
	sparks.Enabled = false
	sparks.Parent = plume
end

local function buildEngines(model: Model, hullRoot: BasePart)
	local engines = Instance.new("Folder")
	engines.Name = "Engines"
	engines.Parent = model

	-- Twin Gimbaled Main Engine Pods (GimbalJoint_Left, GimbalJoint_Right, EnginePlume_Left, EnginePlume_Right)
	for _, side in { -1, 1 } do
		local tag = if side < 0 then "Left" else "Right"
		local xPos = side * 2.35
		local yPos = 0.08

		-- Outer fixed engine nacelle housing
		makePart({ Name = "EngineHousing_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(3.8, 2.25, 2.25), CFrame = CFrame.new(xPos, yPos, 6.8) * CFrame.Angles(0, math.rad(90), 0), Color = COL_TITANIUM, Material = Enum.Material.Metal, Parent = engines, WeldTo = hullRoot })
		makePart({ Name = "EngineCowl_" .. tag, Size = Vector3.new(2.2, 0.52, 3.2), CFrame = CFrame.new(xPos, yPos + 1.05, 6.7), Color = COL_CERAMIC_WARM, Material = Enum.Material.SmoothPlastic, Parent = engines, WeldTo = hullRoot })
		makePart({ Name = "HeatExchanger_" .. tag, Size = Vector3.new(0.32, 0.95, 2.6), CFrame = CFrame.new(xPos + side * 1.15, yPos, 6.9), Color = COL_GOLD_FOIL, Material = Enum.Material.Foil, Parent = engines, WeldTo = hullRoot })

		-- Articulated Gimbal Pivot
		local gimbalPivot, _ = makePivot("GimbalRoot_" .. tag, CFrame.new(xPos, yPos, 8.65), engines, hullRoot, "GimbalJoint_" .. tag, engines)

		-- Gimbaled vectoring nozzle bell + petals + glowing throat
		makePart({ Name = "NozzleBell_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(1.55, 1.92, 1.92), CFrame = CFrame.new(xPos, yPos, 9.35) * CFrame.Angles(0, math.rad(90), 0), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = engines, WeldTo = gimbalPivot })
		makePart({ Name = "NozzleLip_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.36, 2.08, 2.08), CFrame = CFrame.new(xPos, yPos, 10.05) * CFrame.Angles(0, math.rad(90), 0), Color = COL_CHROME, Material = Enum.Material.Metal, Reflectance = 0.25, Parent = engines, WeldTo = gimbalPivot })
		makePart({ Name = "NozzleCoreGlow_" .. tag, Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.35, 1.46, 1.46), CFrame = CFrame.new(xPos, yPos, 9.95) * CFrame.Angles(0, math.rad(90), 0), Color = COL_NEON_CYAN, Material = Enum.Material.Neon, CastShadow = false, Parent = engines, WeldTo = gimbalPivot })

		-- Layered neon plasma cone (EnginePlume_Left / EnginePlume_Right)
		local plume = makePart({
			Name = "EnginePlume_" .. tag,
			Shape = Enum.PartType.Ball,
			Size = Vector3.new(1.38, 1.38, 4.6),
			CFrame = CFrame.new(xPos, yPos, 11.9),
			Color = COL_NEON_CYAN,
			Material = Enum.Material.Neon,
			Transparency = 0.92,
			CastShadow = false,
			Parent = engines,
			WeldTo = gimbalPivot,
		})
		plume:SetAttribute("BasePlumeSize", plume.Size)
		attachEnginePlumeEffects(plume, false)

		-- Inner incandescent shock-diamond plasma core
		local core = makePart({
			Name = "PlumeCore_" .. tag,
			Shape = Enum.PartType.Ball,
			Size = Vector3.new(0.72, 0.72, 2.8),
			CFrame = CFrame.new(xPos, yPos, 11.2),
			Color = COL_NEON_CORE,
			Material = Enum.Material.Neon,
			Transparency = 0.95,
			CastShadow = false,
			Parent = engines,
			WeldTo = gimbalPivot,
		})
		core:SetAttribute("BasePlumeSize", core.Size)
	end

	-- Center Pulse Drive Booster (EnginePlume_Center)
	makePart({ Name = "CenterBoosterHousing", Shape = Enum.PartType.Cylinder, Size = Vector3.new(3.2, 1.85, 1.85), CFrame = CFrame.new(0, 0.35, 7.6) * CFrame.Angles(0, math.rad(90), 0), Color = COL_TITANIUM_DARK, Material = Enum.Material.Metal, Parent = engines, WeldTo = hullRoot })
	makePart({ Name = "CenterBoosterRing", Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.45, 2.02, 2.02), CFrame = CFrame.new(0, 0.35, 9.25) * CFrame.Angles(0, math.rad(90), 0), Color = COL_GOLD_FOIL, Material = Enum.Material.Metal, Parent = engines, WeldTo = hullRoot })
	makePart({ Name = "CenterBoosterGlow", Shape = Enum.PartType.Cylinder, Size = Vector3.new(0.35, 1.35, 1.35), CFrame = CFrame.new(0, 0.35, 9.22) * CFrame.Angles(0, math.rad(90), 0), Color = Color3.fromRGB(145, 232, 255), Material = Enum.Material.Neon, CastShadow = false, Parent = engines, WeldTo = hullRoot })

	local centerPlume = makePart({
		Name = "EnginePlume_Center",
		Shape = Enum.PartType.Ball,
		Size = Vector3.new(1.55, 1.55, 6.2),
		CFrame = CFrame.new(0, 0.35, 12.1),
		Color = Color3.fromRGB(130, 232, 255),
		Material = Enum.Material.Neon,
		Transparency = 1,
		CastShadow = false,
		Parent = engines,
		WeldTo = hullRoot,
	})
	centerPlume:SetAttribute("BasePlumeSize", centerPlume.Size)
	attachEnginePlumeEffects(centerPlume, true)

	local centerCore = makePart({
		Name = "PlumeCore_Center",
		Shape = Enum.PartType.Ball,
		Size = Vector3.new(0.85, 0.85, 3.8),
		CFrame = CFrame.new(0, 0.35, 11.1),
		Color = COL_NEON_CORE,
		Material = Enum.Material.Neon,
		Transparency = 1,
		CastShadow = false,
		Parent = engines,
		WeldTo = hullRoot,
	})
	centerCore:SetAttribute("BasePlumeSize", centerCore.Size)
end

local function buildRCSPods(model: Model, hullRoot: BasePart)
	local rcsFolder = Instance.new("Folder")
	rcsFolder.Name = "RCS"
	rcsFolder.Parent = model

	local specs = {
		{ Name = "RCS_NoseUp", Pos = Vector3.new(0, 0.72, -10.8), Dir = Enum.NormalId.Top },
		{ Name = "RCS_NoseDown", Pos = Vector3.new(0, -0.78, -10.8), Dir = Enum.NormalId.Bottom },
		{ Name = "RCS_NoseLeft", Pos = Vector3.new(-1.85, 0.05, -10.4), Dir = Enum.NormalId.Left },
		{ Name = "RCS_NoseRight", Pos = Vector3.new(1.85, 0.05, -10.4), Dir = Enum.NormalId.Right },
		{ Name = "RCS_WingLeftUp", Pos = Vector3.new(-11.2, -0.35, 5.2), Dir = Enum.NormalId.Top },
		{ Name = "RCS_WingLeftDown", Pos = Vector3.new(-11.2, -0.92, 5.2), Dir = Enum.NormalId.Bottom },
		{ Name = "RCS_WingRightUp", Pos = Vector3.new(11.2, -0.35, 5.2), Dir = Enum.NormalId.Top },
		{ Name = "RCS_WingRightDown", Pos = Vector3.new(11.2, -0.92, 5.2), Dir = Enum.NormalId.Bottom },
	}

	for _, spec in specs do
		local pod = makePart({
			Name = spec.Name,
			Size = Vector3.new(0.42, 0.32, 0.48),
			CFrame = CFrame.new(spec.Pos),
			Color = COL_TITANIUM_DARK,
			Material = Enum.Material.Metal,
			CastShadow = false,
			Parent = rcsFolder,
			WeldTo = hullRoot,
		})
		makePart({
			Name = spec.Name .. "_Nozzle",
			Size = Vector3.new(0.24, 0.24, 0.24),
			CFrame = CFrame.new(spec.Pos),
			Color = Color3.fromRGB(16, 20, 26),
			Material = Enum.Material.Metal,
			CastShadow = false,
			Parent = rcsFolder,
			WeldTo = hullRoot,
		})

		local puff = Instance.new("ParticleEmitter")
		puff.Name = "RCSPuff"
		puff.EmissionDirection = spec.Dir
		puff.Color = ColorSequence.new(Color3.fromRGB(235, 248, 255), Color3.fromRGB(175, 224, 255))
		puff.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.16),
			NumberSequenceKeypoint.new(0.5, 0.42),
			NumberSequenceKeypoint.new(1, 0.72),
		})
		puff.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.18),
			NumberSequenceKeypoint.new(0.6, 0.65),
			NumberSequenceKeypoint.new(1, 1),
		})
		puff.Lifetime = NumberRange.new(0.14, 0.26)
		puff.Speed = NumberRange.new(16, 28)
		puff.SpreadAngle = Vector2.new(14, 14)
		puff.LightEmission = 0.75
		puff.Rate = 55
		puff.Enabled = false
		puff.Parent = pod
	end
end

local function buildNavLightsAndReentry(model: Model, hullRoot: BasePart)
	local navFolder = Instance.new("Folder")
	navFolder.Name = "NavLights"
	navFolder.Parent = model

	local function makeStrobe(name: string, pos: Vector3, col: Color3, range: number)
		local p = makePart({
			Name = name,
			Shape = Enum.PartType.Ball,
			Size = Vector3.new(0.42, 0.42, 0.42),
			CFrame = CFrame.new(pos),
			Color = col,
			Material = Enum.Material.Neon,
			CastShadow = false,
			Parent = navFolder,
			WeldTo = hullRoot,
		})
		local light = Instance.new("PointLight")
		light.Name = "StrobeLight"
		light.Color = col
		light.Brightness = 2.4
		light.Range = range
		light.Shadows = false
		light.Parent = p
		return p
	end

	makeStrobe("StrobePort", Vector3.new(-12.7, 1.15, 6.2), COL_STROBE_RED, 18)
	makeStrobe("StrobeStarboard", Vector3.new(12.7, 1.15, 6.2), COL_STROBE_GREEN, 18)
	makeStrobe("StrobeTail", Vector3.new(0, 2.95, 7.65), COL_STROBE_WHITE, 22)
	makeStrobe("BeaconBelly", Vector3.new(0, -1.62, 1.6), Color3.fromRGB(255, 86, 48), 16)

	-- Twin Landing Floodlights (LandingSpotlightPart with 2 bright SpotLights)
	local spotPart = makePart({
		Name = "LandingSpotlightPart",
		Size = Vector3.new(1.85, 0.36, 0.45),
		CFrame = CFrame.new(0, -1.05, -10.1) * CFrame.Angles(math.rad(-20), 0, 0),
		Color = Color3.fromRGB(238, 246, 255),
		Material = Enum.Material.Neon,
		CastShadow = false,
		Parent = model,
		WeldTo = hullRoot,
	})
	for i = 1, 2 do
		local spot = Instance.new("SpotLight")
		spot.Name = if i == 1 then "LandingSpotLeft" else "LandingSpotRight"
		spot.Face = Enum.NormalId.Front
		spot.Color = Color3.fromRGB(230, 244, 255)
		spot.Brightness = 4.5
		spot.Range = 60
		spot.Angle = 56
		spot.Shadows = false
		spot.Enabled = false
		spot.Parent = spotPart
	end

	-- Atmospheric Re-Entry Plasma Bow-Shock Shield (ReentryNosePart)
	local reentryPart = makePart({
		Name = "ReentryNosePart",
		Shape = Enum.PartType.Ball,
		Size = Vector3.new(8.2, 4.4, 8.6),
		CFrame = CFrame.new(0, 0.05, -10.8),
		Color = COL_REENTRY,
		Material = Enum.Material.Neon,
		Transparency = 1,
		CastShadow = false,
		Parent = model,
		WeldTo = hullRoot,
	})

	local reentryPlume = Instance.new("ParticleEmitter")
	reentryPlume.Name = "ReentryPlume"
	reentryPlume.EmissionDirection = Enum.NormalId.Back
	reentryPlume.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 244, 185)),
		ColorSequenceKeypoint.new(0.35, Color3.fromRGB(255, 132, 36)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(190, 32, 16)),
	})
	reentryPlume.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 2.2),
		NumberSequenceKeypoint.new(0.4, 4.8),
		NumberSequenceKeypoint.new(1, 1.4),
	})
	reentryPlume.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.32),
		NumberSequenceKeypoint.new(0.65, 0.58),
		NumberSequenceKeypoint.new(1, 1),
	})
	reentryPlume.Lifetime = NumberRange.new(0.28, 0.52)
	reentryPlume.Speed = NumberRange.new(45, 85)
	reentryPlume.SpreadAngle = Vector2.new(26, 20)
	reentryPlume.LightEmission = 1
	reentryPlume.Rate = 65
	reentryPlume.Enabled = false
	reentryPlume.Parent = reentryPart

	local reentrySparks = Instance.new("ParticleEmitter")
	reentrySparks.Name = "ReentrySparks"
	reentrySparks.EmissionDirection = Enum.NormalId.Back
	reentrySparks.Color = ColorSequence.new(Color3.fromRGB(255, 240, 170), Color3.fromRGB(255, 90, 24))
	reentrySparks.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.25),
		NumberSequenceKeypoint.new(1, 0.04),
	})
	reentrySparks.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.05),
		NumberSequenceKeypoint.new(1, 1),
	})
	reentrySparks.Lifetime = NumberRange.new(0.25, 0.55)
	reentrySparks.Speed = NumberRange.new(60, 110)
	reentrySparks.SpreadAngle = Vector2.new(32, 24)
	reentrySparks.LightEmission = 1
	reentrySparks.Rate = 45
	reentrySparks.Enabled = false
	reentrySparks.Parent = reentryPart

	local reentryLight = Instance.new("PointLight")
	reentryLight.Name = "ReentryLight"
	reentryLight.Color = COL_REENTRY
	reentryLight.Brightness = 0
	reentryLight.Range = 36
	reentryLight.Shadows = false
	reentryLight.Parent = reentryPart
end

function ShipModelBuilder.BuildShipModel(): Model
	local model = Instance.new("Model")
	model.Name = "StarterStarship"
	model.ModelStreamingMode = Enum.ModelStreamingMode.Persistent

	-- Default ship attributes
	model:SetAttribute("ShipClass", "Vanguard MK-II")
	model:SetAttribute("OwnerUserId", 0)
	model:SetAttribute("PilotUserId", 0)
	model:SetAttribute("ShipState", "Landed")
	model:SetAttribute("PulseActive", false)
	model:SetAttribute("GearDeployed", true)
	model:SetAttribute("RampOpen", false)
	model:SetAttribute("Throttle01", 0)

	-- PrimaryPart: HullRoot (carries BoardPrompt + Flight Constraints)
	local hullRoot = makePart({
		Name = "HullRoot",
		Size = Vector3.new(6.6, 3.0, 17.5),
		CFrame = CFrame.new(0, 0, 0),
		Transparency = 1,
		CanCollide = true,
		CastShadow = false,
		Massless = false,
		Parent = model,
	})
	model.PrimaryPart = hullRoot

	local prompt = Instance.new("ProximityPrompt")
	prompt.Name = "BoardPrompt"
	prompt.ActionText = "Board Vanguard MK-II"
	prompt.ObjectText = "Starship"
	prompt.KeyboardKeyCode = Enum.KeyCode.E
	prompt.GamepadKeyCode = Enum.KeyCode.ButtonX
	prompt.HoldDuration = 0
	prompt.MaxActivationDistance = 26
	prompt.RequiresLineOfSight = false
	prompt.Parent = hullRoot

	local flightAtt = Instance.new("Attachment")
	flightAtt.Name = "FlightAttachment"
	flightAtt.Parent = hullRoot

	local lv = Instance.new("LinearVelocity")
	lv.Name = "LinearVelocity"
	lv.Attachment0 = flightAtt
	lv.VelocityConstraintMode = Enum.VelocityConstraintMode.Vector
	lv.RelativeTo = Enum.ActuatorRelativeTo.World
	lv.MaxForce = 1.5e7
	lv.VectorVelocity = Vector3.zero
	lv.Enabled = false
	lv.Parent = hullRoot

	local ao = Instance.new("AlignOrientation")
	ao.Name = "AlignOrientation"
	ao.Attachment0 = flightAtt
	ao.Mode = Enum.OrientationAlignmentMode.OneAttachment
	ao.RigidityEnabled = false
	ao.MaxTorque = 1.5e7
	ao.Responsiveness = 18
	ao.CFrame = CFrame.new()
	ao.Enabled = false
	ao.Parent = hullRoot

	local vf = Instance.new("VectorForce")
	vf.Name = "VectorForce"
	vf.Attachment0 = flightAtt
	vf.RelativeTo = Enum.ActuatorRelativeTo.World
	vf.ApplyAtCenterOfMass = true
	vf.Force = Vector3.zero
	vf.Enabled = false
	vf.Parent = hullRoot

	-- Build all sub-assemblies
	buildHullAndWings(model, hullRoot)
	buildCockpitAndCanopy(model, hullRoot)
	buildBoardingRamp(model, hullRoot)
	buildLandingGear(model, hullRoot)
	buildEngines(model, hullRoot)
	buildRCSPods(model, hullRoot)
	buildNavLightsAndReentry(model, hullRoot)

	return model
end

function ShipModelBuilder.BuildAndInstall(): Model
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	if not assets then
		assets = Instance.new("Folder")
		assets.Name = "Assets"
		assets.Parent = ReplicatedStorage
	end

	local existing = assets:FindFirstChild("StarterStarship")
	if existing then
		existing:Destroy()
	end

	local ship = ShipModelBuilder.BuildShipModel()
	ship.ModelStreamingMode = Enum.ModelStreamingMode.Persistent
	ship.Parent = assets

	local partCount = 0
	for _, desc in ship:GetDescendants() do
		if desc:IsA("BasePart") then
			partCount += 1
		end
	end
	print(string.format("[ShipModelBuilder] Installed Vanguard MK-II (%d parts) into ReplicatedStorage.Assets.StarterStarship", partCount))
	return ship
end

return ShipModelBuilder

