-- Loaded at the end of functions/misc_functions.lua, after Sticky Fingers.
-- smods lets some packs offer consumables that you keep ("select") and
-- sometimes can also use at once. Sticky Fingers only knows "use" there, and
-- its release would keep the card instead. Offer the same choices as the
-- card's own buttons (G.UIDEF.use_and_sell_buttons).
local base = create_drag_target_from_card

local function can_select(card)
	local e = { config = { ref_table = card } }
	G.FUNCS.can_select_from_booster(e)
	return e.config.button ~= nil
end

-- Areas have fixed places, so make each one once instead of once per drag.
local covers = {}
local function cover(name, x, y, w, h)
	covers[name] = covers[name] or Moveable({ T = { x = x, y = y, w = w, h = h } })
	return covers[name]
end

function create_drag_target_from_card(card)
	local in_pack = card and G.STAGE == G.STAGES.RUN and G.pack_cards and card.area == G.pack_cards
		and card.ability.consumeable and booster_obj
	local select_area, can_also_use
	if in_pack then select_area, can_also_use = card:selectable_from_pack(booster_obj) end
	if not select_area then
		-- Sticky Fingers makes a new joker sell area on every drag; drop the old one.
		local t = G.DRAG_TARGETS
		if card and t and t.J_sell and t.J_sell ~= t.J_sell_vanilla then t.J_sell:remove() end
		return base(card)
	end

	local play, deck = G.play.T, G.deck.T
	drag_target({
		cover = cover("select", play.x, play.y - 2, play.w, play.h + 1),
		colour = adjust_alpha(G.C.GREEN, 0.9),
		text = { SMODS.get_select_text(card, booster_obj) or localize("b_select") },
		card = card,
		active_check = can_select,
		release_func = function(other)
			if can_select(other) then G.FUNCS.use_card({ config = { ref_table = other } }) end
		end,
	})
	if can_also_use then
		drag_target({
			cover = cover("use", deck.x + 0.2, deck.y - 5.1, deck.w - 0.1, 4.5),
			colour = adjust_alpha(G.C.RED, 0.9),
			text = { localize("b_use") },
			card = card,
			active_check = function(other) return other:can_use_consumeable() end,
			release_func = function(other)
				if other:can_use_consumeable() then
					G.FUNCS.use_card({ config = { ref_table = other, SMODS_use_card = true } })
				end
			end,
		})
	end
end
