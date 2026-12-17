--!strict

-- Unlockable Race: Cragborn (Earth lineage)
-- Converts 30% of MaxHP into a regenerating between-room Shield (restored via OnEncounterClear / OnEncounterStart
-- bridged from Services:GetRunBus() by RaceService), with a slight MoveSpeed tradeoff.
-- Pure biological passive tradeoff via StatBonuses + EventBus (adds zero active buttons).

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local CombatTypes = require(script.Parent.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local HP_RETAIN_RATIO = 0.70
local SHIELD_CONVERT_RATIO = 0.30
local MAX_HP_MOD_ID = "Race_Cragborn_MaxHPConvert"
local RACE_SOURCE = "Race:" .. ContentIds.Races.Cragborn

local Cragborn: ContentTypes.RaceDef = {
	Id = ContentIds.Races.Cragborn,
	PackId = ContentIds.Packs.Base,
	Name = "Cragborn",
	Description = "Earthborn stone carapace converts 30% of MaxHP into a Shield that regenerates between rooms, at the cost of reduced MoveSpeed.",
	Unlock = {
		Method = "Shards",
		ShardCost = 150,
	},
	Element = "Earth",
	Tags = { "Race", "Earth", "Shield", "Unlockable" },
	Presentation = {
		VfxKey = "Race_Cragborn_StoneShield",
		SfxKey = "Race_Cragborn_Guard",
	},
	StatBonuses = {
		MoveSpeed = -2,
	},

	Bind = function(entity: CombatTypes.Entity, api: CombatTypes.CombatAPI): { CombatTypes.DisconnectHandle }
		entity.Stats:AddModifier({
			Id = MAX_HP_MOD_ID,
			Stat = "MaxHP",
			Layer = "Mult",
			Value = HP_RETAIN_RATIO,
			Source = RACE_SOURCE,
		})

		local function regenerateStoneShield(): ()
			if entity.CombatState == "Dead" or entity.HP <= 0 then
				return
			end
			local reducedMaxHP = math.max(1, entity.Stats:Get("MaxHP"))
			local fullMaxHP = reducedMaxHP / HP_RETAIN_RATIO
			local targetShield = math.max(1, math.floor(fullMaxHP * SHIELD_CONVERT_RATIO + 0.5))
			local missingShield = targetShield - entity.Shield
			if missingShield > 0 then
				api:AddShield(entity, missingShield)
			end
		end

		-- Grant initial converted Shield immediately upon binding.
		regenerateStoneShield()

		local startHandle = entity.Bus.OnEncounterStart:Subscribe(function(_event: CombatTypes.EncounterEvent)
			regenerateStoneShield()
		end, 100)

		local clearHandle = entity.Bus.OnEncounterClear:Subscribe(function(_event: CombatTypes.EncounterEvent)
			regenerateStoneShield()
		end, 100)

		local modConnected = true
		local modCleanupHandle: CombatTypes.DisconnectHandle = {
			Disconnect = function(_self: CombatTypes.DisconnectHandle?): ()
				if not modConnected then
					return
				end
				modConnected = false
				entity.Stats:RemoveModifier(MAX_HP_MOD_ID)
			end,
			IsConnected = function(_self: CombatTypes.DisconnectHandle?): boolean
				return modConnected
			end,
		}

		return { startHandle, clearHandle, modCleanupHandle }
	end,
}

return Cragborn
