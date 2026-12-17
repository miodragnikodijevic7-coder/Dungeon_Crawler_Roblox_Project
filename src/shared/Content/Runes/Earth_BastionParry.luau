--!strict

-- Earth PoC Rune: Bastion Parry
-- OnParrySuccess grants a tier-scaled Shield and triggers an Earth AoE shockwave.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local MAX_TIER = 6

local Earth_BastionParry: ContentTypes.RuneDef = {
	Id = ContentIds.Runes.Earth_BastionParry,
	PackId = ContentIds.Packs.Base,
	Name = "Bastion Parry",
	Description = "Successful parries forge an earthen Shield and unleash a staggered-radius Earth shockwave.",
	Unlock = { Method = "Default" },
	Tags = { "Earth", "Parry", "Shield", "AoE" },
	Element = "Earth",
	Rarity = "Rare",
	Presentation = {
		VfxKey = "Rune_Earth_BastionParry",
		SfxKey = "Rune_Earth_Impact",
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
		local shieldAmount = 20 + (clampedTier - 1) * 10
		local shieldDuration = 5.0 + (clampedTier - 1) * 0.5
		local shockwaveRadius = 10 + (clampedTier - 1) * 1.5
		local shockwaveDamage = 15 + (clampedTier - 1) * 8
		local shockwavePoise = 20 + (clampedTier - 1) * 5

		local handle = entity.Bus.OnParrySuccess:Subscribe(function(ctx: CombatTypes.ParryContext)
			if ctx.Cancelled or not ctx.Succeeded then
				return
			end

			api:AddShield(entity, shieldAmount, shieldDuration)

			local hitbox: CombatTypes.HitboxSpec = {
				Shape = "Sphere",
				Radius = shockwaveRadius,
				IncludeAllies = false,
			}
			local targets = api:QueryHitbox(entity, hitbox, entity.CFrame)
			for _, target in ipairs(targets) do
				if target ~= entity and target.CombatState ~= "Dead" and target.HP > 0 then
					local packet: CombatTypes.DamagePacket = {
						Source = entity,
						Target = target,
						Amount = shockwaveDamage,
						DamageType = "Earth",
						PoiseDamage = shockwavePoise,
						IsCritical = false,
						CanParry = false,
						IgnoreShield = false,
						Cancelled = false,
						ActionKind = "Rune",
						SourceId = ContentIds.Runes.Earth_BastionParry,
						Presentation = {
							VfxKey = "Earth_BastionShockwave",
							SfxKey = "Earth_Shockwave_Hit",
						},
						Tags = {
							RuneProc = true,
							BastionParry = true,
						},
					}
					api:ApplyDamage(packet)
				end
			end
		end, 100)

		return { handle }
	end,
}

return Earth_BastionParry
