--!strict
-- VolumetricCloudField.luau
-- Near-field volumetric cumulus around the camera, for the cloudy planet the camera is close to.
--
-- Each cloud is a cluster of overlapping, camera-facing "gas puff" quads. The puff texture is a
-- 16-frame flipbook of evolving 3D-noise billows with light-from-above self-shadowing baked in
-- (bright tops, grey flat bases, thin silver edges). Every puff lives a slow life of its own:
-- it fades in, breathes, drifts and rolls a little, fades out and is reborn with a new frame, so a
-- cloud's silhouette keeps churning and deforming like real convection instead of being a static
-- sprite. Clouds are placed on a cube-sphere lattice in the rotating cloud layer's frame using the
-- same weather pattern as the orbital cloud shell, so the clouds you fly through are the clouds you
-- see from orbit, and they drift with that layer.
--
-- Rendering notes (engine behaviour this relies on):
--   * Puffs are transparent MeshParts (Transparency >= 0.02 so texture alpha blends). Decals,
--     particles and billboards draw before every transparent part and would sit under the sky dome.
--   * Transparent parts are depth-sorted by their geometry bounds. The sky dome is split into pieces
--     whose bounds stay >= ~340 studs from the camera (AtmosphereScatterRenderer), so puffs closer
--     than that draw in front of the sky. Puffs farther than DRAW_R are drawn on the same line of
--     sight at DRAW_R with their size scaled by the same factor (identical on screen).

local AssetService = game:GetService("AssetService")

local M = {}

local CELL = 650 -- studs between cloud sites on the deck
local FIELD_RADIUS = 7200 -- studs (along the deck) around the camera's sub-point
-- Puffs closer than NEAR_TRUE are drawn where they are. Farther ones are drawn on their line of
-- sight, scaled, at a distance that grows smoothly toward DRAW_MAX (the sky dome's small pieces sort
-- deeper than that). The mapping keeps distance ORDER, so the engine's back-to-front sort of
-- transparent parts stays correct between puffs and clouds (no swapping or popping).
local NEAR_TRUE = 120
local DRAW_MAX = 330
local DRAW_FALLOFF = 2600

-- ===== Settings you can tune =====
local SILVER_LINING = 0.8 -- glow on cloud edges when you look toward the sun
local SUN_ROLL = 2.5 -- how far each puff's lit side turns toward the sun (0 = always lit from above)
local INSIDE_FOG_DENSITY = 0.6 -- read by AtmosphereController while you are inside a cloud
M.INSIDE_FOG_DENSITY = INSIDE_FOG_DENSITY
-- ==================================
local MAX_PUFFS = 1500
local NEAR_LOD = 2600 -- clouds closer than this get the full puff count
local FAR_PUFFS = 6
local HAZE_NEAR, HAZE_FAR = 1200, 6500 -- aerial perspective: far clouds melt into the horizon haze
local TEX_SIZE = 512
local GRID = 4 -- flipbook grid (frames = GRID * GRID)
local PARK = CFrame.new(0, -95000, 0)
local MIN_T = 0.02 -- below this the engine takes the opaque path and alpha becomes a cutout
local REBUILD_MOVE = CELL * 0.4
-- Amortised updates: puffs farther than this, while the camera is (nearly) still, are refreshed
-- every SKIP_EVERY frames, staggered so the work is spread evenly (their motion is slow and tiny).
local FAR_SKIP_D = 900
local SKIP_EVERY = 3
local frameNo = 0

type Puff = {
	Part: MeshPart?,
	Frame: number,
	Side: number, -- 1: normal leans toward the camera (sun behind you), 2: away (sun ahead)
	FwdQ: number,
	Off: Vector3, -- offset in the cloud frame (X/Z tangent, Y up)
	Size: number,
	Shade: number,
	Life: number,
	Period: number,
	Ph: number,
	DrawSize: number,
	ColorVer: number,
	LastTr: number,
	Stretch: number, -- width / height of the quad (anvils, sheets, cirrus streaks)
	AlphaK: number,
	LastD: number?, -- distance at the last full update
	LastCam: Vector3?, -- camera position at the last full update
}

type Cloud = {
	Key: number,
	Form: number,
	Streak: number,
	LocalCF: CFrame, -- in the cloud layer's rotating frame, at the deck
	W: number,
	H: number,
	Puffs: { Puff },
	Born: number,
	Dying: number?,
	Near: boolean,
	Dens: number,
	GroundY: number, -- terrain height under the cloud, in the cloud frame (Y up from the base)
	Vis: number, -- 0..1 line-of-sight visibility past terrain (smoothed)
	VisT: number,
	NextCheck: number,
}

local folder: Folder? = nil
local puffEI: EditableImage? = nil
local frameProtos: { MeshPart } = {}
local framePools: { { MeshPart } } = {}
local frameCount = 0
local sideCount = 1
local texReady = false
local initDone = false

local clouds: { [number]: Cloud } = {}
local cloudList: { Cloud } = {}
local livePuffs = 0
local lastBuildPos: Vector3? = nil
local lastLayerCF: CFrame? = nil
local lastBodyId: string? = nil
local fieldAlpha = 0
local clock = 0
local tintVer = 0
local lastTint = Color3.new(-1, -1, -1)
local lastProbe = 0
local insideFactor = 0 -- 0..1, how deep the camera is inside a cloud (drives the fly-through mist)
local nearFactor = 0 -- 0..1, softer: how close the camera is to a cloud (approach haze)
local insideColor = Color3.new(0.8, 0.82, 0.86)

-- Fly-through mist: unlit sheets across the view at a few depths (the Atmosphere's fog is lit by
-- the starfield skybox and goes black). Far sheet = approach haze, all three = inside the cloud.
local HAZE_SHEETS = { { D = 140, A = 0.6, Ap = 0.4 }, { D = 36, A = 0.5, Ap = 0 }, { D = 5, A = 0.4, Ap = 0 } }
local hazeParts: { Part } = {}
local hazeShown = false
local function makeHazeSheets(parent: Instance)
	for i = 1, #HAZE_SHEETS do
		local p = Instance.new("Part")
		p.Name = "CloudMist" .. i
		p.Anchored = true
		p.CanCollide = false
		p.CanQuery = false
		p.CanTouch = false
		p.CastShadow = false
		p.Material = Enum.Material.Neon
		p.Transparency = 1
		p.Size = Vector3.new(4, 4, 0.05)
		p.CFrame = CFrame.new(0, -95000, 0)
		p.Parent = parent
		hazeParts[i] = p
	end
end

local function updateHazeSheets(inside: number, near: number, col: Color3)
	local cam = workspace.CurrentCamera
	if not cam or #hazeParts == 0 then
		return
	end
	if inside < 0.01 and near < 0.01 then
		if hazeShown then
			for _, p in ipairs(hazeParts) do
				p.Transparency = 1
				p.CFrame = CFrame.new(0, -95000, 0)
			end
			hazeShown = false
		end
		return
	end
	hazeShown = true
	local ccf = cam.CFrame
	local vp = cam.ViewportSize
	local tanY = math.tan(math.rad(cam.FieldOfView) * 0.5)
	local aspect = if vp.Y > 0 then vp.X / vp.Y else 1.8
	-- Neon is unlit and reads brighter than lit plastic: scale the colour down a little
	local nc = Color3.new(col.R * 0.8, col.G * 0.8, col.B * 0.82)
	for i, sh in ipairs(HAZE_SHEETS) do
		local p = hazeParts[i]
		local a = math.max(inside * sh.A, near * sh.Ap)
		if i == 3 then
			a = sh.A * inside * inside
		end
		local hgt = 2 * sh.D * tanY * 1.15
		p.Size = Vector3.new(hgt * aspect, hgt, 0.05)
		p.CFrame = ccf * CFrame.new(0, 0, -sh.D)
		p.Color = nc
		p.Transparency = 1 - math.clamp(a, 0, 0.95)
	end
end

local noise = math.noise
local sqrt, exp, max, min, clamp, floor, sin, cos = math.sqrt, math.exp, math.max, math.min, math.clamp, math.floor, math.sin, math.cos

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

------------------------------------------------------------------------------------------------
-- Assets
------------------------------------------------------------------------------------------------
local function makeQuadProto(frame: number, grid: number, side: number): MeshPart?
	local okM, em = pcall(function()
		return AssetService:CreateEditableMesh({})
	end)
	if not okM or not em then
		return nil
	end
	local e: EditableMesh = em
	local fx = frame % grid
	local fy = frame // grid
	local u0, u1 = fx / grid, (fx + 1) / grid
	local v0, v1 = fy / grid, (fy + 1) / grid
	local okB = pcall(function()
		local a = e:AddVertex(Vector3.new(-0.5, -0.5, 0))
		local b = e:AddVertex(Vector3.new(0.5, -0.5, 0))
		local c = e:AddVertex(Vector3.new(0.5, 0.5, 0))
		local d = e:AddVertex(Vector3.new(-0.5, 0.5, 0))
		-- The quad always faces the camera, so a face normal would make the engine light puffs by the
		-- view direction (looking toward a low sun every card faces away from it and goes dark).
		-- The normal is half "quad up" and half along the view axis: toward the camera for side 1,
		-- away from it for side 2. Each frame the quad's up is turned toward the sun and the side
		-- whose view-axis half faces the sun is used, so N.L stays >= ~0.7 from every angle; the two
		-- sides give the same N.L where they swap (sun square to the view), so the swap is invisible.
		local n = e:AddNormal(Vector3.new(0, 0.7071, if side == 2 then -0.7071 else 0.7071))
		local ua = e:AddUV(Vector2.new(u0, v1))
		local ub = e:AddUV(Vector2.new(u1, v1))
		local uc = e:AddUV(Vector2.new(u1, v0))
		local ud = e:AddUV(Vector2.new(u0, v0))
		local f1 = e:AddTriangle(a, b, c)
		local f2 = e:AddTriangle(a, c, d)
		e:SetFaceUVs(f1, { ua, ub, uc })
		e:SetFaceUVs(f2, { ua, uc, ud })
		e:SetFaceNormals(f1, { n, n, n })
		e:SetFaceNormals(f2, { n, n, n })
	end)
	if not okB then
		pcall(function() e:Destroy() end)
		return nil
	end
	-- FixedSize copy is far cheaper against the shared EditableMesh budget
	local src: EditableMesh = e
	local okF, fixed = pcall(function()
		return AssetService:CreateEditableMeshAsync(Content.fromObject(e), { FixedSize = true })
	end)
	if okF and fixed then
		pcall(function() e:Destroy() end)
		src = fixed
	end
	local okP, part = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(src))
	end)
	if not okP or not part then
		return nil
	end
	local mp = part :: MeshPart
	mp.Name = "CloudPuff"
	mp.Anchored = true
	mp.CanCollide = false
	mp.CanQuery = false
	mp.CanTouch = false
	mp.CastShadow = false
	mp.Material = Enum.Material.SmoothPlastic
	mp.Reflectance = 0
	mp.DoubleSided = true
	mp.Transparency = 1
	mp.Size = Vector3.new(1, 1, 0.05)
	return mp
end

-- 16 evolving billow frames, lit from above (texture up = sky), alpha with soft wispy edges.
local function fbm(x: number, y: number, z: number): number
	local s, a, f = 0, 0.5, 1
	for _ = 1, 4 do
		s += noise(x * f, y * f, z * f) * a
		f *= 2.07
		a *= 0.5
	end
	return s
end

local function puffDensity(u: number, v: number, ct: number, st: number): number
	-- u, v in [-1, 1], v grows downward (texture rows)
	local vv = v * 1.12
	local r = sqrt(u * u + vv * vv)
	-- billows: low-frequency lobes + mid detail, animated on a loop in noise space
	local n = fbm(u * 1.6 + ct * 0.6 + 3.1, v * 1.6 + st * 0.6, 7.3 + ct * 0.3 + st * 0.2)
	local d = (1 - r * 1.22) + n * 1.0 + 0.04
	-- flatter, sharper base like a cumulus condensation level
	if v > 0.22 then
		d -= (v - 0.22) * 1.9
	end
	return d
end

local function buildTexture(ei: EditableImage, size: number, grid: number)
	local fr = size // grid
	local buf = buffer.create(size * size * 4)
	local t0 = os.clock()
	local frames = grid * grid
	for f = 0, frames - 1 do
		local fx = f % grid
		local fy = f // grid
		local ang = f / frames * math.pi * 2
		local ct, st = cos(ang), sin(ang)
		for py = 0, fr - 1 do
			local v = (py + 0.5) / fr * 2 - 1
			for px = 0, fr - 1 do
				local u = (px + 0.5) / fr * 2 - 1
				local d = puffDensity(u, v, ct, st)
				local a = clamp(d / 0.5, 0, 1)
				a = a * a * (3 - 2 * a)
				-- window: alpha must reach zero before the frame border or the quad's edge shows
				local edgeR = max(math.abs(u), math.abs(v))
				a *= 1 - smoothstep(0.8, 0.97, edgeR)
				a *= 1 - smoothstep(0.92, 1.12, sqrt(u * u + v * v))
				local bright = 1
				if a > 0 then
					-- optical depth toward the light (above) -> self-shadowing, darker cores and bases
					local od = max(0, puffDensity(u, v - 0.13, ct, st)) + max(0, puffDensity(u, v - 0.3, ct, st))
					-- (lighter than before: the per-puff colour now carries the cloud-scale shading)
					bright = 0.62 + 0.38 * exp(-od * 1.4)
					bright *= 1 - 0.16 * clamp((v + 0.15) / 1.1, 0, 1)
					-- powder / silver lining on thin edges
					bright += (1 - a) * 0.2
				end
				local c = floor(clamp(bright, 0, 1) * 255)
				local off = (((fy * fr + py) * size) + (fx * fr + px)) * 4
				buffer.writeu8(buf, off, c)
				buffer.writeu8(buf, off + 1, c)
				buffer.writeu8(buf, off + 2, floor(clamp(bright * 1.015, 0, 1) * 255))
				buffer.writeu8(buf, off + 3, floor(a * 255))
			end
			if os.clock() - t0 > 0.004 then
				task.wait()
				t0 = os.clock()
			end
		end
	end
	ei:WritePixelsBuffer(Vector2.zero, Vector2.new(size, size), buf)
end

-- Reserve the texture and quad meshes immediately (the terrain streamers fill the shared
-- EditableImage/EditableMesh budgets within seconds), then bake the pixels in the background.
function M.Init()
	if initDone then
		return
	end
	initDone = true
	local f = Instance.new("Folder")
	f.Name = "ClientCloudField"
	f.Parent = workspace
	folder = f
	makeHazeSheets(f)
	-- QA probe: nearest live cloud in world space right now, plus the haze state
	local bf = Instance.new("BindableFunction")
	bf.Name = "CloudProbe"
	bf.OnInvoke = function(mode: string?)
		local cam = workspace.CurrentCamera
		if not cam or not lastLayerCF then
			return nil
		end
		if mode == "all" then
			-- debug: every live cloud as (direction in the layer frame, form, width)
			local list = {}
			for _, c in ipairs(cloudList) do
				if not c.Dying then
					list[#list + 1] = { Dir = c.LocalCF.Position.Unit, Form = c.Form, W = c.W, H = c.H, World = ((lastLayerCF :: CFrame) * c.LocalCF).Position }
				end
			end
			return list
		end
		local cp = cam.CFrame.Position
		local best, bd = nil, math.huge
		for _, c in ipairs(cloudList) do
			if not c.Dying then
				local w = (lastLayerCF :: CFrame) * c.LocalCF
				local d = (w.Position - cp).Magnitude
				if d < bd then
					bd = d
					best = { Base = w.Position, Up = w.UpVector, W = c.W, H = c.H, Vis = c.Vis, GroundY = c.GroundY }
				end
			end
		end
		return best, insideFactor, nearFactor
	end
	bf.Parent = f

	local size, grid = TEX_SIZE, GRID
	local okI, ei = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(size, size) })
	end)
	if not okI or not ei then
		size, grid = 256, 2
		okI, ei = pcall(function()
			return AssetService:CreateEditableImage({ Size = Vector2.new(size, size) })
		end)
	end
	if not okI or not ei then
		warn("[VolumetricCloudField] no EditableImage budget; near clouds disabled")
		return
	end
	puffEI = ei
	local frames = grid * grid
	local made = 0
	for side = 1, 2 do
		for i = 0, frames - 1 do
			local p = makeQuadProto(i, grid, side)
			if not p then
				break
			end
			p.TextureContent = Content.fromObject(ei)
			frameProtos[#frameProtos + 1] = p
			framePools[#framePools + 1] = {}
			made += 1
		end
	end
	if made >= frames * 2 then
		frameCount, sideCount = frames, 2
	else
		frameCount, sideCount = math.min(made, frames), 1
	end
	if frameCount == 0 then
		warn("[VolumetricCloudField] no EditableMesh budget; near clouds disabled")
		return
	end
	task.spawn(function()
		buildTexture(ei, size, grid)
		texReady = true
	end)
end

------------------------------------------------------------------------------------------------
-- Pools
------------------------------------------------------------------------------------------------
local function poolIndex(frame: number, side: number): number
	return (math.min(side, sideCount) - 1) * frameCount + frame
end

local function takePart(frame: number, side: number): MeshPart?
	if livePuffs >= MAX_PUFFS then
		return nil
	end
	local idx = poolIndex(frame, side)
	local pool = framePools[idx]
	local p = pool[#pool]
	if p then
		pool[#pool] = nil
	else
		p = frameProtos[idx]:Clone()
		p.Parent = folder
	end
	livePuffs += 1
	return p
end

local function givePart(frame: number, side: number, p: MeshPart)
	p.Transparency = 1
	p.CFrame = PARK
	local pool = framePools[poolIndex(frame, side)]
	pool[#pool + 1] = p
	livePuffs -= 1
end

------------------------------------------------------------------------------------------------
-- Cloud construction
------------------------------------------------------------------------------------------------
local FACES = {
	{ Ax = Vector3.xAxis, E1 = Vector3.zAxis, E2 = Vector3.yAxis },
	{ Ax = -Vector3.xAxis, E1 = Vector3.zAxis, E2 = Vector3.yAxis },
	{ Ax = Vector3.yAxis, E1 = Vector3.xAxis, E2 = Vector3.zAxis },
	{ Ax = -Vector3.yAxis, E1 = Vector3.xAxis, E2 = Vector3.zAxis },
	{ Ax = Vector3.zAxis, E1 = Vector3.xAxis, E2 = Vector3.yAxis },
	{ Ax = -Vector3.zAxis, E1 = Vector3.xAxis, E2 = Vector3.yAxis },
}

local function hashKey(s: string): number
	local h = 2166136261
	for i = 1, #s do
		h = bit32.bxor(h, string.byte(s, i))
		h = (h * 16777619) % 4294967296
	end
	return h
end

------------------------------------------------------------------------------------------------
-- Weather map: one entry per lattice cell for the whole planet (built once in the background).
-- It is the single place the weather is decided: the near field builds its clouds from it and
-- CloudRenderer paints the orbital texture from it, so orbit and ground show the same clouds.
------------------------------------------------------------------------------------------------
local F_CU, F_CB, F_SC, F_ST, F_AC, F_CI = 1, 2, 3, 4, 5, 6
M.FORMS = { Cumulus = F_CU, Cumulonimbus = F_CB, Stratocumulus = F_SC, Stratus = F_ST, Altocumulus = F_AC, Cirrus = F_CI }
-- ===== Settings you can tune =====
local COVERAGE_SCALE = 1.0 -- more or less cloud everywhere
-- how common each form is: cumulus, cumulonimbus, stratocumulus, stratus/fog, altocumulus, cirrus
local FORM_WEIGHTS = { 1.0, 0.15, 0.7, 0.4, 0.5, 0.6 }
-- ==================================
M.FORM_WEIGHTS = FORM_WEIGHTS

export type CatEntry = {
	Idx: number,
	Dir: Vector3, -- cloud centre direction in the layer frame
	TX: Vector3, -- cloud frame X (tangent)
	TZ: Vector3, -- cloud frame Z (tangent)
	W: number,
	H: number,
	Base: number, -- base radius from the body centre
	Dens: number,
	Form: number,
	Streak: number, -- streak / row angle in the cloud's tangent plane (radians)
}

local function cellDir(fi: number, i: number, j: number, N: number): Vector3
	local face = FACES[fi]
	local ac = (i + 0.5) / N * 2 - 1
	local bc = (j + 0.5) / N * 2 - 1
	return (face.Ax + face.E1 * ac + face.E2 * bc).Unit
end

local function lattN(deckR: number): number
	return math.max(8, floor(2 * deckR / CELL))
end
M.LatticeN = lattN
M.CELL = CELL

local function classify(idx: number, dir: Vector3, deckR: number, dens: number, seed: number): CatEntry?
	local rng = Random.new(idx * 7919 + floor(seed * 1000) % 1000003)
	local roll = rng:NextNumber()
	-- large-scale air-mass fields in the layer frame: stability (convective vs layered) and
	-- high-level moisture (bands of altocumulus and cirrus)
	local stab = noise(dir.X * 2.3 + seed * 0.071, dir.Y * 2.3 + 5.1, dir.Z * 2.3)
	local hiM = noise(dir.X * 3.4 + 11.3, dir.Y * 3.4 + seed * 0.053, dir.Z * 3.4 + 2.9)
	local warm = 1 - math.abs(dir.Y) -- towers favour the tropics
	local d = dens * COVERAGE_SCALE
	local form = 0
	if d <= 0.06 then
		-- scattered small fair-weather cumulus between the weather systems
		if roll < 0.14 * FORM_WEIGHTS[F_CU] then
			form = F_CU
			d = 0.07 + rng:NextNumber() * 0.08
		end
	elseif roll < smoothstep(0.06, 0.4, d) then
		local r2 = rng:NextNumber()
		if stab < -0.16 then
			if d > 0.42 and stab < -0.3 and r2 < FORM_WEIGHTS[F_ST] * 1.6 then
				form = F_ST
			elseif r2 < FORM_WEIGHTS[F_SC] * 1.3 then
				form = F_SC
			else
				form = F_CU
			end
		elseif d > 0.5 and stab > 0.22 and r2 < FORM_WEIGHTS[F_CB] * 2.5 * (0.4 + warm) then
			form = F_CB
		else
			form = F_CU
		end
	end
	if form == 0 then
		local r3 = rng:NextNumber()
		if hiM > 0.3 and r3 < 0.55 * FORM_WEIGHTS[F_CI] then
			form = F_CI
		elseif hiM > 0.1 and hiM < 0.34 and r3 < 0.45 * FORM_WEIGHTS[F_AC] then
			form = F_AC
		end
		d = 0.3
	end
	if form == 0 then
		return nil
	end
	-- jitter inside the cell, in the tangent plane
	local ref = if math.abs(dir.Y) < 0.95 then Vector3.yAxis else Vector3.xAxis
	local t1 = ref:Cross(dir).Unit
	local t2 = dir:Cross(t1)
	local j = CELL / deckR * 0.38
	local d2 = (dir + t1 * rng:NextNumber(-j, j) + t2 * rng:NextNumber(-j, j)).Unit
	local tx = ref:Cross(d2).Unit
	local tz = tx:Cross(d2)
	local w, h, base
	if form == F_CU then
		w = CELL * (0.6 + 0.9 * d) * rng:NextNumber(0.85, 1.2)
		h = w * (0.38 + 0.4 * d) * rng:NextNumber(0.85, 1.15)
		base = deckR + rng:NextNumber(-0.06, 0.06) * w
	elseif form == F_CB then
		w = CELL * rng:NextNumber(1.3, 1.7)
		h = w * rng:NextNumber(1.7, 2.2)
		base = deckR - 40
	elseif form == F_SC then
		w = CELL * rng:NextNumber(1.3, 1.65)
		h = w * rng:NextNumber(0.14, 0.2)
		base = deckR - 60 + rng:NextNumber(-25, 25)
	elseif form == F_ST then
		w = CELL * rng:NextNumber(1.45, 1.85)
		h = w * rng:NextNumber(0.07, 0.1)
		base = deckR - 200 + rng:NextNumber(-20, 20)
	elseif form == F_AC then
		w = CELL * rng:NextNumber(0.5, 0.75)
		h = w * rng:NextNumber(0.15, 0.22)
		base = deckR + 820 + rng:NextNumber(-60, 60)
	else
		w = CELL * rng:NextNumber(1.4, 2.0)
		h = 40
		base = deckR + 1350 + rng:NextNumber(-120, 120)
	end
	-- streaks and rows line up over large areas (upper-level wind)
	local streak = noise(dir.X * 1.7, dir.Y * 1.7 + 3.3, dir.Z * 1.7 + seed * 0.03) * 2.4 + rng:NextNumber(-0.2, 0.2)
	return { Idx = idx, Dir = d2, TX = tx, TZ = tz, W = w, H = h, Base = base, Dens = d, Form = form, Streak = streak }
end

type Catalog = { Ready: boolean, N: number, DeckR: number, Cells: { [number]: CatEntry }, Count: number }
local catalogs: { [string]: Catalog } = {}

-- The weather map for (key, deckR, seed); starts building it in the background on first call.
function M.GetCatalog(key: string, deckR: number, sampler: (Vector3) -> number, seed: number): Catalog
	local ck = key .. "|" .. floor(seed * 100) .. "|" .. floor(deckR)
	local cat = catalogs[ck]
	if cat then
		return cat
	end
	local N = lattN(deckR)
	local newCat: Catalog = { Ready = false, N = N, DeckR = deckR, Cells = {}, Count = 0 }
	catalogs[ck] = newCat
	task.spawn(function()
		local t0 = os.clock()
		for fi = 1, 6 do
			for i = 0, N - 1 do
				for j = 0, N - 1 do
					local idx = ((fi - 1) * N + i) * N + j
					local dir = cellDir(fi, i, j, N)
					local okS, dens = pcall(sampler, dir)
					local e = classify(idx, dir, deckR, if okS and type(dens) == "number" then dens else 0, seed)
					if e then
						newCat.Cells[idx] = e
						newCat.Count += 1
					end
				end
				if os.clock() - t0 > 0.004 then
					task.wait()
					t0 = os.clock()
				end
			end
		end
		newCat.Ready = true
	end)
	return newCat
end

local FORM_PUFFS_NEAR = { 0, 26, 18, 14, 6, 9 }
local FORM_PUFFS_FAR = { FAR_PUFFS, 9, 7, 6, 3, 5 }

local function newPuff(rng: Random, off: Vector3, size: number, shade: number): Puff
	return {
		Part = nil,
		Frame = rng:NextInteger(1, frameCount),
		Side = 1,
		FwdQ = -1,
		Off = off,
		Size = size,
		Shade = shade,
		Life = rng:NextNumber(0, 1),
		Period = rng:NextNumber(38, 70),
		Ph = rng:NextNumber(0, 100),
		DrawSize = -1,
		ColorVer = -1,
		LastTr = -1,
		Stretch = 1,
		AlphaK = 1,
	}
end

local function makePuffs(cloud: Cloud, rng: Random, near: boolean)
	local w, h, form = cloud.W, cloud.H, cloud.Form
	local count = if near then (if form == F_CU then 10 + floor(cloud.Dens * 10) else FORM_PUFFS_NEAR[form]) else FORM_PUFFS_FAR[form]
	local sa, ca = sin(cloud.Streak), cos(cloud.Streak)
	for i = 1, count do
		local t = (i - 1) / math.max(count - 1, 1)
		local pf: Puff
		if form == F_CB then
			if t < 0.74 then
				-- the tower: wide dark base narrowing upward
				local k = t / 0.74
				local spread = w * (0.3 - k * 0.12)
				local ang = rng:NextNumber(0, math.pi * 2)
				local rr = sqrt(rng:NextNumber(0.02, 1)) * spread
				pf = newPuff(rng, Vector3.new(cos(ang) * rr, h * (0.04 + k * 0.78), sin(ang) * rr), w * (0.62 - k * 0.2) * rng:NextNumber(0.85, 1.15), 0.76 + k * 0.24)
			else
				-- the anvil: a wide flat top spreading downwind
				local ang = rng:NextNumber(0, math.pi * 2)
				local rr = sqrt(rng:NextNumber(0.1, 1)) * w * 0.7
				local off = Vector3.new(cos(ang) * rr + ca * w * 0.25, h * rng:NextNumber(0.86, 0.96), sin(ang) * rr * 0.6 + sa * w * 0.25)
				pf = newPuff(rng, off, w * rng:NextNumber(0.45, 0.6), 1.0)
				pf.Stretch = 1.6
			end
		elseif form == F_SC or form == F_ST then
			-- a lumpy (stratocumulus) or smooth grey (stratus) sheet
			local ang = rng:NextNumber(0, math.pi * 2)
			local rr = sqrt(rng:NextNumber(0, 1)) * w * 0.5
			local st = form == F_ST
			local off = Vector3.new(cos(ang) * rr, h * rng:NextNumber(0.05, if st then 0.5 else 0.65), sin(ang) * rr)
			pf = newPuff(rng, off, w * (if st then rng:NextNumber(0.42, 0.52) else rng:NextNumber(0.3, 0.42)), if st then rng:NextNumber(0.72, 0.8) else rng:NextNumber(0.82, 0.95))
			pf.Stretch = if st then 1.7 else 1.25
			pf.AlphaK = if st then 0.75 else 0.95
		elseif form == F_AC then
			-- small rounded patches in a short row
			local x = (t - 0.5) * w * 0.9
			local z = rng:NextNumber(-0.12, 0.12) * w
			local off = Vector3.new(ca * x - sa * z, h * rng:NextNumber(0.2, 0.6), sa * x + ca * z)
			pf = newPuff(rng, off, w * rng:NextNumber(0.34, 0.48), rng:NextNumber(0.95, 1.02))
			pf.AlphaK = 0.8
		elseif form == F_CI then
			-- thin wispy streaks along the upper wind
			local x = (t - 0.5) * w
			local z = rng:NextNumber(-0.06, 0.06) * w + sin(t * 5.3) * 0.04 * w
			local off = Vector3.new(ca * x - sa * z, rng:NextNumber(-10, 10), sa * x + ca * z)
			pf = newPuff(rng, off, w * rng:NextNumber(0.17, 0.24), 1.06)
			pf.Stretch = 3.2
			pf.AlphaK = 0.42
		else
			-- cumulus: three tiers, wide base, body, narrower towering top
			local tier = if t < 0.45 then 0 elseif t < 0.8 then 1 else 2
			local spread = w * (0.36 - tier * 0.1)
			local ang = rng:NextNumber(0, math.pi * 2)
			local rr = sqrt(rng:NextNumber(0.02, 1)) * spread
			local y = h * (0.1 + tier * 0.32) + rng:NextNumber(-0.06, 0.06) * h
			-- big overlapping puffs so a cloud reads as one billowing mass, not a cluster of balls
			pf = newPuff(rng, Vector3.new(cos(ang) * rr, y, sin(ang) * rr), w * (0.72 - tier * 0.1) * rng:NextNumber(0.85, 1.15), 0.86 + tier * 0.07 + rng:NextNumber(-0.04, 0.04))
		end
		cloud.Puffs[#cloud.Puffs + 1] = pf
	end
end

local function makeCloud(e: CatEntry, near: boolean, seed: number): Cloud
	local cloud: Cloud = {
		Key = e.Idx,
		LocalCF = CFrame.fromMatrix(e.Dir * e.Base, e.TX, e.Dir, e.TZ),
		W = e.W,
		H = e.H,
		Puffs = {},
		Born = clock,
		Dying = nil,
		Near = near,
		Dens = e.Dens,
		Form = e.Form,
		Streak = e.Streak,
		GroundY = -1e9,
		Vis = 1,
		VisT = 1,
		NextCheck = 0,
	}
	makePuffs(cloud, Random.new(e.Idx * 104729 + floor(seed * 977) % 99991), near)
	return cloud
end

local function releaseCloud(cloud: Cloud)
	for _, pf in ipairs(cloud.Puffs) do
		if pf.Part then
			givePart(pf.Frame, pf.Side, pf.Part :: MeshPart)
			pf.Part = nil
		end
	end
end

local function clearAll()
	for _, c in ipairs(cloudList) do
		releaseCloud(c)
	end
	table.clear(clouds)
	table.clear(cloudList)
	lastBuildPos = nil
end

-- clouds come from the weather map (cat); cells are scanned around the camera's sub-point
local function rebuildSet(camLocal: Vector3, deckR: number, cat: Catalog, seed: number, distFn: (Vector3) -> number)
	local u = camLocal.Unit
	local theta = FIELD_RADIUS / deckR
	local cosMax = cos(theta)
	local N = cat.N
	local cells = cat.Cells
	local wanted: { [number]: boolean } = {}
	for fi, face in ipairs(FACES) do
		local ud = u:Dot(face.Ax)
		if ud > 0.2 then
			local a = u:Dot(face.E1) / ud
			local b = u:Dot(face.E2) / ud
			local span = theta * (1 + a * a + b * b) * 1.2
			local i0 = math.max(0, floor((a - span + 1) * 0.5 * N))
			local i1 = math.min(N - 1, floor((a + span + 1) * 0.5 * N))
			local j0 = math.max(0, floor((b - span + 1) * 0.5 * N))
			local j1 = math.min(N - 1, floor((b + span + 1) * 0.5 * N))
			for i = i0, i1 do
				local ac = (i + 0.5) / N * 2 - 1
				for jj = j0, j1 do
					local bc = (jj + 0.5) / N * 2 - 1
					local dir = (face.Ax + face.E1 * ac + face.E2 * bc).Unit
					if dir:Dot(u) >= cosMax then
						local key = ((fi - 1) * N + i) * N + jj
						local existing = clouds[key]
						if existing then
							if not existing.Dying then
								wanted[key] = true
								-- upgrade far clouds to full detail as they come close
								local near = distFn(existing.LocalCF.Position) < NEAR_LOD
								if near and not existing.Near then
									releaseCloud(existing)
									existing.Puffs = {}
									existing.Near = true
									makePuffs(existing, Random.new(key * 104729 + 7 + floor(seed * 977) % 99991), true)
								end
							end
						else
							local e = cells[key]
							if e then
								local near = distFn(e.Dir * e.Base) < NEAR_LOD
								local c = makeCloud(e, near, seed)
								clouds[key] = c
								cloudList[#cloudList + 1] = c
								wanted[key] = true
							end
						end
					end
				end
			end
		end
	end
	for _, c in ipairs(cloudList) do
		if not wanted[c.Key] and not c.Dying then
			c.Dying = clock
		end
	end
end

------------------------------------------------------------------------------------------------
-- Per-frame update
------------------------------------------------------------------------------------------------
export type FieldInput = {
	BodyId: string,
	LayerCF: CFrame, -- rotating cloud layer frame (world)
	DeckR: number, -- cloud base radius from the body centre
	SurfR: number?, -- planet surface radius (clouds behind the horizon are hidden)
	Seed: number,
	Sampler: (Vector3) -> number,
	Tint: Color3,
	Alpha: number, -- 0..1 overall visibility (altitude hand-off)
	SunDir: Vector3?, -- world direction to the star (puffs on the sunlit side of a cloud are brighter)
	BodyCF: CFrame?, -- planet frame (world), for terrain checks
	RawR: ((Vector3) -> number)?, -- terrain radius along a unit direction in the planet frame
}

local moveParts: { BasePart } = {}
local moveCFs: { CFrame } = {}

function M.IsReady(): boolean
	return texReady and frameCount > 0
end

function M.Update(dt: number, camPos: Vector3, input: FieldInput?)
	frameNo += 1
	local pidx = 0
	clock += dt
	if not texReady or frameCount == 0 then
		return
	end
	local target = if input then clamp(input.Alpha, 0, 1) else 0
	-- smooth visibility changes
	fieldAlpha += (target - fieldAlpha) * min(1, dt * 1.5)
	if not input or fieldAlpha < 0.003 then
		insideFactor = 0
		nearFactor = 0
		updateHazeSheets(0, 0, insideColor)
		if #cloudList > 0 and (not input or target < 0.003) then
			clearAll()
		end
		if not input then
			lastBodyId = nil
		end
		return
	end
	if input.BodyId ~= lastBodyId then
		clearAll()
		lastBodyId = input.BodyId
	end

	local layerCF = input.LayerCF
	lastLayerCF = layerCF
	local camLocal = layerCF:PointToObjectSpace(camPos)
	local deckR = input.DeckR
	local surfR = input.SurfR
	local cat = M.GetCatalog(input.BodyId, deckR, input.Sampler, input.Seed)
	if cat.Ready and (not lastBuildPos or (camLocal - (lastBuildPos :: Vector3)).Magnitude > REBUILD_MOVE) then
		lastBuildPos = camLocal
		rebuildSet(camLocal, deckR, cat, input.Seed, function(p: Vector3): number
			return (p - camLocal).Magnitude
		end)
	end

	local tint = input.Tint
	if math.abs(tint.R - lastTint.R) + math.abs(tint.G - lastTint.G) + math.abs(tint.B - lastTint.B) > 0.01 then
		lastTint = tint
		tintVer += 1
	end
	tint = lastTint
	local n = 0
	local i = 1
	-- debug/QA probe: nearest cloud relative to the camera (attributes on the folder, 2 Hz)
	local probe = clock - lastProbe > 0.5 and folder ~= nil
	local nearRel: Vector3? = nil
	local nearUp: Vector3? = nil
	local nearD = math.huge
	local inside = 0
	local approach = 0
	local insideCol: Color3? = nil
	local sd = input.SunDir
	local bodyCF = input.BodyCF
	local rawR = input.RawR
	local checks = 0
	local camBody = if bodyCF then bodyCF:PointToObjectSpace(camPos) else nil
	while i <= #cloudList do
		local c = cloudList[i]
		local cloudAlpha = smoothstep(0, 4, clock - c.Born)
		if c.Dying then
			cloudAlpha = min(cloudAlpha, 1 - smoothstep(0, 3, clock - c.Dying))
		end
		if c.Dying and cloudAlpha <= 0.001 then
			releaseCloud(c)
			clouds[c.Key] = nil
			cloudList[i] = cloudList[#cloudList]
			cloudList[#cloudList] = nil
			continue
		end
		local cw = layerCF * c.LocalCF
		local cUp = cw.UpVector
		local cdist = (cw.Position - camPos).Magnitude
		if cdist < (c.W + c.H) * 1.6 then
			local lp = c.LocalCF:PointToObjectSpace(camLocal)
			local rr = sqrt(lp.X * lp.X + lp.Z * lp.Z) / (c.W * 0.45)
			local h = c.H
			local f = (1 - smoothstep(0.55, 1, rr)) * smoothstep(-0.05 * h, 0.15 * h, lp.Y) * (1 - smoothstep(0.8 * h, 1.1 * h, lp.Y))
			local fa = (1 - smoothstep(0.8, 1.6, rr)) * smoothstep(-0.45 * h, 0.05 * h, lp.Y) * (1 - smoothstep(1.0 * h, 1.5 * h, lp.Y))
			if f * cloudAlpha > inside then
				inside = f * cloudAlpha
				-- bright in the sunlit top, grey in a thick base
				local hy = clamp(lp.Y / h, 0, 1)
				local g = 0.58 + 0.42 * hy
				insideCol = Color3.new(min(1, lastTint.R * g * 1.25), min(1, lastTint.G * g * 1.25), min(1, lastTint.B * g * 1.25))
			end
			approach = max(approach, fa * cloudAlpha)
		end
		-- terrain: height under the cloud (puffs fade where they would cut into hills) and whether a
		-- ridge hides the cloud (far puffs are drawn closer than they are, so depth cannot do it)
		if bodyCF and rawR and camBody and clock >= c.NextCheck and checks < 24 then
			checks += 1
			c.NextCheck = clock + 0.6 + (i % 7) * 0.05
			local centreB = bodyCF:PointToObjectSpace(cw.Position)
			local cr = centreB.Magnitude
			local okG, gR = pcall(rawR, centreB / cr)
			if okG and gR then
				c.GroundY = gR - cr
			end
			local vis = 1
			if cdist > NEAR_TRUE then
				local tgt = bodyCF:PointToObjectSpace(cw.Position + cUp * (c.H * 0.45))
				local dv = tgt - camBody
				for s = 1, 7 do
					local p = camBody + dv * (s / 8)
					local pm = p.Magnitude
					local okR, tr = pcall(rawR, p / pm)
					if okR and tr and pm < tr + 3 then
						vis = 0
						break
					end
				end
			end
			c.VisT = vis
		end
		c.Vis += (c.VisT - c.Vis) * min(1, dt * 3)
		if probe and cdist < nearD and not c.Dying then
			nearD = cdist
			nearRel = cw.Position - camPos
			nearUp = cUp
		end
		-- fade at the field edge and very far out
		local edge = 1 - smoothstep(FIELD_RADIUS * 0.7, FIELD_RADIUS, cdist)
		-- far puffs are drawn closer than they are, so terrain beyond DRAW_R cannot hide them:
		-- hide clouds whose sight line passes through the planet (behind the horizon) ourselves
		if surfR then
			local top = c.LocalCF.Position + c.LocalCF.UpVector * (c.H * 0.6)
			local dv = top - camLocal
			local dd = dv:Dot(dv)
			local tt = if dd > 1 then clamp(-camLocal:Dot(dv) / dd, 0, 1) else 0
			local miss = (camLocal + dv * tt).Magnitude
			edge *= smoothstep(surfR - 10, surfR + 70, miss)
		end
		local haze = smoothstep(HAZE_NEAR, HAZE_FAR, cdist)
		local hq = floor(haze * 12 + 0.5)
		local colKey = tintVer * 16 + hq
		local a0 = cloudAlpha * edge * fieldAlpha * (1 - 0.6 * haze) * c.Vis
		for _, pf in ipairs(c.Puffs) do
			-- puff life cycle: fade in, live, fade out, reborn with a new frame (continuous churning)
			pf.Life += dt / pf.Period
			if pf.Life >= 1 then
				pf.Life -= 1
				local nf = (pf.Frame % frameCount) + 1
				if pf.Part then
					givePart(pf.Frame, pf.Side, pf.Part :: MeshPart)
					pf.Part = nil
				end
				pf.Frame = nf
				pf.DrawSize = -1
			end
			local life = pf.Life
			local la = smoothstep(0, 0.18, life) * (1 - smoothstep(0.82, 1, life))
			local a = a0 * la
			pidx += 1
			local skip = false
			if a > 0.01 and pf.Part and pf.DrawSize >= 0 and (pf.LastD or 0) > FAR_SKIP_D and (frameNo + pidx) % SKIP_EVERY ~= 0 then
				local lc = pf.LastCam
				skip = lc ~= nil and (camPos - lc).Magnitude < 1
			end
			if skip then
				-- far puff, camera still: keeps last frame's placement (refreshed on its own frame)
			elseif a > 0.01 then
				pf.LastCam = camPos
				local t = clock + pf.Ph
				-- slow billowing: drift, breathing and a gentle roll
				local w = c.W
				local off = pf.Off + Vector3.new(sin(t * 0.031) * 0.07 * w, (sin(t * 0.023 + 1.3) * 0.5 + life * 0.6) * 0.06 * c.H, cos(t * 0.027) * 0.07 * w)
				local pos = cw:PointToWorldSpace(off)
				local v = pos - camPos
				local dist = v.Magnitude
				pf.LastD = dist
				local vu = if dist > 1e-3 then v / dist else Vector3.zAxis
				-- side whose normal faces the sun (with hysteresis; N.L is equal on both at the swap)
				local side = pf.Side
				local sv = if sd then -vu:Dot(sd) else 1 -- > 0: sun behind the viewer
				if sideCount == 2 then
					if side == 1 and sv < -0.06 then
						side = 2
					elseif side == 2 and sv > 0.06 then
						side = 1
					end
				end
				if side ~= pf.Side then
					if pf.Part then
						givePart(pf.Frame, pf.Side, pf.Part :: MeshPart)
						pf.Part = nil
					end
					pf.Side = side
				end
				local part = pf.Part
				if not part then
					part = takePart(pf.Frame, pf.Side)
					pf.Part = part
					pf.DrawSize = -1
					pf.ColorVer = -1
					pf.LastTr = -1
				end
				if part then
					local size = pf.Size * (0.88 + 0.22 * life + 0.05 * sin(t * 0.05))
					local dd = dist
					if dist > NEAR_TRUE then
						dd = NEAR_TRUE + (DRAW_MAX - NEAR_TRUE) * (1 - exp(-(dist - NEAR_TRUE) / DRAW_FALLOFF))
					end
					local k = if dist > 1e-3 then dd / dist else 1
					local drawPos = camPos + v * k
					local ds = size * k
					-- inside a puff: thin it out instead of letting one quad cover the screen
					local nearFade = smoothstep(size * 0.3, size * 0.9, dist)
					-- puffs that would sink into the hills under the cloud fade out
					local groundFade = smoothstep(c.GroundY, c.GroundY + size * 0.4, off.Y)
					local alpha = a * nearFade * groundFade * pf.AlphaK
					local stretch = pf.Stretch
					if pf.DrawSize < 0 or math.abs(ds - pf.DrawSize) > pf.DrawSize * 0.015 then
						if stretch ~= 1 then
							part.Size = Vector3.new(ds * stretch, ds / math.sqrt(stretch), 0.05)
						else
							part.Size = Vector3.new(ds, ds, 0.05)
						end
						pf.DrawSize = ds
					end
					local roll = sin(t * 0.017) * 0.12
					n += 1
					moveParts[n] = part
					if dist > 1 then
						-- quad up (= the texture's lit top and half the normal) turned toward the sun
						local upT = cUp
						if sd then
							local su = sd:Dot(cUp)
							local sh = sd - cUp * min(0, su) -- never turn toward a sun below the horizon
							upT = cUp + sh * SUN_ROLL
						end
						local up = upT - vu * upT:Dot(vu)
						if stretch > 1.4 then
							-- long axis (quad X) along the streak / sheet, as seen from here
							local sdir = cw:VectorToWorldSpace(Vector3.new(cos(c.Streak), 0, sin(c.Streak)))
							if c.Form ~= F_CI then
								-- sheets and anvils: keep them flat (long axis level), any heading
								sdir = cUp:Cross(vu)
							end
							local r = sdir - vu * sdir:Dot(vu)
							if r.Magnitude > 0.05 then
								local u2 = r.Unit:Cross(vu)
								-- keep the lit half of the normal on the sun's side
								local ref = if sd then sd else cUp
								if u2:Dot(ref) < 0 then
									u2 = -u2
								end
								up = u2
							end
						end
						if up.Magnitude < 0.05 then
							up = cUp - vu * cUp:Dot(vu)
							if up.Magnitude < 0.05 then
								up = if math.abs(vu.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
							end
						end
						moveCFs[n] = CFrame.lookAt(drawPos, drawPos + v, up.Unit) * CFrame.Angles(0, 0, roll)
					else
						moveCFs[n] = CFrame.new(drawPos)
					end
					-- forward scattering: looking toward the sun, thin cloud edges glow (silver lining)
					local fwd = if sd then smoothstep(0.35, 1, vu:Dot(sd)) else 0
					-- sun low and behind the viewer: the faces we see take the full warm light
					local back = if sd then smoothstep(0.2, 0.9, -vu:Dot(sd)) * (1 - smoothstep(0.15, 0.5, sd:Dot(cUp))) else 0
					local fq = floor(fwd * 10 + 0.5) + 11 * floor(back * 4 + 0.5)
					if pf.ColorVer ~= colKey or pf.FwdQ ~= fq then
						pf.FwdQ = fq
						local fw = (fq % 11) / 10
						fw *= fw
						local bk = (fq // 11) / 4
						local shade = pf.Shade
						-- edge-ness: outer and upper puffs are thin, the low centre is thick
						local po = pf.Off
						local edgeK = clamp(sqrt(po.X * po.X + po.Z * po.Z) / (c.W * 0.36) * 0.7 + po.Y / c.H * 0.5, 0, 1)
						if sd then
							local o = cw:VectorToWorldSpace(po - Vector3.new(0, c.H * 0.35, 0))
							local om = o.Magnitude
							if om > 1 then
								-- sun side of the cloud brighter, far side in its own shadow
								shade *= 0.74 + 0.36 * (o:Dot(sd) / om * 0.5 + 0.5)
							end
						end
						-- looking into the sun the thick core is seen against the light: a little darker
						shade *= 1 - 0.22 * fw * (1 - edgeK)
						local silver = SILVER_LINING * fw * (0.25 + 0.75 * edgeK)
						-- the texture already carries the shading; the tint sets the light colour
						local g = shade * 1.5 * (1 + 0.22 * bk)
						local r = min(1, tint.R * (g + silver * 0.55))
						local gg = min(1, tint.G * (g + silver * 0.5))
						local b = min(1, tint.B * (g + silver * 0.42))
						-- distant clouds take on the bluish horizon haze
						local hz = hq / 12 * (0.7 - 0.35 * bk)
						if c.Form == F_CI or c.Form == F_AC then
							hz *= 0.25 -- high clouds are seen through thin air
						end
						local lum = (r + gg + b) / 3
						r += (lum * 0.72 - r) * hz
						gg += (lum * 0.86 - gg) * hz
						b += (min(1, lum * 1.05) - b) * hz
						part.Color = Color3.new(r, gg, b)
						pf.ColorVer = colKey
					end
					local tr = 1 - (1 - MIN_T) * alpha
					if math.abs(tr - pf.LastTr) > 0.004 then
						part.Transparency = tr
						pf.LastTr = tr
					end
				end
			elseif pf.Part then
				givePart(pf.Frame, pf.Side, pf.Part :: MeshPart)
				pf.Part = nil
			end
		end
		i += 1
	end
	insideFactor = inside * fieldAlpha
	nearFactor = max(approach, inside) * fieldAlpha
	if insideCol then
		insideColor = insideColor:Lerp(insideCol, min(1, dt * 2))
	end
	updateHazeSheets(insideFactor, nearFactor, insideColor)
	if probe then
		lastProbe = clock
		local fo = folder :: Folder
		fo:SetAttribute("NearestCloudRel", nearRel)
		fo:SetAttribute("NearestCloudUp", nearUp)
		fo:SetAttribute("Clouds", #cloudList)
		fo:SetAttribute("Puffs", livePuffs)
	end
	if n > 0 then
		for j = n + 1, #moveParts do
			moveParts[j] = nil
			moveCFs[j] = nil
		end
		workspace:BulkMoveTo(moveParts, moveCFs, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

function M.Clear()
	clearAll()
	fieldAlpha = 0
	insideFactor = 0
end

function M.GetInside(): number
	return insideFactor
end

-- fly-through haze for the atmosphere: (inside 0..1, approach 0..1, colour)
function M.GetHaze(): (number, number, Color3)
	return insideFactor, nearFactor, insideColor
end

function M.GetStats(): { Clouds: number, Puffs: number, Ready: boolean }
	return { Clouds = #cloudList, Puffs = livePuffs, Ready = texReady }
end

return M

