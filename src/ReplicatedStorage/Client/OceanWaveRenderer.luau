--!native
-- OceanWaveRenderer
-- Live ocean surface around the camera on any planet or moon with seas.
--
-- Waves: a wind sea built from the Pierson-Moskowitz spectrum. Wind speed sets the peak frequency
-- (w_p = 0.877 g / U) and the sea state; about a dozen Gerstner wave trains are drawn from that
-- spectrum around the wind direction. Each obeys the dispersion relation w^2 = g k, so the planet's
-- own surface gravity sets how long, tall and fast its waves are: low-gravity moons get long, lazy
-- swells, heavy worlds short quick chop. Over shallow water the waves grow taller and sharper
-- (shoaling), then die on the beach. Thin air means weak wind and a calm sea.
--
-- Tides: the equilibrium tide of every moon, h = (M_moon/M_planet) R (R/d)^3 (3cos^2(psi)-1)/2,
-- summed over the planet's moons from their live positions. The planet turns under the two tidal
-- bulges, so the sea rises and falls twice per (moon-relative) day. A planet with no moons has no
-- tides, only wind waves.
--
-- Rendering: one EditableMesh disc (polar grid, rings packed near the camera) re-centred under the
-- camera each frame on a 2-stud lattice and curved to the planet. Its vertices are displaced every
-- frame; normals are left to the engine so the sun glints off the wave faces. Roblox's own terrain
-- water stays for swimming physics but its surface is hidden while this sheet is shown.

local AssetService = game:GetService("AssetService")
local RunService = game:GetService("RunService")
-- Local wind (per-planet wind map): drives the sea state, so calm air means still water
local Wind: any = nil
do
	local okW, mod = pcall(function()
		return require(game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("PlanetWind"))
	end)
	if okW then
		Wind = mod
	else
		warn("[OceanWaveRenderer] PlanetWind unavailable: " .. tostring(mod))
	end
end

local M = {}

local RINGS = 36
local SEGS = 64
local R0 = 1.8 -- radius of the first ring (studs)
-- ===== Settings you can tune =====
local RUNUP_SCALE = 1.0 -- how far the swash runs up the beach
local FOAM_AMOUNT = 1.0 -- surf lines, swash front and whitecaps
-- ==================================
M.RUNUP_SCALE = RUNUP_SCALE
M.FOAM_AMOUNT = FOAM_AMOUNT
local R_MAX = 1000 -- part size limit is 2048 studs per axis
local SNAP = 2 -- the grid centre moves in steps of this, so near vertices do not swim
local SHOW_ALT = 1400 -- sheet shown below this altitude
local WAVE_ALT = 700 -- waves animated below this altitude (higher up the sheet is flat)
local OCEAN_PROBE_R = 900
-- Roblox's 196.2 studs/s^2 is Earth gravity for 5 cm studs, but the world is drawn at ~0.28 m per
-- stud; waves use gravity in visual studs (Earth = 35 studs/s^2) scaled by the planet's real g.
local G_EARTH_VISUAL = 35
local G_EARTH_ROBLOX = 196.2
local STUD_M = 0.28
local TIDE_GAIN = 0.8 -- game moons orbit far closer than real ones; scaled so the range stays ~1-2 m
local N_WAVES = 16
local DEPTH_CELL = 24
local DEPTH_BUDGET = 0.0015

local registry: any = nil
local PM: any = nil
local folder: Folder? = nil
local sheet: MeshPart? = nil
local em: EditableMesh? = nil
local vids: { number } = {}
local cids: { number } = {} -- vertex colour id per vertex (logical order), if the mesh kept colours
local hasColors = false
local uids: { number } = {} -- UV id per vertex (logical order): world-fixed ripple texture coordinates
local hasUVs = false
-- Fine ripples: a tiling, scrolling normal map (SurfaceAppearance) so the small chop, the sun glint and
-- the sky reflection are lit per pixel instead of per vertex.
local RIPPLE_RES = 256
local RIPPLE_TILE = 36 -- studs covered by one texture tile
local RIPPLE_ROUGH = 0.1
local rippleOn = false
-- water clarity: studs of water over the floor that make it ~63% opaque (see-through shallows)
local CLARITY = 28
local alphaOn = true
local scrollU, scrollV = 0, 0
local lastScrollT: number? = nil
local colPhase = 0
local deepCol = Color3.fromRGB(16, 72, 110)
local farCol = Color3.fromRGB(16, 66, 112) -- the planet's own sea colour offshore (what lies past the rim)
local SHALLOW = Color3.fromRGB(38, 150, 146)
local FOAM = Color3.fromRGB(232, 240, 242)
local Lighting = game:GetService("Lighting")
local vOX: { number } = {}
local vOZ: { number } = {}
local vRing: { number } = {}
local ringR: { number } = {}
local ringWaves: { number } = {}
local ringNormWaves: { number } = {}
-- per-vertex cos/sin of each wave's phase offset from the grid centre (angle addition: no trig per vertex)
local preC: { { number } } = {}
local preS: { { number } } = {}
local preKey = ""
local lastCx, lastCz = 1e9, 1e9
local OUTER_RING = 20
local frameNo = 0
local lastAttr = -1e9
local frameCa: { number } = {}
local frameSa: { number } = {}
local ringFade: { number } = {}
local ringDrop: { number } = {}
local ringRim: { number } = {} -- 0 inside, 1 at the rim: shading blends into the plain far sea
local sumAmp = 1
-- the voxel water sits this far under the sheet's rest level; troughs never dip below it
-- (set per body: SphericalVoxelTerrainStreamer drops it 4..8 studs, more on low-gravity worlds)
local TROUGH_FLOOR = -3.7
local function waterDrop(body: any): number
	return 4 * math.clamp(196.2 / math.max(body.SurfaceGravity or 196.2, 1), 1, 2)
end
-- the far planet sea is drawn this far under sea level; the sheet's rim bends down to meet it
local rimDrop = 6.5
local initDone = false
local started = false

local waves: { any } = {}
local waveKey = ""
local activeBodyId: string? = nil
local anchorDir: Vector3? = nil -- body-local unit vector of the wave-phase anchor
local anchorA1: Vector3 = Vector3.xAxis
local anchorA2: Vector3 = Vector3.zAxis
local oceanNear = false
local lastProbe = -1e9
local lastProbePos = Vector3.new(1e9, 0, 0)
local depthCache: { [number]: number } = {}
local depthCount = 0
local tideNow = 0
local windNow = 0
local seaHs = 0 -- significant wave height of the wind sea + swell (studs)
local openSm = 1 -- 0 = small enclosed lake, 1 = open sea (smoothed): tide and swell scale with it
local savedWaterT: number? = nil
local savedWave: number? = nil
local hidden = true
-- live state for SampleHeight (swimming, splashes)
local curBody: any = nil
local curCF = CFrame.identity
local curT = 0
local curRun = 1
local curShorePh = 0

local sin, cos, sqrt, exp, clamp, floor, max, min = math.sin, math.cos, math.sqrt, math.exp, math.clamp, math.floor, math.max, math.min
local PI = math.pi

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

------------------------------------------------------------------------------------------------
-- Mesh
------------------------------------------------------------------------------------------------
local function ringRadius(i: number): number
	if i == 0 then
		return 0
	end
	return R0 * (R_MAX / R0) ^ ((i - 1) / (RINGS - 1))
end

-- Ripple surface: a tiling water normal map (SurfaceAppearance template stored under this module,
-- because game scripts may not assign EditableImages to a SurfaceAppearance). Cloned onto the sheet.
local function buildRippleMaps(mp: MeshPart): boolean
	local tpl = script:FindFirstChild("RippleSurface")
	if not tpl or not tpl:IsA("SurfaceAppearance") then
		return false
	end
	local ok = pcall(function()
		local sa = tpl:Clone()
		sa.Name = "Ripples"
		sa.Parent = mp
	end)
	return ok
end

-- (unused) procedural version: runtime scripts lack the capability to bind it
local function buildRippleMapsEI(mp: MeshPart): boolean
	local N = RIPPLE_RES
	local comps = {}
	local rng = Random.new(7331)
	local used = {}
	local tries = 0
	while #comps < 34 and tries < 2000 do
		tries += 1
		-- wave count per tile 2..28 (wavelength ~18 down to ~1.3 studs at a 36-stud tile)
		local k = 2 + 26 * rng:NextNumber() ^ 1.6
		local spread = (rng:NextNumber() - 0.5) * 2
		local th = spread * spread * spread * 1.9 -- mostly near the wind, some cross-chop
		local kx = math.floor(math.cos(th) * k + 0.5)
		local ky = math.floor(math.sin(th) * k + 0.5)
		local key = kx * 100 + ky
		if (kx ~= 0 or ky ~= 0) and not used[key] then
			used[key] = true
			local kk = math.sqrt(kx * kx + ky * ky)
			-- slope amplitude ~ k^-0.5 (height ~ k^-1.5): short ripples stay visible
			table.insert(comps, { kx = kx, ky = ky, a = 0.11 * kk ^ -0.5, ph = rng:NextNumber() * 2 * PI })
		end
	end
	local okI, img = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(N, N) })
	end)
	if not okI or not img then
		return false
	end
	local buf = buffer.create(N * N * 4)
	local twoPiN = 2 * PI / N
	for y = 0, N - 1 do
		for x = 0, N - 1 do
			local gx, gy = 0, 0
			for q = 1, #comps do
				local c = comps[q]
				local cc = math.cos((c.kx * x + c.ky * y) * twoPiN + c.ph) * c.a
				gx += c.kx * cc
				gy += c.ky * cc
			end
			gx *= 0.18
			gy *= 0.18
			local il = 1 / math.sqrt(gx * gx + gy * gy + 1)
			local o = (y * N + x) * 4
			buffer.writeu8(buf, o, math.floor(clamp((-gx * il) * 0.5 + 0.5, 0, 1) * 255 + 0.5))
			buffer.writeu8(buf, o + 1, math.floor(clamp((-gy * il) * 0.5 + 0.5, 0, 1) * 255 + 0.5))
			buffer.writeu8(buf, o + 2, math.floor(clamp(il * 0.5 + 0.5, 0, 1) * 255 + 0.5))
			buffer.writeu8(buf, o + 3, 255)
		end
		if y % 32 == 31 then
			task.wait()
		end
	end
	local function flat(r: number, g: number, b: number): EditableImage?
		local ok, im = pcall(function()
			return AssetService:CreateEditableImage({ Size = Vector2.new(4, 4) })
		end)
		if not ok or not im then
			return nil
		end
		local b2 = buffer.create(64)
		for i = 0, 15 do
			buffer.writeu8(b2, i * 4, r)
			buffer.writeu8(b2, i * 4 + 1, g)
			buffer.writeu8(b2, i * 4 + 2, b)
			buffer.writeu8(b2, i * 4 + 3, 255)
		end
		im:WritePixelsBuffer(Vector2.zero, Vector2.new(4, 4), b2)
		return im
	end
	local ok, err = pcall(function()
		img:WritePixelsBuffer(Vector2.zero, Vector2.new(N, N), buf)
		local sa = Instance.new("SurfaceAppearance")
		sa.Name = "Ripples"
		sa.NormalMapContent = Content.fromObject(img)
		local col = flat(255, 255, 255)
		if col then
			sa.ColorMapContent = Content.fromObject(col)
		end
		local rough = flat(math.floor(RIPPLE_ROUGH * 255), 0, 0)
		if rough then
			local rr = math.floor(RIPPLE_ROUGH * 255)
			local b3 = buffer.create(64)
			for i = 0, 15 do
				buffer.writeu8(b3, i * 4, rr)
				buffer.writeu8(b3, i * 4 + 1, rr)
				buffer.writeu8(b3, i * 4 + 2, rr)
				buffer.writeu8(b3, i * 4 + 3, 255)
			end
			rough:WritePixelsBuffer(Vector2.zero, Vector2.new(4, 4), b3)
			sa.RoughnessMapContent = Content.fromObject(rough)
		end
		local metal = flat(0, 0, 0)
		if metal then
			sa.MetalnessMapContent = Content.fromObject(metal)
		end
		sa.Parent = mp
	end)
	if not ok then
		warn("[OceanWaveRenderer] ripple maps failed: " .. tostring(err))
	end
	return ok
end

local function buildSheet(): boolean
	local okM, e0 = pcall(function()
		return AssetService:CreateEditableMesh({})
	end)
	if not okM or not e0 then
		return false
	end
	local e: EditableMesh = e0
	local idx: { [number]: number } = {}
	local function logical(i: number, j: number): number
		return if i == 0 then 0 else (i - 1) * SEGS + (j % SEGS) + 1
	end
	-- one auto-computed normal (smooth shading that follows the moving waves) and one colour per vertex
	local vNor: { [number]: number } = {}
	local vCol: { [number]: number } = {}
	local vUV: { [number]: number } = {}
	local function addV(p: Vector3): number
		local v = e:AddVertex(p)
		pcall(function()
			vUV[v] = e:AddUV(Vector2.new(p.X / RIPPLE_TILE, p.Z / RIPPLE_TILE))
		end)
		pcall(function()
			vNor[v] = e:AddNormal()
		end)
		pcall(function()
			vCol[v] = e:AddColor(Color3.fromRGB(16, 72, 110), 1)
		end)
		return v
	end
	local function tri(a: number, b: number, c: number)
		local f = e:AddTriangle(a, b, c)
		if vNor[a] and vNor[b] and vNor[c] then
			pcall(function()
				e:SetFaceNormals(f, { vNor[a], vNor[b], vNor[c] })
			end)
		end
		if vCol[a] and vCol[b] and vCol[c] then
			pcall(function()
				e:SetFaceColors(f, { vCol[a], vCol[b], vCol[c] })
			end)
		end
		if vUV[a] and vUV[b] and vUV[c] then
			pcall(function()
				e:SetFaceUVs(f, { vUV[a], vUV[b], vUV[c] })
			end)
		end
	end
	local okB = pcall(function()
		idx[0] = addV(Vector3.zero)
		for i = 1, RINGS do
			local r = ringRadius(i)
			for j = 0, SEGS - 1 do
				local a = j / SEGS * 2 * PI
				idx[logical(i, j)] = addV(Vector3.new(cos(a) * r, 0, sin(a) * r))
			end
		end
		-- bounds anchors so MeshSize is exactly (2R_MAX, 100, 2R_MAX): render scale 1 stud per unit
		local a1 = e:AddVertex(Vector3.new(0, 50, 0))
		local a2 = e:AddVertex(Vector3.new(0.001, 50, 0))
		local a3 = e:AddVertex(Vector3.new(0, -50, 0.001))
		e:AddTriangle(a1, a2, a3)
		for j = 0, SEGS - 1 do
			tri(idx[0], idx[logical(1, j + 1)], idx[logical(1, j)])
		end
		for i = 1, RINGS - 1 do
			for j = 0, SEGS - 1 do
				local a = idx[logical(i, j)]
				local b = idx[logical(i, j + 1)]
				local c = idx[logical(i + 1, j + 1)]
				local d = idx[logical(i + 1, j)]
				tri(a, b, c)
				tri(a, c, d)
			end
		end
	end)
	if not okB then
		pcall(function() e:Destroy() end)
		return false
	end
	-- FixedSize copy (far cheaper on the shared budget); remap vertices by position
	local okF, fx0 = pcall(function()
		return AssetService:CreateEditableMeshAsync(Content.fromObject(e), { FixedSize = true })
	end)
	if okF and fx0 then
		local fx: EditableMesh = fx0
		local function k3(p: Vector3): string
			return string.format("%.3f,%.3f,%.3f", p.X, p.Y, p.Z)
		end
		local byKey = {}
		for li, vid in pairs(idx) do
			byKey[k3(e:GetPosition(vid))] = li
		end
		local nidx: { [number]: number } = {}
		for _, vid in ipairs(fx:GetVertices()) do
			local li = byKey[k3(fx:GetPosition(vid))]
			if li then
				nidx[li] = vid
			end
		end
		local complete = true
		for li in pairs(idx) do
			if not nidx[li] then
				complete = false
				break
			end
		end
		if complete then
			pcall(function() e:Destroy() end)
			e = fx
			idx = nidx
		else
			pcall(function() fx:Destroy() end)
		end
	end
	local okP, part = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(e))
	end)
	if not okP or not part then
		pcall(function() e:Destroy() end)
		return false
	end
	-- vertex -> colour id in the final mesh
	local colOf: { [number]: number } = {}
	pcall(function()
		for _, f in ipairs(e:GetFaces()) do
			local fv = e:GetFaceVertices(f)
			local fc = e:GetFaceColors(f)
			if fc and #fc == 3 then
				for q = 1, 3 do
					colOf[fv[q]] = fc[q]
				end
			end
		end
	end)
	hasColors = true
	for li = 0, RINGS * SEGS do
		local c = colOf[idx[li]]
		if not c then
			hasColors = false
			break
		end
		cids[li + 1] = c
	end
	local uvOf: { [number]: number } = {}
	pcall(function()
		for _, f in ipairs(e:GetFaces()) do
			local fv = e:GetFaceVertices(f)
			local fu = e:GetFaceUVs(f)
			if fu and #fu == 3 then
				for q = 1, 3 do
					uvOf[fv[q]] = fu[q]
				end
			end
		end
	end)
	hasUVs = true
	for li = 0, RINGS * SEGS do
		local u = uvOf[idx[li]]
		if not u then
			hasUVs = false
			break
		end
		uids[li + 1] = u
	end
	local mp = part :: MeshPart
	mp.Name = "OceanSurface"
	mp.Anchored = true
	mp.CanCollide = false
	mp.CanQuery = false
	mp.CanTouch = false
	mp.CastShadow = false
	mp.Material = Enum.Material.SmoothPlastic
	mp.Reflectance = 0
	mp.Color = Color3.fromRGB(16, 72, 110)
	mp.Size = mp.MeshSize
	mp.CFrame = CFrame.new(0, -1e6, 0)
	em = e
	sheet = mp
	local n = 0
	for li = 0, RINGS * SEGS do
		local vid = idx[li]
		n += 1
		vids[n] = vid
		if li == 0 then
			vOX[n], vOZ[n], vRing[n] = 0, 0, 0
		else
			local i = (li - 1) // SEGS + 1
			local j = (li - 1) % SEGS
			local r = ringRadius(i)
			local a = j / SEGS * 2 * PI
			vOX[n], vOZ[n], vRing[n] = cos(a) * r, sin(a) * r, i
		end
	end
	if hasUVs then
		local okR, res = pcall(buildRippleMaps, mp)
		rippleOn = okR and res == true
		if not okR then
			warn("[OceanWaveRenderer] ripple maps error: " .. tostring(res))
		end
	end
	mp:SetAttribute("HasUVs", hasUVs)
	mp:SetAttribute("Ripples", rippleOn)
	for i = 0, RINGS do
		ringR[i] = ringRadius(i)
		ringFade[i] = 1 - smoothstep(R_MAX * 0.55, R_MAX * 0.97, ringR[i])
		ringDrop[i] = smoothstep(R_MAX * 0.8, R_MAX, ringR[i]) -- x rimDrop
		ringRim[i] = smoothstep(R_MAX * 0.6, R_MAX * 0.97, ringR[i])
	end
	return true
end

-- Reserve the mesh early (the terrain bakers fill the shared EditableMesh budget within seconds)
function M.Init()
	if initDone then
		return
	end
	initDone = true
	local f = Instance.new("Folder")
	f.Name = "ClientOcean"
	f.Parent = workspace
	folder = f
	if buildSheet() and sheet then
		(sheet :: MeshPart).Parent = f
	else
		warn("[OceanWaveRenderer] no EditableMesh budget; ocean waves disabled")
	end
end

------------------------------------------------------------------------------------------------
-- Sea state
------------------------------------------------------------------------------------------------
local function bodyCFOf(body: any): CFrame
	if typeof(body.WorldCF) == "CFrame" then
		return body.WorldCF
	end
	return CFrame.new(body.Center)
end

local function gravityVisual(body: any): number
	local g = body.SurfaceGravity or G_EARTH_ROBLOX
	return G_EARTH_VISUAL * (g / G_EARTH_ROBLOX)
end

-- Wind at 10 m in m/s: denser air blows harder seas; slow changes over minutes
local function windSpeedMS(body: any, t: number): number
	local P = body.AtmosphereParams
	local p = (P and P.SurfacePressureAtm) or 1
	local base = 6.5 * clamp(p, 0.02, 3) ^ 0.35
	local seed = (body.Seed or 1) * 0.37
	local slow = math.noise(t / 340 + seed, seed * 1.7, 0.3)
	return clamp(base * (1 + 0.45 * slow), 1.2, 22)
end

local function windAngle(body: any, t: number): number
	local seed = (body.Seed or 1) * 0.61
	return (body.Seed or 0) % 6.283 + math.noise(t / 600 + seed, 4.2, seed) * 1.2
end

local function buildWaves(body: any, U_ms: number, ang: number, fetch: number?, openK: number?, tNow: number?)
	local g = gravityVisual(body)
	local U = max(U_ms, 0.3) / STUD_M
	-- fetch-limited sea (JONSWAP): over a short stretch of open water the waves have no room to grow,
	-- so they stay small and short; fully developed (Pierson-Moskowitz) only far out at sea
	local X = g * max(fetch or 1e6, 1) / (U * U)
	local wp = max(0.877 * g / U, 22 * g / U * X ^ -0.33)
	-- below ~1 m/s (Earth-equivalent) water stays glassy
	local calmK = smoothstep(0.8, 2.2, U_ms)
	local hsTarget = min(0.0016 * sqrt(X), 0.21) * U * U / g * calmK
	local alpha = 0.0081
	local rng = Random.new(floor((body.Seed or 1) * 1000))
	-- the spectrum's high-frequency tail matters: each band has about the same slope (k A), so the
	-- short wind chop is what gives the sea its texture
	local freqs = { 0.72, 0.82, 0.92, 1.02, 1.14, 1.28, 1.45, 1.68, 1.98, 2.35, 2.8, 3.4, 4.2, 5.2, 6.5, 8.2 }
	local list = {}
	local totalA = 0
	for i = 1, N_WAVES do
		local f = freqs[i]
		local w = wp * f
		local fLo = if i > 1 then (freqs[i - 1] + f) * 0.5 else f * 0.9
		local fHi = if i < N_WAVES then (freqs[i + 1] + f) * 0.5 else f * 1.15
		local dw = (fHi - fLo) * wp
		local S = alpha * g * g / (w ^ 5) * exp(-1.25 * (wp / w) ^ 4)
		local A = sqrt(2 * S * dw)
		local spread = 0.35 + 0.35 * clamp(f - 1, 0, 2)
		local dirA = ang + rng:NextNumber(-spread, spread)
		local k = w * w / g
		list[i] = {
			Kx = cos(dirA) * k,
			Kz = sin(dirA) * k,
			K = k,
			W = w,
			A = A,
			QAx = 0,
			QAz = 0,
			Ph = rng:NextNumber(0, 2 * PI),
			Lambda = 2 * PI / k,
			Id = i,
		}
		totalA += A * k
	end
	-- scale the spectrum to the fetch-limited height; drop waves too small to see (a calm lake has none)
	do
		local s2 = 0
		for _, wv in ipairs(list) do
			s2 += wv.A * wv.A
		end
		local hsSpec = 4 * sqrt(s2 * 0.5)
		local f = if hsSpec > 1e-6 then hsTarget / hsSpec else 0
		local kept = {}
		totalA = 0
		for _, wv in ipairs(list) do
			wv.A *= f
			if wv.A > 0.002 then
				kept[#kept + 1] = wv
				totalA += wv.A * wv.K
			end
		end
		list = kept
	end
	-- swell from distant storms: open sea only (a lake has no room for it). Two long, low trains.
	local oK = openK or 1
	if oK > 0.05 and Wind then
		local Us = max(Wind.MeanWaveWind(body), 0.5) / STUD_M
		local hsS = 0.5 * 0.21 * Us * Us / g * oK
		for s = 1, 2 do
			local w = 0.877 * g / (Us * 1.25) * (if s == 1 then 1 else 1.18)
			local k = w * w / g
			local dirA = ang + 0.55 + (s - 1) * 0.3
			local A = hsS / 4
			if A > 0.002 then
				list[#list + 1] = {
					Id = 100 + s,
					Kx = cos(dirA) * k,
					Kz = sin(dirA) * k,
					K = k,
					W = w,
					A = A,
					QAx = 0,
					QAz = 0,
					Ph = rng:NextNumber(0, 2 * PI),
					Lambda = 2 * PI / k,
				}
				totalA += A * k
			end
		end
	end
	-- Gerstner steepness: crests sharpen but never loop (sum of Q_i k_i A_i < 1)
	-- the voxel water under the sheet limits how deep a trough may go: very high seas (low gravity,
	-- strong wind) are scaled down to fit, keeping their lengths and periods
	local sumA0 = 0
	for _, wv in ipairs(list) do
		sumA0 += wv.A
	end
	local room = waterDrop(body) - 0.3 - 2
	-- (0.4: troughs may touch the floor now and then and flatten there, like real sharp-crested,
	-- flat-troughed waves; at 0.55 the sea read as a flat sheet)
	local cap = min(1, room / max(0.4 * sumA0, 1e-6))
	if cap < 1 then
		for _, wv in ipairs(list) do
			wv.A *= cap
		end
		totalA *= cap
	end
	local Q = 0.7 / max(totalA, 1e-6)
	for _, wv in ipairs(list) do
		local qa = min(Q, 1) * wv.A
		wv.QAx = qa * wv.Kx / wv.K
		wv.QAz = qa * wv.Kz / wv.K
	end
	table.sort(list, function(a, b)
		return a.Lambda > b.Lambda
	end)
	-- keep the sea continuous under the camera: carry each wave's phase at the grid centre over
	if tNow and lastCx < 1e8 then
		local old = {}
		for _, ow in ipairs(waves) do
			if ow.Id then
				old[ow.Id] = ow
			end
		end
		for _, nw in ipairs(list) do
			local ow = old[nw.Id]
			if ow then
				local aOld = ow.Kx * lastCx + ow.Kz * lastCz - ow.W * tNow + ow.Ph
				nw.Ph = aOld - (nw.Kx * lastCx + nw.Kz * lastCz - nw.W * tNow)
			end
		end
	end
	waves = list
	do
		local s2 = 0
		for _, wv in ipairs(list) do
			s2 += wv.A * wv.A
		end
		seaHs = 4 * sqrt(s2 * 0.5)
	end
	local sa = 0
	for _, wv in ipairs(list) do
		sa += wv.A
	end
	-- typical crest height of the summed sea is about half the sum of all amplitudes
	sumAmp = max(sa * 0.5, 0.05)
	for i = 0, RINGS do
		local spacing = if i <= 1 then R0 else ringR[i] - ringR[i - 1]
		local arc = 2 * PI * ringR[i] / SEGS
		local cell = max(spacing, arc)
		local n, nn = 0, 0
		for wi, wv in ipairs(list) do
			if wv.Lambda > cell * 3.5 then
				n = wi
			end
			if wv.Lambda > cell * 1.6 then
				nn = wi
			end
		end
		ringWaves[i] = n
		ringNormWaves[i] = nn
	end
	windNow = U_ms
end

-- Equilibrium tide (studs) at body-local direction dl from all of the body's moons
local function tideAt(body: any, dl: Vector3): number
	local bodies = registry and registry.Bodies
	if not bodies then
		return 0
	end
	local R = body.Radius or 1
	local gp = body.SurfaceGravity or G_EARTH_ROBLOX
	local muP = gp * R * R
	local cf = bodyCFOf(body)
	local c = body.Center or cf.Position
	local h = 0
	for _, m in pairs(bodies) do
		if type(m) == "table" and m ~= body and m.ParentId == body.Id and m.Kind == "Moon" and typeof(m.Center) == "Vector3" then
			local toM = m.Center - c
			local d = toM.Magnitude
			if d > R * 1.5 then
				local mR = m.Radius or 0
				local muM = (m.SurfaceGravity or 0) * mR * mR
				local mDir = cf:VectorToObjectSpace(toM / d)
				local cp = dl:Dot(mDir)
				h += (muM / muP) * R * (R / d) ^ 3 * (3 * cp * cp - 1) * 0.5
			end
		end
	end
	return clamp(h * TIDE_GAIN, -2, 2)
end

------------------------------------------------------------------------------------------------
-- Seabed depth cache (lattice in anchor-plane coordinates)
------------------------------------------------------------------------------------------------
local depthQueue: { number } = {}
local depthQueued: { [number]: boolean } = {}

local function dkey(i: number, j: number): number
	return (i + 32768) * 65536 + (j + 32768)
end

local function planeToLocalDir(px: number, pz: number, R: number): Vector3
	local A = anchorDir :: Vector3
	return (A + anchorA1 * (px / R) + anchorA2 * (pz / R)).Unit
end

local function depthCell(i: number, j: number): number?
	local k = dkey(i, j)
	local d = depthCache[k]
	if d == nil and not depthQueued[k] then
		depthQueued[k] = true
		depthQueue[#depthQueue + 1] = k
	end
	return d
end

-- Signed water depth at sea level (negative = land height), bilinear between lattice samples so
-- the waterline, run-up and foam follow the beach smoothly
local function depthAt(px: number, pz: number): number?
	local fx, fz = px / DEPTH_CELL, pz / DEPTH_CELL
	local i0, j0 = floor(fx), floor(fz)
	local tx, tz = fx - i0, fz - j0
	local d00 = depthCell(i0, j0)
	local d10 = depthCell(i0 + 1, j0)
	local d01 = depthCell(i0, j0 + 1)
	local d11 = depthCell(i0 + 1, j0 + 1)
	if not d00 or not d10 or not d01 or not d11 then
		return d00 or d10 or d01 or d11
	end
	local a = d00 + (d10 - d00) * tx
	local b = d01 + (d11 - d01) * tx
	return a + (b - a) * tz
end

-- Swash: the water level rises up the beach after each breaker and drains back (fast uprush, slow
-- backwash). p = position in the cycle [0, 1). Returns the lift (studs) and the uprush factor.
local function swashLift(wdS: number, shorePh: number, runMax: number): (number, number)
	if wdS > 2.5 or wdS < -runMax * 2 - 1 then
		return 0, 0
	end
	local ph = shorePh + wdS * 0.9
	local p = (ph / (2 * PI)) % 1
	local s = if p < 0.3 then smoothstep(0, 0.3, p) else 1 - smoothstep(0.3, 1, p)
	local up = if p < 0.4 then 1 else 0
	return runMax * s * (1 - smoothstep(0, 2.5, wdS)), up
end

local function serviceDepth(body: any)
	if #depthQueue == 0 then
		return
	end
	local R = body.Radius
	local seaR = body.OceanRadius or R
	local t0 = os.clock()
	-- catch up faster right after arriving somewhere new
	local budget = if #depthQueue > 400 then DEPTH_BUDGET * 2.5 else DEPTH_BUDGET
	while #depthQueue > 0 and os.clock() - t0 < budget do
		local k = table.remove(depthQueue) :: number
		depthQueued[k] = nil
		local i = k // 65536 - 32768
		local j = k % 65536 - 32768
		local dl = planeToLocalDir(i * DEPTH_CELL, j * DEPTH_CELL, R)
		local ok, sr, _, oc, raw = pcall(PM.SampleSurface, body, dl, false)
		local depth = 999
		if ok and typeof(sr) == "number" then
			if oc then
				depth = seaR - (if typeof(raw) == "number" then raw else sr - 30)
			else
				depth = seaR - sr
			end
		end
		depthCache[k] = depth
		depthCount += 1
	end
end

local function resetAnchor(dl: Vector3)
	anchorDir = dl
	local ref = if math.abs(dl.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
	anchorA1 = ref:Cross(dl).Unit
	anchorA2 = anchorA1:Cross(dl)
	table.clear(depthCache)
	table.clear(depthQueue)
	table.clear(depthQueued)
	depthCount = 0
end

------------------------------------------------------------------------------------------------
-- Visibility of Roblox's own water surface
------------------------------------------------------------------------------------------------
local function setTerrainWaterHidden(hide: boolean)
	local terrain = workspace.Terrain
	if hide then
		if terrain.WaterWaveSize ~= 0 then
			savedWave = terrain.WaterWaveSize
			terrain.WaterWaveSize = 0
		end
		-- the sheet is see-through over shallows (sea floor visible): hide the voxel water's own surface
		-- under it, or it shows as a second, flat water level
		if terrain.WaterTransparency < 1 then
			savedWaterT = terrain.WaterTransparency
			terrain.WaterTransparency = 1
		end
	else
		if savedWaterT then
			terrain.WaterTransparency = savedWaterT
			savedWaterT = nil
		end
		if savedWave then
			terrain.WaterWaveSize = savedWave
			savedWave = nil
		end
	end
end

local function hideSheet()
	if not hidden and sheet then
		(sheet :: MeshPart).CFrame = CFrame.new(0, -1e6, 0)
	end
	hidden = true
	curBody = nil
	setTerrainWaterHidden(false)
end

------------------------------------------------------------------------------------------------
-- Per frame
------------------------------------------------------------------------------------------------

-- Sea surface height (studs above the body's OceanRadius) at a world position, and the signed water
-- depth there; nil when the live sea is not drawn. Uses the same waves as the drawn sheet.
function M.SampleHeight(worldPos: Vector3): (number?, number?)
	local body = curBody
	if not body or not anchorDir or not oceanNear then
		return nil, nil
	end
	local C = body.Center or curCF.Position
	local rel = worldPos - C
	if rel.Magnitude < 1 then
		return nil, nil
	end
	local dl = curCF:VectorToObjectSpace(rel.Unit)
	local A = anchorDir :: Vector3
	local dA = dl:Dot(A)
	if dA < 0.5 then
		return nil, nil
	end
	local R = body.Radius
	local px = R * dl:Dot(anchorA1) / dA
	local pz = R * dl:Dot(anchorA2) / dA
	local d = depthAt(px, pz)
	if not d then
		return nil, nil
	end
	local wdS = d + tideNow
	local wd = max(wdS, 0)
	local brk = min(1, 0.4 * wd / sumAmp)
	local h = 0
	for wi = 1, min(#waves, 10) do
		local w = waves[wi]
		local f = if brk < 1 then max(brk, min(1, 0.4 * wd / (2.2 * w.A + 1e-3))) else 1
		h += w.A * f * sin(w.Kx * px + w.Kz * pz - w.W * curT + w.Ph)
	end
	local lift = swashLift(wdS, curShorePh, curRun)
	h += downwashDimple(px, pz)
	return 0.35 + max(tideNow + h + lift, TROUGH_FLOOR), wdS
end

-- Downwash: a hovering ship's jet blast on the water (set by ShipDownwash every frame). It presses
-- a shallow dimple under the ship, sends fast ripples racing outward and whips up a ring of
-- spray-white water. strength 0..1, radius = the core radius of the blast (studs).
local dwWorld: Vector3? = nil
local dwStrength, dwRadius, dwStamp = 0, 20, -1
local dwOn = false
local dwPx, dwPz, dwS, dwR0, dwR2, dwRmax = 0, 0, 0, 1, 0, 1
local DW_K1, DW_W1 = 2 * math.pi / 5.5, 2 * math.pi * 1.7 -- ~1.5 m ripples racing outward
local DW_K2, DW_W2 = 2 * math.pi / 2.2, 2 * math.pi * 2.6 -- short chop (shading only)
function M.SetDownwash(worldPos: Vector3?, strength: number?, radius: number?)
	dwWorld = worldPos
	dwStrength = strength or 0
	dwRadius = math.max(radius or 20, 4)
	dwStamp = os.clock()
end
-- plane coordinates of the blast for this frame (the same plane the sheet's vertices live on)
local function updateDownwash(C: Vector3, cf: CFrame, R: number, A: Vector3)
	dwOn = false
	local w = dwWorld
	if not w or dwStrength < 0.01 or os.clock() - dwStamp > 0.5 then
		return
	end
	local rel = w - C
	if rel.Magnitude < 1 then
		return
	end
	local dl = cf:VectorToObjectSpace(rel.Unit)
	local dA = dl:Dot(A)
	if dA < 0.5 then
		return
	end
	dwPx = R * dl:Dot(anchorA1) / dA
	dwPz = R * dl:Dot(anchorA2) / dA
	dwS = math.clamp(dwStrength, 0, 1)
	dwR0 = dwRadius
	dwRmax = dwR0 * 3.4
	dwR2 = dwRmax * dwRmax
	dwOn = true
end
-- height change (studs) the blast makes at plane point (px, pz): the dimple only
local function downwashDimple(px: number, pz: number): number
	if not dwOn then
		return 0
	end
	local ex, ez = px - dwPx, pz - dwPz
	local u2 = (ex * ex + ez * ez) / (dwR0 * dwR0)
	return -dwS * 0.55 * math.exp(-2.2 * u2)
end

-- Spray: a burst of droplets at a world position (strength ~0..1)
local splashPart: Part? = nil
local splashEm: ParticleEmitter? = nil
function M.Splash(worldPos: Vector3, upDir: Vector3, strength: number)
	if not folder then
		return
	end
	if not splashPart then
		local p = Instance.new("Part")
		p.Name = "OceanSplash"
		p.Anchored = true
		p.CanCollide = false
		p.CanQuery = false
		p.CanTouch = false
		p.Transparency = 1
		p.Size = Vector3.new(2, 0.2, 2)
		local pe = Instance.new("ParticleEmitter")
		pe.Enabled = false
		pe.Rate = 0
		pe.Lifetime = NumberRange.new(0.5, 1.1)
		pe.Speed = NumberRange.new(6, 16)
		pe.SpreadAngle = Vector2.new(35, 35)
		pe.Acceleration = Vector3.zero
		pe.Drag = 1.5
		pe.LightInfluence = 0.8
		pe.Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.5), NumberSequenceKeypoint.new(0.4, 1.4), NumberSequenceKeypoint.new(1, 2.2) })
		pe.Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.15), NumberSequenceKeypoint.new(0.6, 0.45), NumberSequenceKeypoint.new(1, 1) })
		pe.Color = ColorSequence.new(Color3.fromRGB(236, 244, 248))
		pe.Rotation = NumberRange.new(0, 360)
		pe.Parent = p
		p.Parent = folder
		splashPart, splashEm = p, pe
	end
	local p = splashPart :: Part
	local pe = splashEm :: ParticleEmitter
	local ref = if math.abs(upDir.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
	local rt = ref:Cross(upDir).Unit
	p.CFrame = CFrame.fromMatrix(worldPos, rt, upDir)
	local g = if curBody then gravityVisual(curBody) else 35
	pe.Acceleration = -upDir * g * 1.4
	pe.EmissionDirection = Enum.NormalId.Top
	pe.Speed = NumberRange.new(5 + 8 * strength, 10 + 14 * strength)
	pe:Emit(floor(6 + 34 * clamp(strength, 0, 1)))
end

------------------------------------------------------------------------------------------------
-- Underwater look: Roblox's own water fog (voxel water) tinted by depth, a colour grade that
-- darkens and turns bluer the deeper you go, a slight blur, and the far planet mesh hidden (its sea
-- plane would otherwise show as a blue ceiling/floor slicing through the water)
------------------------------------------------------------------------------------------------
local uwOn = false
local uwCC: ColorCorrectionEffect? = nil
local uwBlur: BlurEffect? = nil
local uwSavedColor: Color3? = nil
local uwPatchT = 0
local UW_SHALLOW = Color3.fromRGB(26, 112, 124)
local UW_DEEP = Color3.fromRGB(6, 30, 58)

local function setPatchesHidden(hide: boolean)
	local root = workspace:FindFirstChild("ClientPlanets")
	if not root then
		return
	end
	local v = if hide then 1 else 0
	for _, p in ipairs(root:GetDescendants()) do
		if p:IsA("MeshPart") and string.sub(p.Name, 1, 6) == "Patch_" and p.LocalTransparencyModifier ~= v then
			p.LocalTransparencyModifier = v
		end
	end
end

local function setUnderwater(on: boolean, depth: number, body: any?)
	local terrain = workspace.Terrain
	if on then
		if not uwOn then
			uwOn = true
			uwSavedColor = terrain.WaterColor
			if not uwCC then
				local cc = Instance.new("ColorCorrectionEffect")
				cc.Name = "UnderwaterGrade"
				cc.Parent = Lighting
				uwCC = cc
				local bl = Instance.new("BlurEffect")
				bl.Name = "UnderwaterBlur"
				bl.Parent = Lighting
				uwBlur = bl
			end
			uwPatchT = 0
		end
		local df = smoothstep(2, 100, depth)
		local base = UW_SHALLOW
		if body and typeof(body.OceanColor) == "Color3" then
			base = UW_SHALLOW:Lerp(body.OceanColor, 0.35)
		end
		-- sunlight fades with depth: red goes first, then green
		terrain.WaterColor = base:Lerp(UW_DEEP, df)
		-- (lower = murkier: ~40 studs of visibility near the top, less in the deep)
		terrain.WaterTransparency = 0.32 - 0.25 * df
		local cc = uwCC :: ColorCorrectionEffect
		cc.Enabled = true
		cc.TintColor = Color3.fromRGB(205, 238, 240):Lerp(Color3.fromRGB(120, 168, 225), df)
		cc.Brightness = -0.02 - 0.13 * df
		cc.Saturation = -0.05 - 0.15 * df
		cc.Contrast = 0.04
		local bl = uwBlur :: BlurEffect
		bl.Enabled = true
		bl.Size = 2 + 3 * df
		local now = os.clock()
		if now - uwPatchT > 1 then
			uwPatchT = now
			setPatchesHidden(true)
		end
	elseif uwOn then
		uwOn = false
		if uwSavedColor then
			terrain.WaterColor = uwSavedColor
			uwSavedColor = nil
		end
		if uwCC then
			(uwCC :: ColorCorrectionEffect).Enabled = false
		end
		if uwBlur then
			(uwBlur :: BlurEffect).Enabled = false
		end
		setPatchesHidden(false)
	end
end

------------------------------------------------------------------------------------------------
-- Sea state from the local wind
------------------------------------------------------------------------------------------------
-- Waves come only from wind (plus swell on the open sea): the wind at the camera (PlanetWind: the
-- planet's own climate, weather, day/night and terrain shelter) and the fetch, the stretch of open
-- water upwind. A lake in calm air is a mirror; a breeze ripples it; a gale over a big lake raises
-- short choppy waves, but only the open sea gets long swell and the moons' tide.
local seaU = -1 -- smoothed wave wind (m/s, Earth-equivalent)
local seaDir: Vector3? = nil -- smoothed wind direction, body-local unit tangent
local windReal = 0
local fetchNow, openNow = 1e6, 1
local fetchSm = 1e6
local lastWindT = -1e9
local lastSeaT: number? = nil
local targetU, targetDir = 0, Vector3.zero
local builtU, builtAng, builtFetch, builtOpen, builtT = -1, 0, -1, -1, -1e9
local builtBodyId: string? = nil
local buildCount = 0
local rippleSA: Instance? = nil
local rippleAvail = nil :: boolean?
local FETCH_MAX = 12000 -- studs; beyond this the sea is fully developed anyway
local OPEN_REACH = 5000 -- a water body reaching this far in some directions is open sea
local SCAN_BUDGET = 28 -- surface samples per frame for the shoreline scan
local scan: any = nil
local scanDoneT = -1e9
local scanPos = Vector3.new(1e9, 0, 0)
local scanBodyId: string? = nil

local function isWaterDir(body: any, d: Vector3): boolean
	local ok, _, _, oc = pcall(PM.SampleSurface, body, d, false)
	return ok and oc == true
end

local function tangentAt(d: Vector3): (Vector3, Vector3)
	local ref = if math.abs(d.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
	local t1 = ref:Cross(d).Unit
	return t1, d:Cross(t1)
end

-- Incremental scan: find the nearest water to the camera, then march rays over the water: one
-- upwind (the fetch) and eight around (how enclosed the water body is)
local function stepScan(body: any)
	local sc = scan
	if not sc then
		return
	end
	local R = body.Radius
	local n = 0
	if not sc.Origin then
		if isWaterDir(body, sc.D0) then
			sc.Origin = sc.D0
		else
			local t1, t2 = tangentAt(sc.D0)
			for _, rr in ipairs({ 30, 80, 160, 320, 600 }) do
				for q = 0, 11 do
					local a = q / 12 * 2 * PI
					local d = (sc.D0 + (t1 * cos(a) + t2 * sin(a)) * (rr / R)).Unit
					if isWaterDir(body, d) then
						sc.Origin = d
						break
					end
				end
				if sc.Origin then
					break
				end
			end
			if not sc.Origin then
				sc.Done = true
				sc.NoWater = true
				return
			end
		end
		local o = sc.Origin :: Vector3
		local t1, t2 = tangentAt(o)
		sc.T1, sc.T2 = t1, t2
		local up = sc.Up :: Vector3
		local upT = up - o * up:Dot(o)
		sc.UpT = if upT.Magnitude > 1e-4 then upT.Unit else t1
		sc.Ray, sc.S = 0, 20
		n += 6
	end
	while n < SCAN_BUDGET and not sc.Done do
		local ray = sc.Ray
		local dirT: Vector3
		if ray == 0 then
			dirT = sc.UpT
		else
			local a = (ray - 1) / 8 * 2 * PI
			dirT = sc.T1 * cos(a) + sc.T2 * sin(a)
		end
		local cap = if ray == 0 then FETCH_MAX else OPEN_REACH
		local s = sc.S
		local aa = s / R
		local d = (sc.Origin * cos(aa) + dirT * sin(aa)).Unit
		n += 1
		local wet = isWaterDir(body, d)
		if not wet or s >= cap then
			sc.Dists[ray] = if wet then cap else s / 1.2
			sc.Ray = ray + 1
			sc.S = 20
			if sc.Ray > 8 then
				sc.Done = true
			end
		else
			sc.S = min(s * 1.2, cap)
		end
	end
end

-- calm water keeps the same glossy surface (sun glitter, sky sheen) but with no ripple normal map:
-- a flat mirror (template CalmSurface under this module)
local calmSA: Instance? = nil
local glossOn = false
local function setRipples(on: boolean)
	if rippleAvail == nil then
		rippleSA = sheet and sheet:FindFirstChild("Ripples")
		rippleAvail = rippleSA ~= nil
		local tplC = script:FindFirstChild("CalmSurface")
		if rippleAvail and tplC then
			local okC, cl = pcall(function()
				return tplC:Clone()
			end)
			if okC and cl then
				cl.Name = "CalmGloss"
				calmSA = cl
			end
		end
		glossOn = rippleOn
	end
	if not rippleAvail or on == rippleOn then
		return
	end
	rippleOn = on
	if on then
		if calmSA then
			calmSA.Parent = nil
		end;
		(rippleSA :: Instance).Parent = sheet
		glossOn = true
	else
		(rippleSA :: Instance).Parent = nil
		if calmSA then
			calmSA.Parent = sheet
		end
		glossOn = calmSA ~= nil
	end
	if sheet then
		sheet:SetAttribute("Ripples", on)
	end
end

-- Returns the wave wind (m/s) and its angle on the anchor plane; rebuilds the wave set when the
-- sea state has changed enough
local function updateSeaState(body: any, cf: CFrame, dlCam: Vector3, camPos: Vector3, now: number): (number, number)
	if not Wind then
		-- fallback: the old fixed breeze
		local U = windSpeedMS(body, now)
		local ang = windAngle(body, now)
		local key = body.Id .. ":" .. floor(U * 4) .. ":" .. floor(ang * 20)
		if key ~= waveKey then
			waveKey = key
			buildWaves(body, U, ang)
		end
		return U, ang
	end
	local dt = if lastSeaT then clamp(now - lastSeaT, 0, 1) else 0
	lastSeaT = now
	local newBody = body.Id ~= builtBodyId
	-- wind sample (2 Hz): steady wind, no gusts (waves integrate over gusts)
	if now - lastWindT > 0.5 or newBody then
		lastWindT = now
		local upW = cf:VectorToWorldSpace(dlCam)
		local sunUp = upW:Dot(Lighting:GetSunDirection())
		local ok, wl, sp = pcall(Wind.WindAt, body, dlCam, now, { PM = PM, SunUp = sunUp, NoGust = true })
		if ok then
			windReal = sp
			targetU = Wind.WaveWind(body, sp)
			if sp > 1e-3 then
				targetDir = wl.Unit
			end
		end
		-- QA / testing: ClientOcean attribute DbgWind (m/s) forces the wave wind
		local dbg = folder and folder:GetAttribute("DbgWind")
		if typeof(dbg) == "number" then
			targetU, windReal = dbg, dbg
			if targetDir.Magnitude < 0.5 then
				targetDir = tangentAt(dlCam)
			end
		end
	end
	if seaU < 0 or newBody then
		seaU = targetU
		seaDir = if targetDir.Magnitude > 0.5 then targetDir else nil
	end
	-- the sea follows the wind with a lag (seconds)
	seaU += (targetU - seaU) * (1 - exp(-dt / 8))
	if targetDir.Magnitude > 0.5 then
		local sd = seaDir or targetDir
		sd = sd:Lerp(targetDir, 1 - exp(-dt / 10))
		sd -= dlCam * sd:Dot(dlCam)
		seaDir = if sd.Magnitude > 1e-4 then sd.Unit else targetDir
	end
	-- shoreline scan (fetch upwind + how enclosed the water is), every 3 s or after moving
	if not scan and (now - scanDoneT > 3 or (camPos - scanPos).Magnitude > 120 or body.Id ~= scanBodyId) then
		local upwind = if seaDir then -(seaDir :: Vector3) else -(dlCam:Cross(Vector3.yAxis))
		scan = { D0 = dlCam, Up = upwind, Dists = {}, Done = false }
		scanPos = camPos
		if body.Id ~= scanBodyId then
			scanBodyId = body.Id
			fetchNow, openNow = 1e6, 1
		end
	end
	if scan then
		stepScan(body)
		if scan.Done then
			if scan.NoWater then
				fetchNow, openNow = 50, 0
			else
				local ds = scan.Dists
				-- (+120: the sheet's waves are judged a little downwind of the camera, not right at the shore)
				fetchNow = (ds[0] or 50) + 120
				if fetchNow >= FETCH_MAX then
					fetchNow = 1e6
				end
				local arr = {}
				for r = 1, 8 do
					arr[#arr + 1] = ds[r] or 0
				end
				table.sort(arr, function(a, b)
					return a > b
				end)
				-- open sea if the water reaches far in any direction (a lake is closed all round)
				openNow = smoothstep(900, 2600, 0.7 * arr[1] + 0.3 * arr[2])
			end
			scan = nil
			scanDoneT = now
		end
	end
	if newBody then
		fetchSm, openSm = fetchNow, openNow
	else
		local kf = 1 - exp(-dt / 4)
		fetchSm = exp(math.log(max(fetchSm, 1)) + (math.log(max(fetchNow, 1)) - math.log(max(fetchSm, 1))) * kf)
		openSm += (openNow - openSm) * kf
	end
	-- capillary ripples (the ripple normal map) need a breeze; below it the surface is a mirror
	setRipples(seaU > (if rippleOn then 0.9 else 1.3))
	-- wind angle on the anchor plane
	local ang = builtAng
	if seaDir then
		local sd = seaDir :: Vector3
		ang = math.atan2(sd:Dot(anchorA2), sd:Dot(anchorA1))
	end
	local dAng = math.abs(((ang - builtAng + PI) % (2 * PI)) - PI)
	local dU = math.abs(seaU - builtU)
	local dF = math.abs(math.log(max(fetchSm, 1) / max(builtFetch, 1)))
	if newBody or builtU < 0 or (now - builtT > 1.2 and (dU > max(0.05 * builtU, 0.12) or dAng > 0.05 or dF > 0.15 or math.abs(openSm - builtOpen) > 0.04)) then
		builtBodyId = body.Id
		builtU, builtAng, builtFetch, builtOpen, builtT = seaU, ang, fetchSm, openSm, now
		buildCount += 1
		waveKey = body.Id .. ":" .. buildCount
		buildWaves(body, seaU, ang, fetchSm, openSm, if newBody then nil else now)
	end
	return seaU, builtAng
end

local function step()
	local e = em
	local mp = sheet
	if not e or not mp or not registry or not PM then
		if folder then folder:SetAttribute("Stage", "noDeps") end
		return
	end
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local camPos = cam.CFrame.Position
	local body, surfDist = nil, math.huge
	if registry.GetNearestPlanet then
		body, surfDist = registry.GetNearestPlanet(camPos)
	end
	if not body or not body.HasOcean or not body.IsSpherical or surfDist > SHOW_ALT then
		if folder then folder:SetAttribute("Stage", "noBody") end
		hideSheet()
		setUnderwater(false, 0)
		return
	end
	local cf = bodyCFOf(body)
	local C = body.Center or cf.Position
	local R = body.Radius
	local seaR = body.OceanRadius or R
	local rel = camPos - C
	local dist = rel.Magnitude
	local camAlt = dist - seaR
	local dlCam = cf:VectorToObjectSpace(rel / dist)
	local now = workspace:GetServerTimeNow()

	if body.Id ~= activeBodyId then
		activeBodyId = body.Id
		resetAnchor(dlCam)
		TROUGH_FLOOR = 0.3 - waterDrop(body)
		rimDrop = waterDrop(body) + 1.5 + 0.35 + 0.5 -- down to the far planet sea (PlanetQuadtreeRenderer)
		local oc = body.OceanColor
		-- deep water is dark and only slightly blue: most of its colour is the reflected sky
		local deep = if typeof(oc) == "Color3" then oc:Lerp(Color3.fromRGB(10, 48, 72), 0.6) else Color3.fromRGB(10, 48, 72)
		deepCol = deep
		mp.Color = if hasColors then Color3.new(1, 1, 1) else deep
		waveKey = ""
		oceanNear = false
		lastProbe = -1e9
	end
	if (anchorDir :: Vector3):Dot(dlCam) < math.cos(3000 / R) then
		resetAnchor(dlCam)
	end

	-- is there sea within reach? (probe every 2 s or after moving 300 studs)
	if now - lastProbe > 2 or (camPos - lastProbePos).Magnitude > 300 then
		lastProbe = now
		lastProbePos = camPos
		local ok0, _, sc0, oc0 = pcall(PM.SampleSurface, body, dlCam, false)
		local found = ok0 and oc0 == true
		if found and typeof(sc0) == "Color3" then
			farCol = sc0
		end
		if not found then
			local ref = if math.abs(dlCam.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
			local t1 = ref:Cross(dlCam).Unit
			local t2 = t1:Cross(dlCam)
			for q = 0, 11 do
				local a = q / 12 * 2 * PI
				for _, rr in ipairs({ OCEAN_PROBE_R * 0.4, OCEAN_PROBE_R }) do
					local d = (dlCam + (t1 * cos(a) + t2 * sin(a)) * (rr / R)).Unit
					local okS, _, sc, oc = pcall(PM.SampleSurface, body, d, false)
					if okS and oc then
						found = true
						if typeof(sc) == "Color3" then
							farCol = sc
						end
						break
					end
				end
				if found then
					break
				end
			end
		end
		oceanNear = found
	end
	if not oceanNear then
		if folder then folder:SetAttribute("Stage", "noSea") end
		hideSheet()
		setUnderwater(false, 0)
		return
	end

	local _, ang = updateSeaState(body, cf, dlCam, camPos, now)

	-- grid centre: camera sub-point snapped on the anchor plane
	local A = anchorDir :: Vector3
	local dA = dlCam:Dot(A)
	local cx = R * dlCam:Dot(anchorA1) / dA
	local cz = R * dlCam:Dot(anchorA2) / dA
	cx = floor(cx / SNAP + 0.5) * SNAP
	cz = floor(cz / SNAP + 0.5) * SNAP
	local dlS = planeToLocalDir(cx, cz, R)
	local up = cf:VectorToWorldSpace(dlS)
	local e1w = cf:VectorToWorldSpace(anchorA1)
	e1w = (e1w - up * e1w:Dot(up)).Unit
	local ezw = e1w:Cross(up)
	local a2w = cf:VectorToWorldSpace(anchorA2)
	local zSign = if ezw:Dot(a2w) >= 0 then 1 else -1

	-- a lake is too small for the moons to raise a tide: only connected, open water rises and falls
	tideNow = tideAt(body, dlS) * openSm
	-- calm water: no breaking surf or swash on the beach
	local seaK = smoothstep(0.02, 0.4, seaHs)
	local S = C + up * (seaR + 0.35)
	-- swimming needs the sea height even while the camera is under the surface
	curBody, curCF, curT = body, cf, now
	curShorePh = if waves[1] then waves[1].W * now else 0
	curRun = RUNUP_SCALE * clamp(1.2 * sumAmp, 0.5, 2.4) * seaK
	serviceDepth(body)
	if camAlt < TROUGH_FLOOR + 0.2 then
		if folder then folder:SetAttribute("Stage", "under") end
		-- underwater: let Roblox's water surface and fog take over
		hideSheet()
		curBody = body
		setUnderwater(true, -camAlt, body)
		return
	end
	setUnderwater(false, 0)
	hidden = false
	setTerrainWaterHidden(true)
	mp.CFrame = CFrame.fromMatrix(S, e1w, up, ezw)
	-- vertex alpha is only honoured on the engine's transparent path (any Transparency above 0)
	-- (a transparent sheet is drawn over every particle near it: while a ship's spray is up the sheet
	-- goes opaque so the spray shows; the shallows lose their see-through look meanwhile)
	local washUp = dwWorld ~= nil and dwStrength > 0.05 and os.clock() - dwStamp < 0.5
	local wantT = if alphaOn and hasColors and not washUp then 0.02 else 0
	if mp.Transparency ~= wantT then
		mp.Transparency = wantT
	end

	local animate = camAlt < WAVE_ALT
	local t = now
	local invTwoR = 1 / (2 * seaR)
	local wv = waves
	local nV = #vids
	local nearFadeAlt = 1 - smoothstep(WAVE_ALT * 0.6, WAVE_ALT, camAlt)
	-- colours: per-vertex water shading from the wave normals. Deep blue / turquoise shallows lit by
	-- the sun, the sky reflected by Fresnel (dark looking down, bright at grazing angles), the sun's
	-- glitter path, and foam on the breaking shore and on wind-driven whitecaps.
	local doCol = hasColors and not (folder and folder:GetAttribute("DbgNoColor"))
	colPhase = 1 - colPhase -- outer rings are recoloured on alternate frames
	local tStep0 = os.clock()
	local skyC: Color3 = Lighting.FogColor
	local atm = Lighting:FindFirstChildOfClass("Atmosphere")
	if atm then
		skyC = atm.Color:Lerp(atm.Decay, 0.25)
	end
	local sunW = Lighting:GetSunDirection()
	local sunL = mp.CFrame:VectorToObjectSpace(sunW)
	local sunX, sunY, sunZ = sunL.X, sunL.Y, sunL.Z
	local dayF = smoothstep(-0.06, 0.18, sunY)
	local sunOn = smoothstep(-0.02, 0.06, sunY)
	local warm = smoothstep(0, 0.4, sunY)
	local sunR, sunG, sunB = 1, 0.55 + 0.42 * warm, 0.3 + 0.6 * warm
	-- the sun's real colour after the atmosphere (AtmosphereController puts the transmitted starlight
	-- in ColorShift_Top): golden/red at sunset, the star's own tint at noon
	do
		local st = Lighting.ColorShift_Top
		local m = max(st.R, st.G, st.B)
		if m > 0.05 then
			sunR, sunG, sunB = st.R / m, st.G / m, st.B / m
			-- a little extra saturation: the eye reads sunset glitter as deeper than the light itself
			local tw = 1 - smoothstep(0.05, 0.35, sunY)
			sunG = sunG ^ (1 + 0.6 * tw)
			sunB = sunB ^ (1 + 0.9 * tw)
		end
	end
	local twiGlow = (1 - smoothstep(0.04, 0.3, sunY)) * sunOn
	local bodyLit = 0.22 + 0.9 * dayF
	local dR, dG, dB = deepCol.R, deepCol.G, deepCol.B
	-- the far planet sea is drawn with its own texture shading, which reads lighter (it carries some sky)
	local farLit = farCol:Lerp(skyC, 0.32)
	local fR, fG, fB = farLit.R * bodyLit, farLit.G * bodyLit, farLit.B * bodyLit
	local sR, sG, sB = SHALLOW.R, SHALLOW.G, SHALLOW.B
	local kR, kG, kB = skyC.R, skyC.G, skyC.B
	local zR, zG, zB = (0.1 + 0.2 * kR) * dayF + 0.01, (0.25 + 0.2 * kG) * dayF + 0.015, (0.55 + 0.2 * kB) * dayF + 0.03
	local capOn = smoothstep(5.5, 12, windNow) * smoothstep(0.25, 1.0, seaHs)
	local hCam = max(camAlt - tideNow, 0.5)
	local shorePh = if wv[1] then wv[1].W * t else 0
	-- run-up height grows with the sea state (about 0.6 x significant wave height)
	local runMax = RUNUP_SCALE * clamp(1.2 * sumAmp, 0.5, 2.4) * seaK
	curBody, curCF, curT, curRun, curShorePh = body, cf, t, runMax, shorePh
	local foamK = FOAM_AMOUNT
	-- shallow-water tint: light turquoise (sand seen through a little water), not the sand itself,
	-- so the shallows read as water and not as pale plates
	local sandR, sandG, sandB = 92 / 255, 178 / 255, 168 / 255
	local nWaves = #wv
	-- outer rings (slow-changing, far away) update on alternate frames while the grid centre holds
	local still = cx == lastCx and cz == lastCz
	lastCx, lastCz = cx, cz
	-- vertices well outside the view (behind the camera) update one frame in four
	frameNo += 1
	local quarter = frameNo % 4
	local lookL = mp.CFrame:VectorToObjectSpace(cam.CFrame.LookVector)
	local lh = sqrt(lookL.X * lookL.X + lookL.Z * lookL.Z)
	local cullOn = lh > 0.45 and camAlt < 200 and not (folder and folder:GetAttribute("NoCull"))
	local lx, lz = 0, 0
	if cullOn then
		lx, lz = lookL.X / lh, lookL.Z / lh
	end
	local vp = cam.ViewportSize
	local halfH = math.atan(math.tan(math.rad(cam.FieldOfView) * 0.5) * vp.X / max(vp.Y, 1))
	local cullCos = cos(min(halfH + math.rad(32), PI * 0.95))
	local pk = waveKey .. ":" .. zSign
	if pk ~= preKey then
		preKey = pk
		for wi = 1, nWaves do
			local w = wv[wi]
			local pc, ps = preC[wi] or {}, preS[wi] or {}
			preC[wi], preS[wi] = pc, ps
			for n = 1, nV do
				local b = w.Kx * vOX[n] + w.Kz * vOZ[n] * zSign
				pc[n], ps[n] = cos(b), sin(b)
			end
		end
	end
	-- ripple texture: world-fixed, turned to the wind and drifting downwind
	local doUV = rippleOn and hasUVs
	local wca, wsa = cos(ang), sin(ang)
	local invT = 1 / RIPPLE_TILE
	if lastScrollT then
		local dt = min(max(now - lastScrollT, 0), 0.25)
		scrollU = (scrollU - dt * (1.2 + 0.12 * windNow) * invT) % 1
	end
	lastScrollT = now
	local su = scrollU
	for wi = 1, nWaves do
		local w = wv[wi]
		local a = w.Kx * cx + w.Kz * cz - w.W * t + w.Ph
		frameCa[wi], frameSa[wi] = cos(a), sin(a)
	end
	updateDownwash(C, cf, R, A)
	for n = 1, nV do
		local ring = vRing[n]
		if still and ring >= OUTER_RING and (n % 2 ~= colPhase) then
			continue
		end
		local ox, oz = vOX[n], vOZ[n]
		if cullOn and ring > 10 and (n % 4 ~= quarter) then
			local r = ringR[ring]
			if (ox * lx + oz * lz) < cullCos * r then
				continue
			end
		end
		local px, pz = cx + ox, cz + oz * zSign
		local dx, dy, dz = 0, 0, 0
		local sx, sz = 0, 0 -- surface slope (d height / d plane x, z) for shading
		local wdS = 999
		if ring < RINGS - 4 then
			wdS = (depthAt(px, pz) or 999) + tideNow
		end
		local wd = max(wdS, 0)
		local lift, uprush = 0, 0
		if wdS < 2.5 then
			lift, uprush = swashLift(wdS, shorePh, runMax)
		end
		if animate then
			local nw = ringWaves[ring]
			local nn = ringNormWaves[ring]
			-- depth-limited breaking: a wave cannot be taller than ~0.8 x the water depth, so the
			-- sea calms over the shallows and the swell dies on the sand
			-- (per wave: the long swell is limited by the depth, short wind ripples are not)
			local brk = min(1, 0.4 * wd / sumAmp)
			local amp = ringFade[ring] * nearFadeAlt
			if amp > 0.01 and wd > 0.02 then
				local shallow = wd < 40
				-- crests lean and sharpen as they feel the bottom (plunging breakers in the surf zone)
				local qMul = 1 + 0.9 * (1 - smoothstep(sumAmp * 1.2, sumAmp * 5, wd))
				for wi = 1, nn do
					local w = wv[wi]
					-- shoaling (k d < 3): waves grow taller (Green's law)
					local g = 1
					if shallow then
						local kd = w.K * max(wd, 0.05)
						if kd < 3 then
							g = min(math.tanh(kd) ^ -0.25, 1.35)
						end
						if brk < 1 then
							g *= max(brk, min(1, 0.4 * wd / (2.2 * w.A + 1e-3)))
						end
					end
					local ca, sa = frameCa[wi], frameSa[wi]
					local pc, ps = preC[wi][n], preS[wi][n]
					local c = ca * pc - sa * ps
					local ag = w.A * g * c
					sx += w.Kx * ag
					sz += w.Kz * ag
					if wi <= nw then
						-- waves the grid can resolve also move the vertices; shorter ones only shade
						dx += w.QAx * c * qMul
						dz += w.QAz * c * qMul
						dy += w.A * (sa * pc + ca * ps) * g
					end
				end
				dx *= amp
				dy *= amp
				dz *= amp
				sx *= amp
				sz *= amp
			end
		end
		-- a hovering ship's downwash: dimple, outward ripples, spray-white ring
		local dwFo = 0
		if dwOn then
			local ex, ez = px - dwPx, pz - dwPz
			local r2 = ex * ex + ez * ez
			if r2 < dwR2 then
				local r = sqrt(r2) + 0.01
				local u = r / dwR0
				local dim = dwS * 0.55 * exp(-2.2 * u * u)
				local env = dwS * smoothstep(0.1, 0.55, u) * exp(-0.85 * u) * (1 - smoothstep(dwRmax * 0.7, dwRmax, r))
				local an = math.atan2(ez, ex)
				local ph1 = r * DW_K1 - t * DW_W1
				local ph2 = r * DW_K2 - t * DW_W2 + an * 3
				-- broken up along the ring so it is not a perfect target pattern
				local a1 = env * 0.45 * (0.7 + 0.3 * sin(an * 5 + r * 0.21 - t * 1.3))
				local a2 = env * 0.1
				dy += a1 * sin(ph1) - dim
				local gr = a1 * DW_K1 * cos(ph1) + a2 * DW_K2 * cos(ph2) + dim * 4.4 * u / dwR0
				sx += gr * ex / r
				sz += gr * ez / r
				-- light: the flat foam particles carry the white water (vertex foam reads as blocky patches)
				dwFo = env * (0.3 + 0.2 * sin(ph1 * 0.5 + an * 7 + t * 0.7))
			end
		end
		local x = ox + dx
		local z = oz + dz * zSign
		local y = max(tideNow + dy + lift, TROUGH_FLOOR) - ringDrop[ring] * rimDrop - (x * x + z * z) * invTwoR
		e:SetPosition(vids[n], Vector3.new(x, y, z))
		-- ripple UVs: near rings every frame; far rings (texture detail mip-mapped away) one frame in 8
		-- unless the grid moved
		if doUV and (ring < 18 or not still or (n + frameNo) % 8 == 0) then
			local pxd, pzd = cx + x, cz + z * zSign
			e:SetUV(uids[n], Vector2.new((pxd * wca + pzd * wsa) * invT + su, (pzd * wca - pxd * wsa) * invT))
		end
		if doCol and (ring < 14 or ring >= OUTER_RING or (n % 2 == colPhase)) then
			-- normal (local frame), view vector, Fresnel (Schlick, water F0 = 0.02)
			-- shading normal: slopes exaggerated a little, so ripples read at Roblox's flat lighting
			-- (the ripple texture now carries the fine detail: per-vertex slopes are kept near true, or the
			-- sky reflection smears into big pale streaks)
			local nx, nz = -sx * 1.05, -sz * zSign * 1.05
			local il = 1 / sqrt(nx * nx + 1 + nz * nz)
			nx *= il
			local ny = il
			nz *= il
			local vx, vy, vz = -x, hCam - y, -z
			local vl = 1 / sqrt(vx * vx + vy * vy + vz * vz)
			vx *= vl
			vy *= vl
			vz *= vl
			local nv = max(nx * vx + ny * vy + nz * vz, 0)
			local m = 1 - nv
			local m2 = m * m
			local fr = 0.02 + 0.98 * m2 * m2 * m
			-- reflected ray: sky colour by its elevation, sun glint where it points at the sun
			local rx = 2 * nv * nx - vx
			local ry = 2 * nv * ny - vy
			local rz = 2 * nv * nz - vz
			local zk = sqrt(clamp(ry, 0, 1))
			local kr = kR + (zR - kR) * zk
			local kg = kG + (zG - kG) * zk
			local kb = kB + (zB - kB) * zk
			local sp = max(rx * sunX + ry * sunY + rz * sunZ, 0)
			sp *= sp
			sp *= sp
			sp *= sp
			sp *= sp
			sp *= sp -- ^32
			local sp4 = sp * sp
			sp4 *= sp4 -- ^128
			local keep = 1 - ringRim[ring]
			fr *= 0.25 + 0.75 * keep
			-- with the glossy ripple surface the engine draws the sun's glitter per pixel; the per-vertex
			-- glint only stays where the ripple texture is off (it smeared into pale blobs on wave faces)
			-- far away the ripples blur into the mip-maps, so a soft per-vertex sheen carries the glitter
			-- path on toward the horizon
			-- (the engine's own glitter clips to white in its bright cores: this sun-coloured sheen around
			-- it carries the colour, wide and golden when the sun is low)
			local glint
			if rippleOn or glossOn then
				local sw = max(rx * sunX + ry * sunY + rz * sunZ, 0)
				sw *= sw
				sw *= sw
				sw *= sw -- ^8: a wide band along the sun's path
				glint = (sp * (0.08 + 0.12 * smoothstep(120, 600, ringR[ring])) * sunOn + sw * 0.22 * twiGlow) * keep
			else
				glint = (sp4 * 1.5 + sp * 0.05) * sunOn * keep
			end
			-- water body: deep blue, turquoise over shallow sand, lit by the sun
			local sh = (1 - smoothstep(0.5, 30, wd)) * 0.55
			local cr = (dR + (sR - dR) * sh) * bodyLit
			local cg = (dG + (sG - dG) * sh) * bodyLit
			local cb = (dB + (sB - dB) * sh) * bodyLit
			-- very shallow water is clear: the sand shows through, and the sky reflection thins
			local clear = (1 - smoothstep(0.05, 2.2, wd + lift * 0.5)) * 0.5
			if clear > 0 then
				cr += (sandR * bodyLit - cr) * clear
				cg += (sandG * bodyLit - cg) * clear
				cb += (sandB * bodyLit - cb) * clear
				fr *= 1 - clear * 0.6
			end
			-- light through the thin top of a crest: wave tops glow teal, most when the sun is behind them
			local crest = smoothstep(0.25, 1.1, dy / sumAmp) * dayF * keep
			if crest > 0 then
				local back = clamp(-(vx * sunX + vz * sunZ), 0, 1)
				local sss = crest * (0.18 + 0.32 * back)
				cr += (sR * 0.8 * bodyLit - cr) * sss
				cg += (sG * 1.05 * bodyLit - cg) * sss
				cb += (sB * 1.0 * bodyLit - cb) * sss
			end
			cr += (kr - cr) * fr
			cg += (kg - cg) * fr
			cb += (kb - cb) * fr
			-- the engine lights the sheet again (diffuse on the true wave normal): take that back out, so
			-- sun-facing wave backs do not turn into big pale streaks (water barely scatters diffusely)
			do
				local gx, gz = -sx, -sz * zSign
				local gl = 1 / sqrt(gx * gx + 1 + gz * gz)
				local lamb = max((gx * sunX + sunY + gz * sunZ) * gl, 0)
				local flat = max(sunY, 0)
				local comp = clamp((0.55 + flat) / (0.55 + lamb), 0.55, 1.5)
				cr *= comp
				cg *= comp
				cb *= comp
			end
			cr += glint * sunR
			cg += glint * sunG
			cb += glint * sunB
			-- toward the rim, become the plain far sea so the edge disappears
			local rq = ringRim[ring]
			if rq > 0 then
				cr += (fR - cr) * rq
				cg += (fG - cg) * rq
				cb += (fB - cb) * rq
			end
			-- foam: surf line where the waves break on the sand, and whitecaps on high crests
			-- surf zone: bands of foam on the breaking crests, rolling in toward the beach
			-- (kept close to the sand: wide bands read as painted smears at vertex resolution)
			local surfZone = (1 - smoothstep(sumAmp * 0.8, sumAmp * 2.2, wd)) * smoothstep(0.05, 0.5, wd)
			local surf = 0
			if surfZone > 0.01 then
				-- thin breaking lines, broken up into lace
				local band = smoothstep(0.82, 0.99, sin(shorePh + wd * 0.9 + 0.6)) + smoothstep(0.9, 1.4, dy / sumAmp) * 0.5
				local lace = 0.55 + 0.45 * sin(px * 0.37 + t * 0.6) * sin(pz * 0.29 - t * 0.45)
				surf = surfZone * clamp(band, 0, 1) * lace * 0.55 * seaK
			end
			-- the swash front: a bright lacy edge where the run-up meets the sand, thin film behind it
			-- water over the drawn sand (the low beach is drawn up to 2.6 studs under its true height)
			local el = tideNow - wdS
			local kk = smoothstep(0.4, 3.0, el)
			local margin = tideNow + lift - (el + 1.5 * kk - 2.6 * (1 - kk))
			local front = 0
			if margin > -0.3 and margin < 1.2 then
				front = (1 - smoothstep(0.05, 0.6, margin)) * (0.35 + 0.5 * uprush) * (0.6 + 0.4 * sin(px * 0.53 + pz * 0.41)) * seaK
			end
			local cap = capOn * smoothstep(1.05, 1.6, dy / sumAmp) * 0.45
			local fo = clamp(max(surf, front, cap) * foamK + dwFo, 0, 1)
			cr += (FOAM.R * bodyLit - cr) * fo
			cg += (FOAM.G * bodyLit - cg) * fo
			cb += (FOAM.B * bodyLit - cb) * fo
			e:SetColor(cids[n], Color3.new(min(cr, 1), min(cg, 1), min(cb, 1)))
			if alphaOn then
				-- see-through water: opacity grows with the water's thickness over the drawn sea floor, so
				-- the shallows show the sand under them and the waterline fades out softly instead of a
				-- hard, jagged edge against the voxel beach. Foam and reflections stay opaque.
				local thick = max(margin, 0)
				local a = 1 - exp(-thick / CLARITY)
				a = max(a, fo, min(fr * 1.6, 1) * smoothstep(0, 0.6, thick), ringRim[ring])
				e:SetColorAlpha(cids[n], clamp(a, 0, 1))
			end
		end
	end
	-- QA probe (2 Hz): tide (studs), wind (m/s), longest wave (studs), step cost (ms)
	if folder and now - lastAttr > 0.5 then
		lastAttr = now
		folder:SetAttribute("Stage", "shown")
		folder:SetAttribute("StepMs", (os.clock() - tStep0) * 1000)
		folder:SetAttribute("Tide", tideNow)

		folder:SetAttribute("Wind", windNow)
		folder:SetAttribute("Downwash", if dwOn then dwS else 0)
		folder:SetAttribute("WindReal", windReal)
		folder:SetAttribute("Fetch", fetchSm)
		folder:SetAttribute("Open", openSm)
		folder:SetAttribute("Hs", seaHs)
		folder:SetAttribute("RipplesOn", rippleOn)
		folder:SetAttribute("Body", body.Id)
		folder:SetAttribute("Waves", #wv)
		folder:SetAttribute("PeakLambda", if wv[1] then wv[1].Lambda else 0)
	end
end

function M.Start(deps: { [string]: any })
	registry = deps.PlanetRegistry
	PM = deps.SphericalPlanetMath
	M.Init()
	if started then
		return
	end
	started = true
	if Wind and Wind.StartClientDriver then
		pcall(Wind.StartClientDriver, registry, PM)
	end
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep("OceanWaveStep", Enum.RenderPriority.Camera.Value + 6, function()
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		local ok, err = pcall(step)
		if not ok then
			warn("[OceanWaveRenderer] " .. tostring(err))
		end
	end)
end

function M.GetTide(): number
	return tideNow
end

function M.GetWind(): number
	return windNow
end

return M

