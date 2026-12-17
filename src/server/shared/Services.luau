--!strict

-- Runtime service locator holding typed CombatAPI + core server service references.
-- Positioned at Layer 4.5 (above Stage 1 core services, below Stage 2+ game/lobby systems)
-- so CombatAPI is registered at runtime with zero cyclic requires.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)

local DataService = require(script.Parent.DataService)
local EntityManager = require(script.Parent.EntityManager)
local EventBus = require(script.Parent.EventBus)
local PackService = require(script.Parent.PackService)
local PresentationBus = require(script.Parent.PresentationBus)
local RunHandoffService = require(script.Parent.RunHandoffService)
local TeleportAdapter = require(script.Parent.TeleportAdapter)

export type ServiceLocator = {
	CombatAPI: CombatTypes.CombatAPI?,
	RunBus: CombatTypes.EventBus?,
	EventBus: typeof(EventBus),
	PresentationBus: typeof(PresentationBus),
	EntityManager: typeof(EntityManager),
	DataService: typeof(DataService),
	RunHandoffService: typeof(RunHandoffService),
	TeleportAdapter: typeof(TeleportAdapter),
	PackService: typeof(PackService),
	ContentRegistry: typeof(ContentRegistry),

	SetCombatAPI: (self: ServiceLocator, api: CombatTypes.CombatAPI) -> (),
	GetCombatAPI: (self: ServiceLocator) -> CombatTypes.CombatAPI,
	SetRunBus: (self: ServiceLocator, bus: CombatTypes.EventBus) -> (),
	GetRunBus: (self: ServiceLocator) -> CombatTypes.EventBus,
	Reset: (self: ServiceLocator) -> (),
}

local Services: ServiceLocator = {
	CombatAPI = nil,
	RunBus = nil,
	EventBus = EventBus,
	PresentationBus = PresentationBus,
	EntityManager = EntityManager,
	DataService = DataService,
	RunHandoffService = RunHandoffService,
	TeleportAdapter = TeleportAdapter,
	PackService = PackService,
	ContentRegistry = ContentRegistry,

	SetCombatAPI = function(self: ServiceLocator, api: CombatTypes.CombatAPI): ()
		self.CombatAPI = api
	end,

	GetCombatAPI = function(self: ServiceLocator): CombatTypes.CombatAPI
		local api = self.CombatAPI
		assert(api ~= nil, "Services.CombatAPI has not been registered yet")
		return api
	end,

	SetRunBus = function(self: ServiceLocator, bus: CombatTypes.EventBus): ()
		self.RunBus = bus
	end,

	GetRunBus = function(self: ServiceLocator): CombatTypes.EventBus
		local bus = self.RunBus
		assert(bus ~= nil, "Services.RunBus has not been registered yet")
		return bus
	end,

	Reset = function(self: ServiceLocator): ()
		self.CombatAPI = nil
		self.RunBus = nil
	end,
}

return Services
