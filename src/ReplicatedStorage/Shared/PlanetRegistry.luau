--!strict
-- PlanetRegistry.luau
-- Single source of truth for the live orbiting procedural solar system.
-- Maintains Star, Bodies (aliased as Planets for 100% backward compatibility), Order,
-- AsteroidBeltConfig, deterministic Keplerian stepping, and live system regeneration.

local Constants = require(script.Parent:WaitForChild("AstrophysicsConstants"))
local StarPhysics = require(script.Parent:WaitForChild("StarPhysics"))
local OrbitalMechanics = require(script.Parent:WaitForChild("OrbitalMechanics"))
local SystemGenerator = require(script.Parent:WaitForChild("SystemGenerator"))

export type StarData = StarPhysics.StarData
export type CelestialBody = SystemGenerator.CelestialBody
export type AsteroidBeltConfig = SystemGenerator.AsteroidBeltConfig

local PlanetRegistry = {}

PlanetRegistry.DeepSpace = Constants.DEEP_SPACE_PRESET
PlanetRegistry.SystemRegenerated = Instance.new("BindableEvent")

PlanetRegistry.Seed = Constants.DEFAULT_SYSTEM_SEED
PlanetRegistry.ForcedStarClass = nil :: string?
PlanetRegistry.Epoch = 0
PlanetRegistry.TimeScale = Constants.DEFAULT_ORBIT_TIME_SCALE
PlanetRegistry.LastSimTime = 0

PlanetRegistry.Bodies = {} :: { [string]: CelestialBody }
-- Backward-compatible alias so all existing & new callers see the exact same live table
PlanetRegistry.Planets = PlanetRegistry.Bodies
PlanetRegistry.Order = {} :: { string }
PlanetRegistry.Star = nil :: any
PlanetRegistry.AsteroidBeltConfig = nil :: any

-- ===========================================================================
-- FLOATING ORIGIN / REFERENCE FRAME (Phase 1 large-scale universe)
-- All orbital state is double precision & star-centred (inertial). Every Vector3/CFrame the game
-- reads (body.Center, body.WorldCF, star.Center, ...) is expressed in the CURRENT FRAME:
--   * Body frame (Rotating=true): origin = the body's centre, axes = the body's own rotating axes.
--     The planet is static in Roblox space (terrain, colliders, POIs never move); sky rotates.
--   * Free frame (Rotating=false): origin = RefBody centre + inertial offset, inertial axes,
--     co-moving with RefBody. Used in deep space; re-centred on the player every few km.
-- The server always uses the Verdant Prime body frame. Each client chooses its own frame.
-- ===========================================================================
export type FrameSpec = {
	RefId: string?, -- body id the frame follows (nil = star / barycentre)
	Rotating: boolean, -- true = body-fixed rotating axes (RefId required)
	OffX: number, OffY: number, OffZ: number, -- inertial offset of origin from RefId centre (free frame)
	Align: CFrame?, -- optional extra rotation of the frame axes (relative to body / inertial axes), so
	-- world +Y can follow the player's local up (Roblox's sun/moon lighting keys off world Y)
}

PlanetRegistry.Frame = {
	RefId = "verdant_prime",
	Rotating = true,
	OffX = 0, OffY = 0, OffZ = 0,
} :: FrameSpec
PlanetRegistry.FrameChanged = Instance.new("BindableEvent")

-- Live origin state of the current frame (inertial doubles), refreshed every StepOrbits
local frameOX, frameOY, frameOZ = 0.0, 0.0, 0.0
local frameVX, frameVY, frameVZ = 0.0, 0.0, 0.0
local frameRot: CFrame = CFrame.identity -- frame axes expressed in inertial axes
local frameRotInv: CFrame = CFrame.identity
local frameOmegaLocal: Vector3 = Vector3.zero -- angular velocity of the frame, frame axes

local function applyGeneratedSystem(gen: SystemGenerator.GeneratedSystem, simTime: number)
	OrbitalMechanics.ClearCache()

	PlanetRegistry.Seed = gen.Seed
	PlanetRegistry.ForcedStarClass = gen.ForcedStarClass
	PlanetRegistry.Star = gen.Star
	PlanetRegistry.AsteroidBeltConfig = gen.AsteroidBeltConfig

	-- Mutate Bodies & Order in-place so cached references to PlanetRegistry.Planets stay valid!
	table.clear(PlanetRegistry.Bodies)
	for id, body in pairs(gen.Bodies) do
		PlanetRegistry.Bodies[id] = body
	end

	table.clear(PlanetRegistry.Order)
	for i = 1, #gen.Order do
		PlanetRegistry.Order[i] = gen.Order[i]
	end

	PlanetRegistry.StepOrbits(simTime)
end

-- Advances every body's live Center, Velocity, WorldCF, SpinAngle & KinematicState deterministically
-- Computes the inertial origin/axes of a frame spec at simTime (does not modify the live frame)
function PlanetRegistry.EvaluateFrame(spec: FrameSpec, simTime: number): (number, number, number, number, number, number, CFrame, Vector3)
	local bodies = PlanetRegistry.Bodies
	local ref = if spec.RefId then bodies[spec.RefId] else nil
	local ox, oy, oz, vx, vy, vz = spec.OffX, spec.OffY, spec.OffZ, 0, 0, 0
	local rot, omega = CFrame.identity, Vector3.zero
	if ref then
		local s = OrbitalMechanics.GetBodyState(ref, bodies, simTime)
		vx, vy, vz = s.VX, s.VY, s.VZ
		if spec.Rotating then
			ox, oy, oz = s.PX, s.PY, s.PZ
			rot, omega = s.RotCF, Vector3.new(0, s.AngularSpeed or 0, 0)
		else
			ox, oy, oz = s.PX + spec.OffX, s.PY + spec.OffY, s.PZ + spec.OffZ
		end
	end
	local align = spec.Align
	if align then
		rot = rot * align
		omega = align:VectorToObjectSpace(omega)
	end
	return ox, oy, oz, vx, vy, vz, rot, omega
end

-- Inertial doubles -> current frame (Vector3). Use only for things that end up near the camera,
-- or accept float32 rounding (sub-stud below ~1e6 studs).
function PlanetRegistry.InertialToFrame(x: number, y: number, z: number): Vector3
	return frameRotInv:VectorToWorldSpace(Vector3.new(x - frameOX, y - frameOY, z - frameOZ))
end

-- Current frame point -> inertial doubles
function PlanetRegistry.FrameToInertial(p: Vector3): (number, number, number)
	local w = frameRot:VectorToWorldSpace(p)
	return frameOX + w.X, frameOY + w.Y, frameOZ + w.Z
end

-- Current frame velocity (of a point at p) -> inertial velocity doubles
function PlanetRegistry.FrameVelocityToInertial(p: Vector3, v: Vector3): (number, number, number)
	local vLocal = v + frameOmegaLocal:Cross(p)
	local w = frameRot:VectorToWorldSpace(vLocal)
	return frameVX + w.X, frameVY + w.Y, frameVZ + w.Z
end

function PlanetRegistry.GetFrameState(): (number, number, number, number, number, number, CFrame, Vector3)
	return frameOX, frameOY, frameOZ, frameVX, frameVY, frameVZ, frameRot, frameOmegaLocal
end

-- Switch to a new frame. Returns a transform function mapping (pos, vel) in the OLD frame to the NEW
-- frame at the current sim time, so the caller can carry its character / ship / camera across.
function PlanetRegistry.SetFrame(spec: FrameSpec): ((Vector3, Vector3?) -> (Vector3, Vector3?), CFrame)
	local simTime = PlanetRegistry.LastSimTime
	local oOX, oOY, oOZ, oVX, oVY, oVZ, oRot, oOmega = frameOX, frameOY, frameOZ, frameVX, frameVY, frameVZ, frameRot, frameOmegaLocal
	local nOX, nOY, nOZ, nVX, nVY, nVZ, nRot, nOmega = PlanetRegistry.EvaluateFrame(spec, simTime)
	local nRotInv = nRot:Inverse()

	PlanetRegistry.Frame = spec
	PlanetRegistry.StepOrbits(simTime)
	PlanetRegistry.FrameChanged:Fire(spec)

	local rotDelta = nRotInv * oRot -- maps old-frame orientations to new-frame orientations
	return function(p: Vector3, v: Vector3?): (Vector3, Vector3?)
		local w = oRot:VectorToWorldSpace(p)
		-- inertial offset from new origin, computed in doubles
		local dx = (oOX - nOX) + w.X
		local dy = (oOY - nOY) + w.Y
		local dz = (oOZ - nOZ) + w.Z
		local pNew = nRotInv:VectorToWorldSpace(Vector3.new(dx, dy, dz))
		if v == nil then
			return pNew, nil
		end
		local vw = oRot:VectorToWorldSpace(v + oOmega:Cross(p))
		local vIn = Vector3.new((oVX - nVX) + vw.X, (oVY - nVY) + vw.Y, (oVZ - nVZ) + vw.Z)
		local vNew = nRotInv:VectorToWorldSpace(vIn) - nOmega:Cross(pNew)
		return pNew, vNew
	end, rotDelta
end

function PlanetRegistry.StepOrbits(simTime: number)
	PlanetRegistry.LastSimTime = simTime
	local bodies = PlanetRegistry.Bodies
	local order = PlanetRegistry.Order

	frameOX, frameOY, frameOZ, frameVX, frameVY, frameVZ, frameRot, frameOmegaLocal =
		PlanetRegistry.EvaluateFrame(PlanetRegistry.Frame, simTime)
	frameRotInv = frameRot:Inverse()

	for i = 1, #order do
		local id = order[i]
		local body = bodies[id]
		if body then
			local state = OrbitalMechanics.GetBodyState(body, bodies, simTime)
			local center = frameRotInv:VectorToWorldSpace(Vector3.new(state.PX - frameOX, state.PY - frameOY, state.PZ - frameOZ))
			local vIn = Vector3.new(state.VX - frameVX, state.VY - frameVY, state.VZ - frameVZ)
			local vel = frameRotInv:VectorToWorldSpace(vIn) - frameOmegaLocal:Cross(center)
			local orient = frameRotInv * state.RotCF
			local worldCF = CFrame.new(center) * orient
			body.Center = center
			body.Velocity = vel
			body.WorldCF = worldCF
			body.SpinAngle = state.SpinAngle
			body.KinematicState = state
			-- Distance from the frame origin in doubles (Center.Magnitude is float32-rounded far away)
			body.FrameDistance = math.sqrt((state.PX - frameOX) ^ 2 + (state.PY - frameOY) ^ 2 + (state.PZ - frameOZ) ^ 2)

			-- Keep SpawnPosition dynamically synced for callers reading legacy body.SpawnPosition
			if body.LocalSpawnDir then
				local spawnR = (body.StarterPlateauRadius or body.Radius) + 4
				body.SpawnPosition = worldCF:PointToWorldSpace(body.LocalSpawnDir * spawnR + Vector3.new(0, 0, 22))
			elseif body.IsStation then
				body.SpawnPosition = worldCF:PointToWorldSpace(Vector3.new(0, 6, 18))
			else
				body.SpawnPosition = worldCF:PointToWorldSpace(Vector3.new(0, body.Radius + 12, 0))
			end
		end
	end

	local star = PlanetRegistry.Star
	if star then
		star.Center = frameRotInv:VectorToWorldSpace(Vector3.new(-frameOX, -frameOY, -frameOZ))
		star.FrameDistance = math.sqrt(frameOX * frameOX + frameOY * frameOY + frameOZ * frameOZ)
	end
end

function PlanetRegistry.SetOrbitClock(epoch: number, timeScale: number)
	PlanetRegistry.Epoch = epoch
	PlanetRegistry.TimeScale = timeScale
end

function PlanetRegistry.GetStar(): StarData
	return PlanetRegistry.Star
end

function PlanetRegistry.GetPlanet(id: string): any
	return PlanetRegistry.Bodies[id]
end

function PlanetRegistry.GetBody(id: string): any
	local body = PlanetRegistry.Bodies[id]
	if body then
		return body
	end
	if PlanetRegistry.Star and PlanetRegistry.Star.Id == id then
		return PlanetRegistry.Star
	end
	return nil
end

function PlanetRegistry.GetAll(): { [string]: CelestialBody }
	return PlanetRegistry.Bodies
end

-- Returns nearest planet/moon/station and signed distance above its surface
function PlanetRegistry.GetNearestPlanet(position: Vector3): (any, number)
	local nearest: any = nil
	local nearestSurfaceDist = math.huge
	for _, body in pairs(PlanetRegistry.Bodies) do
		local centerDist = (position - body.Center).Magnitude
		local surfDist = centerDist - (body.Radius or 0)
		if surfDist < nearestSurfaceDist then
			nearestSurfaceDist = surfDist
			nearest = body
		end
	end
	return nearest, nearestSurfaceDist
end

-- Returns nearest body, optionally including the Host Star
function PlanetRegistry.GetNearestBody(position: Vector3, includeStar: boolean?): (any, number)
	local nearest, nearestSurfDist = PlanetRegistry.GetNearestPlanet(position)
	if includeStar and PlanetRegistry.Star then
		local star = PlanetRegistry.Star
		local starSurfDist = (position - star.Center).Magnitude - star.RadiusStuds
		if starSurfDist < nearestSurfDist then
			return star, starSurfDist
		end
	end
	return nearest, nearestSurfDist
end

-- Cleanly regenerates the entire deterministic star system and notifies all renderers & controllers
function PlanetRegistry.RegenerateSystem(newSeed: number, forcedStarClass: string?)
	local cleanSeed = math.floor(tonumber(newSeed) or Constants.DEFAULT_SYSTEM_SEED)
	local cleanClass: string? = nil
	if type(forcedStarClass) == "string" and #forcedStarClass > 0 then
		cleanClass = string.upper(string.sub(forcedStarClass, 1, 1))
	end

	local gen = SystemGenerator.Generate(cleanSeed, cleanClass)
	local simTime = PlanetRegistry.LastSimTime
	applyGeneratedSystem(gen, simTime)
	PlanetRegistry.SystemRegenerated:Fire(cleanSeed, cleanClass)
end

-- Initialize immediately with canonical showcase seed so bodies are always live on first require
do
	local initial = SystemGenerator.Generate(Constants.DEFAULT_SYSTEM_SEED, nil)
	applyGeneratedSystem(initial, 0)
end

return PlanetRegistry

