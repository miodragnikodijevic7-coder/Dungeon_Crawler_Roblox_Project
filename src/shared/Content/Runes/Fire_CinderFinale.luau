--!strict

-- Fire PoC Rune: Cinder Finale
-- Full-combo Critical (OnCritical) triggers a burning AoE Fire burst around the attacker.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local MAX_TIER = 6

local Fire_CinderFinale: ContentTypes.RuneDef = {
	Id = ContentIds.Runes.Fire_CinderFinale,
	PackId = ContentIds.Packs.Base,
	Name = "Cinder Finale",
	Description = "Unleashing a full-combo Critical ignites a burning AoE Fire burst around you.",
	Unlock = { Method = "Default" },
	Tags = { "Fire", "Critical", "Finisher", "AoE" },
	Element = "Fire",
	Rarity = "Epic",
	Presentation = {
		VfxKey = "Rune_Fire_CinderFinale",
		SfxKey = "Rune_Fire_Burst",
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
		local burstRadius = 11 + (clampedTier - 1) * 1.5
		local burstDamage = 25 + (clampedTier - 1) * 10
		local burnPoise = 12 + (clampedTier - 1) * 4

		local handle = entity.Bus.OnCritical:Subscribe(function(ctx: CombatTypes.ActionContext)
			if ctx.Cancelled then
				return
			end

			local hitbox: CombatTypes.HitboxSpec = {
				Shape = "Sphere",
				Radius = burstRadius,
				IncludeAllies = false,
			}
			local targets = api:QueryHitbox(entity, hitbox, entity.CFrame)
			for _, target in ipairs(targets) do
				if target ~= entity and target.CombatState ~= "Dead" and target.HP > 0 then
					local packet: CombatTypes.DamagePacket = {
						Source = entity,
						Target = target,
						Amount = burstDamage,
						DamageType = "Fire",
						PoiseDamage = burnPoise,
						IsCritical = false,
						CanParry = false,
						IgnoreShield = false,
						Cancelled = false,
						ActionKind = "Rune",
						SourceId = ContentIds.Runes.Fire_CinderFinale,
						Presentation = {
							VfxKey = "Fire_CinderBurst",
							SfxKey = "Fire_Ignite_Burst",
						},
						Tags = {
							RuneProc = true,
							Burn = true,
							CinderFinale = true,
						},
					}
					api:ApplyDamage(packet)
				end
			end
		end, 100)

		return { handle }
	end,
}

return Fire_CinderFinale
