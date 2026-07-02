-- TerrainRunner.server.lua
-- Server-side entry point for procedural terrain generation.
-- Runs automatically when the game starts or when Studio plays.
-- To regenerate with a new seed while in Studio, call:
--   TerrainGenerator.Regenerate(newSeed)

local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Wait for Rojo/DataModel to settle
task.wait(1)

-- Load the shared TerrainGenerator module
local TerrainGenerator = require(ReplicatedStorage.Shared.TerrainGenerator)

-- ============================================================
-- Optional: override any config values here before generating
-- ============================================================
-- TerrainGenerator.Config.WorldSeed       = 99
-- TerrainGenerator.Config.MountainStrength = 0.5
-- TerrainGenerator.Config.HillStrength     = 0.15
-- TerrainGenerator.Config.ErosionStrength  = 0.4
-- TerrainGenerator.Config.SmoothingPasses  = 4
-- TerrainGenerator.Config.TerrainHeight    = 450

-- ============================================================
-- Run terrain generation
-- ============================================================
local seed = TerrainGenerator.Config.WorldSeed
print("[TerrainRunner] Starting terrain generation with seed:", seed)

local startTime = os.clock()
TerrainGenerator.Generate(seed)
local elapsed = os.clock() - startTime

print(string.format("[TerrainRunner] Terrain generation finished in %.2f seconds.", elapsed))
