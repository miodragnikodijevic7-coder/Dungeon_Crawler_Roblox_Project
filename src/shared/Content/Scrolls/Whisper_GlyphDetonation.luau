--!strict

-- Sample Scroll (RuneWhisperer #2): Glyph Detonation
-- Shatters resonant glyphs around the target point; damage scales with the caster's equipped Rune count.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local HITBOX: CombatTypes.HitboxSpec = {
	Shape = "Sphere",
	Radius = 12,
	IncludeAllies = false,
}

local Whisper_GlyphDetonation: ContentTypes.ScrollDef = {
	Id = "Whisper_GlyphDetonation",
	PackId = ContentIds.Packs.Base,
	Name = "Glyph Detonation",
	Description = "Detonates resonant Spirit glyphs that scale in damage with each equipped Rune.",
	Unlock = { Method = "Default" },
	Tags = { "Scroll", "AoE", "Spirit", "RuneSynergy" },
	Element = "Spirit",
	Rarity = "Rare",
	ClassPool = { ContentIds.Classes.RuneWhisperer },
	Presentation = {
		AnimKey = "Scroll_Cast_Glyph",
		VfxKey = "Scroll_Whisper_GlyphDetonation",
		SfxKey = "Scroll_Whisper_Glyph_Shatter",
	},
	ManaCost = 30,
	Cooldown = 7.0,
	BasePower = 40,
	Hitbox = HITBOX,

	OnCast = function(ctx: CombatTypes.ScrollCastContext, api: CombatTypes.CombatAPI): ()
		local caster = ctx.Caster
		local origin = if ctx.TargetPosition ~= nil then CFrame.new(ctx.TargetPosition) else caster.CFrame
		local runeScale = 1.0 + (#caster.Equipped.RuneIds * 0.10)
		local damageAmount = 40 * ctx.PowerMult * runeScale
		local targets = api:QueryHitbox(caster, HITBOX, origin)

		for _, target in ipairs(targets) do
			if target ~= caster and target.CombatState ~= "Dead" and target.HP > 0 then
				local packet: CombatTypes.DamagePacket = {
					Source = caster,
					Target = target,
					Amount = damageAmount,
					DamageType = "Spirit",
					PoiseDamage = 20 * ctx.PowerMult,
					IsCritical = false,
					CanParry = false,
					IgnoreShield = false,
					Cancelled = false,
					ActionKind = "Scroll",
					SourceId = ctx.ScrollId,
					Presentation = {
						VfxKey = "Scroll_Whisper_Glyph_Hit",
						SfxKey = "Scroll_Spirit_Detonate",
					},
					Tags = {
						ScrollCast = true,
						GlyphDetonation = true,
					},
				}
				api:ApplyDamage(packet)
			end
		end
	end,
}

return Whisper_GlyphDetonation
