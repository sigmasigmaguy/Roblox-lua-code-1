--!strict
-- ScaledSpace.luau
-- Camera-relative depth compression ("scaled space") so the client can draw worlds that are
-- tens of thousands of studs wide and millions of studs away, inside Roblox's limits
-- (MeshPart axis <= 2048 studs, float32 precision, practical render distance).
--
-- Every celestial visual is drawn as a HOMOTHETIC COPY about the camera:
--     displayedPos = cam + (truePos - cam) * k,   displayedSize = trueSize * k,   0 < k <= 1
-- A homothety centred on the eye keeps every point on its own sight ray, so the image on screen is
-- EXACTLY the true image (same angular size, same shading, no cracks between pieces with different k);
-- only depth changes. k is chosen per object from its nearest distance with a monotonic mapping, so
-- depth ORDER is preserved and nothing exceeds the part size limit.
--
-- Depth bands (studs from the camera, after compression):
--   [0, TERRAIN_MAX)        terrain / ocean / clouds of the body the player is on (identity below NEAR_IDENTITY)
--   [BODY_BASE, ~BODY_MAX)  every other planet / moon / ring / atmosphere, ordered by true distance
--   STAR_DEPTH              the star (drawn by StarRenderer at an exact angular size)

local ScaledSpace = {}

ScaledSpace.NEAR_IDENTITY = 1500 -- true scale (k = 1) closer than this
ScaledSpace.TERRAIN_SOFT = 1000 -- e-folding length of the terrain band compression
ScaledSpace.TERRAIN_MAX = ScaledSpace.NEAR_IDENTITY + ScaledSpace.TERRAIN_SOFT -- 2500 asymptote
ScaledSpace.BODY_BASE = 2700
ScaledSpace.BODY_LOG = 900
ScaledSpace.BODY_LOG_REF = 20000
ScaledSpace.STAR_DEPTH = 9000
ScaledSpace.MAX_PART = 2000 -- keep a margin under the 2048 engine cap

-- Terrain band: identity near, smooth exponential approach to TERRAIN_MAX far (C1 continuous)
function ScaledSpace.TerrainDepth(d: number): number
	local d0 = ScaledSpace.NEAR_IDENTITY
	if d <= d0 then
		return d
	end
	local a = ScaledSpace.TERRAIN_SOFT
	return d0 + a * (1 - math.exp(-(d - d0) / a))
end

function ScaledSpace.TerrainK(dNear: number): number
	if dNear <= ScaledSpace.NEAR_IDENTITY then
		return 1
	end
	return ScaledSpace.TerrainDepth(dNear) / dNear
end

-- Other bodies: logarithmic band that always lies behind the terrain band
function ScaledSpace.BodyDepth(d: number): number
	return ScaledSpace.BODY_BASE + ScaledSpace.BODY_LOG * math.log(1 + math.max(d, 0) / ScaledSpace.BODY_LOG_REF)
end

-- k for a whole body (or ring / shell) whose nearest surface is dNear away and whose largest true
-- extent is trueDiameter. Returns k and whether the size clamp had to pull it in front of the band.
function ScaledSpace.BodyK(dNear: number, trueDiameter: number): (number, boolean)
	local dn = math.max(dNear, 1)
	local k = ScaledSpace.BodyDepth(dn) / dn
	if k > 1 then
		k = 1
	end
	local kMax = ScaledSpace.MAX_PART / math.max(trueDiameter, 1)
	if k > kMax then
		return kMax, true
	end
	return k, false
end

-- Applies the homothety to a true CFrame (rotation preserved)
function ScaledSpace.Place(camPos: Vector3, trueCF: CFrame, k: number): CFrame
	if k >= 0.99999 then
		return trueCF
	end
	local p = trueCF.Position
	return trueCF.Rotation + (camPos + (p - camPos) * k)
end

function ScaledSpace.PlacePoint(camPos: Vector3, p: Vector3, k: number): Vector3
	return camPos + (p - camPos) * k
end

return ScaledSpace
