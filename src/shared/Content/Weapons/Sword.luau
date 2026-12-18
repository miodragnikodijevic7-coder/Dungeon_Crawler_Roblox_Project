--!strict

-- Base pack starter weapon: Sword.
-- 3-step cleave combo, high-poise guard-break M2, and finisher shatter passive.

local CombatConstants = require(script.Parent.Parent.Parent.Config.CombatConstants)
local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local BASE_DAMAGE = 18
local M2_POISE_DAMAGE = 55
local FINISHER_BONUS_POISE = 25
local FINISHER_OUTGOING_POISE = 15

local Sword: ContentTypes.WeaponDef = {
	Id = ContentIds.Weapons.Sword,
	PackId = ContentIds.Packs.Base,
	Name = "Iron Sword",
	Description = "Balanced 3-step cleaving blade with a guard-breaking heavy strike and shattering combo finishers.",
	Unlock = {
		Method = "Default",
	},
	Tags = { "Starter", "Melee", "Cleave", "Sword" },
	Element = "Neutral",
	Rarity = "Common",
	ClassPool = nil,
	Presentation = {
		AnimKey = "Sword_Equip",
		VfxKey = "Sword_Gleam",
		SfxKey = "Sword_Draw",
	},
	IsStarter = true,
	BaseDamage = BASE_DAMAGE,
	ComboSteps = {
		{
			StepIndex = 1,
			DamageMult = 1.0,
			WindupSeconds = 0.14,
			ActiveSeconds = 0.12,
			RecoverySeconds = 0.18,
			Hitbox = {
				Shape = "Cone",
				Range = 7.0,
				AngleDegrees = 110,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 14,
			Presentation = {
				AnimKey = "Sword_M1_1",
				VfxKey = "Sword_Cleave_1",
				SfxKey = "Sword_Swing_1",
			},
		},
		{
			StepIndex = 2,
			DamageMult = 1.15,
			WindupSeconds = 0.13,
			ActiveSeconds = 0.12,
			RecoverySeconds = 0.18,
			Hitbox = {
				Shape = "Cone",
				Range = 7.5,
				AngleDegrees = 120,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 16,
			Presentation = {
				AnimKey = "Sword_M1_2",
				VfxKey = "Sword_Cleave_2",
				SfxKey = "Sword_Swing_2",
			},
		},
		{
			StepIndex = 3,
			DamageMult = 1.35,
			WindupSeconds = 0.18,
			ActiveSeconds = 0.14,
			RecoverySeconds = 0.24,
			Hitbox = {
				Shape = "Cone",
				Range = 8.5,
				AngleDegrees = 140,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 24,
			Presentation = {
				AnimKey = "Sword_M1_3",
				VfxKey = "Sword_Cleave_3",
				SfxKey = "Sword_Swing_3",
			},
		},
	},
	M2ManaCost = 20,
	M2Cooldown = 3.0,
	M2DamageMult = 1.6,
	M2PoiseDamage = M2_POISE_DAMAGE,
	M2Hitbox = {
		Shape = "Box",
		Size = Vector3.new(5, 5, 8),
		Offset = CFrame.new(0, 0, -4),
	},
	M2Presentation = {
		AnimKey = "Sword_M2_GuardBreak",
		VfxKey = "Sword_GuardBreak_Shock",
		SfxKey = "Sword_GuardBreak",
	},
	ChargeM2 = {
		MaxChargeSeconds = 0.85,
		InterruptPolicy = "PoiseBreakOnly",
		AllowDashCancel = true,
		MoveSpeedMultiplier = 0.45,
		Tiers = { 0.5, 1.0 },
		DamageMultMin = 1.0,
		DamageMultMax = 1.75,
		PoiseMultMin = 1.0,
		PoiseMultMax = 1.6,
		ChargeAnimKey = "Sword_M2_Charge",
		ReleaseAnimKey = "Sword_M2_GuardBreak",
		ChargeColorStart = Color3.fromRGB(210, 224, 245),
		ChargeColorMax = Color3.fromRGB(255, 204, 86),
		ChargeVfxStyle = "Sword_Charge",
	},
	OnM2Cast = function(context: CombatTypes.ActionContext, api: CombatTypes.CombatAPI): ()
		local hitbox: CombatTypes.HitboxSpec = if context.Hitbox ~= nil
			then context.Hitbox
			else {
				Shape = "Box",
				Size = Vector3.new(5, 5, 8),
				Offset = CFrame.new(0, 0, -4),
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
				tags["GuardBreak"] = true
				tags["NoManaGain"] = true

				local packet: CombatTypes.DamagePacket = {
					Source = context.Source,
					Target = target,
					Amount = damageAmount,
					DamageType = "Physical",
					PoiseDamage = poiseDamage,
					IsCritical = context.IsCritical == true,
					CanParry = true,
					IgnoreShield = false,
					Cancelled = false,
					ActionKind = "M2",
					SourceId = ContentIds.Weapons.Sword,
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
	CriticalDamageMult = 2.1,
	CriticalCooldown = nil,
	CriticalHitbox = {
		Shape = "Cone",
		Range = 9.0,
		AngleDegrees = 160,
	},
	CriticalPresentation = {
		AnimKey = "Sword_Crit_Shatter",
		VfxKey = "Sword_Crit_Arc",
		SfxKey = "Sword_Crit_Impact",
	},
	Bind = function(entity: CombatTypes.Entity, _api: CombatTypes.CombatAPI): { CombatTypes.DisconnectHandle }
		local critHandle = entity.Bus.ModifyCritical:Subscribe(function(ctx: CombatTypes.ActionContext)
			ctx.PoiseDamage = (ctx.PoiseDamage or 24) + FINISHER_BONUS_POISE
			ctx.Tags["SwordFinisherShatter"] = true
		end)

		local outgoingHandle = entity.Bus.ModifyDamageOutgoing:Subscribe(function(packet: CombatTypes.DamagePacket)
			if packet.IsCritical and packet.Tags["SwordFinisherShatter"] then
				packet.PoiseDamage += FINISHER_OUTGOING_POISE
			end
		end)

		return { critHandle, outgoingHandle }
	end,
}

return Sword
