--!strict

-- Frozen player profile, progression, and session lock types.
-- Layer 1: depends only on RunTypes.

local RunTypes = require(script.Parent.RunTypes)

-- Accepts either a live Roblox Player instance or a lightweight test double in headless tests.
export type PlayerRef = Player | {
	UserId: number,
	Name: string?,
}

export type SessionLock = {
	LockId: string,
	PlaceId: number,
	JobId: string,
	AcquiredAt: number,
	UpdatedAt: number,
}

export type PlayerStats = {
	RunsStarted: number,
	RunsCleared: number,
	BossesDefeated: number,
	TotalKills: number,
	TotalShardsEarned: number,
	DeepestActReached: number,
}

-- PendingPackUnlocks maps PackId -> { [ContentId] = true } for guests who earn DLC unlocks before owning the pack.
export type PlayerProfile = {
	Version: number,
	AetherShards: number,
	UnlockedIds: { [string]: boolean },
	PendingPackUnlocks: { [string]: { [string]: boolean } },
	SavedLoadout: RunTypes.PlayerLoadout,
	Stats: PlayerStats,
	SessionLock: SessionLock?,
}

return table.freeze({})
