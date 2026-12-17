--!strict

-- Act 1: Forest definition wired to Base Act 1 monsters, elites, boss, events, and puzzles.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local Act1_Forest: ContentTypes.ActDef = {
	Id = ContentIds.Acts.Act1_Forest,
	PackId = ContentIds.Packs.Base,
	Name = "Act 1: The Whispering Canopy",
	Description = "A dense ancient woodland of thorn beasts, mossy constructs, and dormant Aether shrines.",
	Unlock = {
		Method = "Default",
	},
	Tags = { "Act1", "Forest", "Base" },
	Element = "Earth",
	Rarity = "Common",
	Presentation = {
		VfxKey = "Vfx_Act1_ForestSpores",
		SfxKey = "Sfx_Act1_ForestAmbience",
	},
	ActOrder = 1,
	MonsterPoolIds = {
		"Act1_BriarStalker",
		"Act1_MossbackGolem",
		"Act1_SporeSlinger",
		"Act1_BrambleHexer",
	},
	ElitePoolIds = {
		"Act1_MossbackGolem",
		"Act1_BrambleHexer",
		"Act1_SporeSlinger",
	},
	BossMonsterId = "Act1_HollowSovereign",
	EventPoolIds = {
		"Act1_Event_VerdantRuneShrine",
		"Act1_Event_BloodsapAltar",
		"Act1_Event_TangledCache",
	},
	PuzzlePoolIds = {
		"Act1_Puzzle_WhisperingObelisks",
		"Act1_Puzzle_AetherSundial",
	},
	BaseShardReward = 25,
	PlaceWeights = {
		Combat = 48,
		Elite = 18,
		Event = 20,
		Puzzle = 14,
	},
	ThreatBudgetBase = 5,
	ThreatBudgetPerDepth = 1,
}

return Act1_Forest
