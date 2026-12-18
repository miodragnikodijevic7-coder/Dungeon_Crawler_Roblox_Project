--!strict

-- Frozen DLC-first content schema types.
-- Layer 2: depends only on CombatTypes.
-- All content definitions carry Id, PackId (default "Base"), and Unlock metadata.

local CombatTypes = require(script.Parent.CombatTypes)

export type ContentCategory =
	"Weapons"
	| "Runes"
	| "Scrolls"
	| "Classes"
	| "Races"
	| "Monsters"
	| "Events"
	| "Puzzles"
	| "Acts"

export type ElementType = "Earth" | "Water" | "Fire" | "Air" | "Spirit" | "Neutral"

export type RarityType = "Common" | "Uncommon" | "Rare" | "Epic" | "Legendary" | "Mythic"

export type UnlockMethod = "Default" | "Shards" | "Achievement" | "PackOwned"

export type UnlockMetadata = {
	Method: UnlockMethod,
	ShardCost: number?,
	RequiredPackId: string?,
	RequirementKey: string?,
}

export type HookBinder = (entity: CombatTypes.Entity, api: CombatTypes.CombatAPI) -> { CombatTypes.DisconnectHandle }

export type RuneHookBinder = (
	entity: CombatTypes.Entity,
	api: CombatTypes.CombatAPI,
	tier: number
) -> { CombatTypes.DisconnectHandle }

export type ChargeM2Config = {
	MaxChargeSeconds: number,
	MinChargeSeconds: number?,
	AutoReleaseAtMax: boolean?,
	InterruptPolicy: CombatTypes.ChargeInterruptPolicy?,
	AllowDashCancel: boolean?,
	MoveSpeedMultiplier: number?,
	Tiers: { number }?,
	DamageMultMin: number?,
	DamageMultMax: number?,
	PoiseMultMin: number?,
	PoiseMultMax: number?,
	ChargeAnimKey: string?,
	ReleaseAnimKey: string?,
	ChargeColorStart: Color3?,
	ChargeColorMax: Color3?,
	ChargeVfxStyle: string?,
}

export type WeaponDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType?,
	Rarity: RarityType?,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	VfxCue: CombatTypes.VfxCueSpec?,
	IsStarter: boolean?,
	WieldMode: CombatTypes.WieldMode?,
	BaseDamage: number,
	ComboSteps: { CombatTypes.ComboStepDef },
	M2ManaCost: number,
	M2Cooldown: number,
	M2DamageMult: number?,
	M2PoiseDamage: number?,
	M2Hitbox: CombatTypes.HitboxSpec,
	M2Projectile: CombatTypes.DeclarativeProjectileSpec?,
	M2Presentation: CombatTypes.PresentationKeys,
	ChargeM2: ChargeM2Config?,
	OnM2Cast: ((context: CombatTypes.ActionContext, api: CombatTypes.CombatAPI) -> ())?,
	OnM2Release: ((ctx: CombatTypes.AbilityContext, chargeRatio: number, tierIndex: number) -> ())?,
	CriticalDamageMult: number,
	CriticalCooldown: number?,
	CriticalHitbox: CombatTypes.HitboxSpec,
	CriticalPresentation: CombatTypes.PresentationKeys,
	Bind: HookBinder?,
}

export type RuneDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType,
	Rarity: RarityType,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	MaxTier: number?,
	Priority: number?,
	IsSpiritOverride: boolean?,
	Bind: RuneHookBinder?,
}

export type ScrollDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType,
	Rarity: RarityType,
	ClassPool: { string },
	Presentation: CombatTypes.PresentationKeys?,
	VfxCue: CombatTypes.VfxCueSpec?,
	ManaCost: number,
	Cooldown: number,
	BasePower: number,
	Hitbox: CombatTypes.HitboxSpec?,
	OnCast: ((context: CombatTypes.ScrollCastContext, api: CombatTypes.CombatAPI) -> ())?,
}

export type ClassDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType?,
	Rarity: RarityType?,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	BaseStats: { [string]: number },
	AllowedStarterWeapons: { string }?,
	ScrollPoolTags: { string }?,
	Bind: HookBinder?,
}

export type RaceDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType?,
	Rarity: RarityType?,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	StatBonuses: { [string]: number },
	Bind: HookBinder?,
}

export type MonsterAttackDelivery = "Melee" | "AoE" | "Projectile"

export type PlayableBounds = {
	MinX: number,
	MaxX: number,
	MinZ: number,
	MaxZ: number,
	FloorY: number,
}

export type MonsterAttackDef = {
	AttackId: string,
	Damage: number,
	PoiseDamage: number,
	WindupSeconds: number,
	Cooldown: number,
	CanParry: boolean,
	Hitbox: CombatTypes.HitboxSpec,
	Presentation: CombatTypes.PresentationKeys,
	MinRange: number?,
	MaxRange: number?,
	TelegraphShape: CombatTypes.TelegraphShape?,
	ThreatType: CombatTypes.TelegraphThreatType?,
	Windup: number?,
	Recovery: number?,
	Delivery: MonsterAttackDelivery?,
	ProjectileSpeed: number?,
	Weight: number?,
}

export type AiContext = {
	Self: CombatTypes.Entity,
	Position: Vector3,
	Target: CombatTypes.Entity?,
	TargetPosition: Vector3?,
	Distance: number,
	DeltaY: number,
	MoveDirection: Vector3,
	Velocity: Vector3,
	FacingDir: Vector3,
	HealthRatio: number,
	IsDead: boolean,
	IsChargingM2: boolean,
	IsDashing: boolean,
	IsParrying: boolean,
	FlankSlot: Vector3?,
	PlayableBounds: PlayableBounds?,
	WallProximity: number,
	NearbyAllies: { CombatTypes.Entity },
	MoveTo: (self: AiContext, pos: Vector3, speedMult: number?) -> (),
	Strafe: (self: AiContext, targetPos: Vector3, clockwise: boolean, speedMult: number?) -> (),
	Face: (self: AiContext, pos: Vector3) -> (),
	TelegraphAttack: (self: AiContext, attackDef: MonsterAttackDef, aimDirOrPos: Vector3?) -> boolean,
	IsCooldownReady: (self: AiContext, moveId: string) -> boolean,
	SetCooldown: (self: AiContext, moveId: string, sec: number) -> (),
	GetAbilityContext: (self: AiContext) -> CombatTypes.AbilityContext?,
}

export type MonsterDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType?,
	Rarity: RarityType?,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	Tier: "Normal" | "Elite" | "Boss",
	Archetype: ("Rusher" | "Bruiser" | "Zoner" | "Disruptor" | "Boss")?,
	ThreatCost: number?,
	MaxHP: number,
	MaxPoise: number,
	MoveSpeed: number,
	PreferredRange: number?,
	ShardReward: number,
	Attacks: { MonsterAttackDef },
	OnAiTick: ((aiCtx: AiContext) -> boolean)?,
	Bind: HookBinder?,
}

export type EventChoiceDef = {
	ChoiceId: string,
	Label: string,
	Description: string,
	ShardDelta: number?,
	HealPercent: number?,
	HpCostPercent: number?,
	GrantRune: boolean?,
	GrantRuneElement: ElementType?,
	GrantScroll: boolean?,
	TriggerCombatEncounterId: string?,
	TriggerAmbushThreatBudget: number?,
}

export type EventDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType?,
	Rarity: RarityType,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	Choices: { EventChoiceDef },
}

export type PuzzleDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType?,
	Rarity: RarityType,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	PuzzleKind: string,
	SolutionSteps: { string }?,
	MaxAttempts: number?,
	TimeLimitSeconds: number?,
	SuccessShardReward: number,
	SuccessGrantsRune: boolean?,
	FailureDamagePercent: number?,
}

export type ActDef = {
	Id: string,
	PackId: string,
	Name: string,
	Description: string,
	Unlock: UnlockMetadata,
	Tags: { string }?,
	Element: ElementType?,
	Rarity: RarityType?,
	ClassPool: { string }?,
	Presentation: CombatTypes.PresentationKeys?,
	ActOrder: number,
	MonsterPoolIds: { string },
	ElitePoolIds: { string },
	BossMonsterId: string,
	EventPoolIds: { string },
	PuzzlePoolIds: { string },
	BaseShardReward: number,
	PlaceWeights: { [string]: number }?,
	ThreatBudgetBase: number?,
	ThreatBudgetPerDepth: number?,
}

export type PackDef = {
	Id: string,
	Name: string,
	Description: string,
	IsBase: boolean,
	GamePassId: number?,
	Unlock: UnlockMetadata,
	Tags: { string }?,
}

export type AnyContentDef =
	WeaponDef
	| RuneDef
	| ScrollDef
	| ClassDef
	| RaceDef
	| MonsterDef
	| EventDef
	| PuzzleDef
	| ActDef

return table.freeze({})
