# Graph Report - space-game-test  (2026-12-14)

## Corpus Check
- 43 files · ~170,035 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 2 file(s) not represented in the graph (top: (none) 2)

## Summary
- 582 nodes · 1082 edges · 34 communities (26 shown, 8 thin omitted)
- Extraction: 96% EXTRACTED · 4% INFERRED · 0% AMBIGUOUS · INFERRED: 42 edges (avg confidence: 0.85)
- Token cost: 0 input · 0 output

## Graph Freshness
- Built from commit: `80f0106f`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- Voxel Terrain Streaming
- Client Boot & System Registry
- Planet Quadtree LOD Renderer
- Floating Origin & Reference Frame
- Atmospheric Scattering & Planet Math
- HUD & Telemetry Interface
- Volumetric Cloud Field
- Server Starship Management
- Server Boot & Discovery Services
- Procedural Flora Library
- Ocean Wave Renderer
- Spherical Gravity & Locomotion
- Camera Optics & Lens Effects
- Star & Corona Renderer
- Procedural Audio Controller
- Planet & POI Builder Tools
- Asteroid Belt Renderer
- Atmospheric Sky Dome Renderer
- Surface Prop Streaming
- System Architecture Documentation
- Local Terrain Collision
- Boot & Loading Screen
- Deep Space Lighting & Atmosphere
- Spherical Camera & Foliage Fade
- Celestial Mesh & Albedo Factory
- Starship Model Builder

## God Nodes (most connected - your core abstractions)
1. `SolarSystemService.Init()` - 17 edges
2. `step()` - 14 edges
3. `buildFlora()` - 11 edges
4. `step()` - 10 edges
5. `ShipService.HandleTakeoff()` - 10 edges
6. `buildUI()` - 9 edges
7. `buildTrees()` - 9 edges
8. `SolarSystemService.RegenerateSystem()` - 9 edges
9. `stepOptics()` - 9 edges
10. `buildAllPOIs()` - 9 edges

## Surprising Connections (you probably didn't know these)
- `computePOILocalCF()` --calls--> `SphericalPlanetMath.GetTangentBasis()`  [INFERRED]
  src/ServerScriptService/Services/SolarSystemService.luau → src/ReplicatedStorage/Shared/SphericalPlanetMath.luau
- `buildPatchTexture()` --calls--> `smoothstep()`  [INFERRED]
  src/ReplicatedStorage/Client/PlanetQuadtreeRenderer.luau → src/ReplicatedStorage/Client/StarRenderer.luau
- `renderStep()` --calls--> `ScaledSpace.Place()`  [INFERRED]
  src/ReplicatedStorage/Client/PlanetQuadtreeRenderer.luau → src/ReplicatedStorage/Client/ScaledSpace.luau
- `syncWorldObjectsToOrbits()` --calls--> `PlanetRegistry.GetPlanet()`  [INFERRED]
  src/ServerScriptService/Services/SolarSystemService.luau → src/ReplicatedStorage/Shared/PlanetRegistry.luau
- `onPlayerAdded()` --calls--> `SolarSystemService.OnPlayerAdded()`  [INFERRED]
  src/ServerScriptService/ServerMain.server.luau → src/ServerScriptService/Services/SolarSystemService.luau

## Import Cycles
- None detected.

## Communities (34 total, 8 thin omitted)

### Community 0 - "Voxel Terrain Streaming"
Cohesion: 0.10
Nodes (42): applyPalette(), baseFrame(), bodyCFOf(), broadleaf(), buildFar(), buildFlora(), buildTrees(), chooseAxis() (+34 more)

### Community 1 - "Client Boot & System Registry"
Cohesion: 0.10
Nodes (28): syncInitialSystemFromAttributes(), applyGeneratedSystem(), PlanetRegistry.EvaluateFrame(), PlanetRegistry.GetBody(), PlanetRegistry.GetNearestBody(), PlanetRegistry.GetNearestPlanet(), PlanetRegistry.GetPlanet(), PlanetRegistry.RegenerateSystem() (+20 more)

### Community 2 - "Planet Quadtree LOD Renderer"
Cohesion: 0.10
Nodes (33): bakePatch(), bakeWorker(), buildPatchTexture(), chooseQuadBody(), clearBodyRigs(), clearQuadtreeFor(), desiredTexRes(), emitNode() (+25 more)

### Community 3 - "Floating Origin & Reference Frame"
Cohesion: 0.09
Nodes (15): applySystemConfig(), computeSimTime(), getActiveTimeScale(), getBodyWorldCF(), getTrackingPosition(), normalizeStarClass(), readInitialAttributes(), ReferenceFrameController.GetBodyLocalToWorld() (+7 more)

### Community 4 - "Atmospheric Scattering & Planet Math"
Cohesion: 0.10
Nodes (17): AtmosphericScattering.CoupleSurfaceAlbedo(), AtmosphericScattering.EvaluateAtSurface(), AtmosphericScattering.EvaluateOrbitalShellVertex(), finalizeColor(), hash3(), sampleCraterOctave(), sampleMicroRelief(), sampleMountainDetail() (+9 more)

### Community 5 - "HUD & Telemetry Interface"
Cohesion: 0.14
Nodes (23): addCorner(), addStroke(), buildUI(), countMapEntries(), createHintBar(), createHintChip(), formatBindingText(), formatDistance() (+15 more)

### Community 6 - "Volumetric Cloud Field"
Cohesion: 0.13
Nodes (23): buildTexture(), cellDir(), classify(), clearAll(), fbm(), givePart(), lattN(), M.Clear() (+15 more)

### Community 7 - "Server Starship Management"
Cohesion: 0.15
Nodes (28): onPlayerAdded(), onPlayerRemoving(), allocateSlot(), buildAlignedCFrame(), clientBodyLocalToWorld(), computeInitialSpawnPlacement(), easeOutQuad(), ensureShipTemplate() (+20 more)

### Community 8 - "Server Boot & Discovery Services"
Cohesion: 0.18
Nodes (20): DiscoveryService.Init(), getPlayerReferencePosition(), getSubmitScanRemote(), handleSubmitScan(), cloneProfile(), createDefaultProfile(), getKey(), getProfileSyncRemote() (+12 more)

### Community 9 - "Procedural Flora Library"
Cohesion: 0.14
Nodes (18): bake(), buildBasalt(), buildGroup(), buildOne(), finishLod(), FloraLibrary.Init(), FloraLibrary.Place(), FloraLibrary.PlaceLod() (+10 more)

### Community 10 - "Ocean Wave Renderer"
Cohesion: 0.16
Nodes (21): bodyCFOf(), buildWaves(), depthAt(), depthCell(), dkey(), gravityVisual(), hideSheet(), M.Init() (+13 more)

### Community 11 - "Spherical Gravity & Locomotion"
Cohesion: 0.15
Nodes (12): applyRigidFrameTransport(), clampAboveTerrainSurface(), findAnimId(), getCharacterMass(), getOcean(), isPaused(), loadTrack(), selectGravityBody() (+4 more)

### Community 12 - "Camera Optics & Lens Effects"
Cohesion: 0.24
Nodes (16): bakeBokehTexture(), bakeGlareTexture(), bakeStreakTexture(), createEdgeGradientFrame(), createFallbackDisc(), createOpticalImageLayer(), ensureOpticsInstances(), hideAllOverlays() (+8 more)

### Community 13 - "Star & Corona Renderer"
Cohesion: 0.16
Nodes (15): bakeAtmoGlareTexture(), buildStarRig(), clearStarRig(), computeBillboardBasis(), createAnchorPart(), fadeBodiesNearSun(), lerpNum(), rebuildCoronaTexture() (+7 more)

### Community 14 - "Procedural Audio Controller"
Cohesion: 0.15
Nodes (6): addDistortion(), addEQ(), addPitch(), addReverb(), AudioController.Init(), makeSound()

### Community 15 - "Planet & POI Builder Tools"
Cohesion: 0.31
Nodes (16): buildAegisStation(), buildAllPOIs(), buildAncientMonolith(), buildCrashedProbe(), buildCrystalCluster(), buildOrbitalShells(), buildOutpostPad(), fbm() (+8 more)

### Community 16 - "Asteroid Belt Renderer"
Cohesion: 0.25
Nodes (13): AsteroidBeltRenderer.Init(), AsteroidBeltRenderer.RebuildForNewSystem(), AsteroidBeltRenderer.SetEnabled(), computePerifocalBasis(), ensurePoolAllocated(), evaluateAsteroidWorldPos(), generateBeltCatalogue(), getCurrentSimTime() (+5 more)

### Community 17 - "Atmospheric Sky Dome Renderer"
Cohesion: 0.21
Nodes (11): buildBackdrop(), buildDome(), domeSetVertex(), ensureDomes(), M.Init(), M.Prebuild(), placeDome(), ringAngles() (+3 more)

### Community 18 - "Surface Prop Streaming"
Cohesion: 0.28
Nodes (14): applyWorldTransform(), findNearestLandableBody(), getBodyWorldCF(), hash3(), isLandableSphericalBody(), parkAll(), stepProps(), stylePropSlot() (+6 more)

### Community 19 - "System Architecture Documentation"
Cohesion: 0.23
Nodes (13): Source Architecture, Floating Origin & Scaled Space, Graphify Knowledge Graph Outputs, Persistence & Discovery, Planetary Terrain & Rendering, Procedural Solar Systems, ReplicatedStorage/Client, ReplicatedStorage/Shared (+5 more)

### Community 20 - "Local Terrain Collision"
Cohesion: 0.39
Nodes (11): applyWorldTransform(), findNearestLandableBody(), getBodyWorldCF(), getTrackedWorldPosition(), isLandableSphericalBody(), LocalTerrainCollider.ForceUpdateAt(), LocalTerrainCollider.Init(), LocalTerrainCollider.RebuildForNewSystem() (+3 more)

### Community 21 - "Boot & Loading Screen"
Cohesion: 0.29
Nodes (7): computeLivePadCFrame(), createLoadingUI(), LoadingController.RunBootSequence(), setProgress(), setStageState(), snapCharacterToLiveSpawn(), updateTelemetry()

### Community 22 - "Deep Space Lighting & Atmosphere"
Cohesion: 0.29
Nodes (6): applyProceduralDeepSpaceSkybox(), ensureLightingInstances(), fallbackEvaluateAtSurface(), multiplyColor(), scaleColor(), smoothstep()

### Community 23 - "Spherical Camera & Foliage Fade"
Cohesion: 0.40
Nodes (8): buildBasisFromUp(), clearFoliageFade(), foliageCentre(), fromToRotation(), gatherFoliage(), SphericalCameraController.Init(), stepCamera(), updateFoliageFade()

### Community 24 - "Celestial Mesh & Albedo Factory"
Cohesion: 0.44
Nodes (7): buildOctantDisplacedGlobe(), buildPlanetAlbedoMap(), buildSingleDisplacedGlobe(), CelestialMeshFactory.BuildPlanetAlbedoAsync(), CelestialMeshFactory.CreateAsteroidArchetypes(), clamp01(), safeRequireShared()

### Community 25 - "Starship Model Builder"
Cohesion: 0.60
Nodes (5): createMFDGui(), createRigidWeld(), makePart(), makePivot(), makeScreenText()

## Knowledge Gaps
- **2 isolated node(s):** `Graphify Knowledge Graph Outputs`, `Vanguard MK-II Starship`
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 119 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **8 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `onPlayerAdded()` connect `Server Starship Management` to `Server Boot & Discovery Services`, `Client Boot & System Registry`?**
  _High betweenness centrality (0.033) - this node is a cross-community bridge._
- **Are the 4 inferred relationships involving `SolarSystemService.Init()` (e.g. with `PlanetRegistry.GetBody()` and `PlanetRegistry.RegenerateSystem()`) actually correct?**
  _`SolarSystemService.Init()` has 4 INFERRED edges - model-reasoned connections that need verification._
- **What connects `Graphify Knowledge Graph Outputs`, `Vanguard MK-II Starship` to the rest of the system?**
  _2 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `Voxel Terrain Streaming` be split into smaller, more focused modules?**
  _Cohesion score 0.09805735430157261 - nodes in this community are weakly interconnected._
- **Why does `SolarSystemService.OnPlayerAdded()` connect `Client Boot & System Registry` to `Server Starship Management`?**
  _High betweenness centrality (0.017) - this node is a cross-community bridge._
- **Should `Client Boot & System Registry` be split into smaller, more focused modules?**
  _Cohesion score 0.10104529616724739 - nodes in this community are weakly interconnected._
- **Should `Planet Quadtree LOD Renderer` be split into smaller, more focused modules?**
  _Cohesion score 0.1021021021021021 - nodes in this community are weakly interconnected._