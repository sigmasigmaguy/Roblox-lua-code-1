--!strict
-- ClimateEffectsController.luau
-- Ground weather on Planet Generator worlds (bodies with a PlanetClimate profile). The local
-- temperature under the camera (latitude + altitude, see PlanetClimate.Weather) drives:
--   cold: falling snow, glittering diamond dust (ice crystals in still, very cold air), blowing
--         spindrift along the ground, a cool colour grade
--   hot:  steam wisps over near-boiling seas, heat shimmer rising off the ground, embers drifting
--         up from glowing rock, falling ash and smoke plumes on lava worlds, a warm colour grade
-- Everything fades out with altitude and off-planet, and is idle on bodies without a climate.

local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")

local ClimateEffectsController = {}

local TEX_SMOKE = "rbxasset://textures/particles/smoke_main.dds"
local TEX_SPARK = "rbxasset://textures/particles/sparkles_main.dds"

local UPDATE_INTERVAL = 0.25
local FADE_ALT_START = 450
local FADE_ALT_END = 2600

local registry: any = nil
local planetMath: any = nil
local climateMod: any = nil

local folder: Folder? = nil
local airPart: Part? = nil -- volume around the camera (falling / floating particles)
local groundPart: Part? = nil -- thin slab on the ground under the camera (rising / blowing)
local cc: ColorCorrectionEffect? = nil
local emitters: { [string]: ParticleEmitter } = {}
local baseRates: { [string]: number } = {}

local lastUpdate = 0
local current: { [string]: number } = {}
local up = Vector3.yAxis
local groundDist = 0
local windDir = Vector3.xAxis
local active = false
local enabled = true

local function ns(a: number, b: number?): NumberSequence
	return NumberSequence.new(a, b or a)
end

local function makePart(name: string, size: Vector3): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	p.Transparency = 1
	p.Size = size
	p.Parent = folder
	return p
end

local function addEmitter(key: string, parent: Part, props: { [string]: any }, rate: number)
	local e = Instance.new("ParticleEmitter")
	e.Name = key
	e.Rate = 0
	e.Shape = Enum.ParticleEmitterShape.Box
	e.ShapeStyle = Enum.ParticleEmitterShapeStyle.Volume
	e.ShapeInOut = Enum.ParticleEmitterShapeInOut.Outward
	e.LockedToPart = false
	for k, v in pairs(props) do
		(e :: any)[k] = v
	end
	e.Parent = parent
	emitters[key] = e
	baseRates[key] = rate
end

local function build()
	if folder then
		return
	end
	local f = Instance.new("Folder")
	f.Name = "ClimateEffects"
	f.Parent = workspace
	folder = f
	airPart = makePart("ClimateAir", Vector3.new(150, 70, 150))
	groundPart = makePart("ClimateGround", Vector3.new(170, 2, 170))
	local air = airPart :: Part
	local ground = groundPart :: Part

	addEmitter("Snow", air, {
		Texture = TEX_SMOKE,
		Color = ColorSequence.new(Color3.fromRGB(250, 252, 255)),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.22, 0.08), NumberSequenceKeypoint.new(1, 0.22, 0.08) }),
		Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(0.1, 0.12),
			NumberSequenceKeypoint.new(0.85, 0.12),
			NumberSequenceKeypoint.new(1, 1),
		}),
		Lifetime = NumberRange.new(7, 11),
		Speed = NumberRange.new(3, 5),
		SpreadAngle = Vector2.new(25, 25),
		RotSpeed = NumberRange.new(-120, 120),
		Rotation = NumberRange.new(0, 360),
		Drag = 0.6,
		LightInfluence = 0.85,
		EmissionDirection = Enum.NormalId.Bottom,
	}, 420)

	addEmitter("DiamondDust", air, {
		Texture = TEX_SPARK,
		Color = ColorSequence.new(Color3.fromRGB(236, 246, 255)),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0), NumberSequenceKeypoint.new(0.5, 0.26, 0.1), NumberSequenceKeypoint.new(1, 0) }),
		Transparency = ns(0.15),
		Lifetime = NumberRange.new(4, 7),
		Speed = NumberRange.new(0.2, 0.8),
		SpreadAngle = Vector2.new(180, 180),
		RotSpeed = NumberRange.new(-40, 40),
		Drag = 1,
		LightEmission = 1,
		LightInfluence = 0.3,
		Brightness = 2.5,
	}, 160)

	addEmitter("Spindrift", ground, {
		Texture = TEX_SMOKE,
		Color = ColorSequence.new(Color3.fromRGB(244, 248, 255)),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 2), NumberSequenceKeypoint.new(1, 9, 2) }),
		Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(0.25, 0.78),
			NumberSequenceKeypoint.new(1, 1),
		}),
		Lifetime = NumberRange.new(2.5, 4),
		Speed = NumberRange.new(1, 3),
		SpreadAngle = Vector2.new(15, 15),
		Rotation = NumberRange.new(0, 360),
		RotSpeed = NumberRange.new(-30, 30),
		LightInfluence = 0.9,
		EmissionDirection = Enum.NormalId.Top,
	}, 60)

	addEmitter("Steam", ground, {
		Texture = TEX_SMOKE,
		Color = ColorSequence.new(Color3.fromRGB(236, 240, 242)),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 5), NumberSequenceKeypoint.new(1, 18, 4) }),
		Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(0.3, 0.82),
			NumberSequenceKeypoint.new(1, 1),
		}),
		Lifetime = NumberRange.new(5, 8),
		Speed = NumberRange.new(1.5, 3),
		SpreadAngle = Vector2.new(20, 20),
		Rotation = NumberRange.new(0, 360),
		RotSpeed = NumberRange.new(-15, 15),
		LightInfluence = 0.9,
		EmissionDirection = Enum.NormalId.Top,
	}, 26)

	addEmitter("HeatHaze", ground, {
		Texture = TEX_SMOKE,
		Color = ColorSequence.new(Color3.fromRGB(255, 238, 214)),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 6), NumberSequenceKeypoint.new(1, 16, 3) }),
		Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(0.35, 0.93),
			NumberSequenceKeypoint.new(1, 1),
		}),
		Lifetime = NumberRange.new(2, 3.5),
		Speed = NumberRange.new(3, 6),
		SpreadAngle = Vector2.new(10, 10),
		Rotation = NumberRange.new(0, 360),
		RotSpeed = NumberRange.new(-60, 60),
		LightInfluence = 0.6,
		EmissionDirection = Enum.NormalId.Top,
	}, 40)

	addEmitter("Embers", ground, {
		Texture = TEX_SPARK,
		Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 214, 120)),
			ColorSequenceKeypoint.new(0.5, Color3.fromRGB(255, 120, 40)),
			ColorSequenceKeypoint.new(1, Color3.fromRGB(150, 30, 10)),
		}),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.3, 0.1), NumberSequenceKeypoint.new(1, 0) }),
		Transparency = ns(0),
		Lifetime = NumberRange.new(3, 6),
		Speed = NumberRange.new(3, 9),
		SpreadAngle = Vector2.new(30, 30),
		RotSpeed = NumberRange.new(-200, 200),
		Drag = 0.4,
		LightEmission = 1,
		LightInfluence = 0,
		Brightness = 6,
		EmissionDirection = Enum.NormalId.Top,
	}, 90)

	addEmitter("Ash", air, {
		Texture = TEX_SMOKE,
		Color = ColorSequence.new(Color3.fromRGB(70, 64, 62)),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.3, 0.12), NumberSequenceKeypoint.new(1, 0.3, 0.12) }),
		Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(0.15, 0.25),
			NumberSequenceKeypoint.new(0.85, 0.25),
			NumberSequenceKeypoint.new(1, 1),
		}),
		Lifetime = NumberRange.new(7, 11),
		Speed = NumberRange.new(1, 2.5),
		SpreadAngle = Vector2.new(40, 40),
		Rotation = NumberRange.new(0, 360),
		RotSpeed = NumberRange.new(-90, 90),
		Drag = 0.8,
		LightInfluence = 1,
		EmissionDirection = Enum.NormalId.Bottom,
	}, 220)

	addEmitter("Smoke", ground, {
		Texture = TEX_SMOKE,
		Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, Color3.fromRGB(96, 60, 44)),
			ColorSequenceKeypoint.new(0.3, Color3.fromRGB(58, 52, 50)),
			ColorSequenceKeypoint.new(1, Color3.fromRGB(40, 38, 38)),
		}),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 10), NumberSequenceKeypoint.new(1, 46, 8) }),
		Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(0.2, 0.62),
			NumberSequenceKeypoint.new(1, 1),
		}),
		Lifetime = NumberRange.new(9, 14),
		Speed = NumberRange.new(5, 9),
		SpreadAngle = Vector2.new(8, 8),
		Rotation = NumberRange.new(0, 360),
		RotSpeed = NumberRange.new(-10, 10),
		LightInfluence = 0.8,
		EmissionDirection = Enum.NormalId.Top,
	}, 7)

	local c = Instance.new("ColorCorrectionEffect")
	c.Name = "ClimateColorGrade"
	c.Enabled = false
	c.Parent = Lighting
	cc = c
end

local function setAllRates(scale: number)
	for key, e in pairs(emitters) do
		local i = current[key] or 0
		e.Rate = baseRates[key] * i * scale
		e.Enabled = e.Rate > 0.05
	end
end

local function idle()
	if active then
		active = false
		table.clear(current)
		setAllRates(0)
		if cc then
			cc.Enabled = false
		end
	end
end

local function evaluate(camPos: Vector3)
	if not registry or not climateMod or not enabled then
		idle()
		return
	end
	local body = registry.GetNearestBody(camPos, false)
	if type(body) ~= "table" or body.Climate == nil or not body.IsSpherical then
		idle()
		return
	end
	local worldCF: CFrame = if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(body.Center)
	local localPos = worldCF:PointToObjectSpace(camPos)
	local dist = localPos.Magnitude
	if dist < 1 then
		idle()
		return
	end
	local dir = localPos / dist
	local rawR: number = body.Radius
	if planetMath and planetMath.SampleRawRadius then
		local ok, r = pcall(planetMath.SampleRawRadius, body, dir)
		if ok and type(r) == "number" then
			rawR = r
		end
	end
	local surfR = rawR
	if body.HasOcean and body.OceanRadius and surfR < body.OceanRadius then
		surfR = body.OceanRadius
	end
	groundDist = dist - surfR
	local fade = 1 - math.clamp((groundDist - FADE_ALT_START) / (FADE_ALT_END - FADE_ALT_START), 0, 1)
	if fade <= 0.001 then
		idle()
		return
	end
	local datum: number = body.TerrainDatum or body.OceanRadius or body.Radius
	local elev01 = (rawR - datum) / math.max(body.MaxElevation or 82, 1)
	local w = climateMod.Weather(body.Climate, dir.Y, elev01, body.AtmosphereParams)
	up = worldCF:VectorToWorldSpace(dir)

	-- slowly veering surface wind (tangent to the ground)
	local t = os.clock() * 0.03
	local raw = Vector3.new(math.noise(t, 1.7, dir.X * 3), math.noise(t, 5.3, dir.Y * 3), math.noise(t, 9.1, dir.Z * 3))
	local tangent = raw - up * raw:Dot(up)
	if tangent.Magnitude > 1e-3 then
		windDir = tangent.Unit
	end

	local nearGround = 1 - math.clamp((groundDist - 60) / 260, 0, 1)
	-- Earth-like worlds: snow falls from the live weather (WeatherController) instead
	local wxOk, wxMod = pcall(function()
		return require(game:GetService("ReplicatedStorage").Shared.WeatherSystem :: ModuleScript)
	end)
	local liveWx = wxOk and wxMod.IsEnabled(body)
	current.Snow = if liveWx then 0 else w.Snow * fade
	current.DiamondDust = w.DiamondDust * (1 - w.Snow * 0.6) * fade
	current.Spindrift = w.Spindrift * nearGround
	current.Steam = w.Steam * nearGround
	current.HeatHaze = w.HeatHaze * nearGround * (1 - w.Embers * 0.4)
	current.Embers = w.Embers * nearGround
	current.Ash = w.Ash * fade
	current.Smoke = w.Ash * nearGround
	current.LocalK = w.LocalK
	active = true
	setAllRates(1)

	if cc then
		local cold = w.Cold * fade
		local hot = w.Hot * fade
		cc.Enabled = (cold + hot) > 0.01
		local tint = Color3.new(1, 1, 1):Lerp(Color3.fromRGB(226, 238, 255), cold * 0.7)
		tint = tint:Lerp(Color3.fromRGB(255, 228, 206), hot * 0.75)
		cc.TintColor = tint
		cc.Saturation = -0.14 * cold + 0.06 * hot
		cc.Contrast = 0.04 * cold + 0.08 * hot
		cc.Brightness = 0.02 * cold
	end

	-- per-emitter physics follows the local vertical and the wind
	local e = emitters
	if e.Snow then
		e.Snow.Acceleration = -up * 1.2 + windDir * 2.0
	end
	if e.DiamondDust then
		e.DiamondDust.Acceleration = windDir * 0.4
	end
	if e.Spindrift then
		e.Spindrift.Acceleration = windDir * 16 - up * 0.5
	end
	if e.Steam then
		e.Steam.Acceleration = up * 1.5 + windDir * 1.2
	end
	if e.HeatHaze then
		e.HeatHaze.Acceleration = up * 2
	end
	if e.Embers then
		e.Embers.Acceleration = up * 2.5 + windDir * 3
	end
	if e.Ash then
		e.Ash.Acceleration = -up * 0.6 + windDir * 1.5
	end
	if e.Smoke then
		e.Smoke.Acceleration = up * 1.2 + windDir * 2.5
	end
end

local function onRender()
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local camPos = cam.CFrame.Position
	local now = os.clock()
	if now - lastUpdate >= UPDATE_INTERVAL then
		lastUpdate = now
		local ok, err = pcall(evaluate, camPos)
		if not ok then
			warn("[ClimateEffects] " .. tostring(err))
			idle()
		end
	end
	if not active or not airPart or not groundPart then
		return
	end
	-- keep the emitter volumes on the camera, aligned with the local vertical
	local look = cam.CFrame.LookVector
	local fwd = look - up * look:Dot(up)
	if fwd.Magnitude < 1e-3 then
		fwd = up:Cross(Vector3.xAxis)
		if fwd.Magnitude < 1e-3 then
			fwd = up:Cross(Vector3.zAxis)
		end
	end
	fwd = fwd.Unit
	local right = fwd:Cross(up).Unit
	local basis = CFrame.fromMatrix(Vector3.zero, right, up, -fwd)
	;(airPart :: Part).CFrame = basis + (camPos + up * 18 + fwd * 30)
	local g = math.max(groundDist, 0)
	;(groundPart :: Part).CFrame = basis + (camPos - up * (g - 1.5) + fwd * 40)
end

-- ---------------------------------------------------------------------------------------------
-- Glow of hot worlds seen from space. A textured MeshPart can't glow (Neon ignores the texture and
-- SurfaceAppearance emission didn't take the baked EditableImage), so each hot world gets a sparse
-- Neon shell: vertex-coloured ribbons only where the surface is lava or glowing rock, riding just
-- above its globe. Strong on the night side, faint over the sunlit side.
-- ---------------------------------------------------------------------------------------------
local AssetService = game:GetService("AssetService")
local GLOW_N_MAX = 64
local GLOW_MAX_TRIS = 6000 -- keeps each shell to a few % of the shared EditableMesh budget
local glowShells: { [string]: MeshPart } = {}
local glowFixedMeshes: { [string]: EditableMesh } = {} -- the baked meshes the shells draw (kept alive)
-- The atmosphere dome around the camera paints planets' night sides; shells are drawn scaled toward
-- the camera (same on-screen size) so they sort in front of it.
local GLOW_DRAW_DIST = 420
local glowGeneration = 0
local glowBuildingMesh: EditableMesh? = nil -- freed if a build errors part-way

local function clearGlowShells()
	for _, p in pairs(glowShells) do
		pcall(function()
			p:Destroy()
		end)
	end
	table.clear(glowShells)
	for _, m in pairs(glowFixedMeshes) do
		pcall(function()
			m:Destroy()
		end)
	end
	table.clear(glowFixedMeshes)
end

local function buildGlowShell(id: string, body: any, generation: number)
	local c = body.Climate
	if not (c and (c.Glow or 0) > 0.02) or not planetMath then
		return
	end
	local okM, em = pcall(function()
		return AssetService:CreateEditableMesh({ FixedSize = false })
	end)
	if not okM or not em then
		return
	end
	local mesh: EditableMesh = em
	glowBuildingMesh = mesh
	local glowGain = 0.55 + 0.45 * c.Glow
	-- glow amount from the surface colour: lava and glowing rock are strongly red-orange, baked or
	-- dark rock is not, so this gives a smooth fall-off at the edge of each lava field
	local function glowOf(d: Vector3): (number, Color3)
		local okS, _, cs, isOcean, _, biome = pcall(planetMath.SampleSurface, body, d, true)
		if not okS or isOcean or typeof(cs) ~= "Color3" then
			return 0, Color3.new()
		end
		local k = math.clamp((cs.R - cs.B - 0.25) / 0.35, 0, 1)
		if biome == "Lava" then
			k = math.max(k, 0.9) -- white-hot lava is not very red but glows the most
		end
		return k, cs
	end
	-- cube-sphere grid (no pole pinching); resolution picked so the glowing area fits the triangle cap
	local cov = 0
	local rng = Random.new(7)
	for _ = 1, 400 do
		if glowOf(rng:NextUnitVector()) > 0.05 then
			cov += 1
		end
	end
	-- fringe cells around each glowing patch are drawn too, so leave plenty of headroom
	cov = math.clamp(cov / 400 * 2.0, 0.05, 1)
	local N = math.clamp(math.floor(math.sqrt(GLOW_MAX_TRIS / (12 * cov))), 12, GLOW_N_MAX)
	local FACES = {
		{ Vector3.xAxis, Vector3.yAxis, Vector3.zAxis },
		{ -Vector3.xAxis, Vector3.zAxis, Vector3.yAxis },
		{ Vector3.yAxis, Vector3.zAxis, Vector3.xAxis },
		{ -Vector3.yAxis, Vector3.xAxis, Vector3.zAxis },
		{ Vector3.zAxis, Vector3.xAxis, Vector3.yAxis },
		{ -Vector3.zAxis, Vector3.yAxis, Vector3.xAxis },
	}
	local stride = (N + 1) * (N + 1)
	local samples: { [number]: { any } } = {}
	local verts: { [number]: number } = {}
	local colorIds: { [number]: number } = {}
	local function keyOf(f: number, i: number, j: number): number
		return (f - 1) * stride + j * (N + 1) + i
	end
	local function dirOf(f: number, i: number, j: number): Vector3
		local fb = FACES[f]
		local u = i / N * 2 - 1
		local v = j / N * 2 - 1
		-- equal-angle warp keeps the cells nearly square
		u = math.tan(u * math.pi / 4)
		v = math.tan(v * math.pi / 4)
		return (fb[1] + fb[2] * u + fb[3] * v).Unit
	end
	local function sample(f: number, i: number, j: number): { any }
		local key = keyOf(f, i, j)
		local s = samples[key]
		if s then
			return s
		end
		local k, col = glowOf(dirOf(f, i, j))
		s = { k, col }
		samples[key] = s
		return s
	end
	local function vid(f: number, i: number, j: number): number
		local key = keyOf(f, i, j)
		local v = verts[key]
		if v then
			return v
		end
		v = mesh:AddVertex(dirOf(f, i, j) * 0.5)
		verts[key] = v
		return v
	end
	local function colorOf(f: number, i: number, j: number): number
		local key = keyOf(f, i, j)
		local cid = colorIds[key]
		if cid then
			return cid
		end
		local s = sample(f, i, j)
		local k: number = s[1]
		local col: Color3 = s[2]
		local m = k * (0.35 + 0.45 * k) * glowGain
		cid = mesh:AddColor(Color3.new(math.clamp(col.R * m, 0, 1), math.clamp(col.G * m, 0, 1), math.clamp(col.B * m, 0, 1)), 1)
		colorIds[key] = cid
		return cid
	end
	local faces = 0
	for f = 1, 6 do
		for j = 0, N - 1 do
			for i = 0, N - 1 do
				local k00, k10, k01, k11 = sample(f, i, j)[1], sample(f, i + 1, j)[1], sample(f, i, j + 1)[1], sample(f, i + 1, j + 1)[1]
				if math.max(k00, k10, k01, k11) > 0.12 and faces < GLOW_MAX_TRIS then
					local a, b, c, d = vid(f, i, j), vid(f, i + 1, j), vid(f, i, j + 1), vid(f, i + 1, j + 1)
					local ca, cb, cc, cd = colorOf(f, i, j), colorOf(f, i + 1, j), colorOf(f, i, j + 1), colorOf(f, i + 1, j + 1)
					local f1 = mesh:AddTriangle(a, b, c)
					mesh:SetFaceColors(f1, { ca, cb, cc })
					local f2 = mesh:AddTriangle(b, d, c)
					mesh:SetFaceColors(f2, { cb, cd, cc })
					faces += 2
				end
			end
			if j % 3 == 2 then
				task.wait()
				if generation ~= glowGeneration then
					mesh:Destroy()
					return
				end
			end
		end
	end
	if faces > 0 then
		-- tiny anchor triangles at the six poles of the unit sphere, so the mesh bounds are the whole
		-- sphere (a sparse shell would otherwise be resized around its own off-centre bounding box)
		local black = mesh:AddColor(Color3.new(), 1)
		for _, p in { Vector3.xAxis, -Vector3.xAxis, Vector3.yAxis, -Vector3.yAxis, Vector3.zAxis, -Vector3.zAxis } do
			local t1 = if math.abs(p.X) > 0.5 then Vector3.yAxis else Vector3.xAxis
			local t2 = p:Cross(t1)
			local a0 = mesh:AddVertex(p * 0.5)
			local a1 = mesh:AddVertex(p * 0.5 + t1 * 0.0004)
			local a2 = mesh:AddVertex(p * 0.5 + t2 * 0.0004)
			local fa = mesh:AddTriangle(a0, a1, a2)
			mesh:SetFaceColors(fa, { black, black, black })
		end
	end
	if faces == 0 then
		mesh:Destroy()
		return
	end
	-- bake to FixedSize (a live dynamic mesh holds ~1/8 of the shared budget); keep the baked copy
	local okF, fixed = pcall(function()
		return AssetService:CreateEditableMeshAsync(Content.fromObject(mesh), { FixedSize = true })
	end)
	mesh:Destroy()
	glowBuildingMesh = nil
	if not okF or not fixed then
		return
	end
	local okP, mp = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(fixed))
	end)
	if not okP or not mp or generation ~= glowGeneration then
		if okP and mp then
			mp:Destroy()
		end
		fixed:Destroy()
		if not okP then
			warn("[ClimateEffects] glow shell failed for " .. id .. ": " .. tostring(mp))
		end
		return
	end
	glowFixedMeshes[id] = fixed
	local part: MeshPart = mp
	part.Name = "LavaGlow_" .. id
	part.Material = Enum.Material.Neon
	part.Color = Color3.new(1, 1, 1)
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.Parent = folder
	glowShells[id] = part
end

local function rebuildGlowShells()
	glowGeneration += 1
	local generation = glowGeneration
	clearGlowShells()
	if not registry or type(registry.Bodies) ~= "table" then
		return
	end
	task.spawn(function()
		task.wait(10) -- let the renderers rebuild the globes first; they need the shared budget more
		-- the ground streamer fills whatever budget is free near the surface, so a bake can fail;
		-- missing shells are retried for a few minutes (they succeed once the camera leaves the ground)
		for _ = 1, 25 do
		local missing = 0
		for id, body in pairs(registry.Bodies) do
			if generation ~= glowGeneration then
				return
			end
			if type(body) == "table" and body.Climate and body.IsSpherical and (body.Climate.Glow or 0) > 0.02 and not glowShells[id] then
				missing += 1
				local ok, err = pcall(buildGlowShell, id, body, generation)
				if glowBuildingMesh then
					pcall(function()
						(glowBuildingMesh :: EditableMesh):Destroy()
					end)
					glowBuildingMesh = nil
				end
				if not ok then
					warn("[ClimateEffects] glow shell error: " .. tostring(err))
				end
			end
		end
		if missing == 0 then
			return
		end
		task.wait(12)
		if generation ~= glowGeneration then
			return
		end
		end
	end)
end

local function placeGlowShells()
	local cam = workspace.CurrentCamera
	if not cam or next(glowShells) == nil then
		return
	end
	local planets = workspace:FindFirstChild("ClientPlanets")
	local sunDir = Lighting:GetSunDirection()
	local camPos = cam.CFrame.Position
	for id, part in pairs(glowShells) do
		local globe = planets and planets:FindFirstChild("Globe_" .. id) :: BasePart?
		if globe and globe.Transparency < 1 and enabled then
			local toCam = camPos - globe.Position
			local s = math.min(1, GLOW_DRAW_DIST / math.max(toCam.Magnitude, 1))
			local gs = globe.Size * (1.004 * s)
			if (part.Size - gs).Magnitude > gs.X * 0.002 then
				part.Size = gs
			end
			part.CFrame = globe.CFrame.Rotation + (camPos - toCam * s)
			local lit = if toCam.Magnitude > 1 then toCam.Unit:Dot(sunDir) else 0
			-- fully gone by the time most of the visible disc is sunlit (the baked texture shows the lava there)
			local tr = 0.1 + 0.9 * math.clamp((lit + 0.2) / 0.55, 0, 1)
			if math.abs(part.Transparency - tr) > 0.01 then
				part.Transparency = tr
			end
		elseif part.Transparency < 1 then
			part.Transparency = 1
		end
	end
end

function ClimateEffectsController.SetEnabled(on: boolean)
	enabled = on
	if not on then
		idle()
	end
end

function ClimateEffectsController.IsEnabled(): boolean
	return enabled
end

-- Current effect strengths (0..1 each), for QA
function ClimateEffectsController.GetState(): { [string]: number }
	local out = table.clone(current)
	out.GroundDist = groundDist
	return out
end

function ClimateEffectsController.Init(deps: { [string]: any })
	registry = deps.PlanetRegistry
	planetMath = deps.SphericalPlanetMath
	local shared = game:GetService("ReplicatedStorage"):WaitForChild("Shared")
	climateMod = require(shared:WaitForChild("PlanetClimate") :: ModuleScript)
	build()
	RunService:BindToRenderStep("ClimateEffects", Enum.RenderPriority.Camera.Value + 5, onRender)
	-- QA hook: workspace.ClimateEffects.ClimateQA:Invoke() returns the live effect strengths
	local qa = Instance.new("BindableFunction")
	qa.Name = "ClimateQA"
	qa.OnInvoke = function()
		return ClimateEffectsController.GetState()
	end
	qa.Parent = folder
	-- hot worlds glow on their night side from space
	RunService.RenderStepped:Connect(function()
		local ok, err = pcall(placeGlowShells)
		if not ok then
			warn("[ClimateEffects] " .. tostring(err))
		end
	end)
	if registry and typeof(registry.SystemRegenerated) == "Instance" then
		registry.SystemRegenerated.Event:Connect(rebuildGlowShells)
	end
	rebuildGlowShells()
end

return ClimateEffectsController

