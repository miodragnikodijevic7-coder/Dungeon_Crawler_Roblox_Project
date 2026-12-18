--!strict

-- Base pack starter weapon: Staff.
-- 3-step ranged Aether bolts, slow high-shatter Aether Orb M2, and bonus Mana on hit passive.

local CombatConstants = require(script.Parent.Parent.Parent.Config.CombatConstants)
local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local BASE_DAMAGE = 14
local M2_POISE_DAMAGE = 50
local M2_ORB_SPEED = 22
local BONUS_MANA_ON_HIT = 6

local Staff: ContentTypes.WeaponDef = {
	Id = ContentIds.Weapons.Staff,
	PackId = ContentIds.Packs.Base,
	Name = "Aether Staff",
	Description = "Ranged 3-step Aether bolt focus with a slow high-shatter Aether Orb and bonus Mana siphoning on hit.",
	Unlock = {
		Method = "Default",
	},
	Tags = { "Starter", "Ranged", "Aether", "Staff" },
	Element = "Neutral",
	Rarity = "Common",
	ClassPool = nil,
	Presentation = {
		AnimKey = "Staff_Equip",
		VfxKey = "Staff_Aether_Glow",
		SfxKey = "Staff_Draw",
	},
	IsStarter = true,
	BaseDamage = BASE_DAMAGE,
	ComboSteps = {
		{
			StepIndex = 1,
			DamageMult = 1.0,
			WindupSeconds = 0.16,
			ActiveSeconds = 0.10,
			RecoverySeconds = 0.20,
			Hitbox = {
				Shape = "Projectile",
				Range = 28.0,
				Radius = 1.6,
				ProjectileSpeed = 75,
				MaxTargets = 1,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 8,
			Presentation = {
				AnimKey = "Staff_M1_1",
				VfxKey = "Staff_Bolt_1",
				SfxKey = "Staff_Bolt_1",
			},
		},
		{
			StepIndex = 2,
			DamageMult = 1.1,
			WindupSeconds = 0.15,
			ActiveSeconds = 0.10,
			RecoverySeconds = 0.20,
			Hitbox = {
				Shape = "Projectile",
				Range = 28.0,
				Radius = 1.6,
				ProjectileSpeed = 75,
				MaxTargets = 1,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 10,
			Presentation = {
				AnimKey = "Staff_M1_2",
				VfxKey = "Staff_Bolt_2",
				SfxKey = "Staff_Bolt_2",
			},
		},
		{
			StepIndex = 3,
			DamageMult = 1.25,
			WindupSeconds = 0.20,
			ActiveSeconds = 0.12,
			RecoverySeconds = 0.24,
			Hitbox = {
				Shape = "Projectile",
				Range = 32.0,
				Radius = 2.2,
				ProjectileSpeed = 80,
				MaxTargets = 2,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 16,
			Presentation = {
				AnimKey = "Staff_M1_3",
				VfxKey = "Staff_Bolt_3",
				SfxKey = "Staff_Bolt_3",
			},
		},
	},
	M2ManaCost = 25,
	M2Cooldown = 3.5,
	M2DamageMult = 1.75,
	M2PoiseDamage = M2_POISE_DAMAGE,
	M2Hitbox = {
		Shape = "Projectile",
		Range = 26.0,
		Radius = 3.5,
		ProjectileSpeed = M2_ORB_SPEED,
		VisualStyle = "Orb",
	},
	M2Projectile = {
		Spec = {
			Shape = "Projectile",
			Range = 26.0,
			Radius = 3.5,
			ProjectileSpeed = M2_ORB_SPEED,
			VisualStyle = "Orb",
		},
		ProjectileId = "Staff_M2",
		VfxKey = "Staff_AetherOrb_Slow",
		SfxKey = "Staff_Orb_Launch",
		VisualStyle = "Orb",
	},
	M2Presentation = {
		AnimKey = "Staff_M2_AetherOrb",
		VfxKey = "Staff_AetherOrb_Slow",
		SfxKey = "Staff_Orb_Launch",
	},
	OnM2Cast = function(context: CombatTypes.ActionContext, api: CombatTypes.CombatAPI): ()
		local hitbox: CombatTypes.HitboxSpec = if context.Hitbox ~= nil
			then context.Hitbox
			else {
				Shape = "Projectile",
				Range = 26.0,
				Radius = 3.5,
				ProjectileSpeed = M2_ORB_SPEED,
			}
		local attackPower = math.max(0, context.Source.Stats:Get("AttackPower"))
		local attackScale = attackPower / CombatConstants.Defaults.AttackPower
		local damageAmount = BASE_DAMAGE * attackScale * context.DamageMult
		local poiseDamage = if context.PoiseDamage ~= nil then context.PoiseDamage else M2_POISE_DAMAGE
		local totalPasses = 1 + math.max(0, math.floor(context.ExtraHits))

		for _ = 1, totalPasses do
			local targets = api:QueryHitbox(context.Source, hitbox)
			for _, target in ipairs(targets) do
				local tags: { [string]: boolean } = {}
				for key, value in pairs(context.Tags) do
					tags[key] = value
				end
				tags["AetherOrb"] = true
				tags["NoManaGain"] = true

				local packet: CombatTypes.DamagePacket = {
					Source = context.Source,
					Target = target,
					Amount = damageAmount,
					DamageType = "Aether",
					PoiseDamage = poiseDamage,
					IsCritical = context.IsCritical == true,
					CanParry = true,
					IgnoreShield = false,
					Cancelled = false,
					ActionKind = "M2",
					SourceId = ContentIds.Weapons.Staff,
					Presentation = {
						AnimKey = context.Presentation.AnimKey,
						VfxKey = context.Presentation.VfxKey,
						SfxKey = context.Presentation.SfxKey,
					},
					Tags = tags,
				}
				api:ApplyDamage(packet)
			end
		end
	end,
	CriticalDamageMult = 2.0,
	CriticalCooldown = nil,
	CriticalHitbox = {
		Shape = "Projectile",
		Range = 34.0,
		Radius = 3.0,
		ProjectileSpeed = 85,
	},
	CriticalPresentation = {
		AnimKey = "Staff_Crit_AetherLance",
		VfxKey = "Staff_AetherLance",
		SfxKey = "Staff_Crit_Impact",
	},
	Bind = function(entity: CombatTypes.Entity, api: CombatTypes.CombatAPI): { CombatTypes.DisconnectHandle }
		local hitHandle = entity.Bus.OnHit:Subscribe(function(event: CombatTypes.HitEvent)
			if not event.Result.Applied then
				return
			end
			if event.Packet.Tags["NoManaGain"] and not event.Packet.Tags["CustomStepManaGain"] then
				return
			end
			if event.Packet.ActionKind == "M1" or event.Packet.ActionKind == "Critical" then
				api:AddMana(entity, BONUS_MANA_ON_HIT)
			end
		end)

		return { hitHandle }
	end,
}

return Staff
