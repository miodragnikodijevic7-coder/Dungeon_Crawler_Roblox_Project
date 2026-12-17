--!strict

-- Sample Scroll (AetherSpellcaster #1): Arcane Lance
-- Fires a piercing Aether projectile along the caster's aim line.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local HITBOX: CombatTypes.HitboxSpec = {
	Shape = "Projectile",
	Range = 36,
	Radius = 2.5,
	ProjectileSpeed = 75,
	MaxTargets = 3,
	IncludeAllies = false,
}

local Aether_ArcaneLance: ContentTypes.ScrollDef = {
	Id = "Aether_ArcaneLance",
	PackId = ContentIds.Packs.Base,
	Name = "Arcane Lance",
	Description = "Launches a focused spear of Aether that pierces up to three enemies.",
	Unlock = { Method = "Default" },
	Tags = { "Scroll", "Projectile", "Aether" },
	Element = "Air",
	Rarity = "Common",
	ClassPool = { ContentIds.Classes.AetherSpellcaster },
	Presentation = {
		AnimKey = "Scroll_Cast_Lance",
		VfxKey = "Scroll_Aether_ArcaneLance",
		SfxKey = "Scroll_Aether_Lance_Fire",
	},
	ManaCost = 25,
	Cooldown = 5.0,
	BasePower = 32,
	Hitbox = HITBOX,

	OnCast = function(ctx: CombatTypes.ScrollCastContext, api: CombatTypes.CombatAPI): ()
		local caster = ctx.Caster
		local origin = caster.CFrame
		if ctx.TargetPosition ~= nil then
			local delta = ctx.TargetPosition - caster.CFrame.Position
			if delta.Magnitude > 1e-3 then
				origin = CFrame.lookAt(caster.CFrame.Position, ctx.TargetPosition)
			end
		end

		local attackPower = caster.Stats:Get("AttackPower")
		local damageAmount = (32 + attackPower * 0.5) * ctx.PowerMult
		local targets = api:QueryHitbox(caster, HITBOX, origin)

		for _, target in ipairs(targets) do
			if target ~= caster and target.CombatState ~= "Dead" and target.HP > 0 then
				local packet: CombatTypes.DamagePacket = {
					Source = caster,
					Target = target,
					Amount = damageAmount,
					DamageType = "Aether",
					PoiseDamage = 15 * ctx.PowerMult,
					IsCritical = false,
					CanParry = true,
					IgnoreShield = false,
					Cancelled = false,
					ActionKind = "Scroll",
					SourceId = ctx.ScrollId,
					Presentation = {
						VfxKey = "Scroll_Aether_ArcaneLance_Hit",
						SfxKey = "Scroll_Aether_Hit",
					},
					Tags = {
						ScrollCast = true,
						ArcaneLance = true,
					},
				}
				api:ApplyDamage(packet)
			end
		end
	end,
}

return Aether_ArcaneLance
