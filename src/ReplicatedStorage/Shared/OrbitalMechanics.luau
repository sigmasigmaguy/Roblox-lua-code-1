--!strict
-- OrbitalMechanics.luau
-- Pillar 5: Multiplayer-Safe Deterministic Keplerian Orbital Mechanics & Per-Frame State Cache.
-- Exact 6-iteration Newton-Raphson Kepler solver, 3D perifocal basis (P, Q), analytical velocities,
-- hierarchical Star -> Planet -> Moon/Station recursion, and tidal locking.

local OrbitalMechanics = {}

export type OrbitalElements = {
	ParentId: string?,            -- nil for Star, starId for Planets, planetId for Moons/Stations
	SemiMajorAxis: number,        -- a (studs)
	Eccentricity: number,         -- e in [0, 0.28]
	Inclination: number,          -- i (rad)
	LongAscNode: number,          -- Omega (rad)
	ArgPeriapsis: number,         -- omega (rad)
	MeanAnomalyEpoch: number,     -- M0 (rad)
	GravitationalParam: number,   -- mu = G*M_parent (studs^3 / s^2)
	Period: number,               -- T = 2*pi*sqrt(a^3/mu) (seconds)
	MeanMotion: number,           -- n = 2*pi/T (rad/s)
}

export type BodyKinematicState = {
	-- Double-precision inertial (star-centred) position & velocity. Vector3 is float32, so anything
	-- millions of studs away MUST use these; Position/Velocity are lossy legacy mirrors.
	PX: number, PY: number, PZ: number,
	VX: number, VY: number, VZ: number,
	RotCF: CFrame,                -- TiltCF * Angles(0, SpinAngle, 0) (pure rotation, inertial axes)
	Position: Vector3,            -- World position at time t (float32 mirror of PX/PY/PZ)
	Velocity: Vector3,            -- Analytical world orbital velocity (studs/s)
	SpinAngle: number,            -- Current axial rotation angle (rad)
	WorldCF: CFrame,              -- CFrame.new(Position) * TiltCF * CFrame.Angles(0, SpinAngle, 0)
	SpinAxisWorld: Vector3,       -- Unit spin axis in world space
	AngularSpeed: number,         -- rad/s around SpinAxisWorld
	TrueAnomaly: number,          -- nu (rad)
}

local TWO_PI = 2.0 * math.pi

-- Per-frame cache so multiple modules querying GetBodyState at the same simTime do zero redundant math
local cachedSimTime: number = -math.huge
local cachedStates: { [string]: BodyKinematicState } = {}

-- Helper to construct valid OrbitalElements with exact Kepler's Third Law Period & MeanMotion
function OrbitalMechanics.CreateElements(
	parentId: string?,
	semiMajorAxis: number,
	eccentricity: number,
	inclination: number,
	longAscNode: number,
	argPeriapsis: number,
	meanAnomalyEpoch: number,
	gravitationalParam: number
): OrbitalElements
	local a = math.max(semiMajorAxis, 0)
	local e = math.clamp(eccentricity, 0, 0.92)
	local mu = math.max(gravitationalParam, 0)
	local period = 0
	local meanMotion = 0
	if a > 0 and mu > 0 then
		period = TWO_PI * math.sqrt((a * a * a) / mu)
		meanMotion = TWO_PI / math.max(period, 1e-6)
	end
	return {
		ParentId = parentId,
		SemiMajorAxis = a,
		Eccentricity = e,
		Inclination = inclination,
		LongAscNode = longAscNode,
		ArgPeriapsis = argPeriapsis,
		MeanAnomalyEpoch = meanAnomalyEpoch % TWO_PI,
		GravitationalParam = mu,
		Period = period,
		MeanMotion = meanMotion,
	}
end

-- Exact 6-iteration Newton-Raphson solver for Kepler's Equation: M = E - e * sin(E)
function OrbitalMechanics.SolveKeplerE(M: number, e: number): number
	local mWrapped = M % TWO_PI
	if mWrapped < 0 then
		mWrapped += TWO_PI
	end
	if e <= 1e-7 then
		return mWrapped
	end

	local E = if e < 0.8 then (mWrapped + e * math.sin(mWrapped)) else math.pi
	for _ = 1, 6 do
		local sinE = math.sin(E)
		local cosE = math.cos(E)
		local f = E - e * sinE - mWrapped
		local fp = 1.0 - e * cosE
		if math.abs(fp) > 1e-9 then
			E -= f / fp
		end
	end

	E = E % TWO_PI
	if E < 0 then
		E += TWO_PI
	end
	return E
end

-- Computes exact 3D relative position, exact analytical velocity, and true anomaly in Roblox Y-up coordinates
-- (Ecliptic plane is XZ, ecliptic north is +Y, prograde motion is counter-clockwise viewed from +Y)
-- Double-precision variant: returns px,py,pz,vx,vy,vz,trueAnomaly (Roblox Y-up axes)
function OrbitalMechanics.EvaluateRelativeOrbitD(elem: OrbitalElements, dtSec: number): (number, number, number, number, number, number, number)
	local a = elem.SemiMajorAxis
	local n = elem.MeanMotion
	if a <= 0 or n == 0 then
		return 0, 0, 0, 0, 0, 0, 0
	end
	local e = elem.Eccentricity
	local E = OrbitalMechanics.SolveKeplerE(elem.MeanAnomalyEpoch + n * dtSec, e)
	local cosE = math.cos(E)
	local sinE = math.sin(E)
	local sqrt1me2 = math.sqrt(math.max(1.0 - e * e, 1e-8))
	local xOrb = a * (cosE - e)
	local yOrb = a * sqrt1me2 * sinE
	local dEdt = n / math.max(1.0 - e * cosE, 1e-6)
	local vxOrb = -a * sinE * dEdt
	local vyOrb = a * sqrt1me2 * cosE * dEdt

	local cosO = math.cos(elem.LongAscNode)
	local sinO = math.sin(elem.LongAscNode)
	local cosI = math.cos(elem.Inclination)
	local sinI = math.sin(elem.Inclination)
	local cosW = math.cos(elem.ArgPeriapsis)
	local sinW = math.sin(elem.ArgPeriapsis)
	local pxA = cosO * cosW - sinO * sinW * cosI
	local pyA = sinO * cosW + cosO * sinW * cosI
	local pzA = sinW * sinI
	local qxA = -cosO * sinW - sinO * cosW * cosI
	local qyA = -sinO * sinW + cosO * cosW * cosI
	local qzA = cosW * sinI
	-- Roblox mapping (X=x_a, Y=z_a, Z=-y_a)
	local px = pxA * xOrb + qxA * yOrb
	local py = pzA * xOrb + qzA * yOrb
	local pz = -(pyA * xOrb + qyA * yOrb)
	local vx = pxA * vxOrb + qxA * vyOrb
	local vy = pzA * vxOrb + qzA * vyOrb
	local vz = -(pyA * vxOrb + qyA * vyOrb)
	local nu = math.atan2(sqrt1me2 * sinE, cosE - e)
	if nu < 0 then
		nu += TWO_PI
	end
	return px, py, pz, vx, vy, vz, nu
end

function OrbitalMechanics.EvaluateRelativeOrbit(elem: OrbitalElements, dtSec: number): (Vector3, Vector3, number)
	local a = elem.SemiMajorAxis
	local n = elem.MeanMotion
	if a <= 0 or n == 0 then
		return Vector3.zero, Vector3.zero, 0
	end

	local e = elem.Eccentricity
	local M = elem.MeanAnomalyEpoch + n * dtSec
	local E = OrbitalMechanics.SolveKeplerE(M, e)

	local cosE = math.cos(E)
	local sinE = math.sin(E)
	local sqrt1me2 = math.sqrt(math.max(1.0 - e * e, 1e-8))

	-- Perifocal coordinates & exact analytical time derivative dE/dt = n / (1 - e*cos(E))
	local xOrb = a * (cosE - e)
	local yOrb = a * sqrt1me2 * sinE
	local dEdt = n / math.max(1.0 - e * cosE, 1e-6)
	local vxOrb = -a * sinE * dEdt
	local vyOrb = a * sqrt1me2 * cosE * dEdt

	-- 3D perifocal-to-inertial unit basis vectors (P, Q) mapped right-handedly to Roblox Y-up (X=x_a, Y=z_a, Z=-y_a)
	local cosO = math.cos(elem.LongAscNode)
	local sinO = math.sin(elem.LongAscNode)
	local cosI = math.cos(elem.Inclination)
	local sinI = math.sin(elem.Inclination)
	local cosW = math.cos(elem.ArgPeriapsis)
	local sinW = math.sin(elem.ArgPeriapsis)

	local pxA = cosO * cosW - sinO * sinW * cosI
	local pyA = sinO * cosW + cosO * sinW * cosI
	local pzA = sinW * sinI

	local qxA = -cosO * sinW - sinO * cosW * cosI
	local qyA = -sinO * sinW + cosO * cosW * cosI
	local qzA = cosW * sinI

	local pVec = Vector3.new(pxA, pzA, -pyA)
	local qVec = Vector3.new(qxA, qzA, -qyA)

	local relPos = pVec * xOrb + qVec * yOrb
	local relVel = pVec * vxOrb + qVec * vyOrb

	local trueAnomaly = math.atan2(sqrt1me2 * sinE, cosE - e)
	if trueAnomaly < 0 then
		trueAnomaly += TWO_PI
	end

	return relPos, relVel, trueAnomaly
end

function OrbitalMechanics.ClearCache()
	cachedSimTime = -math.huge
	table.clear(cachedStates)
end

-- Recursively resolves hierarchical Star -> Planet -> Moon/Station kinematic state with per-frame caching
function OrbitalMechanics.GetBodyState(body: any, allBodies: { [string]: any }, simTime: number): BodyKinematicState
	if simTime ~= cachedSimTime then
		cachedSimTime = simTime
		table.clear(cachedStates)
	end

	local id: string = body.Id
	local existing = cachedStates[id]
	if existing then
		return existing
	end

	local ppx, ppy, ppz, pvx, pvy, pvz = 0, 0, 0, 0, 0, 0
	local parentId: string? = body.ParentId
	if parentId and parentId ~= id then
		local parentBody = allBodies[parentId]
		if parentBody then
			local ps = OrbitalMechanics.GetBodyState(parentBody, allBodies, simTime)
			ppx, ppy, ppz, pvx, pvy, pvz = ps.PX, ps.PY, ps.PZ, ps.VX, ps.VY, ps.VZ
		end
	end

	local rpx, rpy, rpz, rvx, rvy, rvz, trueAnomaly = 0, 0, 0, 0, 0, 0, 0
	local orbit: OrbitalElements? = body.Orbit
	if orbit then
		rpx, rpy, rpz, rvx, rvy, rvz, trueAnomaly = OrbitalMechanics.EvaluateRelativeOrbitD(orbit, simTime)
	end
	local relPos = Vector3.new(rpx, rpy, rpz)

	local PX, PY, PZ = ppx + rpx, ppy + rpy, ppz + rpz
	local VX, VY, VZ = pvx + rvx, pvy + rvy, pvz + rvz
	local worldPos = Vector3.new(PX, PY, PZ)
	local worldVel = Vector3.new(VX, VY, VZ)

	local spinAngle = body.InitialSpin or 0
	local angularSpeed = 0
	if body.TidallyLocked and relPos.Magnitude > 1e-3 then
		-- Near side (-X) stays permanently pointed toward parent body (-relPos)
		spinAngle = math.atan2(-relPos.Z, relPos.X)
		angularSpeed = if orbit then orbit.MeanMotion else 0
	else
		local rotPeriod: number = body.RotationPeriod or 0
		if math.abs(rotPeriod) > 1e-4 then
			angularSpeed = TWO_PI / rotPeriod
			spinAngle = ((body.InitialSpin or 0) + angularSpeed * simTime) % TWO_PI
		end
	end

	local tiltCF: CFrame = body.TiltCF or CFrame.identity
	local rotCF = tiltCF * CFrame.Angles(0, spinAngle, 0)
	local worldCF = CFrame.new(worldPos) * rotCF
	local spinAxisWorld = tiltCF:VectorToWorldSpace(Vector3.yAxis).Unit

	local state: BodyKinematicState = {
		PX = PX, PY = PY, PZ = PZ,
		VX = VX, VY = VY, VZ = VZ,
		RotCF = rotCF,
		Position = worldPos,
		Velocity = worldVel,
		SpinAngle = spinAngle,
		WorldCF = worldCF,
		SpinAxisWorld = spinAxisWorld,
		AngularSpeed = angularSpeed,
		TrueAnomaly = trueAnomaly,
	}

	cachedStates[id] = state
	return state
end

-- Synchronized simulation clock driven by Roblox's monotonic server time
function OrbitalMechanics.GetSimTime(epoch: number, timeScale: number, localOffset: number?): number
	local now = workspace:GetServerTimeNow()
	return (now - epoch) * timeScale + (localOffset or 0)
end

-- Exact world velocity of a point rotating rigidly on a body's surface: v_orb + omega x r
function OrbitalMechanics.GetSurfacePointVelocity(state: BodyKinematicState, worldPos: Vector3): Vector3
	local r = worldPos - state.Position
	return state.Velocity + (state.SpinAxisWorld * state.AngularSpeed):Cross(r)
end

return OrbitalMechanics

