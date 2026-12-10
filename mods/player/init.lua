-- Personaggio giocante 3D basato sul modello glTF human.gltf con animazioni multitrack.
-- Richiede client Luanti 5.17 o superiore per suonare più track insieme.

local MODEL = "human.gltf"

-- human.gltf non contiene né "images" né "textures": i 4 materiali/primitive
-- non hanno baseColorTexture, ma hanno tutti le UV (TEXCOORD_0). Per il visual
-- "mesh" Luanti si aspetta una texture per ogni mesh buffer/materiale, in
-- ordine: la stessa skin va quindi ripetuta 4 volte (una per primitiva).
-- La skin è un unico atlante 128x128 condiviso da tutte le facce del modello.
local MODEL_TEXTURE = "creative_demon.png"
local MODEL_TEXTURES = {MODEL_TEXTURE, MODEL_TEXTURE, MODEL_TEXTURE, MODEL_TEXTURE}

-- Il modello è alto 2 unità glTF; in Luanti 10 unità = 1 nodo,
-- quindi 9x dà circa 1.8 nodi, l'altezza di un giocatore.
-- La base della mesh è già a y = 0 (piedi nell'origine), nessun offset serve.
local MODEL_SCALE = 9

-- Track di movimento: ogni chiave è il nome dell'animazione nel glTF.
-- Gli "slot" si escludono tra loro, slot diversi si sovrappongono.
local MOVEMENT = {
	idle = {arms = {"stand"}},
	walk = {legs = {"walk_legs"}, arms = {"walk_arms"}},
	run = {legs = {"run_legs"}, arms = {"run_arms"}},
	-- le track sneak animano tutto il corpo (root, corpo, braccia, gambe):
	-- un solo slot, che prende il posto di idle/walk/run
	sneak_stand = {body = {"sneak_stand"}},
	sneak_walk = {body = {"sneak_walk"}},
	-- il nuoto ha due track; le due animazioni hanno keyframe identici sulla
	-- root (corpo orizzontale), quindi non si sovrascrivono a vicenda
	swim = {legs = {"swim_legs+body"}, arms = {"swim_arms"}},
	-- salto: due track, gambe e braccia
	jump = {legs = {"jump_legs"}, arms = {"jump_arms"}},
	-- arrampicata: una sola track che anima gambe e braccia; climb_stand è la
	-- posa statica da tenere quando ci si ferma a metà scalata (ha un solo
	-- keyframe, 0 s: resta ferma su quella posa)
	climb = {limbs = {"climb"}},
	climb_stand = {limbs = {"climb_stand"}},
}

-- Track di azione: suonate sopra il movimento, con priorità più alta.
-- dig_punch e place_node sono le animazioni dedicate del modello; right_punch
-- e left_punch sono colpi a corpo intero, più adatti a un futuro combattimento.
-- In sneak le azioni hanno varianti dedicate, perché il movimento sneak occupa
-- già tutte le ossa e deve restare coerente con la posa accovacciata.
local ACTIONS = {
	normal = {
		dig = "dig_punch",
		place = "place_node",
	},
	sneak = {
		dig = "sneak_right_punch",
		place = "sneak_left_punch",
	},
}

local BLEND = 0.2         -- secondi di transizione tra due animazioni di movimento
local ACTION_BLEND = 0.05 -- transizione più rapida per i colpi
local STEP_INTERVAL = 0.1 -- ogni quanto ricontrollare lo stato dei giocatori
local STOP_SPEED = 0.5    -- sotto questa velocità orizzontale (nodi/s) si è fermi
local RUN_SPEED = 5.0     -- sopra questa velocità orizzontale (nodi/s) si corre
local VERTICAL_SPEED = 0.1 -- sotto questa velocità verticale (nodi/s) non si sale né si scende

-- Stato in memoria per giocatore: animazione di movimento, azione e slot attivi.
local states = {}

local function tracks_equal(a, b)
	if #a ~= #b then
		return false
	end
	for i = 1, #a do
		if a[i] ~= b[i] then
			return false
		end
	end
	return true
end

local function list_contains(list, value)
	for _, entry in ipairs(list) do
		if entry == value then
			return true
		end
	end
	return false
end

-- Vero se il nodo è un liquido: liquidtype è il campo del motore, il gruppo
-- "liquid" copre i nodi che si affidano solo a quello.
local function is_liquid_node(node_name)
	local def = minetest.registered_nodes[node_name]
	if not def then
		return false
	end
	if def.liquidtype and def.liquidtype ~= "none" then
		return true
	end
	return minetest.get_item_group(node_name, "liquid") > 0
end

-- Vero se il giocatore è dentro un liquido: controlla i piedi e la testa, così
-- vale sia per chi nuota immerso sia per chi ha solo i piedi in acqua.
local function is_in_liquid(player)
	local pos = player:get_pos()
	if not pos then
		return false
	end
	for _, height in ipairs({0.1, 1.5}) do
		local node = minetest.get_node({x = pos.x, y = pos.y + height, z = pos.z})
		if is_liquid_node(node.name) then
			return true
		end
	end
	return false
end

-- Vero se il nodo è scalabile: "climbable" è un campo della definizione del
-- nodo, il motore lo espone anche come gruppo, quindi controlliamo entrambi.
local function is_climbable_node(node_name)
	local def = minetest.registered_nodes[node_name]
	if not def then
		return false
	end
	if def.climbable then
		return true
	end
	return minetest.get_item_group(node_name, "climbable") > 0
end

-- Altezze provate lungo la colonna del giocatore, dal basso verso l'alto. Il range
-- parte da -1 e arriva oltre la testa così il controllo vale sia se get_pos() è ai
-- piedi sia se è al centro del corpo: in entrambi i casi almeno una cella del nodo
-- scalabile (quella in cui il giocatore è dentro) viene trovata.
local CLIMB_HEIGHTS = {-1.0, -0.5, 0, 0.5, 1.0, 1.5}

-- Vero se il giocatore sta scalando, cioè se il suo corpo è dentro un nodo scalabile.
local function is_climbing(player)
	local pos = player:get_pos()
	if not pos then
		return false
	end
	for _, height in ipairs(CLIMB_HEIGHTS) do
		local node = minetest.get_node({x = pos.x, y = pos.y + height, z = pos.z})
		if is_climbable_node(node.name) then
			return true
		end
	end
	return false
end

-- Sostituisce le track di uno slot: avvia prima le nuove e solo dopo ferma le vecchie.
-- L'ordine conta: play_animation con blend interpola partendo dalle ossa così come
-- sono in quell'istante, quindi fermare prima le vecchie riporterebbe il modello
-- alla posa di riposo e il blend partirebbe da lì (scatto visibile).
local function set_slot(player, name, slot, new_tracks)
	local state = states[name]
	local current = state.slots[slot] or {}
	if tracks_equal(current, new_tracks) then
		return
	end

	-- al primo avvio non c'è nessuna posa precedente da interpolare: blend a 0
	local blend = state.started and BLEND or 0

	for _, track in ipairs(new_tracks) do
		player:play_animation(track, {
			loop = true,
			blend = blend,
			speed = 1.0, -- per i glTF i frame sono secondi: 1.0 = velocità originale
			priority = 0,
		})
	end
	-- non fermare una track che fa parte anche del nuovo set
	for _, track in ipairs(current) do
		if not list_contains(new_tracks, track) then
			player:stop_animation(track)
		end
	end

	state.started = true
	state.slots[slot] = new_tracks
end

-- Applica lo stato di movimento (idle/walk/run), fermando gli slot non più usati.
local function apply_movement(player, name, move)
	local state = states[name]
	if state.move == move then
		return
	end
	state.move = move

	local desired = MOVEMENT[move]
	-- prima gli slot nuovi, così il blend parte dalla posa attuale...
	for slot, tracks in pairs(desired) do
		set_slot(player, name, slot, tracks)
	end
	-- ...poi fermiamo quelli che non servono più
	for slot in pairs(state.slots) do
		if not desired[slot] then
			set_slot(player, name, slot, {})
		end
	end
end

-- Applica o interrompe l'animazione di azione (scavare/piazzare).
-- "tracks" è il set di azioni della postura attuale (normale o sneak): se la
-- postura cambia mentre il tasto è ancora premuto, la track viene riavviata
-- con quella giusta invece di restare quella di prima.
local function apply_action(player, name, action, tracks)
	local state = states[name]
	local track = action and tracks[action] or nil
	if state.action_track == track then
		return
	end

	local previous = state.action_track
	state.action_track = track

	if track then
		player:play_animation(track, {
			loop = false, -- i colpi si riproducono una volta sola
			blend = ACTION_BLEND,
			speed = 1.0,
			priority = 1, -- priorità alta: vince sulle ossa già animate dal movimento
		})
	end
	-- la vecchia azione si ferma solo dopo aver avviato la nuova
	if previous and previous ~= track then
		player:stop_animation(previous)
	end
end

local HEAD_BONE = "head"            -- nome dell'osso della testa nel glTF
local HEAD_PITCH_MAX = math.rad(70) -- limite di inclinazione: oltre sembra un collo rotto

-- Inclina la testa dove punta il puntatore. Il corpo segue già lo yaw della camera
-- (il motore ruota l'oggetto giocatore), quindi qui serve solo il pitch. L'osso
-- "head" non è animato da nessuna track, perciò l'override non viene mai
-- sovrascritto dalle animazioni in corso; "absolute = false" (default) fa
-- comporre la rotazione con l'animazione invece di sostituirla.
-- Luanti è left-handed (Y in su, Z in avanti): una rotazione X positiva inclina la
-- testa verso il basso, lo stesso segno di get_look_vertical().
local function update_head(player)
	local pitch = player:get_look_vertical()
	if not pitch then
		return
	end
	pitch = math.max(-HEAD_PITCH_MAX, math.min(HEAD_PITCH_MAX, pitch))
	player:set_bone_override(HEAD_BONE, {
		rotation = {vec = {x = pitch, y = 0, z = 0}, interpolation = 0},
	})
end

local timer = 0

minetest.register_globalstep(function(dtime)
	-- la testa segue il puntatore a ogni frame: se la aggiornassimo col timer qui
	-- sotto (ogni 0.1 s) il movimento risulterebbe a scatti
	for _, player in ipairs(minetest.get_connected_players()) do
		if states[player:get_player_name()] then
			update_head(player)
		end
	end

	timer = timer + dtime
	if timer < STEP_INTERVAL then
		return
	end
	timer = 0

	for _, player in ipairs(minetest.get_connected_players()) do
		local name = player:get_player_name()
		local state = states[name]
		if state then
			local velocity = player:get_player_velocity()
			local speed = math.sqrt(velocity.x * velocity.x + velocity.z * velocity.z)
			local moving = speed > STOP_SPEED
			local controls = player:get_player_control()

			-- salendo si suona jump; in discesa la posa resta quella del salto
			-- (così non si torna a idle a mezz'aria), ma solo se si era saltati
			local jumping = velocity.y > VERTICAL_SPEED
				or (state.move == "jump" and velocity.y < -VERTICAL_SPEED)

			-- priorità degli stati: liquido > arrampicata > salto > sneak > corsa/passo/fermo
			local move = "idle"
			local action_tracks = ACTIONS.normal
			if is_in_liquid(player) then
				-- in un liquido il nuoto ha la precedenza, anche con shift premuto
				move = "swim"
			elseif is_climbing(player) then
				-- muovendosi in verticale sul nodo climbable si suona climb,
				-- da fermo la posa statica climb_stand
				move = math.abs(velocity.y) > VERTICAL_SPEED and "climb" or "climb_stand"
			elseif jumping then
				move = "jump"
			elseif controls.sneak then
				-- le track sneak sono a corpo intero: sostituiscono idle/walk/run
				move = moving and "sneak_walk" or "sneak_stand"
				action_tracks = ACTIONS.sneak
			elseif speed > RUN_SPEED then
				move = "run"
			elseif moving then
				move = "walk"
			end
			apply_movement(player, name, move)

			local action = nil
			if controls.dig then
				action = "dig"
			elseif controls.place then
				action = "place"
			end
			apply_action(player, name, action, action_tracks)
		end
	end
end)

local function setup_player(player)
	local name = player:get_player_name()

	player:set_properties({
		visual = "mesh",
		mesh = MODEL,
		textures = MODEL_TEXTURES,
		visual_size = {x = MODEL_SCALE, y = MODEL_SCALE},
	})

	-- Disattiva l'animazione locale del client: usa solo la prima track del
	-- modello e sovrascriverebbe le nostre. Le server-sent animation qui sotto
	-- hanno un frame range diverso, quindi vincono comunque.
	player:set_local_animation({x = 0, y = 0}, {x = 0, y = 0}, {x = 0, y = 0}, {x = 0, y = 0}, 30)

	states[name] = {move = nil, action_track = nil, slots = {}, started = false}
end

minetest.register_on_joinplayer(setup_player)

minetest.register_on_leaveplayer(function(player)
	states[player:get_player_name()] = nil
end)

-- Comandi temporanei di debug: permettono di provare le track una per una
-- e in combinazione, per verificare il blending. Si possono togliere dopo i test.
minetest.register_chatcommand("anim", {
	params = "<track> [<track> ...]",
	description = "Avvia una o più track di animazione (debug)",
	func = function(name, param)
		local player = minetest.get_player_by_name(name)
		if not player then
			return false, "Giocatore non trovato"
		end

		local tracks = {}
		for track in param:gmatch("%S+") do
			tracks[#tracks + 1] = track
		end

		if #tracks == 0 then
			local names = {}
			for track in pairs(player:get_animations()) do
				names[#names + 1] = tostring(track)
			end
			table.sort(names)
			return true, "Track attive: " .. (#names > 0 and table.concat(names, ", ") or "nessuna")
		end

		for _, track in ipairs(tracks) do
			player:play_animation(track, {loop = true, blend = 0.1, priority = 0})
		end
		return true, "Avviate: " .. table.concat(tracks, ", ")
	end,
})

minetest.register_chatcommand("anim_stop", {
	description = "Ferma tutte le track di animazione (debug)",
	func = function(name)
		local player = minetest.get_player_by_name(name)
		if not player then
			return false, "Giocatore non trovato"
		end
		player:stop_animation()

		-- azzera lo stato per far ripartire il movimento al prossimo step;
		-- started a false perché le ossa sono tornate alla posa di riposo
		local state = states[name]
		if state then
			state.move = nil
			state.action_track = nil
			state.slots = {}
			state.started = false
		end
		return true, "Track fermate"
	end,
})
