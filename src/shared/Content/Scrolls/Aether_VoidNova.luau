--!strict

-- Sample Scroll (AetherSpellcaster #2): Void Nova
-- Detonates a high-power Aether sphere at the target location (or around the caster).

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local HITBOX: CombatTypes.HitboxSpec = {
	Shape = "Sphere",
	Radius = 14,
	IncludeAllies = false,
}

local Aether_VoidNova: ContentTypes.ScrollDef = {
	Id = "Aether_VoidNova",
	PackId = ContentIds.Packs.Base,
	Name = "Void Nova",
	Description = "Collapses ambient Aether into a volatile nova, dealing heavy AoE Aether and poise damage.",
	Unlock = { Method = "Default" },
	Tags = { "Scroll", "AoE", "Aether", "Burst" },
	Element = "Fire",
	Rarity = "Rare",
	ClassPool = { ContentIds.Classes.AetherSpellcaster },
	Presentation = {
		AnimKey = "Scroll_Cast_Nova",
		VfxKey = "Scroll_Aether_VoidNova",
		SfxKey = "Scroll_Aether_Nova_Blast",
	},
	ManaCost = 40,
	Cooldown = 8.0,
	BasePower = 48,
	Hitbox = HITBOX,

	OnCast = function(ctx: CombatTypes.ScrollCastContext, api: CombatTypes.CombatAPI): ()
		local caster = ctx.Caster
		local origin = if ctx.TargetPosition ~= nil then CFrame.new(ctx.TargetPosition) else caster.CFrame
		local attackPower = caster.Stats:Get("AttackPower")
		local damageAmount = (48 + attackPower * 0.75) * ctx.PowerMult
		local targets = api:QueryHitbox(caster, HITBOX, origin)

		for _, target in ipairs(targets) do
			if target ~= caster and target.CombatState ~= "Dead" and target.HP > 0 then
				local packet: CombatTypes.DamagePacket = {
					Source = caster,
					Target = target,
					Amount = damageAmount,
					DamageType = "Aether",
					PoiseDamage = 30 * ctx.PowerMult,
					IsCritical = false,
					CanParry = false,
					IgnoreShield = false,
					Cancelled = false,
					ActionKind = "Scroll",
					SourceId = ctx.ScrollId,
					Presentation = {
						VfxKey = "Scroll_Aether_VoidNova_Hit",
						SfxKey = "Scroll_Aether_Nova_Impact",
					},
					Tags = {
						ScrollCast = true,
						VoidNova = true,
					},
				}
				api:ApplyDamage(packet)
			end
		end
	end,
}

return Aether_VoidNova
