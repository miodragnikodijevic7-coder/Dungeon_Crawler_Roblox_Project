--!strict

-- Water PoC Rune: Tidal Flow
-- Landing an M2 hit trims active Scroll cooldowns (keys prefixed with "Scroll:") via CombatAPI:TrimCooldowns.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local MAX_TIER = 6
local SCROLL_COOLDOWN_PREFIX = "Scroll:"

local Water_TidalFlow: ContentTypes.RuneDef = {
	Id = ContentIds.Runes.Water_TidalFlow,
	PackId = ContentIds.Packs.Base,
	Name = "Tidal Flow",
	Description = "Landing an M2 strike channels rushing water, trimming active Scroll cooldowns.",
	Unlock = { Method = "Default" },
	Tags = { "Water", "M2", "Cooldown", "Scroll" },
	Element = "Water",
	Rarity = "Rare",
	Presentation = {
		VfxKey = "Rune_Water_TidalFlow",
		SfxKey = "Rune_Water_Chime",
	},
	MaxTier = MAX_TIER,
	Priority = 100,
	IsSpiritOverride = false,

	Bind = function(
		entity: CombatTypes.Entity,
		api: CombatTypes.CombatAPI,
		tier: number
	): { CombatTypes.DisconnectHandle }
		local clampedTier = math.clamp(math.floor(tier), 1, MAX_TIER)
		local trimSeconds = 1.0 + (clampedTier - 1) * 0.5

		local handle = entity.Bus.OnHit:Subscribe(function(event: CombatTypes.HitEvent)
			if event.Source ~= entity then
				return
			end
			if event.Packet.ActionKind ~= "M2" then
				return
			end
			if not event.Result.Applied or event.Result.WasParried or event.Result.WasDodged == true then
				return
			end

			api:TrimCooldowns(entity, SCROLL_COOLDOWN_PREFIX, trimSeconds)
		end, 100)

		return { handle }
	end,
}

return Water_TidalFlow
