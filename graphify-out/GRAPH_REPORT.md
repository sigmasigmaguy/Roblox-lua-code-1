# Graph Report - space-game-test  (2026-12-15)

## Corpus Check
- 56 files · ~223,836 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 2 file(s) not represented in the graph (top: (none) 2)

## Summary
- 725 nodes · 1302 edges · 42 communities (33 shown, 9 thin omitted)
- Extraction: 95% EXTRACTED · 5% INFERRED · 0% AMBIGUOUS · INFERRED: 63 edges (avg confidence: 0.85)
- Token cost: 0 input · 0 output

## Graph Freshness
- Built from commit: `83c0ac5d`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- SphericalVoxelTerrainStreamer.luau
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
- GalaxyMapController.luau
- clamp01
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
- WeatherController.luau
- Starship Model Builder
- ClimateEffectsController.luau
- ShipDownwash.luau
- GalacticSkyBaker.luau
- RingParticleField.luau
- PlanetPhysics.luau
- CloudSunShafts.luau
- PlanetWind.luau
- RingPhysics.luau

## God Nodes (most connected - your core abstractions)
1. `clamp01()` - 22 edges
2. `SolarSystemService.Init()` - 17 edges
3. `step()` - 13 edges
4. `step()` - 12 edges
5. `buildUI()` - 12 edges
6. `stepOptics()` - 11 edges
7. `ShipService.HandleTakeoff()` - 10 edges
8. `SolarSystemService.RegenerateSystem()` - 9 edges
9. `buildAllPOIs()` - 9 edges
10. `AsteroidBeltRenderer.Init()` - 9 edges

## Surprising Connections (you probably didn't know these)
- `computePOILocalCF()` --calls--> `SphericalPlanetMath.GetTangentBasis()`  [INFERRED]
  src/ServerScriptService/Services/SolarSystemService.luau → src/ReplicatedStorage/Shared/SphericalPlanetMath.luau
- `smoothstep()` --calls--> `clamp01()`  [INFERRED]
  src/ReplicatedStorage/Client/CloudRenderer.luau → src/ReplicatedStorage/Client/CelestialMeshFactory.luau
- `syncWorldObjectsToOrbits()` --calls--> `PlanetRegistry.GetPlanet()`  [INFERRED]
  src/ServerScriptService/Services/SolarSystemService.luau → src/ReplicatedStorage/Shared/PlanetRegistry.luau
- `onPlayerAdded()` --calls--> `SolarSystemService.OnPlayerAdded()`  [INFERRED]
  src/ServerScriptService/ServerMain.server.luau → src/ServerScriptService/Services/SolarSystemService.luau
- `buildPatchTexture()` --calls--> `clamp01()`  [INFERRED]
  src/ReplicatedStorage/Client/PlanetQuadtreeRenderer.luau → src/ReplicatedStorage/Client/CelestialMeshFactory.luau

## Import Cycles
- None detected.

## Communities (42 total, 9 thin omitted)

### Community 0 - "SphericalVoxelTerrainStreamer.luau"
Cohesion: 0.12
Nodes (21): applyPalette(), baseFrame(), blocked(), bodyCFOf(), broadleaf(), buildTrees(), conifer(), ensureCone() (+13 more)

### Community 1 - "Client Boot & System Registry"
Cohesion: 0.12
Nodes (28): syncInitialSystemFromAttributes(), applyGeneratedSystem(), PlanetRegistry.EvaluateFrame(), PlanetRegistry.GetBody(), PlanetRegistry.GetNearestBody(), PlanetRegistry.GetNearestPlanet(), PlanetRegistry.GetPlanet(), PlanetRegistry.RegenerateSystem() (+20 more)

### Community 2 - "Planet Quadtree LOD Renderer"
Cohesion: 0.08
Nodes (35): getStarData(), smoothstep(), bakePatch(), bakeWorker(), buildPatchTexture(), chooseQuadBody(), clearBodyRigs(), clearQuadtreeFor() (+27 more)

### Community 3 - "Floating Origin & Reference Frame"
Cohesion: 0.09
Nodes (15): applySystemConfig(), computeSimTime(), getActiveTimeScale(), getBodyWorldCF(), getTrackingPosition(), normalizeStarClass(), readInitialAttributes(), ReferenceFrameController.GetBodyLocalToWorld() (+7 more)

### Community 4 - "Atmospheric Scattering & Planet Math"
Cohesion: 0.08
Nodes (21): AtmosphericScattering.CoupleSurfaceAlbedo(), AtmosphericScattering.EvaluateAtSurface(), AtmosphericScattering.EvaluateOrbitalShellVertex(), finalizeColor(), hash3(), sampleCraterOctave(), sampleMicroRelief(), sampleMountainDetail() (+13 more)

### Community 5 - "HUD & Telemetry Interface"
Cohesion: 0.14
Nodes (23): addCorner(), addStroke(), buildUI(), countMapEntries(), createHintBar(), createHintChip(), formatBindingText(), formatDistance() (+15 more)

### Community 6 - "Volumetric Cloud Field"
Cohesion: 0.13
Nodes (23): buildTexture(), cellDir(), classify(), clearAll(), fbm(), givePart(), lattN(), M.Clear() (+15 more)

### Community 7 - "Server Starship Management"
Cohesion: 0.21
Nodes (26): allocateSlot(), buildAlignedCFrame(), clientBodyLocalToWorld(), computeInitialSpawnPlacement(), easeOutQuad(), ensureShipTemplate(), getBodyById(), getBodyVelocity() (+18 more)

### Community 8 - "Server Boot & Discovery Services"
Cohesion: 0.17
Nodes (18): onPlayerAdded(), onPlayerRemoving(), handleSubmitScan(), cloneProfile(), createDefaultProfile(), getKey(), getProfileSyncRemote(), ProfileService.AddUnits() (+10 more)

### Community 9 - "Procedural Flora Library"
Cohesion: 0.14
Nodes (18): bake(), buildBasalt(), buildGroup(), buildOne(), finishLod(), FloraLibrary.Init(), FloraLibrary.Place(), FloraLibrary.PlaceLod() (+10 more)

### Community 10 - "Ocean Wave Renderer"
Cohesion: 0.12
Nodes (26): bodyCFOf(), buildWaves(), depthAt(), depthCell(), dkey(), downwashDimple(), gravityVisual(), hideSheet() (+18 more)

### Community 11 - "Spherical Gravity & Locomotion"
Cohesion: 0.15
Nodes (12): applyRigidFrameTransport(), clampAboveTerrainSurface(), findAnimId(), getCharacterMass(), getOcean(), isPaused(), loadTrack(), selectGravityBody() (+4 more)

### Community 12 - "GalaxyMapController.luau"
Cohesion: 0.20
Nodes (17): addCorner(), addStroke(), buildHeroPools(), buildUI(), ensureBakedSprites(), formatTemp(), GalaxyMapController.Close(), GalaxyMapController.Init() (+9 more)

### Community 13 - "clamp01"
Cohesion: 0.09
Nodes (40): bakeBokehTexture(), bakeGlareTexture(), bakeStreakTexture(), createEdgeGradientFrame(), createFallbackDisc(), createOpticalImageLayer(), ensureOpticsInstances(), hideAllOverlays() (+32 more)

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
Cohesion: 0.18
Nodes (13): buildBackdrop(), buildDome(), domeSetVertex(), ensureDomes(), M.Init(), M.Prebuild(), overcastGrey(), placeDome() (+5 more)

### Community 18 - "Surface Prop Streaming"
Cohesion: 0.23
Nodes (16): applyWorldTransform(), findNearestLandableBody(), getBodyWorldCF(), hash3(), isLandableSphericalBody(), parkAll(), shadeCol(), stepProps() (+8 more)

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

### Community 24 - "WeatherController.luau"
Cohesion: 0.21
Nodes (11): buildGlowShell(), boltPoints(), build(), drawBolt(), emitter(), fogColour(), makePart(), sample() (+3 more)

### Community 25 - "Starship Model Builder"
Cohesion: 0.60
Nodes (5): createMFDGui(), createRigidWeld(), makePart(), makePivot(), makeScreenText()

### Community 26 - "ClimateEffectsController.luau"
Cohesion: 0.13
Nodes (21): addEmitter(), build(), clearGlowShells(), ClimateEffectsController.GetState(), ClimateEffectsController.Init(), ClimateEffectsController.SetEnabled(), evaluate(), idle() (+13 more)

### Community 34 - "ShipDownwash.luau"
Cohesion: 0.20
Nodes (21): bendFlora(), findSurface(), gatherFlora(), getHull(), isPlant(), kickFor(), layoutRing(), M.Init() (+13 more)

### Community 35 - "GalacticSkyBaker.luau"
Cohesion: 0.24
Nodes (8): addPixel(), clearRobloxFakeStars(), dirToFaceUV(), ensureFaceImages(), ensureSkyCube(), GalacticSkyBaker.BakeForStarIndex(), GalacticSkyBaker.Init(), GalacticSkyBaker.RebuildForNewSystem()

### Community 36 - "RingParticleField.luau"
Cohesion: 0.33
Nodes (8): buildCell(), releaseAll(), releaseCell(), ringFrame(), RingParticleField.Init(), RingParticleField.RebuildForNewSystem(), RingParticleField.SetEnabled(), step()

### Community 37 - "PlanetPhysics.luau"
Cohesion: 0.22
Nodes (3): clamp01(), smoothstep(), tauN2CH4()

### Community 38 - "CloudSunShafts.luau"
Cohesion: 0.43
Nodes (6): atmoLookup(), buildImage(), getCard(), M.Init(), M.Update(), smoothstep()

### Community 40 - "RingPhysics.luau"
Cohesion: 0.38
Nodes (4): RingPhysics.Get(), RingPhysics.TauAt(), RingPhysics.TintAt(), smoothstep()

## Knowledge Gaps
- **2 isolated node(s):** `Graphify Knowledge Graph Outputs`, `Vanguard MK-II Starship`
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 155 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **9 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `onPlayerAdded()` connect `Server Boot & Discovery Services` to `Client Boot & System Registry`, `Server Starship Management`?**
  _High betweenness centrality (0.029) - this node is a cross-community bridge._
- **Are the 17 inferred relationships involving `clamp01()` (e.g. with `bakeBokehTexture()` and `bakeGlareTexture()`) actually correct?**
  _`clamp01()` has 17 INFERRED edges - model-reasoned connections that need verification._
- **What connects `Graphify Knowledge Graph Outputs`, `Vanguard MK-II Starship` to the rest of the system?**
  _2 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `SphericalVoxelTerrainStreamer.luau` be split into smaller, more focused modules?**
  _Cohesion score 0.12433862433862433 - nodes in this community are weakly interconnected._
- **Why does `syncInitialSystemFromAttributes()` connect `Client Boot & System Registry` to `GalacticSkyBaker.luau`?**
  _High betweenness centrality (0.023) - this node is a cross-community bridge._
- **Are the 4 inferred relationships involving `SolarSystemService.Init()` (e.g. with `PlanetRegistry.GetBody()` and `PlanetRegistry.RegenerateSystem()`) actually correct?**
  _`SolarSystemService.Init()` has 4 INFERRED edges - model-reasoned connections that need verification._
- **Should `Client Boot & System Registry` be split into smaller, more focused modules?**
  _Cohesion score 0.11806543385490754 - nodes in this community are weakly interconnected._