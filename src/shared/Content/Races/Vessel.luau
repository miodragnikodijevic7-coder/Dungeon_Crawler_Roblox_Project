--!strict

-- Base Race: Vessel
-- Default balanced lineage with no biological tradeoffs.

local ContentIds = require(script.Parent.Parent.Parent.Config.ContentIds)
local ContentTypes = require(script.Parent.Parent.Parent.Types.ContentTypes)

local Vessel: ContentTypes.RaceDef = {
	Id = ContentIds.Races.Vessel,
	PackId = ContentIds.Packs.Base,
	Name = "Vessel",
	Description = "Balanced baseline lineage with no biological stat tradeoffs.",
	Unlock = { Method = "Default" },
	Tags = { "Race", "Default", "Balanced" },
	Presentation = {
		VfxKey = "Race_Vessel_Aura",
		SfxKey = "Race_Vessel_Select",
	},
	StatBonuses = {},
	Bind = nil,
}

return Vessel
