--!strict
-- AsteroidBeltRenderer.luau
-- Deterministic Keplerian Main Asteroid Belt (360 asteroids) + Planetary Ringlet Asteroids (160 boulders).
-- Streams the closest 96 asteroids within 6,500 studs using pooled clones of 6 cratered C/S/M EditableMesh archetypes,
-- updated smoothly via workspace:BulkMoveTo with live orbital motion, 3-axis tumbling spin, and near-range collision.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local AsteroidBeltRenderer = {}

local MAIN_BELT_COUNT = 360
local RINGLET_TOTAL_COUNT = 160
local MAX_STREAMED = 120
local STREAM_RANGE = 9000
-- Main belt is a deterministic LOCAL FIELD: the belt annulus is divided into co-rotating cells
-- (rows in orbital radius, arcs in mean longitude); only the cells around the camera are generated.
-- Each row orbits at its own Keplerian mean motion, so the field drifts exactly like the real belt.
local FIELD_CELL = 1100
local FIELD_HALF_THICK = 900
local FIELD_MAX_PER_CELL = 5
local STREAM_RANGE_SQ = STREAM_RANGE * STREAM_RANGE
local COLLIDE_RANGE = 450
local PARK_CF = CFrame.new(0, -95000, 0)

type AsteroidRecord = {
	Id: number,
	ParentBodyId: string?,       -- nil = orbits Star (Main Belt); string = orbits ringed giant
	ArchetypeIndex: number,      -- 1..6 (C, C, S, S, M, M)
	Radius: number,
	SizeVec: Vector3,
	Orbit: {
		ParentId: string?,
		SemiMajorAxis: number,
		Eccentricity: number,
		Inclination: number,
		LongAscNode: number,
		ArgPeriapsis: number,
		MeanAnomalyEpoch: number,
		GravitationalParam: number,
		Period: number,
		MeanMotion: number,
	},
	-- Precomputed perifocal basis for ultra-fast Kepler evaluation
	P_Vec: Vector3,
	Q_Vec: Vector3,
	SpinAxis: Vector3,
	SpinRate: Vector3,
	SpinPhase: Vector3,
	TiltCF: CFrame,
	-- Scratch world position updated during streaming check
	LastWorldPos: Vector3,
	LastDistSq: number,
}

type PooledSlot = {
	Part: MeshPart,
	ArchetypeIndex: number,
	AssignedAsteroidId: number?,
	IsShown: boolean,
}

local planetRegistry: any = nil
local orbitalMechanics: any = nil
local meshFactory: any = nil
local refFrameController: any = nil

local beltFolder: Folder? = nil
local asteroids: { AsteroidRecord } = {}
local archetypes: { any } = {}
local poolByArchetype: { { PooledSlot } } = {}
local activeSlotByAsteroid: { [number]: PooledSlot } = {}

local isEnabled = true
local streamedCount = 0
local isInitialized = false
local regenConn: RBXScriptConnection? = nil
local lastBuiltStar: any = nil

local function safeRequire(folderName: string, modName: string): any
	local folder = ReplicatedStorage:FindFirstChild(folderName)
	if not folder then return nil end
	local mod = folder:FindFirstChild(modName)
	if not mod or not mod:IsA("ModuleScript") then return nil end
	local ok, res = pcall(require, mod)
	return if ok then res else nil
end

local function solveKeplerFast(M: number, e: number): number
	if orbitalMechanics and orbitalMechanics.SolveKeplerE then
		return orbitalMechanics.SolveKeplerE(M, e)
	end
	local mWrap = M % (math.pi * 2)
	local E = mWrap + e * math.sin(mWrap)
	for _ = 1, 4 do
		local f = E - e * math.sin(E) - mWrap
		local fp = 1 - e * math.cos(E)
		E -= f / math.max(fp, 1e-5)
	end
	return E
end

local function computePerifocalBasis(Omega: number, inc: number, omega: number): (Vector3, Vector3)
	local cO, sO = math.cos(Omega), math.sin(Omega)
	local ci, si = math.cos(inc), math.sin(inc)
	local cw, sw = math.cos(omega), math.sin(omega)

	-- Standard 3D perifocal vectors mapped cleanly to Roblox XZ orbital plane (+Y orbital north)
	local px = cO * cw - sO * sw * ci
	local pz = sO * cw + cO * sw * ci
	local py = sw * si

	local qx = -cO * sw - sO * cw * ci
	local qz = -sO * sw + cO * cw * ci
	local qy = cw * si

	return Vector3.new(px, py, pz), Vector3.new(qx, qy, qz)
end

local function evaluateAsteroidWorldPos(rec: AsteroidRecord, simTime: number): Vector3
	local orbit = rec.Orbit
	local M = orbit.MeanAnomalyEpoch + orbit.MeanMotion * simTime
	local e = orbit.Eccentricity
	local E = solveKeplerFast(M, e)
	local a = orbit.SemiMajorAxis
	local cosE = math.cos(E)
	local sinE = math.sin(E)
	local xOrb = a * (cosE - e)
	local yOrb = a * math.sqrt(math.max(0, 1 - e * e)) * sinE
	local relPos = rec.P_Vec * xOrb + rec.Q_Vec * yOrb

	-- Orbits are inertial (star at the inertial origin); convert through the live floating-origin
	-- frame in doubles so positions stay exact and correctly rotated in any frame.
	local ox, oy, oz = 0, 0, 0
	if rec.ParentBodyId and planetRegistry then
		local bodies = planetRegistry.Bodies or planetRegistry.Planets
		local parent = if bodies then bodies[rec.ParentBodyId] else nil
		if parent and parent.KinematicState then
			local ks = parent.KinematicState
			local tilt: CFrame = parent.TiltCF or rec.TiltCF
			relPos = tilt:VectorToWorldSpace(relPos)
			ox, oy, oz = ks.PX, ks.PY, ks.PZ
		end
	end
	if planetRegistry and planetRegistry.InertialToFrame then
		return planetRegistry.InertialToFrame(ox + relPos.X, oy + relPos.Y, oz + relPos.Z)
	end
	return relPos
end

-- Cheap deterministic integer hash -> [0,1)
local function hash01(a: number, b: number, c: number): number
	local h = (a * 73856093 + b * 19349663 + c * 83492791) % 2147483647
	h = (h * 48271) % 2147483647
	return h / 2147483647
end

local fieldParams = { Inner = 0, Outer = 0, Mu = 1, Seed = 1, Valid = false }
local fieldRecords: { [number]: AsteroidRecord } = {}

local function getCurrentSimTime(): number
	if refFrameController and refFrameController.GetSimTime then
		return refFrameController.GetSimTime()
	end
	local epoch = (planetRegistry and planetRegistry.Epoch) or 0
	local timeScale = (planetRegistry and planetRegistry.TimeScale) or 1.0
	if orbitalMechanics and orbitalMechanics.GetSimTime then
		return orbitalMechanics.GetSimTime(epoch, timeScale, 0)
	end
	return (workspace:GetServerTimeNow() - epoch) * timeScale
end

local function pickArchetypeIndex(rng: Random, isRinglet: boolean): number
	local r = rng:NextNumber()
	if isRinglet then
		-- Ringlet boulders lean icy/silicaceous/dark rock
		if r < 0.45 then
			return rng:NextInteger(3, 4) -- S-type rocky
		elseif r < 0.85 then
			return rng:NextInteger(1, 2) -- C-type dark
		else
			return rng:NextInteger(5, 6) -- M-type metallic
		end
	else
		-- Main belt realistic C / S / M compositional distribution (55% C, 32% S, 13% M)
		if r < 0.55 then
			return rng:NextInteger(1, 2)
		elseif r < 0.87 then
			return rng:NextInteger(3, 4)
		else
			return rng:NextInteger(5, 6)
		end
	end
end

local function ensurePoolAllocated()
	if #archetypes > 0 and #poolByArchetype == #archetypes then
		return
	end
	if not meshFactory or not beltFolder then return end

	archetypes = meshFactory.CreateAsteroidArchetypes()
	table.clear(poolByArchetype)
	table.clear(activeSlotByAsteroid)

	-- 24 pooled clones per archetype (zero runtime Clone/Destroy; hard cap of 96 shown simultaneously!)
	local perArch = 24
	for aIdx, arch in ipairs(archetypes) do
		local list: { PooledSlot } = table.create(perArch)
		for k = 1, perArch do
			local clone = arch.Template:Clone()
			clone.Name = string.format("Ast_%s%d_%d", arch.Composition, aIdx, k)
			clone.Anchored = true
			clone.CanCollide = false
			clone.CanQuery = false
			clone.CanTouch = false
			clone.CastShadow = false
			clone.Transparency = 1
			clone.CFrame = PARK_CF
			clone.Parent = beltFolder
			list[k] = {
				Part = clone,
				ArchetypeIndex = aIdx,
				AssignedAsteroidId = nil,
				IsShown = false,
			}
		end
		poolByArchetype[aIdx] = list
	end
end

local function parkAllSlots()
	local parts: { BasePart } = {}
	local cfs: { CFrame } = {}
	for _, list in ipairs(poolByArchetype) do
		for _, slot in ipairs(list) do
			if slot.IsShown or slot.AssignedAsteroidId ~= nil then
				slot.AssignedAsteroidId = nil
				slot.IsShown = false
				slot.Part.Transparency = 1
				slot.Part.CanCollide = false
				parts[#parts + 1] = slot.Part
				cfs[#cfs + 1] = PARK_CF
			end
		end
	end
	table.clear(activeSlotByAsteroid)
	streamedCount = 0
	if #parts > 0 then
		workspace:BulkMoveTo(parts, cfs, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

local function generateBeltCatalogue()
	parkAllSlots()
	table.clear(asteroids)
	if not planetRegistry then return end

	local seed = math.floor((planetRegistry.Seed or 4207) * 13 + 7919)
	local rng = Random.new(seed)

	-- 1. Main Asteroid Belt (360 deterministic Keplerian asteroids)
	local cfg = planetRegistry.AsteroidBeltConfig
	local beltInner: number = (cfg and (cfg.InnerRadius or cfg.MinRadius)) or 47000
	local beltOuter: number = (cfg and (cfg.OuterRadius or cfg.MaxRadius)) or 53500
	local beltCount: number = (cfg and cfg.Count) or MAIN_BELT_COUNT
	local ringletTotal: number = (cfg and cfg.RingletCount) or RINGLET_TOTAL_COUNT
	local muStar: number = (cfg and (cfg.MuStar or cfg.GravitationalParam)) or 3.5e5
	if not (cfg and (cfg.MuStar or cfg.GravitationalParam)) and planetRegistry.Star and planetRegistry.Star.MassSolar then
		muStar = 3.5e5 * math.clamp(planetRegistry.Star.MassSolar, 0.25, 8.0)
	end

	fieldParams.Inner = beltInner
	fieldParams.Outer = beltOuter
	fieldParams.Mu = muStar
	fieldParams.Seed = seed % 100003
	fieldParams.Valid = beltOuter > beltInner
	table.clear(fieldRecords)
	beltCount = 0 -- the main belt is generated as a local field around the camera (see streamField)

	local nextId = 1
	for i = 1, beltCount do
		-- Subtle Kirkwood resonance gap near belt center for realism
		local t = rng:NextNumber()
		if t > 0.47 and t < 0.52 then
			t = if t < 0.495 then t - 0.05 else t + 0.05
		end
		local a = beltInner + t * (beltOuter - beltInner)
		local e = rng:NextNumber(0.01, 0.13)
		local inc = rng:NextNumber(-0.14, 0.14)
		local Omega = rng:NextNumber(0, math.pi * 2)
		local omega = rng:NextNumber(0, math.pi * 2)
		local M0 = ((i / beltCount) * math.pi * 2 + rng:NextNumber(-0.15, 0.15)) % (math.pi * 2)
		local period = 2 * math.pi * math.sqrt((a * a * a) / math.max(muStar, 1))
		local meanMotion = (2 * math.pi) / math.max(period, 1)

		local pVec, qVec = computePerifocalBasis(Omega, inc, omega)
		local archIdx = pickArchetypeIndex(rng, false)
		local arch = archetypes[archIdx]
		local aspect: Vector3 = if arch then arch.AspectRatio else Vector3.one

		-- Power-law asteroid radius: mostly 12..34 studs, occasional huge 55..80 stud monoliths!
		local uSize = rng:NextNumber()
		local radius = 10 + math.pow(uSize, 2.35) * 70
		local sizeVec = Vector3.new(radius * 2 * aspect.X, radius * 2 * aspect.Y, radius * 2 * aspect.Z)

		asteroids[nextId] = {
			Id = nextId,
			ParentBodyId = nil,
			ArchetypeIndex = archIdx,
			Radius = radius,
			SizeVec = sizeVec,
			Orbit = {
				ParentId = nil,
				SemiMajorAxis = a,
				Eccentricity = e,
				Inclination = inc,
				LongAscNode = Omega,
				ArgPeriapsis = omega,
				MeanAnomalyEpoch = M0,
				GravitationalParam = muStar,
				Period = period,
				MeanMotion = meanMotion,
			},
			P_Vec = pVec,
			Q_Vec = qVec,
			SpinAxis = Vector3.new(rng:NextNumber(-1, 1), rng:NextNumber(-1, 1), rng:NextNumber(-1, 1)).Unit,
			SpinRate = Vector3.new(rng:NextNumber(-0.45, 0.45), rng:NextNumber(-0.55, 0.55), rng:NextNumber(-0.35, 0.35)),
			SpinPhase = Vector3.new(rng:NextNumber(0, 6.28), rng:NextNumber(0, 6.28), rng:NextNumber(0, 6.28)),
			TiltCF = CFrame.identity,
			LastWorldPos = Vector3.zero,
			LastDistSq = math.huge,
		}
		nextId += 1
	end

	-- 2. Planetary Ringlet Asteroids (160 boulders distributed across all ringed giants!)
	local bodies = planetRegistry.Bodies or planetRegistry.Planets
	local ringedBodies: { any } = {}
	if bodies then
		for _, body in pairs(bodies) do
			if body.HasRings and body.RingInnerRadius and body.RingOuterRadius then
				ringedBodies[#ringedBodies + 1] = body
			end
		end
	end

	if #ringedBodies > 0 then
		local perRing = math.floor(ringletTotal / #ringedBodies)
		for bIdx, body in ipairs(ringedBodies) do
			local count = if bIdx == #ringedBodies then (ringletTotal - perRing * (#ringedBodies - 1)) else perRing
			local rIn: number = body.RingInnerRadius
			local rOut: number = body.RingOuterRadius
			local muParent: number = body.MuLocal or (body.Orbit and body.Orbit.GravitationalParam and body.Orbit.GravitationalParam * 0.04) or 1.8e4
			local tiltCF: CFrame = body.TiltCF or CFrame.identity

			for i = 1, count do
				local u = rng:NextNumber()
				-- Keep Cassini gap (~0.56..0.64) sparser just like the procedural ring texture!
				if u > 0.555 and u < 0.645 then
					u = if u < 0.60 then u - 0.08 else u + 0.08
				end
				local a = rIn + math.clamp(u, 0.03, 0.97) * (rOut - rIn)
				local e = rng:NextNumber(0.002, 0.025)
				local inc = rng:NextNumber(-0.028, 0.028)
				local Omega = rng:NextNumber(0, math.pi * 2)
				local omega = rng:NextNumber(0, math.pi * 2)
				local M0 = ((i / math.max(1, count)) * math.pi * 2 + rng:NextNumber(-0.1, 0.1)) % (math.pi * 2)
				local period = 2 * math.pi * math.sqrt((a * a * a) / math.max(muParent, 1))
				local meanMotion = (2 * math.pi) / math.max(period, 1)

				local pVec, qVec = computePerifocalBasis(Omega, inc, omega)
				local archIdx = pickArchetypeIndex(rng, true)
				local arch = archetypes[archIdx]
				local aspect: Vector3 = if arch then arch.AspectRatio else Vector3.one
				local radius = 6 + math.pow(rng:NextNumber(), 2.1) * 20
				local sizeVec = Vector3.new(radius * 2 * aspect.X, radius * 2 * aspect.Y, radius * 2 * aspect.Z)

				asteroids[nextId] = {
					Id = nextId,
					ParentBodyId = body.Id,
					ArchetypeIndex = archIdx,
					Radius = radius,
					SizeVec = sizeVec,
					Orbit = {
						ParentId = body.Id,
						SemiMajorAxis = a,
						Eccentricity = e,
						Inclination = inc,
						LongAscNode = Omega,
						ArgPeriapsis = omega,
						MeanAnomalyEpoch = M0,
						GravitationalParam = muParent,
						Period = period,
						MeanMotion = meanMotion,
					},
					P_Vec = pVec,
					Q_Vec = qVec,
					SpinAxis = Vector3.new(rng:NextNumber(-1, 1), rng:NextNumber(-1, 1), rng:NextNumber(-1, 1)).Unit,
					SpinRate = Vector3.new(rng:NextNumber(-0.7, 0.7), rng:NextNumber(-0.8, 0.8), rng:NextNumber(-0.6, 0.6)),
					SpinPhase = Vector3.new(rng:NextNumber(0, 6.28), rng:NextNumber(0, 6.28), rng:NextNumber(0, 6.28)),
					TiltCF = tiltCF,
					LastWorldPos = Vector3.zero,
					LastDistSq = math.huge,
				}
				nextId += 1
			end
		end
	end
end

-- Public API (Section 6.6 of architecture_spec.md)
function AsteroidBeltRenderer.SetEnabled(enabled: boolean)
	isEnabled = enabled
	if not enabled then
		parkAllSlots()
	end
end

function AsteroidBeltRenderer.IsEnabled(): boolean
	return isEnabled
end

function AsteroidBeltRenderer.GetStats(): { TotalAsteroids: number, StreamedCount: number }
	return {
		TotalAsteroids = #asteroids,
		StreamedCount = streamedCount,
	}
end

function AsteroidBeltRenderer.RebuildForNewSystem()
	local star = if planetRegistry then planetRegistry.Star else nil
	if star ~= nil and star == lastBuiltStar and #asteroids > 0 then
		return
	end
	lastBuiltStar = star
	ensurePoolAllocated()
	generateBeltCatalogue()
end

function AsteroidBeltRenderer.Init(deps: { [string]: any }?)
	local d = deps or {}
	planetRegistry = d.PlanetRegistry or safeRequire("Shared", "PlanetRegistry")
	orbitalMechanics = d.OrbitalMechanics or safeRequire("Shared", "OrbitalMechanics")
	meshFactory = d.CelestialMeshFactory or safeRequire("Client", "CelestialMeshFactory")
	refFrameController = d.ReferenceFrameController or safeRequire("Client", "ReferenceFrameController")

	if not planetRegistry or not meshFactory then
		warn("[AsteroidBeltRenderer] Missing PlanetRegistry or CelestialMeshFactory")
		return
	end

	if not beltFolder or not beltFolder.Parent then
		local existing = workspace:FindFirstChild("ClientAsteroidBelt")
		if existing then existing:Destroy() end
		local folder = Instance.new("Folder")
		folder.Name = "ClientAsteroidBelt"
		folder.Parent = workspace
		beltFolder = folder
	end

	ensurePoolAllocated()
	lastBuiltStar = if planetRegistry then planetRegistry.Star else nil
	generateBeltCatalogue()

	if regenConn then
		regenConn:Disconnect()
		regenConn = nil
	end
	if planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated.Event then
		regenConn = planetRegistry.SystemRegenerated.Event:Connect(function()
			AsteroidBeltRenderer.RebuildForNewSystem()
		end)
	end

	if isInitialized then
		return
	end
	isInitialized = true

	local candidates: { AsteroidRecord } = {}
	local wantedSet: { [number]: boolean } = {}
	local ringReach: { [string]: number } = {}
	local ringReachN = -1
	local ringFar: { [string]: boolean } = {}

	RunService.Heartbeat:Connect(function()
		if not isEnabled or (#asteroids == 0 and not fieldParams.Valid) then
			return
		end
		local cam = workspace.CurrentCamera
		if not cam then return end
		local camPos = cam.CFrame.Position
		local simTime = getCurrentSimTime()
		local spinTime = os.clock()

		table.clear(candidates)
		local candCount = 0

		-- Main-belt local field: generate the co-rotating cells around the camera
		if fieldParams.Valid and planetRegistry.FrameToInertial then
			local cx, cy, cz = planetRegistry.FrameToInertial(camPos)
			local rc = math.sqrt(cx * cx + cz * cz)
			if rc > fieldParams.Inner - STREAM_RANGE and rc < fieldParams.Outer + STREAM_RANGE
				and math.abs(cy) < FIELD_HALF_THICK + STREAM_RANGE then
				local thetaC = math.atan2(cz, cx)
				local iaMin = math.floor(math.max(rc - STREAM_RANGE, fieldParams.Inner) / FIELD_CELL)
				local iaMax = math.floor(math.min(rc + STREAM_RANGE, fieldParams.Outer) / FIELD_CELL)
				local seedF = fieldParams.Seed
				for ia = iaMin, iaMax do
					local aRow = (ia + 0.5) * FIELD_CELL
					local nRow = math.sqrt(fieldParams.Mu / (aRow * aRow * aRow))
					local nCells = math.max(1, math.floor(2 * math.pi * aRow / FIELD_CELL))
					local dAng = 2 * math.pi / nCells
					local lamC = (thetaC - nRow * simTime) % (2 * math.pi)
					local span = math.ceil((STREAM_RANGE / aRow) / dAng)
					local j0 = math.floor(lamC / dAng)
					-- radial density: soft edges plus a Kirkwood-like gap near the belt centre
					local tRow = (aRow - fieldParams.Inner) / (fieldParams.Outer - fieldParams.Inner)
					local dens = math.clamp(math.min(tRow, 1 - tRow) * 6, 0, 1)
					if math.abs(tRow - 0.5) < 0.03 then
						dens *= 0.15
					end
					for jj = j0 - span, j0 + span do
						local j = jj % nCells
						local count = math.floor(hash01(ia, j, seedF) * (FIELD_MAX_PER_CELL + 1) * dens)
						for kIdx = 1, count do
							local id = 10000000 + (ia * 20000 + j) * 8 + kIdx
							local rec = fieldRecords[id]
							if not rec then
								local rng = Random.new(id * 7 + seedF)
								local archIdx = pickArchetypeIndex(rng, false)
								local arch = archetypes[archIdx]
								local aspect: Vector3 = if arch then arch.AspectRatio else Vector3.one
								local radius = 12 + math.pow(rng:NextNumber(), 2.4) * 170
								local aAst = aRow + rng:NextNumber(-0.5, 0.5) * FIELD_CELL
								local lam0 = (j + rng:NextNumber()) * dAng
								local yOff = (rng:NextNumber() + rng:NextNumber() - 1) * FIELD_HALF_THICK
								rec = {
									Id = id,
									ParentBodyId = nil,
									ArchetypeIndex = archIdx,
									Radius = radius,
									SizeVec = Vector3.new(radius * 2 * aspect.X, radius * 2 * aspect.Y, radius * 2 * aspect.Z),
									Orbit = {
										ParentId = nil, SemiMajorAxis = aAst, Eccentricity = 0, Inclination = 0,
										LongAscNode = 0, ArgPeriapsis = 0, MeanAnomalyEpoch = lam0,
										GravitationalParam = fieldParams.Mu, Period = 2 * math.pi / nRow, MeanMotion = nRow,
									},
									P_Vec = Vector3.xAxis,
									Q_Vec = Vector3.zAxis,
									SpinAxis = Vector3.yAxis,
									SpinRate = Vector3.new(rng:NextNumber(-0.3, 0.3), rng:NextNumber(-0.4, 0.4), rng:NextNumber(-0.25, 0.25)),
									SpinPhase = Vector3.new(rng:NextNumber(0, 6.28), rng:NextNumber(0, 6.28), rng:NextNumber(0, 6.28)),
									TiltCF = CFrame.new(0, yOff, 0),
									LastWorldPos = Vector3.zero,
									LastDistSq = math.huge,
								}
								fieldRecords[id] = rec
							end
							local r = rec :: AsteroidRecord
							local th = r.Orbit.MeanAnomalyEpoch + r.Orbit.MeanMotion * simTime
							local aA = r.Orbit.SemiMajorAxis
							local wPos = planetRegistry.InertialToFrame(aA * math.cos(th), r.TiltCF.Y, aA * math.sin(th))
							local d = wPos - camPos
							local dSq = d:Dot(d)
							if dSq <= STREAM_RANGE_SQ then
								r.LastWorldPos = wPos
								r.LastDistSq = dSq
								candCount += 1
								candidates[candCount] = r
							end
						end
					end
				end
			end
			-- keep the record cache bounded
			local cacheN = 0
			for _ in pairs(fieldRecords) do
				cacheN += 1
			end
			if cacheN > 4000 then
				for id in pairs(fieldRecords) do
					if not activeSlotByAsteroid[id] then
						fieldRecords[id] = nil
					end
				end
			end
		end

		-- Ringlet boulders (catalogue). A ring whose whole extent is out of stream range is skipped
		-- without solving each boulder's orbit (it could not produce a candidate anyway).
		if ringReachN ~= #asteroids then
			ringReachN = #asteroids
			table.clear(ringReach)
			for _, r in ipairs(asteroids) do
				if r.ParentBodyId then
					local o = r.Orbit
					local reach = o.SemiMajorAxis * (1 + o.Eccentricity) + r.Radius * 2
					ringReach[r.ParentBodyId] = math.max(ringReach[r.ParentBodyId] or 0, reach)
				end
			end
		end
		table.clear(ringFar)
		local bodiesTbl = planetRegistry and (planetRegistry.Bodies or planetRegistry.Planets)
		if bodiesTbl then
			for pid, reach in pairs(ringReach) do
				local pb = bodiesTbl[pid]
				if pb and typeof(pb.Center) == "Vector3" and (pb.Center - camPos).Magnitude > reach + STREAM_RANGE * 1.25 then
					ringFar[pid] = true
				end
			end
		end
		for i = 1, #asteroids do
			local rec = asteroids[i]
			if rec.ParentBodyId and ringFar[rec.ParentBodyId] then
				continue
			end
			local wPos = evaluateAsteroidWorldPos(rec, simTime)
			local dx = wPos.X - camPos.X
			local dy = wPos.Y - camPos.Y
			local dz = wPos.Z - camPos.Z
			local dSq = dx * dx + dy * dy + dz * dz
			if dSq <= STREAM_RANGE_SQ then
				rec.LastWorldPos = wPos
				rec.LastDistSq = dSq
				candCount += 1
				candidates[candCount] = rec
			end
		end

		if candCount > MAX_STREAMED then
			table.sort(candidates, function(a, b)
				return a.LastDistSq < b.LastDistSq
			end)
			candCount = MAX_STREAMED
		end

		table.clear(wantedSet)
		for i = 1, candCount do
			wantedSet[candidates[i].Id] = true
		end

		local moveParts: { BasePart } = {}
		local moveCFs: { CFrame } = {}
		local moveN = 0

		-- 1. Release slots whose asteroids moved out of the closest 96
		for astId, slot in pairs(activeSlotByAsteroid) do
			if not wantedSet[astId] then
				slot.AssignedAsteroidId = nil
				slot.IsShown = false
				slot.Part.Transparency = 1
				slot.Part.CanCollide = false
				activeSlotByAsteroid[astId] = nil
				moveN += 1
				moveParts[moveN] = slot.Part
				moveCFs[moveN] = PARK_CF
			end
		end

		-- 2. Acquire/update slots for closest <= 96 asteroids
		local activeCount = 0
		for i = 1, candCount do
			local rec = candidates[i]
			local slot = activeSlotByAsteroid[rec.Id]
			if not slot then
				local archPool = poolByArchetype[rec.ArchetypeIndex]
				if archPool then
					for _, candidateSlot in ipairs(archPool) do
						if candidateSlot.AssignedAsteroidId == nil then
							slot = candidateSlot
							break
						end
					end
				end
				if slot then
					slot.AssignedAsteroidId = rec.Id
					slot.IsShown = true
					slot.Part.Size = rec.SizeVec
					slot.Part.Transparency = 0
					activeSlotByAsteroid[rec.Id] = slot
				end
			end

			if slot then
				activeCount += 1
				local dist = math.sqrt(rec.LastDistSq)
				local shouldCollide = dist < COLLIDE_RANGE
				if slot.Part.CanCollide ~= shouldCollide then
					slot.Part.CanCollide = shouldCollide
				end
				local rx = rec.SpinPhase.X + spinTime * rec.SpinRate.X
				local ry = rec.SpinPhase.Y + spinTime * rec.SpinRate.Y
				local rz = rec.SpinPhase.Z + spinTime * rec.SpinRate.Z
				local cf = CFrame.new(rec.LastWorldPos) * CFrame.Angles(rx, ry, rz)
				moveN += 1
				moveParts[moveN] = slot.Part
				moveCFs[moveN] = cf
			end
		end

		streamedCount = activeCount
		if moveN > 0 then
			workspace:BulkMoveTo(moveParts, moveCFs, Enum.BulkMoveMode.FireCFrameChanged)
		end
	end)
end

return AsteroidBeltRenderer

