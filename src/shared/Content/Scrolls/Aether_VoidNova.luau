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

local TARGET_SNAP_RANGE = 32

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
	VfxCue = {
		CueType = "Burst",
		Radius = 14,
		Element = "Aether",
		Ring = true,
		RingRadius = 14.5,
		RingElement = "Fire",
		Duration = 0.42,
		Anchor = "ResolvedTarget",
	},
	ManaCost = 40,
	Cooldown = 8.0,
	BasePower = 48,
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
					Element = "Aether",
					PowerMult = ctx.PowerMult,
					TargetPosition = ctx.TargetPosition,
					Presentation = ctx.Presentation,
					Tags = { ScrollCast = true, VoidNova = true },
				})
			end
		end

		local resolvedPos: Vector3
		if abilityCtx ~= nil then
			local snappedPos = abilityCtx:ResolveForwardTargetPosition(TARGET_SNAP_RANGE, {
				CorridorHalfWidth = 8.0,
				ConeAngleDeg = 60,
				FallbackPosition = ctx.TargetPosition,
			})
			resolvedPos = snappedPos
		else
			resolvedPos = ctx.TargetPosition or caster.CFrame.Position
		end
		ctx.TargetPosition = resolvedPos

		local origin = CFrame.new(resolvedPos)
		local attackPower = caster.Stats:Get("AttackPower")
		local damageAmount = (48 + attackPower * 0.75) * ctx.PowerMult
		local targets = api:QueryHitbox(caster, HITBOX, origin)

		if abilityCtx ~= nil then
			abilityCtx:EmitCue("Burst", {
				Position = resolvedPos,
				Radius = HITBOX.Radius or 14,
				Element = "Aether",
				Ring = true,
				RingRadius = (HITBOX.Radius or 14) + 0.5,
				RingElement = "Fire",
				Duration = 0.42,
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
