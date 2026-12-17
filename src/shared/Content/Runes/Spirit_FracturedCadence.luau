--!strict

-- Spirit PoC Rune: Fractured Cadence
-- Uses Spirit Override (isSpiritOverride = true) so it runs after all normal listeners:
--   - ModifyM1: reduces RequiredComboSteps by 1 (minimum 2).
--   - ModifyCritical: scales Critical DamageMult by tier.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local MAX_TIER = 6

local Spirit_FracturedCadence: ContentTypes.RuneDef = {
	Id = ContentIds.Runes.Spirit_FracturedCadence,
	PackId = ContentIds.Packs.Base,
	Name = "Fractured Cadence",
	Description = "Spirit override: shortens required combo steps by 1 (minimum 2) and amplifies Critical damage multiplier per tier.",
	Unlock = { Method = "Default" },
	Tags = { "Spirit", "SpiritOverride", "Combo", "Critical" },
	Element = "Spirit",
	Rarity = "Legendary",
	Presentation = {
		VfxKey = "Rune_Spirit_FracturedCadence",
		SfxKey = "Rune_Spirit_Resonance",
	},
	MaxTier = MAX_TIER,
	Priority = 100,
	IsSpiritOverride = true,

	Bind = function(
		entity: CombatTypes.Entity,
		_api: CombatTypes.CombatAPI,
		tier: number
	): { CombatTypes.DisconnectHandle }
		local clampedTier = math.clamp(math.floor(tier), 1, MAX_TIER)
		local critDamageScale = 1.10 + (clampedTier - 1) * 0.10

		local m1Handle = entity.Bus.ModifyM1:Subscribe(function(ctx: CombatTypes.ActionContext)
			if ctx.RequiredComboSteps ~= nil then
				ctx.RequiredComboSteps = math.max(2, ctx.RequiredComboSteps - 1)
			end
			ctx.Tags.SpiritFracturedCadence = true
		end, 100, true)

		local critHandle = entity.Bus.ModifyCritical:Subscribe(function(ctx: CombatTypes.ActionContext)
			ctx.DamageMult *= critDamageScale
			ctx.Tags.SpiritFracturedCadence = true
		end, 100, true)

		return { m1Handle, critHandle }
	end,
}

return Spirit_FracturedCadence
