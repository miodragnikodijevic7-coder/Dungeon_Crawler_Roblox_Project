--!strict

-- Client SFX Router listening to Remotes.PresentationEvent.
-- Registry table maps every SfxKey to audio settings with safe silent fallback when SoundId == "".

local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")
local Workspace = game:GetService("Workspace")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

export type SfxEntry = {
	SoundId: string,
	Volume: number,
	PitchMin: number,
	PitchMax: number,
	Is2D: boolean?,
}

local function makeSfx(volume: number?, pitchMin: number?, pitchMax: number?, is2D: boolean?): SfxEntry
	return {
		SoundId = "",
		Volume = volume or 0.65,
		PitchMin = pitchMin or 0.95,
		PitchMax = pitchMax or 1.05,
		Is2D = is2D,
	}
end

local SFX_REGISTRY: { [string]: SfxEntry } = {
	-- Equip & Weapons
	Weapon_Equip = makeSfx(0.55, 0.98, 1.04),
	Sword_Draw = makeSfx(0.60, 0.96, 1.04),
	Sword_Swing_1 = makeSfx(0.65, 0.94, 1.04),
	Sword_Swing_2 = makeSfx(0.65, 0.98, 1.08),
	Sword_Swing_3 = makeSfx(0.75, 0.90, 1.00),
	Sword_Crit_Impact = makeSfx(0.85, 0.92, 1.02),
	Sword_GuardBreak = makeSfx(0.85, 0.88, 0.98),

	Staff_Draw = makeSfx(0.55, 0.96, 1.04),
	Staff_Bolt_1 = makeSfx(0.60, 0.95, 1.06),
	Staff_Bolt_2 = makeSfx(0.60, 1.00, 1.10),
	Staff_Bolt_3 = makeSfx(0.70, 0.92, 1.04),
	Staff_Crit_Impact = makeSfx(0.85, 0.92, 1.02),
	Staff_Orb_Launch = makeSfx(0.75, 0.88, 0.98),

	Knife_Draw = makeSfx(0.55, 1.00, 1.08),
	Knife_Swipe_1 = makeSfx(0.55, 1.00, 1.10),
	Knife_Swipe_2 = makeSfx(0.55, 1.02, 1.12),
	Knife_Swipe_3 = makeSfx(0.58, 1.04, 1.14),
	Knife_Swipe_4 = makeSfx(0.60, 1.06, 1.16),
	Knife_Swipe_5 = makeSfx(0.68, 0.96, 1.06),
	Knife_Crit_Rend = makeSfx(0.82, 0.95, 1.05),
	Knife_Lunge = makeSfx(0.70, 0.98, 1.08),

	-- Defense, Status & Core Feedback
	Dash_Whoosh = makeSfx(0.62, 0.95, 1.08),
	Air_PhaseBlink = makeSfx(0.72, 0.95, 1.08),
	Dodge_Whoosh = makeSfx(0.65, 1.00, 1.12),
	Parry_Ready = makeSfx(0.55, 0.96, 1.04),
	Parry_Clang = makeSfx(0.85, 0.96, 1.06),
	Parry_Fail = makeSfx(0.55, 0.85, 0.95),
	Shield_Apply = makeSfx(0.65, 0.95, 1.05),
	Shield_Break = makeSfx(0.85, 0.90, 1.02),
	Poise_Shatter = makeSfx(0.90, 0.88, 0.98),
	Heal_Chime = makeSfx(0.65, 0.98, 1.05),
	Death_Impact = makeSfx(0.80, 0.88, 0.98),

	-- Scrolls & Runes
	Scroll_Cast = makeSfx(0.65, 0.96, 1.04),
	Scroll_Aether_Lance_Fire = makeSfx(0.75, 0.96, 1.06),
	Scroll_Aether_Hit = makeSfx(0.72, 0.94, 1.06),
	Scroll_Aether_Nova_Blast = makeSfx(0.88, 0.88, 0.98),
	Scroll_Aether_Nova_Impact = makeSfx(0.80, 0.90, 1.02),
	Scroll_Whisper_Ward_Chime = makeSfx(0.70, 0.96, 1.04),
	Scroll_Earth_Pulse = makeSfx(0.75, 0.88, 0.98),
	Scroll_Whisper_Glyph_Shatter = makeSfx(0.82, 0.92, 1.04),
	Scroll_Spirit_Detonate = makeSfx(0.80, 0.92, 1.04),
	Scroll_Learn_Chime = makeSfx(0.65, 1.0, 1.0, true),
	Scroll_Burn_Chime = makeSfx(0.65, 1.0, 1.0, true),
	Scroll_Burn_Ember = makeSfx(0.65, 1.0, 1.0, true),

	Rune_Earth_Impact = makeSfx(0.78, 0.90, 1.00),
	Earth_Shockwave_Hit = makeSfx(0.75, 0.88, 0.98),
	Rune_Fire_Burst = makeSfx(0.80, 0.92, 1.02),
	Fire_Ignite_Burst = makeSfx(0.78, 0.92, 1.04),
	Rune_Water_Chime = makeSfx(0.65, 0.98, 1.06),
	Rune_Spirit_Resonance = makeSfx(0.72, 0.95, 1.05),
	Run_Player_Spawn = makeSfx(0.60, 1.0, 1.0, true),
	UI_Unlock_Reconciled = makeSfx(0.60, 1.0, 1.0, true),
}

local _running = false
local _presentationConn: RBXScriptConnection? = nil

local function preloadRegisteredSounds(): ()
	local instances: { Instance } = {}
	local seen: { [string]: boolean } = {}
	for _, entry in pairs(SFX_REGISTRY) do
		if entry.SoundId ~= "" and not seen[entry.SoundId] then
			seen[entry.SoundId] = true
			local sound = Instance.new("Sound")
			sound.SoundId = entry.SoundId
			table.insert(instances, sound)
		end
	end
	if #instances == 0 then
		return
	end
	task.spawn(function()
		pcall(function()
			ContentProvider:PreloadAsync(instances)
		end)
		for _, inst in ipairs(instances) do
			inst:Destroy()
		end
	end)
end

local function findEntityRootPart(entityId: string?): BasePart?
	if entityId == nil or entityId == "" then
		return nil
	end
	for _, player in ipairs(Players:GetPlayers()) do
		local char = player.Character
		if char ~= nil and char:GetAttribute("EntityId") == entityId then
			local hrp = char:FindFirstChild("HumanoidRootPart")
			if hrp ~= nil and hrp:IsA("BasePart") then
				return hrp
			end
		end
	end
	local encounter = Workspace:FindFirstChild("ActiveEncounter")
	if encounter ~= nil then
		for _, child in ipairs(encounter:GetChildren()) do
			if child:IsA("Model") and child:GetAttribute("EntityId") == entityId then
				if child.PrimaryPart ~= nil then
					return child.PrimaryPart
				end
			end
		end
	end
	return nil
end

local function playSfx(sfxKey: string, entityId: string?, worldPosition: Vector3?): ()
	local entry = SFX_REGISTRY[sfxKey]
	if entry == nil or entry.SoundId == "" then
		-- Safe silent fallback when SoundId == "".
		return
	end

	local pitch = entry.PitchMin + math.random() * math.max(0, entry.PitchMax - entry.PitchMin)
	local sound = Instance.new("Sound")
	sound.Name = "Sfx_" .. sfxKey
	sound.SoundId = entry.SoundId
	sound.Volume = entry.Volume
	sound.PlaybackSpeed = pitch

	if entry.Is2D == true then
		SoundService:PlayLocalSound(sound)
		sound:Destroy()
		return
	end

	local parentPart = findEntityRootPart(entityId)
	if parentPart ~= nil then
		sound.RollOffMaxDistance = 75
		sound.Parent = parentPart
		sound:Play()
		sound.Ended:Connect(function()
			sound:Destroy()
		end)
		return
	end

	if worldPosition ~= nil then
		local anchor = Instance.new("Part")
		anchor.Name = "SfxAnchor"
		anchor.Size = Vector3.new(0.2, 0.2, 0.2)
		anchor.Transparency = 1
		anchor.Anchored = true
		anchor.CanCollide = false
		anchor.CanQuery = false
		anchor.CanTouch = false
		anchor.CFrame = CFrame.new(worldPosition)
		anchor.Parent = Workspace

		sound.RollOffMaxDistance = 75
		sound.Parent = anchor
		sound:Play()
		sound.Ended:Connect(function()
			anchor:Destroy()
		end)
		return
	end

	SoundService:PlayLocalSound(sound)
	sound:Destroy()
end

local function handlePresentationEvent(_eventType: unknown, rawPayload: unknown): ()
	if typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }
	local sfxKey = payload["SfxKey"]
	if typeof(sfxKey) ~= "string" or sfxKey == "" then
		return
	end

	local rawEntityId = payload["EntityId"] or payload["TargetId"] or payload["DefenderId"] or payload["SourceId"]
	local entityId = if typeof(rawEntityId) == "string" then rawEntityId else nil
	local rawPos = payload["Position"] or payload["Origin"]
	local worldPos = if typeof(rawPos) == "Vector3" then rawPos :: Vector3 else nil

	playSfx(sfxKey, entityId, worldPos)
end

local SfxRouter = {}

SfxRouter.Registry = SFX_REGISTRY

function SfxRouter:Play(sfxKey: string, entityId: string?, worldPosition: Vector3?): ()
	playSfx(sfxKey, entityId, worldPosition)
end

function SfxRouter:Start(): ()
	if _running then
		return
	end
	_running = true

	preloadRegisteredSounds()

	local gameRemotes = Remotes.GetGameRemotes()
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
end

function SfxRouter:Stop(): ()
	if not _running then
		return
	end
	_running = false

	if _presentationConn ~= nil then
		_presentationConn:Disconnect()
		_presentationConn = nil
	end
end

return SfxRouter
