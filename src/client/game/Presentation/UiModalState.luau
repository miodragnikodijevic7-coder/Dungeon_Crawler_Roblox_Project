--!strict

-- Shared modal UI state guard & Vespera graybox theme utilities for Game Loop UI mediums.
-- Tracks open modal panels (Map, Encounter, Campfire, Extraction) so InputController ignores
-- combat inputs while any menu is open, and provides cohesive muted charcoal/slate + bone/Aether styling.

local Players = game:GetService("Players")

export type ModalKey = "Map" | "Encounter" | "Campfire" | "Extraction" | "Lobby"

export type ModalChangeListener = (anyOpen: boolean, changedKey: ModalKey, isOpen: boolean) -> ()

local Theme = table.freeze({
	Backdrop = Color3.fromRGB(8, 10, 14),
	PanelBg = Color3.fromRGB(16, 20, 28),
	PanelAlt = Color3.fromRGB(22, 27, 38),
	CardBg = Color3.fromRGB(24, 29, 40),
	CardHover = Color3.fromRGB(32, 39, 54),
	CardDisabled = Color3.fromRGB(18, 21, 28),
	StrokeMuted = Color3.fromRGB(68, 78, 98),
	StrokeBright = Color3.fromRGB(118, 134, 162),
	TextBone = Color3.fromRGB(238, 236, 228),
	TextMuted = Color3.fromRGB(156, 168, 188),
	TextDim = Color3.fromRGB(110, 120, 138),
	Aether = Color3.fromRGB(95, 212, 255),
	AetherDim = Color3.fromRGB(48, 114, 148),
	Gold = Color3.fromRGB(242, 198, 96),
	Danger = Color3.fromRGB(228, 86, 86),
	Success = Color3.fromRGB(98, 214, 146),
	Ember = Color3.fromRGB(245, 134, 66),
	Spirit = Color3.fromRGB(192, 116, 252),
})

local ElementColors: { [string]: Color3 } = {
	Earth = Color3.fromRGB(198, 150, 78),
	Water = Color3.fromRGB(68, 190, 250),
	Fire = Color3.fromRGB(245, 112, 48),
	Air = Color3.fromRGB(162, 240, 224),
	Spirit = Color3.fromRGB(192, 102, 252),
	Aether = Color3.fromRGB(95, 212, 255),
	Neutral = Color3.fromRGB(152, 164, 184),
}
table.freeze(ElementColors)

local RarityColors: { [string]: Color3 } = {
	Common = Color3.fromRGB(178, 186, 198),
	Uncommon = Color3.fromRGB(102, 214, 142),
	Rare = Color3.fromRGB(92, 184, 255),
	Epic = Color3.fromRGB(196, 118, 255),
	Legendary = Color3.fromRGB(248, 194, 78),
	Mythic = Color3.fromRGB(255, 106, 134),
}
table.freeze(RarityColors)

local _openModals: { [ModalKey]: boolean } = {}
local _listeners: { ModalChangeListener } = {}

local function computeAnyOpen(): boolean
	for _, isOpen in pairs(_openModals) do
		if isOpen then
			return true
		end
	end
	return false
end

local function syncPlayerAttribute(anyOpen: boolean): ()
	local localPlayer = Players.LocalPlayer
	if localPlayer ~= nil then
		localPlayer:SetAttribute("UiModalOpen", anyOpen)
	end
end

local UiModalState = {}
UiModalState.Theme = Theme
UiModalState.ElementColors = ElementColors
UiModalState.RarityColors = RarityColors

function UiModalState:SetModalOpen(key: ModalKey, isOpen: boolean): ()
	local prev = _openModals[key] == true
	if prev == isOpen then
		return
	end
	if isOpen then
		_openModals[key] = true
	else
		_openModals[key] = nil
	end

	local anyOpen = computeAnyOpen()
	syncPlayerAttribute(anyOpen)

	for _, listener in ipairs(table.clone(_listeners)) do
		listener(anyOpen, key, isOpen)
	end
end

function UiModalState:IsModalOpen(key: ModalKey): boolean
	return _openModals[key] == true
end

function UiModalState:IsAnyModalOpen(): boolean
	return computeAnyOpen()
end

function UiModalState:OnChanged(listener: ModalChangeListener): () -> ()
	table.insert(_listeners, listener)
	local disconnected = false
	return function()
		if disconnected then
			return
		end
		disconnected = true
		for i = #_listeners, 1, -1 do
			if _listeners[i] == listener then
				table.remove(_listeners, i)
				break
			end
		end
	end
end

function UiModalState:Reset(): ()
	table.clear(_openModals)
	syncPlayerAttribute(false)
end

function UiModalState.AddCorner(parent: GuiObject, radius: number): UICorner
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, radius)
	corner.Parent = parent
	return corner
end

function UiModalState.AddStroke(parent: GuiObject, color: Color3, thickness: number?): UIStroke
	local stroke = Instance.new("UIStroke")
	stroke.Color = color
	stroke.Thickness = thickness or 1.2
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Parent = parent
	return stroke
end

function UiModalState.AddPadding(parent: GuiObject, px: number, py: number?): UIPadding
	local pad = Instance.new("UIPadding")
	local vert = py or px
	pad.PaddingLeft = UDim.new(0, px)
	pad.PaddingRight = UDim.new(0, px)
	pad.PaddingTop = UDim.new(0, vert)
	pad.PaddingBottom = UDim.new(0, vert)
	pad.Parent = parent
	return pad
end

function UiModalState.CreateActionButton(
	parent: Instance,
	name: string,
	text: string,
	size: UDim2,
	accentColor: Color3?
): (TextButton, UIStroke)
	local accent = accentColor or Theme.StrokeMuted
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Size = size
	btn.BackgroundColor3 = Theme.CardBg
	btn.BackgroundTransparency = 0.08
	btn.BorderSizePixel = 0
	btn.AutoButtonColor = false
	btn.Active = true
	btn.Modal = true
	btn.Font = Enum.Font.GothamBold
	btn.Text = text
	btn.TextColor3 = Theme.TextBone
	btn.TextSize = 13
	btn.Parent = parent
	UiModalState.AddCorner(btn, 6)
	local stroke = UiModalState.AddStroke(btn, accent, 1.3)

	btn.MouseEnter:Connect(function()
		if btn.Active then
			btn.BackgroundColor3 = Theme.CardHover
		end
	end)
	btn.MouseLeave:Connect(function()
		btn.BackgroundColor3 = Theme.CardBg
	end)

	return btn, stroke
end

function UiModalState.CreateModalBackdrop(gui: ScreenGui, name: string, zIndex: number?): Frame
	local backdrop = Instance.new("Frame")
	backdrop.Name = name
	backdrop.Size = UDim2.fromScale(1, 1)
	backdrop.BackgroundColor3 = Theme.Backdrop
	backdrop.BackgroundTransparency = 0.38
	backdrop.BorderSizePixel = 0
	backdrop.Active = true
	backdrop.Visible = false
	backdrop.ZIndex = zIndex or 10
	backdrop.Parent = gui

	-- Full-screen click catcher ensures stray clicks around the modal never leak to world combat.
	local sink = Instance.new("TextButton")
	sink.Name = "ClickSink"
	sink.Size = UDim2.fromScale(1, 1)
	sink.BackgroundTransparency = 1
	sink.Text = ""
	sink.AutoButtonColor = false
	sink.Active = true
	sink.Modal = true
	sink.ZIndex = 0
	sink.Parent = backdrop

	return backdrop
end

return UiModalState
