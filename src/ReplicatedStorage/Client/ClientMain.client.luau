--!strict
-- ClientMain.luau
-- Master client bootstrapper for the Realistic Space Exploration Overhaul.
-- Initializes PlanetRegistry orbits first, boots all renderers/physics/ship/UI controllers
-- in strict dependency order, wires live SystemRegenerated rebuilds, and runs the boot swoop-in.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

if not Players.LocalPlayer then
	return
end

local clientFolder = script.Parent
local inputsFolder = ReplicatedStorage:WaitForChild("Inputs")
local sharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- 1. Shared Astrophysics & System Modules
local AstrophysicsConstants = require(sharedFolder:WaitForChild("AstrophysicsConstants") :: ModuleScript)
local StarPhysics = require(sharedFolder:WaitForChild("StarPhysics") :: ModuleScript)
local AtmosphericScattering = require(sharedFolder:WaitForChild("AtmosphericScattering") :: ModuleScript)
local OrbitalMechanics = require(sharedFolder:WaitForChild("OrbitalMechanics") :: ModuleScript)
local PlanetRegistry = require(sharedFolder:WaitForChild("PlanetRegistry") :: ModuleScript)
local SphericalPlanetMath = require(sharedFolder:WaitForChild("SphericalPlanetMath") :: ModuleScript)
local ShipConfig = require(sharedFolder:WaitForChild("ShipConfig") :: ModuleScript)
local Remotes = require(sharedFolder:WaitForChild("Remotes") :: ModuleScript)

-- Step 1A: Synchronize initial system attributes from ReplicatedStorage and step orbits
-- immediately so EVERY body's .Center, .WorldCF, and .Velocity are valid before anything renders.
local function syncInitialSystemFromAttributes()
	local attrSeed = ReplicatedStorage:GetAttribute("SystemSeed")
	local attrEpoch = ReplicatedStorage:GetAttribute("SystemEpoch")
	local attrTimeScale = ReplicatedStorage:GetAttribute("OrbitTimeScale")
	local attrForcedClass = ReplicatedStorage:GetAttribute("ForcedStarClass")

	local seed = if type(attrSeed) == "number" then attrSeed else (PlanetRegistry.Seed or AstrophysicsConstants.DEFAULT_SYSTEM_SEED or 4207)
	local epoch = if type(attrEpoch) == "number" then attrEpoch else workspace:GetServerTimeNow()
	local timeScale = if type(attrTimeScale) == "number" then attrTimeScale else (AstrophysicsConstants.DEFAULT_ORBIT_TIME_SCALE or 1.0)
	local forcedClass: string? = if type(attrForcedClass) == "string" and attrForcedClass ~= "" then attrForcedClass else nil

	if PlanetRegistry.SetOrbitClock then
		PlanetRegistry.SetOrbitClock(epoch, timeScale)
	else
		PlanetRegistry.Epoch = epoch
		PlanetRegistry.TimeScale = timeScale
	end

	local curSeed = PlanetRegistry.Seed
	local curStarClass = if PlanetRegistry.Star then PlanetRegistry.Star.SpectralClass else nil
	local needsRegen = (curSeed ~= seed) or (forcedClass ~= nil and curStarClass ~= forcedClass)
	if needsRegen and PlanetRegistry.RegenerateSystem then
		pcall(function()
			PlanetRegistry.RegenerateSystem(seed, forcedClass)
		end)
	end

	local initSimTime = 0
	if OrbitalMechanics and OrbitalMechanics.GetSimTime then
		initSimTime = OrbitalMechanics.GetSimTime(epoch, timeScale, 0)
	else
		initSimTime = (workspace:GetServerTimeNow() - epoch) * timeScale
	end

	if PlanetRegistry.StepOrbits then
		PlanetRegistry.StepOrbits(initSimTime)
	end
end

syncInitialSystemFromAttributes()

-- 2. Client Controller Modules
local AudioController = require(clientFolder:WaitForChild("AudioController") :: ModuleScript)
local HUDController = require(clientFolder:WaitForChild("HUDController") :: ModuleScript)
local LoadingController = require(clientFolder:WaitForChild("LoadingController") :: ModuleScript)
-- Cover the screen immediately; the controllers below take a few seconds to come up
pcall(LoadingController.ShowEarly, PlanetRegistry)
-- The sky dome first: without it the sky is the black starfield (it needs the shared mesh budget)
do
	local asr = clientFolder:FindFirstChild("AtmosphereScatterRenderer")
	if asr then
		local okA, mod = pcall(require, asr)
		if okA and mod and mod.Prebuild then
			pcall(mod.Prebuild)
		end
	end
end
-- Reserve the volumetric cloud assets before the planet/terrain renderers fill the shared
-- EditableImage/EditableMesh budgets
do
	local vcf = clientFolder:FindFirstChild("VolumetricCloudField")
	if vcf then
		local okV, field = pcall(require, vcf)
		if okV and field then
			pcall(field.Init)
		end
	end
end
-- Same for the live ocean surface (waves and moon tides)
local OceanWaveRenderer: any = nil
do
	local owr = clientFolder:FindFirstChild("OceanWaveRenderer")
	if owr then
		local okO, mod = pcall(require, owr)
		if okO and mod then
			OceanWaveRenderer = mod
			pcall(mod.Init)
		end
	end
end
-- And the 3D tree / shrub / rock models used by the ground terrain
do
	local fl = clientFolder:FindFirstChild("FloraLibrary")
	if fl then
		local okF, mod = pcall(require, fl)
		if okF and mod then
			pcall(mod.Init)
		end
	end
end
local ReferenceFrameController = require(clientFolder:WaitForChild("ReferenceFrameController") :: ModuleScript)

local StarRenderer = require(clientFolder:WaitForChild("StarRenderer") :: ModuleScript)
local PlanetQuadtreeRenderer = require(clientFolder:WaitForChild("PlanetQuadtreeRenderer") :: ModuleScript)
local CloudRenderer = require(clientFolder:WaitForChild("CloudRenderer") :: ModuleScript)
local AsteroidBeltRenderer = require(clientFolder:WaitForChild("AsteroidBeltRenderer") :: ModuleScript)
local SphericalVoxelTerrainStreamer = require(clientFolder:WaitForChild("SphericalVoxelTerrainStreamer") :: ModuleScript)

local LocalTerrainCollider = require(clientFolder:WaitForChild("LocalTerrainCollider") :: ModuleScript)
local SurfacePropStreamer = require(clientFolder:WaitForChild("SurfacePropStreamer") :: ModuleScript)
local AtmosphereController = require(clientFolder:WaitForChild("AtmosphereController") :: ModuleScript)
local AtmosphereScatterRenderer = require(clientFolder:WaitForChild("AtmosphereScatterRenderer") :: ModuleScript)
local CameraOpticsController = require(clientFolder:WaitForChild("CameraOpticsController") :: ModuleScript)
local SphericalGravityController = require(clientFolder:WaitForChild("SphericalGravityController") :: ModuleScript)
local SphericalCameraController = require(clientFolder:WaitForChild("SphericalCameraController") :: ModuleScript)
local StarshipController = require(clientFolder:WaitForChild("StarshipController") :: ModuleScript)
local ScannerController = require(clientFolder:WaitForChild("ScannerController") :: ModuleScript)
local TestingModeController = require(clientFolder:WaitForChild("TestingModeController") :: ModuleScript)

-- 3. Strict Dependency-Order Initialization
-- Phase A: Audio & HUD
AudioController.Init()
HUDController.Init({
	Inputs = inputsFolder,
	Remotes = Remotes,
	PlanetRegistry = PlanetRegistry,
	ReferenceFrameController = ReferenceFrameController,
})

-- Phase B: Orbital Reference Frame Engine (binds RenderPriority.First orbit stepper + listens to Remotes.SystemSync)
ReferenceFrameController.Init({
	PlanetRegistry = PlanetRegistry,
	OrbitalMechanics = OrbitalMechanics,
	Remotes = Remotes,
	StarshipController = StarshipController,
	TestingModeController = TestingModeController,
})

-- Phase C: Procedural Celestial Renderers
StarRenderer.Init({
	PlanetRegistry = PlanetRegistry,
	StarPhysics = StarPhysics,
	ReferenceFrameController = ReferenceFrameController,
})

PlanetQuadtreeRenderer.Init({
	PlanetRegistry = PlanetRegistry,
	SphericalPlanetMath = SphericalPlanetMath,
	AtmosphericScattering = AtmosphericScattering,
	ReferenceFrameController = ReferenceFrameController,
	StarRenderer = StarRenderer,
})

CloudRenderer.Init({
	PlanetRegistry = PlanetRegistry,
	SphericalPlanetMath = SphericalPlanetMath,
	AtmosphericScattering = AtmosphericScattering,
	ReferenceFrameController = ReferenceFrameController,
	StarRenderer = StarRenderer,
})

AsteroidBeltRenderer.Init({
	PlanetRegistry = PlanetRegistry,
	OrbitalMechanics = OrbitalMechanics,
	ReferenceFrameController = ReferenceFrameController,
})

SphericalVoxelTerrainStreamer.Init({
	PlanetRegistry = PlanetRegistry,
	SphericalPlanetMath = SphericalPlanetMath,
})

if OceanWaveRenderer then
	pcall(OceanWaveRenderer.Start, {
		PlanetRegistry = PlanetRegistry,
		SphericalPlanetMath = SphericalPlanetMath,
	})
end

-- Phase D: Planet-Local Surface Physics, Props, Atmosphere, Gravity, Camera, Ship, Scanner & Testing Console
LocalTerrainCollider.Init({
	PlanetRegistry = PlanetRegistry,
	SphericalPlanetMath = SphericalPlanetMath,
	ReferenceFrameController = ReferenceFrameController,
	StarshipController = StarshipController,
	TestingModeController = TestingModeController,
})

SurfacePropStreamer.Init({
	PlanetRegistry = PlanetRegistry,
	SphericalPlanetMath = SphericalPlanetMath,
	ReferenceFrameController = ReferenceFrameController,
	StarshipController = StarshipController,
})

AtmosphereScatterRenderer.Init({
	PlanetRegistry = PlanetRegistry,
	StarRenderer = StarRenderer,
})

AtmosphereController.Init({
	AtmosphereScatterRenderer = AtmosphereScatterRenderer,
	PlanetRegistry = PlanetRegistry,
	AtmosphericScattering = AtmosphericScattering,
	ReferenceFrameController = ReferenceFrameController,
	StarRenderer = StarRenderer,
	HUDController = HUDController,
	AudioController = AudioController,
	PlanetQuadtreeRenderer = PlanetQuadtreeRenderer,
	CloudRenderer = CloudRenderer,
	TestingModeController = TestingModeController,
})

CameraOpticsController.Init({
	PlanetRegistry = PlanetRegistry,
	StarRenderer = StarRenderer,
	AtmosphereController = AtmosphereController,
	AtmosphericScattering = AtmosphericScattering,
	ReferenceFrameController = ReferenceFrameController,
	LoadingController = LoadingController,
})

SphericalGravityController.Init({
	Inputs = inputsFolder,
	PlanetRegistry = PlanetRegistry,
	ReferenceFrameController = ReferenceFrameController,
	StarshipController = StarshipController,
	CameraController = SphericalCameraController,
	LocalTerrainCollider = LocalTerrainCollider,
	TestingModeController = TestingModeController,
})

SphericalCameraController.Init({
	Inputs = inputsFolder,
	PlanetRegistry = PlanetRegistry,
	ReferenceFrameController = ReferenceFrameController,
	StarshipController = StarshipController,
	GravityController = SphericalGravityController,
	LoadingController = LoadingController,
	TestingModeController = TestingModeController,
})

StarshipController.Init({
	Inputs = inputsFolder,
	ShipConfig = ShipConfig,
	Remotes = Remotes,
	PlanetRegistry = PlanetRegistry,
	ReferenceFrameController = ReferenceFrameController,
	HUDController = HUDController,
	AtmosphereController = AtmosphereController,
	AudioController = AudioController,
	SphericalPlanetMath = SphericalPlanetMath,
	PlanetQuadtreeRenderer = PlanetQuadtreeRenderer,
	CloudRenderer = CloudRenderer,
})

ScannerController.Init({
	Inputs = inputsFolder,
	PlanetRegistry = PlanetRegistry,
	ReferenceFrameController = ReferenceFrameController,
	Remotes = Remotes,
	HUDController = HUDController,
	StarshipController = StarshipController,
	AtmosphereController = AtmosphereController,
	AudioController = AudioController,
})

TestingModeController.Init({
	Inputs = inputsFolder,
	Remotes = Remotes,
	PlanetRegistry = PlanetRegistry,
	SphericalPlanetMath = SphericalPlanetMath,
	AtmosphericScattering = AtmosphericScattering,
	ReferenceFrameController = ReferenceFrameController,
	StarRenderer = StarRenderer,
	PlanetQuadtreeRenderer = PlanetQuadtreeRenderer,
	CloudRenderer = CloudRenderer,
	AsteroidBeltRenderer = AsteroidBeltRenderer,
	VoxelTerrainStreamer = SphericalVoxelTerrainStreamer,
	SurfacePropStreamer = SurfacePropStreamer,
	HUDController = HUDController,
	AtmosphereController = AtmosphereController,
	LoadingController = LoadingController,
	LocalTerrainCollider = LocalTerrainCollider,
	StarshipController = StarshipController,
})

-- 4. Live Solar System Regeneration Cascade (Star Class Switch / Seed Change)
local isRebuildingSystem = false

local function safeRebuild(label: string, fn: (() -> ())?)
	if not fn then
		return
	end
	local ok, err = pcall(fn)
	if not ok then
		warn(string.format("[ClientMain] SystemRegenerated rebuild error in %s: %s", label, tostring(err)))
	end
end

if PlanetRegistry.SystemRegenerated and PlanetRegistry.SystemRegenerated.Event then
	PlanetRegistry.SystemRegenerated.Event:Connect(function()
		if isRebuildingSystem then
			return
		end
		isRebuildingSystem = true

		-- Ensure newly generated bodies have exact live orbital positions before renderers rebuild
		if PlanetRegistry.StepOrbits then
			local simTime = if ReferenceFrameController and ReferenceFrameController.GetSimTime
				then ReferenceFrameController.GetSimTime()
				else 0
			pcall(function()
				PlanetRegistry.StepOrbits(simTime)
			end)
		end

		safeRebuild("StarRenderer", StarRenderer.RebuildForNewSystem)
		safeRebuild("PlanetQuadtreeRenderer", PlanetQuadtreeRenderer.RebuildForNewSystem)
		safeRebuild("CloudRenderer", CloudRenderer.RebuildForNewSystem)
		safeRebuild("AsteroidBeltRenderer", AsteroidBeltRenderer.RebuildForNewSystem)
		safeRebuild("LocalTerrainCollider", LocalTerrainCollider.RebuildForNewSystem)

		if SurfacePropStreamer.RebuildForNewSystem then
			safeRebuild("SurfacePropStreamer", SurfacePropStreamer.RebuildForNewSystem)
		elseif SurfacePropStreamer.ForceUpdateAt then
			safeRebuild("SurfacePropStreamer", function()
				local cam = workspace.CurrentCamera
				if cam then
					SurfacePropStreamer.ForceUpdateAt(cam.CFrame.Position)
				end
			end)
		end

		safeRebuild("HUDController", HUDController.RebuildForNewSystem)
		safeRebuild("CameraOpticsController", CameraOpticsController.RebuildForNewSystem)
		safeRebuild("TestingModeController", TestingModeController.RebuildForNewSystem)
		safeRebuild("ScannerController", ScannerController.RebuildForNewSystem)

		isRebuildingSystem = false
	end)
end

-- 5. Real-Time Loading Preload & Cinematic Swoop-In Reveal
task.spawn(function()
	LoadingController.RunBootSequence({
		PlanetRegistry = PlanetRegistry,
		ReferenceFrameController = ReferenceFrameController,
		StarRenderer = StarRenderer,
		PlanetQuadtreeRenderer = PlanetQuadtreeRenderer,
		CloudRenderer = CloudRenderer,
		AsteroidBeltRenderer = AsteroidBeltRenderer,
		VoxelTerrainStreamer = SphericalVoxelTerrainStreamer,
		LocalTerrainCollider = LocalTerrainCollider,
		SurfacePropStreamer = SurfacePropStreamer,
		SphericalGravityController = SphericalGravityController,
		HUDController = HUDController,
	})
end)

-- 6. Live Quadtree / Topography Streaming Status Indicator
RunService.Heartbeat:Connect(function()
	if LoadingController.IsActive() or TestingModeController.IsTestingMode() then
		return
	end
	local pending = 0
	if PlanetQuadtreeRenderer and PlanetQuadtreeRenderer.GetStats then
		local qStats = PlanetQuadtreeRenderer.GetStats()
		if type(qStats) == "table" then
			pending = (qStats.PendingSplits or qStats.PendingQueue or 0)
		end
	end
	if pending <= 0 and SphericalVoxelTerrainStreamer and SphericalVoxelTerrainStreamer.GetStats then
		local vStats = SphericalVoxelTerrainStreamer.GetStats()
		if type(vStats) == "table" then
			pending = vStats.PendingQueue or 0
		end
	end
	HUDController.SetStreamingActive(pending > 4, pending)
end)

local starLabel = if PlanetRegistry.Star then (PlanetRegistry.Star.Name .. " (" .. PlanetRegistry.Star.Classification .. ")") else "Unknown Star"
print(string.format("[ClientMain] Realistic Solar System initialized — Host Star: %s | Seed: %s", starLabel, tostring(PlanetRegistry.Seed)))

