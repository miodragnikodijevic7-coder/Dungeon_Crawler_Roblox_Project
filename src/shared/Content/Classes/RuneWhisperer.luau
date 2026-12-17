--!strict

-- Base Class: Rune Whisperer
-- Macro rule-breaker:
--   ModifyCampfireOptions: injects the "UpgradeRune" campfire option, consuming the Rest turn
--   (no HP heal) to upgrade an equipped Rune by +1 Tier.
-- No weapon locks (AllowedStarterWeapons = nil), no hardcoded defenses.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local DEFAULT_MAX_RUNE_TIER = 6

local RuneWhisperer: ContentTypes.ClassDef = {
	Id = ContentIds.Classes.RuneWhisperer,
	PackId = ContentIds.Packs.Base,
	Name = "Rune Whisperer",
	Description = "Attuned to elemental inscriptions; may forego resting at Campfires (no HP heal) to upgrade an equipped Rune +1 Tier.",
	Unlock = { Method = "Default" },
	Tags = { "Class", "Runes", "CampfireRuleBreaker" },
	Presentation = {
		VfxKey = "Class_RuneWhisperer_Aura",
		SfxKey = "Class_RuneWhisperer_Equip",
	},
	BaseStats = {
		MaxHP = 105,
		MaxMana = 110,
		MaxPoise = 105,
		MoveSpeed = 16,
		AttackPower = 10,
		AttackSpeed = 1.0,
	},
	AllowedStarterWeapons = nil,
	ScrollPoolTags = { ContentIds.Classes.RuneWhisperer },

	Bind = function(entity: CombatTypes.Entity, _api: CombatTypes.CombatAPI): { CombatTypes.DisconnectHandle }
		local campfireHandle = entity.Bus.ModifyCampfireOptions:Subscribe(
			function(ctx: CombatTypes.CampfireOptionsContext)
				if ctx.Entity ~= nil and ctx.Entity ~= entity then
					return
				end

				for _, existing in ipairs(ctx.Options) do
					if existing.OptionId == "UpgradeRune" then
						return
					end
				end

				local firstUpgradeableRuneId: string? = nil
				for _, runeId in ipairs(entity.Equipped.RuneIds) do
					local currentTier = entity.Equipped.RuneTiers[runeId] or 1
					if currentTier < DEFAULT_MAX_RUNE_TIER then
						firstUpgradeableRuneId = runeId
						break
					end
				end

				table.insert(ctx.Options, {
					OptionId = "UpgradeRune",
					Kind = "UpgradeRune",
					Title = "Whispered Tempering (Upgrade Rune)",
					Description = "Consume your Campfire turn (no HP heal) to upgrade an equipped Rune by +1 Tier.",
					Enabled = firstUpgradeableRuneId ~= nil and entity.CombatState ~= "Dead" and entity.HP > 0,
					HealPercent = 0,
					TargetId = firstUpgradeableRuneId,
					Tags = { "ClassOption", "RuneWhisperer", "ConsumesRest" },
				})
			end,
			100,
			false
		)

		return { campfireHandle }
	end,
}

return RuneWhisperer
