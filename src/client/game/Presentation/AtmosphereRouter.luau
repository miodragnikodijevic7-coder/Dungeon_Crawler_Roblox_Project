--!strict

-- Client Atmosphere & Lighting Medium:
--   - Listens to RunStateSync (State.ActIndex / CurrentActId) and Workspace/ActiveArena attributes (ActId / ActIndex).
--   - Resolves the matching BiomePresentationRegistry AtmospherePreset and smoothly transitions Lighting,
--     Atmosphere, and ColorCorrectionEffect instances.

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local Workspace = game:GetService("Workspace")

local BiomePresentationRegistry = require(ReplicatedStorage.Shared.Assets.BiomePresentationRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local MANAGED_ATMOSPHERE_NAME = "BiomeAtmosphere"
local MANAGED_COLOR_CORRECTION_NAME = "BiomeColorCorrection"
local TRANSITION_DURATION_SECONDS = 1.1

local _running = false
local _hasAppliedInitial = false
local _appliedBiomeId: string? = nil

local _stateActId: string? = nil
local _stateActIndex: number? = nil
local _arenaActId: string? = nil
local _arenaActIndex: number? = nil

local _syncConn: RBXScriptConnection? = nil
local _workspaceAddedConn: RBXScriptConnection? = nil
local _workspaceRemovedConn: RBXScriptConnection? = nil
local _arenaAttrConns: { RBXScriptConnection } = {}
local _observedArena: Instance? = nil
local _activeTweens: { Tween } = {}

local function cancelActiveTweens(): ()
	for _, tween in ipairs(_activeTweens) do
		tween:Cancel()
	end
	table.clear(_activeTweens)
end

local function disconnectArenaAttrConns(): ()
	for _, conn in ipairs(_arenaAttrConns) do
		conn:Disconnect()
	end
	table.clear(_arenaAttrConns)
	_observedArena = nil
end

local function ensureAtmosphereInstance(): Atmosphere
	local named = Lighting:FindFirstChild(MANAGED_ATMOSPHERE_NAME)
	if named ~= nil and named:IsA("Atmosphere") then
		return named
	end
	local existing = Lighting:FindFirstChildOfClass("Atmosphere")
	if existing ~= nil then
		existing.Name = MANAGED_ATMOSPHERE_NAME
		return existing
	end
	local atmosphere = Instance.new("Atmosphere")
	atmosphere.Name = MANAGED_ATMOSPHERE_NAME
	atmosphere.Parent = Lighting
	return atmosphere
end

local function ensureColorCorrectionInstance(): ColorCorrectionEffect
	local named = Lighting:FindFirstChild(MANAGED_COLOR_CORRECTION_NAME)
	if named ~= nil and named:IsA("ColorCorrectionEffect") then
		named.Enabled = true
		return named
	end
	local existing = Lighting:FindFirstChildOfClass("ColorCorrectionEffect")
	if existing ~= nil then
		existing.Name = MANAGED_COLOR_CORRECTION_NAME
		existing.Enabled = true
		return existing
	end
	local cc = Instance.new("ColorCorrectionEffect")
	cc.Name = MANAGED_COLOR_CORRECTION_NAME
	cc.Enabled = true
	cc.Parent = Lighting
	return cc
end

local function applyBiomePreset(biomeId: string, instant: boolean): ()
	if _appliedBiomeId == biomeId and _hasAppliedInitial then
		return
	end
	_appliedBiomeId = biomeId
	_hasAppliedInitial = true

	local preset = BiomePresentationRegistry:GetAtmosphere(biomeId)
	local atmosphere = ensureAtmosphereInstance()
	local colorCorrection = ensureColorCorrectionInstance()

	Lighting.GlobalShadows = true
	cancelActiveTweens()

	if instant then
		Lighting.ClockTime = preset.ClockTime
		Lighting.Brightness = preset.Brightness
		Lighting.Ambient = preset.Ambient
		Lighting.OutdoorAmbient = preset.OutdoorAmbient
		Lighting.ColorShift_Top = preset.ColorShift_Top
		Lighting.FogColor = preset.FogColor

		atmosphere.Density = preset.AtmosphereDensity
		atmosphere.Haze = preset.AtmosphereHaze
		atmosphere.Color = preset.AtmosphereColor
		atmosphere.Decay = preset.AtmosphereDecay

		colorCorrection.Saturation = preset.ColorCorrectionSaturation
		colorCorrection.Contrast = preset.ColorCorrectionContrast
		colorCorrection.TintColor = preset.ColorCorrectionTint
		return
	end

	local tweenInfo = TweenInfo.new(TRANSITION_DURATION_SECONDS, Enum.EasingStyle.Sine, Enum.EasingDirection.Out)

	local lightingTween = TweenService:Create(Lighting, tweenInfo, {
		ClockTime = preset.ClockTime,
		Brightness = preset.Brightness,
		Ambient = preset.Ambient,
		OutdoorAmbient = preset.OutdoorAmbient,
		ColorShift_Top = preset.ColorShift_Top,
		FogColor = preset.FogColor,
	})
	local atmosphereTween = TweenService:Create(atmosphere, tweenInfo, {
		Density = preset.AtmosphereDensity,
		Haze = preset.AtmosphereHaze,
		Color = preset.AtmosphereColor,
		Decay = preset.AtmosphereDecay,
	})
	local ccTween = TweenService:Create(colorCorrection, tweenInfo, {
		Saturation = preset.ColorCorrectionSaturation,
		Contrast = preset.ColorCorrectionContrast,
		TintColor = preset.ColorCorrectionTint,
	})

	table.insert(_activeTweens, lightingTween)
	table.insert(_activeTweens, atmosphereTween)
	table.insert(_activeTweens, ccTween)

	lightingTween:Play()
	atmosphereTween:Play()
	ccTween:Play()
end

local function refreshAtmosphere(instant: boolean): ()
	local effectiveActId = _arenaActId or _stateActId
	local effectiveActIndex = _arenaActIndex or _stateActIndex
	local biomeId = BiomePresentationRegistry:ResolveBiomeId(effectiveActId, effectiveActIndex)
	applyBiomePreset(biomeId, instant)
end

local function readArenaAttributes(arena: Instance): ()
	local rawActId = arena:GetAttribute("ActId")
	_arenaActId = if typeof(rawActId) == "string" and rawActId ~= "" then rawActId else nil
	local rawActIdx = arena:GetAttribute("ActIndex")
	_arenaActIndex = if typeof(rawActIdx) == "number" then rawActIdx else nil
end

local function observeArenaInstance(arena: Instance?): ()
	if arena == _observedArena then
		return
	end
	disconnectArenaAttrConns()
	if arena == nil then
		_arenaActId = nil
		_arenaActIndex = nil
		return
	end

	_observedArena = arena
	readArenaAttributes(arena)
	refreshAtmosphere(not _hasAppliedInitial)

	table.insert(
		_arenaAttrConns,
		arena:GetAttributeChangedSignal("ActId"):Connect(function()
			readArenaAttributes(arena)
			refreshAtmosphere(false)
		end)
	)
	table.insert(
		_arenaAttrConns,
		arena:GetAttributeChangedSignal("ActIndex"):Connect(function()
			readArenaAttributes(arena)
			refreshAtmosphere(false)
		end)
	)
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }
	local state = tbl["State"]
	if typeof(state) ~= "table" then
		return
	end
	local stateTbl = state :: { [string]: unknown }
	local changed = false

	local nextActId: string? = nil
	if typeof(stateTbl["CurrentActId"]) == "string" then
		nextActId = stateTbl["CurrentActId"] :: string
	elseif typeof(stateTbl["ActId"]) == "string" then
		nextActId = stateTbl["ActId"] :: string
	end
	if nextActId ~= nil and nextActId ~= _stateActId then
		_stateActId = nextActId
		changed = true
	end

	if typeof(stateTbl["ActIndex"]) == "number" then
		local nextIdx = stateTbl["ActIndex"] :: number
		if nextIdx ~= _stateActIndex then
			_stateActIndex = nextIdx
			changed = true
		end
	end

	if changed then
		refreshAtmosphere(not _hasAppliedInitial)
	end
end

local AtmosphereRouter = {}

function AtmosphereRouter:ApplyBiome(actId: string?, actIndex: number?, instant: boolean?): ()
	local biomeId = BiomePresentationRegistry:ResolveBiomeId(actId, actIndex)
	applyBiomePreset(biomeId, instant == true)
end

function AtmosphereRouter:GetAppliedBiomeId(): string?
	return _appliedBiomeId
end

function AtmosphereRouter:Start(): ()
	if _running then
		return
	end
	_running = true

	local existingArena = Workspace:FindFirstChild("ActiveArena")
	if existingArena ~= nil then
		observeArenaInstance(existingArena)
	else
		-- Apply Act1_Forest twilight preset immediately on join so there is no bright default flash.
		refreshAtmosphere(true)
	end

	_workspaceAddedConn = Workspace.ChildAdded:Connect(function(child: Instance)
		if child.Name == "ActiveArena" then
			observeArenaInstance(child)
		end
	end)

	_workspaceRemovedConn = Workspace.ChildRemoved:Connect(function(child: Instance)
		if child == _observedArena then
			observeArenaInstance(nil)
		end
	end)

	local gameRemotes = Remotes.GetGameRemotes()
	_syncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
end

function AtmosphereRouter:Stop(): ()
	if not _running then
		return
	end
	_running = false

	cancelActiveTweens()
	if _syncConn ~= nil then
		_syncConn:Disconnect()
		_syncConn = nil
	end
	if _workspaceAddedConn ~= nil then
		_workspaceAddedConn:Disconnect()
		_workspaceAddedConn = nil
	end
	if _workspaceRemovedConn ~= nil then
		_workspaceRemovedConn:Disconnect()
		_workspaceRemovedConn = nil
	end
	disconnectArenaAttrConns()
	_appliedBiomeId = nil
	_hasAppliedInitial = false
end

return AtmosphereRouter
