--!strict

-- Auto-indexes content ModuleScripts under src/shared/Content/{Weapons,Runes,Scrolls,Classes,Races,Monsters,Events,Puzzles,Acts}.
-- Supports single-def and array-of-defs modules cleanly, indexing by Id, Category, PackId, Element, ClassPool, Rarity, and Tags.

local ContentIds = require(script.Parent.Parent.Config.ContentIds)
local ContentTypes = require(script.Parent.Parent.Types.ContentTypes)

export type ContentCategory = ContentTypes.ContentCategory
export type ElementType = ContentTypes.ElementType
export type RarityType = ContentTypes.RarityType
export type AnyContentDef = ContentTypes.AnyContentDef

export type ContentFilter = {
	Category: ContentCategory?,
	PackId: string?,
	PackIds: { string }?,
	Element: ElementType?,
	ClassId: string?,
	Rarity: RarityType?,
	Tag: string?,
	TagsAll: { string }?,
}

local CATEGORIES: { ContentCategory } = {
	"Weapons" :: ContentCategory,
	"Runes" :: ContentCategory,
	"Scrolls" :: ContentCategory,
	"Classes" :: ContentCategory,
	"Races" :: ContentCategory,
	"Monsters" :: ContentCategory,
	"Events" :: ContentCategory,
	"Puzzles" :: ContentCategory,
	"Acts" :: ContentCategory,
}
table.freeze(CATEGORIES)

local VALID_CATEGORIES: { [string]: boolean } = {}
for _, category in ipairs(CATEGORIES) do
	VALID_CATEGORIES[category] = true
end

local _initialized = false
local _byId: { [string]: AnyContentDef } = {}
local _categoryById: { [string]: ContentCategory } = {}
local _byCategory: { [string]: { AnyContentDef } } = {}
local _byPack: { [string]: { AnyContentDef } } = {}
local _byElement: { [string]: { AnyContentDef } } = {}
local _byClassPool: { [string]: { AnyContentDef } } = {}
local _byRarity: { [string]: { AnyContentDef } } = {}
local _byTag: { [string]: { AnyContentDef } } = {}

local function clearIndexes(): ()
	table.clear(_byId)
	table.clear(_categoryById)
	table.clear(_byCategory)
	table.clear(_byPack)
	table.clear(_byElement)
	table.clear(_byClassPool)
	table.clear(_byRarity)
	table.clear(_byTag)

	for _, category in ipairs(CATEGORIES) do
		_byCategory[category] = {}
	end
end

clearIndexes()

local function appendToMapList(map: { [string]: { AnyContentDef } }, key: string, def: AnyContentDef): ()
	local list = map[key]
	if list == nil then
		list = {}
		map[key] = list
	end
	table.insert(list, def)
end

local function cloneDefList(list: { AnyContentDef }?): { AnyContentDef }
	if list == nil then
		return {}
	end
	return table.clone(list)
end

local function isDefRecord(value: unknown): boolean
	if typeof(value) ~= "table" then
		return false
	end
	local record = value :: { [string]: unknown }
	return typeof(record["Id"]) == "string" and (record["Id"] :: string) ~= ""
end

local function indexSingleDef(category: ContentCategory, rawDef: AnyContentDef): ()
	assert(VALID_CATEGORIES[category], string.format("Unknown content category: %s", tostring(category)))
	assert(typeof(rawDef.Id) == "string" and rawDef.Id ~= "", "Content definition must have a non-empty string Id")
	assert(
		_byId[rawDef.Id] == nil,
		string.format("Duplicate content Id '%s' while indexing category '%s'", rawDef.Id, category)
	)

	-- Default PackId to "Base" when omitted by a content module.
	local packId = if typeof(rawDef.PackId) == "string" and rawDef.PackId ~= ""
		then rawDef.PackId
		else ContentIds.Packs.Base

	if rawDef.PackId == nil or rawDef.PackId == "" then
		local mutableView = (rawDef :: unknown) :: { [string]: unknown }
		mutableView["PackId"] = packId
	end

	_byId[rawDef.Id] = rawDef
	_categoryById[rawDef.Id] = category
	appendToMapList(_byCategory, category, rawDef)
	appendToMapList(_byPack, packId, rawDef)

	local element = rawDef.Element
	if element ~= nil then
		appendToMapList(_byElement, element, rawDef)
	end

	local classPool = rawDef.ClassPool
	if classPool ~= nil then
		local seenClass: { [string]: boolean } = {}
		for _, classId in ipairs(classPool) do
			if not seenClass[classId] then
				seenClass[classId] = true
				appendToMapList(_byClassPool, classId, rawDef)
			end
		end
	end

	local rarity = rawDef.Rarity
	if rarity ~= nil then
		appendToMapList(_byRarity, rarity, rawDef)
	end

	local tags = rawDef.Tags
	if tags ~= nil then
		local seenTag: { [string]: boolean } = {}
		for _, tag in ipairs(tags) do
			if not seenTag[tag] then
				seenTag[tag] = true
				appendToMapList(_byTag, tag, rawDef)
			end
		end
	end
end

local function collectModuleScripts(container: Instance, out: { ModuleScript }): ()
	local children = container:GetChildren()
	table.sort(children, function(a: Instance, b: Instance): boolean
		return a.Name < b.Name
	end)

	for _, child in ipairs(children) do
		if child:IsA("ModuleScript") then
			table.insert(out, child)
		elseif child:IsA("Folder") then
			collectModuleScripts(child, out)
		end
	end
end

local ContentRegistry = {}
ContentRegistry.Categories = CATEGORIES

function ContentRegistry:Reset(): ()
	_initialized = false
	clearIndexes()
end

function ContentRegistry:Register(category: ContentCategory, def: AnyContentDef): ()
	_initialized = true
	indexSingleDef(category, def)
end

function ContentRegistry:RegisterModulePayload(
	category: ContentCategory,
	payload: unknown,
	sourceLabel: string?
): number
	_initialized = true
	local label = sourceLabel or category
	assert(
		typeof(payload) == "table",
		string.format("Content module '%s' must return a definition table or array of definitions", label)
	)

	if isDefRecord(payload) then
		indexSingleDef(category, payload :: AnyContentDef)
		return 1
	end

	local list = payload :: { [number]: unknown }
	if #list == 0 and next(payload :: { [unknown]: unknown }) ~= nil then
		error(
			string.format(
				"Content module '%s' returned a non-empty dictionary missing a valid string Id",
				label
			)
		)
	end

	local count = 0
	for index, item in ipairs(list) do
		assert(
			isDefRecord(item),
			string.format("Content module '%s' element #%d is missing a valid string Id", label, index)
		)
		indexSingleDef(category, item :: AnyContentDef)
		count += 1
	end

	return count
end

function ContentRegistry:Init(contentRoot: Instance?): ()
	if _initialized and contentRoot == nil then
		return
	end

	clearIndexes()
	_initialized = true

	local root = contentRoot or script.Parent
	if root == nil then
		return
	end

	for i = 1, #CATEGORIES do
		local category: ContentCategory = CATEGORIES[i]
		local folder = root:FindFirstChild(category)
		if folder ~= nil then
			local modules: { ModuleScript } = {}
			collectModuleScripts(folder, modules)
			for _, moduleScript in ipairs(modules) do
				local ok, result = pcall(require, moduleScript)
				assert(
					ok,
					string.format(
						"Failed to require content module '%s.%s': %s",
						category,
						moduleScript.Name,
						tostring(result)
					)
				)
				ContentRegistry:RegisterModulePayload(category, result, string.format("%s.%s", category, moduleScript.Name))
			end
		end
	end
end

local function ensureInitialized(self: typeof(ContentRegistry)): ()
	if not _initialized then
		self:Init()
	end
end

function ContentRegistry:GetById(id: string): AnyContentDef?
	ensureInitialized(self)
	return _byId[id]
end

function ContentRegistry:GetCategory(id: string): ContentCategory?
	ensureInitialized(self)
	return _categoryById[id]
end

function ContentRegistry:GetPackId(id: string): string?
	ensureInitialized(self)
	local def = _byId[id]
	if def == nil then
		return nil
	end
	return if typeof(def.PackId) == "string" and def.PackId ~= "" then def.PackId else ContentIds.Packs.Base
end

function ContentRegistry:GetByCategory(category: ContentCategory): { AnyContentDef }
	ensureInitialized(self)
	return cloneDefList(_byCategory[category])
end

function ContentRegistry:GetByPack(packId: string): { AnyContentDef }
	ensureInitialized(self)
	return cloneDefList(_byPack[packId])
end

function ContentRegistry:GetByElement(element: ElementType): { AnyContentDef }
	ensureInitialized(self)
	return cloneDefList(_byElement[element])
end

function ContentRegistry:GetByClassPool(classId: string): { AnyContentDef }
	ensureInitialized(self)
	return cloneDefList(_byClassPool[classId])
end

function ContentRegistry:GetByRarity(rarity: RarityType): { AnyContentDef }
	ensureInitialized(self)
	return cloneDefList(_byRarity[rarity])
end

function ContentRegistry:GetByTag(tag: string): { AnyContentDef }
	ensureInitialized(self)
	return cloneDefList(_byTag[tag])
end

function ContentRegistry:GetAllIds(): { string }
	ensureInitialized(self)
	local ids: { string } = {}
	for id in pairs(_byId) do
		table.insert(ids, id)
	end
	table.sort(ids)
	return ids
end

local function containsString(list: { string }?, target: string): boolean
	if list == nil then
		return false
	end
	for _, value in ipairs(list) do
		if value == target then
			return true
		end
	end
	return false
end

function ContentRegistry:Query(filter: ContentFilter): { AnyContentDef }
	ensureInitialized(self)

	local packSet: { [string]: boolean }? = nil
	if filter.PackIds ~= nil then
		local set: { [string]: boolean } = {}
		for _, packId in ipairs(filter.PackIds) do
			set[packId] = true
		end
		packSet = set
	end

	-- Pick the narrowest candidate bucket available.
	local candidates: { AnyContentDef }
	if filter.Category ~= nil then
		candidates = _byCategory[filter.Category] or {}
	elseif filter.PackId ~= nil then
		candidates = _byPack[filter.PackId] or {}
	elseif filter.Element ~= nil then
		candidates = _byElement[filter.Element] or {}
	elseif filter.ClassId ~= nil then
		candidates = _byClassPool[filter.ClassId] or {}
	elseif filter.Rarity ~= nil then
		candidates = _byRarity[filter.Rarity] or {}
	elseif filter.Tag ~= nil then
		candidates = _byTag[filter.Tag] or {}
	else
		candidates = {}
		for _, category in ipairs(CATEGORIES) do
			local list = _byCategory[category]
			if list ~= nil then
				for _, def in ipairs(list) do
					table.insert(candidates, def)
				end
			end
		end
	end

	local results: { AnyContentDef } = {}
	for _, def in ipairs(candidates) do
		local matches = true

		if filter.Category ~= nil and _categoryById[def.Id] ~= filter.Category then
			matches = false
		end

		if matches and filter.PackId ~= nil and def.PackId ~= filter.PackId then
			matches = false
		end

		if matches and packSet ~= nil and not packSet[def.PackId] then
			matches = false
		end

		if matches and filter.Element ~= nil and def.Element ~= filter.Element then
			matches = false
		end

		if matches and filter.ClassId ~= nil and not containsString(def.ClassPool, filter.ClassId) then
			matches = false
		end

		if matches and filter.Rarity ~= nil and def.Rarity ~= filter.Rarity then
			matches = false
		end

		if matches and filter.Tag ~= nil and not containsString(def.Tags, filter.Tag) then
			matches = false
		end

		if matches and filter.TagsAll ~= nil then
			for _, requiredTag in ipairs(filter.TagsAll) do
				if not containsString(def.Tags, requiredTag) then
					matches = false
					break
				end
			end
		end

		if matches then
			table.insert(results, def)
		end
	end

	return results
end

return ContentRegistry
