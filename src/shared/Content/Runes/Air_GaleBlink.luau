--!strict

-- Air PoC Rune: Gale Blink
-- ModifyDash mutates Dash into a longer-range PhaseBlink (DashMode = "PhaseBlink", IsBlink = true).
-- OnDashStart / OnDashEnd grants a brief tier-scaled AttackSpeed temp stat modifier.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local MAX_TIER = 6
local ATTACK_SPEED_MOD_ID = "Rune_Air_GaleBlink_AttackSpeed"

local Air_GaleBlink: ContentTypes.RuneDef = {
	Id = ContentIds.Runes.Air_GaleBlink,
	PackId = ContentIds.Packs.Base,
	Name = "Gale Blink",
	Description = "Converts Dash into a swift PhaseBlink with extended distance and grants a surge of Attack Speed.",
	Unlock = { Method = "Default" },
	Tags = { "Air", "Dash", "Blink", "AttackSpeed" },
	Element = "Air",
	Rarity = "Epic",
	Presentation = {
		AnimKey = "Dash_PhaseBlink",
		VfxKey = "Air_GaleBlink_Trail",
		SfxKey = "Air_PhaseBlink",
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
		local distanceBonus = 4 + (clampedTier - 1) * 2
		local attackSpeedMult = 1.15 + (clampedTier - 1) * 0.05
		local buffDuration = 2.0 + (clampedTier - 1) * 0.4
		local sourceTag = "Rune:" .. ContentIds.Runes.Air_GaleBlink

		if entity.Stats:GetBase("AttackSpeed") <= 0 then
			entity.Stats:SetBase("AttackSpeed", 1.0)
		end

		local modifyHandle = entity.Bus.ModifyDash:Subscribe(function(ctx: CombatTypes.DashContext)
			ctx.DashMode = "PhaseBlink"
			ctx.IsBlink = true
			ctx.Distance += distanceBonus
			ctx.Presentation.AnimKey = "Dash_PhaseBlink"
			ctx.Presentation.VfxKey = "Air_GaleBlink_Trail"
			ctx.Presentation.SfxKey = "Air_PhaseBlink"
			ctx.Tags.PhaseBlink = true
		end, 100, false)

		local function grantAttackSpeedSurge(ctx: CombatTypes.DashContext): ()
			if ctx.Cancelled then
				return
			end
			api:ApplyTempStatMod(entity, {
				Id = ATTACK_SPEED_MOD_ID,
				Stat = "AttackSpeed",
				Layer = "Mult",
				Value = attackSpeedMult,
				Duration = buffDuration,
				Source = sourceTag,
			})
		end

		local startHandle = entity.Bus.OnDashStart:Subscribe(grantAttackSpeedSurge, 100)
		local endHandle = entity.Bus.OnDashEnd:Subscribe(grantAttackSpeedSurge, 100)

		return { modifyHandle, startHandle, endHandle }
	end,
}

return Air_GaleBlink
