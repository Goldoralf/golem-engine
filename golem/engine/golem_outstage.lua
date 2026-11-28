-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- L'ÉTAGE DE SORTIE sous le Golem Engine (golem docs/output-stage.md §12) — le pendant de golem/reaper/Scripts/
-- golem_outstage.lua. Chargé une fois par golem_watch.lua (dofile), qui lui passe ce dont il a besoin (`ctx`).
--
-- Par paire stéréo « a-b » du patch :
--   « golem:out:a-b »           le BUS : EQ de salle (gfx-eq) -> comp (gfx-comp) -> golem Bus « pre » (mono) ->
--                               limiteur (gfx-limiter, toujours actif) -> golem Bus « post » ; sa sortie va aux ports
--                               physiques a et b de la carte ; le Dim est son fader.
--   « golem:aux:reverb:a-b »    retour AUX : gfx-reverb 100 % mouillé (Kill Dry), fader = niveau de retour, -> le bus.
--   « golem:aux:delay:a-b »     idem, gfx-delay.
-- LES SOURCES N'ONT RIEN À SAVOIR : golem_watch résout ses sorties par `physical (false)`, qui rend l'ENTRÉE du bus à la
-- place du port physique couvert (ctx.map). Une lane, le clic, la batterie, un standard, la backing, les samples, le
-- looper — tout ce qui se relie « à la carte » passe par le bus. Le trim du mixer reste sur le fader de la route
-- (apply_out) ; les envois AUX sont des envois internes d'Ardour PLACÉS APRÈS LE FADER (post-trim, §6), le mute de la
-- route les coupe. Le clic n'en a jamais.
--
-- Seule la CONSTRUCTION (le démarrage du moteur, un rappel) crée des routes et charge des plugins ; un geste de fader ne
-- fait que poser des valeurs.

return function (ctx)
	local M = { procs = {}, sig = {}, stage = nil, meter = {}, next_meter = 0, next_sends = 0 }
	local log, NG = ctx.log, ctx.NG
	local AUXU = { "reverb", "delay" }
	local LIM_VST3 = "476F6C654D46784C696D697465723031"

	local function bus_name (pair) return "golem:out:" .. pair end
	local function aux_name (unit, pair) return "golem:aux:" .. unit .. ":" .. pair end
	function M.is_stage (name)
		return name:find ("^golem:out:") ~= nil or name:find ("^golem:aux:") ~= nil or name:find ("^golem:limit:") ~= nil
	end
	-- LE LIMITEUR DE LA PRISE (§9) : les prises sont du PCM entier 24 bits, une somme au-dessus de 0 dBFS y écrête. Une
	-- piste d'Ardour enregistre son ENTRÉE, avant ses plugins : un limiteur posé sur la piste du mix n'atteindrait jamais
	-- le fichier. Il vit donc sur un bus À PART, intercalé : sources -> « golem:limit:rec » -> piste du mix
	-- (golem_watch.rec_link). Ni l'EQ de salle, ni le comp, ni le Dim : ce bus ne voit que les sources et les retours AUX.
	local REC_LIM = "golem:limit:rec"
	local function route (name)
		local r = Session:route_by_name (name)
		if r:isnil () then return nil end
		return r
	end
	local function pair_ab (pair)
		local a, b = pair:match ("^(%d+)%-(%d+)$")
		return tonumber (a), tonumber (b)
	end
	local function coef (db) if db == nil or db <= -60 then return 0 end return ARDOUR.DSP.dB_to_coefficient (db) end

	-- des paramètres normalisés (le manifeste de golem-fx, côté bridge) posés par NOM — seulement s'ils ont changé
	local function set_norm (key, proc, params)
		if not params then return end
		local parts = {}
		for k, v in pairs (params) do parts[#parts + 1] = k .. "=" .. string.format ("%.4f", v) end
		table.sort (parts)
		local sig = table.concat (parts, ";")
		if M.sig[key] == sig then return end
		local entries = {}
		for k, v in pairs (params) do entries[#entries + 1] = { pid = k, label = k, norm = v } end
		ctx.set_params ({ proc = proc, spec = { id = key } }, entries)
		M.sig[key] = sig
	end

	local function new_bus (name)
		local r = ctx.first (Session:new_audio_route (2, 2, ARDOUR.RouteGroup (), 1, name, ARDOUR.PresentationInfo.Flag.AudioBus,
			ARDOUR.PresentationInfo.max_order))
		r:input ():disconnect_all ()
		r:output ():disconnect_all ()
		log ("  étage de sortie : route créée « " .. name .. " »")
		return r
	end
	local function strip_plugins (r)
		while true do
			local p = r:nth_plugin (0)
			if p:isnil () then break end
			r:remove_processor (p, nil, true)
		end
	end
	local function vst3 (id)
		if not id or id == "" then return nil end
		local p = ARDOUR.LuaAPI.new_plugin (Session, id, ARDOUR.PluginType.VST3, "")
		if p:isnil () then return nil end
		return p
	end

	-- ── le bus d'une paire : ses plugins dans l'ordre fixe (une fois, à la construction), puis ses réglages ──
	local function build_bus (d, bus)
		strip_plugins (bus)
		local P = {}
		local by = {}
		for _, u in ipairs (d.inserts or {}) do by[u.unit] = u end
		local function add (key, p)
			if p then bus:add_processor_by_index (p, -1, nil, true); P[key] = p end
		end
		if by.eq then add ("eq", vst3 (by.eq.vst3)) end
		if by.comp then add ("comp", vst3 (by.comp.vst3)) end
		local pre = ARDOUR.LuaAPI.new_luaproc (Session, "golem Bus")
		add ("pre", not pre:isnil () and pre or nil)
		local lim = vst3 ((by.lim or {}).vst3 or LIM_VST3)
		if not lim then
			-- le repli : golem Safety (DSP Lua, aucun fondu sous ce moteur), relâchement d'un bus
			lim = ARDOUR.LuaAPI.new_luaproc (Session, "golem Safety")
			if lim:isnil () then lim = nil
			else
				log ("  ⚠⚠ étage de sortie : gfx-limiter ABSENT — repli golem Safety sur « " .. bus:name () .. " »")
				P.lim_safety = true
			end
		end
		add ("lim", lim)
		local post = ARDOUR.LuaAPI.new_luaproc (Session, "golem Bus")
		add ("post", not post:isnil () and post or nil)
		if P.post then ARDOUR.LuaAPI.set_processor_param (P.post, 0, 1) end
		if P.pre then ARDOUR.LuaAPI.set_processor_param (P.pre, 0, 0) end
		for _, u in ipairs ({ "eq", "comp" }) do
			if by[u] and not P[u] then log ("  ⚠ étage de sortie : " .. u .. " (" .. tostring (by[u].vst3) .. ") introuvable") end
		end
		M.procs[d.pair] = P
		for k in pairs (M.sig) do if k:find ("^" .. d.pair:gsub ("%-", "%%-") .. ":") then M.sig[k] = nil end end
		return P
	end

	local function apply_bus (d, build)
		local name = bus_name (d.pair)
		local bus = route (name)
		if not bus then
			if not build then return nil end
			bus = new_bus (name)
		end
		local a, b = pair_ab (d.pair)
		local raw = ctx.raw_outs ()
		-- la sortie du bus : les ports PHYSIQUES a et b (jamais redirigés : c'est lui, la carte)
		if not ctx.no_output () and raw[a] then
			local o0, o1 = bus:output ():audio (0), bus:output ():audio (1)
			if not o0:connected_to (raw[a]) then o0:disconnect_all (); o0:connect (raw[a]) end
			local rb = raw[b] or raw[a]
			if not o1:connected_to (rb) then o1:disconnect_all (); o1:connect (rb) end
		end
		local P = M.procs[d.pair]
		if build and (not P or P.shape ~= M.shape_of (d)) then
			P = build_bus (d, bus)
			P.shape = M.shape_of (d)
		end
		if not P then return bus end                                     -- pas encore construit : le prochain rappel
		local by = {}
		for _, u in ipairs (d.inserts or {}) do by[u.unit] = u end
		for _, unit in ipairs ({ "eq", "comp", "lim" }) do
			local p, u = P[unit], by[unit]
			if p and u then
				if unit == "lim" and P.lim_safety then
					ARDOUR.LuaAPI.set_processor_param (p, 0, -1)              -- Ceiling
					ARDOUR.LuaAPI.set_processor_param (p, 1, 80)              -- Release (un bus, pas une lane)
				else
					set_norm (d.pair .. ":" .. unit, p, u.params)
				end
				p:to_insert ():enable (unit == "lim" or u.on == true)         -- le limiteur ne s'éteint jamais
			end
		end
		if P.pre then ARDOUR.LuaAPI.set_processor_param (P.pre, 1, d.mono and 1 or 0) end
		-- le Dim : le FADER du bus, après le limiteur ; la prise ne l'entend pas (elle lit les routes-sources)
		bus:gain_control ():set_value (d.dim and coef (d.dim_db or -20) or 1, NG)
		return bus
	end

	local function apply_aux (d, u, bus, build)
		local name = aux_name (u.unit, d.pair)
		local r = route (name)
		if not r then
			if not build then return nil end
			r = new_bus (name)
		end
		-- le retour entre dans le bus (jamais à la carte directement)
		local i0, i1 = bus:input ():audio (0):name (), bus:input ():audio (1):name ()
		local o0, o1 = r:output ():audio (0), r:output ():audio (1)
		if not o0:connected_to (i0) then o0:disconnect_all (); o0:connect (i0) end
		if not o1:connected_to (i1) then o1:disconnect_all (); o1:connect (i1) end
		local key = d.pair .. ":" .. u.unit
		local p = M.procs[key]
		if build and (not p or M.procs[key .. ":id"] ~= u.vst3) then
			strip_plugins (r)
			p = vst3 (u.vst3)
			if p then r:add_processor_by_index (p, -1, nil, true)
			else log ("  ⚠ étage de sortie : " .. u.unit .. " (" .. tostring (u.vst3) .. ") introuvable — retour muet") end
			M.procs[key], M.procs[key .. ":id"], M.sig[key] = p, u.vst3, nil
		end
		if p then
			set_norm (key, p, u.params)
			p:to_insert ():enable (u.on == true)
		end
		r:gain_control ():set_value (coef (u.return_db), NG)
		r:mute_control ():set_value ((u.on == true and p) and 0 or 1, NG)
		return r
	end

	function M.shape_of (d)
		local s = {}
		for _, u in ipairs (d.inserts or {}) do s[#s + 1] = u.unit .. "=" .. tostring (u.vst3) end
		return table.concat (s, ",")
	end

	-- ── la redirection : port physique -> entrée du bus ──────────────────────────────────────────────────────────
	local function set_map (stage)
		local raw = ctx.raw_outs ()
		for k in pairs (ctx.map) do ctx.map[k] = nil end
		for _, d in ipairs (stage and stage.dests or {}) do
			local bus = route (bus_name (d.pair))
			local a, b = pair_ab (d.pair)
			if bus and M.procs[d.pair] and a then
				if raw[a] then ctx.map[raw[a]] = bus:input ():audio (0):name () end
				if raw[b] then ctx.map[raw[b]] = bus:input ():audio (1):name () end
			end
		end
	end

	-- toute route reliée À LA CARTE sur un port couvert par un bus y passe (et l'inverse quand le bus s'en va) — les
	-- routes déjà posées avant que l'étage n'existe (les services du démarrage)
	local function rewire (back)
		local n = 0
		for r in Session:get_routes ():iter () do
			local nm = r:name ()
			if not r:is_master () and not r:is_monitor () and not r:is_auditioner () and not M.is_stage (nm) then
				for k = 0, r:output ():n_ports ():n_audio () - 1 do
					local port = r:output ():audio (k)
					for raw, busin in pairs (back or ctx.map) do
						local from, to = raw, busin
						if back then from, to = busin, raw end
						if port:connected_to (from) then
							port:disconnect (from)
							port:connect (to)
							n = n + 1
						end
					end
				end
			end
		end
		return n
	end

	local function remove_routes (names)
		local rl = ARDOUR.RouteListPtr ()
		for _, nm in ipairs (names) do
			local r = route (nm)
			if r then r:input ():disconnect_all (); r:output ():disconnect_all (); rl:push_back (r) end
		end
		if rl:size () == 0 then return end
		ARDOUR.LuaAPI.usleep (120000)
		for r in rl:iter () do ctx.gone (r) end
		Session:remove_routes (rl)
		rl = nil
		collectgarbage ()
	end

	-- ── les envois AUX des sources ───────────────────────────────────────────────────────────────────────────────
	-- la paire d'une route : celle du bus que sa sortie rejoint
	local function pair_of (r)
		for _, d in ipairs (M.stage and M.stage.dests or {}) do
			local bus = route (bus_name (d.pair))
			if bus then
				local i0, i1 = bus:input ():audio (0):name (), bus:input ():audio (1):name ()
				for k = 0, r:output ():n_ports ():n_audio () - 1 do
					local p = r:output ():audio (k)
					if p:connected_to (i0) or p:connected_to (i1) then return d.pair end
				end
			end
		end
		return nil
	end
	local function sends_of (r)
		local out, i = {}, 0
		while true do
			local s = r:nth_send (i)
			if s:isnil () then break end
			local nm = s:name ()
			if nm:find ("^golem:aux:") then out[nm] = s end
			i = i + 1
		end
		return out
	end
	function M.sends ()
		local stage = M.stage
		if not stage then return 0 end
		local n = 0
		for _, srcr in ipairs (ctx.sources ()) do
			local src, r = srcr.src, srcr.route
			local have = sends_of (r)
			local pair = (src ~= "click") and pair_of (r) or nil   -- le clic reste sec, toujours
			local want = {}
			if pair then
				for _, unit in ipairs (AUXU) do
					local aux = route (aux_name (unit, pair))
					local db = ((stage.sends or {})[src] or {})[unit]
					if aux and db ~= nil then
						local nm = aux:name ()
						want[nm] = true
						local s = have[nm]
						if not s then
							-- POST-FADER : juste avant les sorties de la route (après le fader, donc après le trim)
							r:add_aux_send (aux, r:main_outs ())
							s = sends_of (r)[nm]
							n = n + 1
						end
						if s then s:to_send ():gain_control ():set_value (coef (db), NG) end
					end
				end
			end
			for nm, s in pairs (have) do
				if not want[nm] then r:remove_processor (s, nil, true) end
			end
		end
		return n
	end

	-- le bus du limiteur de la prise, créé et chargé à la construction seulement ; nil sans étage (rien d'intercalé)
	function M.rec_limiter (build)
		local st = M.stage
		if not st or type (st.rec_limiter) ~= "table" then return nil end
		local r = route (REC_LIM)
		if not r then
			if not build then return nil end
			r = new_bus (REC_LIM)
		end
		local p = M.procs.reclim
		if build and not p then
			strip_plugins (r)
			p = vst3 (st.rec_limiter.vst3 or LIM_VST3)
			M.procs.reclim_safety = nil
			if not p then
				p = ARDOUR.LuaAPI.new_luaproc (Session, "golem Safety")
				if p:isnil () then p = nil
				else
					M.procs.reclim_safety = true
					log ("  ⚠⚠ étage de sortie : gfx-limiter ABSENT — repli golem Safety sur la prise")
				end
			end
			if p then r:add_processor_by_index (p, -1, nil, true) end
			M.procs.reclim, M.sig.reclim = p, nil
		end
		if not p then return nil end                    -- pas de limiteur : la prise reste reliée comme avant
		if M.procs.reclim_safety then
			ARDOUR.LuaAPI.set_processor_param (p, 0, -1)
			ARDOUR.LuaAPI.set_processor_param (p, 1, 80)
		else
			set_norm ("reclim", p, st.rec_limiter.params)
		end
		p:to_insert ():enable (true)
		return r
	end

	-- ── l'application ────────────────────────────────────────────────────────────────────────────────────────────
	-- `build` : le démarrage et le rappel seulement — routes créées, plugins chargés, paires retirées.
	function M.apply (stage, build)
		if type (stage) ~= "table" or type (stage.dests) ~= "table" then return end
		M.stage = stage
		local want = {}
		for _, d in ipairs (stage.dests) do
			want[d.pair] = true
			local bus = apply_bus (d, build)
			if bus then
				local aux_want = {}
				for _, u in ipairs (d.aux or {}) do apply_aux (d, u, bus, build); aux_want[u.unit] = true end
				for _, unit in ipairs (AUXU) do
					local r = not aux_want[unit] and route (aux_name (unit, d.pair)) or nil
					if r then
						if build then remove_routes ({ aux_name (unit, d.pair) }); M.procs[d.pair .. ":" .. unit] = nil
						else r:mute_control ():set_value (1, NG) end
					end
				end
			end
		end
		local before = {}
		for k, v in pairs (ctx.map) do before[k] = v end
		-- une paire qui n'est plus dans le patch : ses sources retournent à la carte, ses routes partent (au build)
		if build then
			local stale = {}
			for r in Session:get_routes ():iter () do
				local pair = r:name ():match ("^golem:out:(.+)$")
				if pair and not want[pair] then stale[#stale + 1] = pair end
			end
			for _, pair in ipairs (stale) do                -- après le parcours : on efface des routes
				local r = route (bus_name (pair))
				if r then
					local back = {}
					local raw = ctx.raw_outs ()
					local a, b = pair_ab (pair)
					if a and raw[a] then back[raw[a]] = r:input ():audio (0):name () end
					if b and raw[b] then back[raw[b]] = r:input ():audio (1):name () end
					rewire (back)
					remove_routes ({ bus_name (pair), aux_name ("reverb", pair), aux_name ("delay", pair) })
					M.procs[pair] = nil
					log ("  étage de sortie : paire " .. pair .. " retirée — ses sources retournent à la carte")
				end
			end
		end
		M.rec_limiter (build)
		set_map (stage)
		local n = rewire ()
		if n > 0 then log ("  étage de sortie : " .. n .. " sortie(s) reprise(s) par le bus") end
		M.sends ()
	end

	-- au démarrage du moteur : la charge que le bridge a écrite (presets/.output-stage.json)
	function M.boot (path)
		local stage = ctx.read_json (path)
		if stage then M.apply (stage, true); log ("étage de sortie : posé au démarrage") end
	end

	-- ── la boucle : les envois des services apparus ou déplacés (1 s), la mesure du limiteur (~4/s) ──────────────
	local RING = 40                                       -- 40 fenêtres de 250 ms = les 10 s du §3
	function M.tick (now, path)
		if not M.stage then return end
		if now >= M.next_sends then
			M.next_sends = now + 1.0
			M.sends ()
		end
		if now < M.next_meter then return end
		M.next_meter = now + 0.25
		local rows = {}
		for _, d in ipairs (M.stage.dests or {}) do
			local P = M.procs[d.pair]
			if P and P.pre and P.post then
				local function grab (p)
					local a = p:to_insert ():plugin (0):to_luaproc ():shmem ():to_float (0):array ()
					local v = a[1]; a[1] = 0
					return v
				end
				local pre, post = grab (P.pre), grab (P.post)
				local gr = (pre > 0.0001 and post > 0.0000001 and pre > post) and 20 * math.log (pre / post, 10) or 0
				local m = M.meter[d.pair] or { ring = {}, i = 0 }
				M.meter[d.pair] = m
				m.i = m.i % RING + 1
				m.ring[m.i] = gr
				local mx, busy, cnt = 0, 0, 0
				for _, g in pairs (m.ring) do
					cnt = cnt + 1
					if g > mx then mx = g end
					if g > 1 then busy = busy + 1 end
				end
				local function dbfs (v) return v > 0.000001 and 20 * math.log (v, 10) or -120 end
				rows[d.pair] = { gr = gr, gr_max = mx, busy = cnt > 0 and busy / cnt or 0, pre_db = dbfs (pre), post_db = dbfs (post) }
			end
		end
		if next (rows) then ctx.write_file (path, ctx.json_encode ({ t = os.time (), dests = rows })) end
	end

	-- les retours AUX : DANS la prise (§6, §9) — golem_watch.rec_link les ajoute à la piste du mix
	function M.aux_routes ()
		local out = {}
		for _, d in ipairs (M.stage and M.stage.dests or {}) do
			for _, unit in ipairs (AUXU) do
				local r = route (aux_name (unit, d.pair))
				if r then out[#out + 1] = r end
			end
		end
		return out
	end

	-- la sonde (action dump) : ce que le moteur TIENT, pas ce qu'on a voulu
	-- un gain nul vaut -inf dB : le JSON ne sait pas l'écrire (un dump illisible) — borné à -200
	local function db_of (c)
		local v = ARDOUR.DSP.accurate_coefficient_to_dB (c)
		if v ~= v or v < -200 then return -200 end
		return v
	end
	function M.describe ()
		local out = { routes = {}, sends = {}, map = {} }
		for raw, busin in pairs (ctx.map) do out.map[raw] = busin end
		-- les liens réels, testés un à un contre les ports connus (comme le dump de golem_watch) : la carte, les entrées
		-- et les sorties de toutes les routes
		local cand = {}
		for _, p in ipairs (ctx.raw_outs ()) do cand[#cand + 1] = p end
		for r in Session:get_routes ():iter () do
			for k = 0, r:input ():n_ports ():n_audio () - 1 do cand[#cand + 1] = r:input ():audio (k):name () end
			for k = 0, r:output ():n_ports ():n_audio () - 1 do cand[#cand + 1] = r:output ():audio (k):name () end
		end
		local function conns (port, list)
			for _, other in ipairs (cand) do if port:connected_to (other) then list[#list + 1] = other end end
		end
		for r in Session:get_routes ():iter () do
			local nm = r:name ()
			if M.is_stage (nm) then
				local plugins, i = {}, 0
				while true do
					local p = r:nth_plugin (i)
					if p:isnil () then break end
					plugins[#plugins + 1] = { name = p:display_name (), enabled = p:to_insert ():enabled () }
					i = i + 1
				end
				local outs, ins = {}, {}
				for k = 0, r:output ():n_ports ():n_audio () - 1 do conns (r:output ():audio (k), outs) end
				for k = 0, r:input ():n_ports ():n_audio () - 1 do conns (r:input ():audio (k), ins) end
				out.routes[nm] = { plugins = plugins, output = outs, input = ins,
					gain_db = db_of (r:gain_control ():get_value ()),
					mute = r:mute_control ():get_value () > 0.5 }
			end
		end
		for _, srcr in ipairs (ctx.sources ()) do
			local row = {}
			for nm, snd in pairs (sends_of (srcr.route)) do
				row[nm] = db_of (snd:to_send ():gain_control ():get_value ())
			end
			out.sends[srcr.src] = row
		end
		return out
	end

	return M
end
