--!strict

-- Base Class: Aether Spellcaster
-- Macro rule-breaker:
--   1. ModifyCanLearnScroll: permits learning Scrolls from ANY class pool.
--   2. ModifyScrollCast: applies 1.4x Mana cost when casting non-native Scrolls.
-- No weapon locks (AllowedStarterWeapons = nil), no hardcoded defenses.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local NON_NATIVE_MANA_MULT = 1.4

local function containsString(list: { string }, target: string): boolean
	for _, value in ipairs(list) do
		if value == target then
			return true
		end
	end
	return false
end

local AetherSpellcaster: ContentTypes.ClassDef = {
	Id = ContentIds.Classes.AetherSpellcaster,
	PackId = ContentIds.Packs.Base,
	Name = "Aether Spellcaster",
	Description = "Deciphers Scrolls from any class pool, paying 1.4x Mana when casting non-native Scrolls.",
	Unlock = { Method = "Default" },
	Tags = { "Class", "Caster", "CrossClassScrolls" },
	Presentation = {
		VfxKey = "Class_AetherSpellcaster_Aura",
		SfxKey = "Class_Aether_Equip",
	},
	BaseStats = {
		MaxHP = 95,
		MaxMana = 130,
		MaxPoise = 90,
		MoveSpeed = 16,
		AttackPower = 11,
		AttackSpeed = 1.0,
	},
	AllowedStarterWeapons = nil,
	ScrollPoolTags = { ContentIds.Classes.AetherSpellcaster },

	Bind = function(entity: CombatTypes.Entity, _api: CombatTypes.CombatAPI): { CombatTypes.DisconnectHandle }
		local learnHandle = entity.Bus.ModifyCanLearnScroll:Subscribe(function(ctx: CombatTypes.CanLearnScrollContext)
			if ctx.Entity ~= entity then
				return
			end
			if not ctx.Allowed and (ctx.Reason == nil or ctx.Reason == "ScrollNotInClassPool") then
				ctx.Allowed = true
				ctx.Reason = nil
			end
		end, 100, false)

		local castHandle = entity.Bus.ModifyScrollCast:Subscribe(function(ctx: CombatTypes.ScrollCastContext)
			if ctx.Caster ~= entity then
				return
			end
			local pool = ctx.ScrollClassPool
			if pool ~= nil and #pool > 0 and not containsString(pool, ContentIds.Classes.AetherSpellcaster) then
				ctx.ManaCost *= NON_NATIVE_MANA_MULT
				ctx.Tags.NonNativeScroll = true
			end
		end, 100, false)

		return { learnHandle, castHandle }
	end,
}

return AetherSpellcaster
