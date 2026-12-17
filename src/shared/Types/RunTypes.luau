--!strict

-- Frozen run, lobby, map, campfire, and extraction types.
-- Layer 0: zero module dependencies to prevent cyclic requires.

export type PlaceType = "Combat" | "Elite" | "Event" | "Puzzle" | "Campfire" | "Boss"

export type ElementalEliteType = "Earth" | "Water" | "Fire" | "Air" | "Aether"

export type RolledSquadEntry = {
	MonsterId: string,
	EliteElement: ElementalEliteType?,
}

export type ExtractionChoice = "SafeExtract" | "Descend"

export type RunPhase =
	"Initializing"
	| "MapSelect"
	| "Encounter"
	| "Campfire"
	| "Boss"
	| "Extraction"
	| "Victory"
	| "Defeat"

export type PlayerLoadout = {
	ClassId: string,
	RaceId: string,
	StarterWeaponId: string,
}

export type LobbyConfig = {
	ActId: string,
	EnabledPackIds: { string },
	MixMonsters: boolean,
	MixWeapons: boolean,
	MixEncounters: boolean,
	MaxPlayers: number,
	Difficulty: number?,
}

-- MemberLoadouts uses tostring(userId) keys so Roblox DataStore JSON serialization never rejects sparse numeric keys.
export type RunManifest = {
	TicketId: string,
	Seed: number,
	HostUserId: number,
	CreatedAt: number,
	LobbyConfig: LobbyConfig,
	MemberUserIds: { number },
	MemberLoadouts: { [string]: PlayerLoadout },
}

-- Hard Rule 5: TeleportData MUST carry ONLY TicketId.
export type TeleportDataPayload = {
	TicketId: string,
}

export type RunContentPool = {
	HostUserId: number,
	SelectedActId: string,
	SelectedActPackId: string,
	ActivePackIds: { string },
	MonsterPackIds: { string },
	WeaponPackIds: { string },
	EncounterPackIds: { string },
	AllowedMonsterIds: { string },
	AllowedWeaponIds: { string },
	AllowedEventIds: { string },
	AllowedPuzzleIds: { string },
	AllowedRuneIds: { string },
	AllowedScrollIds: { string },
	AllowedActIds: { string },
}

export type MapNode = {
	NodeId: string,
	ActIndex: number,
	Depth: number,
	Lane: number,
	PlaceType: PlaceType,
	NextNodeIds: { string },
	EncounterId: string?,
	RewardHint: string?,
	RolledSquad: { RolledSquadEntry }?,
	OffersRune: boolean,
	Visited: boolean,
	Cleared: boolean,
}

export type ActMap = {
	ActId: string,
	ActIndex: number,
	Seed: number,
	StartNodeId: string,
	BossNodeId: string,
	CurrentNodeId: string?,
	Nodes: { [string]: MapNode },
}

export type CampfireOption = {
	OptionId: string,
	Kind: string,
	Title: string,
	Description: string,
	Enabled: boolean,
	CostShards: number?,
	HealPercent: number?,
	TargetId: string?,
	Tags: { string }?,
}

export type RunState = {
	TicketId: string,
	Seed: number,
	HostUserId: number,
	Phase: RunPhase,
	ActIndex: number,
	CurrentActId: string,
	CurrentMap: ActMap?,
	EncountersClearedInAct: number,
	EncountersSinceLastRune: number,
	CampfiresVisited: number,
	RewardMultiplier: number,
	BankedShards: number,
	PendingShards: number,
	ContentPool: RunContentPool,
	ParticipantUserIds: { number },
	ExtractionVotes: { [string]: ExtractionChoice },
}

return table.freeze({})
