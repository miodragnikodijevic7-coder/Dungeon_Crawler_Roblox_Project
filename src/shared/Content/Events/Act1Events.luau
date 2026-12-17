--!strict

-- Act 1: Forest narrative/choice Events.
-- Includes 1 Rune Shrine event, 1 HP-cost risk/reward event, and 1 ambush choice event.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local defaultUnlock: ContentTypes.UnlockMetadata = {
	Method = "Default",
}

local Act1Events: { ContentTypes.EventDef } = {
	{
		Id = "Act1_Event_VerdantRuneShrine",
		PackId = ContentIds.Packs.Base,
		Name = "Verdant Rune Shrine",
		Description = "An overgrown stone monolith hums with dormant elemental resonance.",
		Unlock = defaultUnlock,
		Tags = { "Forest", "Act1", "RuneShrine" },
		Element = "Earth",
		Rarity = "Uncommon",
		Presentation = {
			VfxKey = "Vfx_Event_RuneShrineGlow",
			SfxKey = "Sfx_Event_ShrineHum",
		},
		Choices = {
			{
				ChoiceId = "AttuneEarth",
				Label = "Attune to the Earthen Core",
				Description = "Channel the shrine's steady pulse to claim an Earth Rune.",
				ShardDelta = 0,
				GrantRune = true,
				GrantRuneElement = "Earth",
			},
			{
				ChoiceId = "IgniteEmberCrest",
				Label = "Ignite the Ember Crest",
				Description = "Offer vitality to awaken a volatile Fire Rune.",
				HpCostPercent = 0.10,
				GrantRune = true,
				GrantRuneElement = "Fire",
			},
			{
				ChoiceId = "GatherOfferings",
				Label = "Gather Mossy Shards",
				Description = "Leave the monolith undisturbed and collect scattered Aether Shards.",
				ShardDelta = 25,
				HealPercent = 0.15,
			},
		},
	},
	{
		Id = "Act1_Event_BloodsapAltar",
		PackId = ContentIds.Packs.Base,
		Name = "Bloodsap Altar",
		Description = "Crimson resin drips from a hollow trunk into a basin etched with arcane script.",
		Unlock = defaultUnlock,
		Tags = { "Forest", "Act1", "RiskReward" },
		Element = "Fire",
		Rarity = "Uncommon",
		Presentation = {
			VfxKey = "Vfx_Event_BloodsapDrip",
			SfxKey = "Sfx_Event_AltarPulse",
		},
		Choices = {
			{
				ChoiceId = "PayBloodTribute",
				Label = "Offer Vitality for Forbidden Power",
				Description = "Sacrifice 20% Max HP to claim a hefty Shard cache and a Scroll.",
				HpCostPercent = 0.20,
				ShardDelta = 65,
				GrantScroll = true,
			},
			{
				ChoiceId = "SipCanopyDew",
				Label = "Drink from the Outer Basin",
				Description = "Restore 25% Max HP from rainwater pooled along the altar rim.",
				HealPercent = 0.25,
				ShardDelta = 0,
			},
			{
				ChoiceId = "MoveOn",
				Label = "Step Past Quietly",
				Description = "Avoid the altar and salvage a few stray shards from the trail.",
				ShardDelta = 10,
			},
		},
	},
	{
		Id = "Act1_Event_TangledCache",
		PackId = ContentIds.Packs.Base,
		Name = "Tangled Reliquary Cache",
		Description = "A gilded expedition chest sits ensnared in twitching vines while eyes glint in the brush.",
		Unlock = defaultUnlock,
		Tags = { "Forest", "Act1", "Ambush", "Loot" },
		Element = "Neutral",
		Rarity = "Common",
		Presentation = {
			VfxKey = "Vfx_Event_ReliquaryGleam",
			SfxKey = "Sfx_Event_VinesRustle",
		},
		Choices = {
			{
				ChoiceId = "PryOpenCache",
				Label = "Pry Open the Reliquary",
				Description = "Claim 55 Shards and a Rune, but trigger a fierce forest ambush!",
				ShardDelta = 55,
				GrantRune = true,
				TriggerAmbushThreatBudget = 8,
			},
			{
				ChoiceId = "SnatchStrayShards",
				Label = "Snatch Loose Shards",
				Description = "Grab 20 Shards from outside the vine perimeter without waking the pack.",
				ShardDelta = 20,
			},
			{
				ChoiceId = "CatchBreath",
				Label = "Slip Past and Regroup",
				Description = "Skirt the ambush quietly and recover 10% Max HP.",
				HealPercent = 0.10,
			},
		},
	},
}

return Act1Events
