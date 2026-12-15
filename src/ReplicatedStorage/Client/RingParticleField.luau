--!strict
-- RingParticleField.luau
-- Close to a planet's rings, the flat ring texture is backed by real ring particles around the
-- camera: ice chunks (or dark rock for rocky rings) whose number follows the ring's optical depth
-- from RingPhysics (so gaps really are empty), whose sizes follow n(s) ~ s^-3 up to the ring
-- system's largest boulders, scattered through the ring's thin vertical layer.
-- Deterministic per polar cell of the ring plane, so the same particles are always in the same
-- place. Parts are pooled; cells that stay in range keep their parts.

local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local RingParticleField = {}

local CELL = 32 -- studs, radial and along the orbit
local RANGE = 210 -- particles drawn within this distance (in the ring plane)
local ACTIVATE_H = 2600 -- camera within this height of the ring plane (particles appear below ~300)
local POOL = 2200
local PER_TAU = 11 -- particles per cell per unit optical depth
local MAX_PER_CELL = 26
local COLLIDE_SIZE = 3
local PARK_CF = CFrame.new(0, -98000, 0)

type Slot = { Part: Part, Local: CFrame }

local registry: any = nil
local ringPhys: any = nil
local folder: Folder? = nil
local pool: { Slot } = {}
local free: { number } = {}
local cells: { [string]: { number } } = {}
local activeBodyId: string? = nil
local lastLocal: Vector3? = nil
local enabled = true
local stats = { Cells = 0, Parts = 0, Body = "" }

local function hash(a: number, b: number, c: number): number
	local h = math.sin(a * 127.1 + b * 311.7 + c * 74.7) * 43758.5453
	return h - math.floor(h)
end

local function ringFrame(body: any): CFrame?
	local wcf = body.WorldCF
	if typeof(wcf) ~= "CFrame" then
		return nil
	end
	local ks = body.KinematicState
	local base = if ks and typeof(ks.RotCF) == "CFrame" then wcf * ks.RotCF:Inverse() else wcf
	return base * (body.RingTiltCF or CFrame.identity)
end

local function releaseCell(key: string)
	local list = cells[key]
	if not list then
		return
	end
	for _, i in ipairs(list) do
		local s = pool[i]
		-- perf: idle particles leave the DataModel so the renderer never sees them
		s.Part.Parent = nil
		table.insert(free, i)
	end
	cells[key] = nil
end

local function releaseAll()
	for key in pairs(cells) do
		releaseCell(key)
	end
	activeBodyId = nil
	lastLocal = nil
	stats.Cells, stats.Parts, stats.Body = 0, 0, ""
end

-- Fill one polar cell (ir = radial index, ia = index along the orbit, nA = cells around)
local function buildCell(prof: any, seed: number, ir: number, ia: number, nA: number): { number }
	local list: { number } = {}
	local r0 = ir * CELL
	local rMid = r0 + CELL * 0.5
	local tau = ringPhys.TauAt(prof, rMid)
	if tau <= 0.003 then
		return list
	end
	local want = tau * PER_TAU
	local n = math.min(math.floor(want + hash(ir, ia, seed)), MAX_PER_CELL)
	local dA = 2 * math.pi / nA
	for k = 1, n do
		local idx = table.remove(free)
		if not idx then
			break
		end
		local h1, h2, h3 = hash(ir + k * 0.37, ia, seed), hash(ia - k * 0.61, ir, seed + 1), hash(k, ir * 0.13 + ia, seed + 2)
		local h4, h5, h6 = hash(ir, ia + k * 1.7, seed + 3), hash(ia, k * 2.3, seed + 4 + ir), hash(k * 3.1, ia - ir, seed + 5)
		local r = r0 + h1 * CELL
		-- particles thin out where the local optical depth drops (gap edges)
		if ringPhys.TauAt(prof, r) < 0.003 then
			table.insert(free, idx)
			continue
		end
		local ang = (ia + h2) * dA
		local s = ringPhys.SampleSize(prof, h3)
		-- vertical: roughly gaussian; the largest bodies settle nearest the mid-plane
		local y = ((h4 + h5) - 1) * prof.HalfThick * math.clamp(2.2 - s / prof.SMax * 1.6, 0.4, 2.2) * 0.35
		local slot = pool[idx]
		local p = slot.Part
		local squash = 0.6 + h6 * 0.4
		if prof.Icy then
			p.Shape = Enum.PartType.Ball
			p.Size = Vector3.new(s * (0.9 + h5 * 0.3), s * squash, s * (0.85 + h4 * 0.3))
			p.Material = if s > 2.5 then Enum.Material.Glacier else Enum.Material.Snow
			local c = ringPhys.TintAt(prof, r)
			local v = 0.82 + h6 * 0.3
			p.Color = Color3.new(math.min(c.R * v, 1), math.min(c.G * v, 1), math.min(c.B * v, 1))
		else
			p.Shape = if h6 > 0.5 then Enum.PartType.Block else Enum.PartType.Ball
			p.Size = Vector3.new(s * (0.8 + h5 * 0.4), s * squash, s * (0.7 + h4 * 0.5))
			p.Material = Enum.Material.Rock
			local c = ringPhys.TintAt(prof, r)
			p.Color = Color3.new(c.R * 0.55, c.G * 0.52, c.B * 0.5)
		end
		p.CanCollide = s >= COLLIDE_SIZE
		p.CastShadow = s >= 4 -- perf: only the big bodies cast visible shadows
		p.Parent = folder
		slot.Local = CFrame.new(r * math.cos(ang), y, r * math.sin(ang))
			* CFrame.Angles(h1 * 6.28, h2 * 6.28, h3 * 6.28)
		table.insert(list, idx)
	end
	return list
end

local partsBuf: { BasePart } = {}
local cfBuf: { CFrame } = {}

local function step()
	if not enabled or not registry or not ringPhys then
		return
	end
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local camPos = cam.CFrame.Position

	-- the ringed body whose ring layer the camera is in
	local best: any, bestCF: CFrame?, bestLocal: Vector3? = nil, nil, nil
	for _, b in pairs(registry.Bodies or {}) do
		if b.HasRings and b.RingOuterRadius then
			local rf = ringFrame(b)
			if rf then
				local lp = rf:PointToObjectSpace(camPos)
				local r = math.sqrt(lp.X * lp.X + lp.Z * lp.Z)
				if math.abs(lp.Y) < ACTIVATE_H and r > (b.RingInnerRadius or 0) - RANGE and r < b.RingOuterRadius + RANGE then
					best, bestCF, bestLocal = b, rf, lp
					break
				end
			end
		end
	end
	if not best or not bestCF or not bestLocal then
		if activeBodyId then
			releaseAll()
		end
		if workspace:GetAttribute("RingFieldBody") ~= nil then
			workspace:SetAttribute("RingFieldBody", nil)
		end
		return
	end
	-- tells the ring disc renderer to fade the flat disc out while we are inside the ring layer
	-- (seen from within, the scaled disc turned into a ceiling over the camera)
	if workspace:GetAttribute("RingFieldBody") ~= best.Id then
		workspace:SetAttribute("RingFieldBody", best.Id)
	end
	local hAbs = math.floor(math.abs(bestLocal.Y))
	if workspace:GetAttribute("RingFieldH") ~= hAbs then
		workspace:SetAttribute("RingFieldH", hAbs)
	end
	local prof = ringPhys.Get(best, registry.Bodies)
	if not prof then
		return
	end
	if activeBodyId ~= best.Id then
		releaseAll()
		activeBodyId = best.Id
	end

	-- refresh the cell set when the camera has moved a fair part of a cell
	if not lastLocal or (bestLocal - lastLocal).Magnitude > CELL * 0.4 then
		lastLocal = bestLocal
		local seed = (best.Seed or 77) * 0.71
		local r = math.sqrt(bestLocal.X * bestLocal.X + bestLocal.Z * bestLocal.Z)
		local theta = math.atan2(bestLocal.Z, bestLocal.X)
		local reach = math.sqrt(math.max(RANGE * RANGE - bestLocal.Y * bestLocal.Y, 0))
		local wanted: { [string]: { number } } = {}
		if reach > 0 then
			local ir0 = math.floor((r - reach) / CELL)
			local ir1 = math.floor((r + reach) / CELL)
			for ir = math.max(ir0, 0), ir1 do
				local rc = (ir + 0.5) * CELL
				if rc > prof.Inner - CELL and rc < prof.Outer + CELL then
					local nA = math.max(math.floor(2 * math.pi * rc / CELL), 8)
					local dr = math.abs(rc - r)
					local halfArc = math.sqrt(math.max(reach * reach - dr * dr, 0))
					local span = math.ceil(halfArc / CELL) + 1
					local iaC = math.floor((theta % (2 * math.pi)) / (2 * math.pi) * nA)
					for d = -span, span do
						local ia = (iaC + d) % nA
						local key = ir .. ":" .. ia
						wanted[key] = { ir, ia, nA }
					end
				end
			end
		end
		for key in pairs(cells) do
			if not wanted[key] then
				releaseCell(key)
			end
		end
		local nCells, nParts = 0, 0
		for key, w in pairs(wanted) do
			if not cells[key] then
				cells[key] = buildCell(prof, seed, w[1], w[2], w[3])
			end
			nCells += 1
			nParts += #cells[key]
		end
		stats.Cells, stats.Parts, stats.Body = nCells, nParts, tostring(best.Id)
	end

	-- move every live particle with the ring frame (the planet moves and the world re-centres)
	table.clear(partsBuf)
	table.clear(cfBuf)
	for _, list in pairs(cells) do
		for _, i in ipairs(list) do
			local s = pool[i]
			partsBuf[#partsBuf + 1] = s.Part
			cfBuf[#cfBuf + 1] = bestCF * s.Local
		end
	end
	if #partsBuf > 0 then
		workspace:BulkMoveTo(partsBuf, cfBuf, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

function RingParticleField.SetEnabled(on: boolean)
	enabled = on
	if not on then
		releaseAll()
	end
end

function RingParticleField.GetStats(): { Cells: number, Parts: number, Body: string }
	return stats
end

function RingParticleField.RebuildForNewSystem()
	releaseAll()
end

function RingParticleField.Init(deps: { [string]: any }?)
	local d = deps or {}
	registry = d.PlanetRegistry or require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("PlanetRegistry") :: ModuleScript)
	ringPhys = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("RingPhysics") :: ModuleScript)
	if folder then
		return
	end
	local old = workspace:FindFirstChild("ClientRingParticles")
	if old then
		old:Destroy()
	end
	local f = Instance.new("Folder")
	f.Name = "ClientRingParticles"
	for i = 1, POOL do
		local p = Instance.new("Part")
		p.Name = "RingParticle"
		p.Anchored = true
		p.CanCollide = false
		p.CanTouch = false
		p.CanQuery = false
		p.TopSurface = Enum.SurfaceType.Smooth
		p.BottomSurface = Enum.SurfaceType.Smooth
		p.CFrame = PARK_CF
		-- perf: pool stays unparented until a cell uses the part
		pool[i] = { Part = p, Local = CFrame.identity }
		free[i] = i
	end
	f.Parent = workspace
	folder = f
	if registry.SystemRegenerated and registry.SystemRegenerated.Event then
		registry.SystemRegenerated.Event:Connect(releaseAll)
	end
	RunService:BindToRenderStep("RingParticleField", Enum.RenderPriority.Camera.Value + 4, step)
	-- QA hook
	local bf = Instance.new("BindableFunction")
	bf.Name = "RingQA"
	bf.OnInvoke = function(cmd: string?, id: string?)
		if cmd == "frame" and id then
			local b = registry.Bodies[id]
			return b and ringFrame(b)
		end
		return stats
	end
	bf.Parent = f
end

return RingParticleField

