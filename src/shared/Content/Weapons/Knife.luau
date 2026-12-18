--!strict

-- Base pack starter weapon: Knife.
-- 5-step fast chain -> high-multiplier Crit finisher, M2 lunge/backstep, and recovery reduction passive.

local CombatConstants = require(script.Parent.Parent.Parent.Config.CombatConstants)
local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local BASE_DAMAGE = 11
local M2_POISE_DAMAGE = 20
local M2_STEP_DISTANCE = 8.0
local RECOVERY_REDUCTION_BONUS = 0.25
local WINDUP_MULT = 0.85
local HIT_COOLDOWN_TRIM_SECONDS = 0.15
local RECOVERY_STAT_MOD_ID = "Weapon_Knife_RecoveryReduction"

local Knife: ContentTypes.WeaponDef = {
	Id = ContentIds.Weapons.Knife,
	PackId = ContentIds.Packs.Base,
	Name = "Shadowfang Knife",
	Description = "Rapid 5-step combo dagger building into a lethal Critical finisher, agile lunge/backstep M2, and reduced recovery.",
	Unlock = {
		Method = "Default",
	},
	Tags = { "Starter", "Melee", "Fast", "Knife" },
	Element = "Neutral",
	Rarity = "Common",
	ClassPool = nil,
	Presentation = {
		AnimKey = "Knife_Equip",
		VfxKey = "Knife_Glint",
		SfxKey = "Knife_Draw",
	},
	IsStarter = true,
	BaseDamage = BASE_DAMAGE,
	ComboSteps = {
		{
			StepIndex = 1,
			DamageMult = 0.85,
			WindupSeconds = 0.08,
			ActiveSeconds = 0.07,
			RecoverySeconds = 0.10,
			Hitbox = {
				Shape = "Capsule",
				Range = 5.0,
				Radius = 1.8,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 6,
			Presentation = {
				AnimKey = "Knife_M1_1",
				VfxKey = "Knife_Slash_1",
				SfxKey = "Knife_Swipe_1",
			},
		},
		{
			StepIndex = 2,
			DamageMult = 0.90,
			WindupSeconds = 0.08,
			ActiveSeconds = 0.07,
			RecoverySeconds = 0.10,
			Hitbox = {
				Shape = "Capsule",
				Range = 5.0,
				Radius = 1.8,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 6,
			Presentation = {
				AnimKey = "Knife_M1_2",
				VfxKey = "Knife_Slash_2",
				SfxKey = "Knife_Swipe_2",
			},
		},
		{
			StepIndex = 3,
			DamageMult = 0.95,
			WindupSeconds = 0.08,
			ActiveSeconds = 0.07,
			RecoverySeconds = 0.10,
			Hitbox = {
				Shape = "Capsule",
				Range = 5.2,
				Radius = 1.9,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 7,
			Presentation = {
				AnimKey = "Knife_M1_3",
				VfxKey = "Knife_Slash_3",
				SfxKey = "Knife_Swipe_3",
			},
		},
		{
			StepIndex = 4,
			DamageMult = 1.05,
			WindupSeconds = 0.09,
			ActiveSeconds = 0.08,
			RecoverySeconds = 0.11,
			Hitbox = {
				Shape = "Capsule",
				Range = 5.5,
				Radius = 2.0,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 8,
			Presentation = {
				AnimKey = "Knife_M1_4",
				VfxKey = "Knife_Slash_4",
				SfxKey = "Knife_Swipe_4",
			},
		},
		{
			StepIndex = 5,
			DamageMult = 1.25,
			WindupSeconds = 0.11,
			ActiveSeconds = 0.09,
			RecoverySeconds = 0.14,
			Hitbox = {
				Shape = "Capsule",
				Range = 6.0,
				Radius = 2.2,
			},
			ManaGain = CombatConstants.Mana.GainOnHit,
			PoiseDamage = 14,
			Presentation = {
				AnimKey = "Knife_M1_5",
				VfxKey = "Knife_Slash_5",
				SfxKey = "Knife_Swipe_5",
			},
		},
	},
	M2ManaCost = 18,
	M2Cooldown = 2.5,
	M2DamageMult = 1.45,
	M2PoiseDamage = M2_POISE_DAMAGE,
	M2Hitbox = {
		Shape = "Capsule",
		Range = M2_STEP_DISTANCE,
		Radius = 2.0,
	},
	M2Presentation = {
		AnimKey = "Knife_M2_LungeStep",
		VfxKey = "Knife_Lunge_Trail",
		SfxKey = "Knife_Lunge",
	},
	ChargeM2 = {
		MaxChargeSeconds = 0.7,
		InterruptPolicy = "AnyHit",
		AllowDashCancel = true,
		MoveSpeedMultiplier = 0.75,
		Tiers = { 0.5, 1.0 },
		DamageMultMin = 1.0,
		DamageMultMax = 1.65,
		PoiseMultMin = 1.0,
		PoiseMultMax = 1.5,
		ChargeAnimKey = "Knife_M2_Charge",
		ReleaseAnimKey = "Knife_M2_LungeStep",
		ChargeColorStart = Color3.fromRGB(165, 195, 225),
		ChargeColorMax = Color3.fromRGB(185, 118, 255),
		ChargeVfxStyle = "Knife_Charge",
	},
	OnM2Release = function(ctx: CombatTypes.AbilityContext, chargeRatio: number, _tierIndex: number): ()
		local source = ctx.Source
		local startCFrame = ctx:GetCFrame(source)
		local look = startCFrame.LookVector
		local direction = if look.Magnitude > 1e-4 then look.Unit else Vector3.new(0, 0, -1)
		local isBackstep = source.Tags["Backstep"] == true
		local hitbox: CombatTypes.HitboxSpec = {
			Shape = "Capsule",
			Range = M2_STEP_DISTANCE,
			Radius = 2.0,
		}

		local attackPower = math.max(0, source.Stats:Get("AttackPower"))
		local attackScale = attackPower / CombatConstants.Defaults.AttackPower
		local damageAmount = BASE_DAMAGE * attackScale * ctx.PowerMult
		local clampedRatio = math.clamp(chargeRatio, 0, 1)
		local poiseDamage = M2_POISE_DAMAGE * (1.0 + 0.5 * clampedRatio)
		local targets = ctx:QueryHitbox(hitbox, startCFrame)

		for _, target in ipairs(targets) do
			ctx:DealDamage(target, {
				Amount = damageAmount,
				DamageType = "Physical",
				PoiseDamage = poiseDamage,
				IsCritical = false,
				CanParry = true,
				IgnoreShield = false,
				ActionKind = "M2",
				SourceId = ContentIds.Weapons.Knife,
				Tags = {
					LungeStep = true,
					NoManaGain = true,
					Backstep = isBackstep,
				},
			})
		end

		local impulseDuration = 0.16
		local impulseSpeed = M2_STEP_DISTANCE / impulseDuration
		local lungeDir = if isBackstep then -direction else direction
		ctx:ApplyImpulse(source, lungeDir * impulseSpeed, impulseDuration)
	end,
	OnM2Cast = function(context: CombatTypes.ActionContext, api: CombatTypes.CombatAPI): ()
		local source = context.Source
		local startCFrame = source.CFrame
		local look = startCFrame.LookVector
		local direction = if look.Magnitude > 1e-4 then look.Unit else Vector3.new(0, 0, -1)
		local isBackstep = context.Tags["Backstep"] == true
		local hitbox: CombatTypes.HitboxSpec = if context.Hitbox ~= nil
			then context.Hitbox
			else {
				Shape = "Capsule",
				Range = M2_STEP_DISTANCE,
				Radius = 2.0,
			}

		local attackPower = math.max(0, source.Stats:Get("AttackPower"))
		local attackScale = attackPower / CombatConstants.Defaults.AttackPower
		local damageAmount = BASE_DAMAGE * attackScale * context.DamageMult
		local poiseDamage = if context.PoiseDamage ~= nil then context.PoiseDamage else M2_POISE_DAMAGE
		local totalPasses = 1 + math.max(0, math.floor(context.ExtraHits))

		for _ = 1, totalPasses do
			local targets = api:QueryHitbox(source, hitbox, startCFrame)
			for _, target in ipairs(targets) do
				local tags: { [string]: boolean } = {}
				for key, value in pairs(context.Tags) do
					tags[key] = value
				end
				tags["LungeStep"] = true
				tags["NoManaGain"] = true

				local packet: CombatTypes.DamagePacket = {
					Source = source,
					Target = target,
					Amount = damageAmount,
					DamageType = "Physical",
					PoiseDamage = poiseDamage,
					IsCritical = context.IsCritical == true,
					CanParry = true,
					IgnoreShield = false,
					Cancelled = false,
					ActionKind = "M2",
					SourceId = ContentIds.Weapons.Knife,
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

		local displacement = if isBackstep then -direction * M2_STEP_DISTANCE else direction * M2_STEP_DISTANCE
		source.CFrame = source.CFrame + displacement
	end,
	CriticalDamageMult = 2.8,
	CriticalCooldown = nil,
	CriticalHitbox = {
		Shape = "Capsule",
		Range = 6.5,
		Radius = 2.4,
	},
	CriticalPresentation = {
		AnimKey = "Knife_Crit_Eviscerate",
		VfxKey = "Knife_Crit_Cross",
		SfxKey = "Knife_Crit_Rend",
	},
	Bind = function(entity: CombatTypes.Entity, api: CombatTypes.CombatAPI): { CombatTypes.DisconnectHandle }
		local statModId = string.format("%s_%s", RECOVERY_STAT_MOD_ID, entity.Id)
		entity.Stats:AddModifier({
			Id = statModId,
			Stat = "RecoveryReduction",
			Layer = "Flat",
			Value = RECOVERY_REDUCTION_BONUS,
			Source = "Weapon:Knife",
		})

		local statConnected = true
		local statHandle: CombatTypes.DisconnectHandle = {
			Disconnect = function(_self: CombatTypes.DisconnectHandle?): ()
				if not statConnected then
					return
				end
				statConnected = false
				entity.Stats:RemoveModifier(statModId)
			end,
			IsConnected = function(_self: CombatTypes.DisconnectHandle?): boolean
				return statConnected
			end,
		}

		local m1Handle = entity.Bus.ModifyM1:Subscribe(function(ctx: CombatTypes.ActionContext)
			ctx.WindupSeconds *= WINDUP_MULT
			ctx.Tags["KnifeRecoveryReduction"] = true
		end)

		local hitHandle = entity.Bus.OnHit:Subscribe(function(event: CombatTypes.HitEvent)
			if not event.Result.Applied then
				return
			end
			if event.Packet.ActionKind == "M1" or event.Packet.ActionKind == "Critical" then
				api:TrimCooldowns(entity, "M2", HIT_COOLDOWN_TRIM_SECONDS)
				api:TrimCooldowns(entity, "Dash", HIT_COOLDOWN_TRIM_SECONDS)
			end
		end)

		return { statHandle, m1Handle, hitHandle }
	end,
}

return Knife
