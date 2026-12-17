--!strict

-- Frozen canonical content IDs for Stage 1+ parallel development.
-- DLC packs may introduce additional string IDs at runtime via ContentRegistry.

local ContentIds = table.freeze({
	Packs = table.freeze({
		Base = "Base",
		DLC_TestPack = "DLC_TestPack",
	}),

	Weapons = table.freeze({
		Sword = "Sword",
		Staff = "Staff",
		Knife = "Knife",
	}),

	Classes = table.freeze({
		AetherSpellcaster = "AetherSpellcaster",
		RuneWhisperer = "RuneWhisperer",
	}),

	Races = table.freeze({
		Vessel = "Vessel",
		Cragborn = "Cragborn",
	}),

	Runes = table.freeze({
		Earth_BastionParry = "Earth_BastionParry",
		Water_TidalFlow = "Water_TidalFlow",
		Fire_CinderFinale = "Fire_CinderFinale",
		Air_GaleBlink = "Air_GaleBlink",
		Spirit_FracturedCadence = "Spirit_FracturedCadence",
	}),

	Acts = table.freeze({
		Act1_Forest = "Act1_Forest",
	}),
})

return ContentIds
