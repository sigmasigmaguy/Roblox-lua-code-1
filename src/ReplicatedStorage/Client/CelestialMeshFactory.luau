--!strict
-- CelestialMeshFactory.luau
-- High-Resolution EditableMesh & EditableImage Celestial Factory with Zero-Budget-Leak FixedSize Baking!
-- Key Roblox Engine Architecture:
--   * Single-probe EditableMesh/EditableImage capability check at load (zero console spam!)
--   * Static meshes bake via CreateEditableMeshAsync(Content.fromObject(em), { FixedSize = true }),
--     immediately destroying ONLY the temporary dynamic `em` while retaining `fixed` in `keptSharedFixedMeshes`
--     or `keptSystemFixedMeshes` (Content.fromObject(fixed) holds a live ref; destroying `fixed` would wipe geometry!).
--   * ReleaseSystemMeshes() cleanly destroys per-system planet/moon/ring fixed meshes & albedo images on SystemRegenerated!
--   * Every planet & moon globe carries seamless equirectangular UVs + a crisp procedural EditableImage Albedo Map
--     (256x128 for planets, 128x64 for moons) on top of real 3D displaced silhouette relief!

local AssetService = game:GetService("AssetService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local CelestialMeshFactory = {}

local MAX_PART_AXIS = 1996

-- Single-probe capability gate (never spams warnings if APIs are disabled in Security settings)
local USE_EDITABLE_MESH = false
local USE_EDITABLE_IMAGE = false
do
	local okM, em = pcall(function()
		return AssetService:CreateEditableMesh()
	end)
	if okM and em then
		USE_EDITABLE_MESH = true
		pcall(function()
			em:Destroy()
		end)
	end

	local okI, ei = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(4, 4) })
	end)
	if okI and ei then
		USE_EDITABLE_IMAGE = true
		pcall(function()
			ei:Destroy()
		end)
	end
end

export type PlanetGlobeBundle = {
	Parts: { BasePart },
	LocalCFs: { CFrame },
	OceanParts: { BasePart },
	OceanLocalCFs: { CFrame },
	OceanPart: BasePart?,
	DisplacedEMs: { EditableMesh },
	TextureImages: { EditableImage },
}

export type SharedAtmoBundle = {
	UnitSphereMP: MeshPart?,
	NorthOctantMPs: { MeshPart },
	SouthOctantMPs: { MeshPart },
}

export type AsteroidArchetype = {
	Index: number,
	Composition: string, -- "C" | "S" | "M"
	Material: Enum.Material,
	BaseColor: Color3,
	Reflectance: number,
	Template: MeshPart,
	AspectRatio: Vector3,
}

export type RingDiscBundle = {
	Parts: { BasePart },
	LocalCFs: { CFrame },
	TextureImage: EditableImage?,
	RingEMs: { EditableMesh },
}

local sharedUnitSphereMP: MeshPart? = nil
local sharedNorthOctantMPs: { MeshPart } = {}
local sharedSouthOctantMPs: { MeshPart } = {}
local cachedAsteroidArchetypes: { AsteroidArchetype }? = nil

-- Retain FixedSize=true EditableMeshes & EditableImages alive while referenced by Content.fromObject(...)!
local keptSharedFixedMeshes: { EditableMesh } = {}
local keptSystemFixedMeshes: { EditableMesh } = {}
local keptSystemImages: { EditableImage } = {}

local function safeRequireShared(name: string): any
	local shared = ReplicatedStorage:FindFirstChild("Shared")
	if not shared then return nil end
	local mod = shared:FindFirstChild(name)
	if not mod or not mod:IsA("ModuleScript") then return nil end
	local ok, res = pcall(require, mod)
	return if ok then res else nil
end

local function clamp01(x: number): number
	return if x < 0 then 0 elseif x > 1 then 1 else x
end

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp01((x - e0) / (e1 - e0))
	return t * t * (3 - 2 * t)
end

function CelestialMeshFactory.UseEditableMesh(): boolean
	return USE_EDITABLE_MESH
end

function CelestialMeshFactory.UseEditableImage(): boolean
	return USE_EDITABLE_IMAGE
end

function CelestialMeshFactory.GetLiveEMCount(): number
	return #keptSharedFixedMeshes + #keptSystemFixedMeshes
end

function CelestialMeshFactory.GetBakedStaticCount(): number
	return #keptSharedFixedMeshes + #keptSystemFixedMeshes
end

-- Release ONLY per-system planet/moon/ring FixedSize meshes & albedo EditableImages on SystemRegenerated!
-- Shared unit-sphere, octant shells, and 6 asteroid archetypes stay alive forever.
function CelestialMeshFactory.ReleaseSystemMeshes()
	for _, em in ipairs(keptSystemFixedMeshes) do
		pcall(function()
			em:Destroy()
		end)
	end
	table.clear(keptSystemFixedMeshes)

	for _, ei in ipairs(keptSystemImages) do
		pcall(function()
			ei:Destroy()
		end)
	end
	table.clear(keptSystemImages)
end

function CelestialMeshFactory.ReleaseDisplacedEMs(ems: { EditableMesh }?)
	if not ems then return end
	for _, em in ipairs(ems) do
		pcall(function()
			em:Destroy()
		end)
	end
	table.clear(ems)
end

function CelestialMeshFactory.CreateEditableMeshSafe(): EditableMesh?
	if not USE_EDITABLE_MESH then
		return nil
	end
	local ok, em = pcall(function()
		return AssetService:CreateEditableMesh()
	end)
	return if ok and em then em else nil
end

function CelestialMeshFactory.CreateEditableImageSafe(width: number, height: number): EditableImage?
	if not USE_EDITABLE_IMAGE then
		return nil
	end
	local ok, ei = pcall(function()
		return AssetService:CreateEditableImage({
			Size = Vector2.new(width, height),
		})
	end)
	return if ok and ei then ei else nil
end

-- Confirmed zero-dynamic-budget static mesh baking:
-- Convert dynamic `em` -> compact `fixed` (FixedSize=true), destroy ONLY temporary `em`,
-- create MeshPart from `fixed`, and retain `fixed` in keptSharedFixedMeshes or keptSystemFixedMeshes!
function CelestialMeshFactory.BakeStaticEditableMesh(em: EditableMesh, name: string?, isSystemScoped: boolean?): MeshPart?
	local fixed: EditableMesh? = nil
	local okFix, fixRes = pcall(function()
		return AssetService:CreateEditableMeshAsync(Content.fromObject(em), { FixedSize = true })
	end)
	if okFix and fixRes then
		fixed = fixRes
		-- Immediately free the temporary dynamic EditableMesh!
		pcall(function()
			em:Destroy()
		end)
	end

	local keepObj: EditableMesh = fixed or em
	local okMP, mp = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(keepObj))
	end)

	if okMP and mp then
		if isSystemScoped then
			keptSystemFixedMeshes[#keptSystemFixedMeshes + 1] = keepObj
		else
			keptSharedFixedMeshes[#keptSharedFixedMeshes + 1] = keepObj
		end
		if name then
			mp.Name = name
		end
		mp.Anchored = true
		mp.CanCollide = false
		mp.CanQuery = false
		mp.CanTouch = false
		mp.CastShadow = false
		mp.Color = Color3.new(1, 1, 1)
		mp.Material = Enum.Material.SmoothPlastic
		pcall(function()
			mp.TextureContent = Content.none
		end)
		return mp
	end

	-- Only destroy on failure
	pcall(function()
		keepObj:Destroy()
	end)
	return nil
end

function CelestialMeshFactory.CreateMeshPartFromEMSafe(em: EditableMesh): MeshPart?
	if not USE_EDITABLE_MESH then
		return nil
	end
	local ok, mp = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(em))
	end)
	if ok and mp then
		mp.Anchored = true
		mp.CanCollide = false
		mp.CanQuery = false
		mp.CanTouch = false
		mp.CastShadow = false
		mp.Color = Color3.new(1, 1, 1)
		mp.Material = Enum.Material.SmoothPlastic
		pcall(function()
			mp.TextureContent = Content.none
		end)
		return mp
	end
	return nil
end

local function createFallbackSpherePart(name: string, diam: number, color: Color3, material: Enum.Material): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Shape = Enum.PartType.Ball
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	local d = math.clamp(diam, 1, MAX_PART_AXIS)
	p.Size = Vector3.new(d, d, d)
	p.Color = color
	p.Material = material
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	return p
end

-- Build a high-res shared baked smooth UV-mapped unit sphere inside [-1, 1]^3
local function buildBakedUnitSphere(lonSegs: number, latSegs: number): MeshPart?
	local em = CelestialMeshFactory.CreateEditableMeshSafe()
	if not em then return nil end

	local ok = pcall(function()
		local vIds: { { number } } = table.create(latSegs + 1)
		local nIds: { { number } } = table.create(latSegs + 1)
		local uvIds: { { number } } = table.create(latSegs + 1)
		local cIds: { { number } } = table.create(latSegs + 1)

		for ilat = 0, latSegs do
			local vr = table.create(lonSegs + 1)
			local nr = table.create(lonSegs + 1)
			local uvr = table.create(lonSegs + 1)
			local cr = table.create(lonSegs + 1)

			local vFrac = ilat / latSegs
			local theta = vFrac * math.pi
			local sinT = math.sin(theta)
			local cosT = math.cos(theta)

			for ilon = 0, lonSegs do
				local uFrac = ilon / lonSegs
				local phi = uFrac * math.pi * 2
				local x = sinT * math.cos(phi)
				local y = cosT
				local z = sinT * math.sin(phi)
				local pos = Vector3.new(x, y, z)
				local norm = if pos.Magnitude > 1e-4 then pos.Unit else Vector3.yAxis

				vr[ilon + 1] = em:AddVertex(pos)
				nr[ilon + 1] = em:AddNormal(norm)
				uvr[ilon + 1] = em:AddUV(Vector2.new(uFrac, vFrac))
				cr[ilon + 1] = em:AddColor(Color3.new(1, 1, 1), 1.0)
			end
			vIds[ilat + 1], nIds[ilat + 1], uvIds[ilat + 1], cIds[ilat + 1] = vr, nr, uvr, cr
		end

		for ilat = 1, latSegs do
			for ilon = 1, lonSegs do
				local v00, v10, v01, v11 = vIds[ilat][ilon], vIds[ilat][ilon + 1], vIds[ilat + 1][ilon], vIds[ilat + 1][ilon + 1]
				local n00, n10, n01, n11 = nIds[ilat][ilon], nIds[ilat][ilon + 1], nIds[ilat + 1][ilon], nIds[ilat + 1][ilon + 1]
				local uv00, uv10, uv01, uv11 = uvIds[ilat][ilon], uvIds[ilat][ilon + 1], uvIds[ilat + 1][ilon], uvIds[ilat + 1][ilon + 1]
				local c00, c10, c01, c11 = cIds[ilat][ilon], cIds[ilat][ilon + 1], cIds[ilat + 1][ilon], cIds[ilat + 1][ilon + 1]

				if ilat > 1 then
					local f1 = em:AddTriangle(v00, v10, v01)
					em:SetFaceNormals(f1, { n00, n10, n01 })
					em:SetFaceUVs(f1, { uv00, uv10, uv01 })
					em:SetFaceColors(f1, { c00, c10, c01 })
				end
				if ilat < latSegs then
					local f2 = em:AddTriangle(v10, v11, v01)
					em:SetFaceNormals(f2, { n10, n11, n01 })
					em:SetFaceUVs(f2, { uv10, uv11, uv01 })
					em:SetFaceColors(f2, { c10, c11, c01 })
				end
			end
		end
	end)

	if not ok then
		pcall(function() em:Destroy() end)
		return nil
	end

	return CelestialMeshFactory.BakeStaticEditableMesh(em, "SharedUnitSphere", false)
end

-- Build 1 shared baked spherical octant with strict non-wrapping UVs for quadrant `quad` (0..3)
local function buildBakedUnitOctant(isNorth: boolean, quad: number, segs: number): MeshPart?
	local em = CelestialMeshFactory.CreateEditableMeshSafe()
	if not em then return nil end

	local theta0 = if isNorth then 0 else math.pi * 0.5
	local theta1 = if isNorth then math.pi * 0.5 else math.pi
	local phi0 = quad * (math.pi * 0.5)
	local phi1 = (quad + 1) * (math.pi * 0.5)
	local u0 = quad * 0.25
	local u1 = (quad + 1) * 0.25
	local v0 = if isNorth then 0.0 else 0.5
	local v1 = if isNorth then 0.5 else 1.0

	local minP = Vector3.new(math.huge, math.huge, math.huge)
	local maxP = Vector3.new(-math.huge, -math.huge, -math.huge)
	local posGrid: { { Vector3 } } = table.create(segs + 1)
	for ilat = 0, segs do
		local pr = table.create(segs + 1)
		local theta = theta0 + (ilat / segs) * (theta1 - theta0)
		local sinT, cosT = math.sin(theta), math.cos(theta)
		for ilon = 0, segs do
			local phi = if ilon == 0 then phi0 elseif ilon == segs then phi1 else (phi0 + (ilon / segs) * (phi1 - phi0))
			local p = Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi))
			pr[ilon + 1] = p
			minP = minP:Min(p)
			maxP = maxP:Max(p)
		end
		posGrid[ilat + 1] = pr
	end

	local center = (minP + maxP) * 0.5

	local ok = pcall(function()
		local vIds: { { number } } = table.create(segs + 1)
		local nIds: { { number } } = table.create(segs + 1)
		local uvIds: { { number } } = table.create(segs + 1)
		local cIds: { { number } } = table.create(segs + 1)

		for ilat = 0, segs do
			local vr, nr, uvr, cr = table.create(segs + 1), table.create(segs + 1), table.create(segs + 1), table.create(segs + 1)
			local vGlob = v0 + (ilat / segs) * (v1 - v0)
			for ilon = 0, segs do
				local uGlob = u0 + (ilon / segs) * (u1 - u0)
				local p = posGrid[ilat + 1][ilon + 1]
				local norm = if p.Magnitude > 1e-4 then p.Unit else (if isNorth then Vector3.yAxis else -Vector3.yAxis)
				vr[ilon + 1] = em:AddVertex(p - center)
				nr[ilon + 1] = em:AddNormal(norm)
				uvr[ilon + 1] = em:AddUV(Vector2.new(uGlob, vGlob))
				cr[ilon + 1] = em:AddColor(Color3.new(1, 1, 1), 1.0)
			end
			vIds[ilat + 1], nIds[ilat + 1], uvIds[ilat + 1], cIds[ilat + 1] = vr, nr, uvr, cr
		end

		for ilat = 1, segs do
			for ilon = 1, segs do
				local v00, v10, v01, v11 = vIds[ilat][ilon], vIds[ilat][ilon + 1], vIds[ilat + 1][ilon], vIds[ilat + 1][ilon + 1]
				local n00, n10, n01, n11 = nIds[ilat][ilon], nIds[ilat][ilon + 1], nIds[ilat + 1][ilon], nIds[ilat + 1][ilon + 1]
				local uv00, uv10, uv01, uv11 = uvIds[ilat][ilon], uvIds[ilat][ilon + 1], uvIds[ilat + 1][ilon], uvIds[ilat + 1][ilon + 1]
				local c00, c10, c01, c11 = cIds[ilat][ilon], cIds[ilat][ilon + 1], cIds[ilat + 1][ilon], cIds[ilat + 1][ilon + 1]

				local skip1 = isNorth and (ilat == 1)
				local skip2 = (not isNorth) and (ilat == segs)
				if not skip1 then
					local f1 = em:AddTriangle(v00, v10, v01)
					em:SetFaceNormals(f1, { n00, n10, n01 })
					em:SetFaceUVs(f1, { uv00, uv10, uv01 })
					em:SetFaceColors(f1, { c00, c10, c01 })
				end
				if not skip2 then
					local f2 = em:AddTriangle(v10, v11, v01)
					em:SetFaceNormals(f2, { n10, n11, n01 })
					em:SetFaceUVs(f2, { uv10, uv11, uv01 })
					em:SetFaceColors(f2, { c10, c11, c01 })
				end
			end
		end
	end)

	if not ok then
		pcall(function() em:Destroy() end)
		return nil
	end

	local mp = CelestialMeshFactory.BakeStaticEditableMesh(
		em,
		string.format("SharedOctant_%s%d", if isNorth then "N" else "S", quad + 1),
		false
	)
	if mp then
		mp:SetAttribute("UnitCenter", center)
	end
	return mp
end

function CelestialMeshFactory.CreateSharedAtmosphereMeshes(): SharedAtmoBundle
	if not sharedUnitSphereMP and USE_EDITABLE_MESH then
		sharedUnitSphereMP = buildBakedUnitSphere(44, 26)
	end
	if #sharedNorthOctantMPs == 0 and USE_EDITABLE_MESH then
		for quad = 0, 3 do
			local nmp = buildBakedUnitOctant(true, quad, 14)
			local smp = buildBakedUnitOctant(false, quad, 14)
			if nmp and smp then
				sharedNorthOctantMPs[quad + 1] = nmp
				sharedSouthOctantMPs[quad + 1] = smp
			end
		end
	end
	return {
		UnitSphereMP = sharedUnitSphereMP,
		NorthOctantMPs = sharedNorthOctantMPs,
		SouthOctantMPs = sharedSouthOctantMPs,
	}
end

function CelestialMeshFactory.CreateUnitSphereClone(name: string, parent: Instance?): BasePart
	CelestialMeshFactory.CreateSharedAtmosphereMeshes()
	if sharedUnitSphereMP then
		local clone = sharedUnitSphereMP:Clone()
		clone.Name = name
		clone.Anchored = true
		clone.CanCollide = false
		clone.CanQuery = false
		clone.CanTouch = false
		clone.CastShadow = false
		clone.Parent = parent
		return clone
	end
	local fallback = createFallbackSpherePart(name, 2, Color3.new(1, 1, 1), Enum.Material.SmoothPlastic)
	fallback.Parent = parent
	return fallback
end

-- Create 1 seamless 360-deg sphere (R <= 995 — ALL rocky planets & moons!) or 8 seamless UV-mapped octants (Giants!)
function CelestialMeshFactory.CreateShellPartsForBody(
	body: any,
	radius: number,
	oblateness: number,
	namePrefix: string,
	parent: Instance?
): ({ BasePart }, { CFrame })
	local shared = CelestialMeshFactory.CreateSharedAtmosphereMeshes()
	local yScale = 1 - math.clamp(oblateness or 0, 0, 0.25)
	local parts: { BasePart } = {}
	local localCFs: { CFrame } = {}

	-- Large-scale universe: shells are always one unit sphere; the renderer sizes it through ScaledSpace
	-- using the TrueSize attribute (true diameter can be far beyond the 2048-stud part limit).
	do
		local d = radius * 2
		local p = CelestialMeshFactory.CreateUnitSphereClone(namePrefix, parent)
		p.Size = Vector3.new(math.min(d, MAX_PART_AXIS), math.min(d * yScale, MAX_PART_AXIS), math.min(d, MAX_PART_AXIS))
		p:SetAttribute("TrueSize", Vector3.new(d, d * yScale, d))
		parts[1] = p
		localCFs[1] = CFrame.identity
		return parts, localCFs
	end
	if false then
		-- (legacy path kept for reference)
	elseif #shared.NorthOctantMPs == 4 and #shared.SouthOctantMPs == 4 then
		local rClamped = math.min(radius, MAX_PART_AXIS)
		local rY = rClamped * yScale
		for quad = 1, 4 do
			local nTemplate = shared.NorthOctantMPs[quad]
			local nCenter: Vector3 = (nTemplate:GetAttribute("UnitCenter") :: Vector3?) or Vector3.new(0.5, 0.5, 0.5)
			local np = nTemplate:Clone()
			np.Name = string.format("%s_N%d", namePrefix, quad)
			np.Size = Vector3.new(rClamped, rY, rClamped)
			np.Parent = parent
			parts[#parts + 1] = np
			localCFs[#localCFs + 1] = CFrame.new(nCenter.X * rClamped, nCenter.Y * rY, nCenter.Z * rClamped)

			local sTemplate = shared.SouthOctantMPs[quad]
			local sCenter: Vector3 = (sTemplate:GetAttribute("UnitCenter") :: Vector3?) or Vector3.new(0.5, -0.5, 0.5)
			local sp = sTemplate:Clone()
			sp.Name = string.format("%s_S%d", namePrefix, quad)
			sp.Size = Vector3.new(rClamped, rY, rClamped)
			sp.Parent = parent
			parts[#parts + 1] = sp
			localCFs[#localCFs + 1] = CFrame.new(sCenter.X * rClamped, sCenter.Y * rY, sCenter.Z * rClamped)
		end
	else
		local d = math.min(radius * 2, MAX_PART_AXIS)
		local p = CelestialMeshFactory.CreateUnitSphereClone(namePrefix, parent)
		p.Size = Vector3.new(d, d * yScale, d)
		parts[1] = p
		localCFs[1] = CFrame.identity
	end

	return parts, localCFs
end

local function coupleColorWithStar(
	albedo: Color3,
	star: any,
	body: any,
	atmoScattering: any,
	biomeId: string
): Color3
	if biomeId == "Lava" or biomeId == "Magma" or biomeId == "LavaRift" then
		return Color3.new(
			clamp01(albedo.R * 1.28 + 0.16),
			clamp01(albedo.G * 1.08 + 0.05),
			clamp01(albedo.B * 0.80)
		)
	end
	if atmoScattering and atmoScattering.CoupleSurfaceAlbedo and star then
		local ok, coupled = pcall(atmoScattering.CoupleSurfaceAlbedo, albedo, star, body.AtmosphereParams, 0.72)
		if ok and typeof(coupled) == "Color3" then
			return albedo:Lerp(coupled, 0.55)
		end
	end
	if star and star.SPD then
		local spd: Vector3 = star.SPD
		local tinted = Color3.new(
			clamp01(albedo.R * (0.52 + 0.48 * spd.X)),
			clamp01(albedo.G * (0.52 + 0.48 * spd.Y)),
			clamp01(albedo.B * (0.52 + 0.48 * spd.Z))
		)
		return albedo:Lerp(tinted, 0.50)
	end
	return albedo
end

-- Paint a crisp NASA Blue Marble equirectangular EditableImage Albedo Map (256x128 planets, 128x64 moons!)
-- Gives up to 32,768 razor-sharp pixels of continents, mountain peaks, reefs, canyons, craters, lava rifts & storm bands!
local function buildPlanetAlbedoMap(
	body: any,
	star: any,
	planetMath: any,
	atmoScattering: any
): EditableImage?
	if not USE_EDITABLE_IMAGE or not planetMath then
		return nil
	end

	local isPlanet = (body.Kind == "Planet") or ((body.Radius or 0) >= 480)
	local texW = if isPlanet then 256 else 128
	local texH = if isPlanet then 128 else 64

	local ei = CelestialMeshFactory.CreateEditableImageSafe(texW, texH)
	if not ei then
		return nil
	end

	local buf = buffer.create(texW * texH * 4)
	for iy = 0, texH - 1 do
		local v = (iy + 0.5) / texH
		local theta = v * math.pi
		local sinT = math.sin(theta)
		local cosT = math.cos(theta)
		for ix = 0, texW - 1 do
			local u = (ix + 0.5) / texW
			local phi = u * math.pi * 2
			local dir = Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi))
			local _, col, _, _, biomeId = planetMath.SampleSurface(body, dir, true)
			local finalCol = coupleColorWithStar(col, star, body, atmoScattering, biomeId or "Rock")

			local off = (iy * texW + ix) * 4
			buffer.writeu8(buf, off, math.floor(clamp01(finalCol.R) * 255))
			buffer.writeu8(buf, off + 1, math.floor(clamp01(finalCol.G) * 255))
			buffer.writeu8(buf, off + 2, math.floor(clamp01(finalCol.B) * 255))
			buffer.writeu8(buf, off + 3, 255)
		end
	end

	local ok = pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(texW, texH), buf)
	end)
	if ok then
		keptSystemImages[#keptSystemImages + 1] = ei
		return ei
	end

	pcall(function() ei:Destroy() end)
	return nil
end

-- Same albedo map at any size, built with a per-frame time budget (yields). Used for the sharper
-- texture of the nearest planet. Returns nil when cancelled or out of image budget.
function CelestialMeshFactory.BuildPlanetAlbedoAsync(
	body: any,
	star: any,
	texW: number,
	texH: number,
	isCancelled: () -> boolean,
	frameBudget: number
): EditableImage?
	local planetMath = safeRequireShared("SphericalPlanetMath")
	local atmoScattering = safeRequireShared("AtmosphericScattering")
	if not USE_EDITABLE_IMAGE or not planetMath then
		return nil
	end
	local buf = buffer.create(texW * texH * 4)
	local t0 = os.clock()
	for iy = 0, texH - 1 do
		local theta = (iy + 0.5) / texH * math.pi
		local sinT = math.sin(theta)
		local cosT = math.cos(theta)
		for ix = 0, texW - 1 do
			local phi = (ix + 0.5) / texW * math.pi * 2
			local dir = Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi))
			local _, col, _, _, biomeId = planetMath.SampleSurface(body, dir, true)
			local c = coupleColorWithStar(col, star, body, atmoScattering, biomeId or "Rock")
			local off = (iy * texW + ix) * 4
			buffer.writeu8(buf, off, math.floor(clamp01(c.R) * 255))
			buffer.writeu8(buf, off + 1, math.floor(clamp01(c.G) * 255))
			buffer.writeu8(buf, off + 2, math.floor(clamp01(c.B) * 255))
			buffer.writeu8(buf, off + 3, 255)
			if os.clock() - t0 > frameBudget then
				task.wait()
				if isCancelled() then
					return nil
				end
				t0 = os.clock()
			end
		end
	end
	local ei = CelestialMeshFactory.CreateEditableImageSafe(texW, texH)
	if not ei then
		return nil
	end
	local ok = pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(texW, texH), buf)
	end)
	if not ok then
		pcall(function() ei:Destroy() end)
		return nil
	end
	return ei
end

-- Build 1 SEAMLESS 3D displaced equirectangular-UV globe for R <= 990 (48x28 planets, 32x20 moons!)
-- Zero UV wraparound seam + razor-sharp 256x128/128x64 EditableImage NASA Albedo Map + real 3D relief!
local function buildSingleDisplacedGlobe(
	body: any,
	star: any,
	planetMath: any,
	atmoScattering: any,
	albedoEI: EditableImage?,
	parent: Instance?
): (MeshPart?, CFrame)
	local em = CelestialMeshFactory.CreateEditableMeshSafe()
	if not em then
		return nil, CFrame.identity
	end

	local R: number = body.Radius or 800
	local hasOcean: boolean = (body.HasOcean == true)
	local oceanR: number = body.OceanRadius or R
	local isLandable: boolean = (body.IsLandable ~= false)
	local isBig = (R >= 480)
	local lonSegs = if isBig then 48 else 32
	local latSegs = if isBig then 28 else 20
	local normEps = if isBig then 0.011 else 0.018
	local inwardTuck = if isLandable then 0.85 else 0.0
	local useAlbedoTex = (albedoEI ~= nil)

	local pGrid: { { Vector3 } } = table.create(latSegs + 1)
	local nGrid: { { Vector3 } } = table.create(latSegs + 1)
	local cGrid: { { Color3 } } = table.create(latSegs + 1)
	local minP = Vector3.new(math.huge, math.huge, math.huge)
	local maxP = Vector3.new(-math.huge, -math.huge, -math.huge)

	for ilat = 0, latSegs do
		local pRow, nRow, cRow = table.create(lonSegs + 1), table.create(lonSegs + 1), table.create(lonSegs + 1)
		local vFrac = ilat / latSegs
		local theta = vFrac * math.pi
		local sinT, cosT = math.sin(theta), math.cos(theta)

		for ilon = 0, lonSegs do
			local uFrac = ilon / lonSegs
			-- Snap seam ilon == lonSegs identically to phi = 0 so the 3D seam closes bitwise cleanly!
			local phi = if ilon == lonSegs then 0 else (uFrac * math.pi * 2)
			local dir = Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi))
			if dir.Magnitude > 1e-4 then dir = dir.Unit else dir = if ilat == 0 then Vector3.yAxis else -Vector3.yAxis end

			local surfR, col, isOcean, rawR, biomeId = planetMath.SampleSurface(body, dir, true)
			local drawR = surfR - inwardTuck
			if hasOcean and isOcean then
				drawR = math.min(oceanR - 2.4, math.max(oceanR - 20.0, (rawR or (oceanR - 6.0)) - inwardTuck))
			end
			local p = dir * drawR
			local n = if isOcean then dir else planetMath.SampleNormal(body, dir, normEps)
			-- White vertex color when EditableImage albedo is bound so TextureContent displays at 100% vivid brightness!
			local finalCol = if useAlbedoTex
				then Color3.new(1, 1, 1)
				else coupleColorWithStar(col, star, body, atmoScattering, biomeId or "Rock")

			pRow[ilon + 1], nRow[ilon + 1], cRow[ilon + 1] = p, n, finalCol
			minP = minP:Min(p)
			maxP = maxP:Max(p)
		end
		pGrid[ilat + 1], nGrid[ilat + 1], cGrid[ilat + 1] = pRow, nRow, cRow
	end

	local center = (minP + maxP) * 0.5
	local halfSpan = (maxP - minP) * 0.5
	local hx, hy, hz = math.max(halfSpan.X, 1), math.max(halfSpan.Y, 1), math.max(halfSpan.Z, 1)

	local ok = pcall(function()
		local vIds: { { number } } = table.create(latSegs + 1)
		local nIds: { { number } } = table.create(latSegs + 1)
		local uvIds: { { number } } = table.create(latSegs + 1)
		local cIds: { { number } } = table.create(latSegs + 1)

		for ilat = 0, latSegs do
			local vr, nr, uvr, cr = table.create(lonSegs + 1), table.create(lonSegs + 1), table.create(lonSegs + 1), table.create(lonSegs + 1)
			local vFrac = ilat / latSegs
			for ilon = 0, lonSegs do
				local uFrac = ilon / lonSegs
				local rel = pGrid[ilat + 1][ilon + 1] - center
				vr[ilon + 1] = em:AddVertex(Vector3.new(rel.X / hx, rel.Y / hy, rel.Z / hz))
				nr[ilon + 1] = em:AddNormal(nGrid[ilat + 1][ilon + 1])
				uvr[ilon + 1] = em:AddUV(Vector2.new(uFrac, vFrac))
				cr[ilon + 1] = em:AddColor(cGrid[ilat + 1][ilon + 1], 1.0)
			end
			vIds[ilat + 1], nIds[ilat + 1], uvIds[ilat + 1], cIds[ilat + 1] = vr, nr, uvr, cr
		end

		for ilat = 1, latSegs do
			for ilon = 1, lonSegs do
				local v00, v10, v01, v11 = vIds[ilat][ilon], vIds[ilat][ilon + 1], vIds[ilat + 1][ilon], vIds[ilat + 1][ilon + 1]
				local n00, n10, n01, n11 = nIds[ilat][ilon], nIds[ilat][ilon + 1], nIds[ilat + 1][ilon], nIds[ilat + 1][ilon + 1]
				local uv00, uv10, uv01, uv11 = uvIds[ilat][ilon], uvIds[ilat][ilon + 1], uvIds[ilat + 1][ilon], uvIds[ilat + 1][ilon + 1]
				local c00, c10, c01, c11 = cIds[ilat][ilon], cIds[ilat][ilon + 1], cIds[ilat + 1][ilon], cIds[ilat + 1][ilon + 1]

				if ilat > 1 then
					local f1 = em:AddTriangle(v00, v10, v01)
					em:SetFaceNormals(f1, { n00, n10, n01 })
					em:SetFaceUVs(f1, { uv00, uv10, uv01 })
					em:SetFaceColors(f1, { c00, c10, c01 })
				end
				if ilat < latSegs then
					local f2 = em:AddTriangle(v10, v11, v01)
					em:SetFaceNormals(f2, { n10, n11, n01 })
					em:SetFaceUVs(f2, { uv10, uv11, uv01 })
					em:SetFaceColors(f2, { c10, c11, c01 })
				end
			end
		end
	end)

	if not ok then
		pcall(function() em:Destroy() end)
		return nil, CFrame.identity
	end

	local mp = CelestialMeshFactory.BakeStaticEditableMesh(em, "Globe_" .. tostring(body.Id), true)
	if not mp then
		return nil, CFrame.identity
	end

	mp.Size = Vector3.new(
		math.min(hx * 2, MAX_PART_AXIS),
		math.min(hy * 2, MAX_PART_AXIS),
		math.min(hz * 2, MAX_PART_AXIS)
	)
	mp:SetAttribute("TrueSize", Vector3.new(hx * 2, hy * 2, hz * 2))
	mp.Material = Enum.Material.SmoothPlastic
	mp.Color = Color3.new(1, 1, 1)
	mp.DoubleSided = false
	if albedoEI then
		pcall(function()
			mp.TextureContent = Content.fromObject(albedoEI)
		end)
	end
	mp.Parent = parent
	return mp, CFrame.new(center)
end

-- Build 8 seamless baked oblate octants for Gas & Ice Giants (990 < R <= 1980)
-- Every octant maps cleanly onto its exact [0..0.25..1] x [0..0.5..1] slice of the 256x128 Albedo Map!
local function buildOctantDisplacedGlobe(
	body: any,
	star: any,
	planetMath: any,
	atmoScattering: any,
	albedoEI: EditableImage?,
	parent: Instance?
): ({ BasePart }, { CFrame })
	local parts: { BasePart } = {}
	local localCFs: { CFrame } = {}

	local R: number = body.Radius or 1600
	local oblate: number = math.clamp(body.Oblateness or 0, 0, 0.20)
	local yScale = 1 - oblate
	local isGiant = (body.Archetype == "GasGiant" or body.Archetype == "IceGiant")
	local segs = 16
	local useAlbedoTex = (albedoEI ~= nil)

	for hemi = 0, 1 do
		local isNorth = (hemi == 0)
		local theta0 = if isNorth then 0 else math.pi * 0.5
		local theta1 = if isNorth then math.pi * 0.5 else math.pi
		local v0 = if isNorth then 0.0 else 0.5
		local v1 = if isNorth then 0.5 else 1.0

		for quad = 0, 3 do
			local phi0 = quad * (math.pi * 0.5)
			local phi1 = (quad + 1) * (math.pi * 0.5)
			local u0 = quad * 0.25
			local u1 = (quad + 1) * 0.25

			local em = CelestialMeshFactory.CreateEditableMeshSafe()
			if not em then break end

			local pGrid: { { Vector3 } } = table.create(segs + 1)
			local nGrid: { { Vector3 } } = table.create(segs + 1)
			local cGrid: { { Color3 } } = table.create(segs + 1)
			local minP = Vector3.new(math.huge, math.huge, math.huge)
			local maxP = Vector3.new(-math.huge, -math.huge, -math.huge)

			for ilat = 0, segs do
				local pRow, nRow, cRow = table.create(segs + 1), table.create(segs + 1), table.create(segs + 1)
				local theta = theta0 + (ilat / segs) * (theta1 - theta0)
				local sinT, cosT = math.sin(theta), math.cos(theta)
				for ilon = 0, segs do
					local phi = if ilon == 0 then phi0 elseif ilon == segs then phi1 else (phi0 + (ilon / segs) * (phi1 - phi0))
					local dir = Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi))
					if dir.Magnitude > 1e-4 then dir = dir.Unit else dir = if isNorth then Vector3.yAxis else -Vector3.yAxis end

					local surfR, col, _, _, biomeId = planetMath.SampleSurface(body, dir, true)
					local pos = if isGiant
						then Vector3.new(dir.X * R, dir.Y * R * yScale, dir.Z * R)
						else dir * surfR
					local norm = if isGiant
						then Vector3.new(dir.X, dir.Y / math.max(0.5, yScale), dir.Z).Unit
						else planetMath.SampleNormal(body, dir, 0.015)
					local finalCol = if useAlbedoTex
						then Color3.new(1, 1, 1)
						else coupleColorWithStar(col, star, body, atmoScattering, biomeId or "Gas")

					pRow[ilon + 1], nRow[ilon + 1], cRow[ilon + 1] = pos, norm, finalCol
					minP = minP:Min(pos)
					maxP = maxP:Max(pos)
				end
				pGrid[ilat + 1], nGrid[ilat + 1], cGrid[ilat + 1] = pRow, nRow, cRow
			end

			local center = (minP + maxP) * 0.5
			local halfSpan = (maxP - minP) * 0.5
			local hx, hy, hz = math.max(halfSpan.X, 1), math.max(halfSpan.Y, 1), math.max(halfSpan.Z, 1)

			local ok = pcall(function()
				local vIds: { { number } } = table.create(segs + 1)
				local nIds: { { number } } = table.create(segs + 1)
				local uvIds: { { number } } = table.create(segs + 1)
				local cIds: { { number } } = table.create(segs + 1)

				for ilat = 0, segs do
					local vr, nr, uvr, cr = table.create(segs + 1), table.create(segs + 1), table.create(segs + 1), table.create(segs + 1)
					local vGlob = v0 + (ilat / segs) * (v1 - v0)
					for ilon = 0, segs do
						local uGlob = u0 + (ilon / segs) * (u1 - u0)
						local rel = pGrid[ilat + 1][ilon + 1] - center
						vr[ilon + 1] = em:AddVertex(Vector3.new(rel.X / hx, rel.Y / hy, rel.Z / hz))
						nr[ilon + 1] = em:AddNormal(nGrid[ilat + 1][ilon + 1])
						uvr[ilon + 1] = em:AddUV(Vector2.new(uGlob, vGlob))
						cr[ilon + 1] = em:AddColor(cGrid[ilat + 1][ilon + 1], 1.0)
					end
					vIds[ilat + 1], nIds[ilat + 1], uvIds[ilat + 1], cIds[ilat + 1] = vr, nr, uvr, cr
				end

				for ilat = 1, segs do
					for ilon = 1, segs do
						local v00, v10, v01, v11 = vIds[ilat][ilon], vIds[ilat][ilon + 1], vIds[ilat + 1][ilon], vIds[ilat + 1][ilon + 1]
						local n00, n10, n01, n11 = nIds[ilat][ilon], nIds[ilat][ilon + 1], nIds[ilat + 1][ilon], nIds[ilat + 1][ilon + 1]
						local uv00, uv10, uv01, uv11 = uvIds[ilat][ilon], uvIds[ilat][ilon + 1], uvIds[ilat + 1][ilon], uvIds[ilat + 1][ilon + 1]
						local c00, c10, c01, c11 = cIds[ilat][ilon], cIds[ilat][ilon + 1], cIds[ilat + 1][ilon], cIds[ilat + 1][ilon + 1]

						local skip1 = isNorth and (ilat == 1)
						local skip2 = (not isNorth) and (ilat == segs)
						if not skip1 then
							local f1 = em:AddTriangle(v00, v10, v01)
							em:SetFaceNormals(f1, { n00, n10, n01 })
							em:SetFaceUVs(f1, { uv00, uv10, uv01 })
							em:SetFaceColors(f1, { c00, c10, c01 })
						end
						if not skip2 then
							local f2 = em:AddTriangle(v10, v11, v01)
							em:SetFaceNormals(f2, { n10, n11, n01 })
							em:SetFaceUVs(f2, { uv10, uv11, uv01 })
							em:SetFaceColors(f2, { c10, c11, c01 })
						end
					end
				end
			end)

			if ok then
				local mp = CelestialMeshFactory.BakeStaticEditableMesh(
					em,
					string.format("Globe_%s_%s%d", tostring(body.Id), if isNorth then "N" else "S", quad + 1),
					true
				)
				if mp then
					mp.Size = Vector3.new(
						math.min(hx * 2, MAX_PART_AXIS),
						math.min(hy * 2, MAX_PART_AXIS),
						math.min(hz * 2, MAX_PART_AXIS)
					)
					mp.Material = Enum.Material.SmoothPlastic
					mp.Color = Color3.new(1, 1, 1)
					if albedoEI then
						pcall(function()
							mp.TextureContent = Content.fromObject(albedoEI)
						end)
					end
					mp.Parent = parent
					parts[#parts + 1] = mp
					localCFs[#localCFs + 1] = CFrame.new(center)
				end
			else
				pcall(function() em:Destroy() end)
			end
		end
	end

	return parts, localCFs
end

function CelestialMeshFactory.CreateDisplacedPlanetGlobe(
	body: any,
	star: any,
	parent: Instance?,
	planetMathOverride: any?,
	atmoScatteringOverride: any?
): PlanetGlobeBundle
	local planetMath = planetMathOverride or safeRequireShared("SphericalPlanetMath")
	local atmoScattering = atmoScatteringOverride or safeRequireShared("AtmosphericScattering")

	local parts: { BasePart } = {}
	local localCFs: { CFrame } = {}
	local oceanParts: { BasePart } = {}
	local oceanLocalCFs: { CFrame } = {}
	local textureImages: { EditableImage } = {}

	local R: number = body.Radius or 800

	if planetMath and USE_EDITABLE_MESH then
		-- Synthesize razor-sharp 256x128 (planets) or 128x64 (moons) NASA Blue Marble Albedo Map!
		local albedoEI = buildPlanetAlbedoMap(body, star, planetMath, atmoScattering)
		if albedoEI then
			textureImages[1] = albedoEI
		end

		-- One seamless globe for every body (sized via TrueSize + ScaledSpace, no octant split needed)
		local mp, lcf = buildSingleDisplacedGlobe(body, star, planetMath, atmoScattering, albedoEI, parent)
		if mp then
			parts[1] = mp
			localCFs[1] = lcf
		end
	end

	-- Fallback if EditableMesh unavailable
	if #parts == 0 then
		local shellParts, shellCFs = CelestialMeshFactory.CreateShellPartsForBody(
			body,
			R,
			body.Oblateness or 0,
			"GlobeFallback_" .. tostring(body.Id),
			parent
		)
		local fallbackCol = body.BiomeColor or Color3.fromRGB(115, 136, 124)
		for i, sp in ipairs(shellParts) do
			sp.Color = fallbackCol
			sp.Material = Enum.Material.SmoothPlastic
			parts[i] = sp
			localCFs[i] = shellCFs[i]
		end
	end

	-- Glossy NASA deep-ocean Glass shell cloned from baked shared unit sphere
	local oceanPart: BasePart? = nil
	if body.HasOcean then
		local oceanR: number = body.OceanRadius or R
		local oParts, oCFs = CelestialMeshFactory.CreateShellPartsForBody(
			body,
			oceanR,
			0,
			"Ocean_" .. tostring(body.Id),
			parent
		)
		local baseWater: Color3 = body.OceanColor or Color3.fromRGB(12, 62, 118)
		if star and star.SPD then
			local spd: Vector3 = star.SPD
			baseWater = baseWater:Lerp(
				Color3.new(
					clamp01(baseWater.R * (0.48 + 0.52 * spd.X)),
					clamp01(baseWater.G * (0.48 + 0.52 * spd.Y)),
					clamp01(baseWater.B * (0.48 + 0.52 * spd.Z))
				),
				0.50
			)
		end
		for i, op in ipairs(oParts) do
			op.Color = baseWater
			op.Material = Enum.Material.Glass
			op.Reflectance = 0.30
			op.Transparency = 0.18
			op.CastShadow = false
			oceanParts[i] = op
			oceanLocalCFs[i] = oCFs[i]
		end
		oceanPart = oceanParts[1]
	end

	return {
		Parts = parts,
		LocalCFs = localCFs,
		OceanParts = oceanParts,
		OceanLocalCFs = oceanLocalCFs,
		OceanPart = oceanPart,
		DisplacedEMs = {},
		TextureImages = textureImages,
	}
end

-- Build procedural multi-band planetary ring with Cassini & Encke gaps (retained FixedSize=true per system!)
function CelestialMeshFactory.CreateRingDisc(body: any, star: any, parent: Instance?): RingDiscBundle?
	if not body.HasRings then
		return nil
	end

	local rInner: number = body.RingInnerRadius or (body.Radius * 1.35)
	local rOuter: number = body.RingOuterRadius or (body.Radius * 2.45)
	if rOuter <= rInner + 20 then
		return nil
	end

	local colA: Color3 = body.RingColorA or Color3.fromRGB(214, 198, 172)
	local colB: Color3 = body.RingColorB or Color3.fromRGB(140, 126, 110)
	if star and star.SPD then
		local spd: Vector3 = star.SPD
		colA = Color3.new(clamp01(colA.R * (0.52 + 0.48 * spd.X)), clamp01(colA.G * (0.52 + 0.48 * spd.Y)), clamp01(colA.B * (0.52 + 0.48 * spd.Z)))
		colB = Color3.new(clamp01(colB.R * (0.52 + 0.48 * spd.X)), clamp01(colB.G * (0.52 + 0.48 * spd.Y)), clamp01(colB.B * (0.52 + 0.48 * spd.Z)))
	end

	-- 1. Procedural 256x32 radial ring EditableImage (Cassini Division + Encke Gap + icy ringlets)
	local texW, texH = 256, 32
	local ei = CelestialMeshFactory.CreateEditableImageSafe(texW, texH)
	if ei then
		local seed: number = (body.Seed or 77) * 0.137
		local buf = buffer.create(texW * texH * 4)
		for ix = 0, texW - 1 do
			local u = ix / (texW - 1)
			local edgeFade = smoothstep(0.0, 0.055, u) * (1 - smoothstep(0.93, 1.0, u))
			local band1 = 0.5 + 0.5 * math.sin(u * 46 + seed * 3.1)
			local band2 = 0.5 + 0.5 * math.noise(u * 30 + seed, 1.7, 0.3)
			local band3 = 0.5 + 0.5 * math.noise(u * 102 + seed * 2.3, 4.1, 0.9)
			local density = (0.40 + band1 * 0.24 + band2 * 0.22 + band3 * 0.18) * edgeFade

			local cassini = 1 - (smoothstep(0.54, 0.565, u) * (1 - smoothstep(0.625, 0.65, u))) * 0.96
			local encke = 1 - (smoothstep(0.835, 0.845, u) * (1 - smoothstep(0.858, 0.868, u))) * 0.88
			local innerCrepe = smoothstep(0.0, 0.16, u) * 0.72 + 0.28
			density = clamp01(density * cassini * encke * innerCrepe)

			local tintT = clamp01(band2 * 0.6 + band3 * 0.4)
			local baseC = colB:Lerp(colA, tintT)
			local bright = 0.78 + 0.26 * band1

			for iy = 0, texH - 1 do
				local v = iy / (texH - 1)
				local streak = 0.94 + 0.06 * math.sin(v * math.pi * 4 + u * 24)
				local offset = (iy * texW + ix) * 4
				buffer.writeu8(buf, offset, math.floor(clamp01(baseC.R * bright * streak) * 255))
				buffer.writeu8(buf, offset + 1, math.floor(clamp01(baseC.G * bright * streak) * 255))
				buffer.writeu8(buf, offset + 2, math.floor(clamp01(baseC.B * bright * streak) * 255))
				buffer.writeu8(buf, offset + 3, math.floor(clamp01(density * 0.92) * 255))
			end
		end
		pcall(function()
			ei:WritePixelsBuffer(Vector2.zero, Vector2.new(texW, texH), buf)
		end)
		keptSystemImages[#keptSystemImages + 1] = ei
	end

	local numSectors = 18
	local sectorAngle = (math.pi * 2) / numSectors
	local halfAng = sectorAngle * 0.5
	local numBands = if (rOuter - rInner) > 1500 then 2 else 1
	local ringTilt: CFrame = body.RingTiltCF or CFrame.identity

	local parts: { BasePart } = {}
	local localCFs: { CFrame } = {}

	if USE_EDITABLE_MESH then
		for bandIdx = 1, numBands do
			local t0 = (bandIdx - 1) / numBands
			local t1 = bandIdx / numBands
			local bIn = rInner + (rOuter - rInner) * t0
			local bOut = rInner + (rOuter - rInner) * t1

			local em = CelestialMeshFactory.CreateEditableMeshSafe()
			if not em then break end

			local angSegs = 4
			local radSegs = 2
			local pGrid: { { Vector3 } } = table.create(radSegs + 1)
			local uvGrid: { { Vector2 } } = table.create(radSegs + 1)
			local minP = Vector3.new(math.huge, -0.5, math.huge)
			local maxP = Vector3.new(-math.huge, 0.5, -math.huge)

			for ir = 0, radSegs do
				local pRow = table.create(angSegs + 1)
				local uvRow = table.create(angSegs + 1)
				local tr = ir / radSegs
				local rad = bIn + (bOut - bIn) * tr
				local uTex = t0 + (t1 - t0) * tr
				for ia = 0, angSegs do
					local ta = ia / angSegs
					local ang = -halfAng + ta * sectorAngle
					local pt = Vector3.new(rad * math.cos(ang), 0, rad * math.sin(ang))
					pRow[ia + 1] = pt
					uvRow[ia + 1] = Vector2.new(uTex, ta)
					minP = minP:Min(pt)
					maxP = maxP:Max(pt)
				end
				pGrid[ir + 1], uvGrid[ir + 1] = pRow, uvRow
			end

			local center = Vector3.new((minP.X + maxP.X) * 0.5, 0, (minP.Z + maxP.Z) * 0.5)
			local hx = math.max((maxP.X - minP.X) * 0.5, 0.5)
			local hz = math.max((maxP.Z - minP.Z) * 0.5, 0.5)

			local ok = pcall(function()
				local vIds: { { number } } = table.create(radSegs + 1)
				local nUp = em:AddNormal(Vector3.yAxis)
				local cWhite = em:AddColor(Color3.new(1, 1, 1), 1.0)
				local uvIds: { { number } } = table.create(radSegs + 1)

				for ir = 1, radSegs + 1 do
					local vr, uvr = table.create(angSegs + 1), table.create(angSegs + 1)
					for ia = 1, angSegs + 1 do
						local rel = pGrid[ir][ia] - center
						vr[ia] = em:AddVertex(Vector3.new(rel.X / hx, 0, rel.Z / hz))
						uvr[ia] = em:AddUV(uvGrid[ir][ia])
					end
					vIds[ir], uvIds[ir] = vr, uvr
				end

				for ir = 1, radSegs do
					for ia = 1, angSegs do
						local v00, v10, v01, v11 = vIds[ir][ia], vIds[ir][ia + 1], vIds[ir + 1][ia], vIds[ir + 1][ia + 1]
						local uv00, uv10, uv01, uv11 = uvIds[ir][ia], uvIds[ir][ia + 1], uvIds[ir + 1][ia], uvIds[ir + 1][ia + 1]
						local f1 = em:AddTriangle(v00, v10, v01)
						em:SetFaceNormals(f1, { nUp, nUp, nUp })
						em:SetFaceUVs(f1, { uv00, uv10, uv01 })
						em:SetFaceColors(f1, { cWhite, cWhite, cWhite })

						local f2 = em:AddTriangle(v10, v11, v01)
						em:SetFaceNormals(f2, { nUp, nUp, nUp })
						em:SetFaceUVs(f2, { uv10, uv11, uv01 })
						em:SetFaceColors(f2, { cWhite, cWhite, cWhite })
					end
				end
			end)

			if ok then
				local template = CelestialMeshFactory.BakeStaticEditableMesh(
					em,
					string.format("Ring_%s_B%d", tostring(body.Id), bandIdx),
					true
				)
				if template then
					template.Size = Vector3.new(math.min(hx * 2, MAX_PART_AXIS), 1.2, math.min(hz * 2, MAX_PART_AXIS))
					template:SetAttribute("TrueSize", Vector3.new(hx * 2, 1.2, hz * 2))
					template.DoubleSided = true
					template.Material = Enum.Material.SmoothPlastic
					template.Color = Color3.new(1, 1, 1)
					if ei then
						local sa = Instance.new("SurfaceAppearance")
						sa.AlphaMode = Enum.AlphaMode.Transparency
						local okSA = pcall(function()
							sa.ColorMapContent = Content.fromObject(ei)
						end)
						if okSA then
							sa.Parent = template
						else
							sa:Destroy()
							local okTex = template:IsA("MeshPart") and pcall(function()
								template.TextureContent = Content.fromObject(ei)
							end)
							template.Transparency = if okTex then 0.02 else 0.45
							if not okTex then
								template.Color = colA
							end
						end
					else
						template.Color = colA
						template.Transparency = 0.45
					end

					for s = 0, numSectors - 1 do
						local segPart = if s == 0 then template else template:Clone()
						segPart.Name = string.format("Ring_%s_B%d_S%d", tostring(body.Id), bandIdx, s + 1)
						segPart.Parent = parent
						parts[#parts + 1] = segPart
						localCFs[#localCFs + 1] = ringTilt * CFrame.Angles(0, s * sectorAngle, 0) * CFrame.new(center)
					end
				end
			else
				pcall(function() em:Destroy() end)
			end
		end
	end

	if #parts == 0 then
		return nil
	end

	return {
		Parts = parts,
		LocalCFs = localCFs,
		TextureImage = ei,
		RingEMs = {},
	}
end

-- Build 6 high-detail shared baked irregular cratered C/S/M asteroid archetypes (retained permanently in shared pool!)
function CelestialMeshFactory.CreateAsteroidArchetypes(): { AsteroidArchetype }
	if cachedAsteroidArchetypes and #cachedAsteroidArchetypes > 0 then
		return cachedAsteroidArchetypes
	end

	local planetMath = safeRequireShared("SphericalPlanetMath")

	local specs = {
		{ Comp = "C", Mat = Enum.Material.Basalt, Color = Color3.fromRGB(64, 62, 60),    Refl = 0.0,  Aspect = Vector3.new(1.28, 0.84, 0.96), Seed = 101.3 },
		{ Comp = "C", Mat = Enum.Material.Slate,  Color = Color3.fromRGB(52, 50, 54),    Refl = 0.0,  Aspect = Vector3.new(0.86, 1.22, 0.78), Seed = 217.9 },
		{ Comp = "S", Mat = Enum.Material.Rock,   Color = Color3.fromRGB(134, 122, 108), Refl = 0.04, Aspect = Vector3.new(1.36, 0.76, 0.88), Seed = 339.1 },
		{ Comp = "S", Mat = Enum.Material.Rock,   Color = Color3.fromRGB(116, 108, 98),  Refl = 0.03, Aspect = Vector3.new(0.94, 0.88, 1.32), Seed = 457.7 },
		{ Comp = "M", Mat = Enum.Material.Metal,  Color = Color3.fromRGB(158, 162, 170), Refl = 0.28, Aspect = Vector3.new(1.18, 0.92, 0.82), Seed = 581.5 },
		{ Comp = "M", Mat = Enum.Material.Metal,  Color = Color3.fromRGB(138, 134, 130), Refl = 0.24, Aspect = Vector3.new(0.82, 1.15, 1.06), Seed = 693.2 },
	}

	local result: { AsteroidArchetype } = {}

	for idx, sp in ipairs(specs) do
		local rng = Random.new(math.floor(sp.Seed * 100))
		local craters: { { Dir: Vector3, Rad: number, Depth: number } } = {}
		for c = 1, 8 do
			local d = Vector3.new(rng:NextNumber(-1, 1), rng:NextNumber(-1, 1), rng:NextNumber(-1, 1))
			if d.Magnitude < 0.01 then d = Vector3.yAxis end
			craters[c] = {
				Dir = d.Unit,
				Rad = rng:NextNumber(0.24, 0.56),
				Depth = rng:NextNumber(0.16, 0.34),
			}
		end

		local function sampleAsteroid(dir: Vector3): (Vector3, number)
			local s = sp.Seed
			local n1 = math.noise(dir.X * 1.9 + s, dir.Y * 1.9, dir.Z * 1.9) * 0.26
			local n2 = math.noise(dir.X * 4.4 + s + 11.7, dir.Y * 4.4, dir.Z * 4.4) * 0.12
			local ridge = (1 - math.abs(math.noise(dir.X * 3.1 + s + 27.3, dir.Y * 3.1, dir.Z * 3.1))) * 0.14
			local r = 0.84 + n1 + n2 + ridge
			local ao = 1.0

			for _, cr in ipairs(craters) do
				local dist = (dir - cr.Dir).Magnitude
				if dist < cr.Rad * 1.35 then
					local q = dist / cr.Rad
					if q < 1.0 then
						r -= (1 - q * q) * cr.Depth
						ao = math.min(ao, 0.52 + 0.48 * q)
					else
						local rim = math.sin(clamp01((q - 1.0) / 0.35) * math.pi) * (cr.Depth * 0.34)
						r += rim
					end
				end
			end

			r = math.clamp(r, 0.42, 1.38)
			return Vector3.new(dir.X * sp.Aspect.X, dir.Y * sp.Aspect.Y, dir.Z * sp.Aspect.Z) * r, ao
		end

		local templateMP: MeshPart? = nil
		local em = CelestialMeshFactory.CreateEditableMeshSafe()
		if em and planetMath then
			local segs = 6
			local ok = pcall(function()
				local facePts: { { { Vector3 } } } = table.create(6)
				local faceAO: { { { number } } } = table.create(6)
				local minP = Vector3.new(math.huge, math.huge, math.huge)
				local maxP = Vector3.new(-math.huge, -math.huge, -math.huge)

				for f = 1, 6 do
					local pg, ag = table.create(segs + 1), table.create(segs + 1)
					for iv = 0, segs do
						local pr, ar = table.create(segs + 1), table.create(segs + 1)
						local v = -1 + (iv / segs) * 2
						for iu = 0, segs do
							local u = -1 + (iu / segs) * 2
							local dir = planetMath.CubeFaceUVToUnitDir(f, u, v)
							local pt, ao = sampleAsteroid(dir)
							pr[iu + 1], ar[iu + 1] = pt, ao
							minP = minP:Min(pt)
							maxP = maxP:Max(pt)
						end
						pg[iv + 1], ag[iv + 1] = pr, ar
					end
					facePts[f], faceAO[f] = pg, ag
				end

				local center = (minP + maxP) * 0.5
				local halfSpan = (maxP - minP) * 0.5
				local hx, hy, hz = math.max(halfSpan.X, 0.2), math.max(halfSpan.Y, 0.2), math.max(halfSpan.Z, 0.2)

				for f = 1, 6 do
					local pg, ag = facePts[f], faceAO[f]
					local vIds: { { number } } = table.create(segs + 1)
					local nIds: { { number } } = table.create(segs + 1)
					local cIds: { { number } } = table.create(segs + 1)

					for iv = 1, segs + 1 do
						local vr, nr, cr = table.create(segs + 1), table.create(segs + 1), table.create(segs + 1)
						for iu = 1, segs + 1 do
							local pt = pg[iv][iu]
							local rel = pt - center
							vr[iu] = em:AddVertex(Vector3.new(rel.X / hx, rel.Y / hy, rel.Z / hz))
							local pR = pg[iv][math.min(segs + 1, iu + 1)] - pg[iv][math.max(1, iu - 1)]
							local pU = pg[math.min(segs + 1, iv + 1)][iu] - pg[math.max(1, iv - 1)][iu]
							local n = pR:Cross(pU)
							n = if n.Magnitude < 1e-4 then pt.Unit else n.Unit
							if n:Dot(pt) < 0 then n = -n end
							nr[iu] = em:AddNormal(n)
							local ao = ag[iv][iu]
							local shade = 0.86 + 0.18 * math.noise(pt.X * 5 + sp.Seed, pt.Y * 5, pt.Z * 5)
							local bc = sp.Color
							cr[iu] = em:AddColor(
								Color3.new(clamp01(bc.R * ao * shade), clamp01(bc.G * ao * shade), clamp01(bc.B * ao * shade)),
								1.0
							)
						end
						vIds[iv], nIds[iv], cIds[iv] = vr, nr, cr
					end

					local testA, testB, testC = pg[1][1], pg[1][2], pg[2][1]
					local flip = (testB - testA):Cross(testC - testA):Dot(testA) < 0

					for iv = 1, segs do
						for iu = 1, segs do
							local v00, v10, v01, v11 = vIds[iv][iu], vIds[iv][iu + 1], vIds[iv + 1][iu], vIds[iv + 1][iu + 1]
							local n00, n10, n01, n11 = nIds[iv][iu], nIds[iv][iu + 1], nIds[iv + 1][iu], nIds[iv + 1][iu + 1]
							local c00, c10, c01, c11 = cIds[iv][iu], cIds[iv][iu + 1], cIds[iv + 1][iu], cIds[iv + 1][iu + 1]
							if flip then
								local f1 = em:AddTriangle(v00, v01, v10)
								em:SetFaceNormals(f1, { n00, n01, n10 })
								em:SetFaceColors(f1, { c00, c01, c10 })
								local f2 = em:AddTriangle(v10, v01, v11)
								em:SetFaceNormals(f2, { n10, n01, n11 })
								em:SetFaceColors(f2, { c10, c01, c11 })
							else
								local f1 = em:AddTriangle(v00, v10, v01)
								em:SetFaceNormals(f1, { n00, n10, n01 })
								em:SetFaceColors(f1, { c00, c10, c01 })
								local f2 = em:AddTriangle(v10, v11, v01)
								em:SetFaceNormals(f2, { n10, n11, n01 })
								em:SetFaceColors(f2, { c10, c11, c01 })
							end
						end
					end
				end
			end)

			if ok then
				templateMP = CelestialMeshFactory.BakeStaticEditableMesh(
					em,
					string.format("AsteroidArchetype_%s%d", sp.Comp, idx),
					false
				)
				if templateMP then
					templateMP.Material = sp.Mat
					templateMP.Color = Color3.new(1, 1, 1)
					templateMP.Reflectance = sp.Refl
					templateMP.Size = Vector3.new(2, 2, 2)
				end
			else
				pcall(function() em:Destroy() end)
			end
		end

		if not templateMP then
			local fb = CelestialMeshFactory.CreateUnitSphereClone("AsteroidFallback_" .. idx, nil)
			fb.Material = sp.Mat
			fb.Color = sp.Color
			fb.Reflectance = sp.Refl
			templateMP = fb :: any
		end

		result[idx] = {
			Index = idx,
			Composition = sp.Comp,
			Material = sp.Mat,
			BaseColor = sp.Color,
			Reflectance = sp.Refl,
			Template = templateMP :: MeshPart,
			AspectRatio = sp.Aspect,
		}
	end

	cachedAsteroidArchetypes = result
	return result
end

return CelestialMeshFactory

