--!strict

-- Data-driven Biome & Map Presentation Registry mapping ActId (Act1_Forest, Act2_Dungeon,
-- plus future Vigil DLC acts with a guaranteed Default fallback) to physical 2.5D room dimensions,
-- arena pools, camera framing defaults, atmosphere/lighting presets, and matte graybox palettes.

local ContentIds = require(script.Parent.Parent.Config.ContentIds)

export type ArenaNodeType = "Start" | "Combat" | "Elite" | "Event" | "Puzzle" | "Campfire" | "Boss"

export type ArenaPoolMap = {
	Start: { string },
	Combat: { string },
	Elite: { string },
	Event: { string },
	Puzzle: { string },
	Campfire: { string },
	Boss: { string },
}

export type RoomDimensions = {
	LengthX: number,
	DepthZ: number,
	ElevationVariants: { number },
	SpawnSpreadZ: number,
	WallPadding: number,
}

export type RoomDimensionsMap = {
	Start: RoomDimensions,
	Combat: RoomDimensions,
	Elite: RoomDimensions,
	Event: RoomDimensions,
	Puzzle: RoomDimensions,
	Campfire: RoomDimensions,
	Boss: RoomDimensions,
}

export type CameraPresetId = "SteepIso25D" | "Side25D"

export type CameraDefaults = {
	OffsetZ: number,
	HeightY: number,
	LookAheadX: number,
	LookAheadZ: number,
	Fov: number,
	PitchLookOffsetY: number,
}

export type AtmospherePreset = {
	ClockTime: number,
	Brightness: number,
	Ambient: Color3,
	OutdoorAmbient: Color3,
	ColorShift_Top: Color3,
	FogColor: Color3,
	AtmosphereDensity: number,
	AtmosphereHaze: number,
	AtmosphereColor: Color3,
	AtmosphereDecay: Color3,
	ColorCorrectionSaturation: number,
	ColorCorrectionContrast: number,
	ColorCorrectionTint: Color3,
}

export type GrayboxPalette = {
	FloorColor: Color3,
	FloorMaterial: Enum.Material,
	LaneTrimColor: Color3,
	TrailColor: Color3,
	TrailMaterial: Enum.Material,
	LedgeColor: Color3,
	LedgeMaterial: Enum.Material,
	BackdropPrimaryColor: Color3,
	BackdropSecondaryColor: Color3,
	BackdropMaterial: Enum.Material,
	AccentColor: Color3,
	StyleTag: "Forest" | "Dungeon" | "Default",
}

export type BiomePresentationDef = {
	ActId: string,
	DisplayName: string,
	ArenaPools: ArenaPoolMap,
	RoomDimensions: RoomDimensionsMap,
	CameraDefaults: CameraDefaults,
	Side25DCameraDefaults: CameraDefaults?,
	Atmosphere: AtmospherePreset,
	Palette: GrayboxPalette,
}

local DEFAULT_ACT_ID = "Default"
local ACT2_DUNGEON_ID = "Act2_Dungeon"
local DEFAULT_CAMERA_PRESET: CameraPresetId = "SteepIso25D"
local SIDE_25D_CAMERA_PRESET: CameraPresetId = "Side25D"

local DEFAULT_STEEP_ISO_CAMERA: CameraDefaults = {
	OffsetZ = 28,
	HeightY = 34,
	LookAheadX = 3.0,
	LookAheadZ = 2.2,
	Fov = 46,
	PitchLookOffsetY = 1.5,
}

local DEFAULT_SIDE_25D_CAMERA: CameraDefaults = {
	OffsetZ = 34,
	HeightY = 15.5,
	LookAheadX = 4.5,
	LookAheadZ = 0.8,
	Fov = 54,
	PitchLookOffsetY = 2.0,
}

local CAMERA_PRESETS: { [CameraPresetId]: CameraDefaults } = {
	SteepIso25D = DEFAULT_STEEP_ISO_CAMERA,
	Side25D = DEFAULT_SIDE_25D_CAMERA,
}

local VALID_NODE_TYPES: { [string]: ArenaNodeType } = {
	Start = "Start",
	Combat = "Combat",
	Elite = "Elite",
	Event = "Event",
	Puzzle = "Puzzle",
	Campfire = "Campfire",
	Boss = "Boss",
}
table.freeze(VALID_NODE_TYPES)

local function makeDims(
	lengthX: number,
	depthZ: number,
	elevationVariants: { number },
	spawnSpreadZ: number,
	wallPadding: number
): RoomDimensions
	return {
		LengthX = lengthX,
		DepthZ = depthZ,
		ElevationVariants = elevationVariants,
		SpawnSpreadZ = spawnSpreadZ,
		WallPadding = wallPadding,
	}
end

local ACT1_FOREST_BIOME: BiomePresentationDef = {
	ActId = ContentIds.Acts.Act1_Forest,
	DisplayName = "The Whispering Canopy",
	ArenaPools = {
		Start = { "Forest_Start_Clearing" },
		Combat = {
			"Forest_Combat_ThicketPath",
			"Forest_Combat_MossBridge",
			"Forest_Combat_RootHollow",
		},
		Elite = {
			"Forest_Elite_BrambleGlade",
			"Forest_Elite_StoneRidge",
		},
		Event = {
			"Forest_Event_WhisperingGrove",
			"Forest_Event_ShrineClearing",
		},
		Puzzle = {
			"Forest_Puzzle_MonolithCircle",
			"Forest_Puzzle_SundialTerrace",
		},
		Campfire = { "Forest_Campfire_HollowHearth" },
		Boss = { "Forest_Boss_CanopySanctum" },
	},
	RoomDimensions = {
		Start = makeDims(56, 40, { 0, 4.8 }, 24, 4),
		Combat = makeDims(72, 52, { 0, 4.8 }, 34, 5),
		Elite = makeDims(82, 58, { 0, 4.8, 5.4 }, 38, 5),
		Event = makeDims(58, 44, { 0 }, 24, 4),
		Puzzle = makeDims(58, 44, { 0 }, 24, 4),
		Campfire = makeDims(58, 44, { 0 }, 24, 4),
		Boss = makeDims(82, 58, { 0, 5.0 }, 40, 5),
	},
	-- Steep Isometric 2.5D (~49.3° downward pitch from +Z looking toward -Z; 1:1 WASD screen axes).
	CameraDefaults = {
		OffsetZ = 28,
		HeightY = 34,
		LookAheadX = 3.0,
		LookAheadZ = 2.2,
		Fov = 46,
		PitchLookOffsetY = 1.5,
	},
	Side25DCameraDefaults = {
		OffsetZ = 34,
		HeightY = 15.5,
		LookAheadX = 4.5,
		LookAheadZ = 0.8,
		Fov = 54,
		PitchLookOffsetY = 2.0,
	},
	-- Washed-out, matte overcast twilight forest (low saturation, muted slate-moss fog, soft dusk light).
	Atmosphere = {
		ClockTime = 17.4,
		Brightness = 1.55,
		Ambient = Color3.fromRGB(64, 72, 70),
		OutdoorAmbient = Color3.fromRGB(98, 108, 104),
		ColorShift_Top = Color3.fromRGB(168, 180, 174),
		FogColor = Color3.fromRGB(108, 118, 114),
		AtmosphereDensity = 0.34,
		AtmosphereHaze = 2.2,
		AtmosphereColor = Color3.fromRGB(122, 134, 128),
		AtmosphereDecay = Color3.fromRGB(82, 92, 90),
		ColorCorrectionSaturation = -0.24,
		ColorCorrectionContrast = 0.06,
		ColorCorrectionTint = Color3.fromRGB(238, 244, 240),
	},
	Palette = {
		FloorColor = Color3.fromRGB(78, 86, 76),
		FloorMaterial = Enum.Material.Slate,
		LaneTrimColor = Color3.fromRGB(94, 102, 90),
		TrailColor = Color3.fromRGB(88, 84, 76),
		TrailMaterial = Enum.Material.Pebble,
		LedgeColor = Color3.fromRGB(92, 98, 94),
		LedgeMaterial = Enum.Material.Cobblestone,
		BackdropPrimaryColor = Color3.fromRGB(62, 68, 60),
		BackdropSecondaryColor = Color3.fromRGB(74, 84, 72),
		BackdropMaterial = Enum.Material.Slate,
		AccentColor = Color3.fromRGB(116, 178, 146),
		StyleTag = "Forest",
	},
}

local ACT2_DUNGEON_BIOME: BiomePresentationDef = {
	ActId = ACT2_DUNGEON_ID,
	DisplayName = "The Sunken Ossuary",
	ArenaPools = {
		Start = { "Dungeon_Start_Vestibule" },
		Combat = {
			"Dungeon_Combat_CryptHall",
			"Dungeon_Combat_CisternWalk",
			"Dungeon_Combat_OssuaryLane",
		},
		Elite = {
			"Dungeon_Elite_VaultedNave",
			"Dungeon_Elite_SunkenChancel",
		},
		Event = {
			"Dungeon_Event_ReliquaryAlcove",
			"Dungeon_Event_CandleShrine",
		},
		Puzzle = {
			"Dungeon_Puzzle_SigilChamber",
			"Dungeon_Puzzle_WardenGallery",
		},
		Campfire = { "Dungeon_Campfire_BrazierAlcove" },
		Boss = { "Dungeon_Boss_SovereignCatacomb" },
	},
	RoomDimensions = {
		Start = makeDims(54, 38, { 0, 5.0 }, 22, 4),
		Combat = makeDims(68, 48, { 0, 5.2 }, 30, 5),
		Elite = makeDims(78, 54, { 0, 5.0, 5.8 }, 34, 5),
		Event = makeDims(56, 42, { 0 }, 22, 4),
		Puzzle = makeDims(56, 42, { 0 }, 22, 4),
		Campfire = makeDims(56, 42, { 0 }, 22, 4),
		Boss = makeDims(80, 56, { 0, 5.2 }, 36, 5),
	},
	-- Steep Isometric 2.5D (~49.7° downward pitch, slightly tighter crypt framing).
	CameraDefaults = {
		OffsetZ = 26,
		HeightY = 32,
		LookAheadX = 2.8,
		LookAheadZ = 2.0,
		Fov = 45,
		PitchLookOffsetY = 1.4,
	},
	Side25DCameraDefaults = {
		OffsetZ = 31,
		HeightY = 14.5,
		LookAheadX = 4.0,
		LookAheadZ = 0.8,
		Fov = 52,
		PitchLookOffsetY = 1.8,
	},
	-- Deeper muted stone-shadow crypt (darker ambient, cool charcoal haze, crisp readability).
	Atmosphere = {
		ClockTime = 20.5,
		Brightness = 1.25,
		Ambient = Color3.fromRGB(46, 52, 62),
		OutdoorAmbient = Color3.fromRGB(66, 74, 88),
		ColorShift_Top = Color3.fromRGB(132, 146, 168),
		FogColor = Color3.fromRGB(58, 64, 76),
		AtmosphereDensity = 0.42,
		AtmosphereHaze = 2.8,
		AtmosphereColor = Color3.fromRGB(72, 80, 96),
		AtmosphereDecay = Color3.fromRGB(40, 44, 54),
		ColorCorrectionSaturation = -0.28,
		ColorCorrectionContrast = 0.14,
		ColorCorrectionTint = Color3.fromRGB(228, 236, 248),
	},
	Palette = {
		FloorColor = Color3.fromRGB(66, 70, 78),
		FloorMaterial = Enum.Material.Concrete,
		LaneTrimColor = Color3.fromRGB(82, 88, 98),
		TrailColor = Color3.fromRGB(58, 62, 70),
		TrailMaterial = Enum.Material.Cobblestone,
		LedgeColor = Color3.fromRGB(84, 88, 98),
		LedgeMaterial = Enum.Material.Slate,
		BackdropPrimaryColor = Color3.fromRGB(48, 52, 60),
		BackdropSecondaryColor = Color3.fromRGB(60, 66, 76),
		BackdropMaterial = Enum.Material.Concrete,
		AccentColor = Color3.fromRGB(122, 178, 224),
		StyleTag = "Dungeon",
	},
}

local DEFAULT_BIOME: BiomePresentationDef = {
	ActId = DEFAULT_ACT_ID,
	DisplayName = "Vigil Expanse",
	ArenaPools = {
		Start = { "Default_Start_Clearing" },
		Combat = {
			"Default_Combat_LaneA",
			"Default_Combat_LaneB",
		},
		Elite = { "Default_Elite_Arena" },
		Event = { "Default_Event_Shrine" },
		Puzzle = { "Default_Puzzle_Chamber" },
		Campfire = { "Default_Campfire_Rest" },
		Boss = { "Default_Boss_Sanctum" },
	},
	RoomDimensions = {
		Start = makeDims(56, 40, { 0, 4.8 }, 24, 4),
		Combat = makeDims(72, 52, { 0, 4.8 }, 34, 5),
		Elite = makeDims(82, 58, { 0, 4.8, 5.4 }, 38, 5),
		Event = makeDims(58, 44, { 0 }, 24, 4),
		Puzzle = makeDims(58, 44, { 0 }, 24, 4),
		Campfire = makeDims(58, 44, { 0 }, 24, 4),
		Boss = makeDims(82, 58, { 0, 5.0 }, 40, 5),
	},
	CameraDefaults = {
		OffsetZ = 28,
		HeightY = 34,
		LookAheadX = 3.0,
		LookAheadZ = 2.2,
		Fov = 46,
		PitchLookOffsetY = 1.5,
	},
	Side25DCameraDefaults = {
		OffsetZ = 33,
		HeightY = 15.0,
		LookAheadX = 4.5,
		LookAheadZ = 0.8,
		Fov = 54,
		PitchLookOffsetY = 2.0,
	},
	Atmosphere = {
		ClockTime = 18.0,
		Brightness = 1.4,
		Ambient = Color3.fromRGB(58, 64, 72),
		OutdoorAmbient = Color3.fromRGB(86, 94, 104),
		ColorShift_Top = Color3.fromRGB(154, 166, 178),
		FogColor = Color3.fromRGB(88, 96, 106),
		AtmosphereDensity = 0.36,
		AtmosphereHaze = 2.4,
		AtmosphereColor = Color3.fromRGB(102, 112, 124),
		AtmosphereDecay = Color3.fromRGB(64, 70, 80),
		ColorCorrectionSaturation = -0.22,
		ColorCorrectionContrast = 0.09,
		ColorCorrectionTint = Color3.fromRGB(236, 240, 246),
	},
	Palette = {
		FloorColor = Color3.fromRGB(76, 80, 86),
		FloorMaterial = Enum.Material.Concrete,
		LaneTrimColor = Color3.fromRGB(94, 98, 106),
		TrailColor = Color3.fromRGB(68, 72, 78),
		TrailMaterial = Enum.Material.Slate,
		LedgeColor = Color3.fromRGB(90, 96, 104),
		LedgeMaterial = Enum.Material.Cobblestone,
		BackdropPrimaryColor = Color3.fromRGB(58, 62, 68),
		BackdropSecondaryColor = Color3.fromRGB(70, 76, 84),
		BackdropMaterial = Enum.Material.Slate,
		AccentColor = Color3.fromRGB(130, 198, 224),
		StyleTag = "Default",
	},
}

local _biomesByActId: { [string]: BiomePresentationDef } = {
	[ContentIds.Acts.Act1_Forest] = ACT1_FOREST_BIOME,
	[ACT2_DUNGEON_ID] = ACT2_DUNGEON_BIOME,
	[DEFAULT_ACT_ID] = DEFAULT_BIOME,
}

local function normalizeNodeType(nodeType: string?): ArenaNodeType
	if nodeType ~= nil then
		local valid = VALID_NODE_TYPES[nodeType]
		if valid ~= nil then
			return valid
		end
	end
	return "Combat"
end

-- Deterministic 31-bit FNV-1a string hash for repeatable ArenaId picks across sessions.
local function hashStringDeterministic(input: string, seed: number): number
	local hash = bit32.bxor(2166136261, bit32.band(math.floor(seed), 0xFFFFFFFF))
	for i = 1, #input do
		hash = bit32.bxor(hash, string.byte(input, i))
		-- Keep arithmetic exact inside 53-bit double precision before masking to 32-bit.
		hash = bit32.band(hash * 16777619, 0x7FFFFFFF)
	end
	return hash
end

local function lookupPool(pools: ArenaPoolMap, nodeType: ArenaNodeType): { string }
	if nodeType == "Start" then
		return pools.Start
	elseif nodeType == "Combat" then
		return pools.Combat
	elseif nodeType == "Elite" then
		return pools.Elite
	elseif nodeType == "Event" then
		return pools.Event
	elseif nodeType == "Puzzle" then
		return pools.Puzzle
	elseif nodeType == "Campfire" then
		return pools.Campfire
	else
		return pools.Boss
	end
end

local function lookupRoomDimensions(dimsMap: RoomDimensionsMap, nodeType: ArenaNodeType): RoomDimensions
	if nodeType == "Start" then
		return dimsMap.Start
	elseif nodeType == "Combat" then
		return dimsMap.Combat
	elseif nodeType == "Elite" then
		return dimsMap.Elite
	elseif nodeType == "Event" then
		return dimsMap.Event
	elseif nodeType == "Puzzle" then
		return dimsMap.Puzzle
	elseif nodeType == "Campfire" then
		return dimsMap.Campfire
	else
		return dimsMap.Boss
	end
end

local BiomePresentationRegistry = {}

BiomePresentationRegistry.DefaultActId = DEFAULT_ACT_ID
BiomePresentationRegistry.Act2DungeonId = ACT2_DUNGEON_ID
BiomePresentationRegistry.DefaultCameraPreset = DEFAULT_CAMERA_PRESET
BiomePresentationRegistry.Side25DCameraPreset = SIDE_25D_CAMERA_PRESET
BiomePresentationRegistry.CameraPresets = CAMERA_PRESETS

function BiomePresentationRegistry:RegisterBiome(actId: string, def: BiomePresentationDef): ()
	assert(typeof(actId) == "string" and actId ~= "", "RegisterBiome requires a non-empty actId")
	_biomesByActId[actId] = def
end

function BiomePresentationRegistry:ResolveBiomeId(actId: string?, actIndex: number?): string
	if actId ~= nil and actId ~= "" then
		-- When descending past Act 1 before a dedicated Act2_Dungeon ActDef exists in ContentRegistry,
		-- automatically shift Act1_Forest + ActIndex>=2 into Act2_Dungeon presentation.
		if actId == ContentIds.Acts.Act1_Forest and actIndex ~= nil and actIndex >= 2 then
			return ACT2_DUNGEON_ID
		end
		if _biomesByActId[actId] ~= nil then
			return actId
		end
		return DEFAULT_ACT_ID
	end

	if actIndex ~= nil then
		if actIndex <= 1 then
			return ContentIds.Acts.Act1_Forest
		elseif actIndex == 2 then
			return ACT2_DUNGEON_ID
		end
	end

	return DEFAULT_ACT_ID
end

function BiomePresentationRegistry:GetBiome(actId: string?, actIndex: number?): BiomePresentationDef
	local resolvedId = BiomePresentationRegistry:ResolveBiomeId(actId, actIndex)
	return _biomesByActId[resolvedId] or DEFAULT_BIOME
end

function BiomePresentationRegistry:GetArenaPool(actId: string?, nodeType: string?, actIndex: number?): { string }
	local biome = BiomePresentationRegistry:GetBiome(actId, actIndex)
	local pool = lookupPool(biome.ArenaPools, normalizeNodeType(nodeType))
	if #pool > 0 then
		return pool
	end
	return lookupPool(DEFAULT_BIOME.ArenaPools, normalizeNodeType(nodeType))
end

function BiomePresentationRegistry:PickArenaId(
	actId: string?,
	nodeType: string?,
	nodeId: string,
	runSeed: number?,
	actIndex: number?
): string
	local resolvedActId = BiomePresentationRegistry:ResolveBiomeId(actId, actIndex)
	local normalizedType = normalizeNodeType(nodeType)
	local pool = BiomePresentationRegistry:GetArenaPool(resolvedActId, normalizedType, actIndex)
	if #pool == 1 then
		return pool[1]
	end

	local key = string.format("%s|%s|%s", resolvedActId, normalizedType, nodeId)
	local derivedSeed = hashStringDeterministic(key, runSeed or 0)
	local rng = Random.new(derivedSeed)
	return pool[rng:NextInteger(1, #pool)]
end

function BiomePresentationRegistry:GetRoomDimensions(
	actId: string?,
	nodeType: string?,
	actIndex: number?
): RoomDimensions
	local biome = BiomePresentationRegistry:GetBiome(actId, actIndex)
	return lookupRoomDimensions(biome.RoomDimensions, normalizeNodeType(nodeType))
end

function BiomePresentationRegistry:GetCameraDefaults(
	actId: string?,
	actIndex: number?,
	presetId: CameraPresetId?
): CameraDefaults
	local biome = BiomePresentationRegistry:GetBiome(actId, actIndex)
	if presetId == SIDE_25D_CAMERA_PRESET then
		return biome.Side25DCameraDefaults or DEFAULT_SIDE_25D_CAMERA
	end
	return biome.CameraDefaults
end

function BiomePresentationRegistry:GetCameraPreset(
	presetId: CameraPresetId,
	actId: string?,
	actIndex: number?
): CameraDefaults
	return BiomePresentationRegistry:GetCameraDefaults(actId, actIndex, presetId)
end

function BiomePresentationRegistry:GetAtmosphere(actId: string?, actIndex: number?): AtmospherePreset
	local biome = BiomePresentationRegistry:GetBiome(actId, actIndex)
	return biome.Atmosphere
end

function BiomePresentationRegistry:GetPalette(actId: string?, actIndex: number?): GrayboxPalette
	local biome = BiomePresentationRegistry:GetBiome(actId, actIndex)
	return biome.Palette
end

function BiomePresentationRegistry:GetRegisteredActIds(): { string }
	local ids: { string } = {}
	for actId in pairs(_biomesByActId) do
		if actId ~= DEFAULT_ACT_ID then
			table.insert(ids, actId)
		end
	end
	table.sort(ids)
	return ids
end

return BiomePresentationRegistry
