# Space Game Test (Roblox)

A large-scale, physically-grounded procedural space exploration game built in Roblox Luau.

- **Roblox Place ID:** `91611882256319`
- **Universe ID:** `10781962112`
- **Language:** Luau (`--!strict`)

## Architecture

```
src/
├── ReplicatedStorage/
│   ├── Client/          # Client controllers, scaled-space renderers, quadtree/voxel terrain, HUD, flight & gravity
│   └── Shared/          # Astrophysics constants, orbital mechanics, atmospheric scattering, system generator, remotes
└── ServerScriptService/
    ├── ServerMain.server.luau
    ├── Services/        # SolarSystemService, ShipService, ProfileService, DiscoveryService
    └── Tools/           # PlanetBuilder, ShipModelBuilder
```

### Core Systems
- **Procedural Solar Systems (`SystemGenerator`, `StarPhysics`, `OrbitalMechanics`):** Seeded double-precision Keplerian orbits, spectral star classes (O–M), rocky planets, moons, and gas/ice giants.
- **Floating Origin & Scaled Space (`ReferenceFrameController`, `ScaledSpace`):** Camera-relative homothetic depth compression and floating-origin recentering so planetary scales (32,800+ stud diameters, 1.5M+ stud AU) render cleanly inside Roblox engine limits.
- **Planetary Terrain & Rendering (`PlanetQuadtreeRenderer`, `SphericalVoxelTerrainStreamer`, `OceanWaveRenderer`, `AtmosphereScatterRenderer`, `VolumetricCloudField`, `StarRenderer`, `FloraLibrary`, `SurfacePropStreamer`):** Spherical quadtree LOD meshes, local voxel terrain streaming, Rayleigh/Mie atmospheric scattering, volumetric clouds, and surface flora.
- **Starship & Spherical Gravity (`StarshipController`, `SphericalGravityController`, `SphericalCameraController`, `ShipService`, `ShipConfig`):** Vanguard MK-II flight envelope, atmospheric re-entry heating, landing gear/canopy animations, and seamless surface-to-orbit transitions.
- **Persistence & Discovery (`ProfileService`, `DiscoveryService`, `ScannerController`, `HUDController`):** DataStore-backed player profiles, planetary/POI scanning, and HUD telemetry.

## Rojo & Graphify

- **Rojo:** `default.project.json` maps `src/ReplicatedStorage` and `src/ServerScriptService` directly into Roblox Studio.
- **Graphify:** Knowledge graph outputs live in `graphify-out/` (`graph.json`, `GRAPH_REPORT.md`, `graph.html`).
