--!strict

-- Client Animation Registry: weapon locomotion tables (Idle, Walk, Jump, Fall) and combat AnimKey tracks.
-- All placeholder AnimationIds default to "" so Studio runs with zero invalid asset warnings until real clips are authored.

export type LocomotionSet = {
	Idle: string,
	Walk: string,
	Jump: string,
	Fall: string,
}

export type CombatAnimEntry = {
	AnimationId: string,
	Priority: Enum.AnimationPriority,
	FadeTime: number,
	Looped: boolean?,
}

local DEFAULT_LOCOMOTION: LocomotionSet = {
	Idle = "",
	Walk = "",
	Jump = "",
	Fall = "",
}

local SWORD_LOCOMOTION: LocomotionSet = {
	Idle = "",
	Walk = "",
	Jump = "",
	Fall = "",
}

local STAFF_LOCOMOTION: LocomotionSet = {
	Idle = "",
	Walk = "",
	Jump = "",
	Fall = "",
}

local KNIFE_LOCOMOTION: LocomotionSet = {
	Idle = "",
	Walk = "",
	Jump = "",
	Fall = "",
}

local WEAPON_LOCOMOTION: { [string]: LocomotionSet } = {
	Default = DEFAULT_LOCOMOTION,
	Sword = SWORD_LOCOMOTION,
	Staff = STAFF_LOCOMOTION,
	Knife = KNIFE_LOCOMOTION,
}

local function makeTrack(priority: Enum.AnimationPriority?, fadeTime: number?, looped: boolean?): CombatAnimEntry
	return {
		AnimationId = "",
		Priority = priority or Enum.AnimationPriority.Action,
		FadeTime = fadeTime or 0.08,
		Looped = looped,
	}
end

local COMBAT_TRACKS: { [string]: CombatAnimEntry } = {
	-- Sword
	Sword_Equip = makeTrack(Enum.AnimationPriority.Action, 0.10),
	Sword_M1_1 = makeTrack(Enum.AnimationPriority.Action2, 0.06),
	Sword_M1_2 = makeTrack(Enum.AnimationPriority.Action2, 0.06),
	Sword_M1_3 = makeTrack(Enum.AnimationPriority.Action2, 0.06),
	Sword_Crit_Shatter = makeTrack(Enum.AnimationPriority.Action3, 0.06),
	Sword_M2_Charge = makeTrack(Enum.AnimationPriority.Action3, 0.10, true),
	Sword_M2_Release = makeTrack(Enum.AnimationPriority.Action3, 0.06, false),
	Sword_M2_GuardBreak = makeTrack(Enum.AnimationPriority.Action3, 0.08),

	-- Staff
	Staff_Equip = makeTrack(Enum.AnimationPriority.Action, 0.10),
	Staff_M1_1 = makeTrack(Enum.AnimationPriority.Action2, 0.06),
	Staff_M1_2 = makeTrack(Enum.AnimationPriority.Action2, 0.06),
	Staff_M1_3 = makeTrack(Enum.AnimationPriority.Action2, 0.06),
	Staff_Crit_AetherLance = makeTrack(Enum.AnimationPriority.Action3, 0.06),
	Staff_M2_Charge = makeTrack(Enum.AnimationPriority.Action3, 0.10, true),
	Staff_M2_Release = makeTrack(Enum.AnimationPriority.Action3, 0.06, false),
	Staff_M2_AetherOrb = makeTrack(Enum.AnimationPriority.Action3, 0.08),

	-- Knife
	Knife_Equip = makeTrack(Enum.AnimationPriority.Action, 0.08),
	Knife_M1_1 = makeTrack(Enum.AnimationPriority.Action2, 0.04),
	Knife_M1_2 = makeTrack(Enum.AnimationPriority.Action2, 0.04),
	Knife_M1_3 = makeTrack(Enum.AnimationPriority.Action2, 0.04),
	Knife_M1_4 = makeTrack(Enum.AnimationPriority.Action2, 0.04),
	Knife_M1_5 = makeTrack(Enum.AnimationPriority.Action2, 0.04),
	Knife_Crit_Eviscerate = makeTrack(Enum.AnimationPriority.Action3, 0.05),
	Knife_M2_Charge = makeTrack(Enum.AnimationPriority.Action3, 0.08, true),
	Knife_M2_Release = makeTrack(Enum.AnimationPriority.Action3, 0.05, false),
	Knife_M2_LungeStep = makeTrack(Enum.AnimationPriority.Action3, 0.05),

	-- Defense & States
	Dash_Standard = makeTrack(Enum.AnimationPriority.Action3, 0.04),
	Dash_PhaseBlink = makeTrack(Enum.AnimationPriority.Action3, 0.04),
	Parry_Stance = makeTrack(Enum.AnimationPriority.Action3, 0.05),
	Parry_Success = makeTrack(Enum.AnimationPriority.Action4, 0.04),
	Parry_Perfect = makeTrack(Enum.AnimationPriority.Action4, 0.04),
	Parry_Fail = makeTrack(Enum.AnimationPriority.Action3, 0.06),
	Stagger_PoiseBreak = makeTrack(Enum.AnimationPriority.Action4, 0.06),
	Death_Default = makeTrack(Enum.AnimationPriority.Action4, 0.10),

	-- Scrolls
	Scroll_Cast = makeTrack(Enum.AnimationPriority.Action3, 0.06),
	Scroll_Cast_Lance = makeTrack(Enum.AnimationPriority.Action3, 0.06),
	Scroll_Cast_Nova = makeTrack(Enum.AnimationPriority.Action3, 0.08),
	Scroll_Cast_Ward = makeTrack(Enum.AnimationPriority.Action3, 0.08),
	Scroll_Cast_Glyph = makeTrack(Enum.AnimationPriority.Action3, 0.08),

	-- Monsters
	Monster_BriarStalker_Lunge = makeTrack(Enum.AnimationPriority.Action2, 0.08),
	Monster_BriarStalker_Rake = makeTrack(Enum.AnimationPriority.Action2, 0.08),
	Monster_MossbackGolem_Slam = makeTrack(Enum.AnimationPriority.Action3, 0.10),
	Monster_MossbackGolem_Sweep = makeTrack(Enum.AnimationPriority.Action2, 0.10),
	Monster_SporeSlinger_Spit = makeTrack(Enum.AnimationPriority.Action2, 0.08),
	Monster_BrambleHexer_Cast = makeTrack(Enum.AnimationPriority.Action2, 0.08),
	Monster_BrambleHexer_Wave = makeTrack(Enum.AnimationPriority.Action2, 0.08),
	Boss_HollowSovereign_Cleave = makeTrack(Enum.AnimationPriority.Action3, 0.10),
	Boss_HollowSovereign_Cataclysm = makeTrack(Enum.AnimationPriority.Action4, 0.12),
	Monster_RiftProwler_Pounce = makeTrack(Enum.AnimationPriority.Action2, 0.06),
}

local AnimationRegistry = {}

AnimationRegistry.WeaponLocomotion = WEAPON_LOCOMOTION
AnimationRegistry.CombatTracks = COMBAT_TRACKS

function AnimationRegistry:GetLocomotionSet(weaponId: string?): LocomotionSet
	if weaponId ~= nil and WEAPON_LOCOMOTION[weaponId] ~= nil then
		return WEAPON_LOCOMOTION[weaponId]
	end
	return DEFAULT_LOCOMOTION
end

function AnimationRegistry:GetCombatTrack(animKey: string): CombatAnimEntry?
	return COMBAT_TRACKS[animKey]
end

function AnimationRegistry:CollectNonEmptyIds(): { string }
	local unique: { [string]: boolean } = {}
	local list: { string } = {}

	local function add(id: string): ()
		if id ~= "" and not unique[id] then
			unique[id] = true
			table.insert(list, id)
		end
	end

	for _, loco in pairs(WEAPON_LOCOMOTION) do
		add(loco.Idle)
		add(loco.Walk)
		add(loco.Jump)
		add(loco.Fall)
	end
	for _, entry in pairs(COMBAT_TRACKS) do
		add(entry.AnimationId)
	end

	return list
end

return AnimationRegistry
