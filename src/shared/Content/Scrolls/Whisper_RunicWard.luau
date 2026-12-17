--!strict

-- Sample Scroll (RuneWhisperer #1): Runic Ward
-- Wraps the caster in a runic Shield and releases a close-range Earth pulse against nearby enemies.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local HITBOX: CombatTypes.HitboxSpec = {
	Shape = "Sphere",
	Radius = 10,
	IncludeAllies = false,
}

local Whisper_RunicWard: ContentTypes.ScrollDef = {
	Id = "Whisper_RunicWard",
	PackId = ContentIds.Packs.Base,
	Name = "Runic Ward",
	Description = "Inscribes a protective ward granting Shield and emitting a concussive Earth pulse.",
	Unlock = { Method = "Default" },
	Tags = { "Scroll", "Shield", "Earth", "Defensive" },
	Element = "Earth",
	Rarity = "Common",
	ClassPool = { ContentIds.Classes.RuneWhisperer },
	Presentation = {
		AnimKey = "Scroll_Cast_Ward",
		VfxKey = "Scroll_Whisper_RunicWard",
		SfxKey = "Scroll_Whisper_Ward_Chime",
	},
	ManaCost = 20,
	Cooldown = 6.0,
	BasePower = 30,
	Hitbox = HITBOX,

	OnCast = function(ctx: CombatTypes.ScrollCastContext, api: CombatTypes.CombatAPI): ()
		local caster = ctx.Caster
		local shieldAmount = 30 * ctx.PowerMult
		api:AddShield(caster, shieldAmount, 6.0)

		local pulseDamage = 12 * ctx.PowerMult
		local targets = api:QueryHitbox(caster, HITBOX, caster.CFrame)
		for _, target in ipairs(targets) do
			if target ~= caster and target.CombatState ~= "Dead" and target.HP > 0 then
				local packet: CombatTypes.DamagePacket = {
					Source = caster,
					Target = target,
					Amount = pulseDamage,
					DamageType = "Earth",
					PoiseDamage = 22 * ctx.PowerMult,
					IsCritical = false,
					CanParry = false,
					IgnoreShield = false,
					Cancelled = false,
					ActionKind = "Scroll",
					SourceId = ctx.ScrollId,
					Presentation = {
						VfxKey = "Scroll_Whisper_WardPulse_Hit",
						SfxKey = "Scroll_Earth_Pulse",
					},
					Tags = {
						ScrollCast = true,
						RunicWard = true,
					},
				}
				api:ApplyDamage(packet)
			end
		end
	end,
}

return Whisper_RunicWard
