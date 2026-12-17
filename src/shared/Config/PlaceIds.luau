--!strict

-- Multi-place universe IDs. Replace stub values (0) with published Creator Hub place IDs.

local PlaceIds = table.freeze({
	LobbyPlaceId = 0,
	GamePlaceId = 0,
})

export type PlaceIdMap = typeof(PlaceIds)

return PlaceIds
