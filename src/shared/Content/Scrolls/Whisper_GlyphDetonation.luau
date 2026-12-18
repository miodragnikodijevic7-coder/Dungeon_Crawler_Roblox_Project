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

local TARGET_SNAP_RANGE = 30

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
	VfxCue = {
		CueType = "Burst",
		Radius = 12,
		Element = "Spirit",
		Ring = true,
		RingRadius = 12.5,
		RingElement = "Spirit",
		Duration = 0.40,
		Anchor = "ResolvedTarget",
	},
	ManaCost = 30,
	Cooldown = 7.0,
	BasePower = 40,
	Hitbox = HITBOX,

	OnCast = function(ctx: CombatTypes.ScrollCastContext, api: CombatTypes.CombatAPI): ()
		local caster = ctx.Caster
		local abilityCtx = ctx.Ctx
		if abilityCtx == nil then
			local createCtxFn = api.CreateContext
			if createCtxFn ~= nil then
				abilityCtx = createCtxFn(api, caster, {
					SourceId = ctx.ScrollId,
					ActionKind = "Scroll",
					Element = "Spirit",
					PowerMult = ctx.PowerMult,
					TargetPosition = ctx.TargetPosition,
					Presentation = ctx.Presentation,
					Tags = { ScrollCast = true, GlyphDetonation = true },
				})
			end
		end

		local resolvedPos: Vector3
		if abilityCtx ~= nil then
			local snappedPos = abilityCtx:ResolveForwardTargetPosition(TARGET_SNAP_RANGE, {
				CorridorHalfWidth = 7.5,
				ConeAngleDeg = 60,
				FallbackPosition = ctx.TargetPosition,
			})
			resolvedPos = snappedPos
		else
			resolvedPos = ctx.TargetPosition or caster.CFrame.Position
		end
		ctx.TargetPosition = resolvedPos

		local origin = CFrame.new(resolvedPos)
		local runeScale = 1.0 + (#caster.Equipped.RuneIds * 0.10)
		local damageAmount = 40 * ctx.PowerMult * runeScale
		local targets = api:QueryHitbox(caster, HITBOX, origin)

		if abilityCtx ~= nil then
			abilityCtx:EmitCue("Burst", {
				Position = resolvedPos,
				Radius = HITBOX.Radius or 12,
				Element = "Spirit",
				Ring = true,
				RingRadius = (HITBOX.Radius or 12) + 0.5,
				RingElement = "Spirit",
				Duration = 0.40,
				ScrollId = ctx.ScrollId,
				VfxKey = ctx.Presentation.VfxKey,
			})
			ctx.Tags["VfxCueEmitted"] = true
		end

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
