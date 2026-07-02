-- TerrainGenerator.lua
-- Professional procedural terrain generation module for Roblox
-- Produces handcrafted-looking landscapes using layered noise and erosion simulation

local TerrainGenerator = {}

-- ============================================================
-- CONFIGURATION: All values are exposed for easy tweaking
-- ============================================================
local Config = {
	-- World extents
	WorldSize      = 1024,   -- studs, total X and Z span
	TerrainHeight  = 450,    -- maximum height in studs
	MinHeight      = 0,      -- minimum (sea level)

	-- Noise layers
	ContinentalScale = 0.0008,  -- large-scale shape (low frequency)
	MountainScale    = 0.0018,  -- mountain chains (medium frequency)
	RidgeScale       = 0.004,   -- sharp ridges
	DetailScale      = 0.012,   -- fine surface detail (high frequency)
	PlateauScale     = 0.0006,  -- plateau / mesa noise

	-- Blend weights (should roughly sum to ~1.0)
	ContinentalWeight = 0.30,
	MountainStrength  = 0.45,
	HillStrength      = 0.15,
	RidgeStrength     = 0.08,
	DetailWeight      = 0.06,

	-- Edge mountain bias: how sharply mountains rise at edges
	-- 0 = no bias, 1 = extreme edge mountains
	MountainRadius  = 0.55,     -- normalized; edge falloff starts here
	EdgeSharpness   = 3.2,      -- power curve for edge weighting

	-- Erosion / smoothing
	ErosionStrength  = 0.35,    -- 0-1, how much peaks are rounded
	SmoothingPasses  = 3,       -- number of post-generation smoothing iterations

	-- Plateau parameters
	PlateauThreshold = 0.72,    -- normalized height above which plateaus flatten
	PlateauBlend     = 0.08,    -- width of the plateau edge blend

	-- Voxel resolution step (studs between sample points).
	-- Lower = more detail but slower. Keep ≥ 4 for performance.
	Resolution = 4,

	-- Internal seed (overridden by Generate/Regenerate)
	WorldSeed = 42,
}

-- ============================================================
-- STATE
-- ============================================================
local heightMap   = {}   -- [x][z] = height in studs
local mapSamples  = 0    -- width/height in samples
local terrain     = workspace.Terrain

-- ============================================================
-- NOISE UTILITIES
-- ============================================================

-- Wraps math.noise so we can offset it with the seed and offset coords
local function noise(x, z, seed, scale)
	local sx = x * scale + seed * 13.7
	local sz = z * scale + seed * 7.3
	return math.noise(sx, sz)  -- returns [-1, 1]
end

-- Fractal Brownian Motion: stacks octaves of noise for natural complexity
local function fbm(x, z, seed, scale, octaves, lacunarity, gain)
	lacunarity = lacunarity or 2.0
	gain       = gain       or 0.5
	local value    = 0
	local amplitude = 1.0
	local frequency = 1.0
	local maxVal    = 0
	for _ = 1, octaves do
		value   = value + amplitude * noise(x, z, seed, scale * frequency)
		maxVal  = maxVal + amplitude
		amplitude = amplitude * gain
		frequency = frequency * lacunarity
	end
	return value / maxVal  -- normalize to roughly [-1, 1]
end

-- Ridge noise: |fbm| inverted — creates sharp ridge lines
local function ridgeNoise(x, z, seed, scale)
	local raw = fbm(x, z, seed, scale, 5, 2.0, 0.5)
	local ridged = 1.0 - math.abs(raw)
	return ridged * ridged  -- sharpen peaks
end

-- Smooth interpolation
local function smoothstep(edge0, edge1, t)
	t = math.max(0, math.min(1, (t - edge0) / (edge1 - edge0)))
	return t * t * (3 - 2 * t)
end

local function lerp(a, b, t)
	return a + (b - a) * t
end

-- ============================================================
-- EDGE MOUNTAIN BIAS
-- Returns 0 at center, rising to 1 at map edges
-- Shaped by EdgeSharpness to control slope of the mountain walls
-- ============================================================
local function edgeBias(nx, nz)
	-- nx, nz are in [-0.5, 0.5] normalized map space
	local dx = math.abs(nx) * 2   -- [0, 1]: 0 = center, 1 = edge X
	local dz = math.abs(nz) * 2   -- [0, 1]: 0 = center, 1 = edge Z
	local d  = math.max(dx, dz)   -- Chebyshev distance (square falloff)

	-- Remap so bias starts at MountainRadius and maxes at edge
	local t = smoothstep(Config.MountainRadius, 0.98, d)
	return math.pow(t, Config.EdgeSharpness)
end

-- ============================================================
-- CENTER PLAYABLE BIAS
-- Returns 1 at center, 0 at edges — keeps center low/traversable
-- ============================================================
local function centerBias(nx, nz)
	local dx = math.abs(nx) * 2
	local dz = math.abs(nz) * 2
	local d  = math.max(dx, dz)
	return 1.0 - smoothstep(0.0, Config.MountainRadius, d)
end

-- ============================================================
-- PLATEAU SHAPING
-- Flattens peaks above a threshold to create mesa/plateau features
-- ============================================================
local function applyPlateau(h, plateauNoise)
	-- plateauNoise selects which areas get plateaued
	if plateauNoise < 0.55 then return h end  -- most terrain skips this

	local threshold = Config.PlateauThreshold
	local blend     = Config.PlateauBlend

	if h > threshold - blend then
		local t = smoothstep(threshold - blend, threshold + blend, h)
		-- Flatten toward the threshold rather than perfectly flat
		local flatTarget = threshold + 0.02 * plateauNoise
		h = lerp(h, flatTarget, t * 0.75)
	end
	return h
end

-- ============================================================
-- EROSION SIMULATION (analytical approximation)
-- Softens peaks and widens valleys to simulate water/time erosion
-- ============================================================
local function erode(h, slope)
	local erosion = Config.ErosionStrength
	-- Round tall peaks
	if h > 0.6 then
		local peakFactor = smoothstep(0.6, 1.0, h)
		h = h - peakFactor * erosion * 0.3
	end
	-- Widen valley bottoms (slope-based carving softener)
	if h < 0.3 and slope ~= nil then
		local valleyFactor = smoothstep(0.3, 0.0, h)
		h = h + valleyFactor * (1 - slope) * erosion * 0.15
	end
	return math.max(0, math.min(1, h))
end

-- ============================================================
-- COMPUTE HEIGHT AT A SINGLE WORLD POSITION
-- Returns a normalized height [0, 1]
-- ============================================================
local function computeNormalizedHeight(wx, wz)
	local seed = Config.WorldSeed

	-- Normalized map coordinates [-0.5, 0.5]
	local nx = wx / Config.WorldSize
	local nz = wz / Config.WorldSize

	-- ── Layer 1: Continental scale (big valleys and hills) ──
	local continental = fbm(wx, wz, seed,       Config.ContinentalScale, 6, 2.0, 0.52)
	continental = continental * 0.5 + 0.5  -- remap to [0, 1]

	-- ── Layer 2: Mountain noise (strong variation) ──
	local mountainRaw = fbm(wx, wz, seed + 100, Config.MountainScale,    5, 2.1, 0.48)
	mountainRaw = mountainRaw * 0.5 + 0.5  -- [0, 1]

	-- ── Layer 3: Ridge noise (long sharp ridgelines) ──
	local ridge = ridgeNoise(wx, wz, seed + 200, Config.RidgeScale)  -- [0, 1]

	-- ── Layer 4: Fine detail ──
	local detail = fbm(wx, wz, seed + 300, Config.DetailScale, 4, 2.0, 0.45)
	detail = detail * 0.5 + 0.5  -- [0, 1]

	-- ── Layer 5: Plateau selector ──
	local plateauSel = fbm(wx, wz, seed + 400, Config.PlateauScale, 3, 2.0, 0.5)
	plateauSel = plateauSel * 0.5 + 0.5

	-- ── Edge and center bias ──
	local edge   = edgeBias(nx, nz)
	local center = centerBias(nx, nz)

	-- ── Blend mountain noise with edge bias ──
	-- At edges, mountain noise dominates.  At center, continental (hills/valleys) dominates.
	local mountain = lerp(mountainRaw * Config.HillStrength,
		mountainRaw * Config.MountainStrength,
		edge)

	-- ── Combine layers ──
	local h = 0
	h = h + continental   * Config.ContinentalWeight
	h = h + mountain
	h = h + ridge         * Config.RidgeStrength   * edge       -- ridges only on mountains
	h = h + detail        * Config.DetailWeight

	-- ── Apply edge mountain bias (lifts edges high) ──
	h = h + edge * 0.45

	-- ── Suppress center height so it stays traversable ──
	h = h * (1.0 - center * 0.4)

	-- ── Clamp to [0, 1] before plateau ──
	h = math.max(0, math.min(1, h))

	-- ── Plateau flattening ──
	h = applyPlateau(h, plateauSel)

	-- ── Erosion ──
	h = erode(h, edge)

	return math.max(0, math.min(1, h))
end

-- ============================================================
-- PUBLIC API
-- ============================================================

-- Generate heightmap samples into heightMap table
function TerrainGenerator.GenerateHeightMap()
	local size       = Config.WorldSize
	local resolution = Config.Resolution
	local half       = size / 2

	mapSamples = math.floor(size / resolution) + 1
	heightMap  = {}

	for ix = 1, mapSamples do
		heightMap[ix] = {}
		local wx = -half + (ix - 1) * resolution
		for iz = 1, mapSamples do
			local wz = -half + (iz - 1) * resolution
			local nh = computeNormalizedHeight(wx, wz)
			heightMap[ix][iz] = nh * Config.TerrainHeight
		end
	end
end

-- Material selection based on normalized height and slope steepness
local function selectMaterial(nh, slope)
	-- nh: normalized height [0, 1], slope: [0, 1] (0 = flat, 1 = vertical)
	if nh < 0.08 then
		return Enum.Material.Mud
	elseif nh < 0.18 then
		return Enum.Material.Ground
	elseif nh < 0.45 then
		if slope > 0.55 then
			return Enum.Material.Rock
		end
		return Enum.Material.Grass
	elseif nh < 0.70 then
		if slope > 0.45 then
			return Enum.Material.Rock
		end
		return Enum.Material.Grass
	elseif nh < 0.85 then
		return Enum.Material.Rock
	else
		return Enum.Material.Basalt
	end
end

-- Estimate slope magnitude using finite differences on the height map
local function estimateSlope(ix, iz)
	local maxH  = Config.TerrainHeight
	local res   = Config.Resolution

	local function safeH(x, z)
		x = math.max(1, math.min(mapSamples, x))
		z = math.max(1, math.min(mapSamples, z))
		return heightMap[x][z]
	end

	local dhdx = (safeH(ix + 1, iz) - safeH(ix - 1, iz)) / (2 * res)
	local dhdz = (safeH(ix, iz + 1) - safeH(ix, iz - 1)) / (2 * res)
	local grad  = math.sqrt(dhdx * dhdx + dhdz * dhdz)
	-- Normalize slope to roughly [0, 1] (grad > 1.5 is near vertical)
	return math.min(1, grad / 1.5)
end

-- Apply voxel terrain using FillBlock for each column
function TerrainGenerator.ApplyTerrain()
	assert(#heightMap > 0, "HeightMap not generated. Call GenerateHeightMap() first.")
	terrain:Clear()

	local resolution = Config.Resolution
	local half       = Config.WorldSize / 2

	for ix = 1, mapSamples do
		for iz = 1, mapSamples do
			local h     = heightMap[ix][iz]
			local wx    = -half + (ix - 1) * resolution
			local wz    = -half + (iz - 1) * resolution
			local nh    = h / Config.TerrainHeight
			local slope = estimateSlope(ix, iz)
			local mat   = selectMaterial(nh, slope)

			if h > 0 then
				-- FillBlock writes a box of terrain voxels
				terrain:FillBlock(
					CFrame.new(wx, h / 2, wz),
					Vector3.new(resolution, h, resolution),
					mat
				)
			end
		end
	end
end

-- Post-generation smoothing using Roblox's built-in terrain smooth tool
-- We simulate it by averaging neighbors in the heightmap and rewriting
function TerrainGenerator.SmoothTerrain()
	assert(#heightMap > 0, "HeightMap not generated.")

	for pass = 1, Config.SmoothingPasses do
		local newMap = {}
		for ix = 1, mapSamples do
			newMap[ix] = {}
			for iz = 1, mapSamples do
				local function safeH(x, z)
					x = math.max(1, math.min(mapSamples, x))
					z = math.max(1, math.min(mapSamples, z))
					return heightMap[x][z]
				end

				local center  = heightMap[ix][iz]
				local nx_h    = safeH(ix + 1, iz)
				local px_h    = safeH(ix - 1, iz)
				local nz_h    = safeH(ix, iz + 1)
				local pz_h    = safeH(ix, iz - 1)

				-- Weighted average — center weighted 50%, neighbors 50%
				-- Cliffs (large difference) are preserved by clamping the delta
				local avgNeighbor = (nx_h + px_h + nz_h + pz_h) / 4
				local delta       = avgNeighbor - center
				local maxDelta    = Config.TerrainHeight * 0.08  -- preserve cliffs above this

				if math.abs(delta) < maxDelta then
					newMap[ix][iz] = center + delta * 0.45
				else
					-- Keep the cliff shape — only gentle blend at the threshold
					newMap[ix][iz] = center + (delta / math.abs(delta)) * maxDelta * 0.2
				end
			end
		end
		heightMap = newMap
	end
end

-- Full pipeline: clear + generate + smooth + apply
function TerrainGenerator.Generate(seed)
	if seed ~= nil then
		Config.WorldSeed = seed
	end

	print("[TerrainGenerator] Generating heightmap with seed:", Config.WorldSeed)
	TerrainGenerator.GenerateHeightMap()

	print("[TerrainGenerator] Smoothing heightmap...")
	TerrainGenerator.SmoothTerrain()

	print("[TerrainGenerator] Applying terrain voxels...")
	TerrainGenerator.ApplyTerrain()

	print("[TerrainGenerator] Terrain generation complete.")
end

-- Regenerate with a new seed (supports hot-reload without restarting Studio)
function TerrainGenerator.Regenerate(seed)
	TerrainGenerator.Generate(seed)
end

-- Expose config for external tweaking
TerrainGenerator.Config = Config

return TerrainGenerator
