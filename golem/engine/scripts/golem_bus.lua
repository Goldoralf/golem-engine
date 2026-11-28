ardour {
	["type"]    = "dsp",
	name        = "golem Bus",
	category    = "Utility",
	license     = "MIT",
	author      = "golem contributors",
	description = [[Output bus meter: momentary mono, and the peak the watch reads to measure the limiter's gain reduction.]]
}

-- SPDX-License-Identifier: MIT
-- Le pendant de reaper/Effects/golem_bus.jsfx (golem, docs/output-stage.md) pour le Golem Engine. Deux instances sur le
-- bus d'une destination, qui ENCADRENT le limiteur :
--   Role 0 « pre »  : juste avant le limiteur. Le Mono momentané (L+R)/2 — avant le limiteur, car L+R ajoute du niveau.
--   Role 1 « post » : après le limiteur. Ne touche jamais le son.
-- Chacune garde la CRÊTE MAXIMALE depuis la dernière lecture (shmem, flottant 0) ; le veilleur lit les deux ~4 fois par
-- seconde et les remet à zéro ensemble : la réduction de la fenêtre = crête pre / crête post. Plus grossier que la mesure
-- par bloc du JSFX (une instance ne voit pas l'autre ici), assez juste pour l'alerte du §3.
-- Tout le travail passe par les fonctions vectorisées d'Ardour (ARDOUR.DSP) : aucune boucle par échantillon en Lua.

function dsp_ioconfig ()
	return { { audio_in = 2, audio_out = 2 } }
end

function dsp_params ()
	return {
		{ ["type"] = "input", name = "Role", min = 0, max = 1, default = 0, integer = true, enum = true,
		  scalepoints = { ["Pre (mono, input peak)"] = 0, ["Post (after the limiter)"] = 1 } },
		{ ["type"] = "input", name = "Mono", min = 0, max = 1, default = 0, toggled = true },
	}
end

function dsp_init (rate)
	self:shmem ():allocate (2)
	self:shmem ():clear ()
end

function dsp_run (ins, outs, n_samples)
	local ctrl = CtrlPorts:array ()
	for c = 1, #outs do
		if ins[c] ~= outs[c] then ARDOUR.DSP.copy_vector (outs[c], ins[c], n_samples) end
	end
	if ctrl[1] < 0.5 and ctrl[2] >= 0.5 and #outs >= 2 then
		ARDOUR.DSP.apply_gain_to_buffer (outs[1], n_samples, 0.5)
		ARDOUR.DSP.mix_buffers_with_gain (outs[1], outs[2], n_samples, 0.5)
		ARDOUR.DSP.copy_vector (outs[2], outs[1], n_samples)
	end
	local a = self:shmem ():to_float (0):array ()
	local pk = a[1]
	for c = 1, #outs do pk = ARDOUR.DSP.compute_peak (outs[c], n_samples, pk) end
	a[1] = pk
end
