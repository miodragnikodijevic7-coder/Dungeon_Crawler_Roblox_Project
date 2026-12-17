--!strict

-- Act 1: Forest multi-step Puzzles with ordered SolutionSteps and attempt limits.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local defaultUnlock: ContentTypes.UnlockMetadata = {
	Method = "Default",
}

local Act1Puzzles: { ContentTypes.PuzzleDef } = {
	{
		Id = "Act1_Puzzle_WhisperingObelisks",
		PackId = ContentIds.Packs.Base,
		Name = "Whispering Obelisks",
		Description = "Three mossy pillars hum with forest strata; strike them in ascending order of growth.",
		Unlock = defaultUnlock,
		Tags = { "Forest", "Act1", "Sequence" },
		Element = "Earth",
		Rarity = "Common",
		Presentation = {
			VfxKey = "Vfx_Puzzle_ObeliskGlow",
			SfxKey = "Sfx_Puzzle_StoneChime",
		},
		PuzzleKind = "Sequence",
		SolutionSteps = { "Root", "Bark", "Canopy" },
		MaxAttempts = 3,
		TimeLimitSeconds = 45,
		SuccessShardReward = 40,
		SuccessGrantsRune = false,
		FailureDamagePercent = 0.12,
	},
	{
		Id = "Act1_Puzzle_AetherSundial",
		PackId = ContentIds.Packs.Base,
		Name = "Aether Sundial",
		Description = "Rotate the canopy mirrors to trace the sun's passage before the seal snaps shut.",
		Unlock = defaultUnlock,
		Tags = { "Forest", "Act1", "Alignment", "RuneReward" },
		Element = "Air",
		Rarity = "Rare",
		Presentation = {
			VfxKey = "Vfx_Puzzle_SundialBeam",
			SfxKey = "Sfx_Puzzle_AetherResonate",
		},
		PuzzleKind = "Alignment",
		SolutionSteps = { "Dawn", "Zenith", "Dusk", "Eclipse" },
		MaxAttempts = 2,
		TimeLimitSeconds = 60,
		SuccessShardReward = 60,
		SuccessGrantsRune = true,
		FailureDamagePercent = 0.18,
	},
}

return Act1Puzzles
