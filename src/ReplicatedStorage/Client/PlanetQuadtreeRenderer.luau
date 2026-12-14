--!strict
-- PlanetQuadtreeRenderer.luau  (Phase 1 large-scale rewrite)
-- Renders 20-35k-stud worlds and everything millions of studs away inside Roblox limits.
--
--  * Terrain: cube-sphere quadtree of BAKED patches. Each patch is a 13x13 vertex grid built in a
--    temporary dynamic EditableMesh, baked to a FixedSize mesh (no dynamic-mesh budget held, the client
--    only allows ~8 live dynamic meshes) and given its own MeshPart in patch-local coordinates.
--    Patch LOD goes down to ~2-stud vertex spacing under the player on a 16,400-stud planet.
--  * Every visual is drawn through ScaledSpace: a homothety about the camera (k <= 1) per patch / per
--    body. The on-screen image is exact (each point stays on its sight ray), parts never exceed the
--    2048-stud cap, and depth order is kept (terrain band in front of the other-bodies band).
--  * Other bodies: one baked displaced globe + albedo map, ocean, rings, atmosphere shells and the
--    limb halo billboard, all scaled into the body band.

local AssetService = game:GetService("AssetService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local PlanetQuadtreeRenderer = {}

local ROOT_GRID = 2
local SEGS = 12
-- Coarse tiles (depth <= SEGS_COARSE_DEPTH: the far ring and the view from altitude) use a 9x9 grid:
-- ~120 vertices instead of ~225. Mesh vertices are the scarce shared memory, and these tiles were
-- two thirds of all tiles, so the same budget now covers far more ground (their textures carry the detail).
local SEGS_COARSE = 8
local SEGS_COARSE_DEPTH = 5 -- Tier 1 mid-range tiles stay lightweight 9x9 LOD meshes; Tier 2 close tiles use full 13x13!
local function segsFor(node: any): number
	return if (node.Depth or 99) <= SEGS_COARSE_DEPTH then SEGS_COARSE else SEGS
end
local SPLIT_RATIO = 1.05
local DEEP_FLOOR_PATCH = 420 -- ocean tiles this small (studs) are drawn at the true sea floor
local MERGE_RATIO = 0.62
local TARGET_LEAF_STUDS = 22
local MAX_PATCHES = 240
local patchCap = MAX_PATCHES -- lowered automatically when the engine's mesh memory budget is reached
local lastBudgetHit = 0
local BAKE_WORKERS = 3
-- Progressive per-patch colour textures:
--   First pass loads fast base resolution for instant coverage; then screen-space progressive
--   refinement upgrades visible tiles up to PATCH_TEX_RES_MAX (512px) at ALL altitudes!
local PATCH_TEX = true
local PATCH_TEX_RES_COARSE = 128 -- depth <= 3 (base fast pass)
local PATCH_TEX_RES = 96 -- depth 4-6 (base fast pass)
local PATCH_TEX_RES_FINE = 64 -- depth >= 7 (crisper surface base pass)
local PATCH_TEX_BUDGET = 0.0025 -- seconds of sampling per worker per frame
-- Progressive high-res refinement at all altitudes (least graphically good -> most graphically good)
local PATCH_TEX_SCREEN_ALT = 0 -- active from surface to orbit!
local PATCH_TEX_RES_MAX = 512
local PATCH_TEX_DENSITY = 1.15 -- texels per screen pixel along a tile edge
local PATCH_TEX_TEXEL_BUDGET = 5200000 -- ~20.8 MB progressive texel cap
local PATCH_TEX_UPGRADE = 1.35 -- re-bake a shown tile's texture once it wants this many times its res
local texTexels = 0 -- texels held by all tile textures
local lastTexScan = 0
local quadCamAlt = math.huge -- camera height above the active quadtree body's radius
-- 3-Tier Distance LOD:
--   Tier 0 (Far > 0.95R): Single crisp 1024x512 globe image (zero quadtree meshes allocated)
--   Tier 1 (Approach 0.25R..0.95R): Lightweight 9x9 LOD quadtree meshes + fast base textures
--   Tier 2 (Close < 0.25R): Full 13x13 meshes + high-res progressive textures (up to 512px) on closest tiles!
local QUAD_MAX_ALT_R = 0.95
-- Shared per-frame budgets for all streaming workers. The old per-worker checks ran once per texture
-- row / per 4 bake rows, so several workers overshot together (~35 ms of a frame while descending).
-- Precise shared budgets give the same streaming throughput per second at a much higher frame rate.
local STREAM_BUDGET = { tex = 0.0035, bake = 0.006 } -- perf: tex 5 -> 3.5 ms
local streamFrame = 0
local streamSpentFrame = { tex = -1, bake = -1 }
local streamSpent = { tex = 0, bake = 0 }
-- The bake budget is per 60 Hz frame: at lower frame rates each frame gets a bit more (up to 2x), so
-- terrain coverage keeps up when the game is busy without feeding back into the frame rate.
local streamFrameScale = 1
local streamLastClock = os.clock()
local function streamCharge(kind: string, dt: number): boolean
	if streamSpentFrame[kind] ~= streamFrame then
		streamSpentFrame[kind] = streamFrame
		streamSpent[kind] = 0
	end
	streamSpent[kind] += dt
	return streamSpent[kind] >= STREAM_BUDGET[kind] * (if kind == "bake" then streamFrameScale else 1)
end
-- Nearest planet's globe gets a 1024x512 albedo map instead of 256x128
local GLOBE_HI_W = 1024
local GLOBE_HI_H = 512
local GLOBE_HI_ALT = 22 -- in radii at a 70 deg view; a zoomed-in view (smaller FOV) reaches further
local PARK_CF = CFrame.new(0, -60000, 0)

local ATMO_INNER_W = 96
local ATMO_INNER_H = 48
local ATMO_HALO_RES = 192
local ATMO_UPDATE_INTERVAL = 1 / 14

local LOD_DEBUG_COLORS = {
	[0] = Color3.fromRGB(48, 92, 224), [1] = Color3.fromRGB(44, 172, 232), [2] = Color3.fromRGB(46, 214, 168),
	[3] = Color3.fromRGB(118, 228, 76), [4] = Color3.fromRGB(238, 218, 64), [5] = Color3.fromRGB(246, 146, 52),
	[6] = Color3.fromRGB(236, 68, 76), [7] = Color3.fromRGB(200, 60, 160), [8] = Color3.fromRGB(150, 70, 220),
	[9] = Color3.fromRGB(240, 240, 240), [10] = Color3.fromRGB(30, 30, 30), [11] = Color3.fromRGB(120, 120, 120),
}

type PatchNode = {
	Body: any,
	BodyId: string,
	FaceIndex: number,
	U0: number, V0: number, U1: number, V1: number,
	Depth: number,
	CenterDir: Vector3,
	LocalCenterPos: Vector3,
	PatchSize: number,
	AngularRadius: number,
	State: string, -- "none" | "baking" | "ready"
	Part: MeshPart?,
	Fixed: EditableMesh?,
	Tex: EditableImage?,
	TrueSize: Vector3,
	LocalCF: CFrame,
	BoundR: number,
	LastK: number,
	Shown: boolean,
	Dead: boolean,
	Children: { PatchNode }?,
	WantSplit: boolean,
	ChildrenCover: boolean,
	Visible: boolean,
	WantDist: number,
}

type BodyVisualRig = {
	Id: string,
	Body: any,
	GlobeParts: { BasePart },
	GlobeLocalCFs: { CFrame },
	OceanParts: { BasePart },
	OceanLocalCFs: { CFrame },
	RingParts: { BasePart },
	RingLocalCFs: { CFrame },
	AtmoInnerParts: { BasePart },
	AtmoInnerLocalCFs: { CFrame },
	AtmoInnerEI: EditableImage?,
	AtmoInnerBuf: buffer?,
	AtmoOuterParts: { BasePart },
	AtmoOuterLocalCFs: { CFrame },
	HaloPart: Part?,
	HaloBillboard: BillboardGui?,
	HaloImage: ImageLabel?,
	HaloEI: EditableImage?,
	HaloBuf: buffer?,
	LastAtmoUpdate: number,
	LastStarLocalDir: Vector3,
	LastCamLocalDir: Vector3,
	LastHaloStar2D: Vector3,
	TrueDiameter: number,
	BaseAlbedo: EditableImage?,
	HiAlbedo: EditableImage?,
}

local planetRegistry: any = nil
local planetMath: any = nil
local atmoScattering: any = nil
local meshFactory: any = nil
local ScaledSpace: any = nil

local planetsContainer: Folder? = nil
local patchContainer: Folder? = nil
local bodyRigs: { [string]: BodyVisualRig } = {}
local bodyRigOrder: { BodyVisualRig } = {}
local rootsByPlanet: { [string]: { PatchNode } } = {}
local maxDepthByPlanet: { [string]: number } = {}
local atmosphereFadeByPlanet: { [string]: number } = {}

local useSmoothMesh = false
local livePatchCount = 0
local shownPatchCount = 0
local pendingQueueCount = 0
local lodBias = 1
local maxDepthShown = 0
local bakesInFlight = 0
local activeQuadBodyId: string? = nil
local activeQuadCovered = false
-- Patches stay drawn for a short grace period after coverage drops (a root tile rising over the
-- horizon that is still baking): a brief gap at the horizon instead of the whole surface swapping
-- to the low-detail globe and back while climbing.
local COVER_GRACE = 2.5
local quadDrawPatches = false
local lastCoveredClock: number? = nil
local wanted: { [PatchNode]: boolean } = {}
local shownLastFrame: { [PatchNode]: boolean } = {}
local readyNodes: { [PatchNode]: boolean } = {} -- every node currently holding a baked mesh
local quadFrame = 0 -- incremented per quadtree update; nodes record the last update that visited them

local velocityHint = Vector3.zero
local globeHiRig: any = nil
local globeHiToken = 0
local texQueue: { [any]: boolean } = {} -- ready tiles still waiting for their colour texture
local atmoRoundRobinIdx = 1
local isInitialized = false
local regenConn: RBXScriptConnection? = nil
local lastBuiltStar: any = nil
local systemGeneration = 0

local debugOpts = {
	ShowOrbitalShell = true,
	ShowClouds = true,
	ShowHalo = true,
	ShowQuadtree = true,
	ColorByLODDepth = false,
	FreezeLOD = false,
}

local function safeRequire(folderName: string, modName: string): any
	local folder = ReplicatedStorage:FindFirstChild(folderName)
	if not folder then return nil end
	local mod = folder:FindFirstChild(modName)
	if not mod or not mod:IsA("ModuleScript") then return nil end
	local ok, res = pcall(require, mod)
	return if ok then res else nil
end

local function clamp01(x: number): number
	return if x < 0 then 0 elseif x > 1 then 1 else x
end

local function smoothstep(edge0: number, edge1: number, x: number): number
	local t = clamp01((x - edge0) / (edge1 - edge0))
	return t * t * (3 - 2 * t)
end

local function getBodyWorldCF(body: any): CFrame
	if body.WorldCF then
		return body.WorldCF
	end
	return CFrame.new(body.Center or Vector3.zero)
end

local function getStarCenter(): Vector3
	if planetRegistry and planetRegistry.Star and planetRegistry.Star.Center then
		return planetRegistry.Star.Center
	end
	return Vector3.zero
end

local function getStarData(): any
	return if planetRegistry then planetRegistry.Star else nil
end

local function trueSizeOf(part: BasePart): Vector3
	local ts = part:GetAttribute("TrueSize")
	if typeof(ts) == "Vector3" then
		return ts
	end
	return part.Size
end

-- ============================================================================
-- ATMOSPHERE TEXTURES (orbital shells + limb halo), unchanged physics, Phase 2 replaces these
-- ============================================================================
local function evaluateOrbitalAtmo(star: any, atmo: any, normalDir: Vector3, viewDir: Vector3, toStarDir: Vector3, isOuter: boolean): (Color3, number)
	if atmoScattering and atmoScattering.EvaluateOrbitalShellVertex then
		local ok, col, alpha = pcall(atmoScattering.EvaluateOrbitalShellVertex, star, atmo, normalDir, viewDir, toStarDir, isOuter)
		if ok and typeof(col) == "Color3" and typeof(alpha) == "number" then
			return col, clamp01(alpha)
		end
	end
	local ndotv = math.max(0, normalDir:Dot(viewDir))
	local fresnel = math.pow(1 - ndotv, if isOuter then 2.8 else 2.1)
	local ndotl = normalDir:Dot(toStarDir)
	local day = smoothstep(-0.22, 0.30, ndotl)
	local twilight = math.exp(-math.pow((ndotl - 0.02) / 0.22, 2))
	local spd: Vector3 = if star and star.SPD then star.SPD else Vector3.new(1, 0.96, 0.90)
	local rb: Vector3 = if atmo and atmo.RayleighBeta then atmo.RayleighBeta else Vector3.new(0.28, 0.56, 1.0)
	local dayCol = Color3.new(clamp01(spd.X * rb.X * 1.4), clamp01(spd.Y * rb.Y * 1.4), clamp01(spd.Z * rb.Z * 1.4))
	local sunsetCol = Color3.new(clamp01(spd.X * 1.0), clamp01(spd.Y * 0.42), clamp01(spd.Z * 0.16))
	local col = dayCol:Lerp(sunsetCol, clamp01(twilight * 0.84))
	local alpha = clamp01((fresnel * 0.86 + 0.12) * (day * 0.88 + twilight * 0.56) * (if isOuter then 0.56 else 0.78))
	return col, alpha
end

local function updateInnerAtmoTexture(rig: BodyVisualRig, star: any, localStarDir: Vector3, camLocalDir: Vector3, fadeOut: number)
	local ei = rig.AtmoInnerEI
	local buf = rig.AtmoInnerBuf
	local atmo = rig.Body.AtmosphereParams
	if not ei or not buf or not atmo then return end
	local visScale = clamp01(1 - fadeOut)
	for iy = 0, ATMO_INNER_H - 1 do
		local v = (iy + 0.5) / ATMO_INNER_H
		local theta = v * math.pi
		local sinT, cosT = math.sin(theta), math.cos(theta)
		for ix = 0, ATMO_INNER_W - 1 do
			local u = (ix + 0.5) / ATMO_INNER_W
			local phi = u * math.pi * 2
			local norm = Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi))
			local col, alpha = evaluateOrbitalAtmo(star, atmo, norm, camLocalDir, localStarDir, false)
			local finalA = clamp01(alpha * visScale * 0.88)
			local off = (iy * ATMO_INNER_W + ix) * 4
			buffer.writeu8(buf, off, math.floor(clamp01(col.R) * 255))
			buffer.writeu8(buf, off + 1, math.floor(clamp01(col.G) * 255))
			buffer.writeu8(buf, off + 2, math.floor(clamp01(col.B) * 255))
			buffer.writeu8(buf, off + 3, math.floor(finalA * 255))
		end
	end
	pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(ATMO_INNER_W, ATMO_INNER_H), buf)
	end)
end

local function updateAnalyticalHaloTexture(rig: BodyVisualRig, star: any, starInBillboardSpace: Vector3)
	local ei = rig.HaloEI
	local buf = rig.HaloBuf
	local atmo = rig.Body.AtmosphereParams
	if not ei or not buf or not atmo then return end
	local rSurf = 0.775
	local half = (ATMO_HALO_RES - 1) * 0.5
	local viewDir = Vector3.new(0, 0, 1)
	local starVec = starInBillboardSpace
	local pScale = math.clamp(math.pow(math.max(atmo.SurfacePressureAtm or 1.0, 0.05), 0.28), 0.48, 1.32)
	for iy = 0, ATMO_HALO_RES - 1 do
		local ny = (half - iy) / half
		for ix = 0, ATMO_HALO_RES - 1 do
			local nx = (ix - half) / half
			local r = math.sqrt(nx * nx + ny * ny)
			local colR, colG, colB, alpha = 0, 0, 0, 0
			if r < 1.0 then
				local norm: Vector3
				local radialWeight: number
				local isOuter: boolean
				if r <= rSurf then
					local rn = r / rSurf
					local z = math.sqrt(math.max(0, 1 - rn * rn))
					norm = Vector3.new(nx / rSurf, ny / rSurf, z)
					local limbFresnel = math.pow(1 - z, 3.1)
					radialWeight = (0.04 + limbFresnel * 0.94) * pScale
					isOuter = false
				else
					local invR = 1 / math.max(r, 1e-4)
					norm = Vector3.new(nx * invR, ny * invR, 0.05).Unit
					local h = (r - rSurf) / (1.0 - rSurf)
					local expFalloff = math.exp(-h * 4.8) * (1 - h * h)
					radialWeight = expFalloff * 1.18 * pScale
					isOuter = true
				end
				local col, shellA = evaluateOrbitalAtmo(star, atmo, norm, viewDir, starVec, isOuter)
				local ndotl = norm:Dot(starVec)
				local sunlit = smoothstep(-0.24, 0.22, ndotl)
				local twilight = math.exp(-math.pow((ndotl - 0.01) / 0.22, 2))
				local phase = clamp01(sunlit * 0.95 + twilight * 0.62)
				alpha = clamp01(radialWeight * (0.40 + 0.60 * shellA) * phase)
				colR, colG, colB = col.R, col.G, col.B
			end
			local off = (iy * ATMO_HALO_RES + ix) * 4
			buffer.writeu8(buf, off, math.floor(clamp01(colR) * 255))
			buffer.writeu8(buf, off + 1, math.floor(clamp01(colG) * 255))
			buffer.writeu8(buf, off + 2, math.floor(clamp01(colB) * 255))
			buffer.writeu8(buf, off + 3, math.floor(clamp01(alpha) * 255))
		end
	end
	pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(ATMO_HALO_RES, ATMO_HALO_RES), buf)
	end)
end

-- ============================================================================
-- QUADTREE PATCHES
-- ============================================================================
local function createNode(body: any, faceIndex: number, u0: number, v0: number, u1: number, v1: number, depth: number): PatchNode
	local um = (u0 + u1) * 0.5
	local vm = (v0 + v1) * 0.5
	local centerDir: Vector3 = planetMath.CubeFaceUVToUnitDir(faceIndex, um, vm)
	local r = planetMath.SampleSurface(body, centerDir, false)
	local c00: Vector3 = planetMath.CubeFaceUVToUnitDir(faceIndex, u0, v0)
	local c11: Vector3 = planetMath.CubeFaceUVToUnitDir(faceIndex, u1, v1)
	local chord = (c11 - c00).Magnitude * (body.Radius or 820)
	return {
		Body = body,
		BodyId = body.Id,
		FaceIndex = faceIndex,
		U0 = u0, V0 = v0, U1 = u1, V1 = v1,
		Depth = depth,
		CenterDir = centerDir,
		LocalCenterPos = centerDir * r,
		PatchSize = chord * 0.72,
		AngularRadius = math.acos(math.clamp(centerDir:Dot(c00), -1, 1)),
		State = "none",
		Part = nil,
		Fixed = nil,
		TrueSize = Vector3.one,
		LocalCF = CFrame.identity,
		BoundR = chord * 0.75,
		LastK = -1,
		Shown = false,
		Dead = false,
		Children = nil,
		WantSplit = false,
		ChildrenCover = false,
		Visible = false,
		WantDist = math.huge,
	}
end

local coupleCacheStar: any = nil
local coupleCacheAtmo: any = nil
local coupleGR: number?, coupleGG: number?, coupleGB: number? = nil, nil, nil
local function couplePatchColor(col: Color3, star: any, planet: any, biomeId: string, depth: number): Color3
	if debugOpts.ColorByLODDepth then
		return LOD_DEBUG_COLORS[depth] or Color3.new(1, 1, 1)
	end
	if biomeId == "Lava" or biomeId == "Magma" or biomeId == "LavaRift" then
		-- Up close the voxel ground is CrackedLava (dark crust, glowing cracks), so tiles beyond it
		-- showed as flat bright-yellow sheets cutting through the crust. Use the crust's average look.
		local crust = Color3.fromRGB(58, 30, 22)
		local glow = Color3.new(clamp01(col.R * 1.1), clamp01(col.G * 0.85), clamp01(col.B * 0.6))
		return crust:Lerp(glow, 0.32)
	end
	if atmoScattering and atmoScattering.CoupleSurfaceAlbedo and star then
		-- CoupleSurfaceAlbedo is a per-channel gain that depends only on the star and the atmosphere, so
		-- it is evaluated once per (star, atmosphere) and applied with the same arithmetic per texel.
		local atmo = planet.AtmosphereParams
		if coupleCacheStar ~= star or coupleCacheAtmo ~= atmo then
			coupleCacheStar, coupleCacheAtmo = star, atmo
			local ok, probe = pcall(atmoScattering.CoupleSurfaceAlbedo, Color3.new(0.25, 0.25, 0.25), star, atmo, 0.78)
			if ok and typeof(probe) == "Color3" then
				coupleGR, coupleGG, coupleGB = probe.R * 4, probe.G * 4, probe.B * 4
			else
				coupleGR = nil
			end
		end
		if coupleGR then
			local r, g, b = col.R, col.G, col.B
			local cr = math.min(math.max(r * coupleGR, 0), 1)
			local cg = math.min(math.max(g * (coupleGG :: number), 0), 1)
			local cb = math.min(math.max(b * (coupleGB :: number), 0), 1)
			return Color3.new(r + (cr - r) * 0.45, g + (cg - g) * 0.45, b + (cb - b) * 0.45)
		end
	end
	return col
end

local function releaseNodePart(node: PatchNode)
	if node.Part then
		local p = node.Part
		node.Part = nil
		p:Destroy()
	end
	if node.Fixed then
		local f = node.Fixed
		node.Fixed = nil
		pcall(function() f:Destroy() end)
	end
	if node.Tex then
		local t = node.Tex
		node.Tex = nil
		pcall(function() t:Destroy() end)
	end
	do
		local tr = (node :: any).TexRes
		if tr then
			texTexels = math.max(0, texTexels - tr * tr)
		end
		local na: any = node
		na.TexRes, na.ShadeG, na.ShadeBase, na.ShadeRes, na.ShadeSun, na.PendShade = nil, nil, nil, nil, nil, nil
	end
	texQueue[node] = nil
	if node.State == "ready" then
		livePatchCount = math.max(0, livePatchCount - 1)
	end
	if node.Shown then
		node.Shown = false
		shownPatchCount = math.max(0, shownPatchCount - 1)
	end
	shownLastFrame[node] = nil
	readyNodes[node] = nil
	node.State = if node.State == "baking" then "baking" else "none"
	node.LastK = -1
	wanted[node] = nil
end

local function destroySubtree(node: PatchNode)
	node.Dead = true
	if node.State ~= "baking" then
		releaseNodePart(node)
	end
	wanted[node] = nil
	if node.Children then
		for _, c in ipairs(node.Children) do
			destroySubtree(c)
		end
		node.Children = nil
	end
	node.WantSplit = false
	node.ChildrenCover = false
	node.Visible = false
end

-- Patch template: one FixedSize grid mesh with unique per-vertex position / normal / colour values,
-- so every patch is a FixedSize copy whose attributes are rewritten in place. Dynamic (non-fixed)
-- EditableMeshes reserve a large slice of the device's mesh budget each; avoiding them per patch
-- lets far more terrain tiles fit.
local patchTemplate: EditableMesh? = nil
local patchTemplates: { [number]: EditableMesh } = {}
local function getPatchTemplate(segs: number?): EditableMesh?
	local n = segs or SEGS
	if patchTemplates[n] then
		return patchTemplates[n]
	end
	local patchTemplate: EditableMesh? = nil
	local okE, tmp = pcall(function()
		return AssetService:CreateEditableMesh()
	end)
	if not okE or not tmp then
		return nil
	end
	local G = n + 3 -- grid points per side: the (n+1)^2 surface grid plus one ring of skirt vertices
	local ok = pcall(function()
		local vIds, nIds, cIds, uIds = {}, {}, {}, {}
		for gv = 0, G - 1 do
			for gu = 0, G - 1 do
				local idx = gv * G + gu + 1
				-- the skirt ring sits one cell outside [-1, 1] in template space
				vIds[idx] = tmp:AddVertex(Vector3.new((gu - 1) / n * 2 - 1, (gv - 1) / n * 2 - 1, 0))
				nIds[idx] = tmp:AddNormal(Vector3.new(gu + 1, gv + 1, 60).Unit)
				cIds[idx] = tmp:AddColor(Color3.fromRGB(idx % 256, idx // 256, 7), 1)
				uIds[idx] = tmp:AddUV(Vector2.new(math.clamp((gu - 1) / n, 0, 1), math.clamp((gv - 1) / n, 0, 1)))
			end
		end
		for iv = 0, G - 2 do
			for iu = 0, G - 2 do
				local i00 = iv * G + iu + 1
				local i10 = i00 + 1
				local i01 = i00 + G
				local i11 = i01 + 1
				local f1 = tmp:AddTriangle(vIds[i00], vIds[i10], vIds[i01])
				tmp:SetFaceNormals(f1, { nIds[i00], nIds[i10], nIds[i01] })
				tmp:SetFaceColors(f1, { cIds[i00], cIds[i10], cIds[i01] })
				tmp:SetFaceUVs(f1, { uIds[i00], uIds[i10], uIds[i01] })
				local f2 = tmp:AddTriangle(vIds[i10], vIds[i11], vIds[i01])
				tmp:SetFaceNormals(f2, { nIds[i10], nIds[i11], nIds[i01] })
				tmp:SetFaceColors(f2, { cIds[i10], cIds[i11], cIds[i01] })
				tmp:SetFaceUVs(f2, { uIds[i10], uIds[i11], uIds[i01] })
			end
		end
	end)
	if ok then
		local okF, fx = pcall(function()
			return AssetService:CreateEditableMeshAsync(Content.fromObject(tmp), { FixedSize = true })
		end)
		if okF and fx then
			patchTemplate = fx
		end
	end
	pcall(function() tmp:Destroy() end)
	if patchTemplate then
		patchTemplates[n] = patchTemplate
	end
	return patchTemplate
end

-- FixedSize copy of the template plus per-grid-index attribute ids
local function clonePatchMesh(segs: number?): (EditableMesh?, any, any, any, any)
	local n = segs or SEGS
	local tpl = getPatchTemplate(n)
	if not tpl then
		return nil, nil, nil, nil, nil
	end
	local okC, clone = pcall(function()
		return AssetService:CreateEditableMeshAsync(Content.fromObject(tpl), { FixedSize = true })
	end)
	if not okC or not clone then
		return nil, nil, nil, nil, nil
	end
	local cm: EditableMesh = clone
	local vOf, idxOfV, nOf, cOf, uOf = {}, {}, {}, {}, {}
	local G = n + 3
	for _, vid in ipairs(cm:GetVertices()) do
		local p = cm:GetPosition(vid)
		local gu = math.floor((p.X + 1) * 0.5 * n + 0.5) + 1
		local gv = math.floor((p.Y + 1) * 0.5 * n + 0.5) + 1
		local idx = gv * G + gu + 1
		vOf[idx] = vid
		idxOfV[vid] = idx
	end
	for _, f in ipairs(cm:GetFaces()) do
		local fv = cm:GetFaceVertices(f)
		local fnn = cm:GetFaceNormals(f)
		local fc = cm:GetFaceColors(f)
		local okU, fu = pcall(function() return cm:GetFaceUVs(f) end)
		for q = 1, 3 do
			local i = idxOfV[fv[q]]
			if i then
				nOf[i] = fnn[q]
				cOf[i] = fc[q]
				if okU and fu then
					uOf[i] = fu[q]
				end
			end
		end
	end
	return cm, vOf, nOf, cOf, uOf
end

local function baseTexRes(node: PatchNode): number
	return if node.Depth <= 3 then PATCH_TEX_RES_COARSE elseif node.Depth <= 6 then PATCH_TEX_RES else PATCH_TEX_RES_FINE
end

-- Texture size a tile should have now: the depth rule near the ground; from altitude, enough texels to
-- match its on-screen size (within the shared texel budget).
local function desiredTexRes(node: PatchNode): number
	local base = baseTexRes(node)
	-- Coverage first: tiles and their first textures share one memory pool with these big images, so
	-- sharper copies only start once the view is fully covered and no tile is waiting to bake.
	if quadCamAlt < PATCH_TEX_SCREEN_ALT or not activeQuadCovered or pendingQueueCount > 0 or not node.Tex then
		return base
	end
	local cam = workspace.CurrentCamera
	local vy = if cam then math.max(cam.ViewportSize.Y, 400) else 1080
	local fov = if cam then cam.FieldOfView else 70
	local pxPerRad = vy / (2 * math.tan(math.rad(fov) * 0.5))
	local side = node.PatchSize / 0.72 / 1.41421356
	local d = math.max(((node :: any).LastCamDist or (node :: any).LastDist or 1e7) - side * 0.5, side * 0.25, 1)
	local px = side / d * pxPerRad * PATCH_TEX_DENSITY
	local res = math.clamp(math.ceil(px / 32) * 32, base, PATCH_TEX_RES_MAX)
	local have = (node :: any).TexRes or 0
	local room = PATCH_TEX_TEXEL_BUDGET - (texTexels - have * have)
	if res * res > room then
		res = math.max(base, math.floor(math.sqrt(math.max(room, 0)) / 32) * 32)
	end
	return res
end

-- Relief lighting for orbit textures. A tile's 13x13 vertex normals light only kilometre-scale shapes,
-- so seen from orbit the land looked smooth and blurry. Each orbit texture also carries the sunlight on
-- its own texel-scale slopes, as a ratio to the light on the smooth sphere there (the engine still
-- lights the large shapes, so the day/night terminator and colours stay right). Re-shaded from the
-- cached slopes as the planet turns (no new terrain sampling, same image).
local SHADE_STRENGTH = 0.8
local SHADE_AMBIENT = 0.28
local SHADE_RESHADE_DEG = 2.5

local function sunLocalDir(body: any): Vector3
	local cf = getBodyWorldCF(body)
	local v = getStarCenter() - cf.Position
	if v.Magnitude < 1 then
		return Vector3.yAxis
	end
	return cf:VectorToObjectSpace(v.Unit)
end

local function reliefShadeAt(s: number, t: number, c00: Vector3, c10: Vector3, c01: Vector3, c11: Vector3, gx: number, gy: number, L: Vector3): number
	if gx == 0 and gy == 0 then
		return 1
	end
	local up = (c00 * ((1 - s) * (1 - t)) + c10 * (s * (1 - t)) + c01 * ((1 - s) * t) + c11 * (s * t)).Unit
	local tu = ((c10 - c00) * (1 - t) + (c11 - c01) * t).Unit
	local tv = ((c01 - c00) * (1 - s) + (c11 - c10) * s).Unit
	local n = up - tu * gx - tv * gy
	local nl = n:Dot(L) / n.Magnitude
	local ul = up:Dot(L)
	local ratio = (SHADE_AMBIENT + math.max(nl, 0)) / (SHADE_AMBIENT + math.max(ul, 0))
	return math.clamp(1 + (ratio - 1) * SHADE_STRENGTH, 0.42, 1.55)
end

local function tileCorners(node: PatchNode): (Vector3, Vector3, Vector3, Vector3)
	local f = node.FaceIndex
	return planetMath.CubeFaceUVToUnitDir(f, node.U0, node.V0), planetMath.CubeFaceUVToUnitDir(f, node.U1, node.V0),
		planetMath.CubeFaceUVToUnitDir(f, node.U0, node.V1), planetMath.CubeFaceUVToUnitDir(f, node.U1, node.V1)
end

-- Near the ground the voxel terrain (Grass material, its texture and grass blades) reads about twice
-- as bright and less blue than the raw albedo the tiles use, so past the voxel ring the land showed
-- as a dark band. Dark vegetated land texels are lifted toward the voxel look; bright ground (sand,
-- snow, rock) is left alone. Fades out with camera height so orbit views still match the globe.
-- (measured in daylight: the band rendered at ~(5,20,8) next to voxel grass at ~(14,30,13))
local LAND_MATCH_TARGET = Color3.fromRGB(86, 112, 54) -- the voxel Grass material colour
local LAND_MATCH_MIX = 0.8
local LAND_MATCH_ALT0, LAND_MATCH_ALT1 = 2500, 9000
local function landMatchFor(body: any): number
	local arch = body.Archetype
	if not (arch == nil or arch == "Terrestrial" or arch == "Oceanic" or arch == "SuperEarth") then
		return 0
	end
	return math.clamp((LAND_MATCH_ALT1 - quadCamAlt) / (LAND_MATCH_ALT1 - LAND_MATCH_ALT0), 0, 1)
end
local function matchVoxelLand(c: Color3, k: number): Color3
	local lum = c.R * 0.3 + c.G * 0.59 + c.B * 0.11
	local w = k * math.clamp((0.42 - lum) / 0.22, 0, 1)
	-- only greenish (vegetated) ground: bare soil and rock keep their own colour
	w *= math.clamp((c.G - math.max(c.R, c.B * 0.9)) / 0.06, 0, 1)
	if w <= 0 then
		return c
	end
	-- toward the grass colour, keeping the texel's relative brightness (the mottling survives)
	local s = math.clamp(lum / 0.23, 0.75, 1.25)
	local t = LAND_MATCH_TARGET
	return c:Lerp(Color3.new(math.min(t.R * s, 1), math.min(t.G * s, 1), math.min(t.B * s, 1)), LAND_MATCH_MIX * w)
end

-- Albedo texture for one patch. Pixel centres span the patch edge to edge, so neighbouring tiles
-- sample identical colours along their shared edge. Yields; returns nil if the node died.
local function buildPatchTexture(node: PatchNode, star: any, generation: number): (EditableImage?, number)
	local body = node.Body
	local res = (node :: any).WantTexRes or baseTexRes(node)
	local buf = buffer.create(res * res * 4)
	local shadeOn = quadCamAlt >= PATCH_TEX_SCREEN_ALT and not debugOpts.ColorByLODDepth
	local shadeG: buffer? = if shadeOn then buffer.create(res * res * 8) else nil
	local shadeBase: buffer? = if shadeOn then buffer.create(res * res * 4) else nil
	local shadeL = sunLocalDir(body)
	local c00, c10, c01, c11 = tileCorners(node)
	;(node :: any).PendShade = nil
	local uSpan = node.U1 - node.U0
	local vSpan = node.V1 - node.V0
	local inv = 1 / (res - 1)
	-- Fine surface detail (soil / grass / rock mottling) in world studs. Each octave only appears once
	-- its wavelength spans a few texels, so every LOD level shows detail at its own scale and the
	-- coarser octaves match between levels (no popping of the large patterns).
	local R = body.Radius or 820
	local oceanR = body.OceanRadius or R
	local texel = (node.PatchSize / 0.72) / res
	local seed = ((body.Seed or 42) % 97) * 1.37
	local octW = { 4, 14, 50, 180, 650, 2400 }
	local octA = { 0.10, 0.10, 0.09, 0.08, 0.06, 0.05 }
	local octF = {}
	for k = 1, #octW do
		octF[k] = clamp01((octW[k] / texel - 2.5) / 3) * octA[k]
	end
	local terrestrial = body.Archetype == nil or body.Archetype == "Terrestrial" or body.Archetype == "Oceanic" or body.Archetype == "SuperEarth"
	local rockCol = couplePatchColor(Color3.fromRGB(104, 100, 94), star, body, "Rock", node.Depth)
	local wetCol = couplePatchColor(Color3.fromRGB(120, 112, 90), star, body, "Beach", node.Depth)
	local landK = if debugOpts.ColorByLODDepth then 0 else landMatchFor(body)

	-- Pass 1: surface colour and raw height per texel
	local n2 = res * res
	local hgt = table.create(n2, 0)
	local cr, cg, cb = table.create(n2, 0), table.create(n2, 0), table.create(n2, 0)
	local oce = table.create(n2, false)
	local dirs = table.create(n2)
	local t0 = os.clock()
	for py = 0, res - 1 do
		local v = node.V0 + py * inv * vSpan
		for px = 0, res - 1 do
			local u = node.U0 + px * inv * uSpan
			local dir: Vector3 = planetMath.CubeFaceUVToUnitDir(node.FaceIndex, u, v)
			local _, c, isOcean, rawR, biomeId = planetMath.SampleSurface(body, dir, false)
			local cc = couplePatchColor(c, star, body, biomeId or "Rock", node.Depth)
			if landK > 0 and not isOcean then
				cc = matchVoxelLand(cc, landK)
			end
			local i = py * res + px + 1
			hgt[i] = if typeof(rawR) == "number" then rawR else R
			cr[i], cg[i], cb[i] = cc.R, cc.G, cc.B
			oce[i] = isOcean
			dirs[i] = dir
			if px % 32 == 31 then
				local now = os.clock()
				if streamCharge("tex", now - t0) then
					task.wait()
					if node.Dead or node.State ~= "ready" or generation ~= systemGeneration then
						return nil, res
					end
					now = os.clock()
				end
				t0 = now
			end
		end
	end

	-- Coastline anti-aliasing: a texel is either sea or land, so from altitude the shore was a
	-- staircase of whole texels. Where a texel's neighbours are of the other kind, mix the two colours
	-- by how much of the texel lies above sea level (from its height and the local height gradient),
	-- so the shore runs smoothly between texel centres.
	if body.HasOcean then
		local mixR, mixG, mixB = {}, {}, {}
		for py = 0, res - 1 do
			for px = 0, res - 1 do
				local i = py * res + px + 1
				local me = oce[i]
				local sr, sg, sb, sn = 0, 0, 0, 0
				local gmax = 0
				local h = hgt[i]
				for q = 1, 4 do
					local nx = px + (if q == 1 then -1 elseif q == 2 then 1 else 0)
					local ny = py + (if q == 3 then -1 elseif q == 4 then 1 else 0)
					if nx >= 0 and nx < res and ny >= 0 and ny < res then
						local j = ny * res + nx + 1
						gmax = math.max(gmax, math.abs(hgt[j] - h))
						if oce[j] ~= me then
							sr += cr[j]
							sg += cg[j]
							sb += cb[j]
							sn += 1
						end
					end
				end
				if sn > 0 then
					local land = math.clamp(0.5 + (h - oceanR) / math.max(gmax, 0.3), 0, 1)
					local k = if me then land else 1 - land -- share of the other kind in this texel
					mixR[i], mixG[i], mixB[i] = sr / sn, sg / sn, sb / sn
					mixR[-i] = k
				end
			end
		end
		for i, k in pairs(mixR) do
			if i < 0 then
				local j = -i
				cr[j] += (mixR[j] - cr[j]) * k
				cg[j] += (mixG[j] - cg[j]) * k
				cb[j] += (mixB[j] - cb[j]) * k
			end
		end
	end

	-- Pass 2: slope, relief shading and detail. Texels span texStuds of ground; slopes and the
	-- valley / ridge term come from the height grid itself (no extra terrain samples).
	local texStuds = math.max((dirs[2] - dirs[1]).Magnitude * R, 0.05)
	for py = 0, res - 1 do
		for px = 0, res - 1 do
			local i = py * res + px + 1
			local h = hgt[i]
			local xl = if px > 0 then hgt[i - 1] else h
			local xr = if px < res - 1 then hgt[i + 1] else h
			local yu = if py > 0 then hgt[i - res] else h
			local yd = if py < res - 1 then hgt[i + res] else h
			local sx = (if px > 0 and px < res - 1 then 2 else 1) * texStuds
			local sy = (if py > 0 and py < res - 1 then 2 else 1) * texStuds
			local gx, gy = (xr - xl) / sx, (yd - yu) / sy
			local cosS = 1 / math.sqrt(1 + gx * gx + gy * gy)
			local r, g, b = cr[i], cg[i], cb[i]
			local dir = dirs[i]
			local x, y, z = dir.X * R, dir.Y * R, dir.Z * R
			local isOcean = oce[i]
			local m = 0
			local tint = 0
			for k = 1, #octW do
				local f = octF[k]
				if f > 0 then
					local w = octW[k]
					local nz = math.noise(x / w + seed, y / w, z / w + k * 7.3)
					m += nz * f
					if k == 3 or k == 5 then
						tint += math.noise(x / w + 31.7, y / w + seed, z / w) * f
					end
				end
			end
			if isOcean then
				m *= 0.3
				tint *= 0.3
			elseif terrestrial then
				-- steep ground is bare rock (the same rule the close-up voxel terrain uses), broken up
				-- by noise so cliffs fray into the slopes around them
				local rk = smoothstep(0.86, 0.7, cosS + m * 0.6)
				if rk > 0 then
					r += (rockCol.R - r) * rk
					g += (rockCol.G - g) * rk
					b += (rockCol.B - b) * rk
				end
				-- wet, darker sand just above the waterline
				local elev = h - oceanR
				if elev < 2.5 then
					local wk = (1 - smoothstep(0.5, 2.5, elev)) * 0.55
					r += (wetCol.R - r) * wk
					g += (wetCol.G - g) * wk
					b += (wetCol.B - b) * wk
				end
			end
			-- relief shading: hollows and valley floors a little darker, crests and ridges a little
			-- lighter (sky light and soil moisture), so the shape reads from far away
			local relief = 1
			if not isOcean then
				local cav = ((xl + xr + yu + yd) * 0.25 - h) / texStuds
				relief = 1 - math.clamp(cav * 0.9, -0.12, 0.18)
			end
			local bb = (1 + m * 1.6) * relief
			-- warm/cool drift (drier vs lusher patches)
			local tr, tg, tb = 1 + tint * 0.9, 1 + tint * 0.25, 1 - tint * 0.9
			local off = (i - 1) * 4
			local fr, fg, fb = clamp01(r * bb * tr), clamp01(g * bb * tg), clamp01(b * bb * tb)
			if shadeG and shadeBase then
				local sgx, sgy = if isOcean then 0 else gx, if isOcean then 0 else gy
				buffer.writef32(shadeG, (i - 1) * 8, sgx)
				buffer.writef32(shadeG, (i - 1) * 8 + 4, sgy)
				buffer.writeu8(shadeBase, off, math.floor(fr * 255))
				buffer.writeu8(shadeBase, off + 1, math.floor(fg * 255))
				buffer.writeu8(shadeBase, off + 2, math.floor(fb * 255))
				buffer.writeu8(shadeBase, off + 3, 255)
				local sh = reliefShadeAt(px * inv, py * inv, c00, c10, c01, c11, sgx, sgy, shadeL)
				fr, fg, fb = clamp01(fr * sh), clamp01(fg * sh), clamp01(fb * sh)
			end
			buffer.writeu8(buf, off, math.floor(fr * 255))
			buffer.writeu8(buf, off + 1, math.floor(fg * 255))
			buffer.writeu8(buf, off + 2, math.floor(fb * 255))
			buffer.writeu8(buf, off + 3, 255)
		end
		local now = os.clock()
		if streamCharge("tex", now - t0) then
			task.wait()
			if node.Dead or node.State ~= "ready" or generation ~= systemGeneration then
				return nil, res
			end
			now = os.clock()
		end
		t0 = now
	end
	local ei = meshFactory.CreateEditableImageSafe(res, res)
	if not ei then
		return nil, res, true -- out of image memory
	end
	local ok = pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(res, res), buf)
	end)
	if not ok then
		pcall(function() ei:Destroy() end)
		return nil, res
	end
	if shadeG then
		(node :: any).PendShade = { G = shadeG, Base = shadeBase, Sun = shadeL, Res = res, Tex = ei }
	end
	return ei, res
end

-- Re-light an orbit texture from its cached slopes for the current sun direction. Yields.
local function reshadePatch(node: PatchNode, generation: number): boolean
	local na: any = node
	local G: buffer, base: buffer, res: number, tex = na.ShadeG, na.ShadeBase, na.ShadeRes, node.Tex
	if not G or not base or not res or not tex then
		return false
	end
	local L = sunLocalDir(node.Body)
	local c00, c10, c01, c11 = tileCorners(node)
	local inv = 1 / (res - 1)
	local out = buffer.create(res * res * 4)
	local t0 = os.clock()
	for py = 0, res - 1 do
		for px = 0, res - 1 do
			local i = py * res + px
			local off = i * 4
			local sh = reliefShadeAt(px * inv, py * inv, c00, c10, c01, c11, buffer.readf32(G, i * 8), buffer.readf32(G, i * 8 + 4), L)
			buffer.writeu8(out, off, math.min(255, math.floor(buffer.readu8(base, off) * sh)))
			buffer.writeu8(out, off + 1, math.min(255, math.floor(buffer.readu8(base, off + 1) * sh)))
			buffer.writeu8(out, off + 2, math.min(255, math.floor(buffer.readu8(base, off + 2) * sh)))
			buffer.writeu8(out, off + 3, 255)
		end
		local now = os.clock()
		if streamCharge("tex", now - t0) then
			task.wait()
			if node.Dead or node.State ~= "ready" or node.Tex ~= tex or generation ~= systemGeneration then
				return false
			end
			now = os.clock()
		end
		t0 = now
	end
	local ok = pcall(function()
		tex:WritePixelsBuffer(Vector2.zero, Vector2.new(res, res), out)
	end)
	if ok then
		na.ShadeSun = L
	end
	return ok
end

local function reshadeWorker()
	local minA = math.rad(SHADE_RESHADE_DEG)
	while true do
		local best: PatchNode? = nil
		local bestA = minA
		for node in pairs(shownLastFrame) do
			local na: any = node
			if na.ShadeG and na.ShadeSun and node.Tex then
				local a = math.acos(math.clamp(sunLocalDir(node.Body):Dot(na.ShadeSun), -1, 1))
				if a > bestA then
					best, bestA = node, a
				end
			end
		end
		if best then
			pcall(reshadePatch, best, systemGeneration)
			task.wait()
		else
			task.wait(1)
		end
	end
end

-- Builds the patch geometry, bakes it (FixedSize) and creates its MeshPart. Yields (async bake).
local function bakePatch(node: PatchNode, generation: number)
	local body = node.Body
	local star = getStarData()

	local hasOcean: boolean = (body.HasOcean == true)
	local oceanR: number = body.OceanRadius or body.Radius
	local n = segsFor(node)
	;(node :: any).Segs = n
	local du = (node.U1 - node.U0) / n
	local dv = (node.V1 - node.V0) / n
	local vertAng = (node.AngularRadius * 2 / 1.41421356) / n
	local normEps = math.clamp(vertAng * 0.6, 1.5 / math.max(body.Radius, 1), 0.02)
	-- Skirts: a ring of extra vertices hanging below each tile edge hides the cracks between tiles
	-- of different detail. (The edge vertices themselves used to be pulled down instead, which cut a
	-- V-groove along every tile border: the thin dark seam lines seen across the land.)
	local skirtDrop = math.clamp(node.PatchSize * 0.03, 1, 120)
	-- Coarse tiles span valleys with long straight facets that sit above the real ground, hiding the
	-- voxel terrain and trees under a smooth dark lid when seen from the air while finer tiles are still
	-- loading. Drop land a little under its true height, by up to a quarter of the vertex spacing,
	-- fading to nothing at sea level so coastlines stay where they are.
	local landSinkMax = math.min(node.PatchSize / n * 0.15, 30)
	local seaRef: number = if hasOcean then oceanR else (body.Radius or 0)
	local G = n + 3

	local radii: { number } = table.create((n + 1) * (n + 1), 0) -- drawn surface radius per grid vertex (DrawnRadius)
	local pos: { Vector3 } = table.create(G * G)
	local nor: { Vector3 } = table.create(G * G)
	local col: { Color3 } = table.create(G * G)
	local minP = Vector3.new(math.huge, math.huge, math.huge)
	local maxP = -minP
	local maxDrawR = 0
	local rowT0 = os.clock()
	for iv = 0, n do
		local v = node.V0 + iv * dv
		for iu = 0, n do
			local u = node.U0 + iu * du
			local dir: Vector3 = planetMath.CubeFaceUVToUnitDir(node.FaceIndex, u, v)
			local r, c, isOcean, rawR, biomeId = planetMath.SampleSurface(body, dir, false)
			local drawR = r
			if hasOcean and isOcean then
				-- a few studs under sea level: near the camera OceanWaveRenderer's live surface covers it
				drawR = oceanR - (1.5 + 4 * math.clamp(196.2 / math.max(body.SurfaceGravity or 196.2, 1), 1, 2))
				-- small patches only exist within ~750 studs of the camera, all under the see-through live
				-- sea (1000 studs across): there they drop to the real sea floor (just under the voxel seabed)
				-- so the deep water shows depth instead of a flat blue plane a few studs down
				if node.PatchSize <= DEEP_FLOOR_PATCH and typeof(rawR) == "number" then
					drawR = math.min(drawR, math.max(rawR - 5.5, oceanR - 400))
				end
			elseif hasOcean then
				-- low beaches: the voxel ground there is drawn up to 2.6 studs under its true height
				-- (SEABED_SINK in SphericalVoxelTerrainStreamer); sink this tile the same and a bit more, or
				-- it pokes through the sand as a jagged, untextured lip along the waterline
				local elev = r - oceanR
				local t = math.clamp((elev - 0.4) / 2.6, 0, 1)
				local k = t * t * (3 - 2 * t)
				drawR = r - 3.6 * (1 - k)
			end
			if not (hasOcean and isOcean) and landSinkMax > 0.5 then
				drawR -= math.min(landSinkMax, math.max(r - seaRef - 3, 0) * 0.5)
			end
			radii[iv * (n + 1) + iu + 1] = drawR
			local p = dir * drawR
			if drawR > maxDrawR then
				maxDrawR = drawR
			end
			local idx = (iv + 1) * G + iu + 2
			pos[idx] = p
			nor[idx] = if (hasOcean and isOcean) then dir else planetMath.SampleNormal(body, dir, normEps)
			col[idx] = couplePatchColor(c, star, body, biomeId or "Rock", node.Depth)
			if not (hasOcean and isOcean) and not debugOpts.ColorByLODDepth then
				local lk = landMatchFor(body)
				if lk > 0 then
					col[idx] = matchVoxelLand(col[idx], lk)
				end
			end
			minP = minP:Min(p)
			maxP = maxP:Max(p)
		end
		local rowNow = os.clock()
		if streamCharge("bake", rowNow - rowT0) then
			task.wait() -- spread the noise sampling over frames (shared budget)
			if node.Dead or generation ~= systemGeneration then
				node.State = "none"
				return
			end
			rowNow = os.clock()
		end
		rowT0 = rowNow
	end
	;(node :: any).Radii = radii
	-- skirt ring: copies of the edge vertices, dropped toward the planet centre
	for gv = 0, G - 1 do
		for gu = 0, G - 1 do
			if gu == 0 or gv == 0 or gu == G - 1 or gv == G - 1 then
				local e = math.clamp(gv, 1, G - 2) * G + math.clamp(gu, 1, G - 2) + 1
				local pe = pos[e]
				local p = pe - pe.Unit * skirtDrop
				local idx = gv * G + gu + 1
				pos[idx] = p
				nor[idx] = nor[e]
				col[idx] = col[e]
				minP = minP:Min(p)
				maxP = maxP:Max(p)
			end
		end
	end

	local center = (minP + maxP) * 0.5
	local hmax = math.max((maxP - minP).X, (maxP - minP).Y, (maxP - minP).Z, 1) * 0.5
	local inv = 1 / hmax

	-- Colour textures are added afterwards by texWorker, so terrain coverage streams in as fast as before
	local tex: EditableImage? = nil
	local texRes = PATCH_TEX_RES

	local fixed: EditableMesh? = nil
	local cm, vOf, nOf, cOf, uOf = clonePatchMesh(n)
	if cm and tex and (uOf == nil or uOf[1] == nil) then
		-- template without UVs: fall back to vertex colours
		pcall(function() (tex :: EditableImage):Destroy() end)
		tex = nil
	end
	if cm then
		local white = Color3.new(1, 1, 1)
		local uvScale = (texRes - 1) / texRes
		local uvOff = 0.5 / texRes
		local okW = pcall(function()
			for i = 1, #pos do
				cm:SetPosition(vOf[i], (pos[i] - center) * inv)
				cm:SetNormal(nOf[i], nor[i])
				if tex then
					cm:SetColor(cOf[i], white)
					local iu = math.clamp((i - 1) % G - 1, 0, n)
					local iv = math.clamp((i - 1) // G - 1, 0, n)
					cm:SetUV(uOf[i], Vector2.new(uvOff + iu / n * uvScale, uvOff + iv / n * uvScale))
				else
					-- vertex colours show as-is (like a texture): no gamma pre-encoding. The old ^0.4545 made the
					-- tiles without a texture (image memory full) visibly lighter than textured neighbours, a
					-- patchwork of square tiles, worst on the sea.
					cm:SetColor(cOf[i], col[i])
				end
			end
		end)
		if okW then
			fixed = cm
		else
			pcall(function() cm:Destroy() end)
		end
	end
	if (node.Dead or generation ~= systemGeneration or not fixed) and tex then
		pcall(function() (tex :: EditableImage):Destroy() end)
		tex = nil
	end
	if node.Dead or generation ~= systemGeneration then
		if fixed then
			pcall(function() (fixed :: EditableMesh):Destroy() end)
		end
		node.State = "none"
		return
	end
	if not fixed then
		if (node :: any).Urgent then
			-- A tile that must split (too big to draw at its depth) is waiting on memory: free tiles
			-- nobody can see (pre-baked past the horizon, behind the sea horizon, stale), farthest first.
			local freed = 0
			for _ = 1, 3 do
				local victim: PatchNode? = nil
				local vd = -1
				local myParent = (node :: any).ParentNode
				for rn in pairs(readyNodes) do
					if rn ~= node and ((not rn.Shown) or (rn :: any).HzHidden) and (rn :: any).ParentNode ~= myParent then
						-- unseen tiles that are not part of a split go first, then half-done splits far away
						local d = ((rn :: any).LastDist or 1e9) + (if (rn :: any).Urgent then 0 else 1e8)
						if d > vd then
							victim, vd = rn, d
						end
					end
				end
				if not victim then
					break
				end
				releaseNodePart(victim :: PatchNode)
				freed += 1
			end
			if freed > 0 then
				node.State = "none"
				return
			end
		end
		-- leave real headroom: the tree models, clouds and sky share this budget (6 was eaten again at once)
		patchCap = math.max(48, livePatchCount - 16)
		lastBudgetHit = os.clock()
		node.State = "none"
		return
	end
	local okP, mp = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(fixed :: EditableMesh))
	end)
	if not okP or not mp then
		pcall(function() (fixed :: EditableMesh):Destroy() end)
		if tex then
			pcall(function() (tex :: EditableImage):Destroy() end)
		end
		node.State = "none"
		return
	end
	local part = mp :: MeshPart
	part.Name = string.format("Patch_%s_%d", node.BodyId, node.Depth)
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.DoubleSided = false
	part.Material = Enum.Material.SmoothPlastic
	part.Color = Color3.new(1, 1, 1)
	part.Transparency = 1
	part.CFrame = PARK_CF
	if tex then
		local okT = pcall(function()
			part.TextureContent = Content.fromObject(tex :: EditableImage)
		end)
		if not okT then
			pcall(function() (tex :: EditableImage):Destroy() end)
			tex = nil
		end
	end

	if node.Dead or generation ~= systemGeneration then
		part:Destroy()
		pcall(function() (fixed :: EditableMesh):Destroy() end)
		if tex then
			pcall(function() (tex :: EditableImage):Destroy() end)
		end
		node.State = "none"
		return
	end

	node.TrueSize = part.MeshSize * hmax
	;(node :: any).MaxR = maxDrawR
	node.LocalCF = CFrame.new(center)
	node.BoundR = node.TrueSize.Magnitude * 0.5
	node.Part = part
	node.Fixed = fixed
	node.Tex = tex
	;(node :: any).CIds = cOf
	;(node :: any).UIds = uOf
	node.State = "ready"
	if PATCH_TEX and not debugOpts.ColorByLODDepth and uOf and uOf[1] then
		texQueue[node] = true
	end
	node.LastK = -1
	node.Visit = quadFrame
	readyNodes[node] = true
	livePatchCount += 1
	part.Parent = patchContainer
end

-- Adds the colour texture to ready tiles: biggest-on-screen first. Vertex colours turn white (the
-- texture carries the albedo) in the same frame the texture is bound.
local texBackoff = 8 -- seconds; doubles after each out-of-memory failure (up to 1 min), resets on success
local function texWorker()
	local lightingSvc = game:GetService("Lighting")
	while true do
		if lightingSvc:GetAttribute("GalaxyMapOpen") then
			task.wait(0.15)
			continue
		end
		local best, bestS = nil, math.huge
		-- tiles that must split come first: no new textures while any of them waits for memory
		local urgentWaiting = false
		for wn in pairs(wanted) do
			if (wn :: any).Urgent and wn.State == "none" then
				urgentWaiting = true
				break
			end
		end
		for node in pairs(texQueue) do
			if urgentWaiting then
				break
			end
			if node.State ~= "ready" or node.Dead or not node.Part or not node.Fixed then
				texQueue[node] = nil
			elseif (node :: any).HzHidden then
				-- behind the sea horizon: not worth a texture now (stays queued)
			else
				-- first textures before sharper re-bakes of tiles that already have one
				local s = (if node.Shown then 0 else 1e7) + (if node.Tex then 5e6 else 0)
					+ ((node :: any).LastDist or 1e6) / math.max(node.PatchSize, 1)
				if s < bestS then
					best, bestS = node, s
				end
			end
		end
		if best then
			local node = best :: PatchNode
			texQueue[node] = nil
			local gen = systemGeneration
			local isUpgrade = node.Tex ~= nil
			local nodeAny: any = node
			nodeAny.WantTexRes = desiredTexRes(node)
			local ok, tex, res, outOfMemory = pcall(buildPatchTexture, node, getStarData(), gen)
			if ok and not tex and outOfMemory and isUpgrade then
				-- no memory for a sharper copy: keep the texture it has, try again much later
				nodeAny.NoUpgradeUntil = os.clock() + 30
			elseif ok and not tex and outOfMemory then
				-- the engine's image memory budget is full: keep the vertex colours, try again later
				-- (every failed attempt also printed an engine warning, dozens per second)
				if node.State == "ready" and not node.Dead then
					texQueue[node] = true
				end
				-- Meshes and images share one engine memory budget, and one tile mesh costs about as
				-- much as three 128px textures. An untextured tile is a flat colour from the air, so
				-- hand memory from tiles to textures: allow a few fewer tiles (the deepest stale ones
				-- are evicted first) and retry soon. The cap creeps back up on its own later.
				if livePatchCount > 56 then
					patchCap = math.max(48, math.min(patchCap, livePatchCount - 3))
					lastBudgetHit = os.clock()
					texBackoff = math.max(2, texBackoff * 0.5)
					-- free memory now: drop the deepest tile that is baked but not on screen (a
					-- refinement still waiting for its siblings, or a pre-baked tile past the horizon)
					local victim: PatchNode? = nil
					for rn in pairs(readyNodes) do
						if not rn.Shown and rn ~= node and not (rn :: any).Urgent and (victim == nil or rn.Depth > (victim :: PatchNode).Depth) then
							victim = rn
						end
					end
					if victim then
						releaseNodePart(victim)
					elseif node.Shown then
						-- every tile is on screen and some still have no texture (a blurry flat colour):
						-- draw the far field a little coarser so fewer tiles share the memory
						lodBias = math.min(lodBias * 1.2, 8)
						patchCap = math.max(48, livePatchCount - 6)
					end
				end
				local w = texBackoff
				texBackoff = math.min(texBackoff * 2, 60)
				task.wait(w)
			end
			if ok and tex then
				texBackoff = 8
				local fixed = node.Fixed
				local part = node.Part
				local cIds = (node :: any).CIds
				local uIds = (node :: any).UIds
				local applied = false
				if node.State == "ready" and not node.Dead and part and fixed and cIds and uIds and gen == systemGeneration then
					-- bind the texture first; only whiten the vertex colours once that worked
					applied = pcall(function()
						part.TextureContent = Content.fromObject(tex)
					end)
					if applied then
						local okV = pcall(function()
							local n = (node :: any).Segs or SEGS
							local white = Color3.new(1, 1, 1)
							local uvScale = (res - 1) / res
							local uvOff = 0.5 / res
							local G = n + 3
							for i = 1, G * G do
								local iu = math.clamp((i - 1) % G - 1, 0, n)
								local iv = math.clamp((i - 1) // G - 1, 0, n)
								fixed:SetUV(uIds[i], Vector2.new(uvOff + iu / n * uvScale, uvOff + iv / n * uvScale))
								fixed:SetColor(cIds[i], white)
							end
						end)
						if not okV then
							pcall(function() part.TextureContent = Content.none end)
							applied = false
						end
					end
				end
				if applied then
					local old = node.Tex
					if old and old ~= tex then
						pcall(function() old:Destroy() end)
					end
					local oldRes = (node :: any).TexRes or 0
					texTexels = math.max(0, texTexels - oldRes * oldRes) + res * res
					nodeAny.TexRes = res
					node.Tex = tex
					local ps = nodeAny.PendShade
					if ps and ps.Tex == tex then
						nodeAny.ShadeG, nodeAny.ShadeBase, nodeAny.ShadeRes, nodeAny.ShadeSun = ps.G, ps.Base, ps.Res, ps.Sun
					else
						nodeAny.ShadeG, nodeAny.ShadeBase, nodeAny.ShadeRes, nodeAny.ShadeSun = nil, nil, nil, nil
					end
					nodeAny.PendShade = nil
				else
					pcall(function() tex:Destroy() end)
				end
			end
		else
			task.wait()
		end
	end
end

local function pickNextWanted(): PatchNode?
	local best: PatchNode? = nil
	local bestD = math.huge
	for node in pairs(wanted) do
		if node.Dead or (node.Visit or 0) < quadFrame - 2 then
			-- left the tree (camera moved away) before it was baked
			wanted[node] = nil
			continue
		end
		-- coarse levels first (coverage is built top-down), then biggest on screen
		local score = node.Depth * 100 + node.WantDist / math.max(node.PatchSize, 1)
		if (node :: any).Urgent then
			-- finish one split at a time when memory is short: siblings of tiles already baked first
			score -= 1e6
			local pn = (node :: any).ParentNode
			if pn and pn.Children then
				for _, sib in ipairs(pn.Children) do
					if sib.State == "ready" then
						score -= 1e5
					end
				end
			end
		end
		if node.State == "none" and not node.Dead and score < bestD then
			best = node
			bestD = score
		end
	end
	return best
end

local function bakeWorker()
	while true do
		local node = nil
		-- slowly probe upward again a while after a budget hit (other systems may have freed memory)
		if patchCap < MAX_PATCHES and os.clock() - lastBudgetHit > 20 then
			patchCap += 1
			lastBudgetHit = os.clock() - 10 -- one step up every 10 s
		end
		local nextWanted = pickNextWanted()
		if nextWanted and livePatchCount + bakesInFlight >= patchCap then
			-- Budget full: evict the deepest mesh that the tree no longer visits (e.g. fine surface tiles
			-- left behind after flying up), so coarse tiles for the new view can bake.
			local victim: PatchNode? = nil
			for n in pairs(readyNodes) do
				-- (a stale tile keeps the Urgent flag it had when it was last in the tree: ignore it then,
				-- or a jump from the ground to orbit left every old ground tile unevictable and the view
				-- never loaded)
				if (n.Visit or 0) < quadFrame - 2 and (victim == nil or n.Depth > (victim :: PatchNode).Depth) then
					victim = n
				end
			end
			if not victim then
				-- Nothing stale: drop the deepest tile that is not on screen yet (a refinement that is
				-- waiting on coarser coverage) when a coarser tile is waiting, so the cap can't deadlock.
				local deepest = nextWanted.Depth + 1
				for n in pairs(readyNodes) do
					if not n.Shown and not (n :: any).Urgent and n.Depth > deepest then
						deepest = n.Depth
						victim = n
					end
				end
			end
			if victim then
				releaseNodePart(victim)
			end
		end
		if nextWanted and (livePatchCount + bakesInFlight < patchCap
			or ((nextWanted :: any).Urgent and livePatchCount + bakesInFlight < patchCap + 24)) then
			node = nextWanted
		end
		if node then
			wanted[node] = nil
			node.State = "baking"
			bakesInFlight += 1
			local gen = systemGeneration
			local ok, err = pcall(bakePatch, node, gen)
			bakesInFlight -= 1
			if not ok then
				warn("[PlanetQuadtreeRenderer] patch bake failed: " .. tostring(err))
				node.State = "none"
			end
			if node.Dead and node.State == "ready" then
				releaseNodePart(node)
			end
		else
			task.wait()
		end
	end
end

local function want(node: PatchNode, dist: number)
	if node.State == "none" then
		node.WantDist = dist
		wanted[node] = true
	end
end

local function subtreeCovered(node: PatchNode): boolean
	if not node.Visible then
		return true
	end
	if node.ChildrenCover and (node.WantSplit or node.State ~= "ready") then
		return true
	end
	return node.State == "ready"
end

local function isNodeVisible(node: PatchNode, camLocalUnit: Vector3, cosHorizon: number): boolean
	-- angle-space test: the tile is potentially visible if its nearest edge is inside the horizon
	local ang = math.acos(math.clamp(camLocalUnit:Dot(node.CenterDir), -1, 1))
	local horizonAng = math.acos(math.clamp(cosHorizon, -1, 1))
	return (ang - node.AngularRadius * 1.08) <= horizonAng + 0.004
end

local function updateNode(node: PatchNode, ctx: any): boolean
	if not isNodeVisible(node, ctx.CamLocalUnit, ctx.CosHorizon) then
		if node.Depth == 0 and ctx.CosPrefetch and isNodeVisible(node, ctx.CamLocalUnit, ctx.CosPrefetch) then
			-- Just beyond the horizon: pre-bake / keep the coarse root tile so it is already there when it
			-- rises into view while climbing or flying fast (otherwise the whole surface drops to the globe).
			-- It is never drawn and never blocks coverage.
			if node.Children then
				for _, c in ipairs(node.Children) do
					destroySubtree(c)
				end
				node.Children = nil
			end
			node.WantSplit = false
			node.ChildrenCover = false
			node.Visible = false
			node.Dead = false
			node.Visit = quadFrame
			if node.State == "none" then
				want(node, math.max(1, (ctx.FocusLocal - node.LocalCenterPos).Magnitude) * 4)
			end
			return true
		end
		destroySubtree(node)
		node.Dead = false
		return true
	end
	node.Visible = true
	node.Dead = false
	node.Visit = quadFrame

	local dist = math.max(1, (ctx.FocusLocal - node.LocalCenterPos).Magnitude)
	;(node :: any).LastDist = dist
	local camDist = math.max(1, (ctx.CamLocal - node.LocalCenterPos).Magnitude)
	;(node :: any).LastCamDist = camDist
	local dNear = math.max(1, camDist - node.PatchSize * 0.8)
	local ratio = node.PatchSize / (dist * (1 + (lodBias - 1) * math.clamp((dist - 1500) / 2500, 0, 1)))
	-- A tile too big for one part at its depth is drawn shrunk toward the camera (see the placement
	-- clamp), which pulls it in front of the trees and rocks standing on it: a dark lid with a straight
	-- edge. Measure it the same way the placement does and always split such tiles first.
	local tMax = math.max(node.PatchSize * 1.25, node.TrueSize.X, node.TrueSize.Y, node.TrueSize.Z)
	local dNearFit = math.max(1, math.min(dNear, camDist - node.BoundR))
	local fitBad = (tMax * ScaledSpace.TerrainK(dNearFit)) > 1980
	local maxDepth = ctx.MaxDepth

	if not debugOpts.FreezeLOD then
		local s = node.WantSplit
		if node.Depth >= maxDepth then
			s = false
		elseif (not s) and (ratio > SPLIT_RATIO or fitBad) then
			s = true
		elseif s and ratio < MERGE_RATIO and not fitBad then
			s = false
		end
		node.WantSplit = s
	end

	if node.WantSplit and node.State ~= "ready" and not node.ChildrenCover then
		-- Restricted refinement: only refine nodes that can already draw themselves
		want(node, dist)
		if node.Children then
			local all = true
			for _, c in ipairs(node.Children) do
				if not subtreeCovered(c) then
					all = false
				end
			end
			node.ChildrenCover = all
		end
		if not node.ChildrenCover then
			return false
		end
	end

	if node.WantSplit then
		if not node.Children then
			local um = (node.U0 + node.U1) * 0.5
			local vm = (node.V0 + node.V1) * 0.5
			local nd = node.Depth + 1
			node.Children = {
				createNode(node.Body, node.FaceIndex, node.U0, node.V0, um, vm, nd),
				createNode(node.Body, node.FaceIndex, um, node.V0, node.U1, vm, nd),
				createNode(node.Body, node.FaceIndex, node.U0, vm, um, node.V1, nd),
				createNode(node.Body, node.FaceIndex, um, vm, node.U1, node.V1, nd),
			}
		end
		local all = true
		for _, c in ipairs(node.Children :: { PatchNode }) do
			(c :: any).Urgent = fitBad
			;(c :: any).ParentNode = node
			if not updateNode(c, ctx) then
				all = false
			end
		end
		node.ChildrenCover = all
		if all then
			if node.State == "ready" then
				releaseNodePart(node)
			end
			wanted[node] = nil
			return true
		end
		if node.State ~= "ready" then
			want(node, dist)
		end
		return node.State == "ready"
	end

	-- Leaf
	if node.State == "ready" then
		if node.Children then
			for _, c in ipairs(node.Children) do
				destroySubtree(c)
			end
			node.Children = nil
		end
		node.ChildrenCover = false
		return true
	end
	want(node, dist)
	if node.Children then
		local all = true
		for _, c in ipairs(node.Children) do
			if not subtreeCovered(c) then
				all = false
			end
		end
		node.ChildrenCover = all
		return all
	end
	node.ChildrenCover = false
	return false
end

local function emitNode(node: PatchNode, out: { PatchNode })
	if not node.Visible then
		return
	end
	-- A node without its own mesh draws whatever its children can draw: one child still baking (e.g.
	-- just risen over the horizon) leaves only its own small gap instead of hiding all its siblings.
	if node.Children and (node.State ~= "ready" or (node.ChildrenCover and node.WantSplit)) then
		for _, c in ipairs(node.Children) do
			emitNode(c, out)
		end
		return
	end
	if node.State == "ready" then
		out[#out + 1] = node
		if node.Depth > maxDepthShown then
			maxDepthShown = node.Depth
		end
	end
end

local function clearQuadtreeFor(bodyId: string?)
	for id, roots in pairs(rootsByPlanet) do
		if bodyId == nil or id == bodyId then
			for _, root in ipairs(roots) do
				destroySubtree(root)
				root.Dead = false
			end
		end
	end
end

local function computeMaxDepth(body: any): number
	local rootArc = (body.Radius or 820) * math.pi / 4
	return math.clamp(math.ceil(math.log(rootArc / TARGET_LEAF_STUDS, 2)), 3, 11)
end

-- ============================================================================
-- BODY RIGS (globes etc.)
-- ============================================================================
local function clearBodyRigs()
	globeHiToken += 1
	if globeHiRig and globeHiRig.HiAlbedo then
		local hi = globeHiRig.HiAlbedo
		globeHiRig.HiAlbedo = nil
		pcall(function() hi:Destroy() end)
	end
	globeHiRig = nil
	clearQuadtreeFor(nil)
	table.clear(rootsByPlanet)
	table.clear(wanted)
	table.clear(readyNodes)
	activeQuadBodyId = nil
	for _, rig in ipairs(bodyRigOrder) do
		for _, p in ipairs(rig.GlobeParts) do p:Destroy() end
		for _, p in ipairs(rig.OceanParts) do p:Destroy() end
		for _, p in ipairs(rig.RingParts) do p:Destroy() end
		for _, p in ipairs(rig.AtmoInnerParts) do p:Destroy() end
		for _, p in ipairs(rig.AtmoOuterParts) do p:Destroy() end
		if rig.HaloPart then rig.HaloPart:Destroy() end
		if rig.HaloEI then pcall(function() (rig.HaloEI :: EditableImage):Destroy() end) end
	end
	table.clear(bodyRigs)
	table.clear(bodyRigOrder)
	table.clear(atmosphereFadeByPlanet)
	if meshFactory and meshFactory.ReleaseSystemMeshes then
		meshFactory.ReleaseSystemMeshes()
	end
end

local function buildSystemBodies()
	systemGeneration += 1
	local myGeneration = systemGeneration
	local hadPrevious = (#bodyRigOrder > 0)
	clearBodyRigs()
	if hadPrevious then
		task.wait(0.18)
	end
	-- two regenerations close together (e.g. a seed + climate sync) used to run two builds at once
	-- and leave every globe and atmosphere shell doubled; only the newest build may continue
	if myGeneration ~= systemGeneration then return end
	if not planetRegistry or not planetsContainer or not meshFactory then return end

	local star = getStarData()
	local bodies = planetRegistry.Bodies or planetRegistry.Planets
	if not bodies then return end

	local idList: { string } = {}
	local visited: { [string]: boolean } = {}
	for _, id in ipairs(planetRegistry.Order or {}) do
		if bodies[id] and not visited[id] then
			visited[id] = true
			idList[#idList + 1] = id
		end
	end
	for id in pairs(bodies) do
		if not visited[id] then
			visited[id] = true
			idList[#idList + 1] = id
		end
	end

	for _, id in ipairs(idList) do
		if myGeneration ~= systemGeneration then
			return
		end
		local body = bodies[id]
		if body and body.IsSpherical and not body.IsStation and body.Kind ~= "Star" then
			local R: number = body.Radius or 800
			local oblate: number = body.Oblateness or 0

			local globe = meshFactory.CreateDisplacedPlanetGlobe(body, star, planetsContainer, planetMath, atmoScattering)

			local ringParts: { BasePart } = {}
			local ringCFs: { CFrame } = {}
			if body.HasRings then
				local ringBundle = meshFactory.CreateRingDisc(body, star, planetsContainer)
				if ringBundle then
					ringParts = ringBundle.Parts
					ringCFs = ringBundle.LocalCFs
				end
			end

			local atmoInnerParts: { BasePart } = {}
			local atmoInnerCFs: { CFrame } = {}
			local atmoOuterParts: { BasePart } = {}
			local atmoOuterCFs: { CFrame } = {}
			local haloPart: Part? = nil
			local haloBB: BillboardGui? = nil
			local haloImg: ImageLabel? = nil
			local haloEI: EditableImage? = nil
			local haloBuf: buffer? = nil
			local trueDiameter = R * 2.04 + (body.MaxElevation or 0) * 2

			local atmo = body.AtmosphereParams
			if atmo and atmo.HasAtmosphere then
				local atmoH = math.max((body.OuterAtmosphere or R) - R, R * 0.02)
				local innerR = R + atmoH * 0.55
				atmoInnerParts, atmoInnerCFs = meshFactory.CreateShellPartsForBody(body, innerR, oblate, "AtmoInner_" .. id, planetsContainer)
				for _, ap in ipairs(atmoInnerParts) do
					ap.Material = Enum.Material.Neon
					ap.Color = Color3.fromRGB(110, 178, 255)
					ap.Transparency = 0.87
					if ap:IsA("MeshPart") then
						ap.DoubleSided = false
					end
				end
				local outerR = R + atmoH
				atmoOuterParts, atmoOuterCFs = meshFactory.CreateShellPartsForBody(body, outerR, oblate, "AtmoOuter_" .. id, planetsContainer)
				for _, op in ipairs(atmoOuterParts) do
					op.Material = Enum.Material.Neon
					op.Transparency = 0.93
					op.Color = Color3.fromRGB(108, 178, 255)
				end
				trueDiameter = math.max(trueDiameter, outerR * 2)

				local hp = Instance.new("Part")
				hp.Name = "AtmoHalo_" .. id
				hp.Anchored = true
				hp.CanCollide = false
				hp.CanQuery = false
				hp.CanTouch = false
				hp.CastShadow = false
				hp.Transparency = 1
				hp.Size = Vector3.new(1, 1, 1)
				hp.CFrame = PARK_CF
				hp.Parent = planetsContainer

				local bb = Instance.new("BillboardGui")
				bb.Name = "RayleighLimbHalo"
				bb.Size = UDim2.new(100, 0, 100, 0)
				bb.AlwaysOnTop = false
				bb.LightInfluence = 0
				bb.Brightness = 1.95
				bb.MaxDistance = math.huge
				bb.Active = false
				bb.Parent = hp

				local img = Instance.new("ImageLabel")
				img.Size = UDim2.fromScale(1, 1)
				img.BackgroundTransparency = 1
				img.ImageColor3 = Color3.new(1, 1, 1)
				img.ImageTransparency = 1
				img.Parent = bb

				haloEI = meshFactory.CreateEditableImageSafe(ATMO_HALO_RES, ATMO_HALO_RES)
				if haloEI then
					haloBuf = buffer.create(ATMO_HALO_RES * ATMO_HALO_RES * 4)
					pcall(function()
						img.ImageContent = Content.fromObject(haloEI :: EditableImage)
					end)
				end
				haloPart, haloBB, haloImg = hp, bb, img
			end
			if body.HasRings and body.RingOuterRadius then
				trueDiameter = math.max(trueDiameter, body.RingOuterRadius * 2)
			end

			local rig: BodyVisualRig = {
				Id = id,
				Body = body,
				GlobeParts = globe.Parts,
				GlobeLocalCFs = globe.LocalCFs,
				OceanParts = globe.OceanParts,
				OceanLocalCFs = globe.OceanLocalCFs,
				RingParts = ringParts,
				RingLocalCFs = ringCFs,
				AtmoInnerParts = atmoInnerParts,
				AtmoInnerLocalCFs = atmoInnerCFs,
				AtmoInnerEI = nil,
				AtmoInnerBuf = nil,
				AtmoOuterParts = atmoOuterParts,
				AtmoOuterLocalCFs = atmoOuterCFs,
				HaloPart = haloPart,
				HaloBillboard = haloBB,
				HaloImage = haloImg,
				HaloEI = haloEI,
				HaloBuf = haloBuf,
				LastAtmoUpdate = 0,
				LastStarLocalDir = Vector3.zero,
				LastCamLocalDir = Vector3.zero,
				LastHaloStar2D = Vector3.zero,
				TrueDiameter = trueDiameter,
				BaseAlbedo = globe.TextureImages and globe.TextureImages[1] or nil,
				HiAlbedo = nil,
			}
			if atmo and atmo.HasAtmosphere then
				updateAnalyticalHaloTexture(rig, star, Vector3.new(0.82, 0.32, 0.48).Unit)
			end

			bodyRigs[id] = rig
			bodyRigOrder[#bodyRigOrder + 1] = rig
			atmosphereFadeByPlanet[id] = 0

			if body.IsLandable ~= false and body.Archetype ~= "GasGiant" and body.Archetype ~= "IceGiant" then
				local roots: { PatchNode } = {}
				local step = 2 / ROOT_GRID
				for faceIdx = 1, 6 do
					for iy = 0, ROOT_GRID - 1 do
						local v0 = -1 + iy * step
						for ix = 0, ROOT_GRID - 1 do
							local u0 = -1 + ix * step
							roots[#roots + 1] = createNode(body, faceIdx, u0, v0, u0 + step, v0 + step, 0)
						end
					end
				end
				rootsByPlanet[id] = roots
				maxDepthByPlanet[id] = computeMaxDepth(body)
			end
		end
	end
end

-- ============================================================================
-- PER-FRAME
-- ============================================================================
-- A world under a solid cloud deck (Venus-like) shows only its cloud tops from orbit: the ground
-- tiles hand over to the smooth deck globe a little above the clouds
local DECK_MAX_ALT_R = 0.1
local function quadMaxAltR(b: any): number
	local ph = b.Physics
	if ph and ph.CloudKind == "H2SO4" and (ph.Clouds or 0) > 0.9 then
		return DECK_MAX_ALT_R
	end
	return QUAD_MAX_ALT_R
end

local function chooseQuadBody(camPos: Vector3): any?
	local frame = planetRegistry.Frame
	if frame and frame.Rotating and frame.RefId and rootsByPlanet[frame.RefId] then
		local fb = planetRegistry.Bodies[frame.RefId]
		if fb and quadMaxAltR(fb) >= QUAD_MAX_ALT_R or (fb and (camPos - fb.Center).Magnitude - fb.Radius < fb.Radius * quadMaxAltR(fb)) then
			return fb
		end
		return nil
	end
	local best: any = nil
	local bestSurf = math.huge
	for id in pairs(rootsByPlanet) do
		local b = planetRegistry.Bodies[id]
		if b then
			local sd = (camPos - b.Center).Magnitude - b.Radius
			if sd < b.Radius * quadMaxAltR(b) and sd < bestSurf then
				best = b
				bestSurf = sd
			end
		end
	end
	return best
end

local lastQuadCtx: any = nil
local lastFailedRoots = 0
local function updateQuadtree(body: any?, camPos: Vector3, focusPos: Vector3): { PatchNode }
	local out: { PatchNode } = {}
	maxDepthShown = 0
	quadFrame += 1
	local newId = if body then body.Id else nil
	if newId ~= activeQuadBodyId then
		if activeQuadBodyId then
			clearQuadtreeFor(activeQuadBodyId)
		end
		activeQuadBodyId = newId
		activeQuadCovered = false
		quadDrawPatches = false
		lastCoveredClock = nil
	end
	if not body or not useSmoothMesh or not debugOpts.ShowQuadtree then
		activeQuadCovered = false
		quadDrawPatches = false
		lastCoveredClock = nil
		return out
	end
	local roots = rootsByPlanet[body.Id]
	if not roots then
		return out
	end
	local worldCF = getBodyWorldCF(body)
	local camLocal = worldCF:PointToObjectSpace(camPos)
	local camDist = camLocal.Magnitude
	local R0 = body.Radius or 820
	local maxEl = body.MaxElevation or 0
	local R = R0 + maxEl
	quadCamAlt = camDist - R0
	-- Geometric horizon: the camera sees the occluding sphere r0 out to acos(r0/d), and peaks up
	-- to R can poke above it from a further acos(r0/R). Everything beyond is hidden.
	local r0 = R0 - maxEl * 0.15
	if body.HasOcean and body.OceanRadius then
		r0 = math.max(r0, body.OceanRadius)
	end
	local dEff = math.max(camDist, r0 + 1)
	local horizonAng = math.acos(math.clamp(r0 / dEff, -1, 1)) + math.acos(math.clamp(r0 / R, -1, 1))
	local ctx = {
		CamLocal = camLocal,
		FocusLocal = worldCF:PointToObjectSpace(focusPos),
		CamLocalUnit = if camDist > 1 then camLocal.Unit else Vector3.yAxis,
		CosHorizon = math.cos(math.min(horizonAng, math.pi)),
		CosPrefetch = math.cos(math.min(horizonAng + 0.24, math.pi)),
		MaxDepth = maxDepthByPlanet[body.Id] or 8,
	}
	local covered = true
	local failedRoots = 0
	for _, root in ipairs(roots) do
		if not updateNode(root, ctx) then
			covered = false
			failedRoots += 1
		end
	end
	activeQuadCovered = covered
	if covered then
		lastCoveredClock = os.clock()
	end
	-- Near the surface the globe is never a usable stand-in (it is a coarse far-field proxy), so keep
	-- drawing the tiles there even while a few are still streaming in.
	quadDrawPatches = covered
		or (lastCoveredClock ~= nil and os.clock() - (lastCoveredClock :: number) < COVER_GRACE)
		or (lastCoveredClock ~= nil and camDist - R0 < R0 * 0.25)
	lastQuadCtx = ctx
	lastFailedRoots = failedRoots
	for _, root in ipairs(roots) do
		emitNode(root, out)
	end
	return out
end

-- Parts already parked out of sight: re-sending them to PARK_CF every frame only cost BulkMoveTo time
local parkedParts: { [BasePart]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local lastPlaceCamPos: Vector3? = nil
local lastPlaceBodyCF: CFrame? = nil

local function placeBodyRig(rig: BodyVisualRig, camCF: CFrame, star: any, isQuadBody: boolean, now: number, idx: number, numRigs: number, moveParts: { BasePart }, moveCFs: { CFrame }, state: any)
	local camPos = camCF.Position
	local body = rig.Body
	local worldCF = getBodyWorldCF(body)
	local center: Vector3 = body.Center or worldCF.Position
	local R: number = body.Radius or 800
	local toCam = camPos - center
	local camDist = math.max(toCam.Magnitude, 1)
	local camDirW = toCam / camDist
	local surfDist = camDist - R
	local fade = atmosphereFadeByPlanet[rig.Id] or 0

	local function push(part: BasePart, cf: CFrame)
		local n = #moveParts + 1
		moveParts[n] = part
		moveCFs[n] = cf
	end
	local function hide(part: BasePart)
		if parkedParts[part] then
			return
		end
		parkedParts[part] = true
		if part.Transparency < 1 then
			part.Transparency = 1
		end
		push(part, PARK_CF)
	end
	local function placeScaled(part: BasePart, trueCF: CFrame, k: number)
		parkedParts[part] = nil
		local ts = trueSizeOf(part)
		local s = ts * k
		if math.abs(part.Size.X - s.X) > s.X * 0.002 or math.abs(part.Size.Y - s.Y) > math.max(s.Y * 0.002, 0.001) then
			part.Size = Vector3.new(math.max(s.X, 0.001), math.max(s.Y, 0.001), math.max(s.Z, 0.001))
		end
		push(part, ScaledSpace.Place(camPos, trueCF, k))
	end

	local dNear = math.max(surfDist - (body.MaxElevation or 0), 1)
	local k = ScaledSpace.BodyK(dNear, rig.TrueDiameter)

	-- Globe + ocean: hidden while this body's quadtree fully covers it
	local hideGlobe = (isQuadBody and quadDrawPatches) or not debugOpts.ShowOrbitalShell
	for i, gp in ipairs(rig.GlobeParts) do
		if hideGlobe then
			hide(gp)
		else
			if gp.Transparency ~= 0 then gp.Transparency = 0 end
			placeScaled(gp, worldCF * rig.GlobeLocalCFs[i], k)
		end
	end
	for i, op in ipairs(rig.OceanParts) do
		-- The baked globe already carries the ocean surface; a separate ocean sphere z-fights with it.
		if true then
			hide(op)
		else
			if op.Transparency ~= 0.18 then op.Transparency = 0.18 end
			placeScaled(op, worldCF * rig.OceanLocalCFs[i], k)
		end
	end
	-- Rings sit in the equator plane: the body's orientation without its daily spin. The world frame
	-- co-rotates with the home planet, so the bare TiltCF left rings at the wrong angle to the globe.
	local ks = body.KinematicState
	local ringBaseCF = if ks and typeof(ks.RotCF) == "CFrame"
		then worldCF * ks.RotCF:Inverse() -- ring pieces already carry RingTiltCF in their local frames
		else CFrame.new(center)
	-- Inside the ring layer the real ring particles (RingParticleField) take over: fade the flat
	-- disc out between 2500 and 400 studs from the ring plane
	local ringFade = 0
	if body.Id ~= nil and workspace:GetAttribute("RingFieldBody") == body.Id then
		local h = workspace:GetAttribute("RingFieldH") or 1e9
		local t = math.clamp((h - 400) / 2100, 0, 1)
		ringFade = 1 - t * t * (3 - 2 * t)
	end
	for i, rp in ipairs(rig.RingParts) do
		if ringFade >= 0.995 then
			hide(rp)
		else
			local base = rp:GetAttribute("BaseTransparency")
			if base == nil then
				base = rp.Transparency
				rp:SetAttribute("BaseTransparency", base)
			end
			local want = base + (1 - base) * ringFade
			if math.abs(rp.Transparency - want) > 0.004 then
				rp.Transparency = want
			end
			placeScaled(rp, ringBaseCF * rig.RingLocalCFs[i], k)
		end
	end

	local atmo = body.AtmosphereParams
	if not (atmo and atmo.HasAtmosphere) then
		return
	end
	local atmoH = math.max((body.OuterAtmosphere or R) - R, 1)
	local starPos = getStarCenter()
	local toStarW = starPos - center
	local toStarUnit = if toStarW.Magnitude > 1 then toStarW.Unit else Vector3.new(1, 0.3, 0).Unit
	local showAtmo = debugOpts.ShowHalo and (fade < 0.96) and surfDist > atmoH * 1.05
	-- Legacy Neon shells glow on the night side too; the limb halo carries the atmosphere until the
	-- physically based atmosphere replaces both.
	local showShells = false
	local atmoVis = clamp01(1 - fade)
	local localStarNow = worldCF:VectorToObjectSpace(toStarUnit).Unit
	local camLocalNow = worldCF:VectorToObjectSpace(camDirW).Unit

	-- Shells use their own k so they always sit in the body band (behind any terrain)
	local kShell = ScaledSpace.BodyK(math.max(surfDist - atmoH, 1), rig.TrueDiameter)
	local phaseCos = camDirW:Dot(toStarUnit)
	local sunlitShellFactor = 0.25 + 0.75 * smoothstep(-0.60, 0.50, phaseCos)
	local limbDayCol, _ = evaluateOrbitalAtmo(star, atmo, (camLocalNow:Cross(Vector3.yAxis) + localStarNow).Unit, camLocalNow, localStarNow, false)
	local innerVis = atmoVis * smoothstep(atmoH * 1.0, R * 0.28, surfDist) * sunlitShellFactor
	for i, ap in ipairs(rig.AtmoInnerParts) do
		if showShells and showAtmo and innerVis > 0.02 then
			ap.Color = limbDayCol
			ap.Transparency = math.clamp(1 - innerVis * 0.13, 0.87, 0.99)
			placeScaled(ap, worldCF * rig.AtmoInnerLocalCFs[i], kShell)
		else
			hide(ap)
		end
	end
	local outerVis = atmoVis * smoothstep(atmoH * 1.4, R * 0.42, surfDist) * sunlitShellFactor
	if #rig.AtmoOuterParts > 0 then
		local outerCol, _ = evaluateOrbitalAtmo(star, atmo, (camLocalNow:Cross(Vector3.yAxis) + localStarNow).Unit, camLocalNow, localStarNow, true)
		for i, op in ipairs(rig.AtmoOuterParts) do
			if showShells and showAtmo and outerVis > 0.02 then
				op.Color = outerCol
				op.Transparency = math.clamp(1 - outerVis * 0.07, 0.93, 0.99)
				placeScaled(op, worldCF * rig.AtmoOuterLocalCFs[i], kShell)
			else
				hide(op)
			end
		end
	end

	-- Limb halo billboard: exact angular size, drawn just in front of the (scaled) globe, or right behind
	-- the terrain band for the body the player is on.
	if rig.HaloPart and rig.HaloBillboard and rig.HaloImage then
		-- Superseded by the physically based AtmosphereScatterRenderer
		local haloVis = 0
		if haloVis > 0.01 then
			local sinA = math.clamp(R / camDist, 0.0005, 0.985)
			local tanA = sinA / math.sqrt(1 - sinA * sinA)
			local projDist: number
			if isQuadBody and quadDrawPatches then
				projDist = ScaledSpace.TERRAIN_MAX + 120
			else
				projDist = math.max(dNear * k * 0.97, 30)
			end
			local apparentR = projDist * tanA
			local haloDiam = (apparentR / 0.775) * 2
			push(rig.HaloPart, CFrame.new(camPos - camDirW * projDist))
			rig.HaloBillboard.Size = UDim2.new(haloDiam, 0, haloDiam, 0)
			rig.HaloImage.ImageTransparency = math.clamp(1 - haloVis * 0.94, 0.04, 1)
		else
			rig.HaloImage.ImageTransparency = 1
		end
	end

	if showAtmo and (not state.updatedOneAtmo) and (now - rig.LastAtmoUpdate) >= ATMO_UPDATE_INTERVAL then
		local isRoundRobin = (idx == ((atmoRoundRobinIdx - 1) % math.max(1, numRigs)) + 1)
		if isRoundRobin or (surfDist < R * 3.5) then
			local bbRight = camCF.RightVector
			local bbUp = camCF.UpVector
			local starBB = Vector3.new(toStarUnit:Dot(bbRight), toStarUnit:Dot(bbUp), toStarUnit:Dot(camDirW))
			starBB = if starBB.Magnitude > 1e-4 then starBB.Unit else Vector3.zAxis
			if starBB:Dot(rig.LastHaloStar2D) < 0.995 or rig.LastAtmoUpdate == 0 then
				updateAnalyticalHaloTexture(rig, star, starBB)
				rig.LastHaloStar2D = starBB
			end
			rig.LastAtmoUpdate = now
			state.updatedOneAtmo = true
			atmoRoundRobinIdx += 1
		end
	end
end

-- Scale factor a concentric shell (clouds etc.) of radius shellR around bodyId must use so it stays
-- depth-consistent with how this renderer draws that body: same homothety as the globe, or, while the
-- body's terrain patches are shown, a factor that keeps the shell in front of the terrain band.
function PlanetQuadtreeRenderer.GetShellScale(bodyId: string, camPos: Vector3, shellR: number): number?
	local rig = bodyRigs[bodyId]
	if not rig then
		return nil
	end
	local body = rig.Body
	local center: Vector3 = body.Center or getBodyWorldCF(body).Position
	local camDist = (camPos - center).Magnitude
	if bodyId == activeQuadBodyId and quadDrawPatches then
		local d = math.max(camDist - shellR, 1)
		return math.min(ScaledSpace.TerrainK(d), ScaledSpace.MAX_PART * 0.98 / math.max(shellR * 2, 1))
	end
	local dNear = math.max(camDist - (body.Radius or 0) - (body.MaxElevation or 0), 1)
	local k = ScaledSpace.BodyK(dNear, rig.TrueDiameter)
	return k
end

local function setGlobeTexture(rig: any, ei: EditableImage?)
	if not ei then return end
	for _, gp in ipairs(rig.GlobeParts) do
		if gp:IsA("MeshPart") then
			pcall(function()
				gp.TextureContent = Content.fromObject(ei)
			end)
		end
	end
end

-- Nearest planet within GLOBE_HI_ALT radii: swap in a 1024x512 albedo (built in the background).
-- Only one planet holds it; the previous one goes back to its 256x128 map.
local function updateGlobeHiRes(camPos: Vector3)
	if not meshFactory or not meshFactory.BuildPlanetAlbedoAsync then return end
	local best, bestAlt = nil, math.huge
	for _, rig in ipairs(bodyRigOrder) do
		if rig.BaseAlbedo and #rig.GlobeParts == 1 then
			local b = rig.Body
			local R = b.Radius or 800
			local altR = ((camPos - (b.Center or Vector3.zero)).Magnitude - R) / R
			if altR < bestAlt then
				best, bestAlt = rig, altR
			end
		end
	end
	-- Well inside tile range the globe is not drawn: its 1024x512 map (2 MB of the shared image/mesh pool,
	-- about 30 tile textures) is freed there and rebuilt on the way out, before the globe takes over.
	if best and bestAlt < QUAD_MAX_ALT_R * 0.6 then
		if globeHiRig then
			local old = globeHiRig
			globeHiRig = nil
			globeHiToken += 1
			setGlobeTexture(old, old.BaseAlbedo)
			if old.HiAlbedo then
				local hi = old.HiAlbedo
				old.HiAlbedo = nil
				pcall(function() hi:Destroy() end)
			end
		end
		return
	end
	-- A moon seen through a narrow view (Director camera, zoom) fills the screen from far away: it
	-- was showing its 256x128 map there and looked pixelated
	local cam = workspace.CurrentCamera
	local fov = if cam then cam.FieldOfView else 70
	local hiAlt = GLOBE_HI_ALT * math.clamp(70 / math.max(fov, 1), 1, 6)
	if not best or bestAlt > hiAlt or best == globeHiRig or bestAlt < QUAD_MAX_ALT_R * 0.8 then
		return
	end
	if globeHiRig then
		local old = globeHiRig
		setGlobeTexture(old, old.BaseAlbedo)
		if old.HiAlbedo then
			local hi = old.HiAlbedo
			old.HiAlbedo = nil
			pcall(function() hi:Destroy() end)
		end
	end
	globeHiToken += 1
	local token = globeHiToken
	globeHiRig = best
	local rig = best
	task.spawn(function()
		local ei = meshFactory.BuildPlanetAlbedoAsync(rig.Body, getStarData(), GLOBE_HI_W, GLOBE_HI_H, function()
			return token ~= globeHiToken
		end, 0.006)
		if not ei then return end
		if token ~= globeHiToken then
			pcall(function() ei:Destroy() end)
			return
		end
		rig.HiAlbedo = ei
		setGlobeTexture(rig, ei)
	end)
end

local function renderStep()
	streamFrame += 1
	do
		local t = os.clock()
		-- while the ground is not fully covered (arriving at a planet, fast travel) streaming gets priority
		-- perf: once the view is covered the remaining bakes are only upgrades, so they get no extra
		-- time on slow frames (was up to 2x, which fed straight back into a low frame rate)
		streamFrameScale = math.clamp((t - streamLastClock) * 60, 1, if activeQuadCovered then 1 else 5)
		streamLastClock = t
	end
	local camera = workspace.CurrentCamera
	if not camera or not planetRegistry then return end
	local camCF = camera.CFrame
	local camPos = camCF.Position
	local star = getStarData()
	local now = os.clock()
	updateGlobeHiRes(camPos)

	local leadOffset = if velocityHint.Magnitude > 80 then (velocityHint * 0.45) else Vector3.zero
	if leadOffset.Magnitude > 420 then leadOffset = leadOffset.Unit * 420 end
	local focusPos = camPos + leadOffset

	local moveParts: { BasePart } = {}
	local moveCFs: { CFrame } = {}

	-- 1. Quadtree for the body we are on / near
	local quadBody = chooseQuadBody(camPos)
	local shownList = updateQuadtree(quadBody, camPos, focusPos)
	pendingQueueCount = 0
	local qaUrgent = 0
	for wn in pairs(wanted) do
		pendingQueueCount += 1
		if (wn :: any).Urgent then
			qaUrgent += 1
		end
	end
	-- LOD budget feedback: when the mesh budget is full and tiles are still waiting, coarsen the far
	-- field (not the ground under the camera) until the wanted set fits; relax again when there is room.
	if pendingQueueCount > 0 and livePatchCount + bakesInFlight >= patchCap - 2 then
		lodBias = math.min(lodBias * 1.02, 8)
	elseif livePatchCount < patchCap * 0.9 then
		lodBias = math.max(lodBias / 1.005, 1)
	end

	local thisFrame: { [PatchNode]: boolean } = {}
	-- Patches and the globe use different scaled-space depths, so they are never drawn together:
	-- patches only once they cover every visible part of the body, otherwise the globe alone.
	if quadBody and quadDrawPatches then
		local bodyCF = getBodyWorldCF(quadBody)
		-- The camera jitters by ~1e-7 studs even when still; treat sub-millistud motion as no motion so
		-- an idle view does not re-send every tile each frame (placement error stays < 0.001 stud).
		local camStill = lastPlaceCamPos ~= nil and (camPos - lastPlaceCamPos).Magnitude < 1e-3 and lastPlaceBodyCF == bodyCF
		if not camStill then
			lastPlaceCamPos = camPos
			lastPlaceBodyCF = bodyCF
		end
		local placeCam = lastPlaceCamPos :: Vector3
		-- Tiles wholly behind the sea-level horizon (their highest point included) can't be seen, but in
		-- scaled space a far tile can be drawn in front of the sea tile that should hide it: thin green
		-- streaks over the sea at the horizon. Hide those.
		local hzCam = bodyCF:PointToObjectSpace(placeCam)
		local hzD = hzCam.Magnitude
		local hzUnit = if hzD > 1 then hzCam / hzD else Vector3.yAxis
		local hzR0 = (quadBody.Radius or 820) - (quadBody.MaxElevation or 0) * 0.15
		if quadBody.HasOcean and quadBody.OceanRadius then
			hzR0 = math.max(hzR0, quadBody.OceanRadius)
		end
		local hzCamAng = math.acos(math.clamp(hzR0 / math.max(hzD, hzR0 + 1), -1, 1))
		for _, node in ipairs(shownList) do
			local part = node.Part
			local maxR = (node :: any).MaxR
			local behind = false
			if part and maxR then
				local ang = math.acos(math.clamp(hzUnit:Dot(node.CenterDir), -1, 1)) - node.AngularRadius * 1.08
				behind = ang > hzCamAng + math.acos(math.clamp(hzR0 / math.max(maxR, hzR0), -1, 1)) + 0.002
			end
			if part and behind ~= ((node :: any).HzHidden == true) then
				(node :: any).HzHidden = behind
				part.Transparency = if behind then 1 else 0
			end
			if part then
				thisFrame[node] = true
				local trueCF = bodyCF * node.LocalCF
				local dn = math.max(0, (trueCF.Position - placeCam).Magnitude - node.BoundR)
				local k = ScaledSpace.TerrainK(dn)
				local maxAxis = math.max(node.TrueSize.X, node.TrueSize.Y, node.TrueSize.Z)
				if maxAxis * k > 2040 then
					k = 2040 / maxAxis
				end
				if node.LastK < 0 or math.abs(k - node.LastK) > node.LastK * 0.0015 then
					part.Size = node.TrueSize * k
					node.LastK = k
				end
				if not node.Shown then
					node.Shown = true
					shownPatchCount += 1
					part.Transparency = if (node :: any).HzHidden then 1 else 0
				end
				local placed = ScaledSpace.Place(placeCam, trueCF, k)
				-- unchanged placement (camera still): nothing to send
				if (node :: any).LastCF ~= placed or (node :: any).LastPart ~= part then
					(node :: any).LastCF = placed;
					(node :: any).LastPart = part
					local n = #moveParts + 1
					moveParts[n] = part
					moveCFs[n] = placed
				end
			end
		end
	end
	for node in pairs(shownLastFrame) do
		if not thisFrame[node] then
			(node :: any).LastCF = nil
			if node.Part then
				node.Part.Transparency = 1
				local n = #moveParts + 1
				moveParts[n] = node.Part
				moveCFs[n] = PARK_CF
			end
			if node.Shown then
				node.Shown = false
				shownPatchCount = math.max(0, shownPatchCount - 1)
			end
		end
	end
	shownLastFrame = thisFrame

	-- Sharper textures for tiles that grew on screen (camera closing in from orbit). Back near the
	-- ground, free the big orbit textures of tiles that are no longer drawn.
	if now - lastTexScan > 0.5 then
		lastTexScan = now
		if workspace:GetAttribute("QuadQAOn") then
			local hist = {}
			for node in pairs(thisFrame) do
				local k = tostring((node :: any).TexRes or 0)
				hist[k] = (hist[k] or 0) + 1
			end
			local hs = {}
			for k, v in pairs(hist) do
				hs[#hs + 1] = k .. "px:" .. v
			end
			local stale, urg, byD = 0, 0, {}
			for rn in pairs(readyNodes) do
				if (rn.Visit or 0) < quadFrame - 2 then stale += 1 end
				if (rn :: any).Urgent then urg += 1 end
				byD[rn.Depth] = (byD[rn.Depth] or 0) + 1
			end
			local wd = {}
			for wn in pairs(wanted) do
				wd[wn.Depth] = (wd[wn.Depth] or 0) + 1
			end
			local ds = {}
			for d = 0, 11 do
				if byD[d] or wd[d] then ds[#ds + 1] = string.format("d%d:%d/%d", d, byD[d] or 0, wd[d] or 0) end
			end
			hs[#hs + 1] = string.format("| stale=%d urgent=%d inflight=%d ready/wanted %s", stale, urg, bakesInFlight, table.concat(ds, " "))
			workspace:SetAttribute("QuadQA", string.format("draw=%s alt=%.0f live=%d shown=%d cap=%d texels=%.2fM queue=%d maxDepth=%d | %s",
				tostring(quadDrawPatches), quadCamAlt, livePatchCount, shownPatchCount, patchCap, texTexels / 1e6,
				pendingQueueCount, maxDepthShown, table.concat(hs, " ")))
		end
		if activeQuadCovered and pendingQueueCount == 0 and quadCamAlt >= PATCH_TEX_SCREEN_ALT then
			for node in pairs(thisFrame) do
				local tr = (node :: any).TexRes
				if tr and node.Tex and node.State == "ready" and not texQueue[node]
					and now > ((node :: any).NoUpgradeUntil or 0)
					and desiredTexRes(node) >= tr * PATCH_TEX_UPGRADE then
					texQueue[node] = true
				end
			end
		elseif quadCamAlt < PATCH_TEX_SCREEN_ALT * 0.8 then
			for node in pairs(readyNodes) do
				if not node.Shown and ((node :: any).TexRes or 0) > PATCH_TEX_RES_COARSE then
					releaseNodePart(node)
				end
			end
		end
	end

	-- 2. Every body's globe / ocean / rings / atmosphere through ScaledSpace
	local state = { updatedOneAtmo = false }
	local numRigs = #bodyRigOrder
	for idx = 1, numRigs do
		local rig = bodyRigOrder[idx]
		placeBodyRig(rig, camCF, star, quadBody ~= nil and rig.Id == quadBody.Id, now, idx, numRigs, moveParts, moveCFs, state)
	end

	if #moveParts > 0 then
		workspace:BulkMoveTo(moveParts, moveCFs, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

-- ============================================================================
-- PUBLIC API
-- ============================================================================
-- Radius of the ground as the tiles draw it in body-local direction dir (the finest baked tile there,
-- bilinear over its vertex grid), or nil if no tile covers it yet. Far trees use it so they stand on
-- the drawn ground: coarse far tiles cut ridges and peaks well below the true surface.
function PlanetQuadtreeRenderer.DrawnRadius(bodyId: string, dir: Vector3): number?
	local roots = rootsByPlanet[bodyId]
	if not roots then
		return nil
	end
	local node: any, bd = nil, -2
	for _, r in ipairs(roots) do
		local d = r.CenterDir:Dot(dir)
		if d > bd then
			node, bd = r, d
		end
	end
	local found: any = nil
	while node do
		if node.State == "ready" and node.Radii and node.Segs then
			found = node
		end
		local kids = node.Children
		if not kids then
			break
		end
		local nxt, nd = nil, -2
		for _, c in ipairs(kids) do
			local d = c.CenterDir:Dot(dir)
			if d > nd then
				nxt, nd = c, d
			end
		end
		node = nxt
	end
	if not found then
		return nil
	end
	local f = found.FaceIndex
	local c00 = planetMath.CubeFaceUVToUnitDir(f, found.U0, found.V0)
	local c10 = planetMath.CubeFaceUVToUnitDir(f, found.U1, found.V0)
	local c01 = planetMath.CubeFaceUVToUnitDir(f, found.U0, found.V1)
	-- everything projected onto the plane tangent to the tile centre
	local C = found.CenterDir
	local function proj(v: Vector3): Vector3
		return v / math.max(v:Dot(C), 0.3)
	end
	local b00 = proj(c00)
	local eu, ev = proj(c10) - b00, proj(c01) - b00
	local p = proj(dir) - b00
	local fu = math.clamp(p:Dot(eu) / eu:Dot(eu), 0, 1)
	local fv = math.clamp(p:Dot(ev) / ev:Dot(ev), 0, 1)
	local n = found.Segs
	local x, y = fu * n, fv * n
	local ix, iy = math.min(math.floor(x), n - 1), math.min(math.floor(y), n - 1)
	local tx, ty = x - ix, y - iy
	local R = found.Radii
	local w = n + 1
	local r00, r10 = R[iy * w + ix + 1], R[iy * w + ix + 2]
	local r01, r11 = R[(iy + 1) * w + ix + 1], R[(iy + 1) * w + ix + 2]
	if not (r00 and r10 and r01 and r11) then
		return nil
	end
	return (r00 * (1 - tx) + r10 * tx) * (1 - ty) + (r01 * (1 - tx) + r11 * tx) * ty
end

function PlanetQuadtreeRenderer.IsUsingSmoothMesh(): boolean
	return useSmoothMesh
end

function PlanetQuadtreeRenderer.SetAtmosphereFade(bodyId: string, alpha: number)
	atmosphereFadeByPlanet[bodyId] = clamp01(alpha)
end

function PlanetQuadtreeRenderer.SetVelocityHint(vel: Vector3)
	velocityHint = vel
end

function PlanetQuadtreeRenderer.GetDebugOptions()
	return table.clone(debugOpts)
end

function PlanetQuadtreeRenderer.ForceRebuildAll()
	clearQuadtreeFor(nil)
end

function PlanetQuadtreeRenderer.SetDebugOptions(patch: { [string]: boolean })
	local needRebuild = false
	for k, v in pairs(patch) do
		if (debugOpts :: any)[k] ~= nil and (debugOpts :: any)[k] ~= v then
			(debugOpts :: any)[k] = v
			if k == "ColorByLODDepth" then
				needRebuild = true
			end
		end
	end
	if needRebuild then
		PlanetQuadtreeRenderer.ForceRebuildAll()
	end
end

function PlanetQuadtreeRenderer.GetStats()
	return {
		ActivePatches = livePatchCount,
		ShownPatches = shownPatchCount,
		ActiveWedges = bakesInFlight,
		PendingQueue = pendingQueueCount,
		MaxDepthShown = maxDepthShown,
		LiveEditableMeshes = bakesInFlight,
		QuadBody = activeQuadBodyId,
		Covered = activeQuadCovered,
		TexTexels = texTexels,
		CamAlt = quadCamAlt,
		PatchCap = patchCap,
	}
end

function PlanetQuadtreeRenderer.RebuildForNewSystem()
	local star = getStarData()
	if star ~= nil and star == lastBuiltStar and #bodyRigOrder > 0 then
		return
	end
	lastBuiltStar = star
	coupleCacheStar, coupleCacheAtmo = nil, nil
	buildSystemBodies()
end

-- Loading screen: stream patches around a position until the view is covered (or timeout)
function PlanetQuadtreeRenderer.PreloadAround(worldPos: Vector3, onProgress: ((number, string) -> ())?)
	if not useSmoothMesh or not planetRegistry then
		if onProgress then onProgress(1.0, "Orbital surfaces ready") end
		return
	end
	local t0 = os.clock()
	while os.clock() - t0 < 12 do
		local body = chooseQuadBody(worldPos)
		updateQuadtree(body, worldPos, worldPos)
		local pending = 0
		for _ in pairs(wanted) do pending += 1 end
		pending += bakesInFlight
		if onProgress then
			onProgress(math.clamp(livePatchCount / math.max(livePatchCount + pending, 1), 0.05, 0.98),
				string.format("Streaming planetary terrain (%d patches)...", livePatchCount))
		end
		if pending == 0 and activeQuadCovered then
			break
		end
		task.wait(0.05)
	end
	if onProgress then
		onProgress(1.0, string.format("Planetary terrain ready (%d patches)", livePatchCount))
	end
end

function PlanetQuadtreeRenderer.Init(deps: { [string]: any }?)
	local d = deps or {}
	planetRegistry = d.PlanetRegistry or safeRequire("Shared", "PlanetRegistry")
	planetMath = d.SphericalPlanetMath or safeRequire("Shared", "SphericalPlanetMath")
	atmoScattering = d.AtmosphericScattering or safeRequire("Shared", "AtmosphericScattering")
	meshFactory = d.CelestialMeshFactory or safeRequire("Client", "CelestialMeshFactory")
	ScaledSpace = safeRequire("Client", "ScaledSpace")

	if not planetRegistry or not planetMath or not meshFactory or not ScaledSpace then
		warn("[PlanetQuadtreeRenderer] Missing core dependencies")
		return
	end

	if not planetsContainer or not planetsContainer.Parent then
		local existing = workspace:FindFirstChild("ClientPlanets")
		if existing then existing:Destroy() end
		local folder = Instance.new("Folder")
		folder.Name = "ClientPlanets"
		folder.Parent = workspace
		planetsContainer = folder
		local pf = Instance.new("Folder")
		pf.Name = "TerrainPatches"
		pf.Parent = folder
		patchContainer = pf
	end

	useSmoothMesh = meshFactory.UseEditableMesh and meshFactory.UseEditableMesh() or false

	lastBuiltStar = getStarData()
	buildSystemBodies()

	if regenConn then
		regenConn:Disconnect()
		regenConn = nil
	end
	if planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated.Event then
		regenConn = planetRegistry.SystemRegenerated.Event:Connect(function()
			PlanetQuadtreeRenderer.RebuildForNewSystem()
		end)
	end

	if isInitialized then
		return
	end
	isInitialized = true

	if useSmoothMesh then
		for _ = 1, BAKE_WORKERS do
			task.spawn(bakeWorker)
		end
		task.spawn(texWorker)
		task.spawn(texWorker)
		task.spawn(reshadeWorker)
		print(string.format("[PlanetQuadtreeRenderer] Baked-patch quadtree ONLINE (%d workers, max %d patches, %dx%d grid)", BAKE_WORKERS, MAX_PATCHES, SEGS, SEGS))
	end

	-- QA hook: script.QuadProbe:Invoke(bodyId, localDir) lists the tile chain covering that direction
	pcall(function()
		local old = script:FindFirstChild("QuadProbe")
		if old then
			old:Destroy()
		end
		local bf = Instance.new("BindableFunction")
		bf.Name = "QuadProbe"
		bf.OnInvoke = function(bodyId: string, dir: Vector3)
			local roots = rootsByPlanet[bodyId]
			if not roots then
				return "no roots"
			end
			local node: any, bd = nil, -2
			for _, r in ipairs(roots) do
				local d = r.CenterDir:Dot(dir)
				if d > bd then
					node, bd = r, d
				end
			end
			local lines = { string.format("lodBias %.2f cap %d live %d", lodBias, patchCap, livePatchCount) }
			while node do
				table.insert(lines, string.format("d%d size%.0f state %s shown %s hz %s vis %s split %s cover %s urgent %s part %s T%s drawnR %s",
					node.Depth, node.PatchSize, tostring(node.State), tostring(node.Shown), tostring(node.HzHidden), tostring(node.Visible),
					tostring(node.WantSplit), tostring(node.ChildrenCover), tostring(node.Urgent), tostring(node.Part ~= nil),
					node.Part and tostring(node.Part.Transparency) or "-", tostring(PlanetQuadtreeRenderer.DrawnRadius(bodyId, dir))))
				local kids = node.Children
				if not kids then
					break
				end
				local nxt, nd = nil, -2
				for _, c in ipairs(kids) do
					local d = c.CenterDir:Dot(dir)
					if d > nd then
						nxt, nd = c, d
					end
				end
				node = nxt
			end
			return table.concat(lines, "\n")
		end
		bf.Parent = script
	end)

	local lastErr = 0
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep("PlanetQuadtreeRendererStep", Enum.RenderPriority.Camera.Value + 2, function()
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		local ok, err = pcall(renderStep)
		if not ok and os.clock() - lastErr > 5 then
			lastErr = os.clock()
			warn("[PlanetQuadtreeRenderer] step error: " .. tostring(err))
		end
	end)
end

return PlanetQuadtreeRenderer

