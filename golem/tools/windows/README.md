# The engine's LV2 plugins on Windows

SPDX-License-Identifier: GPL-2.0-or-later

What the Golem Engine needs on Windows besides golem-fx (VST3, installed by golem): the LV2 plugins of golem's engine
table (`library/catalog/effects-golem-engine.json` in golem). Found and checked on 2026-11-19 during the Windows port;
each one loads in the Windows build (`win-build.sh`) and renders through a session on the dummy backend.

| Plugin | golem blocks | Source (sha256) | Note |
|---|---|---|---|
| NAM LV2 0.2.4 | amp-nam, amp, pedal-nam, preamp-nam, comp-nam | **rebuilt**: `github.com/mikeoliphant/neural-amp-modeler-lv2` at `27eabc7` (tag v0.2.4) + `nam-thread-safe-worker.patch` (golem's, the one its Linux install applies), cmake + Ninja in MSYS2 UCRT64, runtime linked statically | the official zip (`neural_amp_modeler_lv2_win_x64.zip`, `e5724d00…f9eed`) carries the worker-queue race that crashes the host on quick patch changes (golem `docs/audit-2026-10-14-crash-nam.md`). Captures load by its `#model` property. `golem-build.txt` in the bundle names the commit and the patch |
| x42 zeroconvolv 0.7.2 | cab, ir-fx | **rebuilt**: `github.com/x42/zconvo.lv2` at `05405cb` (v0.7.2 + "Work around double restore", x42/zconvo.lv2#12) + `zconvo-retired-engines.patch`, `make XWIN=x86_64-w64-mingw32`, linked statically (the dll needs only system DLLs) | the official installer (`x42-zconvolver-v0.7.2-w64-Setup.exe`, `6e459046…b18e3c`) **crashes the engine**, and 05405cb alone still does: see "Engine crashes, 2026-12-21/22" below. `golem-build.txt` names the commit and the patch |
| sfizz 1.2.3 | piano, pads, samples, the standards' piano and guitar, drum machine kits, MIDI phrase demos | `github.com/sfztools/sfizz-ui/releases/download/1.2.3/sfizz-1.2.3-win64.exe` (`56f57dfe…71b937`, the pin golem already uses for REAPER) | an Inno Setup installer (`innoextract`): `commoncf/LV2/sfizz.lv2`. **Its `controllers.ttl` is missing** (generated at build time): sfizz refused to instantiate. `sfizz_controllers_ttl.py` writes it, identical to the project's cmake generator |
| setBfree 0.8.17 | organ | **rebuilt**: `github.com/pantherb/setBfree` at `2f41983` + `setbfree-state-nul.patch`, `make MOD=1 XWIN=x86_64-w64-mingw32` in MSYS2 UCRT64 | the x42 Windows build (`setBfree-lv2-w64-v0.8.17.zip`, `1b87222e…84a2fe`) **crashes the engine** (0xC0000005) when Ardour saves the session state — which it does when a take or a demo arms recording: its Windows state save read a temp file into a buffer that was not NUL-terminated, then `strlen`/`strcat` ran past it. The patch terminates it. The rebuilt `b_synth.dll` depends only on the UCRT; the bundle is the dll, `b_synth.ttl`, `manifest.ttl`, `modgui.ttl` (no UI) |
| AVL Drumkits 0.7.6 | drumkit | `x42-plugins.com/x42/win/x42-avldrums-lv2-w64-v0.7.6.zip` (`de4d5c61…60d4e`) | loads as is |

Not available as LV2 on Windows (golem's table needs another plugin there): `bitcrusher` (mda Degrade — golem-fx Crusher is
the candidate), `capture-module` (golem's own capture reader, LV2 built on Linux only), `ep` (Dexed VST3) and `grit`
(Prisma VST3) are not installed on the measuring machine.

Status (2026-11-19): measured on one Windows 11 machine with golem's adapter bench (`tools/check-engine-ardour.py
--only …`). One intermittent engine crash remains after the setBfree fix (1 run in 7, during the CPU-bench render), not
caught under ProcDump or gdb — open. (Found on 2026-12-22: the convolver, below.)

## Engine crashes, 2026-12-21/22

Status: **CODED**, measured on the Windows dev box with 9.9-g12 and every fix below installed: the crash bench `--all --chain 30`, seeds 1–4, went from 3 engine deaths in 4 runs to **0 in 4 (30/30 each)**; the adapter bench, 0 crashes in 3 runs (it had 1 in 15, then 1 in 3).

golem's crash bench (`tools/check-rig-materialize.py --engine golem-engine --all --chain 30 --seed N`, 59 patches,
~120 quick recalls a run) killed the engine (0xC0000005, sometimes 0xC0000374 or 0xC0000409) in about half the runs. The
crashes were caught with MSYS2's gdb attached to `ardour9-lua.exe` (a script re-attaches to each engine the bench
starts; `handle all nostop`, stop on SIGSEGV/SIGABRT, then `thread apply all bt`). Two distinct bugs.

**1. An LV2 dll unloaded under a live instance.** Crash in `LV2Plugin::activate()` on the watcher thread
(`Route::add_processor_by_index` → `PluginInsert::activate`): `instance->lv2_descriptor` pointed into no loaded module,
and `neural_amp_modeler.dll` was missing from gdb's library list. lilv counts instances per library (`LilvLib::refs`)
without a lock and calls `FreeLibrary` at zero; the old rig's instances are freed on one thread while the watcher
creates the new ones. Windows really unloads the dll (Linux `dlclose` rarely does for C++ libraries). Fixes, both kept:
- `libs/ardour/lv2_plugin.cc`: one mutex (`_lilv_instances_lock`) around `lilv_plugin_instantiate` and both
  `lilv_instance_free` calls;
- `golem/engine/golem_watch.lua`: `LV2PIN.keep (uri)` creates one instance per LV2 library, never freed, before the
  first `new_plugin` of that library (rig blocks, kits, standards, the sampler), so the dll is never unloaded at all.

**2. The IR convolver frees the engine it is putting online.** Every remaining crash was in `zeroconvolv.dll`'s
`run()` on the audio thread (`memmove` to NULL; with assertions, `clv_online->ready ()` at `lv2.cc:456`), always while
building a patch whose mono cab sits on a stereo route (`factory-guitar-hero-lead`). Ardour replicates a mono plugin
on a stereo route (`PluginInsert::set_count`), and the copy gets two state restores (`LV2Plugin` copy constructor,
then `set_count`). At the crash the worker thread was in `CMD_FREE` → `~Convolver` → `Convproc::cleanup` (`lv2.cc:663`)
deleting `clv_offline`, which already held the NEW engine that `work_response()` (audio thread, no lock) had just put
online. Upstream 05405cb narrows the race but does not close it; on Windows the window is milliseconds wide because
`Convproc::cleanup()` waits with `usleep()`. Fix: `zconvo-retired-engines.patch` (golem's patch of 2026-10-01, retired
when 05405cb came out): retired engines get their own slots and `CMD_FREE` frees only those. Reproducer:
`check-rig-materialize.py --engine golem-engine --all --only hero --chain 30 --seed 1..3` — 3 crashes in 3 runs on
05405cb, 0 in 3 (30/30 each) with the patch, built with assertions on.

**Also rebuilt, not proven needed:** NAM 0.2.4 with golem's `nam-thread-safe-worker.patch` (the build golem's Linux
install makes). The official zip is suspected of the same worker race the patch fixes on Linux; no Windows crash was
traced to NAM itself, and the patch's log line ("retired model(s) freed by the worker") never appeared in the
benches. It is kept for parity with Linux.

How to rebuild what a release ships: `win-build.sh` (ardour.dll with the mutex), then `win-lv2-deps.sh` (NAM and
zeroconvo from source with their patches; each bundle's `golem-build.txt` names what it was built from).
