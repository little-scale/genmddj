; ============================================================
; genmddj - M5-A: multi-voice PSG engine
;
; The engine is now an array of channel structs (3 PSG squares),
; each playing its own phrase from a phrases pool, sharing a global
; groove. Per tick: global groove -> each channel advances its row
; + triggers -> per-channel AHD envelope -> compose one SCB with all
; channels' changed PSG writes -> push to the Z80. The PHRASE editor
; (M4) edits phrase 0, played live on channel 0.
; ============================================================

    ifnd KIT_LESS
KIT_LESS equ 0                    ; normal build unless Make passes -DKIT_LESS=1
    endc
    ifne KIT_LESS
ROM_SIZE   equ $020000           ; 128 KB: complete tracker, no KIT PCM pool
    else
ROM_SIZE   equ $200000           ; 2 MB ROM -> ~2 MB pool = ~270 s of 7610 Hz PCM
    endc
VDP_DATA   equ $C00000
VDP_CTRL   equ $C00004
Z80_RAM    equ $A00000
Z80_BUSREQ equ $A11100
Z80_RESET  equ $A11200
TMSS_REG   equ $A14000
VERSION    equ $A10001
IO_DATA1   equ $A10003
IO_CTRL1   equ $A10009

    include "build/splash.i"       ; SPLASH_W / SPLASH_H / SPLASH_NTILES
    include "build/algos.i"        ; ALGO_W / ALGO_H / ALGO_NTILES / ALGO_MAPSZ

; ---- channel struct ----
NCH        equ 10                  ; F1-F6 (FM) + T1-T3 (square) + NO (noise)
CHSIZE     equ 40                  ; even (keeps the long c_phrase word-aligned)
ch_state   equ $00FFE000           ; NCH * CHSIZE = 400 bytes ($FFE000-$FFE190)
c_note     equ 0
c_psweep   equ 1                    ; FM sweep: low 7 bits = 16-F-num units; bit7 = final target write pending
c_period   equ 2                    ; word
c_vol      equ 4
c_estate   equ 5
c_ectr     equ 6
c_row      equ 7                    ; phrase row 0-15
c_shadowp  equ 8                    ; word
c_shadowa  equ 10
c_psgt     equ 11                   ; PSG tone-latch base ($80/$A0/$C0)
c_psgv     equ 12                   ; PSG volume base ($90/$B0/$D0)
c_tvol     equ 13                   ; live table VOL override ($FF = none -> use the envelope c_vol)
c_tcrow    equ 14                   ; last table row the CMD column ran for ($FF = none -> run on entry)
c_ttsp     equ 15                   ; live table TSP for this tick (signed; FM reads it in fm_freq_send)
c_phrase   equ 16                   ; long: current phrase ptr (cached from chain)
c_chain    equ 20                   ; current chain (from song[songpos][track])
c_cstep    equ 21                   ; chain step 0-15 ($FF = pre-start)
c_transp   equ 22                   ; transpose of current chain step (signed)
c_track    equ 23                   ; song column for this channel (0..NCH-1)
c_songpos  equ 24                   ; current song row for this channel
c_type     equ 25                   ; 0 = PSG square, 1 = FM, 2 = PSG noise
c_ympart   equ 26                   ; FM: YM port part (0 = $4000/1, 1 = $4002/3)
c_ymchreg  equ 27                   ; FM: channel reg offset 0-2 (for $A0/$A4/$B0...)
c_ymkey    equ 28                   ; FM: $28 channel-select nibble (0-2, 4-6)
c_trig     equ 29                   ; FM: 1 = retrigger (key-off, freq, key-on) this tick
c_keyon    equ 30                   ; FM: desired key state
c_kshadow  equ 31                   ; FM: last key state sent to the chip
c_hold     equ 32                   ; gate countdown: $FF = held, else ticks until key-off
c_instr    equ 33                   ; instrument this channel is playing (from the phrase IN col)
c_modph    equ 34                   ; PSG vibrato LFO phase
c_modph2   equ 35                   ; PSG tremolo LFO phase
c_tbl      equ 36                   ; active macro table ($FF = none)
c_trow     equ 37                   ; macro table row 0-15
c_tctr     equ 38                   ; macro table tick counter (advances at TBS speed)
c_lfosync  equ 39                   ; FM LFO resync flags this tick: bit0 note, bit1 phrase, bit3 chain-start

; ---- globals / cursor / scb ---- (relocated above the 10-channel array)
g_gctr     equ $00FFE200
g_seq      equ $00FFE201
cur_row    equ $00FFE202
cur_col    equ $00FFE203
key_prev   equ $00FFE204
key_raw    equ $00FFD320           ; pad debounce: last frame's RAW read (pre-debounce)
key_stab   equ $00FFD321           ; pad debounce: 1-frame-confirmed stable button state
help_page  equ $00FFD322           ; HELP screen: current page 0..HELP_PAGES-1 (d-pad turns it)
help_pgbuf equ $00FFD328           ; HELP page indicator scratch: "N/M",0 (4 bytes)
hint_linebuf equ $00FFD32C         ; INSTR hint bottom-row scratch: the ">"..."<" bar + 0 (44 bytes)
hint_last  equ $00FFD358           ; INSTR hint: last-drawn field key (cur_row:cur_col); $FFFF = redraw
midi_dbg_st equ $00FFD35A          ; MIDI monitor: last decoded status byte (type<<4|chan)
midi_dbg_d1 equ $00FFD35B          ; MIDI monitor: last decoded data1
midi_dbg_d2 equ $00FFD35C          ; MIDI monitor: last decoded data2
midi_dbg_ctr equ $00FFD35E         ; MIDI monitor: rolling decoded-event counter (word; reset on MIDI entry)
scale_key  equ $00FFD360           ; PROJECT SCALE: root pitch class 0-11 (C..B); saved global (default 0 = C)
scale_type equ $00FFD361           ; PROJECT SCALE: type 0..NSCALE-1 (0 = CHROMATIC = passthrough); saved global
ctap_active equ $00FFD362          ; C paste gesture: C is currently held
ctap_dirty equ $00FFD363           ; another control/select action contaminated this C tap
ctap_frame equ $00FFD364           ; g_ticks at the last clean C tap (word)
ctap_addr  equ $00FFD366           ; field address of the last clean C tap (long)
fmgrp_owner equ $00FFD36A          ; FM GROUP: per-FM-voice owner token (0=free, 1..4=F1..F4 root)
fmgrp_chord equ $00FFD370          ; FM GROUP: Cxy offsets latched independently for roots F1..F4
fmgrp_busy  equ $00FFD374          ; FM GROUP: synthetic follower trigger guard (prevents recursive groups)
fmgrp_fine  equ $00FFD375          ; FM GROUP: signed raw-F-number detune per FM voice (UNISON followers)
pad6_raw    equ $00FFD37B          ; six-button pad: current raw X/Y/Z/MODE state (active high)
pad6_last   equ $00FFD37C          ; six-button pad: previous frame's raw state
pad6_stab   equ $00FFD37D          ; six-button pad: debounced stable state
mix_mute    equ $00FFD37E          ; transient 10-track explicit mute mask (not saved)
mix_solo    equ $00FFD380          ; transient 10-track solo mask (0 = no solo restriction)
mix_dac_owner equ $00FFD382        ; logical track that last started KIT/WAVE DAC, or $FF
song_loop_active equ $00FFD383     ; transient SONG selection loop (not saved)
song_loop_row0 equ $00FFD384       ; absolute inclusive first SONG row (0..239)
song_loop_row1 equ $00FFD385       ; absolute inclusive last SONG row
song_loop_col0 equ $00FFD386       ; inclusive first selected track (0..9)
song_loop_col1 equ $00FFD387       ; inclusive last selected track
key_rpt    equ $00FFE205
dpad_prev  equ $00FFE206
last_note  equ $00FFE207
e_audnote  equ $00FFE208
cur_phrase equ $00FFE209
playing    equ $00FFE20A           ; 0 = stopped, 1 = playing
cur_screen equ $00FFE20B           ; screen ID (see SCR_*); nav uses scr_order/scr_pos
cur_chain  equ $00FFE20C           ; chain shown/edited on the CHAIN screen
need_clear equ $00FFE20D           ; 1 = clear grid + redraw header next frame
play_row   equ $00FFE20E           ; playhead row for the current screen ($FF = none)
cur_instr  equ $00FFE20F           ; instrument shown/edited on the INSTRUMENT screen
cur_chan   equ $00FFE210           ; editing context: current channel (0..NCH-1)
cur_songrow equ $00FFE211          ; editing context: song row drilled from
g_ticks    equ $00FFE212           ; internal VBlank frame clock (word; UI timing/confirm windows/tests)
play_mode  equ $00FFE214           ; 0 = full song, 1 = chain-solo, 2 = phrase-solo, 3 = all-chain audition
play_from  equ $00FFE215           ; song row to start from (full-song mode)
in_splash  equ $00FFE216           ; 1 = showing the power-up splash
splash_ctr equ $00FFE218           ; splash countdown (word)
vdirty     equ $00FFE21A           ; 1 = input changed the grid; redraw needed
eng_adv    equ $00FFE21B           ; 1 = engine advanced a step; redraw the playhead
splash_row equ $00FFE21C           ; splash incremental-draw progress (0..SPLASH_H+1)
g_lfo      equ $00FFE21D           ; global FM LFO: 0 = off, 1-8 = on at rate 0-7
env_dirty  equ $00FFE21E           ; 1 = envelope needs rasterising (UI changed)
env_ready  equ $00FFE21F           ; 1 = env_canvas rasterised, upload in progress
ch3_spc    equ $00FFDFFE           ; PERC: 1 = CH3 special mode (F3) -> pushed to Z80 $1FF6
perc_live  equ $00FFDFE0           ; PERC: 4 live operator F-number words (phrase-driven)
perc_keys  equ $00FFDFE8           ; PERC: key mask in editor/storage order OP1,OP3,OP2,OP4
perc_mask  equ $00FFDFE9           ; PERC: C-selected operator mask this row
perc_cset  equ $00FFDFEA           ; PERC: 1 if C set the operator mask this row
perc_ld    equ $00FFDFEB           ; PERC: instrument # loaded into perc_live ($FF = none)
perc_note  equ $00FFDFEC           ; PERC: 4 live operator notes 0-95 ($FF = voice off) for the display
perc_repatch equ $00FFDFF0         ; PERC: 1 = re-emit F3's base patch live on the next tick (BASE/MODE edit)
last_cmd   equ $00FFE3A0           ; PHRASE C-column memory: last command entered (B-tap repeats it)
scr_row    equ $00FFE3A1           ; saved cursor row per screen (4 bytes, indexed by SCR_*)
scr_col    equ $00FFE3A5           ; saved cursor col per screen (4 bytes)
cur_table  equ $00FFE3A9           ; macro table shown/edited on the TABLE screen
last_instr equ $00FFE3AA           ; PHRASE I-column memory: last instrument placed (new notes inherit it)
last_chain equ $00FFE3AB           ; SONG insert memory: last chain# placed (single B-tap repeats it)
last_phrase equ $00FFE3AC          ; CHAIN insert memory: last phrase# placed (single B-tap repeats it)
last_cprm  equ $00FFE3AD           ; command PRM memory: last command parameter entered (paired with last_cmd)
btap_frame equ $00FFE3AE           ; g_ticks at the last B-tap (word) -- double-tap window
btap_addr  equ $00FFE3B0           ; field address of the last B-tap (long) -- double-tap = same cell
DBLTAP_FRAMES equ 24               ; max frames between B-taps to count as a double-tap (~0.40s NTSC / 0.48s PAL)
pshadow    equ $00FFE3B4           ; per-channel (c_track 0-9) last FM instrument patched ($FF=none)
patch_done equ $00FFE3BE           ; count of FM operator patches emitted this tick (budget MAXPATCH/tick)
fm_keypend equ $00FFE3BF           ; bits 0-5: FM key-ons prepared this tick; appended together at SCB tail
MAXPATCH   equ 3                   ; max full operator patches per tick. FM GROUP needs root + two followers
                                   ;   to become audible on one tick; denser rows serialise after three. Ceiling ~3-4:
                                   ;   each patch is 30 triples and the whole SCB must flush inside one
                                   ;   frame (~139-triple drain budget with the su_fin busy guard).
PATCH_CAP  equ 78                  ; start a 30-write patch only while the resulting grouped burst stays
                                   ;   comfortably below the measured ~139-triple/frame Z80 drain budget
YM_CAP     equ 112                 ; room for three patches + frequency/key writes in one frame; the mailbox
                                   ;   holds 256 triples, while 112 remains inside the per-frame drain budget
lq_b0      equ $00FFE190           ; Q command: per-channel (c_track 0-9) live $B0 value (FB<<3|ALGO)
lq_dirty   equ $00FFE19A           ; Q command: per-channel flag -> emit lq_b0 for this channel
lx_vol     equ $00FFE1A4           ; X command: per-channel live carrier volume 0-15
lx_dirty   equ $00FFE1AE           ; X command: per-channel flag -> recompute carrier $40 (TL)
lx_pvol    equ $00FFD415           ; X command: per-channel PSG output level 0-15 (caps square/noise env; 15 = full)
x_set      equ $00FFD41F           ; X command: 1 if X set the PSG level this row (note-on keeps it, else -> full)
lo_b4      equ $00FFE1B8           ; O command: per-channel live $B4 value ((pan<<6)|(AMS<<4)|FMS)
lo_dirty   equ $00FFE1C2           ; O command: per-channel flag -> emit lo_b4 for this channel
lu_off     equ $00FFE1CC           ; U command: per-channel modulator TL offset 0-127
lu_dirty   equ $00FFE1D6           ; U command: per-channel flag -> recompute modulator $40 (TL)
c_pfine    equ $00FFE1E0           ; F command: per-channel signed fine pitch (period/F-num delta)
c_chord    equ $00FFE1EA           ; C command: per-channel chord offsets (x<<4)|y semitones, 0=off
c_cphase   equ $00FFE1F4           ; C command: per-channel arp phase 0-2 (0,+x,+y)
c_bend     equ $00FFE400           ; P command: per-channel signed pitch-bend rate (added to c_pfine/tick)
c_rtper    equ $00FFE40A           ; R command: per-channel retrigger period (ticks, 0=off)
c_rtctr    equ $00FFE414           ; R command: per-channel retrigger countdown
g_lfo_dirty equ $00FFE41E          ; 1 = re-emit $22 (global LFO) on the next SCB push (boot + edits)
note_base  equ $00FFE420          ; region pitch: -> PSG period/wave-inc table (notetable NTSC, notetable+PAL_NOTES PAL)
fnum_base  equ $00FFE424          ; region pitch: -> FM F-number table (fm_fnum NTSC / fm_fnum_pal PAL)
PAL_NOTES  equ 4480               ; byte offset from notetable to the PAL periods block (see maketables.py)
; $00FFE41F, $00FFE428+ per below (was c_ypatch, removed when Y became AMS/FMS)
g_wait     equ $00FFE428           ; W command: this-row frame-count override (0 = use 1250/proj_tmpo)
cmd_tsp    equ $00FFE429           ; J command: this-row repeat-gated transpose (signed; 0 each row)
hop_ctr    equ $00FFE42A           ; H command: hops taken this advance (runaway guard; 0 each advance)
k_set      equ $00FFE42B           ; K command: 1 if K set the gate this row (note-on must not override)
c_set      equ $00FFE42C           ; C command: 1 if C set the chord this row (note-on keeps it, else clears)
f_set      equ $00FFE42D           ; F command: 1 if F set the finetune this row (note-on keeps c_pfine)
p_set      equ $00FFE42E           ; P command: 1 if P set the bend this row (note-on keeps c_bend)
clip_screen equ $00FFE42F          ; copy/paste clipboard: source screen ($FF = empty)
clip_col   equ $00FFE430           ; clipboard source column (type-safety on paste)
clip_val   equ $00FFE431           ; clipboard field value (1x1); block payload lives in clip_buf
sel_active equ $00FFE432           ; 1 = block-select mode (A+B to enter; D-pad extends)
sel_row0   equ $00FFE433           ; block-select anchor row (the box = anchor <-> cursor)
sel_col0   equ $00FFE434           ; block-select anchor column
clip_rows  equ $00FFE435           ; clipboard block height (1 for a single field)
clip_cols  equ $00FFE436           ; clipboard block width
clip_col0  equ $00FFE437           ; clipboard source start column (paste keeps columns -> type-safe)
clip_buf   equ $00FFE438           ; clipboard cell payload (row-major); 160 B = 16 rows (SONG cursor cap) x NCH
    ifgt (clip_buf+160)-$00FFE5E0
    fail clip_buf overruns the stack gap (E5E0-E7FF is the 68k stack -- do not allocate there)
    endc
echo_mode  equ $00FFE4D8           ; ECHO: 0 off, 1 F2, 2 F2+F3, 3 T2, 4 T2+T3
echo_tap1  equ $00FFE4D9           ; tap-1 delay (engine ticks; -> groove ticks when grooves land)
echo_tap2  equ $00FFE4DA           ; tap-2 delay
echo_rd1   equ $00FFE4DB           ; tap-1 level reduction
echo_rd2   equ $00FFE4DC           ; tap-2 level reduction
echo_ster  equ $00FFE4DD           ; 0 off, 1 on (pan taps L/R; FM only)
echo_head  equ $00FFE4DE           ; ECHO ring write head (0-63, wraps)
echo_ring  equ $00FFE4E0           ; 64 entries x 4 bytes (note, keyon, trig, instr) = 256 B (..$E5DF)
grooves    equ $00FF5A60           ; 16 grooves x 16 tick-counts (1 B each) = 256 B   [+$C00 vs old $4E60]
groove_sel equ $00FFD420           ; active groove (0-15)   ($E5E0 was inside the stack's range!)
groove_pos equ $00FFD421           ; row position within the active groove (cycles)
cur_groove equ $00FFD422           ; GROOVE screen: which groove is being viewed/edited (0-15)
proj_groove equ $00FFD423          ; song default groove (active at play-start; G switches it live)
sync_cnt   equ $00FFD424           ; SYNC OUT: 2-bit tick counter driven on port-2 TR+TH
sync_last  equ $00FFD425           ; SYNC IN: counter value read last frame
sync_wait  equ $00FFD426           ; SYNC IN: armed (1) -> waiting for the first external clock
sram_layout equ $00FFD427          ; SRAM probe: 0 none, 1 odd-byte (8-bit), 2 linear
sram_size  equ $00FFD428           ; SRAM probe: detected size in KB (8/16/32/64; 0 = none)
sram_slots equ $00FFD429           ; how many save slots fit this cart (0/0/1/3 for 8/16/32/64 KB)
bank_slot  equ $00FFD42A           ; INSTR SRAM bank slot (LOAD/SAVE)
rom_slot   equ $00FFD42B           ; INSTR ROM factory slot (LOAD) -- independent of bank_slot
last_tvol  equ $00FFD42C           ; TABLE V-column memory: last VOL value entered (new V cell inherits it)
btap_src   equ $00FFD42D           ; ref-cell value at the FIRST B-tap (before it edits) -> double-tap mint/clone source
opt_clock  equ $00FFD42F           ; OPTIONS: CLOCK region (sound-chip crystal -> pitch) 0=NTSC 1=PAL 2=AUTO
eff_pal    equ $00FFD42E           ; resolved VIDEO region: 0 = NTSC (60Hz), 1 = PAL (50Hz) -- from opt_vid (AUTO = VDP status bit)
tempo_k    equ $00FFD430           ; BPM<->ticks constant (word): 1250 @60Hz / 1042 @50Hz (frames-per-row = tempo_k/BPM)
repatch    equ $00FFE3C3           ; 1 = re-push F1's patch on the next SCB push (Q/X cmds, edits)
live_algo  equ $00FFE3C4           ; transient ALGO override from a Q command ($FF = none)
live_vol   equ $00FFE3C5           ; transient VOL override from an X command ($FF = none)
eff_algo   equ $00FFE3C6           ; ym_setup scratch: effective ALGO (override or stored)
eff_vol    equ $00FFE3C7           ; ym_setup scratch: effective VOL
live_fb    equ $00FFE3C8           ; transient FB override from a Q command ($FF = none)
eff_fb     equ $00FFE3C9           ; ym_setup scratch: effective FB
env_ntdone equ $00FFE3CA           ; 0 = canvas nametable still needs writing this upload
env_slot   equ $00FFE3CB           ; envelope rasteriser: operator slot 0..3 being drawn
env_upos   equ $00FFE3CC           ; (word) upload cursor: next canvas tile to push
env_prevy  equ $00FFE3CE           ; envelope rasteriser: last plotted y (connector)
env_pts    equ $00FFE3D0           ; envelope breakpoints: 5 x (word) , a (word) pairs
env_canvas equ $00FFC000           ; envelope bitmap (ENV_TILES tiles, MD 4bpp); 4 KB
opt_vid    equ $00FFE3E4           ; OPTIONS: video region 0=NTSC 1=PAL 2=AUTO
opt_sync   equ $00FFE3E5           ; OPTIONS: DE-9 sync 0=OFF 1=OUT 2=PULSE 3=IN(1/row) 4=MIDI(note takeover, ESP32-S3 bridge) 5=IN24 (2-bit 24PPQN, ESP bridge)
opt_pal    equ $00FFE3E6           ; OPTIONS: UI palette 0..3
opt_clon   equ $00FFD759           ; OPTIONS: clone depth 0=SLIM (share phrases) 1=DEEP (copy phrases) -- relocated off $E3E7 (collided with proj_tmpo!)
opt_audit  equ $00FFD75A           ; OPTIONS: note-entry audition (prelisten) 0=OFF 1=ON (default ON) -- was $E3E8 (collided with proj_tsp!)
opt_hints  equ $00FFD75B           ; OPTIONS: show INSTR per-field hints 0=OFF 1=ON (default ON)
song_edit_msg equ $00FFD75C        ; provisional SONG structural-edit status (0 none, see SONG_EDIT_*)
song_edit_ctr equ $00FFD75D        ; frames remaining for the status readout
song_edit_pending equ $00FFD75E    ; foreground request: 0 none, 1 close gap, 2 insert clipboard
proj_tmpo  equ $00FFE3E7           ; PROJECT: tempo (BPM)
proj_tsp   equ $00FFE3E8           ; PROJECT: master transpose (signed)
proj_mode  equ $00FFE3E9           ; PROJECT mode: 0=SONG, 1=LIVE
proj_slot  equ $00FFE3EA           ; PROJECT: save slot 1..8
cur_wave   equ $00FFE3EC           ; WAVE screen: which wave (0-15)
cur_wstep  equ $00FFE3ED           ; WAVE screen: step cursor (0-31)
wave_pidx  equ $00FFE3EE           ; WAVE: B+C preset cycle index (0-7)
wave_rng   equ $00FFE3F0           ; WAVE: random-preset xorshift state (4 bytes)
wave_on    equ $00FFE3F4           ; engine: 1 = a wave note is sounding (per-frame re-bake)
wave_ch    equ $00FFE3F6           ; engine: ch_state ptr of the sounding wave channel (long)
wave_ram   equ $00FF5B60           ; 16 user waves x 32 steps x 8-bit (512 B)   [+$C00 vs old $4F60]
wave_rowbuf equ $00FFD200          ; WAVE render: one row's 32-char string + terminator
wave_bake  equ $00FFD240           ; engine: 32-byte shaped wave (bake chain output -> Z80)
prev_ch    equ $00FFD260           ; INSTR WAVE preview: scratch "channel" (c_vol forced full)
wlfo_phase equ $00FFD268           ; 5 global wave LFO phases (vol/warp/fold/drive/crush, 1 wave)
wbake_in   equ $00FFD270           ; 5 bake inputs the shaper reads (vol/warp/fold/drive/crush)
clu_period equ $00FFD278           ; GROUP: T1's final PSG period this tick (word) -- snapshot for T2/T3
clu_mode   equ $00FFD27A           ; GROUP: T1's active mode (0=OFF..7=CHORD) this tick; 0 if T1 isn't a TONE
clu_vol    equ $00FFD27B           ; GROUP: T1's final level (0-15) this tick
clu_rd1    equ $00FFD27C           ; GROUP: T2 level drop (from T1 instrument RD1)
clu_rd2    equ $00FFD27D           ; GROUP: T3 level drop (from T1 instrument RD2)
clu_chord  equ $00FFD27E           ; GROUP CHORD: latched (hi<<4|lo) T2/T3 semitone offsets from T1's C command (0=off)
clu_claim  equ $00FFD27F           ; GROUP ownership: bit0=T2, bit1=T3; bit7=C00 guard for this engine tick
; FM LFO bank: 16 song-scoped software LFOs, each routed to (channel, FM param).
lfo_cfg    equ $00FFD280           ; NLFO * LF_SIZE config bytes (flags/chan/param/rate/depth/poff)
lfo_phase  equ $00FFD2E0           ; NLFO 16-bit phases (past lfo_cfg's 16*6 = 96 bytes)
phrase_plays equ $00FFD000         ; per-phrase play counters (NPHRASES bytes) for the I command; moved to the $D000 hole
lfo_amp    equ $00FFD0C0           ; NLFO amp bytes (0-7); right after phrase_plays ($D000+192); cleared together
song_title equ $00FFD3B0           ; 8-char song name (lives in the slot header, not the data block)
song_page  equ $00FFD3B8           ; SONG screen: visible 16-row page 0..14 (240/16); transient view state
proj_armed equ $00FFD3B9           ; PROJECT destructive-action confirm: armed cur_row (0 = none)
proj_arm_frame equ $00FFD3BA       ; g_ticks when armed (word); a 2nd tap within CONFIRM_FRAMES confirms
saved_sum  equ $00FFD3BC           ; long checksum of the data block at the last save/load (unsaved test)
song_dirty equ $00FFD3C0           ; 1 = data block differs from saved_sum (recomputed on PROJECT entry)
live_on    equ $00FFD3C1           ; LIVE: per-track sounding flag (NCH bytes; 1 = launched/playing)
live_bar   equ $00FFD3CB           ; LIVE: master 16-row bar counter (row-advances & 15) for quantize
live_q     equ $00FFD3CC           ; LIVE: per-track queued launch songpos (read only when live_when!=0)
live_when  equ $00FFD3D6           ; LIVE: per-track queue (0 none, 1 at next master bar, 2 at chain end)
c_wbank    equ $00FFD3E0           ; B command: per-channel wave# override (0-15; $FF = use instrument iw_wave)
c_delay    equ $00FFD3EA           ; D command: per-channel note-on delay countdown (ticks; 0 = none)
d_set      equ $00FFD3F4           ; D command: 1 if D delayed the note this row (skip the immediate trigger)
c_srate    equ $00FFD3F5           ; KIT S command: per-channel sample-rate override (0-3; $FF = use instrument i_rate)
a_set      equ $00FFD3FF           ; A command: 1 if A switched the macro table this row (note-on keeps c_tbl)
c_eatk     equ $00FFD400           ; E command: per-channel attack-rate override (ticks/step; $FF = use instrument)
c_edcy     equ $00FFD40A           ; E command: per-channel decay-rate override (ticks/step; $FF = use instrument)
e_set      equ $00FFD414           ; E command: 1 if E re-sloped this row (note-on keeps c_eatk/c_edcy, else clears)
c_slide    equ $00FFD650           ; L command: per-channel portamento offset, word array (PSG period or FM fnum units; ramps to 0). NOTE: a WORD array (NCH*2 bytes) -- kept in the free $D650+ block so it can't overrun the groove/sync/sram vars at $D420+ (the engine_play_reset clear spans c_slide+c_lrate = NCH*3 bytes)
c_lrate    equ $00FFD664           ; L command: per-channel slide rate (byte array, immediately after c_slide so the clear covers both; 0 = no glide)
    ifne (c_lrate-c_slide)-(NCH*2)
    fail c_lrate must sit NCH*2 after c_slide (engine_play_reset clears the pair as one span)
    endc
c_lfopitch equ $00FFD66E           ; FM LFO TUNE target: per-channel pitch (fnum) offset, word array (right after c_lrate; cleared each tick by fmlfo_tick + by engine_play_reset)
c_rtvol    equ $00FFD682           ; R command: per-channel volume drop per retrigger (x nibble; 0 = no decay), NCH bytes
c_rtdrop   equ $00FFD68C           ; R command: per-channel accumulated retrigger attenuation (0-15), reset each row, NCH bytes
audit_ctr  equ $00FFD696           ; INSTR B-tap audition: frames left to keep the voice sounding while stopped (0 = none), word
purge_used equ $00FFD698           ; FILES purge: transient used-set (192 B; chains use 0..127, phrases 0..191)
purge_freed equ $00FFD758          ; FILES purge: last freed count for the readout ($FF = none/hide)
l_set      equ $00FFD432           ; L command: 1 if L armed a glide on this row's note
CONFIRM_FRAMES equ 90              ; ~1.5 s window to re-tap a FILES action and confirm
CONF_SAVE equ $10
CONF_LOAD equ $11
CONF_CLEAR equ $12
CONF_PURGE_PHRASE equ $13
CONF_PURGE_CHAIN equ $14
FILES_STATUS_ROW equ 17             ; blank row 16 separates actions from SURE?/FREED status
PEN_STEP   equ 4                   ; WAVE pen: level change per B+Up/Down (with key-repeat)
PREV_TOP   equ 20                  ; INSTR WAVE preview scope: top row (32x8 under the fields)
PREV_COL   equ 4                   ; INSTR WAVE preview scope: left column (centres 32 cols)

; screen IDs (kept stable so every dispatch site is unchanged); the map order
; (left..right SONG CHAIN PHRASE INSTR) is expressed by scr_order/scr_pos tables.
SCR_PHRASE equ 0
SCR_CHAIN  equ 1
SCR_SONG   equ 2
SCR_INSTR  equ 3
SCR_FM     equ 4                    ; RETIRED id (FM editor lives inside INSTR; unreachable -- kept only
                                    ;   as the hole in the id-indexed tables scr_pos/vrow/hcol/letter)
SCR_TABLE  equ 5                    ; macro table editor (right of INSTR)
; placeholder screens (>= SCR_ECHO have no editable grid) -- the map satellites
SCR_ECHO   equ 6                    ; below TABLE
SCR_OPTS   equ 7                    ; above SONG
SCR_PROJ   equ 8                    ; above CHAIN
SCR_WAVE   equ 9                    ; above INSTR
SCR_GROOVE equ 10                   ; below CHAIN
SCR_LFO    equ 11                   ; below INSTR -- FM LFO bank editor
SCR_FILES  equ 12                   ; below SONG -- the song library (save/load/delete + the list)
SCR_HELP   equ 13                   ; above TABLE -- a static button-reference help screen
NSCR       equ 12
SCR_MAXPOS equ 4                    ; rightmost horizontal map position
scb_count  equ $00FFE220           ; PSG byte count + buffer
scb_data   equ $00FFE221
; The FM GROUP engine may compose three complete 30-write patches plus frequency/key
; traffic in one tick.  Keep that stream out of the crowded $FFE2xx/$FFE3xx control
; block: v0.25's old $FFE261 buffer reached last_cmd at triple 107 and cur_table at
; triple 110 (whose register byte was predictably $28).  This dedicated staging area
; lives above the worst-case RLE save stream and below the stopped-load prewarm state.
; ym_count is one byte, so 255 triples is the largest representable stream; the normal
; per-frame work/drain budget remains the much smaller YM_CAP below.
YM_STAGE_CAP equ 255
ym_count   equ $00FFBB00           ; YM write count + dedicated 68K staging buffer
ym_data    equ ym_count+1           ; part, register, value triples
    ifgt (ym_data+(YM_STAGE_CAP*3))-$00FFBFE0
        fail "YM staging buffer overruns FM prewarm state"
    endc

phrases    equ $00FF0A60            ; phrases pool (PHRASE_SIZE each)
PHRASE_SIZE equ 64
NPHRASES   equ 192                  ; phrases pool count (bumped 160->192, 2026-06-26; 1-byte index cap 255)
chains     equ $00FF3A60            ; chains pool (CHAIN_SIZE each)   [+$800 vs old $3260: phrases 160->192]
CHAIN_SIZE equ 32                   ; 16 steps x (phrase#, transpose)
NCHAINS    equ 128                  ; chains pool count (bumped 96->128; 1-byte index cap 255)
; --- CONT: song-to-song continuity (CONT.md). RAM below lives OUTSIDE SAVE_BASE so it
;     survives a live load. Sentinels are off-grid so the arranger can never produce them. ---
CONT_BRIDGE equ $FE                 ; c_chain sentinel = "this voice is a CONT bridge" (>= NCHAINS; != $FF inactive)
NCARRY      equ NCH                 ; max simultaneous carries = every track (cont_mask flags each track on/off)
CARRY_NINSTR equ 19                 ; distinct source instruments retained across all active bridge phrases
NGROOVES    equ 16                  ; real grooves 0..15; groove_sel==16 selects cont_scratch_grv (the glide)
cont_mask        equ $00FFD760      ; word: bit t set = track t carries across the next load
cont_slid        equ $00FFD762      ; byte: tempo-glide length in bars (0=instant, 1..16)
cont_pending     equ $00FFD763      ; byte: 1 = a swap is armed (CUED)
cont_target      equ $00FFD764      ; byte: target save slot for the armed swap
cont_ref         equ $00FFD765      ; byte: reference track (lowest carried) for the downbeat edge-detect
cont_lastrow     equ $00FFD766      ; byte: cont_ref's last c_row (edge-detect 15->0)
cont_fast        equ $00FFD767      ; reserved (pre-hardening CONT fast-load flag; loads now always validate)
carry_slot       equ $00FFD768      ; NCH bytes: per-track carry-buffer index 0..NCARRY-1, or $FF = not carried
glide_left       equ $00FFD772      ; byte: bars remaining in the glide (0 = idle)
glide_from       equ $00FFD773      ; byte: old song average frames-per-row
glide_to         equ $00FFD774      ; byte: new song average frames-per-row
glide_acc        equ $00FFD776      ; word: Bresenham accumulator for the per-bar rung step
cont_scratch_grv equ $00FFD778      ; 16 bytes: the scratch groove rewritten per bar during the glide
cont_used        equ $00FFD788      ; long: target-song instrument slots that CONT must not borrow
carry_buf        equ $00FFD790                         ; NCARRY*PHRASE_SIZE: snapshotted phrases
carry_instr      equ carry_buf + NCARRY*PHRASE_SIZE   ; CARRY_NINSTR source records, then target backups while bridged
carry_borrow     equ carry_instr + CARRY_NINSTR*64    ; borrowed target slot per retained source instrument
carry_row        equ carry_borrow + CARRY_NINSTR      ; NCARRY bytes: snapshotted within-phrase row
carry_curinst    equ carry_row + NCARRY               ; NCARRY bytes: source c_instr at the boundary
carry_map        equ carry_curinst + NCARRY           ; 32 bytes: source instrument -> carry pool index / $FF
carry_icount     equ carry_map + 32                    ; number of retained source instrument records
carry_lfo_cfg    equ carry_icount + 1                  ; source software-LFO configuration (16*6 bytes)
carry_lfo_phase  equ carry_lfo_cfg + 96                ; source software-LFO phases (16 words)
carry_g_lfo      equ carry_lfo_phase + 32              ; source YM2612 global LFO setting
carry_proj_tsp   equ carry_g_lfo + 1                   ; source master transpose
carry_scale_key  equ carry_proj_tsp + 1                ; source scale root
carry_scale_type equ carry_scale_key + 1               ; source scale type
cont_active      equ carry_scale_type + 1              ; number of currently planted CONT bridges
CONT_RAM_END     equ (cont_active+2)&$FFFFFFFE         ; align following player_mask word; keep below perc_live
    ifgt CONT_RAM_END-$00FFDFE0
        fail "CONT RAM overruns into perc_live ($FFDFE0) -- shrink NCARRY or relocate"
    endc
player_active equ CONT_RAM_END               ; host player: private SRAM marker was present at boot
player_mask   equ CONT_RAM_END+2             ; aligned 10-bit hardware-voice mask (F1..NO)
c_ssgmask    equ player_mask+2               ; FM S command: active logical-operator mask (bits 0..3 = OP1..OP4)
c_ssgmode    equ c_ssgmask+NCH               ; FM S command: live SSG-EG shape (0 or 8-F)
c_ssgdirty   equ c_ssgmode+NCH               ; FM S command: operators whose $9x registers need updating
s_set        equ c_ssgdirty+NCH               ; FM S command occurred on this phrase row (keep override on note-on)
c_fswpcfg    equ s_set+1                      ; B command: per-channel packed FSWP override value
c_fswpovr    equ (c_fswpcfg+NCH+1)&$FFFFFFFE  ; aligned word: bit per track whose current note uses the B override
b_set        equ c_fswpovr+2                  ; valid FM/PERC B command occurred on this phrase row
ym_test21    equ b_set+1                      ; alpha command: masked global YM register $21 value
ym_test2c    equ ym_test21+1                  ; beta command: masked global YM register $2C value
ym_testdirty equ ym_test2c+1                  ; bit0=$21, bit1=$2C, bit2=CSM mailbox pending
csm_rate     equ ym_testdirty+1               ; gamma: requested Timer A high byte ($00 = off)
csm_wire     equ csm_rate+1                   ; gated request sent to the sound driver
csm_key      equ csm_wire+1                   ; fallback F3 manual $28 byte when CSM releases
PLAYER_RAM_END equ csm_key+1
    ifgt PLAYER_RAM_END-$00FFDFE0
        fail "player/command state overruns into perc_live ($FFDFE0)"
    endc
SAVE_BASE  equ $00FF0000            ; M8: head of the contiguous saved-data block (globals..waves)
rle_buf    equ $00FF5D60            ; RLE staging: the free gap above the data block (~25 KB, to env_canvas $C000)
fm_pre_mask equ $00FFBFE0           ; bits 0-5: stopped-load FM channels still waiting to prewarm
fm_pre_inst equ $00FFBFE1           ; 6 predicted first-heard instrument numbers (one per FM channel)
    ifgt (fm_pre_inst+6)-env_canvas
        fail "FM prewarm state overruns the envelope canvas"
    endc
dir_ent    equ $00FFD440            ; 16-byte aligned scratch for one directory entry (save/load staging)
dir_cache  equ $00FFD450            ; OPTIONS song-list cache: the whole directory (DIR_N*DIR_ENT = 512 B)
opt_song   equ $00FFD433            ; OPTIONS: selected song list-position (drives LOAD/DELETE)
save_full  equ $00FFD434            ; OPTIONS: 1 = the last save was refused (directory/SRAM full) -> the meter shows FULL
save_busy  equ $00FFD435            ; nonzero while save/load owns SAVE_BASE (engine_tick must not mutate it)
files_menu equ $00FFD436            ; FILES: 0 = browsing the slot list, 1 = the SAVE/LOAD/CLEAR sub-menu is open
menu_row   equ $00FFD437            ; FILES action cursor 0..5; boots on CANCEL, then remembered this session
files_namecol equ $00FFD438         ; FILES name-edit cursor: which of the 8 name chars (0-7) B+d-pad edits
new_named  equ $00FFD439            ; FILES: 1 once a name has been typed on the (empty) slot (else it reads "(EMPTY)"); reset on save/load/new
sync_shadow equ $00FFD43A           ; engine_tick: last-seen opt_sync, to detect MIDI takeover entry/exit (MIDI.md §5)
files_error equ $00FFD43B           ; FILES status: FILE_ERR_* (checksum failure is non-destructive)
load_ok     equ $00FFD43C           ; dir_load result for callers such as CONT (set only after validation + commit)
FILE_ERR_NONE equ 0
FILE_ERR_CSUM equ 1
FILE_ERR_SAVE equ 2
SONGVIS    equ 12                   ; OPTIONS song list: visible rows (16..27); the list scrolls past this
SAVE_DATA  equ $5D60               ; 23904: globals 256 + song 2400 + ph 12288 + ch 4096 + instr 2048 + tbl 2048 + grv 256 + wav 512
                                    ;   + instr 2048 + tbl 2048 + grv 256 + wav 512 (32-step) = 20832
; Worst case is all literal data: one control byte per 128 four-byte units.  Keep the
; dedicated YM staging stream beyond even that expanded output, not merely SAVE_DATA.
RLE_MAX    equ SAVE_DATA+(((SAVE_DATA/4)+127)/128)
    ifgt (rle_buf+RLE_MAX)-ym_count
        fail "worst-case RLE stream overruns YM staging buffer"
    endc
SAVE_HDR   equ 16                  ; slot header: magic "GMDDJ"(5) + ver(1) + checksum(2) + title(8)
SAVE_SLOT  equ SAVE_DATA+SAVE_HDR  ; $5170 per slot
NUBANK     equ 32                  ; SRAM cross-song instrument bank: 32 slots (64 B each)
SRAM_BANK  equ 256                 ; bank base (logical): just after the 256-B config block
SRAM_SLOT0 equ SRAM_BANK+NUBANK*64 ; song slots start after config + bank (= logical 2304)
DIR_SIG    equ 8                   ; SRAM logical offset of the 4-byte "directory initialised" signature ("GMD1")
CONFIG_OFS equ 16                  ; OPTIONS config logical offset within the 256-B config block -- CLEAR of DIR_SIG (8-11)
DIR_BASE   equ SRAM_SLOT0          ; compressed-song directory (replaces the fixed numbered slots)
DIR_ENT    equ 16                  ; entry: valid(1,$A5) raw(1) offset(2,BE) len(2,BE) name(8) csum(2,BE)
DIR_N      equ 32                  ; max stored songs
HEAP_BASE  equ DIR_BASE+DIR_N*DIR_ENT  ; compressed (or raw) blobs packed contiguously from here (logical 2816)
song       equ $00FF0100            ; song matrix: NSONGROWS x NCH chain#s ($FF empty)
NSONGROWS  equ 240               ; full-song data depth; SONG cursor still capped at 15 until scroll lands
instrum    equ $00FF4A60            ; instrument pool (INSTR_SIZE each); BELOW env_canvas
                                    ; ($FFC000) so a canvas overrun can't reach it, clear of the stack
INSTR_SIZE equ 64                   ; type + algo/fb/pan + 4 ops x 10 + i_tbl/i_tbs + reserved
                                    ; (power of 2; 50-63 reserved headroom while the save format is soft)
tbl_ram    equ $00FF5260            ; editable macro tables (boot-copied from psg_tables)
NTABLE     equ 32
TBL_ROWS   equ 16
TROW       equ 4                    ; bytes per table row
t_vol      equ 0                    ; volume column ($FF = no change)
t_tsp      equ 1                    ; transposition, signed semitones
t_cmd      equ 2                    ; command
t_prm      equ 3                    ; command parameter
CMD_ALPHA  equ 27                   ; extended command glyphs: alpha, beta and gamma are active
CMD_BETA   equ 28
CMD_GAMMA  equ 29                   ; Timer A CSM retrigger rate for F3 PERC
CMD_DELTA  equ 30                   ; delta through theta are reserved
CMD_EPSILON equ 31
CMD_ZETA   equ 32
CMD_THETA  equ 33
CMD_LAST   equ CMD_GAMMA            ; highest command currently available to the editor/song validator
CMD_EXT_COUNT equ 7
CMD_EXT_TILE equ $00F1              ; normal alpha..theta at $F1-$F7; inverse at $F8-$FE
NINSTR     equ 32
i_type     equ 0                    ; instrument type: 0 FM, 1 KIT, 2 WAVE, 3 TONE, 4 NOISE, 5 PERC
i_algo     equ 1                    ; FM algorithm 0-7
i_fb       equ 2                    ; FM feedback 0-7
i_pan      equ 3                    ; FM stereo pan: 0 off, 1 R, 2 L, 3 L+R
i_ams      equ 4                    ; LFO amplitude-mod sensitivity 0-3
i_fms      equ 5                    ; LFO freq-mod (vibrato) sensitivity 0-7
i_hld      equ 6                    ; gate time: note-off after HLD*2 ticks; $F = hold
i_vol      equ 7                    ; instrument volume 0-15 (attenuates carriers); $F = full
i_op       equ 8                    ; 4 ops x 10: MUL DT TL RS AR AM/SSG D1 D2 RR SL
FM_NPARM   equ 10                   ; stored bytes/operator (SSG is packed into AM bits 7-4)
FM_NCOL    equ 11                   ; displayed fields/operator: the 10 above + SSG
; --- PERC type (CH3 special mode): reuses the record -- base instr ref + per-op freq/mul/dt ---
i_pbase    equ 1                    ; PERC: base instrument # (borrows algo/fb/TL/envelopes; reuses i_algo)
p_fnum     equ 0                    ; PERC op: F-number word (block<<11 | 11-bit F-number)
p_mul      equ 2                    ; PERC op: frequency multiplier 0-15
p_dt       equ 3                    ; PERC op: detune 0-7
i_pmode    equ 63                   ; PERC: 0 = fixed-frequency, 1 = pitched (note+C-driven chord)
i_fgroup   equ 63                   ; FM GROUP mode (type-specific union with PERC MODE)
FMGRP_OFF     equ 0
FMGRP_CHORD   equ 1
FMGRP_UNISON  equ 2
FMGRP_OCTAVE  equ 3
FMGRP_POWER   equ 4
FMGRP_DETUNE  equ 2                 ; UNISON follower spread in raw YM F-number units (-2 / +2)
; PSG (TONE/NOISE) fields overlay the FM-op bytes (an instrument is FM or PSG, never both)
ip_vol     equ 8                    ; PSG peak/hold volume 0-F
ip_atk     equ 9                    ; attack: ticks per volume step up (0 = instant)
ip_hld     equ 10                   ; hold at VOL: 0 none, 1-E nibble*2 ticks, F = inf
ip_dcy     equ 11                   ; decay: ticks per volume step down
ip_tsp     equ 12                   ; transpose, signed semitones
ip_swp     equ 13                   ; pitch sweep (packed)
ip_vib     equ 14                   ; vibrato (packed)
ip_trm     equ 15                   ; tremolo (packed)
ip_mode    equ 18                   ; NOISE: 0 white, 1 periodic  (offsets 16/17 unused now)
ip_rate    equ 19                   ; NOISE: 0-2 = clk/512,1024,2048; 3 = pitched (T3)
i_cluster  equ 20                   ; TONE: cluster mode 0=OFF 1=UNI1 2=UNI2 3=FIFTH 4=POWER 5=OCT1 6=OCT2 7=CHORD (T1 drives T2/T3)
i_crd1     equ 21                   ; TONE cluster: T2 level drop below T1 (0-15), echo RD1-style
i_crd2     equ 22                   ; TONE cluster: T3 level drop below T1 (0-15), echo RD2-style
; WAVE instrument fields (i_type 2) overlay the PSG SWP/VIB/TRM bytes + 16/17 (one type per instr)
iw_wave    equ 13                   ; which base wave (0-15)
iw_warp    equ 14                   ; phase skew 0-F
iw_drive   equ 15                   ; tanh drive 0-F
iw_fold    equ 16                   ; wavefolder 0-F
iw_crush   equ 17                   ; bit crush 0-F
; WAVE per-parameter LFOs (RATE/DEPTH; OFFSET is the static field above). 5 rows x (rate,depth)
; in the grid order VOLUME/WARP/FOLD/DRIVE/CRUSH. Free for WAVE (= NOISE/FM bytes, one type/instr).
iwl_vr     equ 18                   ; VOLUME LFO rate (0=off); VOLUME offset = ip_vol (env peak)
iwl_vd     equ 19                   ; VOLUME LFO depth (tremolo inside the AHD envelope)
iwl_wr     equ 20                   ; WARP rate / depth ...
iwl_wd     equ 21
iwl_fr     equ 22
iwl_fd     equ 23
iwl_dr     equ 24
iwl_dd     equ 25
iwl_cr     equ 26
iwl_cd     equ 27
iw_pitch   equ 28                   ; PITCH detune: 8 = in tune, <8 flat, >8 sharp (LFO -> vibrato)
iwl_pr     equ 29                   ; PITCH LFO rate / depth
iwl_pd     equ 30
; FM LFO bank record (16 of them in lfo_cfg). flags: bit0 ON, bits1-2 resync (NOTE/PHRASE/FREE/CHAIN).
NLFO       equ 16
LF_SIZE    equ 6
LF_FLAGS   equ 0                    ; bit0 = on; bits 1-2 = resync mode
LF_CHAN    equ 1                    ; target channel 0..NCH-1
LF_PARM    equ 2                    ; target FM parameter (see fmlfo param table)
LF_RATE    equ 3
LF_DEPTH   equ 4
LF_POFF    equ 5                    ; coarse phase offset 0-F: resync restarts phase at offset*16
LFRS_NOTE  equ 0                    ; resync: reset phase on each note-on of the target channel
LFRS_PHRASE equ 1                   ; reset phase when the target channel enters a new phrase
LFRS_FREE  equ 2                    ; never reset (free-running)
LFRS_CHAIN equ 3                    ; reset phase when the target channel enters chain step 0
i_tbl      equ 48                   ; macro table # ($FF = none) -- shared FM+PSG, at record tail
i_tbs      equ 49                   ; table speed (ticks per row)
i_kit      equ 50                   ; KIT instrument: which sample kit (0..7)
i_gain     equ 51                   ; KIT attenuation: 0=full, 1=/2, 2=/4, 3=/8, 4=/16, 5=mute
i_rate     equ 52                   ; KIT rate: 0=1x 1=2x 2=4x 3=0.5x (0 = default)
i_tsp      equ 53                   ; FM per-instrument transpose, signed semitones (channel item)
i_psweep   equ 62                   ; FM pitch sweep: hi nibble = depth (x64 F-num), lo nibble = rate (x16 F-num/tick)
i_name     equ 54                   ; 8-char name (patcher metadata; engine ignores 54-61)
NITYPE     equ 6
NPHRASE_ED equ NPHRASES-1           ; highest phrase the A+Up/Down flip reaches (full pool, 0..191)
NCHAIN_ED  equ NCHAINS-1            ; highest chain the A+Up/Down flip reaches (0..127)
NINSTR_ED  equ 31                   ; highest editable instrument

I_VOL      equ $F
I_HLD      equ $FF
I_DCY      equ 2
GROOVE     equ 10
GRID_TOP   equ 6

    org $000000

; ---- vectors ----
    dc.l $00FFFE00
    dc.l Start
    dcb.l 22, Exception
    dc.l Exception
    dc.l Exception
    dc.l Exception
    dc.l Exception
    dc.l Exception
    dc.l Exception
    dc.l VBlankInt
    dc.l Exception
    dcb.l 32, Exception

; ---- header ----
    dc.b "SEGA MEGA DRIVE "
    dcb.b $110-*, ' '
    dc.b "(C)GENMDDJ 2026 "
    dcb.b $120-*, ' '
    ifne KIT_LESS
    dc.b "GENMDDJ KITLESS - MEGA DRIVE TRACKER"
    else
    dc.b "GENMDDJ - MEGA DRIVE TRACKER"
    endc
    dcb.b $150-*, ' '
    ifne KIT_LESS
    dc.b "GENMDDJ KITLESS - MEGA DRIVE TRACKER"
    else
    dc.b "GENMDDJ - MEGA DRIVE TRACKER"
    endc
    dcb.b $180-*, ' '
    dc.b "GM GENMDDJ-00"
    dcb.b $18E-*, ' '
    dc.w $0000
    dc.b "J6"                       ; 3-button + six-button Control Pad support
    dcb.b $1A0-*, ' '
    dc.l $00000000
    dc.l ROM_END-1
    dc.l $00FF0000
    dc.l $00FFFFFF
    dc.b "RA", $F8, $20             ; $1B0 SRAM present (odd bytes, $A130F1-gated; Q1 layout)
    dc.l $00200001                  ; $1B4 SRAM start (odd-byte addressing)
    dc.l $0021FFFF                  ; $1B8 SRAM end (declare 64 KB of odd bytes; probe detects actual)
    dcb.b $1F0-*, ' '
    dc.b "JUE"
    dcb.b $200-*, ' '

; ============================================================
Start:
    move    #$2700, sr
    move.b  VERSION, d0
    andi.b  #$0F, d0
    beq.s   .nt
    move.l  #'SEGA', TMSS_REG
.nt:
    lea     VDP_CTRL, a0

    lea     vdp_regs, a1
    move.w  #$8000, d0
    moveq   #vdp_regs_end-vdp_regs-1, d1
.reg:
    move.b  (a1)+, d0
    move.w  d0, (a0)
    add.w   #$0100, d0
    dbra    d1, .reg

    move.l  #$40000000, (a0)            ; clear VRAM
    move.w  #($10000/2)-1, d0
.vc:
    move.w  #0, VDP_DATA
    dbra    d0, .vc

    move.l  #$44000000, (a0)            ; normal font -> VRAM $0400
    lea     font_data, a1
    move.w  #(3072/2)-1, d0
.fc:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .fc
    move.l  #$50000000, (a0)            ; inverse font -> VRAM $1000
    move.w  #(3072/2)-1, d0
.fc2:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .fc2
    move.l  #$5C000000, (a0)            ; WAVE tiles (centre line + box border) -> tile $E0
    lea     wave_tiles, a1
    move.w  #(9*16)-1, d0
.wtl:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .wtl
    move.l  #$5D200000, (a0)            ; AMP bar tiles -> tile $E9 (VRAM $1D20)
    lea     bar_tiles, a1
    move.w  #(8*16)-1, d0
.btl:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .btl
    move.l  #$5E200000, (a0)            ; extended command glyphs -> tile $F1 (VRAM $1E20)
    lea     cmd_symbol_tiles, a1         ; 7 normal tiles followed by 7 inverse tiles
    move.w  #(CMD_EXT_COUNT*2*16)-1, d0
.cstl:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .cstl
    move.l  #$43E00000, (a0)            ; playhead triangle -> tile $1F
    lea     tri_tile, a1
    moveq   #16-1, d0
.ft:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .ft
    move.l  #$60000000, (a0)            ; splash logo tiles -> VRAM $2000 (tile $100)
    lea     splash_tiles, a1
    move.w  #(SPLASH_NTILES*16)-1, d0
.fs:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .fs
    move.l  #$6C000000, (a0)            ; FM algorithm tiles -> VRAM $2C00 (tile $160)
    lea     algo_tiles, a1
    move.w  #(ALGO_NTILES*16)-1, d0
.fa:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .fa

    move.l  #$C0000000, (a0)            ; palette 0 = BLK (apply_palette re-loads it from pal_table at boot)
    move.w  #$0000, VDP_DATA            ; c0 black (backdrop)
    move.w  #$0EEE, VDP_DATA            ; c1 white (text/cursor block)
    move.w  #$0000, VDP_DATA            ; c2 black (cursor glyph = bg)

    move.b  #$40, IO_CTRL1

    bsr     z80_load
    bsr     ym_test_init                  ; boot without touching undocumented YM test registers

    lea     tbl_ram, a2                   ; copy the ROM default macro tables into RAM
    lea     psg_tables, a1
    move.w  #(NTABLE*TBL_ROWS*TROW)-1, d0
.cdtb:
    move.b  (a1)+, (a2)+
    dbra    d0, .cdtb
    bsr     clear_song                    ; boot exactly like a fresh NEW project (blank song + factory bank)
    bsr     engine_init
    bsr     ym_setup                     ; build YM ch0's patch from instrument 0
    move.b  #0, cur_row
    move.b  #0, cur_col
    move.b  #0, key_prev
    move.b  #0, key_raw
    move.b  #0, key_stab
    move.b  #0, pad6_raw
    move.b  #0, pad6_last
    move.b  #0, pad6_stab
    move.w  #0, mix_mute
    move.w  #0, mix_solo
    move.b  #$FF, mix_dac_owner
    move.b  #0, help_page
    move.w  #$FFFF, hint_last
    move.b  #0, key_rpt
    move.b  #0, dpad_prev
    move.b  #48, last_note
    move.b  #0, last_cmd
    move.b  #0, last_cprm
    move.b  #15, last_tvol
    move.b  #0, last_instr
    move.b  #0, last_chain
    move.b  #0, last_phrase
    move.l  #0, btap_addr
    move.b  #0, ctap_active
    move.b  #0, ctap_dirty
    move.l  #0, ctap_addr
    lea     fmgrp_owner, a0                ; FM GROUP starts with no owners, chords or detune offsets
    moveq   #16, d0                        ; 6 owners + 4 chords + busy guard + 6 fine offsets = 17 bytes
.clr_fmgrp:
    clr.b   (a0)+
    dbra    d0, .clr_fmgrp
    move.b  #$FF, clip_screen             ; copy/paste clipboard starts empty
    move.b  #0, sel_active                ; not in block-select mode
    move.b  #0, song_loop_active          ; no transient SONG selection loop
    move.b  #0, song_edit_msg             ; no provisional SONG edit warning at boot
    move.b  #0, song_edit_ctr
    move.b  #0, song_edit_pending
    move.b  #0, ch3_spc                   ; PERC CH3 special mode off at boot
    move.b  #$FF, perc_ld                 ; PERC: no live cluster loaded yet
    move.l  #$FFFFFFFF, perc_note         ; PERC: all 4 display notes = off
    move.b  #0, perc_repatch             ; PERC: no live re-patch pending
    lea     c_rtvol, a0                   ; R command: clear the retrigger-decay arrays (c_rtvol + c_rtdrop) + audit_ctr
    moveq   #(2*NCH)+1, d0
.bclr_rt:
    clr.b   (a0)+
    dbra    d0, .bclr_rt
    move.b  #0, echo_mode                 ; ECHO off; sensible tap/reduction defaults
    move.b  #2, echo_tap1
    move.b  #4, echo_tap2
    move.b  #4, echo_rd1
    move.b  #8, echo_rd2
    move.b  #0, echo_ster
    move.b  #0, echo_head
    move.b  #$FF, e_audnote
    move.b  #0, cur_phrase
    move.b  #0, bank_slot                ; INSTR SRAM bank slot
    move.b  #0, rom_slot                 ; INSTR ROM factory slot
    move.b  #0, playing                  ; boot stopped
    move.w  #0, cont_mask                 ; CONT boots OFF (a per-set performance choice, not persisted)
    move.b  #4, cont_slid                  ; default CONT tempo glide: four bars (performance-only, not saved)
    move.b  #0, cont_active                ; no source bridges exist at cold start
    move.b  #0, scale_key                 ; SCALE defaults to C CHROMATIC (no snap); loaded songs override via globals
    move.b  #0, scale_type
    move.b  #0, cont_pending
    move.b  #0, glide_left
    move.b  #0, cont_fast
    move.b  #0, save_busy
    move.b  #FILE_ERR_NONE, files_error
    move.b  #0, load_ok
    move.b  #5, menu_row                 ; first FILES open is safe; later opens remember this session's action
    move.b  #SCR_SONG, cur_screen
    move.b  #0, cur_chain
    move.b  #0, cur_instr
    move.b  #0, cur_table
    move.b  #0, cur_chan
    move.b  #0, cur_songrow
    lea     scr_row, a0                   ; per-screen saved cursors -> 0
    moveq   #7, d0
.clrscur:
    clr.b   (a0)+
    dbra    d0, .clrscur
    move.w  #0, g_ticks
    move.b  #0, play_mode
    move.b  #0, play_from
    move.b  #0, g_lfo                     ; FM LFO off by default
    move.b  #$FF, live_algo               ; no transient Q/X command overrides yet
    move.b  #$FF, live_vol
    lea     lx_pvol, a0                   ; X command: PSG output level = full (per channel)
    moveq   #NCH-1, d0
.blxp:
    move.b  #15, (a0)+
    dbra    d0, .blxp
    move.b  #$FF, live_fb
    move.b  #0, repatch
    move.b  #2, opt_vid                   ; OPTIONS defaults: VIDEO region AUTO
    move.b  #2, opt_clock                 ;   CLOCK region AUTO
    move.b  #0, opt_sync                  ;   sync OFF
    move.b  #0, sync_shadow                ;   MIDI-takeover change detector matches (no spurious entry at boot)
    move.b  #0, opt_pal                   ;   UI palette 0
    move.b  #0, opt_clon                   ;   clone depth = SLIM
    move.b  #1, opt_audit                   ;   note-entry audition ON by default
    move.b  #1, opt_hints                   ;   INSTR field hints ON by default
    bsr     sram_probe                    ; detect SRAM layout (odd-byte/linear) + size for the readout (no data loaded)
    bsr     sram_init                     ; clear the song directory if this cart isn't initialised yet (fresh/garbage SRAM)
    bsr     load_config                   ; restore saved OPTIONS over the boot defaults (was never called -> didn't persist)
    bsr     resolve_vid                    ; apply the restored/default VID region (eff_pal + VDP mode + tempo constant)
    moveq   #0, d0                         ; slot count = (sram_bytes - 256 config) / SAVE_SLOT
    move.b  sram_size, d0
    beq.s   .sl_none
    mulu.w  #1024, d0                       ; KB -> bytes
    subi.l  #SRAM_SLOT0, d0                 ; minus the config region + the instrument bank
    divu.w  #SAVE_SLOT, d0                  ; quotient (low word) = slots that fit
    move.b  d0, sram_slots
    bra.s   .sl_ok
.sl_none:
    move.b  #0, sram_slots
.sl_ok:
    bsr     apply_palette                 ; reflect the (possibly restored) palette in CRAM
    move.b  #125, proj_tmpo               ; PROJECT defaults: 125 BPM
    move.b  #0, proj_tsp                  ;   no master transpose
    move.b  #0, proj_mode                 ;   SONG mode
    move.b  #1, proj_slot                 ;   save slot 1
    lea     def_title, a0                 ;   default song title "SONG    "
    lea     song_title, a1
    moveq   #8-1, d0
.btitle:
    move.b  (a0)+, (a1)+
    dbra    d0, .btitle
    move.b  #0, song_page                 ; SONG view starts on page 0
    lea     grooves, a0                   ; seed every groove straight (= the old fixed frames/row)
    move.w  #16*16-1, d0
.gvinit:
    move.b  #GROOVE, (a0)+
    dbra    d0, .gvinit
    move.b  #0, groove_sel                ; active groove 0
    move.b  #0, groove_pos
    move.b  #0, cur_groove                ; GROOVE screen starts on groove 0
    move.b  #0, proj_groove               ; default groove 0
    move.b  #0, cur_wave                  ; WAVE screen: wave 0, step 0
    move.b  #0, cur_wstep
                                          ; waves: clear_song (called at boot) seeds wave_ram from the
                                          ; factory wave bank (GMDJWAV0) -- no separate boot init needed
    move.b  #0, wave_pidx                 ; preset cycle starts at sine
    move.b  #0, wave_on                   ; no wave note sounding yet
                                          ; clear_song already cleared the FM-LFO bank and its runtime phase
    move.l  #$13571357, wave_rng          ; non-zero xorshift seed
    move.b  #0, playing                  ; boot stopped
    move.b  #0, player_active            ; ordinary tracker boot unless the private SRAM marker opts in
    move.w  #$03FF, player_mask          ; all ten hardware voices enabled by default
    move.b  #1, g_lfo_dirty              ; emit $22 (global LFO) on the first SCB push
    bsr     gather_globals               ; the boot demo is the clean baseline (not "unsaved")
    bsr     data_longsum
    move.l  d0, saved_sum
    clr.b   song_dirty
    move.b  #1, need_clear               ; draw header/name on first frame

    bsr     player_autoboot              ; no-op for every normal SRAM image

    tst.b   player_active                 ; player starts at the first sequencer frame, with no UI delay
    bne.s   .player_nosplash
    move.b  #1, in_splash
    move.b  #0, splash_row
    move.w  #100, splash_ctr             ; ~2.0s PAL (50Hz) / ~1.7s NTSC (60Hz); Start skips
    bra.s   .boot_ready
.player_nosplash:
    move.b  #0, in_splash
    move.b  #0, splash_row
    move.w  #0, splash_ctr
.boot_ready:
    move    #$2000, sr
.forever:                                  ; idle loop does the heavy envelope raster
    tst.b   song_edit_pending              ; SONG shifting is too large for the VBlank input handler
    beq.s   .no_song_edit                   ; (a full-width edit may move >2 KB), so run it here
    move    #$2700, sr                      ; stopped-only edit: make the in-place move atomic
    move.b  song_edit_pending, d0
    clr.b   song_edit_pending
    cmpi.b  #1, d0
    bne.s   .foreground_insert
    bsr     song_gap_close
    bra.s   .foreground_edit_done
.foreground_insert:
    bsr     song_clip_insert
.foreground_edit_done:
    move    #$2000, sr
    bra     .forever
.no_song_edit:
    tst.b   env_dirty                     ; (kept OUT of VBlank -- see env_rasterize)
    beq.s   .forever
    move.b  #0, env_dirty
    cmpi.b  #SCR_INSTR, cur_screen
    bne.s   .forever
    lea     instrum, a1                   ; only FM instruments have envelope diagrams
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    tst.b   (i_type,a1,d0.w)
    beq.s   .erfm
    move.b  #0, env_ready                 ; PSG/KIT/WAVE: cancel any pending FM-env upload
    bra.s   .forever
.erfm:
    bsr     env_rasterize
    clr.w   env_upos                      ; (re)start the chunked upload from tile 0
    clr.b   env_ntdone                    ; nametable first, then tile chunks
    move.b  #1, env_ready                 ; VBlank pushes it a chunk at a time
    bra     .forever

; ============================================================
VBlankInt:
    movem.l d0-d7/a0-a6, -(sp)
    tst.w   VDP_CTRL
    tst.b   in_splash                     ; power-up splash holds the screen
    beq.s   .run
    lea     VDP_CTRL, a0
    bsr     splash_tick
    bra     .vbend
.run:
    bsr     input_tick
    bsr     files_confirm_tick              ; expire FILES confirmations even when no new input arrives
    bsr     song_edit_status_tick            ; expire provisional SONG shift warnings
    bsr     engine_tick
    lea     VDP_CTRL, a0
    ; redraw the grid only on change (per-frame VRAM writes during active H40
    ; display corrupt the picture); d7 = render-needed
    moveq   #0, d7
    tst.b   vdirty
    beq.s   .nv
    move.b  #0, vdirty
    moveq   #1, d7
.nv:
    tst.b   eng_adv
    beq.s   .nev
    move.b  #0, eng_adv
    moveq   #1, d7
.nev:
    tst.b   need_clear
    beq     .nc
    bsr     clear_grid
    moveq   #3, d3                        ; header at row3 col1
    cmpi.b  #SCR_TABLE, cur_screen        ; TABLE: header at row 5 (TBL selector row 3, blank row 4)
    bne.s   .hdr_r
    moveq   #5, d3
.hdr_r:
    moveq   #1, d4
    bsr     screen_ptr                     ; a1 = hdr table entry
    move.l  (a1), a1
    bsr     print_at
    move.l  #$40820003, (a0)              ; clear the name area (cols 1-22) first -- a longer
    moveq   #22-1, d0                      ; previous name (e.g. WAVEFORM) bleeds under a shorter
.cnm:                                       ; one since clear_grid leaves rows 0-2 untouched
    move.w  #' ', VDP_DATA
    dbra    d0, .cnm
    moveq   #1, d3                        ; screen name at row1 col1 (left-aligned, SMSGGDJ-style)
    moveq   #1, d4
    bsr     screen_ptr
    move.l  4(a1), a1
    cmpi.b  #SCR_SONG, cur_screen          ; the SONG screen reads "LIVE" when proj_mode = LIVE
    bne.s   .nm_show
    tst.b   proj_mode
    beq.s   .nm_show
    lea     str_md_live, a1
.nm_show:
    bsr     print_at
    cmpi.b  #SCR_SONG, cur_screen          ; SONG/FILES: keep the loaded song identity visible
    beq.s   .nm_title                       ; in the same first-row position on both screens
    cmpi.b  #SCR_FILES, cur_screen
    bne.s   .nm_nosg
.nm_title:
    move.l  #$409C0003, (a0)               ; row 1, col 14
    lea     song_title, a1
    moveq   #8-1, d1
.nm_sgnm:
    moveq   #0, d0
    move.b  (a1)+, d0
    move.w  d0, VDP_DATA
    dbra    d1, .nm_sgnm
.nm_nosg:
    move.l  #$41020003, (a0)              ; row 2, col 1: erase a HELP page counter left by the prior screen
    move.w  #' ', VDP_DATA                ; clear only its three cells; rows 0-2 otherwise stay persistent
    move.w  #' ', VDP_DATA
    move.w  #' ', VDP_DATA
    cmpi.b  #SCR_HELP, cur_screen          ; HELP: page indicator "N/M" beneath the title (row 2, col 1)
    bne.s   .nohelppg
    lea     help_pgbuf, a1                 ; build "N/M",0 -> current page / total (single-digit)
    moveq   #0, d0
    move.b  help_page, d0
    addq.b  #1, d0
    addi.b  #'0', d0                        ; current page -> ASCII digit
    move.b  d0, (a1)+
    move.b  #$2F, (a1)+                     ; '/'  (numeric: the #'/' char literal mis-assembles in vasm)
    moveq   #HELP_PAGES, d0
    addi.b  #'0', d0                        ; total pages -> ASCII digit (from help.i; adapts to help.txt)
    move.b  d0, (a1)+
    move.b  #0, (a1)
    moveq   #2, d3                        ; row 2 (just under the HELP title)
    moveq   #1, d4                        ; col 1
    lea     help_pgbuf, a1
    bsr     print_at
.nohelppg:
    cmpi.b  #SCR_PROJ, cur_screen          ; entering PROJECT (full redraw): recompute unsaved state
    bne.s   .nc_dc
    bsr     check_dirty
.nc_dc:
    move.b  #0, need_clear
    move.w  #$FFFF, hint_last             ; full redraw -> re-draw the INSTR hint bar on re-entry
    move.b  #1, vdirty                    ; re-render next frame (header self-heals)
    move.b  #1, env_dirty
    moveq   #1, d7
.nc:
    bsr     get_playrow                   ; playhead position for this screen
    move.b  d0, play_row
    tst.b   d7
    beq     .gd                           ; unchanged -> skip the grid redraw
    move.b  cur_screen, d0                ; render active grid
    beq     .gph
    cmpi.b  #SCR_CHAIN, d0
    beq     .gch
    cmpi.b  #SCR_SONG, d0
    beq     .gsg
    cmpi.b  #SCR_TABLE, d0
    beq.s   .gtbl
    cmpi.b  #SCR_OPTS, d0                  ; OPTIONS / FILES / PROJECT / WAVEFORM have bodies
    beq     .gopts
    cmpi.b  #SCR_FILES, d0
    beq     .gfiles
    cmpi.b  #SCR_PROJ, d0
    beq     .gproj
    cmpi.b  #SCR_WAVE, d0
    beq     .gwavescr
    cmpi.b  #SCR_LFO, d0                   ; FM LFO bank editor
    beq     .glfo
    cmpi.b  #SCR_ECHO, d0                  ; ECHO: settings fields
    beq     .gecho
    cmpi.b  #SCR_GROOVE, d0                ; GROOVE: selector + 16 tick values
    beq     .ggroove
    cmpi.b  #SCR_HELP, d0                  ; HELP: static button reference
    beq     .ghelp
    bhs     .gd                             ; other placeholder screens: header only
    lea     instrum, a1                   ; INSTR: dispatch by instrument type
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    tst.b   (i_type,a1,d0.w)
    bne.s   .gpsg
    bsr     render_fm                     ; FM = the FM editor
    bra     .gd
.gtbl:
    bsr     render_table
    bra     .gd
.gopts:
    bsr     render_opts
    bra     .gd
.gfiles:
    bsr     render_files
    bra     .gd
.gproj:
    bsr     render_proj
    bra     .gd
.gwavescr:
    bsr     render_wave
    bra     .gd
.glfo:
    bsr     render_lfo
    bra     .gd
.gecho:
    bsr     render_echo
    bra     .gd
.ggroove:
    bsr     render_groove
    bra     .gd
.ghelp:
    bsr     render_help
    bra     .gd
.gpsg:
    move.b  (i_type,a1,d0.w), d1          ; a1/d0 still = instrum / cur_instr*48
    cmpi.b  #5, d1
    beq     .gperc
    cmpi.b  #3, d1
    beq.s   .gtone
    cmpi.b  #4, d1
    beq.s   .gnoise
    cmpi.b  #1, d1
    bne.s   .gwave
    bsr     render_kit                    ; KIT
    bra     .gd
.gwave:
    bsr     render_wave_inst              ; WAVE instrument page
    bra     .gd
.gtone:
    bsr     render_tone
    bra     .gd
.gnoise:
    bsr     render_noise
    bra     .gd
.gperc:
    bsr     render_perc
    bra     .gd
.gch:
    bsr     render_chain
    bsr     render_track_playing
    bsr     render_chain_context_status
    bra     .gd
.gsg:
    bsr     render_song
    bsr     render_cont_hdr
    bsr     render_song_edit_status
    bsr     render_song_playing
    bra     .gd
.gph:
    bsr     render_phrase
    bsr     render_track_playing
.gd:
    bsr     hint_bar_draw                 ; bottom-row hint: INSTR fields + PHRASE/TABLE commands (no-op elsewhere)
    addq.w  #1, g_ticks                  ; internal frame clock (not displayed)
    tst.b   opt_sync                      ; sync activity counter at row0 col32 (OUT=sent, IN=received)
    beq.s   .nosyncind
    move.l  #$40400003, (a0)
    move.b  sync_cnt, d3                  ; OUT/PULSE: the counter we drive
    cmpi.b  #3, opt_sync
    beq.s   .syrd
    cmpi.b  #5, opt_sync
    bne.s   .syind
.syrd:
    move.b  sync_last, d3                  ; IN / IN24: the counter read from the wire
.syind:
    moveq   #0, d4
    bsr     draw_hex2
.nosyncind:
    move.l  #$40900003, (a0)             ; screen number (2 hex digits) at row1 col8
    cmpi.b  #SCR_ECHO, cur_screen          ; placeholder screens carry no number
    blo.s   .pnnum
    move.w  #' ', VDP_DATA
    move.w  #' ', VDP_DATA
    bra     .pntrack
.pnnum:
    moveq   #0, d0
    move.b  cur_screen, d1
    beq.s   .pnph
    cmpi.b  #SCR_CHAIN, d1
    beq.s   .pnch
    cmpi.b  #SCR_INSTR, d1
    beq.s   .pninst
    cmpi.b  #SCR_TABLE, d1
    beq.s   .pntb
    cmpi.b  #SCR_SONG, d1
    bne.s   .pn                              ; other placeholder screens -> 0
    move.b  song_page, d0                    ; SONG -> visible page number (00..0E)
    bra.s   .pn
.pninst:
    move.b  cur_instr, d0                 ; INSTR/FM -> instrument number
    bra.s   .pn
.pntb:
    move.b  cur_table, d0                 ; TABLE -> table number
    bra.s   .pn
.pnch:
    move.b  cur_chain, d0
    bra.s   .pn
.pnph:
    move.b  cur_phrase, d0
.pn:
    lea     hexd, a1
    move.w  d0, d1                        ; high nibble
    lsr.w   #4, d1
    andi.w  #$000F, d1
    move.b  (a1,d1.w), d1
    andi.w  #$00FF, d1
    move.w  d1, VDP_DATA
    andi.w  #$000F, d0                    ; low nibble
    move.b  (a1,d0.w), d0
    andi.w  #$00FF, d0
    move.w  d0, VDP_DATA
.pntrack:
    move.b  cur_screen, d0                ; current track name
    beq.s   .tnshow                        ; PHRASE
    cmpi.b  #SCR_CHAIN, d0
    beq.s   .tnshow                        ; CHAIN
    move.l  #$40980003, (a0)              ; other screens: blank it
    move.w  #' ', VDP_DATA
    move.w  #' ', VDP_DATA
    bra.s   .tndone
.tnshow:
    move.l  #$40980003, (a0)             ; track name at row1 col12
    moveq   #0, d0
    move.b  cur_chan, d0
    add.w   d0, d0
    lea     track_names, a1
    move.b  (a1,d0.w), d1
    andi.w  #$00FF, d1
    move.w  d1, VDP_DATA
    move.b  (1,a1,d0.w), d1
    andi.w  #$00FF, d1
    move.w  d1, VDP_DATA
.tndone:
    lea     str_stop, a1                 ; transport at row3 col36
    tst.b   playing
    beq.s   .ps
    lea     str_play, a1
    tst.b   sync_wait                      ; SYNC IN armed -> WAIT until the first external clock starts it
    beq.s   .ps
    lea     str_wait, a1
.ps:
    moveq   #3, d3
    moveq   #35, d4
    bsr     print_at
    ; sync-mode icon next to the transport (row3 col39): OUT ▶ / IN+IN24 ◀ / PULSE pulse / OFF blank
    moveq   #$20, d0                          ; OFF/MIDI -> space (blank)
    moveq   #0, d1
    move.b  opt_sync, d1
    cmpi.b  #1, d1
    bne.s   .si_p
    moveq   #$3E, d0                          ; OUT -> solid ▶ (sending)
    bra.s   .si_w
.si_p:
    cmpi.b  #2, d1
    bne.s   .si_i
    moveq   #$5C, d0                          ; PULSE -> clock-pulse glyph
    bra.s   .si_w
.si_i:
    cmpi.b  #3, d1                           ; IN -> ◀ (solid left, receiving)
    bne.s   .si_i24
    moveq   #$40, d0
    bra.s   .si_w
.si_i24:
    cmpi.b  #5, d1                           ; IN24 -> « (double-left chevron, 24-PPQN receive)
    bne.s   .si_w
    moveq   #$5E, d0
.si_w:
    move.l  #$41CE0003, VDP_CTRL            ; row 3, col 39 (just right of STOP/PLAY/WAIT)
    move.w  d0, VDP_DATA
    bsr     draw_map                      ; map at row5 col35
;    bsr     draw_meters                   ; DISABLED: ~50 cells/frame overruns VBlank on the SONG redraw (accurate VDP / hardware). Re-enable after an incremental rework (redraw a bar only on level change).
    bsr     amp_refresh                   ; smooth per-frame AMP bars (LFO screen + playing)
    bsr     render_midi_mon               ; MIDI monitor: live-refresh RX count/LAST every frame (not d7-gated)
    cmpi.b  #SCR_TABLE, cur_screen        ; animate the TABLE playhead each frame while playing
    bne.s   .ntblph
    tst.b   playing
    beq.s   .ntblph
    bsr     render_table_playhead
.ntblph:
    tst.b   env_ready                     ; push an envelope chunk every frame (budget OK)
    beq.s   .vbend
    cmpi.b  #SCR_INSTR, cur_screen
    bne.s   .vbend
    move.b  #0, env_ready
    bsr     env_upload
.vbend:
    movem.l (sp)+, d0-d7/a0-a6
    rte

; ---- power-up splash ----
SPLASH_TILEBASE equ $0100                 ; VRAM $2000 / $20
SPLASH_COL  equ (40-SPLASH_W)/2
SPLASH_ROW  equ 8

splash_tick:                              ; a0 = VDP_CTRL; incremental draw + countdown
    move.b  splash_row, d5                ; one logo row per frame (fits the VBlank, so no
    cmpi.b  #SPLASH_H, d5                  ; display blanking is needed)
    bhs.s   .text
    ext.w   d5
    bsr     draw_splash_row
    addq.b  #1, splash_row
    bra.s   .cd
.text:
    bne.s   .cd                           ; past the text frame -> nothing to draw
    bsr     draw_splash_text
    addq.b  #1, splash_row
.cd:
    bsr     pad_read
    btst    #7, d0                        ; Start -> skip the splash
    bne.s   .end
    subq.w  #1, splash_ctr
    bne     .ret                           ; splash cleanup is larger than short-branch reach
.end:
    moveq   #8, d2                        ; clear only the logo's right edge (rows 8-13,
.ce:                                       ; cols 34-39); clear_grid wipes cols 0-33 and
    moveq   #0, d0                          ; clear high word first (swap below needs it 0,
    move.w  d2, d0                          ; else garbage corrupts the VDP command's 2nd word)
    lsl.w   #6, d0                          ; clear_splash's full-plane write burst
    addi.w  #34, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  #0, VDP_DATA
    move.w  #0, VDP_DATA
    move.w  #0, VDP_DATA
    move.w  #0, VDP_DATA
    move.w  #0, VDP_DATA
    move.w  #0, VDP_DATA
    addq.w  #1, d2
    cmpi.w  #14, d2
    bne.s   .ce
    move.w  #0, g_ticks                   ; tick count starts when the UI loads
    move.b  #0, in_splash
    move.b  #1, need_clear                ; redraw the UI next frame
.ret:
    rts

draw_splash_row:                          ; a0 = VDP_CTRL; d5 = logo tile row to draw
    moveq   #0, d0                        ; clear high word (swap below needs it 0)
    move.w  d5, d0
    addi.w  #SPLASH_ROW, d0
    lsl.w   #6, d0                        ; * 64
    addi.w  #SPLASH_COL, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     splash_map, a2                ; a2 = splash_map + row*SPLASH_W
    move.w  d5, d1
    mulu.w  #SPLASH_W, d1
    adda.w  d1, a2
    moveq   #SPLASH_W-1, d6
.sc:
    moveq   #0, d1
    move.b  (a2)+, d1                     ; local tile index
    addi.w  #SPLASH_TILEBASE, d1
    move.w  d1, VDP_DATA
    dbra    d6, .sc
    rts

draw_splash_text:                         ; a0 = VDP_CTRL; inverted version strip + git stamp
    moveq   #SPLASH_ROW+SPLASH_H+1, d0    ; full-width inverse band at the version row
    lsl.w   #6, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #40-1, d6
.sb:
    move.w  #$80, VDP_DATA                 ; inverse space = solid band (text colour)
    dbra    d6, .sb
    moveq   #SPLASH_ROW+SPLASH_H+1, d0    ; version text inverted (chars + $60), at col 17
    lsl.w   #6, d0
    addi.w  #17, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     ver_str, a1
.vt:
    move.b  (a1)+, d1
    beq.s   .vd
    andi.w  #$00FF, d1
    addi.w  #$60, d1                        ; -> inverse tile (bg colour glyph on the band)
    move.w  d1, VDP_DATA
    bra.s   .vt
.vd:
    moveq   #SPLASH_ROW+SPLASH_H+2, d3     ; git stamp below, normal
    moveq   #16, d4
    lea     git_hash_str, a1
    bsr     print_at
    rts

clear_splash:                             ; a0 = VDP_CTRL; blank the visible plane
    moveq   #0, d2
.r:
    move.w  d2, d0
    lsl.w   #6, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  #40-1, d3
.c:
    move.w  #0, VDP_DATA
    dbra    d3, .c
    addq.w   #1, d2
    cmpi.w  #28, d2
    bne.s   .r
    rts

; screen map widget: the screens in map order with the current one highlighted
draw_map:                                 ; a0 = VDP_CTRL; 3x5 nav cross at rows 5-7, cols 35-39
    lea     scr_grid, a1
    lea     scr_letter, a2
    moveq   #0, d2                          ; cell index 0..14
.dm_loop:
    moveq   #0, d0
    move.b  (a1,d2.w), d0                  ; screen at this cell ($FF = empty)
    cmpi.b  #$FF, d0
    beq.s   .dm_next
    moveq   #0, d3                          ; vrow = idx/5, hcol = idx%5
    move.w  d2, d3
    divu.w  #5, d3
    move.l  d3, d4
    swap    d4
    andi.w  #$000F, d4                      ; hcol
    andi.w  #$000F, d3                      ; vrow
    addi.w  #5, d3                          ; row = 5 + vrow
    lsl.w   #6, d3
    addi.w  #34, d4                         ; col = 34 + hcol (cross sits one col in from the edge)
    add.w   d4, d3
    add.w   d3, d3
    swap    d3
    ori.l   #$40000003, d3
    move.l  d3, (a0)
    moveq   #0, d4
    move.b  (a2,d0.w), d4                  ; scr_letter[screen] (ASCII)
    cmp.b   cur_screen, d0
    bne.s   .dm_draw
    addi.w  #$60, d4                        ; highlight the current screen (inverse tile)
.dm_draw:
    move.w  d4, VDP_DATA
.dm_next:
    addq.w  #1, d2
    cmpi.w  #15, d2
    bne.s   .dm_loop
    rts

; ---- 10 channel activity meters down the right margin (rows 8-17, cols 35-39). a0 = VDP_CTRL.
; per channel: 2-char name + a gap + a 2-wide 8-level amp bar ($E9..$F0) from c_vol, gated by key/env state.
draw_meters:
    lea     ch_state, a1
    lea     track_names, a2
    moveq   #0, d2                          ; channel 0..9
.met_loop:
    moveq   #0, d0                          ; level = c_vol (0-15), gated by activity
    move.b  c_vol(a1), d0
    cmpi.b  #1, c_type(a1)                  ; FM gates on c_keyon, PSG on c_estate
    bne.s   .met_psg
    tst.b   c_keyon(a1)
    bra.s   .met_gate
.met_psg:
    tst.b   c_estate(a1)
.met_gate:
    bne.s   .met_lvl
    moveq   #0, d0                          ; idle channel -> empty bar
.met_lvl:
    lsr.w   #1, d0                          ; 0-15 -> 0-7
    cmpi.w  #7, d0
    bls.s   .met_addr
    moveq   #7, d0
.met_addr:
    addi.w  #$E9, d0                        ; amp-bar tile $E9..$F0
    move.w  d2, d3                          ; VDP addr for (row 8+ch, col 35)
    addi.w  #8, d3
    lsl.w   #6, d3                          ; row * 64 (plane-A stride)
    addi.w  #35, d3
    add.w   d3, d3
    swap    d3
    ori.l   #$40000003, d3
    move.l  d3, (a0)
    move.w  d2, d1                          ; name = track_names[ch*2..+1]
    add.w   d1, d1
    moveq   #0, d3
    move.b  (a2,d1.w), d3
    move.w  d3, VDP_DATA
    move.b  (1,a2,d1.w), d3
    move.w  d3, VDP_DATA
    move.w  #' ', VDP_DATA                  ; gap (col 37)
    move.w  d0, VDP_DATA                    ; 2-wide bar (cols 38-39)
    move.w  d0, VDP_DATA
    lea     CHSIZE(a1), a1
    addq.w  #1, d2
    cmpi.w  #10, d2
    bne.s   .met_loop
    rts

; a1 -> {header_str, name_str} pair for the current screen
screen_ptr:
    lea     scr_tabs, a1
    moveq   #0, d0
    move.b  cur_screen, d0
    lsl.w   #3, d0                          ; 2 longs (8 bytes) per entry
    adda.w  d0, a1
    rts

; ============================================================
; input
; ============================================================
input_tick:
    bsr     pad_read
    ; Asymmetric debounce: accept a PRESS immediately (a fast audition tap held <2 frames
    ; must still register), but confirm a RELEASE over two frames. A release-bounce (a lone
    ; high as the contact opens) lands inside that confirm window and only holds key_stab
    ; high, so it can't fabricate a low->high press edge -> no phantom second note.
    ;   key_stab = raw | (key_stab & (raw | key_raw))
    move.b  key_raw, d1                  ; last frame's raw read
    move.b  d0, key_raw                  ; stash this raw read for next frame
    move.b  d0, d2
    or.b    d1, d2                       ; d2 = raw | key_raw  (high now or last frame)
    move.b  key_stab, d3
    and.b   d2, d3                       ; hold a bit high unless it's been low two frames
    or.b    d0, d3                       ; ...but a high raw sets it now (press = immediate)
    move.b  d3, key_stab
    move.b  d3, d0                        ; feed the rest of input off the debounced state
    move.b  d0, d3
    move.b  key_prev, d4                  ; old stable state
    move.b  d4, d6
    move.b  d3, key_prev
    move.b  d3, d0
    not.b   d0
    and.b   d0, d6                       ; release edges
    not.b   d4
    and.b   d3, d4                       ; press edges
    bsr     c_tap_track                  ; clean C,C is paste; chords/navigation never count
    bsr     pad6_tick                    ; X/Y/Z mixer controls are independent of 3-button gestures
    btst    #7, d4                        ; Start -> toggle transport
    beq.s   .nstart
    cmpi.b  #SCR_SONG, cur_screen          ; provisional SONG structural edits use held modifiers
    bne.s   .start_transport
    btst    #4, d3                         ; hold A + tap Start -> close selected/current empty gap
    beq.s   .start_insert
    tst.b   playing                        ; structural moves are foreground/atomic and therefore stopped-only
    bne.s   .start_edit_playing
    move.b  #1, song_edit_pending
    rts
.start_insert:
    btst    #6, d3                         ; hold C + tap Start -> insert SONG clipboard
    beq.s   .start_transport
    tst.b   playing
    bne.s   .start_edit_playing
    move.b  #2, song_edit_pending
    rts
.start_edit_playing:
    moveq   #SONG_EDIT_STOP_FIRST, d0
    bsr     song_edit_status_set
    rts
.start_transport:
    bsr     start_button
    move.b  #1, vdirty
    rts                                    ; transport reset clobbers button scratch registers: do not redispatch them
.nstart:
    bsr     dpad_fire                     ; d5 = d-pad bits to act (once)
    move.b  d1, d5
    move.b  d4, d0                        ; any edge or d-pad action -> redraw grid
    or.b    d5, d0
    beq.s   .ndirty
    move.b  #1, vdirty
.ndirty:
    tst.b   sel_active                    ; block-select mode is modal: D-pad extends, B/A/C act
    beq     .nblk
    btst    #6, d4                        ; C tap -> cancel
    beq.s   .blk_nc
    move.b  #0, sel_active
    move.b  #1, vdirty
    rts
.blk_nc:
    btst    #5, d4                        ; B tap -> copy the block, exit
    beq.s   .blk_na
    bsr     block_copy
    move.b  #0, sel_active
    move.b  #1, vdirty
    rts
.blk_na:
    btst    #4, d4                        ; A tap -> cut (copy + clear), exit
    beq.s   .blk_nd
    bsr     block_copy
    bsr     block_clear
    move.b  #0, sel_active
    move.b  #1, vdirty
    rts
.blk_nd:
    tst.b   d5                            ; D-pad -> move the cursor (extend the box)
    beq     .done
    move.b  d5, d2
    bsr     move_cursor
    move.b  #1, vdirty
    rts
.nblk:
    btst    #6, d4                        ; A held + C tap on SONG -> toggle this track's CONT carry flag
    beq.s   .ncont
    btst    #4, d3
    beq.s   .ncont
    cmpi.b  #SCR_SONG, cur_screen
    bne.s   .ncont
    bsr     cont_toggle_track
    rts
.ncont:
    btst    #5, d4                        ; B tap (edge)
    beq.s   .ni
    btst    #4, d3                        ; A held + B tap -> enter block-select (anchor at cursor)
    beq.s   .nben
    cmpi.b  #3, cur_screen               ; grid screens only: PHRASE/CHAIN/SONG (0-2)
    bhs.s   .nben
    move.b  cur_row, sel_row0
    move.b  cur_col, sel_col0
    move.b  #1, sel_active
    move.b  #1, vdirty
    rts
.nben:
    btst    #6, d3                        ; C held + B tap -> context playback (FILES: open/close the action menu)
    beq.s   .doins
    cmpi.b  #SCR_FILES, cur_screen
    beq     files_menu_toggle
    bsr     play_context
    rts
.doins:
    bsr     do_insert                     ; B tap alone -> insert/audition
.ni:
    btst    #5, d3                        ; B held -> edit modifier
    bne     .bheld
    btst    #6, d3                        ; else C held -> project modifier
    bne     .cheld
    btst    #4, d3                        ; else A held -> channel switch
    bne     .aheld
    cmpi.b  #SCR_HELP, cur_screen          ; HELP is read-only: plain d-pad turns the page
    beq     .helpcur
    cmpi.b  #SCR_WAVE, cur_screen          ; WAVE: plain Left/Right moves the step cursor
    beq.s   .wavecur
    tst.b   d5                            ; neither: d-pad moves cursor
    beq     .done
    move.b  d5, d2
    bsr     move_cursor
    rts
.wavecur:
    btst    #2, d5                          ; Left -> step--
    beq.s   .wvcr
    tst.b   cur_wstep
    beq.s   .wvcr
    subq.b  #1, cur_wstep
    move.b  #1, vdirty
.wvcr:
    btst    #3, d5                          ; Right -> step++
    beq.s   .wvcdone
    cmpi.b  #31, cur_wstep
    bhs.s   .wvcdone
    addq.b  #1, cur_wstep
    move.b  #1, vdirty
.wvcdone:
    rts
.helpcur:                                 ; HELP: d-pad turns pages (Right/Down = next, Left/Up = prev, wrap)
    tst.b   d5
    beq     .done
    moveq   #0, d0
    move.b  help_page, d0
    move.b  d5, d1
    andi.b  #%00001010, d1                  ; Down(bit1) or Right(bit3) -> next page
    beq.s   .hc_prev
    addq.b  #1, d0
    cmpi.b  #HELP_PAGES, d0
    blo.s   .hc_set
    moveq   #0, d0                          ; wrap past the last page -> page 0
    bra.s   .hc_set
.hc_prev:
    tst.b   d0                              ; Up(bit0) or Left(bit2) -> prev page
    bne.s   .hc_dec
    moveq   #HELP_PAGES-1, d0               ; wrap below page 0 -> last page
    bra.s   .hc_set
.hc_dec:
    subq.b  #1, d0
.hc_set:
    move.b  d0, help_page
    move.b  #1, need_clear                  ; page content differs -> clear + redraw
    move.b  #1, vdirty
    rts
.bheld:
    cmpi.b  #SCR_WAVE, cur_screen          ; WAVE: own pen/draw/preset gestures
    bne.s   .nwb
    jmp     wave_bheld
.nwb:
    cmpi.b  #SCR_FILES, cur_screen         ; FILES: B + d-pad edits the current slot's name (list mode only)
    bne.s   .nwf
    tst.b   files_menu
    bne     .done
    tst.b   d5
    beq     .done
    move.b  d5, d2
    bsr     files_name_edit
    rts
.nwf:
    btst    #6, d4                        ; B + C tap -> cut (clear cell)
    beq.s   .nbc
    bsr     do_cut
.nbc:
    btst    #4, d4                        ; B + A tap -> copy field to the clipboard
    beq.s   .nba
    bsr     get_field_addr
    bsr     clip_save
.nba:
    tst.b   d5                            ; B + d-pad -> edit value
    beq     .done
    move.b  d5, d2
    bsr     edit_value
    cmpi.b  #SCR_INSTR, cur_screen        ; INSTR edit -> re-apply patch (heard next note)
    bne.s   .ne
.reapply:
    tst.b   cur_row                        ; row 0 = INST# + LIBRARY-slot selectors: selecting an instrument or
    beq.s   .ne                            ;   browsing slots must NOT re-patch the live F1 voice (only LOAD/edits do)
    bsr     invalidate_cur_instr_patches   ; edited content no longer matches any channel carrying this slot
    lea     instrum, a1                    ; only FM instruments re-push the YM patch
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    tst.b   (i_type,a1,d0.w)
    bne.s   .ne                            ; TONE/NOISE/KIT/WAVE: no FM patch
    bsr     ym_setup
    cmpi.b  #NVOICE+2, cur_row            ; only an operator edit changes an envelope
    blo.s   .ne
    move.b  #1, env_dirty
.ne:
    rts
.cheld:                                   ; C = 2D map navigation
    btst    #0, d5                         ; C+Up -> up a column on the map
    beq.s   .ncu
    bsr     grid_up
.ncu:
    btst    #1, d5                         ; C+Down -> down a column
    beq.s   .ncd
    bsr     grid_down
.ncd:
    cmpi.b  #SCR_WAVE, cur_screen          ; WAVE: C+Left/Right select the wave 0-15 (the map
    bne.s   .ncdmap                         ; blocks horizontal nav anyway), not screen nav
    btst    #2, d5                          ; C+Left -> wave--
    beq.s   .wvr
    move.b  cur_wave, d0
    beq.s   .wvr
    subq.b  #1, d0
    move.b  d0, cur_wave
    move.b  #1, vdirty
.wvr:
    btst    #3, d5                          ; C+Right -> wave++
    beq.s   .done
    move.b  cur_wave, d0
    cmpi.b  #15, d0
    bhs.s   .done
    addq.b  #1, d0
    move.b  d0, cur_wave
    move.b  #1, vdirty
    bra     .done
.ncdmap:
    btst    #2, d5                         ; C+Left
    beq.s   .ncl
    cmpi.b  #SCR_ECHO, cur_screen          ; main row drills/steps; satellites just step
    bhs.s   .clsat
    bsr     screen_left
    bra.s   .ncl
.clsat:
    bsr     grid_left
.ncl:
    btst    #3, d5                         ; C+Right
    beq.s   .nsr
    cmpi.b  #SCR_ECHO, cur_screen
    bhs.s   .crsat
    bsr     screen_right
    bra.s   .nsr
.crsat:
    bsr     grid_right
.nsr:
    bsr     clamp_col
.done:
    rts

.aheld:                                   ; A + Left/Right -> switch channel (CHAIN/PHRASE);
    move.b  cur_screen, d0                 ;   A + Up/Down -> page SONG, or flip phrase|chain on PHRASE|CHAIN
    cmpi.b  #SCR_SONG, d0
    beq.s   .apage
    cmpi.b  #SCR_CHAIN, d0
    beq.s   .ado
    cmpi.b  #SCR_PHRASE, d0
    beq.s   .ado
    rts
.apage:
    btst    #0, d5                          ; A+Up -> previous page
    beq.s   .apg_d
    tst.b   song_page
    beq.s   .apg_d
    subq.b  #1, song_page
    move.b  #1, vdirty
.apg_d:
    btst    #1, d5                          ; A+Down -> next page
    beq.s   .apg_done
    cmpi.b  #14, song_page
    bhs.s   .apg_done
    addq.b  #1, song_page
    move.b  #1, vdirty
.apg_done:
    rts
.ado:
    cmpi.b  #SCR_PHRASE, cur_screen        ; A+Up/Down -> flip cur_phrase (PHRASE) / cur_chain (CHAIN)
    bne.s   .ado_chn
    lea     cur_phrase, a1
    move.w  #NPHRASE_ED, d1
    bra.s   .ado_ud
.ado_chn:
    lea     cur_chain, a1
    move.w  #NCHAIN_ED, d1
.ado_ud:
    btst    #0, d5                          ; A+Up -> previous (clamp at 0)
    beq.s   .ado_dn
    tst.b   (a1)
    beq.s   .ado_dn
    subq.b  #1, (a1)
    move.b  #1, need_clear
.ado_dn:
    btst    #1, d5                          ; A+Down -> next (clamp at the pool top)
    beq.s   .ado_lr
    moveq   #0, d0
    move.b  (a1), d0
    cmp.w   d1, d0
    bhs.s   .ado_lr
    addq.b  #1, (a1)
    move.b  #1, need_clear
.ado_lr:
    btst    #2, d5                         ; A+Left -> previous channel
    beq.s   .arl
    move.b  cur_chan, d0
    beq.s   .arl
    subq.b  #1, d0
    move.b  d0, cur_chan
    bsr     load_chan
.arl:
    btst    #3, d5                         ; A+Right -> next channel
    beq.s   .adone
    move.b  cur_chan, d0
    cmpi.b  #NCH-1, d0
    beq.s   .adone
    addq.b  #1, d0
    move.b  d0, cur_chan
    bsr     load_chan
.adone:
    rts

; Track C as a release-completed gesture. A clean tap means C was pressed and released
; without A/B/Start/D-pad or block-select being active at any point. This prevents the
; existing C chords (cut, context play, CONT, menu, block cancel) from becoming paste taps.
c_tap_track:                              ; d3=held state, d4=press edges, d6=release edges
    movem.l d0-d2/a1, -(sp)
    btst    #6, d4
    beq.s   .ctt_held
    move.b  #1, ctap_active
    clr.b   ctap_dirty
.ctt_held:
    tst.b   ctap_active
    beq.s   .ctt_done
    move.b  d3, d0
    andi.b  #$BF, d0                       ; every control except C contaminates this tap
    bne.s   .ctt_dirty
    tst.b   sel_active                    ; C cancelling a selection is not a paste tap
    beq.s   .ctt_release
.ctt_dirty:
    move.b  #1, ctap_dirty
.ctt_release:
    btst    #6, d6
    beq.s   .ctt_done
    tst.b   ctap_dirty
    bne.s   .ctt_clear
    bsr     c_tap_complete
.ctt_clear:
    clr.b   ctap_active
.ctt_done:
    movem.l (sp)+, d0-d2/a1
    rts

c_tap_complete:                           ; paste on the second clean C tap of the same grid field
    move.b  clip_screen, d0
    cmpi.b  #$FF, d0
    beq.s   .ctc_done
    cmp.b   cur_screen, d0
    bne.s   .ctc_done
    cmpi.b  #3, d0                         ; PHRASE/CHAIN/SONG or TABLE only
    blo.s   .ctc_grid
    cmpi.b  #SCR_TABLE, d0
    bne.s   .ctc_done
.ctc_grid:
    bsr     get_field_addr
    move.l  a1, d0
    cmp.l   ctap_addr, d0
    bne.s   .ctc_record
    move.w  g_ticks, d1
    sub.w   ctap_frame, d1
    cmpi.w  #DBLTAP_FRAMES, d1
    bhi.s   .ctc_record
    bsr     block_paste
    clr.l   ctap_addr                      ; require a fresh pair after a successful paste
    move.b  #1, vdirty
    rts
.ctc_record:
    move.l  d0, ctap_addr
    move.w  g_ticks, ctap_frame
.ctc_done:
    rts

; cur_chain/cur_phrase <- the chain/phrase channel cur_chan plays at cur_songrow
load_chan:
    lea     song, a1
    moveq   #0, d0
    move.b  cur_songrow, d0
    mulu.w  #NCH, d0                        ; songrow * NCH
    moveq   #0, d1
    move.b  cur_chan, d1
    add.w   d1, d0
    move.b  (a1,d0.w), d0                  ; chain# at song[songrow][chan]
    move.b  #1, need_clear
    cmpi.b  #$FF, d0
    beq.s   .lc_done                       ; empty cell -> keep current chain
    move.b  d0, cur_chain
    lea     chains, a1                     ; cur_phrase <- chain step 0 phrase#
    moveq   #0, d1
    move.b  cur_chain, d1
    lsl.w   #5, d1
    adda.w  d1, a1
    move.b  (a1), d1
    cmpi.b  #$FF, d1
    beq.s   .lc_done
    move.b  d1, cur_phrase
.lc_done:
    rts

; 2D grid move: step in one direction on scr_grid, skipping empty cells, wrapping.
; entry deltas set the axis; preserves d5 (caller's d-pad bits).
grid_up:
    moveq   #-1, d1
    moveq   #0, d2
    bra.s   grid_nav
grid_down:
    moveq   #1, d1
    moveq   #0, d2
    bra.s   grid_nav
grid_left:
    moveq   #0, d1
    moveq   #-1, d2
    bra.s   grid_nav
grid_right:
    moveq   #0, d1
    moveq   #1, d2
grid_nav:                                 ; d1 = vrow delta, d2 = hcol delta
    moveq   #0, d0
    move.b  cur_screen, d0
    lea     scr_vrow, a1
    moveq   #0, d3
    move.b  (a1,d0.w), d3                  ; current vrow (0-2)
    lea     scr_hcol, a1
    moveq   #0, d4
    move.b  (a1,d0.w), d4                  ; current hcol (0-4)
    moveq   #6, d7                         ; step bound (safety)
.gn_step:
    add.w   d1, d3                         ; step vrow -- NO vertical wrap (WAVE top and LFO bottom must not meet)
    bmi     .gn_ret
    cmpi.w  #2, d3
    bgt     .gn_ret
.gn_v2:
    add.w   d2, d4                         ; step hcol, wrap [0,4]
    bge.s   .gn_h1
    moveq   #4, d4
.gn_h1:
    cmpi.w  #4, d4
    ble.s   .gn_h2
    moveq   #0, d4
.gn_h2:
    move.w  d3, d6                         ; cell = scr_grid[vrow*5 + hcol]
    mulu.w  #5, d6
    add.w   d4, d6
    lea     scr_grid, a1
    move.b  (a1,d6.w), d0
    cmpi.b  #$FF, d0
    beq     .gn_ret                        ; empty cell (a gap) -> no move; don't hop to the next screen
    cmp.b   cur_screen, d0
    beq     .gn_ret                        ; wrapped back to self -> no move
    tst.w   d2                             ; HELP is reachable ONLY vertically (UP from / DOWN to TABLE)
    beq.s   .gn_okhelp
    cmpi.b  #SCR_HELP, d0
    beq     .gn_ret                        ; block a horizontal hop INTO help (WAVE-R / OPTS-L)
    cmpi.b  #SCR_HELP, cur_screen
    beq     .gn_ret                        ; block a horizontal hop OUT of help
.gn_okhelp:
    moveq   #0, d1                          ; target cursor row (0 = top of the new screen)
    cmpi.b  #SCR_LFO, cur_screen           ; LFO -> INSTR on an FM instrument: land on OP1 MUL
    bne.s   .gn_notlfo
    cmpi.b  #SCR_INSTR, d0
    bne.s   .gn_notlfo
    lea     instrum, a1
    moveq   #0, d2
    move.b  cur_instr, d2
    mulu.w  #INSTR_SIZE, d2
    tst.b   (i_type,a1,d2.w)
    bne.s   .gn_notlfo
    moveq   #NVOICE+2, d1                   ; first operator row
.gn_notlfo:
    cmpi.b  #SCR_PHRASE, cur_screen        ; PHRASE -> INSTR: land on the instrument under the cursor row
    bne.s   .gn_set
    cmpi.b  #SCR_INSTR, d0
    bne.s   .gn_set
    movem.l d0/d1, -(sp)
    bsr     cur_phrase_addr                ; a1 = current phrase base
    moveq   #0, d1
    move.b  cur_row, d1
    lsl.w   #2, d1                          ; row * 4 (note,instr,cmd,prm)
    addq.w  #1, d1                          ; +1 = the instr byte
    move.b  (a1,d1.w), d1                  ; clamp a stale out-of-range instrument (>31) to a valid slot
    andi.w  #$FF, d1
    cmpi.b  #NINSTR, d1
    blo.s   .gn_i1
    moveq   #NINSTR-1, d1
.gn_i1:
    move.b  d1, cur_instr
    movem.l (sp)+, d0/d1
.gn_set:
    move.b  d0, cur_screen
    move.b  #1, need_clear
    move.b  d1, cur_row
    move.b  #0, cur_col
    rts
.gn_skip:
    dbra    d7, .gn_step
.gn_ret:
    rts

; --- screen map navigation (positions: 0 SONG, 1 CHAIN, 2 PHRASE, 3 INSTR) ---
screen_left:
    moveq   #0, d0
    move.b  cur_screen, d0
    lea     scr_pos, a1
    move.b  (a1,d0.w), d0                  ; current map position
    bne.s   .l_step
    rts                                    ; leftmost -> stay put (map no longer wraps)
.l_step:
    subq.b  #1, d0
    lea     scr_order, a1
    move.b  (a1,d0.w), cur_screen
    move.b  #1, need_clear
    moveq   #0, d1                          ; restore the parent screen's cursor (where we
    move.b  cur_screen, d1                  ;   drilled down from) instead of jumping to 0,0
    lea     scr_row, a1
    move.b  (a1,d1.w), cur_row
    lea     scr_col, a1
    move.b  (a1,d1.w), cur_col
.l_done:
    rts

screen_right:
    moveq   #0, d0
    move.b  cur_screen, d0
    lea     scr_pos, a1
    move.b  (a1,d0.w), d0
    cmpi.b  #SCR_MAXPOS, d0
    bhs.s   .r_done                        ; rightmost -> stay put (map no longer wraps)
    bsr     drill_down                     ; load the item under the cursor
    moveq   #0, d1                          ; remember this screen's cursor so screen_left
    move.b  cur_screen, d1                  ;   can bring us back to exactly this cell
    lea     scr_row, a1
    move.b  cur_row, (a1,d1.w)
    lea     scr_col, a1
    move.b  cur_col, (a1,d1.w)
    moveq   #0, d0
    move.b  cur_screen, d0
    lea     scr_pos, a1
    move.b  (a1,d0.w), d0
    addq.b  #1, d0
    lea     scr_order, a1
    move.b  (a1,d0.w), cur_screen
    move.b  #1, need_clear
    move.b  #0, cur_row                    ; descending resets cursor to top
    move.b  #0, cur_col
.r_done:
    rts
.r_wrap:
    move.b  #SCR_SONG, cur_screen          ; rightmost -> back to the top of the map
    move.b  #1, need_clear
    move.b  #0, cur_row
    move.b  #0, cur_col
    rts

drill_down:                               ; set the next screen's target from the cursor cell
    move.b  cur_screen, d0
    cmpi.b  #SCR_SONG, d0
    bne.s   .d1
    move.b  cur_col, cur_chan              ; SONG: establish the editing context
    bsr     song_cursor_row                ; retain the absolute row for later track switches
    move.b  d0, cur_songrow
    bsr     get_field_addr                 ; SONG cell -> chain
    move.b  (a1), d1
    cmpi.b  #$FF, d1
    beq     .d_done
    move.b  d1, cur_chain
    rts
.d1:
    cmpi.b  #SCR_CHAIN, d0
    bne.s   .d2
    lea     chains, a1                     ; CHAIN step PH -> phrase
    moveq   #0, d1
    move.b  cur_chain, d1
    lsl.w   #5, d1
    adda.w  d1, a1
    moveq   #0, d1
    move.b  cur_row, d1
    add.w   d1, d1
    move.b  (a1,d1.w), d1
    cmpi.b  #$FF, d1
    beq     .d_done
    move.b  d1, cur_phrase
    rts
.d2:
    cmpi.b  #SCR_PHRASE, d0
    bne.s   .d3
    bsr     cur_phrase_addr                ; PHRASE row's instrument (offset 1)
    moveq   #0, d1
    move.b  cur_row, d1
    lsl.w   #2, d1
    addq.w  #1, d1
    move.b  (a1,d1.w), d1                  ; clamp a stale out-of-range instrument (>31) to a valid slot
    andi.w  #$FF, d1
    cmpi.b  #NINSTR, d1
    blo.s   .gn_i2
    moveq   #NINSTR-1, d1
.gn_i2:
    move.b  d1, cur_instr
    rts
.d3:
    cmpi.b  #SCR_INSTR, d0                 ; INSTR -> TABLE: cur_table = the instrument's TBL
    bne.s   .d_done
    lea     instrum, a1
    moveq   #0, d1
    move.b  cur_instr, d1
    mulu.w  #INSTR_SIZE, d1
    move.b  (i_tbl,a1,d1.w), d1
    cmpi.b  #NTABLE, d1
    bhs.s   .d_done                        ; $FF/out of range -> keep cur_table
    move.b  d1, cur_table
.d_done:
    rts

dpad_fire:
    move.b  d3, d0
    andi.b  #$0F, d0
    move.b  dpad_prev, d1
    move.b  d0, dpad_prev
    not.b   d1
    and.b   d0, d1
    beq.s   .held
    move.b  #16, key_rpt
    rts
.held:
    tst.b   d0
    beq.s   .none
    subq.b  #1, key_rpt
    bne.s   .none
    move.b  #4, key_rpt
    move.b  d0, d1
    rts
.none:
    moveq   #0, d1
    rts

files_nav:                                 ; FILES: list mode = slots 0..count; sub-menu mode = six actions
    tst.b   files_menu
    beq.s   .fn_list
    btst    #0, d2                            ; sub-menu: Up = previous action
    beq.s   .fn_mdn
    tst.b   menu_row
    beq.s   .fn_x
    subq.b  #1, menu_row
    rts
.fn_mdn:
    btst    #1, d2                            ; sub-menu: Down = next action (0-5, last = CANCEL)
    beq.s   .fn_x
    cmpi.b  #5, menu_row
    bhs.s   .fn_x
    addq.b  #1, menu_row
    rts
.fn_list:
    bsr     row_max                          ; d1 = max cur_row (= the (empty) slot index)
    moveq   #0, d0
    move.b  cur_row, d0
    cmp.b   d1, d0                            ; clamp a stale cur_row (count may have shrunk)
    bls.s   .fn_ok
    move.b  d1, d0
    move.b  d1, cur_row
.fn_ok:
    btst    #0, d2                            ; Up: previous slot, stop at the top
    beq.s   .fn_dn
    tst.b   d0
    beq.s   .fn_x
    subq.b  #1, cur_row
    rts
.fn_dn:
    btst    #1, d2                            ; Down: next slot, stop at the (empty) row
    beq.s   .fn_x
    cmp.b   d1, d0
    bhs.s   .fn_x
    addq.b  #1, cur_row
.fn_x:
    rts
move_cursor:                              ; d-pad moves the cursor; edges WRAP (all screens)
    move.b  d2, d0
    andi.b  #$0F, d0                         ; any d-pad press disarms a pending PROJECT confirm
    beq.s   .mc_ndis
    clr.b   proj_armed
.mc_ndis:
    cmpi.b  #SCR_FILES, cur_screen          ; FILES: single-column nav (actions then songs)
    beq     files_nav
    cmpi.b  #SCR_INSTR, cur_screen          ; INSTR FM editor: the 2D grid is FM-only
    bne     .mc_move
    moveq   #0, d0                          ; non-FM (TONE/NOISE/KIT/WAVE/PERC) -> plain linear nav
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a1
    tst.b   (a1,d0.w)                       ; i_type (offset 0): 0 = FM, else generic up/down
    bne     .mc_move
    cmpi.b  #1, cur_row
    beq     .mc_bank                         ; row 1 = bank panel
    cmpi.b  #2, cur_row
    blo     .mc_move                         ; row 0 (INST) -> generic
    cmpi.b  #13, cur_row
    blo.s   .vg_grid                         ; rows 2-12 = voice grid
    bne     .mc_move                         ; rows 14+ = OP grid -> generic
    btst    #0, d2                           ; row 13 (first OP row), Up -> FMS (skip SWEEP)
    beq     .mc_move
    move.b  #11, cur_row
    move.b  #0, cur_col
    rts
.vg_grid:
    cmpi.b  #NVOICE+1, cur_row             ; FSWP/GROUP share logical row 12; GROUP is drawn above FSWP
    bne     .vg_normal
    tst.b   cur_col
    bne.s   .vg_group
    btst    #0, d2                          ; FSWP + Up -> GROUP
    beq.s   .vg_fswp_down
    move.b  #1, cur_col
    rts
.vg_fswp_down:
    btst    #1, d2                          ; FSWP + Down -> TSP
    beq.s   .vg_fswp_left
    move.b  #5, cur_row
    clr.b   cur_col
    rts
.vg_fswp_left:
    btst    #2, d2                          ; FSWP + Left -> VOL
    beq     .vg_x                           ; Right edge stays on FSWP
    move.b  #3, cur_row
    clr.b   cur_col
    rts
.vg_group:
    btst    #0, d2                          ; GROUP + Up -> ROM LOAD
    beq.s   .vg_group_down
    move.b  #1, cur_row
    move.b  #5, cur_col
    rts
.vg_group_down:
    btst    #1, d2                          ; GROUP + Down -> FSWP
    beq.s   .vg_group_left
    clr.b   cur_col
    rts
.vg_group_left:
    btst    #2, d2                          ; GROUP + Left -> HLD
    beq     .vg_x                           ; Right edge stays on GROUP
    move.b  #2, cur_row
    clr.b   cur_col
    rts
.vg_normal:
    move.b  cur_row, d0                      ; source row (for the bank-column choice)
    moveq   #0, d1
    move.b  cur_row, d1
    subq.w  #2, d1
    lsl.w   #2, d1
    lea     nav_instr, a1
    adda.w  d1, a1                           ; a1 -> [Up,Down,Left,Right]
    btst    #0, d2
    beq.s   .vg_d
    move.b  (a1), cur_row
    bra.s   .vg_col
.vg_d:
    btst    #1, d2
    beq.s   .vg_l
    move.b  (1,a1), cur_row
    bra.s   .vg_col
.vg_l:
    btst    #2, d2
    beq.s   .vg_r
    move.b  (2,a1), cur_row
    bra.s   .vg_col
.vg_r:
    btst    #3, d2
    beq.s   .vg_x
    move.b  (3,a1), cur_row
.vg_col:
    cmpi.b  #1, cur_row                      ; landed on the bank? pick the column by source
    bne.s   .vg_c0
    cmpi.b  #12, d0                          ; from SWEEP -> ROM LOAD (5); else (HLD) -> TYPE (0, straight up)
    beq.s   .vg_crom
    move.b  #0, cur_col
    rts
.vg_crom:
    move.b  #5, cur_col
    rts
.vg_c0:
    cmpi.b  #NVOICE+1, cur_row              ; HLD + Right lands on GROUP; other routes land on FSWP
    bne.s   .vg_c00
    cmpi.b  #2, d0
    bne.s   .vg_c00
    move.b  #1, cur_col
    rts
.vg_c00:
    move.b  #0, cur_col
.vg_x:
    rts
.mc_bank:
    move.b  cur_col, d0
    btst    #1, d2                           ; Down
    beq.s   .mb_up
    cmpi.b  #1, d0
    blo     .mc_move                         ; col 0 (TYPE) -> generic down (HLD)
    cmpi.b  #4, d0
    bhs.s   .mb_drom
    cmpi.b  #1, d0                            ; SRAM slot (1) -> ROM slot (4); SRAM LOAD/SAVE (2/3) -> ROM LOAD (5)
    bne.s   .mb_dld
    move.b  #4, cur_col
    rts
.mb_dld:
    move.b  #5, cur_col
    rts
.mb_drom:                                    ; ROM half (cols 4-5) down -> GROUP, above FSWP
    move.b  #12, cur_row
    move.b  #1, cur_col
    rts
.mb_up:
    btst    #0, d2                           ; Up
    beq.s   .mb_lr
    cmpi.b  #4, d0
    blo     .mc_move                         ; SRAM half up -> generic (INST row)
    bne.s   .mb_uld                           ; ROM slot (4) -> SRAM slot (1); ROM LOAD (5) -> SRAM LOAD (2)
    move.b  #1, cur_col
    rts
.mb_uld:
    move.b  #2, cur_col
    rts
.mb_lr:
    btst    #2, d2                           ; Left: ROM slot (4) -> TYPE (0); else generic
    beq     .mc_move
    cmpi.b  #4, d0
    bne     .mc_move
    move.b  #0, cur_col
    rts
.mc_move:
    bsr     row_max                       ; d1 = highest row for this screen/type
    btst    #0, d2                         ; Up
    beq.s   .nu
    move.b  cur_row, d0
    subq.b  #1, d0
    bpl.s   .nuw
    cmpi.b  #SCR_SONG, cur_screen          ; off the top: SONG pages up, others wrap
    bne.s   .nu_wrap
    tst.b   sel_active                      ; SONG block selections are page-local: their anchor is
    bne.s   .nu_selstop                     ; an on-screen row, so never cross a page while extending
    move.b  song_page, d3
    subq.b  #1, d3
    bpl.s   .nu_pgok
    moveq   #14, d3                          ; wrap to the last page
.nu_pgok:
    move.b  d3, song_page
    bra.s   .nu_wrap
.nu_selstop:
    moveq   #0, d0                          ; hold at the first row of this page
    bra.s   .nuw
.nu_wrap:
    move.b  d1, d0                          ; -> bottom row of the (now-previous) page
.nuw:
    move.b  d0, cur_row
.nu:
    btst    #1, d2                          ; Down
    beq.s   .nd
    move.b  cur_row, d0
    addq.b  #1, d0
    cmp.b   d1, d0
    bls.s   .ndw
    cmpi.b  #SCR_SONG, cur_screen          ; off the bottom: SONG pages down, others wrap
    bne.s   .nd_wrap
    tst.b   sel_active                      ; page-local SONG block selection: hold at row 15
    bne.s   .nd_selstop
    move.b  song_page, d3
    addq.b  #1, d3
    cmpi.b  #15, d3
    blo.s   .nd_pgok
    moveq   #0, d3                          ; wrap to the first page
.nd_pgok:
    move.b  d3, song_page
    bra.s   .nd_wrap
.nd_selstop:
    move.b  d1, d0
    bra.s   .ndw
.nd_wrap:
    moveq   #0, d0                          ; -> top row of the (now-next) page
.ndw:
    move.b  d0, cur_row
.nd:
    bsr     col_max                       ; d1 = max col for the (now current) row
    btst    #2, d2                          ; Left
    beq.s   .nl
    move.b  cur_col, d0
    subq.b  #1, d0
    bpl.s   .nlw
    move.b  d1, d0                          ; off the left -> rightmost
.nlw:
    move.b  d0, cur_col
.nl:
    btst    #3, d2                          ; Right
    beq.s   .nr
    move.b  cur_col, d0
    addq.b   #1, d0
    cmp.b   d1, d0
    bls.s   .nrw
    moveq   #0, d0                          ; off the right -> leftmost
.nrw:
    move.b  d0, cur_col
.nr:
    move.b  cur_col, d0                    ; a row change may have shrunk the col range
    cmp.b   d1, d0
    bls.s   .mcdone
    move.b  d1, cur_col
.mcdone:
    rts

row_max:                                  ; -> d1 = highest row index for cur_screen/type
    move.b  cur_screen, d0
    cmpi.b  #SCR_OPTS, d0
    beq.s   .rmopts
    cmpi.b  #SCR_FILES, d0
    beq.s   .rmfiles
    cmpi.b  #SCR_PROJ, d0
    beq.s   .rmproj
    cmpi.b  #SCR_LFO, d0
    beq.s   .rmlfo                           ; FM LFO bank: 16 rows
    cmpi.b  #SCR_ECHO, d0
    beq.s   .rmecho                          ; ECHO: 6 settings fields
    cmpi.b  #SCR_GROOVE, d0
    beq.s   .rmgroove                        ; GROOVE: selector + 16 tick rows
    bhs.s   .zero                            ; other placeholder screens: cursor locked at row 0
    cmpi.b  #SCR_INSTR, d0
    beq.s   .fm
    cmpi.b  #SCR_TABLE, d0
    bne.s   .rmg15
    moveq   #16, d1                          ; TABLE: row 0 = TBL selector, rows 1-16 = the 16 rows
    rts
.rmg15:
    moveq   #15, d1                          ; grid screens (PHRASE/CHAIN/SONG): 16 rows
    rts
.zero:
    moveq   #0, d1
    rts
.rmopts:
    moveq   #6, d1                          ; OPTIONS: VIDEO CLOCK SYNC PALETTE CLON AUDIT HINTS
    rts
.rmfiles:
    tst.b   sram_layout
    bne.s   .rmfiles_sram
    moveq   #0, d1                          ; no SRAM -> nothing on FILES
    rts
.rmfiles_sram:
    movem.l d0/d2-d3, -(sp)                 ; slots 0..count-1 + the (empty) slot at index count
    bsr     dir_count
    move.l  d0, d1
    movem.l (sp)+, d0/d2-d3
    rts
.rmproj:
    moveq   #6, d1                          ; TMPO TSP MODE LFO SLID SCALE-KEY SCALE-TYPE (NAME read-only)
    rts
.rmlfo:
    moveq   #NLFO-1, d1                     ; 16 software-LFO rows
    rts
.rmgroove:
    moveq   #16, d1                          ; GROOVE: row 0 = GRV selector, rows 1-16 = the 16 ticks
    rts
.rmecho:
    moveq   #5, d1                          ; ECHO: MODE TAP1 TAP2 RD1 RD2 STER
    rts
.fm:
    lea     instrum, a1                   ; max cursor row depends on instrument type
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    move.b  (i_type,a1,d0.w), d0
    beq.s   .crfm                          ; FM
    moveq   #9, d1                          ; WAVE: INST + TYPE + 8 grid rows (rows 2..9)
    cmpi.b  #1, d0
    bne.s   .crkit
    moveq   #5, d1                          ; KIT: + kit-selector, volume, rate, TSP rows
.crkit:
    cmpi.b  #3, d0
    bne.s   .crk1
    moveq   #12, d1                         ; TONE: INST + TYPE + 10 fields + CLUSTER (row 12)
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    tst.b   (i_cluster,a1,d0.w)             ; CLUSTER != OFF -> + RD1/RD2 (rows 13/14)
    beq.s   .crtd
    moveq   #14, d1
.crtd:
    rts
.crk1:
    cmpi.b  #4, d0
    bne.s   .crp
    moveq   #13, d1                         ; NOISE: 1 + 12 fields
.crp:
    cmpi.b  #5, d0                          ; PERC: INST,TYPE,BASE,MODE,HLD,SWP,TBL,TBS,ALGO,OP1-4 (rows 0-12)
    bne.s   .crd
    moveq   #12, d1
.crd:
    rts
.crfm:
    moveq   #NVOICE+5, d1                   ; FM: TYPE + voice + ops
    rts

clamp_row:                                ; clamp cur_row into [0, row_max]
    bsr     row_max
    move.b  cur_row, d0
    cmp.b   d1, d0
    bls.s   .crdone
    move.b  d1, cur_row
.crdone:
    rts

col_max:                                  ; -> d1 = highest column index for cur_screen
    move.b  cur_screen, d1
    cmpi.b  #SCR_LFO, d1
    beq.s   .clfo                            ; FM LFO bank: 8 editable columns + live AMP display
    cmpi.b  #SCR_PROJ, d1
    beq.s   .cproj                           ; PROJECT: row 9 (song NAME) = 8 chars; else single col
    cmpi.b  #SCR_ECHO, d1
    bhs.s   .czero                           ; placeholder screens: cursor locked at col 0
    tst.b   d1
    beq     .ph                          ; long branches: the .fm block grew (bank column)
    cmpi.b  #SCR_SONG, d1
    beq     .sg
    cmpi.b  #SCR_INSTR, d1
    beq     .instr                       ; long branch: the .fm block below grew (bank column)
    cmpi.b  #SCR_TABLE, d1
    bne.s   .cmch
    moveq   #3, d1                        ; TABLE: 4 columns (VOL TSP CMD PRM)
    rts
.cmch:
    moveq   #1, d1                        ; CHAIN: PH,TR
    rts
.clfo:
    moveq   #7, d1                        ; 8 LFO columns (ON CH PARAM RATE MOD SYNC PO DIR)
    rts
.cproj:
    cmpi.b  #9, cur_row
    bne.s   .czero
    moveq   #7, d1
    rts
.czero:
    moveq   #0, d1
    rts
.instr:                                   ; INSTR page: WAVE uses its grid's per-row col count
    lea     instrum, a1
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    move.b  (i_type,a1,d0.w), d0
    cmpi.b  #5, d0                        ; PERC: rows 0-2 single col; op rows 3-6 = BLK/FNUM/MUL/DT
    beq.s   .pcol
    tst.b   d0                            ; FM -> the operator grid (multi-column)
    beq.s   .fm
    cmpi.b  #2, d0                        ; WAVE -> its own grid; TONE/KIT/NOISE -> bank rows + single-col fields
    bne.s   .psgcol
    moveq   #0, d0
    move.b  cur_row, d0
    subq.w  #2, d0                         ; grid rows start at cur_row 2
    bmi.s   .izero                         ; INST/TYPE rows: single column
    lea     wgrid_cc, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    subq.b  #1, d1                         ; colcount - 1
    rts
.psgcol:                                  ; TONE/KIT/NOISE: row 0/1 (bank) multi-col; every field row is single
    tst.b   cur_row
    bne.s   .psgc1
    moveq   #8, d1                          ; row 0 = INST name (8 chars)
    rts
.psgc1:
    cmpi.b  #1, cur_row
    bne.s   .izero                          ; rows >= 2 (fields) -> single column (was routed to .fm -> phantom OP cols)
    moveq   #5, d1                          ; row 1 = SRAM/ROM bank buttons
    rts
.izero:
    moveq   #0, d1
    rts
.pcol:                                    ; PERC: rows 0-8 single col (incl TBL/TBS/ALGO); rows 9-12 = ops (FREQ/MUL/DT/TL)
    cmpi.b  #9, cur_row
    blo.s   .izero
    moveq   #3, d1
    rts
.fm:
    cmpi.b  #NVOICE+2, cur_row            ; TYPE/voice/LFO rows have one value; ops have 10
    bhs.s   .fmop
    tst.b   cur_row                       ; row 0 (INST): full 8-char name (cols 1-8); slot is on the bank row
    bne.s   .fmr1
    moveq   #8, d1
    rts
.fmr1:
    cmpi.b  #1, cur_row                   ; row 1 (TYPE): SRAM slot+LOAD+SAVE (cols 1-3), ROM slot+LOAD (cols 4-5)
    bne.s   .fmvrt
    moveq   #5, d1
    rts
.fmvrt:
    cmpi.b  #NVOICE+1, cur_row            ; FSWP row also carries the FM-only GROUP cell at col 1
    bne.s   .fmvrt0
    moveq   #1, d1
    rts
.fmvrt0:
    moveq   #0, d1                        ; other voice rows: single column
    rts
.fmop:
    moveq   #FM_NCOL-1, d1
    rts
.ph:
    moveq   #3, d1                        ; PHRASE: NOT,IN,C,PR
    rts
.sg:
    moveq   #NCH-1, d1                    ; SONG: F1-F6 T1-T3 NO (10 tracks)
    rts
.in:
    moveq   #0, d1                        ; INSTR: single value column
    rts

clamp_col:                                ; clamp cur_col into the current screen
    bsr     col_max
    move.b  cur_col, d0
    cmp.b   d1, d0
    bls.s   .ok
    move.b  d1, cur_col
.ok:
    rts

; a1 = address of the current (cur_phrase) phrase
cur_phrase_addr:
    lea     phrases, a1
    moveq   #0, d0
    move.b  cur_phrase, d0
    lsl.w   #6, d0                         ; * PHRASE_SIZE (64)
    adda.w  d0, a1
    rts

; clipboard save: a1 = field. On a grid screen (PHRASE/CHAIN/SONG/TABLE) save (a1) + screen + col
; for paste; otherwise no-op. Used by cut (do_cut) and copy (B+A). Clobbers d0.
clip_save:
    move.b  cur_screen, d0
    cmpi.b  #3, d0                          ; PHRASE/CHAIN/SONG = 0..2
    blo.s   .cs_yes
    cmpi.b  #SCR_TABLE, d0                  ; or TABLE
    bne.s   .cs_no
.cs_yes:
    move.b  (a1), clip_buf                 ; a single field = a 1x1 block
    move.b  d0, clip_screen
    move.b  cur_col, clip_col0
    move.b  #1, clip_rows
    move.b  #1, clip_cols
.cs_no:
    rts

; copy the selection box (anchor <-> cursor) into the clipboard (row-major). a6 unused.
block_copy:
    movem.l d2-d7/a3, -(sp)
    move.b  sel_row0, d2                  ; r0 = min(anchor,cursor) row, r1 = max -> d2,d3
    move.b  cur_row, d3
    cmp.b   d3, d2
    bls.s   .bc_r
    exg     d2, d3
.bc_r:
    move.b  sel_col0, d4                  ; c0 = min col, c1 = max -> d4,d5
    move.b  cur_col, d5
    cmp.b   d5, d4
    bls.s   .bc_c
    exg     d4, d5
.bc_c:
    move.b  cur_screen, clip_screen       ; metadata
    move.b  d4, clip_col0
    move.b  d3, d0
    sub.b   d2, d0
    addq.b  #1, d0
    move.b  d0, clip_rows
    move.b  d5, d0
    sub.b   d4, d0
    addq.b  #1, d0
    move.b  d0, clip_cols
    move.b  cur_row, d6                   ; save the cursor (the loop borrows cur_row/cur_col)
    move.b  cur_col, d7
    lea     clip_buf, a3
    move.b  d2, cur_row
.bc_rl:
    move.b  d4, cur_col
.bc_cl:
    bsr     get_field_addr
    move.b  (a1), (a3)+
    move.b  cur_col, d0
    addq.b  #1, d0
    move.b  d0, cur_col
    cmp.b   d5, d0
    bls.s   .bc_cl
    move.b  cur_row, d0
    addq.b  #1, d0
    move.b  d0, cur_row
    cmp.b   d3, d0
    bls.s   .bc_rl
    move.b  d6, cur_row
    move.b  d7, cur_col
    movem.l (sp)+, d2-d7/a3
    rts

; clear the selection box (cut = block_copy then block_clear). Per cell: SONG / col 0 -> $FF, else 0.
block_clear:
    movem.l d2-d7, -(sp)
    move.b  sel_row0, d2
    move.b  cur_row, d3
    cmp.b   d3, d2
    bls.s   .bk_r
    exg     d2, d3
.bk_r:
    move.b  sel_col0, d4
    move.b  cur_col, d5
    cmp.b   d5, d4
    bls.s   .bk_c
    exg     d4, d5
.bk_c:
    move.b  cur_row, d6
    move.b  cur_col, d7
    move.b  d2, cur_row
.bk_rl:
    move.b  d4, cur_col
.bk_cl:
    bsr     get_field_addr
    moveq   #0, d0
    cmpi.b  #SCR_SONG, cur_screen
    beq.s   .bk_ff
    tst.b   cur_col
    bne.s   .bk_wr
.bk_ff:
    moveq   #$FF, d0
.bk_wr:
    move.b  d0, (a1)
    move.b  cur_col, d0
    addq.b  #1, d0
    move.b  d0, cur_col
    cmp.b   d5, d0
    bls.s   .bk_cl
    move.b  cur_row, d0
    addq.b  #1, d0
    move.b  d0, cur_row
    cmp.b   d3, d0
    bls.s   .bk_rl
    move.b  d6, cur_row
    move.b  d7, cur_col
    movem.l (sp)+, d2-d7
    rts

; paste the clipboard block: rows anchored at the cursor row, columns kept (clip_col0). SONG uses
; its absolute page+row limit; every other grid uses row_max. Caller checked clip_screen==cur_screen.
block_paste:
    movem.l d2-d7/a3, -(sp)
    move.b  cur_row, d6
    move.b  cur_col, d7
    move.b  clip_col0, d4
    lea     clip_buf, a3
    move.b  d6, d2                         ; dest row = cursor row
    moveq   #0, d3
    move.b  clip_rows, d3
.bp_rl:
    move.b  d2, cur_row
    cmpi.b  #SCR_SONG, cur_screen
    bne.s   .bp_local_bound
    bsr     song_cursor_row                ; page*16 + (possibly advanced) destination row
    cmpi.w  #NSONGROWS, d0                 ; past absolute row EF -> protect the following data
    bhs.s   .bp_done
    bra.s   .bp_bound_ok
.bp_local_bound:
    bsr     row_max                        ; PHRASE/CHAIN 0..15; TABLE selector+rows 0..16
    cmp.w   d1, d2
    bhi.s   .bp_done
.bp_bound_ok:
    move.b  d4, cur_col
    moveq   #0, d5
    move.b  clip_cols, d5
.bp_cl:
    bsr     get_field_addr
    move.b  (a3)+, (a1)
    move.b  cur_col, d0
    addq.b  #1, d0
    move.b  d0, cur_col
    subq.b  #1, d5
    bne.s   .bp_cl
    addq.b  #1, d2
    subq.b  #1, d3
    bne.s   .bp_rl
.bp_done:
    move.b  d6, cur_row
    move.b  d7, cur_col
    movem.l (sp)+, d2-d7/a3
    rts

; --- provisional SONG structural editing (issue #5) -----------------------------
; Ordinary cut and overwrite-paste remain unchanged. These explicit Start chords are
; intentionally experimental so their feel can be assessed on hardware:
;   hold A + tap Start = close an already-empty current cell/selection (shift up)
;   hold C + tap Start = insert the SONG clipboard at the current/selection-top-left cell
; A selection supplies the close-gap height/columns. Insert anchors the clipboard at the
; cursor/selection-left column and uses the clipboard's own width and height.
; Both operations span the full 240-row SONG, not merely the visible page.

SONG_EDIT_CUT_FIRST equ 1
SONG_EDIT_NO_ROOM   equ 2
SONG_EDIT_NO_CLIP   equ 3
SONG_EDIT_STOP_FIRST equ 4
CHAIN_NO_LINK       equ 5
SONG_EDIT_FRAMES    equ 90                 ; ~1.5 s NTSC / 1.8 s PAL

song_edit_status_set:                      ; d0.b = SONG_EDIT_* warning
    move.b  d0, song_edit_msg
    move.b  #SONG_EDIT_FRAMES, song_edit_ctr
    move.b  #1, vdirty
    rts

song_edit_status_clear:
    clr.b   song_edit_msg
    clr.b   song_edit_ctr
    move.b  #1, vdirty
    rts

song_edit_status_tick:
    tst.b   song_edit_ctr
    beq.s   .sest_done
    subq.b  #1, song_edit_ctr
    bne.s   .sest_done
    clr.b   song_edit_msg
    cmpi.b  #SCR_SONG, cur_screen
    beq.s   .sest_dirty
    cmpi.b  #SCR_CHAIN, cur_screen
    bne.s   .sest_done
.sest_dirty:
    move.b  #1, vdirty                     ; erase the expired readout on the next SONG render
.sest_done:
    rts

; Return the current SONG structural-edit rectangle:
;   d2.w = absolute top row, d3.w = height, d4.w = first col, d5.w = last col.
; SONG selections are page-local, so adding song_page after sorting the rows is safe.
song_edit_bounds:
    moveq   #0, d2
    move.b  cur_row, d2
    moveq   #1, d3
    moveq   #0, d4
    move.b  cur_col, d4
    move.w  d4, d5
    tst.b   sel_active
    beq.s   .seb_abs
    moveq   #0, d0
    move.b  sel_row0, d0
    cmp.w   d2, d0
    bls.s   .seb_rows
    exg     d0, d2
.seb_rows:
    move.w  d2, d3
    sub.w   d0, d3
    addq.w  #1, d3
    move.w  d0, d2
    moveq   #0, d4
    move.b  sel_col0, d4
    moveq   #0, d5
    move.b  cur_col, d5
    cmp.w   d5, d4
    bls.s   .seb_abs
    exg     d4, d5
.seb_abs:
    moveq   #0, d0
    move.b  song_page, d0
    lsl.w   #4, d0
    add.w   d0, d2
    rts

; Close an empty gap in the current SONG column(s). Populated cells are never removed:
; the user must first use ordinary cut, which preserves the removed data in the clipboard.
song_gap_close:
    cmpi.b  #SCR_SONG, cur_screen
    bne     .sgc_ret
    movem.l d0-d7/a0-a2, -(sp)
    bsr     song_edit_bounds

    move.w  d2, d6                         ; preflight: every selected cell must be empty
    move.w  d3, d7
.sgc_check_row:
    lea     song, a0
    move.w  d6, d0
    mulu.w  #NCH, d0
    adda.w  d0, a0
    move.w  d4, d1
.sgc_check_col:
    cmpi.b  #$FF, (a0,d1.w)
    bne.s   .sgc_cut_first
    addq.w  #1, d1
    cmp.w   d5, d1
    bls.s   .sgc_check_col
    addq.w  #1, d6
    subq.w  #1, d7
    bne.s   .sgc_check_row

    lea     song, a1                       ; shift selected columns row-wise (source is ahead,
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d4, d0
    adda.w  d0, a1
    movea.l a1, a2                         ; a1 = destination; a2 = source height rows below
    move.w  d3, d0
    mulu.w  #NCH, d0
    adda.w  d0, a2
    move.w  d5, d7
    sub.w   d4, d7                         ; d7 = width-1 (DBRA count)
    move.w  #NCH-1, d0
    sub.w   d7, d0                         ; d0 = row stride after postincrementing width bytes
    move.w  #NSONGROWS, d6                 ; rows that move upward
    sub.w   d2, d6
    sub.w   d3, d6
    beq.s   .sgc_fill
.sgc_copy_row:
    move.w  d7, d1
.sgc_copy_cell:
    move.b  (a2)+, (a1)+
    dbra    d1, .sgc_copy_cell
    adda.w  d0, a1
    adda.w  d0, a2
    subq.w  #1, d6
    bne.s   .sgc_copy_row
.sgc_fill:
    move.w  d3, d6                         ; vacated tail rows become empty
.sgc_fill_row:
    move.w  d7, d1
.sgc_fill_cell:
    move.b  #$FF, (a1)+
    dbra    d1, .sgc_fill_cell
    adda.w  d0, a1
    subq.w  #1, d6
    bne.s   .sgc_fill_row

    movem.l (sp)+, d0-d7/a0-a2
    clr.b   sel_active
    bra     song_edit_status_clear
.sgc_cut_first:
    movem.l (sp)+, d0-d7/a0-a2
    moveq   #SONG_EDIT_CUT_FIRST, d0
    bra     song_edit_status_set
.sgc_ret:
    rts

; Insert the SONG clipboard without truncation. Preflight refuses the whole operation if
; the clipboard does not fit or any affected track has populated cells in the tail that
; would be pushed past row EF. The shift copies backwards, then writes the clipboard.
song_clip_insert:
    cmpi.b  #SCR_SONG, cur_screen
    bne     .sci_ret
    cmpi.b  #SCR_SONG, clip_screen
    bne     .sci_no_clip
    movem.l d0-d7/a0-a3, -(sp)
    bsr     song_edit_bounds               ; insertion anchor = current/selection-top row in d2
    moveq   #0, d3
    move.b  clip_rows, d3
    beq     .sci_bad_clip_saved
    cmpi.w  #16, d3
    bhi     .sci_bad_clip_saved
    moveq   #0, d6
    move.b  clip_cols, d6
    beq     .sci_bad_clip_saved
    cmpi.w  #NCH, d6
    bhi     .sci_bad_clip_saved
    ; d4 from song_edit_bounds is the current column, or the selection's left edge.
    ; Unlike ordinary type-safe paste, every SONG column has the same chain-reference type,
    ; so structural insert deliberately follows the destination cursor horizontally.
    move.w  d4, d5
    add.w   d6, d5
    subq.w  #1, d5                         ; d4..d5 = destination columns at the cursor
    cmpi.w  #NCH-1, d5
    bhi     .sci_no_room_saved             ; destination block would extend past NO
    move.w  d2, d0
    add.w   d3, d0
    cmpi.w  #NSONGROWS, d0
    bhi     .sci_no_room_saved

    move.w  #NSONGROWS, d7                 ; preflight the tail rows that insertion consumes
    sub.w   d3, d7
    move.w  d3, d6
.sci_tail_row:
    lea     song, a0
    move.w  d7, d0
    mulu.w  #NCH, d0
    adda.w  d0, a0
    move.w  d4, d1
.sci_tail_col:
    cmpi.b  #$FF, (a0,d1.w)
    bne     .sci_no_room_saved
    addq.w  #1, d1
    cmp.w   d5, d1
    bls.s   .sci_tail_col
    addq.w  #1, d7
    subq.w  #1, d6
    bne.s   .sci_tail_row

    move.w  #NSONGROWS, d7                 ; shift the selected rectangle down, copying
    sub.w   d3, d7
    subq.w  #1, d7                         ; last source row = EF - insertion height
    cmp.w   d2, d7
    blo.s   .sci_paste                     ; insertion starts at the tail: nothing precedes clipboard
    lea     song, a1
    move.w  d7, d0
    mulu.w  #NCH, d0
    add.w   d5, d0
    addq.w  #1, d0
    adda.w  d0, a1                         ; a1 = one byte past source row's last selected col
    movea.l a1, a2
    move.w  d3, d0
    mulu.w  #NCH, d0
    adda.w  d0, a2                         ; a2 = destination one-past-last, height rows below
    move.w  d7, d6
    sub.w   d2, d6
    addq.w  #1, d6                         ; rows to move
    move.w  d5, d7
    sub.w   d4, d7                         ; d7 = width-1 (DBRA count)
    move.w  #NCH-1, d0
    sub.w   d7, d0                         ; d0 = stride to previous row's one-past-last
.sci_copy_row:
    move.w  d7, d1
.sci_copy_cell:
    move.b  -(a1), -(a2)
    dbra    d1, .sci_copy_cell
    suba.w  d0, a1
    suba.w  d0, a2
    subq.w  #1, d6
    bne.s   .sci_copy_row

.sci_paste:
    lea     clip_buf, a3                   ; paste clipboard row-major into the opened gap
    lea     song, a1
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d4, d0
    adda.w  d0, a1
    move.w  d3, d7
.sci_paste_row:
    move.w  d5, d0
    sub.w   d4, d0
    addq.w  #1, d0                         ; width
    move.w  d0, d1
.sci_paste_col:
    move.b  (a3)+, (a1)+
    subq.w  #1, d1
    bne.s   .sci_paste_col
    move.w  #NCH, d1
    sub.w   d0, d1
    adda.w  d1, a1                         ; next SONG row, first clipboard column
    subq.w  #1, d7
    bne.s   .sci_paste_row

    movem.l (sp)+, d0-d7/a0-a3
    clr.b   sel_active
    bra     song_edit_status_clear
.sci_bad_clip_saved:
    movem.l (sp)+, d0-d7/a0-a3
.sci_no_clip:
    moveq   #SONG_EDIT_NO_CLIP, d0
    bra     song_edit_status_set
.sci_no_room_saved:
    movem.l (sp)+, d0-d7/a0-a3
    moveq   #SONG_EDIT_NO_ROOM, d0
    bra     song_edit_status_set
.sci_ret:
    rts

do_cut:                                   ; clear field under cursor (cut = save it first)
    cmpi.b  #SCR_ECHO, cur_screen          ; placeholder screens have no fields
    blo.s   .dc_go
    rts
.dc_go:
    bsr     get_field_addr
    bsr     prime_cut                       ; the value being moved becomes the next B-tap default
    bsr     clip_save                       ; cut -> save to the clipboard, then clear
    move.b  cur_screen, d0
    cmpi.b  #SCR_INSTR, d0                  ; INSTR field -> 0
    beq.s   .hex
    cmpi.b  #SCR_SONG, d0                   ; SONG: any cell -> $FF (empty)
    beq.s   .ff
    move.b  cur_col, d0
    bne.s   .hex
.ff:
    move.b  #$FF, (a1)                     ; note / phrase# / chain# -> empty
    rts
.hex:
    move.b  #0, (a1)                       ; instr/cmd/param/transpose/type -> 0
    rts

prime_cut:                                ; a1=current field; prime only the repeat memories this field owns
    move.b  cur_screen, d0
    cmpi.b  #SCR_SONG, d0
    beq.s   .pc_song
    cmpi.b  #SCR_CHAIN, d0
    beq.s   .pc_chain
    tst.b   d0                              ; PHRASE only; TABLE/INSTR have no matching insert memory
    bne.s   .pc_done
    move.b  cur_col, d0
    beq.s   .pc_note
    cmpi.b  #1, d0
    beq.s   .pc_instr
    cmpi.b  #2, d0
    beq.s   .pc_cmd
    cmpi.b  #3, d0
    bne.s   .pc_done
    tst.b   (-1,a1)                         ; a parameter belongs to a real command, not a dashed empty cell
    beq.s   .pc_done
    move.b  (a1), last_cprm
.pc_done:
    rts
.pc_song:
    moveq   #0, d0
    move.b  (a1), d0
    cmpi.w  #NCHAINS, d0                    ; do not replace useful memory by cutting an empty/invalid ref
    bhs.s   .pc_done
    move.b  d0, last_chain
    rts
.pc_chain:
    tst.b   cur_col                         ; transpose has no repeat-memory counterpart
    bne.s   .pc_done
    moveq   #0, d0
    move.b  (a1), d0
    cmpi.w  #NPHRASES, d0
    bhs.s   .pc_done
    move.b  d0, last_phrase
    rts
.pc_note:
    moveq   #0, d0
    move.b  (a1), d0
    cmpi.w  #96, d0
    bhs.s   .pc_done
    move.b  d0, last_note
    rts
.pc_instr:
    moveq   #0, d0
    move.b  (a1), d0
    cmpi.w  #NINSTR, d0
    bhs.s   .pc_done
    move.b  d0, last_instr
    rts
.pc_cmd:
    moveq   #0, d0
    move.b  (a1), d0
    beq.s   .pc_done                        ; command 0 is an empty cell
    cmpi.w  #CMD_LAST+1, d0
    bhs.s   .pc_done
    move.b  d0, last_cmd
    move.b  1(a1), last_cprm                ; command cuts carry their parameter as one repeatable entry
    rts

song_cursor_row:                          ; -> d0.w = page*16 + on-screen row (0..239); clobbers d1
    moveq   #0, d0
    move.b  song_page, d0
    lsl.w   #4, d0
    moveq   #0, d1
    move.b  cur_row, d1
    add.w   d1, d0
    rts

get_field_addr:                           ; -> a1 = cursor field byte
    move.b  cur_screen, d0
    beq     .phrase
    cmpi.b  #SCR_SONG, d0
    beq     .song
    cmpi.b  #SCR_INSTR, d0
    beq     .instr
    cmpi.b  #SCR_TABLE, d0
    beq     .table_fa                      ; TABLE: tbl_ram[cur_table] + row*TROW + col
    lea     chains, a1                     ; CHAIN: chains[cur_chain] + row*2 + col
    moveq   #0, d0
    move.b  cur_chain, d0
    lsl.w   #5, d0
    adda.w  d0, a1
    moveq   #0, d0
    move.b  cur_row, d0
    add.w   d0, d0
    moveq   #0, d1
    move.b  cur_col, d1
    add.w   d1, d0
    adda.w  d0, a1
    rts
.song:                                    ; song + (page*16 + row)*NCH + col
    lea     song, a1
    bsr     song_cursor_row
    mulu.w  #NCH, d0                        ; absolute row * NCH
    moveq   #0, d1
    move.b  cur_col, d1
    add.w   d1, d0
    adda.w  d0, a1
    rts
.table_fa:                                ; tbl_ram[cur_table]*64 + row*TROW + col
    bsr     sanitize_cur_table             ; defensive: never address beyond the 32-table pool
    lea     tbl_ram, a1
    moveq   #0, d0
    move.b  cur_table, d0
    lsl.w   #6, d0                          ; table * 64 (TBL_ROWS*TROW)
    moveq   #0, d1
    move.b  cur_row, d1
    subq.b  #1, d1                          ; cur_row 1-16 -> table row 0-15 (row 0 = selector -> floor 0)
    bpl.s   .tfa_r
    moveq   #0, d1
.tfa_r:
    lsl.w   #2, d1                          ; row * TROW
    add.w   d1, d0
    moveq   #0, d1
    move.b  cur_col, d1
    add.w   d1, d0
    adda.w  d0, a1
    rts
.phrase:
    bsr     cur_phrase_addr
    moveq   #0, d0
    move.b  cur_row, d0
    lsl.w   #2, d0
    moveq   #0, d1
    move.b  cur_col, d1
    lea     field_boff, a2
    move.b  (a2,d1.w), d1
    andi.w  #$00FF, d1
    add.w   d1, d0
    adda.w  d0, a1
    rts
.instr:                                   ; instrum[cur_instr] + field(cur_row)
    lea     instrum, a1
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a1
    moveq   #0, d0
    move.b  cur_row, d0
    adda.w  d0, a1
    rts

; shared field adjust: a1=field addr, d2=dpad bits, d3=max, d4=coarse step.
; L/R = +-1 (fine), U/D = +-step (coarse); result WRAPS to [0,max] (top<->bottom).
adj_field:
    moveq   #0, d0
    move.b  (a1), d0
    btst    #2, d2                          ; Left -1
    beq.s   .af1
    subq.w  #1, d0
.af1:
    btst    #3, d2                          ; Right +1
    beq.s   .af2
    addq.w  #1, d0
.af2:
    btst    #0, d2                          ; Up +step
    beq.s   .af3
    add.w   d4, d0
.af3:
    btst    #1, d2                          ; Down -step
    beq.s   .af4
    sub.w   d4, d0
.af4:
    cmpi.b  #$FF, d3                        ; max FF = a signed-byte field (TSP): wrap $00<->$FF so
    bne.s   .af_clamp                       ;   dialling down from 0 gives FF (-1), not a clamp at 0
    andi.w  #$00FF, d0                       ;   (low byte test: works whether d3 came from moveq or move.b)
    bra.s   .afwr
.af_clamp:
    tst.w   d0                              ; else clamp to [0,max] (hold to slam to min/max)
    bpl.s   .afnlo
    moveq   #0, d0
.afnlo:
    cmp.w   d3, d0
    bls.s   .afwr
    move.w  d3, d0
.afwr:
    move.b  d0, (a1)
    rts

; like adj_field but WRAPS around [0,max] (max+1 <-> 0) in both directions -- for cyclic
; fields (SCALE KEY / TYPE). a1=field, d2=dpad, d3=max, d4=step.
adj_wrap:
    moveq   #0, d0
    move.b  (a1), d0
    btst    #2, d2                          ; Left -1
    beq.s   .aw1
    subq.w  #1, d0
.aw1:
    btst    #3, d2                          ; Right +1
    beq.s   .aw2
    addq.w  #1, d0
.aw2:
    btst    #0, d2                          ; Up +step
    beq.s   .aw3
    add.w   d4, d0
.aw3:
    btst    #1, d2                          ; Down -step
    beq.s   .aw4
    sub.w   d4, d0
.aw4:
    moveq   #0, d1                          ; period = max + 1
    move.b  d3, d1
    addq.w  #1, d1
.aw_lo:
    tst.w   d0                              ; wrap below 0
    bpl.s   .aw_hi
    add.w   d1, d0
    bra.s   .aw_lo
.aw_hi:
    cmp.w   d1, d0                          ; wrap at/above the period
    blo.s   .aw_wr
    sub.w   d1, d0
    bra.s   .aw_hi
.aw_wr:
    move.b  d0, (a1)
    rts

; TBL field: a1 = field addr, d2 = dpad. Cycles [-- ($FF), 0 .. NTABLE-1] with wrap; -- = no table.
edit_tbl_field:
    move.b  (a1), d0
    btst    #3, d2                          ; Right / Up = forward
    bne.s   .etf_fwd
    btst    #0, d2
    bne.s   .etf_fwd
    btst    #2, d2                          ; Left / Down = back
    bne.s   .etf_bwd
    btst    #1, d2
    bne.s   .etf_bwd
    rts
.etf_fwd:
    cmpi.b  #$FF, d0                        ; -- -> 0
    bne.s   .etf_finc
    moveq   #0, d0
    bra.s   .etf_w
.etf_finc:
    addq.b  #1, d0
    cmpi.b  #NTABLE, d0                     ; past the last table -> --
    blo.s   .etf_w
    move.b  #$FF, d0
    bra.s   .etf_w
.etf_bwd:
    cmpi.b  #$FF, d0                        ; -- -> last table
    bne.s   .etf_bdec
    move.b  #NTABLE-1, d0
    bra.s   .etf_w
.etf_bdec:
    tst.b   d0                              ; 0 -> --
    bne.s   .etf_b2
    move.b  #$FF, d0
    bra.s   .etf_w
.etf_b2:
    subq.b  #1, d0
.etf_w:
    move.b  d0, (a1)
    rts

; FM cell edit: d2 = dpad bits; L/R = +-1, U/D = +-step, wrapping
edit_fm:
    lea     instrum, a3
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    tst.b   cur_row
    beq     .instedit                      ; row 0 = INST selector
    cmpi.b  #1, cur_row
    beq.s   .typeedit                      ; row 1 = instrument TYPE
    cmpi.b  #NVOICE+2, cur_row
    bhs     .opedit
    cmpi.b  #NVOICE+1, cur_row            ; FSWP shares its cursor row with GROUP at column 1
    bne.s   .ef_voice
    cmpi.b  #1, cur_col
    bne.s   .ef_voice
    lea     (i_fgroup,a3), a1
    moveq   #FMGRP_POWER, d3              ; OFF / CHORD / UNISON / OCTAVE / POWER
    moveq   #1, d4
    bra     .adj
.ef_voice:
    moveq   #0, d0                         ; voice param (rows 2..NVOICE+1)
    move.b  cur_row, d0
    subq.b  #2, d0
    lea     voice_off, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    lea     0(a3,d1.w), a1
    cmpi.b  #4, d0                         ; TBL field -> -- / 0..NTABLE-1 cycle (shared with PSG)
    beq     edit_tbl_field
    lea     voice_max, a2
    moveq   #0, d3
    move.b  (a2,d0.w), d3
    lea     voice_step, a2
    moveq   #0, d4
    move.b  (a2,d0.w), d4
    bra     .adj
.typeedit:                                ; row 1: col 0 = TYPE; col 1 = SRAM slot; col 4 = ROM slot; cols 2,3,5 = buttons
    tst.b   cur_col
    beq     edit_psg                       ; TYPE cycles + wraps both ways (shared with the PSG editor)
    cmpi.b  #1, cur_col
    beq     .ie_lib                        ; col 1 = SRAM slot
    cmpi.b  #4, cur_col
    beq     .ie_lib                        ; col 4 = ROM slot
    rts
.instedit:                                ; row 0: col 0 = INST select; cols 1-8 = name chars
    tst.b   cur_col
    beq.s   .ie_inst
    bra     edit_iname
.ie_inst:
    move.b  cur_instr, d0
    btst    #2, d2                          ; Left -> previous
    beq.s   .ie_r
    tst.b   d0
    bne.s   .ie_dec
    move.b  #NINSTR_ED, d0
    bra.s   .ie_r
.ie_dec:
    subq.b  #1, d0
.ie_r:
    btst    #3, d2                          ; Right -> next
    beq.s   .ie_w
    cmpi.b  #NINSTR_ED, d0
    blo.s   .ie_inc
    moveq   #0, d0
    bra.s   .ie_w
.ie_inc:
    addq.b  #1, d0
.ie_w:
    btst    #0, d2                          ; Up -> +4 (big step, clamp)
    beq.s   .ie_nu
    addq.b  #4, d0
    cmpi.b  #NINSTR_ED, d0
    bls.s   .ie_nu
    moveq   #NINSTR_ED, d0
.ie_nu:
    btst    #1, d2                          ; Down -> -4 (big step, clamp)
    beq.s   .ie_nd
    subq.b  #4, d0
    bcc.s   .ie_nd
    moveq   #0, d0
.ie_nd:
    move.b  d0, cur_instr
    move.b  #1, need_clear                  ; re-render the whole instrument page
    move.b  #1, env_dirty                   ; new instrument -> re-rasterise envelopes
    rts
.ie_lib:                                  ; row 1: col 1 = SRAM slot (bank_slot), col 4 = ROM slot (rom_slot)
    lea     bank_slot, a1
    cmpi.b  #4, cur_col
    bne.s   .iel_w
    lea     rom_slot, a1
.iel_w:
    moveq   #NUBANK-1, d3
    moveq   #4, d4                           ; B+Up/Down = big step (4) across the library slots
    bra     adj_field
.opedit:
    moveq   #0, d0                         ; op grid: i_op + (row-(NVOICE+2))*10
    move.b  cur_row, d0
    subi.w  #NVOICE+2, d0
    mulu.w  #FM_NPARM, d0
    moveq   #0, d1
    move.b  cur_col, d1
    cmpi.b  #FM_NPARM, d1                  ; final display col is SSG, packed into AM's high nibble
    beq.s   .opssg
    lea     fm_disp, a2                    ; display col -> storage param (AM last)
    move.b  (a2,d1.w), d1
    add.w   d1, d0
    addi.w  #i_op, d0
    lea     0(a3,d0.w), a1
    cmpi.b  #5, d1                         ; AM shares its byte with SSG: edit only bit 0
    bne.s   .opnormal
    eori.b  #1, (a1)
    bra.s   .fmchanged
.opnormal:
    lea     fm_pmax, a2
    moveq   #0, d3
    move.b  (a2,d1.w), d3
    lea     fm_pstep, a2
    moveq   #0, d4
    move.b  (a2,d1.w), d4
    bra.s   .adj
.opssg:
    addi.w  #i_op+5, d0                    ; a1 = packed AM/SSG byte for this operator
    lea     0(a3,d0.w), a1
    moveq   #0, d0                         ; state 0=OFF, 1..8=shape 8..F
    move.b  (a1), d0
    lsr.b   #4, d0
    beq.s   .oss_state
    cmpi.b  #8, d0
    bhs.s   .oss_valid
    moveq   #0, d0                         ; malformed reserved nibble -> OFF before editing
    bra.s   .oss_state
.oss_valid:
    subi.b  #7, d0
.oss_state:
    move.b  d2, d1
    andi.b  #%00001001, d1                 ; Right/Up -> next
    beq.s   .oss_prev                       ; Left/Down -> previous
    addq.b  #1, d0
    cmpi.b  #9, d0
    blo.s   .oss_store
    moveq   #0, d0
    bra.s   .oss_store
.oss_prev:
    tst.b   d0
    bne.s   .oss_dec
    moveq   #8, d0
    bra.s   .oss_store
.oss_dec:
    subq.b  #1, d0
.oss_store:
    move.b  (a1), d1                       ; retain AM bit 0; reserved bits 1-3 stay clear
    andi.b  #1, d1
    tst.b   d0
    beq.s   .oss_write
    addi.b  #7, d0                         ; state 1..8 -> raw YM shape 8..F
    lsl.b   #4, d0
    or.b    d0, d1
.oss_write:
    move.b  d1, (a1)
    bra.s   .fmchanged
.adj:
    bsr     adj_field                      ; a1=field d2=buttons d3=max d4=step -> wrap-adjust
.fmchanged:
    ; an FM patch field changed -> invalidate the shadow ONLY for channels currently playing this
    ; instrument, so they re-patch on their next note-on (live edit on any track, no stray writes)
    lea     ch_state, a6
    lea     pshadow, a0
    move.b  cur_instr, d1
    moveq   #NCH-1, d0
.fed:
    cmp.b   c_instr(a6), d1
    bne.s   .fed_n
    move.b  #$FF, (a0)                      ; this channel is on the edited instrument -> re-patch
.fed_n:
    addq.l  #1, a0
    lea     CHSIZE(a6), a6
    dbra    d0, .fed
    rts

; TONE/NOISE/KIT/WAVE editor: INST (row 0), TYPE (row 1), PSG fields (row 2+)
edit_psg:
    tst.b   cur_row
    bne.s   .ep_t
    move.b  cur_instr, d0                  ; row 0 = INST selector (wraps)
    btst    #2, d2                          ; Left
    beq.s   .ep_ir
    tst.b   d0
    bne.s   .ep_idec
    move.b  #NINSTR_ED, d0
    bra.s   .ep_ir
.ep_idec:
    subq.b  #1, d0
.ep_ir:
    btst    #3, d2                          ; Right
    beq.s   .ep_iw
    cmpi.b  #NINSTR_ED, d0
    blo.s   .ep_iinc
    moveq   #0, d0
    bra.s   .ep_iw
.ep_iinc:
    addq.b  #1, d0
.ep_iw:
    btst    #0, d2                          ; Up -> +4 (big step, clamp)
    beq.s   .ep_inu
    addq.b  #4, d0
    cmpi.b  #NINSTR_ED, d0
    bls.s   .ep_inu
    moveq   #NINSTR_ED, d0
.ep_inu:
    btst    #1, d2                          ; Down -> -4 (big step, clamp)
    beq.s   .ep_ind
    subq.b  #4, d0
    bcc.s   .ep_ind
    moveq   #0, d0
.ep_ind:
    move.b  d0, cur_instr
    move.b  #1, need_clear
    rts
.ep_t:
    cmpi.b  #1, cur_row
    bne     .ep_field
    lea     instrum, a3                    ; row 1 = TYPE
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    move.b  (i_type,a3), d0
    move.b  d0, d5                          ; remember the old type for FM SSG overlay cleanup
    btst    #3, d2
    beq.s   .ep_tl
    addq.b  #1, d0
    cmpi.b  #NITYPE, d0
    blo.s   .ep_tw
    moveq   #0, d0
    bra.s   .ep_tw
.ep_tl:
    btst    #2, d2
    beq.s   .ep_tw
    tst.b   d0
    bne.s   .ep_td
    moveq   #NITYPE-1, d0
    bra.s   .ep_tw
.ep_td:
    subq.b  #1, d0
.ep_tw:
    ifne KIT_LESS
    cmpi.b  #1, d0                          ; KIT remains type 1 in saves, but is not creatable here
    bne.s   .ep_tkw
    btst    #3, d2                          ; Right: FM -> WAVE; Left: WAVE -> FM
    beq.s   .ep_tkleft
    addq.b  #1, d0
    bra.s   .ep_tkw
.ep_tkleft:
    subq.b  #1, d0
.ep_tkw:
    endc
    move.b  d0, (i_type,a3)
    tst.b   d0                              ; entering FM from another union type: SSG starts safely OFF
    bne.s   .ep_nfm
    tst.b   d5
    beq.s   .ep_nfm
    clr.b   (i_fgroup,a3)                  ; byte 63 belongs to PERC MODE / old reserved data in other types
    lea     (i_op+5,a3), a1
    moveq   #3, d1
.ep_fmssg:
    andi.b  #1, (a1)                        ; retain only the ordinary AM switch
    lea     FM_NPARM(a1), a1
    dbra    d1, .ep_fmssg
.ep_nfm:
    cmpi.b  #2, d0                          ; switched to WAVE -> install clean defaults so the
    bne.s   .ep_nwav                         ; old type's bytes don't read as random LFO/detune
    lea     8(a3), a1                        ; clear the WAVE field block (offsets 8..30)
    moveq   #23-1, d1
.ep_twc:
    clr.b   (a1)+
    dbra    d1, .ep_twc
    move.b  #15, (ip_vol,a3)               ; VOL peak = full
    move.b  #15, (ip_hld,a3)               ; ENV: infinite hold (sustain)
    move.b  #3, (ip_dcy,a3)                ; ENV: gentle release
    move.b  #8, (iw_pitch,a3)              ; PITCH centred (in tune)
.ep_nwav:
    cmpi.b  #1, d0                          ; KIT: zero means full volume, retaining compatibility
    bne.s   .ep_nkitdef                      ; with songs saved before this field was implemented
    clr.b   (i_gain,a3)
.ep_nkitdef:
    cmpi.b  #3, d0                          ; switched to TONE -> cluster fields default OFF
    bne.s   .ep_ntone
    clr.b   (i_cluster,a3)
    clr.b   (i_crd1,a3)
    clr.b   (i_crd2,a3)
.ep_ntone:
    cmpi.b  #5, d0                          ; switched to PERC -> seed cowbell-style frequencies
    bne.s   .ep_twd
    bsr     init_perc_defaults
.ep_twd:
    move.b  #1, need_clear
    rts
.ep_field:
    lea     instrum, a3                    ; row 2+ = PSG field
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    cmpi.b  #5, (i_type,a3)                ; PERC -> base + op-frequency edit
    bne.s   .ep_nperc
    jmp     edit_perc_field
.ep_nperc:
    cmpi.b  #1, (i_type,a3)                ; KIT: row 2=kit, row 3=VOL, row 4=rate, row 5=TSP
    bne.s   .ep_nkit
    cmpi.b  #5, cur_row
    bne.s   .ep_krate
    lea     (i_tsp,a3), a1                ; row 5 = TSP (signed byte, wraps 00<->FF)
    moveq   #255, d3
    moveq   #12, d4
    bra     adj_field
.ep_krate:
    cmpi.b  #4, cur_row
    bne.s   .ep_kgain
    lea     (i_rate,a3), a1                ; row 4 = RATE (0..3 -> .5x/1x/2x/4x)
    moveq   #3, d3
    moveq   #1, d4
    bra     adj_field
.ep_kgain:
    cmpi.b  #3, cur_row
    bne.s   .ep_ksel
    lea     (i_gain,a3), a1                ; stored as attenuation, so edit in musical direction
    moveq   #0, d0                          ; (Right/Up louder, Left/Down quieter)
    move.b  (a1), d0
    cmpi.b  #5, d0
    bls.s   .ep_kgok
    moveq   #0, d0                          ; malformed old reserved value -> full volume
.ep_kgok:
    btst    #2, d2                          ; Left / Down -> one step quieter
    bne.s   .ep_kgdn
    btst    #1, d2
    beq.s   .ep_kgup
.ep_kgdn:
    cmpi.b  #5, d0
    bhs.s   .ep_kgwr
    addq.b  #1, d0
    bra.s   .ep_kgwr
.ep_kgup:
    btst    #3, d2                          ; Right / Up -> one step louder
    bne.s   .ep_kginc
    btst    #0, d2
    beq.s   .ep_kgwr
.ep_kginc:
    tst.b   d0
    beq.s   .ep_kgwr
    subq.b  #1, d0
.ep_kgwr:
    move.b  d0, (a1)
    rts
.ep_ksel:
    lea     (i_kit,a3), a1
    moveq   #15, d3                         ; 16 kits (0..15)
    moveq   #1, d4
    bra     adj_field
.ep_nkit:
    cmpi.b  #2, (i_type,a3)                ; WAVE -> the WAVE field set
    beq     .ep_wavef
.ep_psgf:
    moveq   #0, d0
    move.b  cur_row, d0
    subq.b  #2, d0                          ; field index
    cmpi.b  #3, (i_type,a3)                ; TONE + idx>=10 -> cluster fields (not in psg_off)
    bne.s   .ep_psgstd
    cmpi.b  #10, d0
    blo.s   .ep_psgstd
    beq.s   .ep_eclu
    cmpi.b  #11, d0
    bne.s   .ep_erd2
    lea     (i_crd1,a3), a1                ; idx 11 = RD1 (T2 level drop)
    moveq   #15, d3
    moveq   #4, d4
    bra     adj_field
.ep_erd2:
    lea     (i_crd2,a3), a1                ; idx 12 = RD2 (T3 level drop)
    moveq   #15, d3
    moveq   #4, d4
    bra     adj_field
.ep_eclu:
    lea     (i_cluster,a3), a1             ; idx 10 = CLUSTER: cycle 0-7, redraw (field count changes)
    moveq   #7, d3
    moveq   #1, d4
    bsr     adj_field
    move.b  #1, need_clear
    rts
.ep_psgstd:
    lea     psg_off, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    lea     0(a3,d1.w), a1                  ; field address
    cmpi.b  #8, d0                          ; TBL field (idx 8) -> wrap-cycle [-- , 0..NTABLE-1]
    beq     edit_tbl_field
    lea     psg_max, a2
    moveq   #0, d3
    move.b  (a2,d0.w), d3                   ; field max
    lea     psg_step, a2                   ; coarse step (B+Up/Down); TSP = 12 (octave)
    moveq   #0, d4
    move.b  (a2,d0.w), d4
    bra     adj_field
.ep_wavef:
    moveq   #0, d0                          ; grid cell = wgrid_off[(cur_row-2)*3 + cur_col]
    move.b  cur_row, d0
    subq.w  #2, d0                          ; rows 0/1 are INST/TYPE; grid starts at row 2
    move.w  d0, d1
    add.w   d0, d0
    add.w   d1, d0                          ; row * 3
    moveq   #0, d1
    move.b  cur_col, d1
    add.w   d1, d0                          ; + col
    lea     wgrid_off, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    cmpi.b  #$FF, d1
    beq.s   .ep_wnop                        ; empty cell (e.g. WAVE row cols 1-2) -> no edit
    lea     0(a3,d1.w), a1                  ; field address (a3 = instrument)
    moveq   #15, d3                          ; every grid cell is 0-15
    moveq   #1, d4                           ; step 1 (L/R = U/D = +-1)
    bra     adj_field
.ep_wnop:
    rts

sanitize_cur_table:                       ; repair stale/corrupt UI state before any tbl_ram indexing
    cmpi.b  #NTABLE, cur_table
    blo.s   .sct_ok
    clr.b   cur_table
.sct_ok:
    rts

edit_table:                               ; left/right = +-1, up/down = +-$10 on the cursor cell
    bsr     sanitize_cur_table
    tst.b   cur_row                         ; row 0 = the TBL selector field (pick which table)
    beq     .et_tblsel
    lea     tbl_ram, a1
    moveq   #0, d0
    move.b  cur_table, d0
    lsl.w   #6, d0
    moveq   #0, d1
    move.b  cur_row, d1
    subq.b  #1, d1                          ; cur_row 1-16 -> table row 0-15
    lsl.w   #2, d1
    add.w   d1, d0
    adda.w  d0, a1
    moveq   #0, d0                          ; + the column under the cursor (VOL/TSP/CMD/PRM)
    move.b  cur_col, d0
    adda.w  d0, a1
    cmpi.b  #t_cmd, d0                       ; CMD column cycles commands (0..CMD_LAST, wrap)
    beq     .et_cmd
    cmpi.b  #t_vol, d0                       ; VOL = 4-bit: +-1 (L/R), +-4 (U/D), masked 0-15
    beq     .et_vol
    moveq   #$10, d4                         ; coarse step = high nibble...
    cmpi.b  #t_tsp, d0                       ; ...TSP = transpose -> octave
    bne.s   .ets
    moveq   #12, d4
.ets:
    move.b  (a1), d0                         ; TSP/PRM: +-1 (L/R), +-step (U/D)
    btst    #2, d2
    beq.s   .et1
    subq.b  #1, d0
.et1:
    btst    #3, d2
    beq.s   .et2
    addq.b  #1, d0
.et2:
    btst    #0, d2
    beq.s   .et3
    add.b   d4, d0
.et3:
    btst    #1, d2
    beq.s   .et4
    sub.b   d4, d0
.et4:
    move.b  d0, (a1)
    cmpi.b  #t_prm, cur_col                  ; PRM column -> remember the parameter for defaults
    bne.s   .et4x
    move.b  d0, last_cprm
.et4x:
    rts
.et_vol:                                      ; VOL column: 4-bit volume, like the instrument VOL field
    move.b  (a1), d0
    cmpi.b  #$FF, d0                          ; empty ($FF = no change) -> drop in the last V value (no nudge)
    bne.s   .ev_have
    move.b  last_tvol, d0
    move.b  d0, (a1)
    rts
.ev_have:
    andi.w  #$0F, d0                          ; 0-15
    btst    #2, d2                            ; Left -1
    beq.s   .ev1
    subq.b  #1, d0
.ev1:
    btst    #3, d2                            ; Right +1
    beq.s   .ev2
    addq.b  #1, d0
.ev2:
    btst    #0, d2                            ; Up +4
    beq.s   .ev3
    addq.b  #4, d0
.ev3:
    btst    #1, d2                            ; Down -4
    beq.s   .ev4
    subq.b  #4, d0
.ev4:
    tst.b   d0                                ; clamp 0-15 (no wrap -> min/max reachable)
    bpl.s   .ev_lo
    moveq   #0, d0
.ev_lo:
    cmpi.b  #15, d0
    bls.s   .ev_hi
    moveq   #15, d0
.ev_hi:
    move.b  d0, (a1)
    move.b  d0, last_tvol                     ; remember for the next empty V cell
    rts
.et_tblsel:                                   ; TBL selector (cur_row 0): L/R/U/D cycle cur_table (wrap)
    move.b  cur_table, d0
    btst    #3, d2                            ; Right +1
    bne.s   .ets_up
    btst    #0, d2                            ; Up +1
    bne.s   .ets_up
    btst    #2, d2                            ; Left -1
    bne.s   .ets_dn
    btst    #1, d2                            ; Down -1
    bne.s   .ets_dn
    rts
.ets_up:
    addq.b  #1, d0
    cmpi.b  #NTABLE, d0
    blo.s   .ets_w
    moveq   #0, d0
    bra.s   .ets_w
.ets_dn:
    tst.b   d0
    bne.s   .ets_dd
    move.b  #NTABLE-1, d0
    bra.s   .ets_w
.ets_dd:
    subq.b  #1, d0
.ets_w:
    move.b  d0, cur_table
    move.b  #1, vdirty
    rts
.et_cmd:
    move.b  (a1), d0
    bne.s   .etc_have                        ; cell already has a command -> normal cycle
    move.b  last_cmd, d1                      ; blank cell -> drop in the last command (letter + PRM)
    beq.s   .etc_have                        ; ...unless nothing's been entered yet
    move.b  d1, d0
    bsr     tbl_cmd_excl                     ; last cmd not valid in a table? (Z=1) -> normal cycle
    beq.s   .etc_norm
    move.b  d1, (a1)                          ; place the command letter...
    move.b  last_cprm, (1,a1)                 ; ...+ its PRM (the byte after CMD)
    rts
.etc_norm:
    moveq   #0, d0                            ; keep the cell blank -> fall into the normal cycle
.etc_have:
    btst    #3, d2                           ; Right -> next command (skip table exclusions, wrap)
    beq.s   .etcl
.et_up:
    addq.b  #1, d0
    cmpi.b  #CMD_LAST+1, d0
    blo.s   .et_uc
    moveq   #0, d0
.et_uc:
    bsr     tbl_cmd_excl                     ; A/I/J don't apply in tables -> step past them
    beq.s   .et_up
    bra.s   .etcw
.etcl:
    btst    #2, d2                           ; Left -> previous command (skip table exclusions, wrap)
    beq.s   .etcw
.et_dn:
    tst.b   d0
    bne.s   .et_dc
    moveq   #CMD_LAST+1, d0
.et_dc:
    subq.b  #1, d0
    bsr     tbl_cmd_excl
    beq.s   .et_dn
.etcw:
    move.b  d0, (a1)
    tst.b   d0                               ; remember the last real command for defaults
    beq.s   .etcw_x
    move.b  d0, last_cmd
.etcw_x:
    rts

tbl_cmd_excl:                               ; Z=1 if d0 is table-excluded
    cmpi.b  #1, d0                           ; A (table nesting)
    beq.s   .tce_done
    cmpi.b  #7, d0                           ; G (groove -- global timing)
    beq.s   .tce_done
    cmpi.b  #9, d0                           ; I (iteration -- phrase repeats)
    beq.s   .tce_done
    cmpi.b  #10, d0                          ; J (repeat transpose)
    beq.s   .tce_done
    cmpi.b  #20, d0                          ; T (tempo -- global)
    beq.s   .tce_done
    cmpi.b  #23, d0                          ; W (wait -- per-row frame override)
.tce_done:
    rts

edit_value:
    cmpi.b  #SCR_OPTS, cur_screen
    beq     edit_opts
    cmpi.b  #SCR_PROJ, cur_screen
    beq     edit_proj
    cmpi.b  #SCR_LFO, cur_screen           ; FM LFO bank editor
    beq     edit_lfo
    cmpi.b  #SCR_ECHO, cur_screen          ; ECHO settings
    beq     edit_echo
    cmpi.b  #SCR_GROOVE, cur_screen        ; GROOVE: selector + tick values
    beq     edit_groove
    blo.s   .ev_go                          ; < ECHO -> grid screens
    rts                                      ; other placeholders -> no fields
.ev_go:
    cmpi.b  #SCR_TABLE, cur_screen        ; TABLE: edit the cursor cell
    beq     edit_table
    cmpi.b  #SCR_INSTR, cur_screen        ; INSTR editor: dispatch by instrument type
    bne.s   .notinstr
.instr:
    lea     instrum, a1
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    tst.b   (i_type,a1,d0.w)
    beq     edit_fm                        ; FM -> the FM editor
    bra     edit_psg                       ; TONE/NOISE/KIT/WAVE -> the PSG editor
.notinstr:
    tst.b   cur_screen                    ; CHAIN/SONG: both cols are byte +-1/+-$10
    bne.s   .hexfield
    move.b  cur_col, d0
    beq     .note
    cmpi.b  #2, d0
    beq     .cmd
.hexfield:
    bsr     get_field_addr
    moveq   #$10, d4                        ; coarse step = high nibble...
    cmpi.b  #SCR_CHAIN, cur_screen
    bne.s   .hxstep
    cmpi.b  #1, cur_col                     ; ...but CHAIN col 1 = TSP transpose -> octave
    bne.s   .hxstep
    moveq   #12, d4
.hxstep:
    moveq   #0, d3                          ; d3 = clamp ceiling for reference columns (0 = no clamp)
    tst.b   cur_screen                     ; PHRASE col 1 = instrument -> 0..NINSTR-1
    bne.s   .h4_nph
    cmpi.b  #1, cur_col
    bne.s   .h4_noref
    move.w  #NINSTR, d3
    bra.s   .h4cl
.h4_nph:
    cmpi.b  #SCR_CHAIN, cur_screen          ; CHAIN col 0 = phrase# -> 0..NPHRASES-1
    bne.s   .h4_nch
    tst.b   cur_col
    bne.s   .h4_noref
    move.w  #NPHRASES, d3
    bra.s   .h4cl
.h4_nch:
    cmpi.b  #SCR_SONG, cur_screen           ; SONG cell = chain# -> 0..NCHAINS-1
    bne.s   .h4_noref
    move.w  #NCHAINS, d3
.h4cl:
    moveq   #0, d0
    move.b  (a1), d0                        ; references use unsigned word arithmetic (values >= $80 stay positive)
    cmpi.b  #$FF, d0
    bne.s   .h4_refadj
    moveq   #-1, d0                         ; empty sentinel: first increment starts at zero
.h4_refadj:
    btst    #2, d2
    beq.s   .h4_r1
    subq.w  #1, d0
.h4_r1:
    btst    #3, d2
    beq.s   .h4_r2
    addq.w  #1, d0
.h4_r2:
    btst    #0, d2
    beq.s   .h4_r3
    add.w   d4, d0
.h4_r3:
    btst    #1, d2
    beq.s   .h4_bound
    sub.w   d4, d0
.h4_bound:
    bpl.s   .h4chi
    moveq   #0, d0                          ; underflow -> 0
    bra.s   .h4st
.h4chi:
    cmp.w   d3, d0
    blo.s   .h4st
    move.w  d3, d0
    subq.w  #1, d0                          ; over the ceiling -> ceiling-1
.h4st:
    move.b  d0, (a1)
    bra.s   .h4mem
.h4_noref:
    move.b  (a1), d0                        ; non-reference fields retain byte wrapping (e.g. transpose)
    btst    #2, d2
    beq.s   .h4_b1
    subq.b  #1, d0
.h4_b1:
    btst    #3, d2
    beq.s   .h4_b2
    addq.b  #1, d0
.h4_b2:
    btst    #0, d2
    beq.s   .h4_b3
    add.b   d4, d0
.h4_b3:
    btst    #1, d2
    beq.s   .h4_bst
    sub.b   d4, d0
.h4_bst:
    move.b  d0, (a1)
.h4mem:
    cmpi.b  #SCR_SONG, cur_screen           ; remember the last value placed (single B-tap repeats)
    beq.s   .h4_chain
    cmpi.b  #SCR_CHAIN, cur_screen
    beq.s   .h4_phrase
    tst.b   cur_screen                     ; PHRASE: col 1 -> last_instr, col 3 (PRM) -> last_cprm
    bne.s   .h4r
    cmpi.b  #1, cur_col
    beq.s   .h4_linstr
    cmpi.b  #3, cur_col
    bne.s   .h4r
    move.b  d0, last_cprm
    bra.s   .h4r
.h4_linstr:
    move.b  d0, last_instr
.h4r:
    rts
.h4_chain:
    cmpi.b  #NCHAINS, d0                    ; only remember a valid chain#
    bhs.s   .h4r
    move.b  d0, last_chain
    rts
.h4_phrase:
    tst.b   cur_col                          ; CHAIN col 0 = phrase#
    bne.s   .h4_ctsp                          ; col 1 = transpose -> push it live to a playing channel
    cmpi.b  #NPHRASES, d0
    bhs.s   .h4r
    move.b  d0, last_phrase
    rts
.h4_ctsp:                                     ; edited a chain step's transpose: update any channel
    lea     ch_state, a6                       ;   currently on this chain+step, so it's heard now and
    move.b  cur_chain, d1                      ;   not only when the chain next loops back to the step
    move.b  cur_row, d2
    moveq   #NCH-1, d3
.hct:
    cmp.b   c_chain(a6), d1
    bne.s   .hct_n
    cmp.b   c_cstep(a6), d2
    bne.s   .hct_n
    move.b  d0, c_transp(a6)
.hct_n:
    lea     CHSIZE(a6), a6
    dbra    d3, .hct
    rts
.cmd:
    bsr     get_field_addr
    move.b  (a1), d0
    btst    #3, d2
    beq.s   .cl
    addq.b  #1, d0
    cmpi.b  #CMD_LAST+1, d0
    blo.s   .cl
    moveq   #0, d0
.cl:
    btst    #2, d2
    beq.s   .cw
    tst.b   d0
    bne.s   .cdec
    moveq   #CMD_LAST, d0
    bra.s   .cw
.cdec:
    subq.b  #1, d0
.cw:
    move.b  d0, (a1)
    tst.b   d0                             ; remember the last real command for B-tap repeat
    beq.s   .cwr
    move.b  d0, last_cmd
.cwr:
    rts
.note:
    bsr     get_field_addr
    moveq   #0, d0
    move.b  (a1), d0
    cmpi.b  #$FF, d0
    bne.s   .nn
    moveq   #48, d0
.nn:
    btst    #2, d2
    beq.s   .n1
    subq.w  #1, d0
.n1:
    btst    #3, d2
    beq.s   .n2
    addq.w  #1, d0
.n2:
    btst    #0, d2
    beq.s   .n3
    addi.w  #12, d0
.n3:
    btst    #1, d2
    beq.s   .n4
    subi.w  #12, d0
.n4:
    tst.w   d0                              ; clamp to [0,95]
    bpl.s   .nlo
    moveq   #0, d0
.nlo:
    cmpi.w  #95, d0
    ble.s   .nhi
    move.w  #95, d0
.nhi:
    move.b  d0, (a1)
    move.b  d0, last_note
    tst.b   opt_audit                       ; AUDIT toggle: prelisten the note as you scrub the pitch (PHRASE, stopped)
    beq.s   .ne_x
    tst.b   cur_screen
    bne.s   .ne_x
    moveq   #0, d1
    move.b  d0, d1                           ; the new note
    moveq   #0, d2
    move.b  (1,a1), d2                       ; the cell's instrument
    bsr     audit_voice
.ne_x:
    rts

; INSTRUMENT: L/R cycles the field's value (type 0..NITYPE-1)
edit_instr:
    bsr     get_field_addr
    move.b  (a1), d0
    btst    #3, d2                         ; Right -> next
    beq.s   .ei1
    addq.b  #1, d0
    cmpi.b  #NITYPE, d0
    blo.s   .ei1
    moveq   #0, d0
.ei1:
    btst    #2, d2                         ; Left -> previous
    beq.s   .ei2
    tst.b   d0
    bne.s   .eidec
    moveq   #NITYPE-1, d0
    bra.s   .ei2
.eidec:
    subq.b  #1, d0
.ei2:
    ifne KIT_LESS
    cmpi.b  #1, d0                          ; keep the reserved KIT value out of the type cycle
    bne.s   .ei_kw
    btst    #3, d2
    beq.s   .ei_kleft
    addq.b  #1, d0
    bra.s   .ei_kw
.ei_kleft:
    subq.b  #1, d0
.ei_kw:
    endc
    move.b  d0, (a1)
    rts

do_insert:
    cmpi.b  #SCR_FILES, cur_screen         ; FILES: B-tap runs the open sub-menu action
    beq     files_action
    cmpi.b  #SCR_INSTR, cur_screen         ; INSTR: B-tap on a library button = LOAD/SAVE
    bne.s   .di_nb
.di_bank:                                  ; bank buttons on row 1: col 2 LOAD, col 3 SAVE, col 5 ROM LOAD (cols 1,4 = slots)
    cmpi.b  #1, cur_row
    bne.s   .di_audit
    move.b  cur_col, d0
    cmpi.b  #2, d0                            ; cols 0 (TYPE), 1 (SRAM slot) aren't buttons
    blo.s   .di_audit
    cmpi.b  #4, d0                            ; col 4 (ROM slot) isn't a button
    beq.s   .di_audit
    bra     do_bank_action
.di_audit:                                  ; INSTR/FM B-tap that isn't a library button -> audition a note (stopped only)
    tst.b   playing
    bne.s   .di_aud_ret
    bsr     audit_note
.di_aud_ret:
    rts
.di_nb:
    cmpi.b  #SCR_ECHO, cur_screen          ; other placeholder screens have no fields
    blo.s   .di_go
    rts
.di_go:
    bsr     get_field_addr
    bsr     chk_dbltap                       ; d2 = double B-tap (SONG/CHAIN mint or clone only)
    cmpi.b  #SCR_SONG, cur_screen           ; SONG B-tap -> allocate a new (empty) chain
    beq.s   .song_ins
    cmpi.b  #SCR_CHAIN, cur_screen           ; CHAIN B-tap -> allocate a new (empty) phrase
    beq.w   .chain_ins
    move.b  cur_col, d0
    beq.w   .ins_note                      ; col 0 = NOT -> insert/audition note
    cmpi.b  #1, d0                          ; col 1 = INSTRUMENT -> audition the row (its note + this instr)
    beq.s   .ins_iaud
    cmpi.b  #2, d0                          ; col 2 = C (PHRASE command column)
    bne.s   .ret
    tst.b   cur_screen                      ; PHRASE only
    bne.s   .ret
    tst.b   (a1)                            ; only drop into an empty command cell
    bne.s   .ret
    move.b  last_cmd, (a1)                  ; B-tap repeats the last command entered...
    move.b  last_cprm, (1,a1)               ; ...with its parameter (col 3 = the byte after the command)
.ret:
    rts
.ins_iaud:
    tst.b   cur_screen                      ; PHRASE only (a1 = the instr cell; note is the byte before)
    bne.s   .ret
    tst.b   opt_audit
    beq.s   .ret
    moveq   #0, d1
    move.b  (-1,a1), d1                     ; the row's note (col 0)
    cmpi.b  #$FF, d1
    beq.s   .ret                            ; rest row -> nothing to audition
    moveq   #0, d2
    move.b  (a1), d2                        ; the row's instrument (this cell)
    bsr     audit_voice
    rts
.song_ins:
    tst.b   d2                               ; double B-tap (set in do_insert) -> new/clone chain
    bne.s   .song_new
    cmpi.b  #$FF, (a1)                      ; single B-tap -> repeat last_chain on an empty cell
    bne     .ret
    move.b  last_chain, (a1)
    rts
.song_new:
    move.b  btap_src, d3                    ; source = the cell BEFORE tap-1 filled it ($FF = was empty -> mint blank)
    cmpi.b  #$FF, d3
    bne.s   .song_find
    move.b  last_chain, d3                  ; blank mint searches upward from the last chain used
.song_find:
    bsr     find_free_chain
    cmpi.b  #NCHAINS, d0
    bhs     .ret                            ; no free chain -> no-op
    cmpi.b  #$FF, btap_src                    ; empty cell -> mint a blank chain
    beq.s   .song_place
    tst.b   opt_clon                         ; DEEP? pre-check free phrases >= unique phrases used by the chain
    beq.s   .song_slim                       ;   (all-or-nothing fail, like SMSGGDJ)
    move.l  d0, -(sp)                         ; save the dest chain across the counts
    bsr     chain_unique_phrase_count        ; d1 = unique non-$FF phrase references in source chain d3
    move.b  d1, d4
    bsr     count_free_phrases               ; d1 = free phrases (preserves d3/d4)
    move.l  (sp)+, d0                         ; restore dest chain (before the compare -- move clears C)
    cmp.b   d4, d1                            ; free - needed
    bcs     .ret                             ; free < needed -> no-op
.song_slim:
    lea     chains, a0                       ; copy the chain record (SLIM -- phrases shared)
    moveq   #CHAIN_SIZE, d1
    bsr     clone_rec
    tst.b   opt_clon
    beq.s   .song_place
    bsr     deep_chain_phrases               ; DEEP: give the new chain its own phrase copies
.song_place:
    move.b  d0, (a1)
    move.b  d0, last_chain
    rts
.chain_ins:
    tst.b   cur_col                          ; col 0 = phrase# (col 1 = transpose)
    bne     .ret
    tst.b   d2                               ; double B-tap (set in do_insert) -> new/clone phrase
    bne.s   .chain_new
    cmpi.b  #$FF, (a1)                      ; single B-tap -> repeat last_phrase on an empty cell
    bne     .ret
    move.b  last_phrase, (a1)
    move.b  #0, 1(a1)                        ; fresh chain step -> transpose 0 (not the $FF fill)
    rts
.chain_new:
    move.b  btap_src, d3                    ; source = the cell BEFORE tap-1 filled it ($FF = was empty -> mint blank)
    cmpi.b  #$FF, d3
    bne.s   .chain_find
    move.b  last_phrase, d3                 ; blank mint searches upward from the last phrase used
.chain_find:
    bsr     find_free_phrase
    cmpi.b  #NPHRASES, d0
    bhs     .ret
    cmpi.b  #$FF, btap_src                    ; empty cell -> mint a blank phrase, fresh transpose 0
    bne.s   .chain_clone
    move.b  #0, 1(a1)
    bra.s   .chain_place
.chain_clone:
    lea     phrases, a0                      ; populated -> clone the phrase (independent copy);
    moveq   #PHRASE_SIZE, d1                 ;   keep the chain step's existing transpose
    bsr     clone_rec
.chain_place:
    move.b  d0, (a1)
    move.b  d0, last_phrase
    rts
.ins_note:
    move.b  (a1), d0
    cmpi.b  #$FF, d0
    bne.s   .audit
    move.b  last_note, d0
    move.b  d0, (a1)
    tst.b   cur_screen                      ; PHRASE -> new note inherits the last instrument
    bne.s   .audit
    move.b  last_instr, 1(a1)
.audit:
    tst.b   opt_audit                       ; AUDIT toggle: prelisten the placed note (PHRASE, stopped)
    beq.s   .audit_x
    tst.b   cur_screen                      ; PHRASE only (cur_screen 0)
    bne.s   .audit_x
    moveq   #0, d1
    move.b  (a1), d1                        ; the note just placed/kept
    cmpi.b  #$FF, d1
    beq.s   .audit_x                        ; rest cell -> nothing to audition
    moveq   #0, d2
    move.b  (1,a1), d2                      ; the cell's instrument
    bsr     audit_voice
.audit_x:
    rts

audit_note:                               ; B-tap on INSTR/FM (stopped): play C-4 of cur_instr -- explicit, ignores AUDIT
    moveq   #48, d1                          ; C-4 (note%12 = 0, octave 4)
    move.b  cur_instr, d2
    ; fall through
audit_voice:                              ; d1.b = note, d2.b = instrument -> audition on cur_chan if STOPPED
    tst.b   playing                          ;   ($FF instrument -> last_instr). Preserves all caller registers.
    bne.s   .av_ret
    movem.l d0-d7/a0-a6, -(sp)
    cmpi.b  #$FF, d2
    bne.s   .av_inst
    move.b  last_instr, d2
.av_inst:
    moveq   #0, d0
    move.b  cur_chan, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6                          ; a6 = the current track's channel state
    move.b  d1, c_note(a6)
    move.b  d2, c_instr(a6)
    bsr     note_trigger                   ; key-on (dispatches by the channel's voice type)
    cmpi.b  #1, c_type(a6)                 ; an FM/PERC audition is itself a real physical-channel warm
    bne.s   .av_armed
    moveq   #0, d0
    move.b  c_instr(a6), d0
    cmpi.w  #NINSTR, d0
    bhs.s   .av_armed
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a0
    move.b  (a0,d0.w), d0
    beq.s   .av_consume
    cmpi.b  #5, d0                          ; PERC also installs an FM operator patch
    bne.s   .av_armed
.av_consume:
    moveq   #0, d0
    move.b  c_track(a6), d0
    cmpi.w  #6, d0
    bhs.s   .av_armed
    bclr    d0, fm_pre_mask                ; don't let the older load prediction overwrite this audition
.av_armed:
    move.w  #90, audit_ctr                 ; ~1.5 s: keep engine_tick voicing it while stopped
    movem.l (sp)+, d0-d7/a0-a6
.av_ret:
    rts

mark_used_chains:                         ; purge_used[0..NCHAINS) = every chain referenced by SONG
    movem.l d0-d2/a0-a1, -(sp)
    lea     purge_used, a0
    move.w  #NCHAINS-1, d0
.muc_z:
    clr.b   (a0)+
    dbra    d0, .muc_z
    lea     song, a0
    move.w  #(NSONGROWS*NCH)-1, d0
.muc_scan:
    moveq   #0, d1
    move.b  (a0)+, d1
    cmpi.w  #NCHAINS, d1
    bhs.s   .muc_next
    lea     purge_used, a1
    st      (a1,d1.w)
.muc_next:
    dbra    d0, .muc_scan
    movem.l (sp)+, d0-d2/a0-a1
    rts

find_free_chain:                          ; d3.b=reference -> next cyclic unreferenced EMPTY chain in d0
    bsr     mark_used_chains
    moveq   #0, d0
    move.b  d3, d0
    addq.w  #1, d0
    cmpi.w  #NCHAINS, d0
    blo.s   .ffc_start
    moveq   #0, d0
.ffc_start:
    move.w  #NCHAINS-1, d2
.ffc_cand:
    lea     purge_used, a2
    tst.b   (a2,d0.w)                      ; referenced empty records are reserved, not free
    bne.s   .ffc_next
    lea     chains, a2
    move.w  d0, d1
    mulu.w  #CHAIN_SIZE, d1
    adda.w  d1, a2                          ; a2 = chain d0
    moveq   #15, d1                         ; 16 steps (phrase#, transpose)
.ffc_scan:
    cmpi.b  #$FF, (a2)                      ; a placed phrase -> chain has content, not free
    bne.s   .ffc_next
    addq.l  #2, a2
    dbra    d1, .ffc_scan
    lea     purge_used, a2
    st      (a2,d0.w)                       ; reserve it for any further allocation in this operation
    rts
.ffc_next:
    addq.w  #1, d0
    cmpi.w  #NCHAINS, d0
    blo.s   .ffc_loop
    moveq   #0, d0
.ffc_loop:
    dbra    d2, .ffc_cand
    move.w  #NCHAINS, d0
    rts

mark_used_phrases:                        ; purge_used[0..NPHRASES) = every phrase referenced by any chain
    movem.l d0-d2/a0-a1, -(sp)
    lea     purge_used, a0
    move.w  #NPHRASES-1, d0
.mup_z:
    clr.b   (a0)+
    dbra    d0, .mup_z
    lea     chains, a0
    move.w  #(NCHAINS*16)-1, d0
.mup_scan:
    moveq   #0, d1
    move.b  (a0), d1
    cmpi.w  #NPHRASES, d1
    bhs.s   .mup_next
    lea     purge_used, a1
    st      (a1,d1.w)
.mup_next:
    addq.l  #2, a0
    dbra    d0, .mup_scan
    movem.l (sp)+, d0-d2/a0-a1
    rts

find_free_phrase:                         ; d3.b=reference -> next cyclic unreferenced EMPTY phrase in d0
    bsr     mark_used_phrases
find_free_phrase_marked:                  ; same, using/reserving the current purge_used map
    moveq   #0, d0
    move.b  d3, d0
    addq.w  #1, d0
    cmpi.w  #NPHRASES, d0
    blo.s   .ffp_start
    moveq   #0, d0
.ffp_start:
    move.w  #NPHRASES-1, d2
.ffp_cand:
    lea     purge_used, a2
    tst.b   (a2,d0.w)
    bne.s   .ffp_next
    lea     phrases, a2
    move.w  d0, d1
    lsl.w   #6, d1                          ; * PHRASE_SIZE (64)
    adda.w  d1, a2                          ; a2 = phrase d0
    moveq   #15, d1                         ; 16 rows (note, instr, cmd, prm)
.ffp_scan:
    cmpi.b  #$FF, (a2)                      ; a note present -> not empty
    bne.s   .ffp_next
    tst.b   (2,a2)                          ; a command present -> not empty
    bne.s   .ffp_next
    addq.l  #4, a2
    dbra    d1, .ffp_scan
    lea     purge_used, a2
    st      (a2,d0.w)
    rts
.ffp_next:
    addq.w  #1, d0
    cmpi.w  #NPHRASES, d0
    blo.s   .ffp_loop
    moveq   #0, d0
.ffp_loop:
    dbra    d2, .ffp_cand
    move.w  #NPHRASES, d0
    rts

; clone a pool record (SLIM byte-copy): a0 = pool base, d1 = record size, d3 = src index,
; d0 = dst index. Copies record d3 -> record d0. Preserves d0/d3 and the caller's a1 (saves
; d1-d2/a0-a1). For a chain this shares its phrases (SLIM); a phrase copy is self-contained.
clone_rec:
    movem.l d1-d2/a0-a1, -(sp)
    move.l  a0, a1                          ; a1 = pool base (dst)
    moveq   #0, d2
    move.b  d3, d2
    mulu.w  d1, d2
    adda.w  d2, a0                          ; a0 = src record
    moveq   #0, d2
    move.b  d0, d2
    mulu.w  d1, d2
    adda.w  d2, a1                          ; a1 = dst record
    subq.w  #1, d1
.cr_loop:
    move.b  (a0)+, (a1)+
    dbra    d1, .cr_loop
    movem.l (sp)+, d1-d2/a0-a1
    rts

; --- DEEP chain clone (CLON = DEEP): clone each unique phrase once, preserving aliases ---
chain_unique_phrase_count:                ; d3 = chain index -> d1 = unique non-$FF phrase refs. preserves d3.
    movem.l d0/d2/d4-d5/a2-a3, -(sp)
    lea     chains, a2
    moveq   #0, d2
    move.b  d3, d2
    mulu.w  #CHAIN_SIZE, d2
    adda.w  d2, a2                          ; a2/a3 = source chain base/current row
    move.l  a2, a3
    moveq   #0, d1
    moveq   #0, d2                          ; current row index
.cupc:
    moveq   #0, d4
    move.b  (a3), d4                        ; source phrase identity (contents are irrelevant)
    cmpi.b  #$FF, d4
    beq.s   .cupc_n
    moveq   #0, d5                          ; repeated earlier in this chain?
.cupc_prev:
    cmp.w   d2, d5
    bhs.s   .cupc_new                       ; no earlier match -> one unique phrase
    move.w  d5, d0
    add.w   d0, d0                          ; prior row * 2
    cmp.b   (a2,d0.w), d4
    beq.s   .cupc_n
    addq.w  #1, d5
    bra.s   .cupc_prev
.cupc_new:
    addq.w  #1, d1
.cupc_n:
    addq.l  #2, a3                          ; next step (phrase#, transpose)
    addq.w  #1, d2
    cmpi.w  #16, d2
    blo.s   .cupc
    movem.l (sp)+, d0/d2/d4-d5/a2-a3
    rts

count_free_phrases:                       ; -> d1 = unreferenced empty phrases. preserves d3/d4.
    movem.l d2/d3/d4/d5/a2, -(sp)
    bsr     mark_used_phrases
    moveq   #0, d4                          ; running count
    moveq   #0, d2                          ; phrase index
.cfp:
    lea     purge_used, a2
    tst.b   (a2,d2.w)
    bne.s   .cfp_used                       ; referenced empty phrase is unavailable
    lea     phrases, a2
    move.w  d2, d3
    lsl.w   #6, d3                          ; * PHRASE_SIZE
    adda.w  d3, a2
    moveq   #15, d5                         ; 16 rows
.cfp_scan:
    cmpi.b  #$FF, (a2)                      ; a note -> not empty
    bne.s   .cfp_used
    tst.b   (2,a2)                          ; a command -> not empty
    bne.s   .cfp_used
    addq.l  #4, a2
    dbra    d5, .cfp_scan
    addq.w  #1, d4                          ; all 16 rows empty -> a free phrase
.cfp_used:
    addq.w  #1, d2
    cmpi.w  #NPHRASES, d2
    blo.s   .cfp
    move.w  d4, d1
    movem.l (sp)+, d2/d3/d4/d5/a2
    rts

deep_chain_phrases:                       ; d3=source chain, d0=clone -> clone unique phrases + preserve aliases.
    movem.l d0-d7/a0/a2-a5, -(sp)
    bsr     mark_used_phrases               ; one map for the whole deep clone; each allocation reserves its result
    lea     chains, a4
    moveq   #0, d1
    move.b  d3, d1
    mulu.w  #CHAIN_SIZE, d1
    adda.w  d1, a4                          ; a4 = source chain base (find_free_phrase clobbers a2)
    lea     chains, a5
    moveq   #0, d1
    move.b  d0, d1
    mulu.w  #CHAIN_SIZE, d1
    adda.w  d1, a5                          ; a5 = cloned chain base
    moveq   #0, d7                          ; current row index
.dcp:
    move.w  d7, d6
    add.w   d6, d6                          ; current row byte offset
    moveq   #0, d4
    move.b  (a4,d6.w), d4                  ; original phrase number for this row
    cmpi.b  #$FF, d4
    beq.s   .dcp_n
    moveq   #0, d5                          ; find the same source phrase in an earlier row
.dcp_prev:
    cmp.w   d7, d5
    bhs.s   .dcp_new
    move.w  d5, d1
    add.w   d1, d1                          ; prior row byte offset
    cmp.b   (a4,d1.w), d4
    bne.s   .dcp_prev_n
    move.b  (a5,d1.w), d2                  ; reuse that row's already-created clone
    move.b  d2, (a5,d6.w)
    bra.s   .dcp_n
.dcp_prev_n:
    addq.w  #1, d5
    bra.s   .dcp_prev
.dcp_new:
    move.b  d4, d3                          ; first occurrence: allocate and copy this source phrase once
    bsr     find_free_phrase_marked        ; d0 = a free phrase near d3 (pre-check guarantees enough)
    cmpi.b  #NPHRASES, d0
    bhs.s   .dcp_n                          ; safety: none free -> leave it shared
    lea     phrases, a0
    moveq   #PHRASE_SIZE, d1
    bsr     clone_rec                       ; copy phrases[d3] -> phrases[d0]
    move.b  d0, (a5,d6.w)                   ; repoint first occurrence; later aliases reuse this number
.dcp_n:
    addq.w  #1, d7
    cmpi.w  #16, d7
    blo     .dcp
    movem.l (sp)+, d0-d7/a0/a2-a5
    rts

chk_dbltap:                               ; a1 = field addr -> d2.b = 1 if this is a 2nd B-tap on the
    moveq   #0, d2                         ; same cell within DBLTAP_FRAMES, else 0. Records this tap.
    move.l  a1, d0
    cmp.l   btap_addr, d0
    bne.s   .ct_rec
    move.w  g_ticks, d0
    sub.w   btap_frame, d0
    cmpi.w  #DBLTAP_FRAMES, d0
    bhi.s   .ct_rec
    moveq   #1, d2
    bra.s   .ct_rec2                        ; double tap -> keep btap_src from the first tap
.ct_rec:
    move.b  (a1), btap_src                  ; first tap -> the cell's value before this tap edits it (mint/clone source)
.ct_rec2:
    move.l  a1, btap_addr
    move.w  g_ticks, btap_frame
    rts


; Read pad 1 -> d0.b = St C B A R L D U (active high), and pad6_raw = ----MZYX.
; The first pair is the ordinary 3-button-compatible read. Three more TH pulses enter
; the MK-1653 extended phase: third-low returns 0000, fourth-high returns MXYZ, and
; fourth-low returns 1111. That final signature prevents a 3-button pad (or no pad)
; from fabricating X/Y/Z. TH is left high so the controller's timeout resets the phase.
pad_read:
    clr.b   pad6_raw
    move.b  #$40, IO_DATA1               ; TH=1
    nop
    nop
    move.b  IO_DATA1, d1                 ; U D L R B C
    move.b  #$00, IO_DATA1               ; TH=0
    nop
    nop
    move.b  IO_DATA1, d2                 ; . . . . A St
    move.b  #$40, IO_DATA1               ; second high (pulse 1)
    nop
    nop
    move.b  #$00, IO_DATA1               ; second low
    nop
    nop
    move.b  #$40, IO_DATA1               ; third high (pulse 2)
    nop
    nop
    move.b  #$00, IO_DATA1               ; third low: 6-button ID = xxxx0000
    nop
    nop
    move.b  IO_DATA1, d3
    move.b  #$40, IO_DATA1               ; fourth high (pulse 3): xxxxMXYZ
    nop
    nop
    move.b  IO_DATA1, d4
    move.b  #$00, IO_DATA1               ; fourth low: 6-button ID = xxxx1111
    nop
    nop
    move.b  IO_DATA1, d5
    move.b  #$40, IO_DATA1               ; leave TH high (idle timeout resets the pad)
    move.b  d3, d6                        ; require both halves of the 6-button signature
    andi.b  #$0F, d6
    bne.s   .no6
    move.b  d5, d6
    andi.b  #$0F, d6
    cmpi.b  #$0F, d6
    bne.s   .no6
    not.b   d4                            ; external nibble is MXYZ, active low
    andi.b  #$0F, d4
    move.b  d4, d6                        ; internal nibble is MZYX: swap external Z/X bits
    andi.b  #$0A, d6                      ; preserve MODE(bit3) + Y(bit1)
    btst    #2, d4                        ; external X -> internal bit0
    beq.s   .p6_nx
    bset    #0, d6
.p6_nx:
    btst    #0, d4                        ; external Z -> internal bit2
    beq.s   .p6_nz
    bset    #2, d6
.p6_nz:
    move.b  d6, pad6_raw
.no6:
    not.b   d1
    not.b   d2
    moveq   #0, d0
    move.b  d1, d0
    andi.b  #$0F, d0                     ; U D L R
    btst    #4, d1                        ; B -> bit5
    beq.s   .b
    bset    #5, d0
.b:
    btst    #5, d1                        ; C -> bit6
    beq.s   .c
    bset    #6, d0
.c:
    btst    #4, d2                        ; A -> bit4
    beq.s   .a
    bset    #4, d0
.a:
    btst    #5, d2                        ; Start -> bit7
    beq.s   .s
    bset    #7, d0
.s:
    rts

; Debounce six-button extras with the same immediate-press / confirmed-release policy as
; the standard pad. X toggles explicit mute, Y toggles membership in the solo set, and Z
; clears both masks. MODE is deliberately unassigned. Mixer gestures never replace C+B.
pad6_tick:
    movem.l d0-d7/a0-a6, -(sp)
    move.b  pad6_raw, d0
    move.b  pad6_last, d1                  ; previous raw sample
    move.b  d0, pad6_last
    move.b  pad6_stab, d2
    move.b  d2, d7                         ; old stable state for edge detection
    or.b    d0, d1                         ; raw high now or on previous frame
    and.b   d1, d2                         ; confirm releases over two frames
    or.b    d0, d2                         ; presses become stable immediately
    move.b  d2, pad6_stab
    not.b   d7
    and.b   d2, d7                         ; d7 = stable press edges
    btst    #2, d7                         ; Z has priority: clear all mute/solo state
    beq.s   .p6t_x
    bsr     mix_clear
    bra.s   .p6t_done
.p6t_x:
    btst    #0, d7                         ; X = toggle mute on current track
    beq.s   .p6t_y
    bsr     mix_toggle_mute
    bra.s   .p6t_done
.p6t_y:
    btst    #1, d7                         ; Y = toggle solo on current track
    beq.s   .p6t_done
    bsr     mix_toggle_solo
.p6t_done:
    movem.l (sp)+, d0-d7/a0-a6
    rts

; ---- transient six-button track mixer -------------------------------------------------------
; mix_mute and mix_solo are session state, intentionally outside the song save image. Multiple
; Y-solos can coexist. Explicit mute wins over solo. All ten sequencers keep advancing; these
; masks only gate writes to the sound chips.
mix_effective:                            ; -> d0.w = tracks currently allowed to sound; clobbers d1
    move.w  mix_solo, d0
    bne.s   .me_solo
    move.w  #$03FF, d0
.me_solo:
    move.w  mix_mute, d1
    not.w   d1
    and.w   d1, d0
    andi.w  #$03FF, d0
    rts

mix_cursor_track:                         ; -> d0 = SONG column, otherwise current channel context
    moveq   #0, d0
    move.b  cur_chan, d0
    cmpi.b  #SCR_SONG, cur_screen
    bne.s   .mct_ok
    move.b  cur_col, d0
.mct_ok:
    cmpi.w  #NCH, d0                      ; defensive clamp for non-grid cursor layouts
    blo.s   .mct_ret
    moveq   #0, d0
.mct_ret:
    rts

mix_toggle_mute:
    bsr     mix_effective
    move.w  d0, d6                        ; old effective mask
    bsr     mix_cursor_track
    moveq   #1, d1
    lsl.w   d0, d1
    eor.w   d1, mix_mute
    bra.s   mix_apply

mix_toggle_solo:
    bsr     mix_effective
    move.w  d0, d6                        ; old effective mask
    bsr     mix_cursor_track
    moveq   #1, d1
    lsl.w   d0, d1
    eor.w   d1, mix_solo
    bra.s   mix_apply

mix_clear:
    bsr     mix_effective
    move.w  d0, d6                        ; old effective mask
    clr.w   mix_mute
    clr.w   mix_solo

mix_apply:                                ; d6.w = prior effective mask
    bsr     mix_effective
    move.w  d0, d7                        ; new effective mask
    move.w  d6, d5
    not.w   d5
    and.w   d7, d5                        ; d5 = newly audible tracks
    move.w  d7, d4
    not.w   d4
    and.w   d6, d4                        ; d4 = newly muted tracks
    moveq   #0, d3
    move.b  mix_dac_owner, d3
    cmpi.b  #$FF, d3
    beq.s   .ma_rearm
    btst    d3, d4                        ; the current logical DAC owner just became inaudible
    beq.s   .ma_rearm
    bsr     mix_dac_park                  ; stop hardware now; a WAVE keeps advancing silently
    tst.b   wave_on
    bne.s   .ma_rearm
    move.b  #$FF, mix_dac_owner           ; a one-shot KIT sample cannot resume after unmute
.ma_rearm:
    moveq   #0, d3
    lea     ch_state, a6
.ma_loop:
    btst    d3, d5
    beq.s   .ma_next
    cmpi.b  #1, c_type(a6)
    beq.s   .ma_fm
    move.w  #$FFFF, c_shadowp(a6)         ; PSG resumes at its current pitch and volume
    move.b  #$FF, c_shadowa(a6)
    bra.s   .ma_next
.ma_fm:
    clr.b   c_kshadow(a6)                 ; held FM resumes; a pending note trigger retains its patch/freq
.ma_next:
    lea     CHSIZE(a6), a6
    addq.w  #1, d3
    cmpi.w  #NCH, d3
    bne.s   .ma_loop
    move.b  #1, vdirty
    rts

mix_is_audible:                           ; a6 = channel -> d0 = 1 audible / 0 muted; clobbers d1-d2
    bsr     mix_effective
    move.w  d0, d1
    moveq   #0, d2
    move.b  c_track(a6), d2
    moveq   #0, d0
    btst    d2, d1
    beq.s   .mia_ret
    moveq   #1, d0
.mia_ret:
    rts

mix_dac_park:                             ; stop DAC hardware without discarding a WAVE's logical state
    move.w  #$0100, Z80_BUSREQ
.mdp_w:
    btst    #0, Z80_BUSREQ
    bne.s   .mdp_w
    addq.b  #1, Z80_RAM+$1FF4
    move.w  #$0000, Z80_BUSREQ
    rts

; grid cell highlight: d6 = row, d5 = col -> d4 = $60 if highlighted, else 0. In block-select mode
; the whole box (anchor <-> cursor) lights; otherwise just the cursor cell. Preserves d0-d3.
cell_hl:
    movem.l d0-d3, -(sp)
    moveq   #0, d4
    tst.b   sel_active
    bne.s   .ch_box
    move.b  cur_row, d0                    ; normal: the cursor cell
    cmp.b   d6, d0
    bne.s   .ch_done
    move.b  cur_col, d0
    cmp.b   d5, d0
    bne.s   .ch_done
    moveq   #$60, d4
    bra.s   .ch_done
.ch_box:
    move.b  sel_row0, d0                   ; row within [min,max] of anchor/cursor?
    move.b  cur_row, d1
    cmp.b   d1, d0
    bls.s   .ch_r
    exg     d0, d1
.ch_r:
    cmp.b   d6, d0                          ; min > d6 -> outside
    bhi.s   .ch_done
    cmp.b   d1, d6                          ; d6 > max -> outside
    bhi.s   .ch_done
    move.b  sel_col0, d2                   ; col within [min,max]?
    move.b  cur_col, d3
    cmp.b   d3, d2
    bls.s   .ch_c
    exg     d2, d3
.ch_c:
    cmp.b   d5, d2
    bhi.s   .ch_done
    cmp.b   d3, d5
    bhi.s   .ch_done
    moveq   #$60, d4
.ch_done:
    movem.l (sp)+, d0-d3
    rts

; ============================================================
; render TABLE grid: 16 rows of cur_table's signed arp offset
; ============================================================
render_table:                             ; V(vol) TSP(transpose) CMD(cmd+prm), SMSGGDJ-style
    bsr     sanitize_cur_table             ; render and playhead lookup must stay within tbl_ram
    moveq   #3, d3                          ; TBL selector field (cur_row 0): "TBL ##" at row 3
    moveq   #1, d4
    lea     str_tbl, a1
    bsr     print_at
    move.l  #$418A0003, (a0)               ; table # at row 3 col 5
    move.b  cur_table, d3
    moveq   #0, d4
    tst.b   cur_row                         ; cur_row 0 -> highlight the TBL selector
    bne.s   .rt_nsel
    moveq   #$60, d4
.rt_nsel:
    bsr     draw_hex2
    moveq   #0, d6                         ; table rows 0-15 (cursor rows 1-16)
.tr:
    bsr     draw_rowhdr                    ; row number + playhead at the left
    moveq   #0, d5                         ; column 0-3 (vol, arp, cmd, prm)
.tc:
    lea     table_scol, a1                 ; VDP addr at (GRID_TOP+row, table_scol[col])
    move.b  (a1,d5.w), d7
    moveq   #0, d0
    move.w  d6, d0
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    andi.w  #$00FF, d7
    add.w   d7, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     tbl_ram, a1                    ; a1 -> the row's 4 bytes (vol,arp,cmd,prm)
    moveq   #0, d0
    move.b  cur_table, d0
    lsl.w   #6, d0
    move.w  d6, d1
    lsl.w   #2, d1
    add.w   d1, d0
    adda.w  d0, a1
    moveq   #0, d4                         ; highlight if cursor on this cell
    move.b  cur_row, d0
    subq.b  #1, d0                          ; cur_row 1-16 -> table rows 0-15 (row 0 = TBL selector)
    cmp.b   d6, d0
    bne.s   .tnh
    move.b  cur_col, d0
    cmp.b   d5, d0
    bne.s   .tnh
    moveq   #$60, d4
.tnh:
    move.b  d5, d0
    beq.s   .tvol                          ; col 0 = volume (1 char, "-" = no change)
    cmpi.b  #t_tsp, d0
    beq.s   .tpit                          ; col 1 = TSP (2 hex)
    cmpi.b  #t_cmd, d0
    beq.s   .tcmd                          ; col 2 = command letter
    tst.b   (t_cmd,a1)                     ; col 3 = PRM: dashes when no command
    beq.s   .tdash2
    move.b  (t_prm,a1), d3
    bsr     draw_hex2
    bra.s   .tadv
.tvol:
    move.b  (t_vol,a1), d3
    cmpi.b  #$FF, d3
    beq.s   .tdash1                        ; $FF = no change -> "-"
    andi.w  #$000F, d3
    lea     hexd, a2
    move.b  (a2,d3.w), d0
    andi.w  #$00FF, d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    bra.s   .tadv
.tpit:
    move.b  (t_tsp,a1), d3
    bsr     draw_hex2
    bra.s   .tadv
.tcmd:
    move.b  (t_cmd,a1), d3
    bsr     draw_cmd
    bra.s   .tadv
.tdash2:
    move.w  #'-', d0                       ; PRM: 2 dashes
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
    bra.s   .tadv
.tdash1:
    move.w  #'-', d0                       ; V: 1 dash
    add.w   d4, d0
    move.w  d0, VDP_DATA
.tadv:
    addq.w  #1, d5
    cmpi.w  #4, d5
    bne     .tc
    addq.w  #1, d6
    cmpi.w  #TBL_ROWS, d6
    bne     .tr
    rts

; ============================================================
; render PHRASE grid (phrase 0)
; ============================================================
render_phrase:
    moveq   #0, d6
.rl:
    bsr     draw_rowhdr
    moveq   #0, d5
.cl:
    bsr     cell_hl
    bsr     render_field
    addq.b  #1, d5
    cmpi.b  #4, d5
    bne.s   .cl
    addq.b  #1, d6
    cmpi.b  #16, d6
    bne.s   .rl
    rts

render_field:
    movem.l d5-d6/a1-a2, -(sp)
    lea     field_scol, a1
    move.b  (a1,d5.w), d7
    moveq   #0, d0
    move.w  d6, d0
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    andi.w  #$00FF, d7
    add.w   d7, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     phrases, a2                   ; a2 -> cur_phrase's row (note,instr,cmd,prm)
    moveq   #0, d0
    move.b  cur_phrase, d0
    lsl.w   #6, d0
    adda.w  d0, a2
    move.w  d6, d2
    lsl.w   #2, d2
    adda.w  d2, a2
    move.b  d5, d0
    beq.s   .note
    cmpi.b  #1, d0
    beq.s   .instr
    cmpi.b  #2, d0
    beq.s   .cmd
    tst.b   (2,a2)                         ; PRM: dashes when there's no command
    beq.s   .dash2
    move.b  (3,a2), d3
    bsr     draw_hex2
    bra.s   .done
.instr:
    cmpi.b  #$FF, (a2)                     ; IN: dashes on a rest row (no note)
    beq.s   .dash2
    move.b  (1,a2), d3
    bsr     draw_hex2
    bra.s   .done
.note:
    move.b  (a2), d3
    bsr     draw_note
    bra.s   .done
.cmd:
    move.b  (2,a2), d3
    bsr     draw_cmd
    bra.s   .done
.dash2:
    move.w  #'-', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
.done:
    movem.l (sp)+, d5-d6/a1-a2
    rts

; ============================================================
; render CHAIN grid: 16 steps x (phrase#, transpose) of cur_chain
; ============================================================
render_chain:
    moveq   #0, d6
.rl:
    bsr     draw_rowhdr
    moveq   #0, d5
.cl:
    bsr     cell_hl
    bsr     render_cfield
    addq.b  #1, d5
    cmpi.b  #2, d5
    bne.s   .cl
    addq.b  #1, d6
    cmpi.b  #16, d6
    bne.s   .rl
    rts

render_cfield:                            ; d5=field(0=PH,1=TR), d6=row, d4=cursor off
    movem.l d4-d6/a1-a2, -(sp)
    lea     chain_scol, a1
    move.b  (a1,d5.w), d7
    moveq   #0, d0
    move.w  d6, d0
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    andi.w  #$00FF, d7
    add.w   d7, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     chains, a2                     ; chains[cur_chain] + row*2
    moveq   #0, d0
    move.b  cur_chain, d0
    lsl.w   #5, d0
    adda.w  d0, a2
    move.w  d6, d2
    add.w   d2, d2
    move.b  (a2,d2.w), d0                  ; step's phrase# (empty if $FF)
    cmpi.b  #$FF, d0
    beq.s   .empty                         ; empty step -> both fields "--"
    moveq   #0, d1
    move.b  d5, d1
    add.w   d1, d2
    move.b  (a2,d2.w), d3
    bsr     draw_hex2
    bra.s   .done
.empty:
    move.w  #'-', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
.done:
    movem.l (sp)+, d4-d6/a1-a2
    rts

clear_grid:                               ; a0=VDP_CTRL; blank header + grid + envelope (3..24)
    moveq   #0, d2
.row:
    moveq   #0, d0
    move.w  d2, d0
    addi.w  #3, d0                         ; from row 3 (header)
    lsl.w   #6, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #40-1, d3                      ; cols 0-39 (full width: also wipes the splash band in the
.col:                                          ;   status column 34-39; the status panel redraws it)
    move.w  #' ', VDP_DATA
    dbra    d3, .col
    addq.w   #1, d2
    cmpi.w  #25, d2                        ; rows 3..27 (canvas + OP labels + the INSTR hint row)
    bne.s   .row
    rts

; draw a row's left edge: col1 = row# hex, col2 = space, col3 = playhead triangle
; (col3 sits directly left of the first data column at col4)
draw_rowhdr:                              ; d6 = row; a0 = VDP_CTRL
    moveq   #0, d3                        ; d3 = effective row (SONG adds page*16)
    cmpi.b  #SCR_SONG, cur_screen
    bne.s   .rh_d6
    move.b  song_page, d3
    lsl.w   #4, d3
.rh_d6:
    add.w   d6, d3
    moveq   #0, d0
    move.w  d6, d0
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    addq.w  #1, d0                        ; col1
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    cmpi.b  #SCR_SONG, cur_screen          ; SONG: 2-digit absolute row (00..EF) at col1-2
    bne.s   .rh_single
    moveq   #0, d4
    bsr     draw_hex2                       ; draws d3 (preserves d3/d1), advances to col3
    bra.s   .rh_ph
.rh_single:
    move.w  d3, d0                        ; col1 1-digit row# + col2 space
    lea     hexd, a1
    andi.w  #$000F, d0
    move.b  (a1,d0.w), d0
    andi.w  #$00FF, d0
    move.w  d0, VDP_DATA
    move.w  #' ', VDP_DATA
.rh_ph:
    move.w  #$20, d1                      ; col3 playhead (triangle or space)
    move.b  play_row, d0
    cmp.b   d3, d0
    bne.s   .nm
    move.w  #$1F, d1
.nm:
    move.w  d1, VDP_DATA
    rts

; TABLE playhead: redraw just the 16 row-header playhead cells (col 3) each frame so it tracks
; c_trow as the table arps (the full table only re-renders on eng_adv -- too slow). a0 = VDP_CTRL.
render_table_playhead:
    bsr     get_playrow
    move.b  d0, play_row
    moveq   #0, d6
.rtp:
    moveq   #0, d0
    move.w  d6, d0
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    addi.w  #3, d0                          ; col 3 (the playhead column)
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  #$20, d1                        ; space
    move.b  play_row, d0
    cmp.b   d6, d0
    bne.s   .rtpn
    move.w  #$1F, d1                        ; playhead triangle
.rtpn:
    move.w  d1, VDP_DATA
    addq.w  #1, d6
    cmpi.w  #16, d6
    bne.s   .rtp
    rts

; compute the playhead row for the current screen -> d0 ($FF if not shown)
get_playrow:                              ; shared single playhead (PHRASE/CHAIN only)
    tst.b   playing
    beq     .none
    move.b  cur_screen, d1
    beq     .phrase
    cmpi.b  #SCR_CHAIN, d1
    beq     .chain
    cmpi.b  #SCR_TABLE, d1                 ; TABLE: the playing table's current row (c_trow)
    beq     .table
    bra     .none                          ; SONG uses per-track markers; others none
.phrase:                                  ; row of a channel playing cur_phrase
    moveq   #0, d2
    move.b  cur_phrase, d2
    lsl.w   #6, d2
    lea     phrases, a1
    adda.w  d2, a1
    lea     ch_state, a6
    moveq   #NCH-1, d2
.pl:
    cmpi.b  #$FF, c_chain(a6)             ; skip inactive channels (parked on phrase 0, row 15)
    beq.s   .pnext
    movea.l c_phrase(a6), a2
    cmpa.l  a1, a2
    beq.s   .pf
.pnext:
    lea     CHSIZE(a6), a6
    dbra    d2, .pl
    bra     .none
.pf:
    move.b  c_row(a6), d0
    rts
.chain:                                   ; step of a channel playing cur_chain
    move.b  cur_chain, d3
    cmpi.b  #3, play_mode                  ; all-chain audition: prefer the selected track's phase even
    bne.s   .ch_scan                       ; when another track happens to reuse the displayed chain
    moveq   #0, d0
    move.b  cur_chan, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
    cmp.b   c_chain(a6), d3
    bne.s   .ch_scan
    move.b  c_cstep(a6), d0
    rts
.ch_scan:
    lea     ch_state, a6
    moveq   #NCH-1, d2
.cl:
    move.b  c_chain(a6), d0
    cmp.b   d3, d0
    beq.s   .cf
    lea     CHSIZE(a6), a6
    dbra    d2, .cl
    bra     .none
.cf:
    move.b  c_cstep(a6), d0
    rts
.table:                                   ; row of a channel currently playing cur_table
    move.b  cur_table, d3
    lea     ch_state, a6
    moveq   #NCH-1, d2
.tbl_l:
    cmpi.b  #$FF, c_chain(a6)             ; skip inactive channels
    beq.s   .tbl_n
    move.b  c_tbl(a6), d0
    cmp.b   d3, d0
    beq.s   .tbl_f
.tbl_n:
    lea     CHSIZE(a6), a6
    dbra    d2, .tbl_l
    bra     .none
.tbl_f:
    move.b  c_trow(a6), d0
    rts
.none:
    moveq   #-1, d0                       ; $FF -> no row matches
    rts

; CHAIN contextual-start warning at row 1, cols 23-34. A manually flipped chain has no
; unambiguous all-track SONG origin, so Start refuses it rather than launching unrelated data.
render_chain_context_status:
    movem.l d0-d4/a1, -(sp)
    move.l  #$40AE0003, (a0)               ; row 1, col 23
    moveq   #12-1, d0
.rccs_blank:
    move.w  #' ', VDP_DATA
    dbra    d0, .rccs_blank
    cmpi.b  #CHAIN_NO_LINK, song_edit_msg
    bne.s   .rccs_done
    moveq   #1, d3
    moveq   #23, d4
    lea     str_no_song_link, a1
    bsr     print_at
.rccs_done:
    movem.l (sp)+, d0-d4/a1
    rts

; ============================================================
; render SONG grid: 16 rows x NCH track columns of chain#s
; ============================================================
render_song:
    moveq   #0, d6
.rl:
    bsr     draw_rowhdr
    moveq   #0, d5
.cl:
    bsr     cell_hl
    bsr     render_sfield
    addq.b  #1, d5
    cmpi.b  #NCH, d5
    bne.s   .cl
    addq.b  #1, d6
    cmpi.b  #16, d6
    bne.s   .rl
    rts

; Provisional structural-edit warning at SONG row 1, cols 23-32. The field is always
; erased before drawing so expiry and successful operations cannot leave stale text.
render_song_edit_status:
    movem.l d0-d4/a1, -(sp)
    move.l  #$40AE0003, (a0)               ; row 1, col 23
    moveq   #10-1, d0
.rses_blank:
    move.w  #' ', VDP_DATA
    dbra    d0, .rses_blank
    move.b  song_edit_msg, d0
    beq.s   .rses_done
    cmpi.b  #SONG_EDIT_CUT_FIRST, d0
    bne.s   .rses_room
    lea     str_cut_first, a1
    bra.s   .rses_draw
.rses_room:
    cmpi.b  #SONG_EDIT_NO_ROOM, d0
    bne.s   .rses_clip
    lea     str_no_room, a1
    bra.s   .rses_draw
.rses_clip:
    cmpi.b  #SONG_EDIT_NO_CLIP, d0
    bne.s   .rses_stop
    lea     str_no_clip, a1
    bra.s   .rses_draw
.rses_stop:
    lea     str_stop_first, a1
.rses_draw:
    moveq   #1, d3
    moveq   #23, d4
    bsr     print_at
.rses_done:
    movem.l (sp)+, d0-d4/a1
    rts

; SONG track-status markers (row 3), one per track just right of its F1../NO label.
; Priority: CONT bridge '>', explicit mute 'M', solo 'S', CONT flag '*', then blank.
; One glyph per track -- not down the whole column. a0 = VDP_CTRL.
CONT_HDRROW equ 3
render_cont_hdr:
    movem.l d0-d2/a1-a2, -(sp)
    moveq   #0, d2                          ; track 0..NCH-1
.chl:
    lea     song_scol, a1                  ; VDP addr -> (row 3, song_scol[track]+2)
    moveq   #0, d0
    move.b  (a1,d2.w), d0
    addq.w  #2, d0                          ; the gap column just past the 2-char track label
    move.w  #CONT_HDRROW*64, d1
    add.w   d1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  d2, d1                          ; channel = ch_state + track*CHSIZE
    mulu.w  #CHSIZE, d1
    lea     ch_state, a2
    adda.w  d1, a2
    move.w  #$20, d0                        ; default = blank (clears a toggled-off marker)
    cmpi.b  #CONT_BRIDGE, c_chain(a2)      ; bridging right now -> '>'
    bne.s   .ch_flag
    move.w  #'>', d0
    bra.s   .ch_put
.ch_flag:
    move.w  mix_mute, d1                    ; explicit X-mute wins over a Y-solo marker
    btst    d2, d1
    beq.s   .ch_solo
    move.w  #'M', d0
    bra.s   .ch_put
.ch_solo:
    move.w  mix_solo, d1                    ; Y-solo member -> 'S'
    btst    d2, d1
    beq.s   .ch_cont
    move.w  #'S', d0
    bra.s   .ch_put
.ch_cont:
    move.w  cont_mask, d1                   ; flagged to carry -> '*'
    btst    d2, d1
    beq.s   .ch_put
    move.w  #'*', d0
.ch_put:
    move.w  d0, VDP_DATA
    addq.b  #1, d2
    cmpi.b  #NCH, d2
    bne.s   .chl
    movem.l (sp)+, d0-d2/a1-a2
    rts

; live "now playing" note readout under each SONG track (row 23). a0 = VDP_CTRL.
render_song_playing:
    movem.l d3-d7/a1-a2, -(sp)
    moveq   #0, d5                          ; track 0-9
.spl:
    lea     song_scol, a1                  ; VDP addr -> (row 23, song_scol[track])
    move.b  (a1,d5.w), d7
    moveq   #0, d0
    move.w  #23, d0
    lsl.w   #6, d0
    andi.w  #$00FF, d7
    add.w   d7, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  d5, d1                          ; channel = ch_state + track*CHSIZE
    mulu.w  #CHSIZE, d1
    lea     ch_state, a2
    adda.w  d1, a2
    bsr     draw_play_slot
    addq.b  #1, d5
    cmpi.b  #NCH, d5
    bne.s   .spl
    movem.l (sp)+, d3-d7/a1-a2
    rts

; draw the compact now-playing note for channel a2 at the VDP write pos (3 chars),
; or "-- " when stopped / idle / no current note.
draw_play_slot:
    tst.b   playing
    beq.s   .psdash
    cmpi.b  #$FF, c_chain(a2)
    beq.s   .psdash
    move.b  c_note(a2), d3
    cmpi.b  #$FF, d3
    beq.s   .psdash
    bra     draw_note_compact               ; tail-call: emits 3 chars + rts
.psdash:
    move.w  #'-', d0                        ; "-- " (no note playing on this track)
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
    move.w  #' ', d0
    move.w  d0, VDP_DATA
    rts

; single now-playing note for the current track (cur_chan) -- PHRASE/CHAIN, row 23 col 4.
render_track_playing:
    movem.l d3/a1-a2, -(sp)
    moveq   #0, d0                          ; VDP addr -> (row 23, col 4)
    move.w  #23, d0
    lsl.w   #6, d0
    addq.w  #4, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #0, d1
    move.b  cur_chan, d1
    mulu.w  #CHSIZE, d1
    lea     ch_state, a2
    adda.w  d1, a2
    bsr     draw_play_slot
    movem.l (sp)+, d3/a1-a2
    rts

render_sfield:                            ; d5=track col, d6=row, d4=cursor off
    movem.l d4-d6/a1-a2, -(sp)
    lea     song_scol, a1
    move.b  (a1,d5.w), d7
    subq.b  #1, d7                          ; marker column (one left of the chain#)
    moveq   #0, d0
    move.w  d6, d0
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    andi.w  #$00FF, d7
    add.w   d7, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  #$20, d0                       ; per-track playhead marker (this column)
    tst.b   playing
    beq.s   .nomark
    move.w  d5, d1                          ; channel = ch_state + col*CHSIZE
    mulu.w  #CHSIZE, d1
    lea     ch_state, a2
    adda.w  d1, a2
    cmpi.b  #$FF, c_chain(a2)              ; inactive channel -> no marker
    beq.s   .nomark
    move.b  c_songpos(a2), d1
    moveq   #0, d2                          ; actual row = song_page*16 + on-screen row
    move.b  song_page, d2
    lsl.w   #4, d2
    add.w   d6, d2
    cmp.b   d2, d1                          ; c_songpos == actual row?
    bne.s   .nomark
    move.w  #$1F, d0                        ; triangle
    tst.b   proj_mode                      ; LIVE + this track queued to stop at chain end -> show X instead
    beq.s   .nomark
    lea     live_when, a2
    moveq   #0, d1
    move.b  d5, d1
    cmpi.b  #3, (a2,d1.w)
    bne.s   .nomark
    move.w  #'X', d0
.nomark:
    move.w  d0, VDP_DATA                    ; playhead / X / blank -- CONT cues now live on the header (render_cont_hdr)
    lea     song, a2                       ; chain# at song[(page*16+row)*NCH + col]
    moveq   #0, d2
    move.b  song_page, d2
    lsl.w   #4, d2
    add.w   d6, d2
    mulu.w  #NCH, d2
    moveq   #0, d1
    move.b  d5, d1
    add.w   d1, d2
    move.b  (a2,d2.w), d3
    cmpi.b  #$FF, d3                        ; empty cell -> "--"
    beq.s   .empty
    bsr     draw_hex2
    bra.s   .done
.empty:
    move.w  #'-', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
.done:
    movem.l (sp)+, d4-d6/a1-a2
    rts

; ============================================================
; render INSTRUMENT screen: field list for cur_instr (TYPE for now)
; ============================================================
render_instr:
    moveq   #0, d0                        ; "TYPE" label at (GRID_TOP, col1)
    move.w  #GRID_TOP, d0
    lsl.w   #6, d0
    addq.w  #1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     str_type, a1
.ll:
    move.b  (a1)+, d1
    beq.s   .ld
    andi.w  #$00FF, d1
    move.w  d1, VDP_DATA
    bra.s   .ll
.ld:
    moveq   #0, d4                        ; cursor highlight on field 0
    tst.b   cur_row
    bne.s   .nc
    tst.b   cur_col
    bne.s   .nc
    move.w  #$60, d4
.nc:
    moveq   #0, d0                        ; type value at (GRID_TOP, col6)
    move.w  #GRID_TOP, d0
    lsl.w   #6, d0
    addi.w  #6, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     instrum, a1
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    move.b  (a1,d0.w), d1                 ; type
    andi.w  #$0003, d1
    add.w   d1, d1
    lea     type_names, a1
    move.b  (a1,d1.w), d0
    andi.w  #$00FF, d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.b  (1,a1,d1.w), d0
    andi.w  #$00FF, d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

FM_VTOP equ 6                             ; voice params start here (no VOICE: label now)
FM_OHDR equ 17                            ; operator grid header (shifted +1 for the TBL/TBS rows)
FM_OTOP equ 18                            ; operator grid (absorbs the old free row below it)
ALGO_TILEBASE equ $0160                   ; algorithm tiles -> VRAM $2C00 / $20
ALGO_DIAG_ROW equ 10                      ; algorithm diagram (1x, half size)
ALGO_DIAG_COL equ 13
ENV_TW  equ 32                            ; envelope canvas: 4 ops x 8 tiles wide, 4 tall
ENV_TH  equ 4
ENV_TILES equ ENV_TW*ENV_TH
ENV_W   equ ENV_TW*8                      ; canvas px (256 x 32), each op = 64px sub-column
ENV_H   equ ENV_TH*8
ENV_VRAM equ $3600                        ; canvas tiles -> VRAM (clears the 76 algo tiles: $2C00..$357F)
ENV_TILEBASE equ ENV_VRAM/$20
ENV_ROW equ 22                            ; canvas nametable position (below the op grid)
ENV_COL equ 2
ENV_LBLROW equ ENV_ROW+ENV_TH              ; OP labels centered below the boxes
ENV_CHUNK equ 16                          ; canvas tiles uploaded per frame (~256 words)
ENV_SUBW equ 64                           ; per-operator lane width (px)
ENV_BOXT equ 1                            ; box top edge (1px margin from lane edge)
ENV_BOXB equ ENV_H-2                       ; box bottom edge
ENV_TOP equ ENV_BOXT+1                     ; curve/guide top: 1px INSIDE the box
ENV_BOT equ ENV_BOXB-1                     ; curve/guide baseline: 1px inside the box
ENV_AMAX equ ENV_BOT-ENV_TOP               ; max amplitude in px (curve clears the borders)

; FM editor: VOICE section (one param per row) then the 4-operator grid
; shared INST + TYPE header for every instrument page; returns a3 = instrum[cur_instr]
edit_iname:                               ; cur_col 1-8: cycle the name char at (cur_col-1). a3 = instrum[cur_instr]
    moveq   #0, d0
    move.b  cur_col, d0
    subq.w  #1, d0
    lea     (i_name,a3), a1
    adda.w  d0, a1
    move.b  (a1), d3                       ; current char
    move.b  d2, d0                         ; B+Down / B+Left -> previous; else next
    andi.b  #6, d0
    bne.s   .ein_back
    moveq   #1, d2
    bra.s   .ein_go
.ein_back:
    moveq   #0, d2
.ein_go:
    bsr     name_step
    move.b  d3, (a1)
    move.b  #1, need_clear                 ; re-render the header (and base-derived fields)
    rts

name_step:                                ; d3 = char, d2 = dir (nonzero = next) -> d3 = next/prev in name_chars
    movem.l d0-d1/a0, -(sp)
    lea     name_chars, a0
    moveq   #0, d0                          ; find d3's index (default 0 if not in the set)
    moveq   #37-1, d1
.nst_find:
    cmp.b   (a0,d0.w), d3
    beq.s   .nst_have
    addq.w  #1, d0
    dbra    d1, .nst_find
    moveq   #0, d0
.nst_have:
    tst.b   d2
    beq.s   .nst_back
    addq.w  #1, d0
    cmpi.w  #37, d0
    blo.s   .nst_get
    moveq   #0, d0
    bra.s   .nst_get
.nst_back:
    subq.w  #1, d0
    bpl.s   .nst_get
    moveq   #37-1, d0
.nst_get:
    move.b  (a0,d0.w), d3
    movem.l (sp)+, d0-d1/a0
    rts
name_chars: dc.b " ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"   ; the 37-char name edit set
    even

fname_step:                               ; d3 = char, d2 = dir (nonzero = next/Up) -> d3 = next/prev in name_chars2 (the FILES ring)
    movem.l d0-d1/a0, -(sp)
    lea     name_chars2, a0
    moveq   #0, d0                          ; find d3's index (default 0/BLANK if not in the set)
    moveq   #40-1, d1
.fns_find:
    cmp.b   (a0,d0.w), d3
    beq.s   .fns_have
    addq.w  #1, d0
    dbra    d1, .fns_find
    moveq   #0, d0
.fns_have:
    tst.b   d2
    beq.s   .fns_back
    addq.w  #1, d0
    cmpi.w  #40, d0
    blo.s   .fns_get
    moveq   #0, d0
    bra.s   .fns_get
.fns_back:
    subq.w  #1, d0
    bpl.s   .fns_get
    moveq   #40-1, d0
.fns_get:
    move.b  (a0,d0.w), d3
    movem.l (sp)+, d0-d1/a0
    rts
; the FILES name ring: BLANK home, Up -> A..Z then specials, Down -> 0..9 (wraps so 0 is one step down)
name_chars2: dc.b " ABCDEFGHIJKLMNOPQRSTUVWXYZ-./9876543210"
    even

render_inst_hdr:
    lea     instrum, a3
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    moveq   #3, d3                         ; INST selector (cur_row 0)
    moveq   #1, d4
    lea     str_inst, a1
    bsr     print_at
    move.l  #$41900003, (a0)              ; instrument number at row 3, col 8
    move.b  cur_instr, d3
    moveq   #0, d4
    tst.b   cur_row                        ; highlight when cur_row == 0 AND col 0 (cols 1+ = library)
    bne.s   .inh
    tst.b   cur_col
    bne.s   .inh
    moveq   #$60, d4
.inh:
    bsr     draw_hex2
    move.l  #$419C0003, (a0)              ; name field at row 3, col 14 -- FM only; blank for other types
    tst.b   (a3)                           ; i_type 0 = FM
    beq.s   .inh_nm0
    moveq   #8-1, d5                       ; non-FM: blank the 8-char name area
.inh_blk:
    move.w  #' ', VDP_DATA
    dbra    d5, .inh_blk
    bra     .inh_type
.inh_nm0:
    lea     (i_name,a3), a2
    moveq   #0, d5
.inh_nm:
    moveq   #0, d3
    move.b  (a2,d5.w), d3                  ; $00/$FF -> blank
    cmpi.b  #$FF, d3
    beq.s   .inh_nb
    tst.b   d3
    bne.s   .inh_nmh
.inh_nb:
    moveq   #' ', d3
.inh_nmh:
    tst.b   cur_row                        ; on the INST row, highlight the char at (cur_col-2)
    bne.s   .inh_nmw
    moveq   #0, d4
    move.b  cur_col, d4
    subq.b  #1, d4
    cmp.b   d5, d4
    bne.s   .inh_nmw
    addi.w  #$60, d3                        ; inverse tile = char + $60
.inh_nmw:
    move.w  d3, VDP_DATA
    addq.w  #1, d5
    cmpi.w  #8, d5
    bne.s   .inh_nm
.inh_type:
    moveq   #4, d3                         ; TYPE field (cur_row 1)
    moveq   #1, d4
    lea     str_type, a1
    bsr     print_at
    moveq   #0, d1                          ; full type name at row 4, col 8
    move.b  (i_type,a3), d1
    andi.w  #$0007, d1
    lsl.w   #2, d1
    lea     type_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #0, d2                          ; highlight offset (cur_row 1 AND col 0; cols 1+ = library)
    cmpi.b  #1, cur_row
    bne.s   .tnh
    tst.b   cur_col
    bne.s   .tnh
    moveq   #$60, d2
.tnh:
    moveq   #4, d3
    moveq   #8, d4
    bsr     print_hl
    rts

; ROM/SRAM tier-transfer cells, right of the voice params (a0 = VDP_CTRL, preserved).
; cells: cur_row 2 (ROM load), 3 (SRAM save), 4 (SRAM load), all at cur_col 1.
render_bank:
    ; ---- SRAM <slot> LOAD SAVE (screen row 4) ; cursor row 1: col 1 slot, col 2 LOAD, col 3 SAVE ----
    moveq   #4, d3
    moveq   #14, d4
    lea     str_sram, a1
    bsr     print_at
    moveq   #4, d0                          ; SRAM slot value at (4, col 19), hl if (row 1, col 1)
    moveq   #19, d1
    bsr     bvpos
    move.b  bank_slot, d3
    moveq   #1, d0
    moveq   #1, d1
    bsr     selhl
    move.b  d2, d4
    bsr     draw_hex2
    moveq   #1, d0                          ; SRAM LOAD at (4, col 22), hl if (row 1, col 2)
    moveq   #2, d1
    bsr     selhl
    moveq   #4, d3
    moveq   #22, d4
    lea     str_load, a1
    bsr     print_hl
    moveq   #1, d0                          ; SRAM SAVE at (4, col 27), hl if (row 1, col 3)
    moveq   #3, d1
    bsr     selhl
    moveq   #4, d3
    moveq   #27, d4
    lea     str_save, a1
    bsr     print_hl
    ; ---- ROM <slot> LOAD (screen row 5) ; cursor row 1: col 4 slot, col 5 LOAD ----
    moveq   #5, d3
    moveq   #14, d4
    lea     str_rom, a1
    bsr     print_at
    moveq   #5, d0                          ; ROM slot value at (5, col 19), hl if (row 1, col 4)
    moveq   #19, d1
    bsr     bvpos
    move.b  rom_slot, d3
    moveq   #1, d0
    moveq   #4, d1
    bsr     selhl
    move.b  d2, d4
    bsr     draw_hex2
    moveq   #1, d0                          ; ROM LOAD at (5, col 22), hl if (row 1, col 5)
    moveq   #5, d1
    bsr     selhl
    moveq   #5, d3
    moveq   #22, d4
    lea     str_load, a1
    bsr     print_hl
    rts
bvpos:                                      ; d0 = row, d1 = col -> set VDP write addr (callers moveq -> high word clear)
    lsl.w   #6, d0
    add.w   d1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    rts
selhl:                                      ; d0 = row, d1 = col -> d2 = $60 if cursor is on that cell, else 0
    moveq   #0, d2
    cmp.b   cur_row, d0
    bne.s   .sh
    cmp.b   cur_col, d1
    bne.s   .sh
    moveq   #$60, d2
.sh:
    rts
str_lib:   dc.b "LIBRARY",0
str_rom:   dc.b "ROM",0
str_sram:  dc.b "SRAM",0
str_load:  dc.b "LOAD",0
str_save:  dc.b "SAVE",0
    even

perc_hz:                                  ; d0 = fnum word (block<<11|F) -> d3 = Hz (clamped 9999). clobbers d0-d2
    move.w  d0, d1
    andi.w  #$7FF, d1                       ; F-number
    mulu.w  #53267, d1                      ; F * (NTSC clock / 144) -> 32-bit
    lsr.w   #8, d0
    lsr.w   #3, d0
    andi.w  #7, d0                          ; block 0-7
    moveq   #20, d2
    sub.w   d0, d2                          ; shift = 20 - block
    lsr.l   d2, d1                          ; Hz = (F*53267) >> (20-block)
    cmpi.l  #9999, d1
    bls.s   .phz_ok
    move.l  #9999, d1
.phz_ok:
    move.w  d1, d3
    rts
render_perc:                              ; a0 = VDP_CTRL; PERC (CH3 special): base instr + 4 op frequencies
    bsr     render_inst_hdr               ; INST (row 3) + TYPE (row 4); a3 = instrum[cur_instr]
    moveq   #6, d3                          ; BASE label (row 6, col 1)
    moveq   #1, d4
    lea     str_base, a1
    bsr     print_at
    moveq   #6, d0                          ; BASE value (row 6, col 6), hl cursor row 2
    moveq   #6, d1
    bsr     bvpos
    moveq   #2, d0
    moveq   #0, d1
    bsr     selhl
    move.b  (i_pbase,a3), d3
    move.b  d2, d4
    bsr     draw_hex2
    moveq   #7, d3                          ; MODE label (row 7, col 1)
    moveq   #1, d4
    lea     str_pmode, a1
    bsr     print_at
    moveq   #3, d0                          ; MODE value (FIXED/PITCH) (row 7, col 6), hl cursor row 3
    moveq   #0, d1
    bsr     selhl
    moveq   #0, d0
    move.b  (i_pmode,a3), d0
    andi.w  #1, d0
    lsl.w   #2, d0
    lea     pcmod_lbl, a1
    move.l  (a1,d0.w), a1
    moveq   #7, d3
    moveq   #6, d4
    bsr     print_hl
    moveq   #8, d3                          ; HLD label (row 8, col 1)
    moveq   #1, d4
    lea     str_phld, a1
    bsr     print_at
    moveq   #8, d0                          ; HLD value (row 8, col 6), hl cursor row 4
    moveq   #6, d1
    bsr     bvpos
    moveq   #4, d0
    moveq   #0, d1
    bsr     selhl
    move.b  (i_hld,a3), d3
    move.b  d2, d4
    bsr     draw_hex1
    moveq   #9, d3                          ; FSWP label (row 9, col 1)
    moveq   #1, d4
    lea     str_pswp, a1
    bsr     print_at
    moveq   #9, d0                          ; FSWP value (row 9, col 6), hl cursor row 5
    moveq   #6, d1
    bsr     bvpos
    moveq   #5, d0
    moveq   #0, d1
    bsr     selhl
    move.b  (i_psweep,a3), d3
    move.b  d2, d4
    bsr     draw_hex2
    moveq   #11, d3                          ; TBL ($FF=none) (row 11, col 1) val col 6, hl cursor row 6
    moveq   #1, d4
    lea     str_ptbl, a1
    bsr     print_at
    moveq   #11, d0
    moveq   #6, d1
    bsr     bvpos
    moveq   #6, d0
    moveq   #0, d1
    bsr     selhl
    move.b  (i_tbl,a3), d3
    cmpi.b  #$FF, d3
    bne.s   .rp_tblh
    move.w  #'-', d0                        ; -- = no table
    add.w   d2, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
    bra.s   .rp_tbld
.rp_tblh:
    move.b  d2, d4
    bsr     draw_hex2
.rp_tbld:
    moveq   #12, d3                          ; TBS (row 12, col 1) val col 6, hl cursor row 7
    moveq   #1, d4
    lea     str_ptbs, a1
    bsr     print_at
    moveq   #12, d0
    moveq   #6, d1
    bsr     bvpos
    moveq   #7, d0
    moveq   #0, d1
    bsr     selhl
    move.b  (i_tbs,a3), d3
    move.b  d2, d4
    bsr     draw_hex1
    moveq   #13, d3                          ; ALGO (base's algorithm) (row 13, col 1) val col 6, hl cursor row 8
    moveq   #1, d4
    lea     str_palg, a1
    bsr     print_at
    moveq   #13, d0
    moveq   #6, d1
    bsr     bvpos
    moveq   #8, d0
    moveq   #0, d1
    bsr     selhl
    moveq   #0, d3
    move.b  (i_pbase,a3), d3
    mulu.w  #INSTR_SIZE, d3
    lea     instrum, a1
    move.b  (i_algo,a1,d3.w), d3
    andi.w  #7, d3
    move.b  d2, d4
    bsr     draw_hex1
    moveq   #15, d3                         ; column header (row 15, col 5)
    moveq   #5, d4
    lea     str_perc_hdr, a1
    bsr     print_at
    moveq   #0, d6                          ; op index 0-3
.rp_op:
    moveq   #0, d5                          ; screen row = 16 + op
    move.b  d6, d5
    add.w   #16, d5
    moveq   #0, d7                          ; cursor row = 9 + op
    move.b  d6, d7
    add.w   #9, d7
    move.l  d5, d0                          ; op label (3 chars) at (row, col 1)
    moveq   #1, d1
    bsr     bvpos
    lea     op_names, a1
    move.w  d6, d0
    mulu.w  #3, d0
    adda.w  d0, a1
    moveq   #3-1, d0
.rp_lbl:
    moveq   #0, d3
    move.b  (a1)+, d3
    move.w  d3, VDP_DATA
    dbra    d0, .rp_lbl
    move.w  d6, d0                          ; a2 = this op's params
    mulu.w  #FM_NPARM, d0
    lea     (i_op,a3), a2
    adda.w  d0, a2
    move.l  d5, d0                          ; FREQ (Hz) at (row, col 6), hl col 0
    moveq   #6, d1
    bsr     bvpos
    move.w  d7, d0
    moveq   #0, d1
    bsr     selhl
    tst.b   (i_pmode,a3)                    ; PITCH mode -> note name; FIXED -> Hz
    beq.s   .rp_fixed
    moveq   #0, d3
    move.b  d6, d3
    lea     perc_note, a1
    move.b  (a1,d3.w), d3                   ; perc_note[op] (note 0-95 or $FF)
    move.b  d2, d4
    bsr     draw_note
    moveq   #$20, d0                        ; clear the 4th cell (note name is 3 wide, Hz is 4)
    add.w   d4, d0
    move.w  d0, VDP_DATA
    bra.s   .rp_freqdone
.rp_fixed:
    move.w  (p_fnum,a2), d0                 ; live perc_live while playing on F3, else stored
    tst.b   playing
    beq.s   .rp_stf
    move.b  cur_instr, d3
    cmp.b   perc_ld, d3
    bne.s   .rp_stf
    move.w  d6, d3
    add.w   d3, d3
    lea     perc_live, a1
    move.w  (a1,d3.w), d0
.rp_stf:
    move.l  d2, -(sp)
    bsr     perc_hz                         ; d3 = Hz
    move.l  (sp)+, d2
    move.b  d2, d4
    bsr     draw_dec4
.rp_freqdone:
    move.l  d5, d0                          ; MUL at (row, col 13), hl col 1
    moveq   #13, d1
    bsr     bvpos
    move.w  d7, d0
    moveq   #1, d1
    bsr     selhl
    move.b  (p_mul,a2), d3
    move.b  d2, d4
    bsr     draw_hex1
    move.l  d5, d0                          ; DT at (row, col 16), hl col 2
    moveq   #16, d1
    bsr     bvpos
    move.w  d7, d0
    moveq   #2, d1
    bsr     selhl
    move.b  (p_dt,a2), d3
    move.b  d2, d4
    bsr     draw_hex1
    move.l  d5, d0                          ; TL (base's op level) at (row, col 19), hl col 3
    moveq   #19, d1
    bsr     bvpos
    move.w  d7, d0
    moveq   #3, d1
    bsr     selhl
    moveq   #0, d3
    move.b  (i_pbase,a3), d3
    mulu.w  #INSTR_SIZE, d3
    move.w  d6, d0
    mulu.w  #FM_NPARM, d0
    add.w   d0, d3
    addi.w  #(i_op+2), d3
    lea     instrum, a1
    move.b  (a1,d3.w), d3                   ; base op TL
    move.b  d2, d4
    bsr     draw_hex2
    addq.w  #1, d6
    cmpi.w  #4, d6
    bne     .rp_op
    rts
init_perc_defaults:                       ; a3 = PERC record -> cowbell-style frequencies (~540/800/1080/1600 Hz)
    move.b  #0, (i_pbase,a3)               ; base instrument 0
    move.b  #$FF, (i_tbl,a3)               ; no macro table (a stray table modifies the patch over the phrase)
    move.b  #0, (i_tbs,a3)
    lea     perc_default, a0
    lea     (i_op,a3), a1
    moveq   #4-1, d0
.ipd:
    move.w  (a0)+, (a1)                    ; p_fnum (offset 0)
    move.b  (a0)+, (p_mul,a1)
    move.b  (a0)+, (p_dt,a1)
    lea     FM_NPARM(a1), a1
    dbra    d0, .ipd
    rts
perc_default:                             ; per op: fnum.w (block<<11|F), mul.b, dt.b
    dc.w    $2298
    dc.b    1, 0
    dc.w    $23D8
    dc.b    1, 0
    dc.w    $2A98
    dc.b    1, 0
    dc.w    $2BD8
    dc.b    1, 0
str_base:      dc.b "BASE",0
str_perc_hdr:  dc.b "FREQ  MUL DT TL",0
str_pmode:     dc.b "MODE",0
str_pfix:      dc.b "FIXED",0
str_ppit:      dc.b "PITCH",0
str_phld:      dc.b "HLD",0
str_pswp:      dc.b "FSWP",0
str_ptbl:      dc.b "TBL",0
str_ptbs:      dc.b "TBS",0
str_palg:      dc.b "ALGO",0
    even
pcmod_lbl:     dc.l str_pfix, str_ppit
    even
edit_perc_field:                          ; a3 = PERC record; row 2 = BASE, rows 3-6 = ops; d2 = dpad
    moveq   #0, d0
    move.b  cur_row, d0
    cmpi.b  #2, d0
    bne.s   .epf_n2
    bra     .epf_base                        ; row 2 = BASE
.epf_n2:
    cmpi.b  #3, d0
    beq     .epf_mode                        ; row 3 = MODE
    cmpi.b  #4, d0
    beq.s   .epf_hld                         ; row 4 = HLD
    cmpi.b  #5, d0
    beq.s   .epf_swp                         ; row 5 = SWP
    cmpi.b  #6, d0
    beq.s   .epf_tbl                         ; row 6 = TBL
    cmpi.b  #7, d0
    beq.s   .epf_tbs                         ; row 7 = TBS
    cmpi.b  #8, d0
    beq.s   .epf_algo                        ; row 8 = ALGO
    bra     .epf_op                          ; rows 9-12 = ops
.epf_hld:
    lea     (i_hld,a3), a1                  ; HLD 0-15
    moveq   #15, d3
    moveq   #1, d4
    jmp     adj_field
.epf_swp:
    lea     (i_psweep,a3), a1               ; SWP byte (depth/rate nibbles)
    moveq   #255, d3
    moveq   #16, d4
    jmp     adj_field
.epf_tbl:
    lea     (i_tbl,a3), a1
    jmp     edit_tbl_field
.epf_tbs:
    lea     (i_tbs,a3), a1
    moveq   #15, d3
    moveq   #1, d4
    jmp     adj_field
.epf_algo:
    moveq   #0, d0                            ; ALGO -> the base instrument's algorithm
    move.b  (i_pbase,a3), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a1
    adda.w  d0, a1
    lea     (i_algo,a1), a1
    moveq   #7, d3
    moveq   #1, d4
    jsr     adj_field
    bra     .epf_inval
.epf_base:
    moveq   #0, d0                            ; BASE: L/R +-1, U/D +-8, wrap 0..31
    move.b  (i_pbase,a3), d0
    btst    #2, d2
    beq.s   .epb_r
    subq.w  #1, d0
.epb_r:
    btst    #3, d2
    beq.s   .epb_u
    addq.w  #1, d0
.epb_u:
    btst    #0, d2
    beq.s   .epb_d
    addq.w  #8, d0
.epb_d:
    btst    #1, d2
    beq.s   .epb_wr
    subq.w  #8, d0
.epb_wr:
    andi.w  #$1F, d0
    move.b  d0, (i_pbase,a3)
    bra     .epf_inval
.epf_mode:
    bchg    #0, (i_pmode,a3)                ; toggle fixed/pitched
.epf_inval:
    lea     pshadow, a1                    ; timbre/mode changed -> force a re-patch on the next note
    moveq   #NCH-1, d0
.epf_bclr:
    move.b  #$FF, (a1)+
    dbra    d0, .epf_bclr
    move.b  #$FF, perc_ld
    move.b  #1, perc_repatch               ; F3 re-emits its (base) patch live, no re-key
    move.b  #1, need_clear                 ; base changed -> re-render the base-derived ALG/TL fields
    rts
.epf_op:
    moveq   #0, d0                          ; op index = cur_row - 9
    move.b  cur_row, d0
    subi.b  #9, d0
    mulu.w  #FM_NPARM, d0
    lea     (i_op,a3), a2
    adda.w  d0, a2                          ; a2 = this op's params
    tst.b   cur_col
    beq.s   .epf_freq                       ; col 0 = FREQ (Hz)
    cmpi.b  #1, cur_col
    beq.s   .epf_mul                        ; col 1 = MUL
    cmpi.b  #2, cur_col
    beq.s   .epf_dt                         ; col 2 = DT
    moveq   #0, d0                            ; col 3 = TL -> the base op's level
    move.b  (i_pbase,a3), d0
    mulu.w  #INSTR_SIZE, d0
    moveq   #0, d1
    move.b  cur_row, d1
    subi.b  #9, d1
    mulu.w  #FM_NPARM, d1
    add.w   d1, d0
    addi.w  #(i_op+2), d0
    lea     instrum, a1
    adda.w  d0, a1
    moveq   #127, d3
    moveq   #16, d4
    jsr     adj_field
    bra     .epf_inval                       ; base changed -> live re-patch
.epf_mul:
    lea     (p_mul,a2), a1                 ; MUL 0-15
    moveq   #15, d3
    moveq   #1, d4
    jmp     adj_field
.epf_dt:
    lea     (p_dt,a2), a1                  ; DT 0-7
    moveq   #7, d3
    moveq   #1, d4
    jmp     adj_field
.epf_freq:                                 ; FREQ: adjust the F-number, block auto-carries (L/R +-1, U/D +-16)
    move.w  (a2), d0
    move.w  d0, d1
    andi.w  #$7FF, d1                       ; d1 = F-number
    lsr.w   #8, d0
    lsr.w   #3, d0
    andi.w  #7, d0                          ; d0 = block
    btst    #0, d2                          ; Up -> +16
    beq.s   .epq_nu
    addi.w  #16, d1
.epq_nu:
    btst    #1, d2                          ; Down -> -16
    beq.s   .epq_nd
    subi.w  #16, d1
.epq_nd:
    btst    #3, d2                          ; Right -> +1
    beq.s   .epq_nr
    addq.w  #1, d1
.epq_nr:
    btst    #2, d2                          ; Left -> -1
    beq.s   .epq_nl
    subq.w  #1, d1
.epq_nl:
    tst.w   d1                              ; underflow (block 0 only) -> clamp 0
    bpl.s   .epq_cu
    moveq   #0, d1
    bra.s   .epq_w
.epq_cu:
    cmpi.w  #2047, d1                       ; over the top -> block up, halve F (same pitch)
    bls.s   .epq_cd
    cmpi.w  #7, d0
    bhs.s   .epq_max
    lsr.w   #1, d1
    addq.w  #1, d0
    bra.s   .epq_cu
.epq_max:
    move.w  #2047, d1
    bra.s   .epq_w
.epq_cd:
    cmpi.w  #1024, d1                       ; below the half point -> block down, double F (keep precision)
    bhs.s   .epq_w
    tst.w   d0
    beq.s   .epq_w
    lsl.w   #1, d1
    subq.w  #1, d0
    bra.s   .epq_cd
.epq_w:
    lsl.w   #8, d0
    lsl.w   #3, d0                          ; block << 11
    andi.w  #$7FF, d1
    or.w    d1, d0
    move.w  d0, (a2)                        ; store -> p_fnum
    move.b  cur_instr, d1                   ; live sync: if this instrument's cluster is loaded, mirror
    cmp.b   perc_ld, d1                     ;   the new F-number into perc_live[op] so the FIXED display
    bne.s   .epq_ret                        ;   stops snapping back while playing and .pfs_emit picks it up
    moveq   #0, d1
    move.b  cur_row, d1
    subi.b  #9, d1                          ; op index 0-3
    add.w   d1, d1                          ; word offset
    lea     perc_live, a1
    move.w  d0, (a1,d1.w)
.epq_ret:
    rts

; placeholder for KIT until its editor lands
render_psg_stub:
    bsr     render_inst_hdr
    moveq   #7, d3
    moveq   #1, d4
    lea     str_wip, a1
    bsr     print_at
    rts

; FM LFO bank editor (SCR_LFO): 16 LFO rows x 9 columns. Cursor = (cur_row 0..15,
; cur_col 0..8). Reads the lfo_cfg records; ON, SY and DIR share the flags byte.
render_lfo:                                ; a0 = VDP_CTRL
    moveq   #4, d3                          ; column header at row 4, col 3
    moveq   #3, d4
    lea     str_lfo_hdr, a1
    bsr     print_at
    moveq   #0, d6                          ; LFO row r = 0..15
.lfr:
    move.w  d6, d5                          ; screen row = 6 + r + r/4 (a blank row every 4 LFOs)
    lsr.w   #2, d5
    add.w   d6, d5
    addi.w  #6, d5
    moveq   #0, d3                          ; row label: the LFO number (r+1) at col 1
    move.w  d5, d3
    lsl.w   #6, d3
    addi.w  #1, d3
    add.w   d3, d3
    swap    d3
    ori.l   #$40000003, d3
    move.l  d3, (a0)
    move.b  d6, d3                          ; row label = LFO index 0..F (hex)
    moveq   #0, d4
    bsr     draw_hex1
    move.w  d6, d0                          ; a3 = lfo_cfg + r * LF_SIZE
    mulu.w  #LF_SIZE, d0
    lea     lfo_cfg, a3
    adda.w  d0, a3
    lea     lf_col, a2
    moveq   #0, d7                          ; column c = 0..8
.lfc:
    move.w  d7, d0
    add.w   d0, d0
    move.b  (a2,d0.w), d1                  ; field offset within the record
    moveq   #0, d2
    move.b  (a3,d1.w), d2                  ; raw byte
    move.b  (1,a2,d0.w), d1               ; kind: 0 hex, 1 ON bit, 2 SY bits
    beq.s   .lfk0
    cmpi.b  #1, d1
    bne.s   .lfk2
    andi.w  #1, d2                          ; ON = bit0
    bra.s   .lfk0
.lfk2:
    cmpi.b  #2, d1
    bne.s   .lfk3
    lsr.w   #1, d2                          ; SY = bits 1-2
    andi.w  #3, d2
    bra.s   .lfk0
.lfk3:
    lsr.w   #3, d2                          ; DIR = bits 3-4
    andi.w  #3, d2
.lfk0:
    moveq   #0, d1                          ; highlight the cursor cell
    cmp.b   cur_row, d6
    bne.s   .lfnh
    cmp.b   cur_col, d7
    bne.s   .lfnh
    moveq   #$60, d1
.lfnh:
    lea     lf_colx, a4                     ; cell screen column from the layout table
    moveq   #0, d4
    move.b  (a4,d7.w), d4
    moveq   #0, d3
    move.w  d5, d3
    lsl.w   #6, d3
    add.w   d4, d3
    add.w   d3, d3
    swap    d3
    ori.l   #$40000003, d3
    move.l  d3, (a0)
    tst.w   d7                              ; col 0 ON -> box tile
    beq     .lfon
    cmpi.w  #2, d7                          ; col 2 PARAM -> 4-char param name
    beq     .lfprm
    cmpi.w  #5, d7                          ; col 5 SYNC -> 5-char resync name
    beq     .lfsyn
    cmpi.w  #3, d7                          ; col 3 RATE -> 2 hex digits (full byte)
    beq     .lfrate
    cmpi.w  #7, d7                          ; col 7 DIR -> arrow tile
    beq     .lfdir
    cmpi.w  #8, d7                          ; col 8 AMP -> live bar tile
    beq     .lfamp
    cmpi.w  #1, d7                          ; col 1 CH -> F1..F6 (FM voice name, not 0-5)
    beq     .lfch
    move.b  d2, d3                          ; else a single hex digit
    move.b  d1, d4
    bsr     draw_hex1
    bra     .lfcn
.lfch:
    moveq   #'F', d3                         ; CH -> "F" + (chan+1): F1..F6
    add.w   d1, d3                           ; + highlight
    move.w  d3, VDP_DATA                     ; col 6: 'F' (auto-advances to col 7)
    move.b  d2, d3
    addq.b  #1, d3                           ; chan 0-5 -> voice 1-6
    move.b  d1, d4
    bsr     draw_hex1                        ; col 7: the voice digit
    bra     .lfcn
.lfon:
    move.w  d2, d3                          ; 0/1 -> $7B off-box / $7D on-box
    add.w   d3, d3
    addi.w  #$7B, d3
    add.w   d1, d3                          ; + highlight (inverse-tile offset)
    move.w  d3, VDP_DATA
    bra     .lfcn
.lfdir:
    lea     dir_glyph, a1                   ; DIR 0/1/2 -> arrow tile
    moveq   #0, d3
    move.b  (a1,d2.w), d3
    add.w   d1, d3
    move.w  d3, VDP_DATA
    bra     .lfcn
.lfamp:
    move.w  #$20, d3                        ; AMP: blank unless playing and this LFO is on
    tst.b   playing
    beq.s   .lfaw
    btst    #0, (LF_FLAGS,a3)
    beq.s   .lfaw
    lea     lfo_amp, a1                     ; amplitude 0-7 -> bar tile $E9..$F0
    moveq   #0, d3
    move.b  (a1,d6.w), d3
    addi.w  #$E9, d3
.lfaw:
    move.w  d3, VDP_DATA
    bra     .lfcn
.lfrate:
    move.b  d2, d3                          ; RATE high nibble (VDP auto-advances)
    lsr.b   #4, d3
    move.b  d1, d4
    bsr     draw_hex1
    move.b  d2, d3                          ; RATE low nibble
    move.b  d1, d4
    bsr     draw_hex1
    bra     .lfcn
.lfprm:
    lea     lf_pnames, a1                   ; a1 += value * 4
    lsl.w   #2, d2
    adda.w  d2, a1
    moveq   #4-1, d3
    bra.s   .lf3
.lfsyn:
    lea     lf_snames, a1                   ; a1 += value * 5
    move.w  d2, d0
    add.w   d0, d0
    add.w   d0, d0
    add.w   d2, d0
    adda.w  d0, a1
    moveq   #5-1, d3
.lf3:
    moveq   #0, d0
    move.b  (a1)+, d0
    add.w   d1, d0                          ; + highlight (inverse-tile offset)
    move.w  d0, VDP_DATA
    dbra    d3, .lf3
.lfcn:
    addq.w  #1, d7
    cmpi.w  #9, d7
    bne     .lfc
    addq.w  #1, d6
    cmpi.w  #NLFO, d6
    bne     .lfr
    rts

; ---- per-frame smooth AMP-column update (called from the vblank tail). Writes just the 16
; AMP cells (col 30), so it fits the vblank budget unlike a full-grid redraw. No-op off the
; LFO screen / when stopped (the gated redraw already left those cells blank). ----
amp_refresh:
    cmpi.b  #SCR_LFO, cur_screen
    bne.s   .arret
    tst.b   playing
    beq.s   .arret
    lea     VDP_CTRL, a0
    lea     lfo_cfg, a2
    lea     lfo_amp, a3
    moveq   #0, d6
.arl:
    moveq   #0, d0                           ; VRAM addr at (row 6 + i + i/4, col 30) -- matches the blank-every-4 spacing
    move.w  d6, d0
    lsr.w   #2, d0
    add.w   d6, d0
    addi.w  #6, d0
    lsl.w   #6, d0
    addi.w  #30, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  #$20, d3                         ; blank, or bar $E9+amp if this LFO is on
    btst    #0, (a2)
    beq.s   .arw
    moveq   #0, d3
    move.b  (a3,d6.w), d3
    addi.w  #$E9, d3
.arw:
    move.w  d3, VDP_DATA
    lea     LF_SIZE(a2), a2
    addq.w  #1, d6
    cmpi.w  #NLFO, d6
    bne.s   .arl
.arret:
    rts
lf_col:                                     ; per column: lfo_cfg field offset, kind
    dc.b LF_FLAGS, 1                        ; ON  (bit 0)
    dc.b LF_CHAN,  0                        ; CH  target channel
    dc.b LF_PARM,  0                        ; PM  target FM parameter
    dc.b LF_RATE,  0                        ; RT
    dc.b LF_DEPTH, 0                        ; DP
    dc.b LF_FLAGS, 2                        ; SY  resync (bits 1-2)
    dc.b LF_POFF,  0                        ; PO  phase offset
    dc.b LF_FLAGS, 3                        ; DIR  shape (bits 3-4)
    dc.b LF_FLAGS, 0                        ; AMP  display-only live bar (value ignored)
    even
lf_colx: dc.b 3, 6, 9, 15, 18, 20, 26, 28, 30 ; 9 cols: ON CH PARAM R % SYNC PO DIR AMP
    even
dir_glyph: dc.b $7F, $7E, $7C              ; DIR 0 BOTH=updown, 1 UP, 2 DOWN -> arrow tiles
    even
lf_pnames:                                  ; 35 FM-param names (4 chars), in fmlfo_ptab order (34 = TUNE, pitch)
    dc.b "TL1 TL3 TL2 TL4 DT1 DT3 DT2 DT4 MUL1MUL3MUL2MUL4FB  ALGO"
    dc.b "AR1 AR3 AR2 AR4 D1R1D1R3D1R2D1R4D2R1D2R3D2R2D2R4"
    dc.b "RR1 RR3 RR2 RR4 SL1 SL3 SL2 SL4 TUNE"
    even
lf_snames: dc.b "NOTE PHRSEFREE CHAIN"      ; resync modes (5 chars): NOTE / PHRASE / FREE / CHAIN
    even
str_lfo_hdr: dc.b "ON CH PARAM R  % SYNC  ` ",$7F," A",0
    even

; ---- edit the FM LFO cell at (cur_row, cur_col). d2 = d-pad mask. a3 = the LFO record. ----
edit_lfo:
    moveq   #0, d0
    move.b  cur_row, d0
    mulu.w  #LF_SIZE, d0
    lea     lfo_cfg, a3
    adda.w  d0, a3
    moveq   #0, d0
    move.b  cur_col, d0
    bne.s   .el_nc0
    btst    #2, d2                          ; col 0 ON: Left/Down off, Right/Up on
    bne.s   .el_off
    btst    #1, d2
    bne.s   .el_off
    bset    #0, (LF_FLAGS,a3)
    rts
.el_off:
    bclr    #0, (LF_FLAGS,a3)
    rts
.el_nc0:
    cmpi.b  #5, d0
    beq.s   .el_sync                        ; col 5 SYNC -> 2-bit field at bit 1, four values
    cmpi.b  #7, d0
    bne.s   .el_field
    moveq   #3, d0                          ; col 7 DIR -> 2-bit field at bit 3
    moveq   #3, d4                          ; three values: BOTH / UP / DOWN
    bra.s   .el_cyc
.el_sync:
    moveq   #1, d0
    moveq   #4, d4                          ; four values: NOTE / PHRASE / FREE / CHAIN
.el_cyc:
    move.b  (LF_FLAGS,a3), d3               ; cycle the 2-bit field at shift d0 over d4 values
    move.b  d3, d1
    lsr.b   d0, d1
    andi.b  #3, d1
    btst    #2, d2
    bne.s   .el_sdec
    btst    #1, d2
    bne.s   .el_sdec
    addq.b  #1, d1
    cmp.b   d4, d1
    blo.s   .el_sset
    moveq   #0, d1
    bra.s   .el_sset
.el_sdec:
    subq.b  #1, d1
    bpl.s   .el_sset
    move.b  d4, d1
    subq.b  #1, d1
.el_sset:
    moveq   #3, d4                          ; clear the field (3 << shift), then insert
    lsl.b   d0, d4
    not.b   d4
    and.b   d4, d3
    lsl.b   d0, d1
    or.b    d1, d3
    move.b  d3, (LF_FLAGS,a3)
    rts
.el_field:
    lea     lf_emax, a1                     ; cols 1-4 + 6 via adj_field
    moveq   #0, d3
    move.b  (a1,d0.w), d3                   ; column max
    moveq   #1, d4                           ; U/D step: RATE (full byte) jumps 16, others 1
    cmpi.b  #3, d0
    bne.s   .elf1
    moveq   #16, d4
.elf1:
    add.w   d0, d0
    lea     lf_col, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1                   ; field offset
    lea     0(a3,d1.w), a1
    bra     adj_field
lf_emax: dc.b 0, 5, FMLFO_NPARM-1, 255, 15, 0, 15, 0  ; max per col (CH=FM 0-5; RATE byte; PO 0-15; DIR special)
    even

; WAVE instrument page: a row x col grid. Rows WAVE / ENV / VOL / FOLD / DRIVE /
; CRUSH / PITCH; the 6 LFO rows have OFFSET/RATE/DEPTH columns (WAVE = wave#, ENV = the
; AHD ATK/HLD/DCY). Cursor = (cur_row 0..7, cur_col 0..2). Plus the live shape preview.
render_wave_inst:                          ; a0 = VDP_CTRL
    bsr     render_inst_hdr               ; a3 = instrum[cur_instr]
    moveq   #8, d3                          ; "OFF RAT DEP" header (row 8; col 8 aligns INST/WAVE)
    moveq   #8, d4
    lea     str_grid_hdr, a1
    bsr     print_at
    moveq   #0, d6                          ; grid row r = 0..7
.wgr:
    lea     wgrid_srow, a1                 ; screen row for this grid row
    moveq   #0, d5
    move.b  (a1,d6.w), d5
    move.w  d5, d3                          ; row label at (srow, col1)
    moveq   #1, d4
    move.w  d6, d0
    lsl.w   #2, d0
    lea     wgrid_lbl, a1
    move.l  (a1,d0.w), a1
    bsr     print_at
    moveq   #0, d7                          ; col c = 0..2
.wgc:
    move.w  d6, d0                          ; field = wgrid_off[r*3 + c]
    add.w   d0, d0
    add.w   d6, d0
    add.w   d7, d0
    lea     wgrid_off, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    cmpi.b  #$FF, d1
    beq.s   .wgcn                           ; empty cell
    move.b  (a3,d1.w), d1                  ; value at instrument + field offset
    moveq   #0, d2                          ; highlight the cursor cell (cur_row-2 = grid row)
    move.b  cur_row, d0
    subq.b  #2, d0
    cmp.b   d6, d0
    bne.s   .wgnh
    move.b  cur_col, d0
    cmp.b   d7, d0
    bne.s   .wgnh
    moveq   #$60, d2
.wgnh:
    move.w  d7, d4                          ; cell column = 8 + c*4 (aligns with INST/WAVE at col 8)
    lsl.w   #2, d4
    addi.w  #8, d4
    moveq   #0, d3                          ; VDP addr at (srow, cellcol), clear hi word first
    move.w  d5, d3
    lsl.w   #6, d3
    add.w   d4, d3
    add.w   d3, d3
    swap    d3
    ori.l   #$40000003, d3
    move.l  d3, (a0)
    move.b  d1, d3                          ; value
    move.b  d2, d4                          ; highlight offset
    bsr     draw_hex1
.wgcn:
    addq.w  #1, d7
    cmpi.w  #3, d7
    bne.s   .wgc
    addq.w  #1, d6
    cmpi.w  #8, d6
    bne     .wgr
    ; --- waveform-operations preview (shape only, full scale) under the fields ---
    movea.l a3, a1                          ; a1 = current instrument (a3 held through the loop)
    moveq   #0, d0
    move.b  (iw_wave,a1), d0
    andi.w  #15, d0
    lsl.w   #5, d0
    lea     wave_ram, a5
    adda.w  d0, a5                          ; a5 = base wave
    move.b  #15, wbake_in                  ; preview = static offsets, full scale (no LFO/env)
    move.b  (iw_warp,a1), wbake_in+1
    move.b  (iw_fold,a1), wbake_in+2
    move.b  (iw_drive,a1), wbake_in+3
    move.b  (iw_crush,a1), wbake_in+4
    bsr     bake_wave                       ; WAVE# -> WARP -> DRIVE -> FOLD -> CRUSH -> wave_bake
    bsr     plot_wave_preview
    rts

; ---- plot wave_bake (32 samples) as a 32-col x 8-row bar scope, top-left = (PREV_TOP,
; PREV_COL). Shows the shaped wave only. Clobbers d0-d5/d7/a1-a3 (a0 = VDP_CTRL kept). ----
plot_wave_preview:
    lea     wave_bake, a3
    moveq   #0, d7                          ; scope row R = 0..7 (centre between 3 and 4)
.ppr:
    lea     wave_rowbuf, a2
    moveq   #0, d5                          ; sample 0..31
.pps:
    moveq   #0, d1
    move.b  (a3,d5.w), d1
    subi.w  #128, d1                       ; deviation -128..127
    asr.w   #5, d1                          ; n = -4..3 (8 rows tall)
    moveq   #$20, d2                        ; blank cell
    cmpi.w  #4, d7
    bhs.s   .ppdn
    tst.w   d1                              ; upper rows 0..3: fill iff n>0 and R >= 4-n
    ble.s   .ppc
    moveq   #4, d3
    sub.w   d1, d3
    cmp.w   d7, d3
    bgt.s   .ppc
    moveq   #$80, d2
    bra.s   .ppc
.ppdn:
    tst.w   d1                              ; lower rows 4..7: fill iff n<0 and (R-4) < -n
    bge.s   .ppc
    neg.w   d1
    move.w  d7, d3
    subi.w  #4, d3
    cmp.w   d1, d3
    bge.s   .ppc
    moveq   #$80, d2
.ppc:
    cmpi.w  #3, d7                          ; centre line through blank cells just above centre
    bne.s   .ppw
    cmpi.b  #$20, d2
    bne.s   .ppw
    move.b  #$E0, d2
.ppw:
    move.b  d2, (a2)+
    addq.w  #1, d5
    cmpi.w  #32, d5
    bne.s   .pps
    clr.b   (a2)
    move.w  d7, d3                          ; print this row
    addi.w  #PREV_TOP, d3
    moveq   #PREV_COL, d4
    lea     wave_rowbuf, a1
    bsr     print_at
    addq.w  #1, d7
    cmpi.w  #8, d7
    bne     .ppr
    rts

; WAVE B-held gestures (entered by branch from the input dispatch, so it must rts):
; B+Up/Down pens the current step's level; B+Left/Right draws the current value to the
; neighbour and moves there (sweep to paint); B+C cycles a preset.
wave_bheld:
    btst    #6, d4                          ; B + C tap -> cycle preset
    beq.s   .wbdp
    bsr     wave_preset
    rts
.wbdp:
    lea     wave_ram, a1                    ; a1+d0 = current step's byte
    moveq   #0, d0
    move.b  cur_wave, d0
    lsl.w   #5, d0
    moveq   #0, d1
    move.b  cur_wstep, d1
    add.w   d1, d0
    btst    #0, d5                          ; Up -> level += PEN_STEP (clamp $FF)
    beq.s   .wbnu
    moveq   #0, d2
    move.b  (a1,d0.w), d2
    addi.w  #PEN_STEP, d2
    cmpi.w  #255, d2
    bls.s   .wbu1
    move.w  #255, d2
.wbu1:
    move.b  d2, (a1,d0.w)
    move.b  #1, vdirty
.wbnu:
    btst    #1, d5                          ; Down -> level -= PEN_STEP (clamp 0)
    beq.s   .wbnd
    moveq   #0, d2
    move.b  (a1,d0.w), d2
    subi.w  #PEN_STEP, d2
    bpl.s   .wbd1
    moveq   #0, d2
.wbd1:
    move.b  d2, (a1,d0.w)
    move.b  #1, vdirty
.wbnd:
    btst    #3, d5                          ; Right -> draw value to step+1, move there
    beq.s   .wbnr
    cmpi.b  #31, cur_wstep
    bhs.s   .wbnr
    move.b  (a1,d0.w), d2
    move.b  d2, 1(a1,d0.w)
    addq.b  #1, cur_wstep
    move.b  #1, vdirty
.wbnr:
    btst    #2, d5                          ; Left -> draw value to step-1, move there
    beq.s   .wbdone
    tst.b   cur_wstep
    beq.s   .wbdone
    move.b  (a1,d0.w), d2
    move.b  d2, -1(a1,d0.w)
    subq.b  #1, cur_wstep
    move.b  #1, vdirty
.wbdone:
    rts

; B+C: stamp the next preset onto the current wave, cycling through the set.
wave_preset:
    lea     wave_ram, a2
    moveq   #0, d0
    move.b  cur_wave, d0
    lsl.w   #5, d0
    adda.w  d0, a2                          ; a2 = current wave (32 bytes)
    moveq   #0, d1
    move.b  wave_pidx, d1                   ; preset to apply
    move.b  d1, d0
    addq.b  #1, d0                          ; advance + wrap for next press
    andi.b  #7, d0
    move.b  d0, wave_pidx
    move.b  #1, vdirty
    lsl.w   #2, d1                          ; *4 (long jump-table entries)
    lea     .jtab(pc), a1
    move.l  (a1,d1.w), a1
    jmp     (a1)
.jtab:
    dc.l    wp_sine, wp_tri, wp_saw, wp_square
    dc.l    wp_p25, wp_p125, wp_organ, wp_random

wp_sine:
    lea     wave_sintab, a1
    moveq   #32-1, d0
.s:
    move.b  (a1)+, (a2)+
    dbra    d0, .s
    rts
wp_organ:                                   ; 2nd harmonic of the sine (2 cycles)
    lea     wave_sintab, a1
    moveq   #0, d0
.o:
    move.w  d0, d1
    add.w   d1, d1
    andi.w  #31, d1
    move.b  (a1,d1.w), (a2)+
    addq.w  #1, d0
    cmpi.w  #32, d0
    bne.s   .o
    rts
wp_saw:
    moveq   #0, d0
.s:
    move.b  d0, d1
    lsl.b   #3, d1                          ; step*8
    move.b  d1, (a2)+
    addq.b  #1, d0
    cmpi.b  #32, d0
    bne.s   .s
    rts
wp_tri:
    moveq   #0, d0
.t:
    move.w  d0, d1
    cmpi.w  #16, d1
    blo.s   .up
    moveq   #31, d2
    sub.w   d1, d2                          ; 31-s on the falling half
    move.w  d2, d1
.up:
    lsl.w   #4, d1                          ; *16
    cmpi.w  #255, d1
    bls.s   .ok
    move.w  #255, d1
.ok:
    move.b  d1, (a2)+
    addq.w  #1, d0
    cmpi.w  #32, d0
    bne.s   .t
    rts
wp_square:                                  ; 50% duty
    moveq   #16, d2
    bra.s   wp_pulse
wp_p25:                                     ; 25% duty
    moveq   #8, d2
    bra.s   wp_pulse
wp_p125:                                    ; 12.5% duty
    moveq   #4, d2
wp_pulse:
    moveq   #0, d0
.p:
    cmp.b   d2, d0
    bhs.s   .lo
    move.b  #$FF, (a2)+
    bra.s   .pn
.lo:
    clr.b   (a2)+
.pn:
    addq.b  #1, d0
    cmpi.b  #32, d0
    bne.s   .p
    rts
wp_random:
    move.l  wave_rng, d0
    move.w  g_ticks, d1                     ; mix in the tick so it differs each press
    add.l   d1, d0
    moveq   #32-1, d1
.r:
    move.l  d0, d2                          ; xorshift32
    lsl.l   #7, d2
    eor.l   d2, d0
    move.l  d0, d2
    lsr.l   #5, d2
    eor.l   d2, d0
    move.l  d0, d2
    lsl.l   #3, d2
    eor.l   d2, d0
    move.l  d0, d2
    swap    d2
    move.b  d2, (a2)+
    dbra    d1, .r
    move.l  d0, wave_rng
    rts

wave_sintab:                                ; $80 +/- 127*sin, 32 steps
    dc.b    $80,$99,$B1,$C7,$DA,$EA,$F5,$FD,$FF,$FD,$F5,$EA,$DA,$C7,$B1,$99
    dc.b    $80,$67,$4F,$39,$26,$16,$0B,$03,$01,$03,$0B,$16,$26,$39,$4F,$67
    even

; WAVE screen: 32 centred bars (one column per step, cols 2-33, canvas rows 6-21).
; Centre line between R=7 (row13) and R=8 (row14); value $80 = centre. Each row is
; built as a 32-char string in wave_rowbuf and drawn with print_at (the proven path).
render_wave:
    lea     wave_ram, a3                  ; a3 = current wave
    moveq   #0, d0
    move.b  cur_wave, d0
    lsl.w   #5, d0                         ; cur_wave * 32
    adda.w  d0, a3
    moveq   #0, d7                         ; canvas row R = 0..15 (screen row 8+R)
    lea     wave_rowbuf, a2               ; top border (row 7): TL + 32x top-edge + TR
    move.b  #$E5, (a2)+
    moveq   #32-1, d5
.wtop:
    move.b  #$E1, (a2)+
    dbra    d5, .wtop
    move.b  #$E6, (a2)+
    clr.b   (a2)
    moveq   #7, d3
    moveq   #0, d4
    lea     wave_rowbuf, a1
    bsr     print_at
.wr:
    lea     wave_rowbuf, a2               ; build this row's string ($E3 = left border edge)
    move.b  #$E3, (a2)+
    moveq   #0, d5                         ; step S = 0..31
.ws:
    moveq   #0, d1
    move.b  (a3,d5.w), d1                  ; value 0..255
    subi.w  #128, d1                       ; deviation -128..127
    asr.w   #4, d1                         ; n = rows, -8..7 (signed)
    moveq   #$20, d2                       ; default cell = blank (space)
    cmpi.w  #8, d7
    bhs.s   .wdn
    tst.w   d1                             ; up region (R 0..7): fill iff n>0 and R >= 8-n
    ble.s   .wput
    moveq   #8, d3
    sub.w   d1, d3
    cmp.w   d7, d3
    bgt.s   .wput
    moveq   #$80, d2                       ; solid block (inverse space)
    bra.s   .wput
.wdn:
    tst.w   d1                             ; down region (R 8..15): fill iff n<0 and (R-8) < -n
    bge.s   .wput
    neg.w   d1
    move.w  d7, d3
    subi.w  #8, d3
    cmp.w   d1, d3
    bge.s   .wput
    moveq   #$80, d2
.wput:
    cmpi.w  #7, d7                          ; centre line: line tile through blank cells at R=7
    bne.s   .wputw
    cmpi.b  #$20, d2
    bne.s   .wputw
    move.b  #$E0, d2                        ; centre-line tile (1px lower than the old '_')
.wputw:
    move.b  d2, (a2)+                      ; append cell to the row string
    addq.w  #1, d5
    cmpi.w  #32, d5
    bne.s   .ws
    move.b  #$E4, (a2)+                     ; right border edge (col 33)
    clr.b   (a2)                            ; NUL-terminate
    move.w  d7, d3                          ; print row at (screen row 8+R, col 0)
    addi.w  #8, d3
    moveq   #0, d4
    lea     wave_rowbuf, a1
    bsr     print_at                        ; preserves d7/a3; clobbers d0,d1,a1
    addq.w  #1, d7
    cmpi.w  #16, d7
    bne.s   .wr
    lea     wave_rowbuf, a2               ; bottom border (row 24): BL + 32x bottom-edge + BR
    move.b  #$E7, (a2)+
    moveq   #32-1, d5
.wbot:
    move.b  #$E2, (a2)+
    dbra    d5, .wbot
    move.b  #$E8, (a2)+
    clr.b   (a2)
    moveq   #24, d3
    moveq   #0, d4
    lea     wave_rowbuf, a1
    bsr     print_at
    ; cursor marker row (row 6): blank except the current step's column
    lea     wave_rowbuf, a2
    moveq   #0, d6
    move.b  cur_wstep, d6
    moveq   #0, d5
.wcm:
    moveq   #$20, d1
    cmp.w   d5, d6
    bne.s   .wcm2
    moveq   #$80, d1                        ; solid block above the current step
.wcm2:
    move.b  d1, (a2)+
    addq.w  #1, d5
    cmpi.w  #32, d5
    bne.s   .wcm
    clr.b   (a2)
    moveq   #25, d3                         ; cursor marker on row 25 (just below the canvas box)
    moveq   #1, d4
    lea     wave_rowbuf, a1
    bsr     print_at
    ; status line (row 3, just below the WAVEFORM title): WAVE n   STEP ss   LVL vv
    moveq   #3, d3
    moveq   #1, d4
    lea     str_w_wave, a1
    bsr     print_at
    move.l  #$418C0003, (a0)               ; (3,6) wave number
    move.b  cur_wave, d3
    moveq   #0, d4
    bsr     draw_hex1
    moveq   #3, d3
    moveq   #8, d4
    lea     str_w_step, a1
    bsr     print_at
    move.l  #$419A0003, (a0)               ; (3,13) step
    move.b  cur_wstep, d3
    moveq   #0, d4
    bsr     draw_hex2
    moveq   #3, d3
    moveq   #16, d4
    lea     str_w_lvl, a1
    bsr     print_at
    move.l  #$41A80003, (a0)               ; (3,20) level = value at cursor
    lea     wave_ram, a1
    moveq   #0, d0
    move.b  cur_wave, d0
    lsl.w   #5, d0
    moveq   #0, d1
    move.b  cur_wstep, d1
    add.w   d1, d0
    move.b  (a1,d0.w), d3
    moveq   #0, d4
    bsr     draw_hex2
    move.b  #1, vdirty                    ; re-render next frame (entry frame overruns)
    rts
str_w_wave: dc.b "WAVE",0
str_w_step: dc.b "STEP",0
str_w_lvl:  dc.b "LVL",0
    even

; KIT instrument page: the kit selector + a fill map of its 16 pads.
render_kit:
    bsr     render_inst_hdr
    moveq   #5, d6                          ; blank the FM-page body (rows 5-27) before drawing,
.rkclr:                                      ; else the algo diagram / op grid / env curves linger
    moveq   #0, d0
    move.w  d6, d0
    lsl.w   #6, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #39, d5
.rkclrc:
    move.w  #' ', VDP_DATA
    dbra    d5, .rkclrc
    addq.w  #1, d6
    cmpi.w  #28, d6
    bne.s   .rkclr
    lea     instrum, a3
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    ifne KIT_LESS
    moveq   #6, d3                          ; legacy save data retains KIT type, but is silent here
    moveq   #1, d4
    lea     str_kit_unavailable, a1
    bsr     print_at
    moveq   #8, d3
    moveq   #1, d4
    lea     str_kit_preserved, a1
    bsr     print_at
    rts
    else
    moveq   #6, d3                          ; "KIT" + kit index at row 6 (cur_row 2; blank row 5 = spacer)
    moveq   #1, d4
    lea     str_kit, a1
    bsr     print_at
    move.l  #$43100003, (a0)               ; kit index at row 6 col 8
    move.b  (i_kit,a3), d3
    moveq   #0, d4
    cmpi.b  #2, cur_row
    bne.s   .rk1
    moveq   #$60, d4                         ; highlight the KIT field row
.rk1:
    bsr     draw_hex2
    moveq   #7, d3                          ; "VOL" + coarse amplitude at row 7 (cur_row 3)
    moveq   #1, d4
    lea     str_vol, a1
    bsr     print_at
    moveq   #0, d1
    move.b  (i_gain,a3), d1
    cmpi.w  #5, d1                          ; malformed old reserved value displays as full
    bls.s   .rkgok
    moveq   #0, d1
.rkgok:
    lsl.w   #2, d1
    lea     kit_gain_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #7, d3
    moveq   #8, d4
    moveq   #0, d2                          ; highlight offset (print_hl uses d2, not the column d4)
    cmpi.b  #3, cur_row
    bne.s   .rkgdraw
    moveq   #$60, d2
.rkgdraw:
    bsr     print_hl
    moveq   #8, d3                          ; "RATE" + value at row 8 (cur_row 4)
    moveq   #1, d4
    lea     str_rate, a1
    bsr     print_at
    moveq   #0, d2                           ; highlight the RATE field row?
    cmpi.b  #4, cur_row
    bne.s   .rk2
    moveq   #$60, d2
.rk2:
    moveq   #0, d1
    move.b  (i_rate,a3), d1
    andi.w  #3, d1
    lsl.w   #2, d1
    lea     kit_rate_lbl, a1
    move.l  (a1,d1.w), a1                    ; rate name (.5X / 1X / 2X / 4X)
    moveq   #8, d3
    moveq   #8, d4
    bsr     print_hl
    moveq   #9, d3                          ; "TSP" + value at row 9 (cur_row 5)
    moveq   #1, d4
    lea     str_tsp, a1
    bsr     print_at
    move.l  #$44900003, (a0)               ; TSP value at row 9 col 8
    move.b  (i_tsp,a3), d3
    moveq   #0, d4
    cmpi.b  #5, cur_row
    bne.s   .rktsp
    moveq   #$60, d4                         ; highlight the TSP field row
.rktsp:
    bsr     draw_hex2
    moveq   #11, d3                         ; "PADS" + 16 fill markers at row 11 (blank row 10 = spacer)
    moveq   #1, d4
    lea     str_pads, a1
    bsr     print_at
    move.l  #$458C0003, (a0)               ; markers at row 11 col 6
    lea     sample_pool, a4
    adda.w  #16, a4                          ; skip the magic header -> directory
    moveq   #0, d2
    move.b  (i_kit,a3), d2
    andi.w  #15, d2                          ; clamp kit 0..15
    lsl.w   #8, d2                          ; kit * 256 (16 members x 16 bytes)
    adda.w  d2, a4
    moveq   #15, d5
.rkpad:
    move.l  4(a4), d0                       ; member length (0 = empty pad)
    moveq   #'-', d1
    tst.l   d0
    beq.s   .rkpe
    moveq   #'#', d1
.rkpe:
    andi.w  #$00FF, d1
    move.w  d1, VDP_DATA
    lea     16(a4), a4
    dbra    d5, .rkpad
    rts
    endc

PSG_TOP equ 6                             ; PSG field list top row
; TONE/NOISE instrument page: INST/TYPE header + a data-driven field list
render_tone:
    moveq   #10, d7                        ; VOL ATK HLD DCY TSP SWP VIB TRM TBL TBS
    bsr     render_psg                     ; the shared 10 base fields
    lea     instrum, a3                    ; --- appended cluster fields (TONE only) ---
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    moveq   #20, d5                         ; CLUSTER label at row 20 (after the TBS group + gap)
    move.w  d5, d3
    moveq   #1, d4
    lea     str_clu, a1
    bsr     print_at
    moveq   #0, d1                          ; value = cluster_lbl[i_cluster]
    move.b  (i_cluster,a3), d1
    andi.w  #7, d1
    lsl.w   #2, d1
    lea     cluster_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #0, d2
    cmpi.b  #12, cur_row                   ; CLUSTER = field idx 10 -> cur_row 12
    bne.s   .rt_c
    moveq   #$60, d2
.rt_c:
    move.w  d5, d3
    moveq   #8, d4
    bsr     print_hl
    tst.b   (i_cluster,a3)                  ; RD1/RD2 shown only when CLUSTER != OFF
    beq.s   .rt_done
    moveq   #21, d5                         ; RD1 (T2 level drop)
    move.w  d5, d3
    moveq   #1, d4
    lea     str_crd1, a1
    bsr     print_at
    moveq   #0, d1
    move.b  (i_crd1,a3), d1
    moveq   #0, d2
    cmpi.b  #13, cur_row
    bne.s   .rt_r1
    moveq   #$60, d2
.rt_r1:
    bsr     clu_hex1
    moveq   #22, d5                         ; RD2 (T3 level drop)
    move.w  d5, d3
    moveq   #1, d4
    lea     str_crd2, a1
    bsr     print_at
    moveq   #0, d1
    move.b  (i_crd2,a3), d1
    moveq   #0, d2
    cmpi.b  #14, cur_row
    bne.s   .rt_r2
    moveq   #$60, d2
.rt_r2:
    bsr     clu_hex1
.rt_done:
    rts
clu_hex1:                                 ; d5=row, d1=value(0-15), d2=highlight -> hex1 at (row, col8)
    moveq   #0, d3                          ; clear high word first (VDP command must not carry garbage)
    move.w  d5, d3
    lsl.w   #6, d3
    addi.w  #8, d3
    add.w   d3, d3
    swap    d3
    ori.l   #$40000003, d3
    move.l  d3, (a0)
    move.b  d1, d3
    move.b  d2, d4
    bra     draw_hex1
render_noise:
    moveq   #12, d7                        ; + MODE RATE
render_psg:                               ; d7 = field count; a0 = VDP_CTRL
    bsr     render_inst_hdr               ; a3 = instrum[cur_instr]
    moveq   #0, d6                         ; field index
.prow:
    move.w  d6, d5                          ; display row = PSG_TOP + idx + group gaps
    addi.w  #PSG_TOP, d5                    ;   blank row after VOL(0), DCY(3), TRM(7), TBS(9)
    cmpi.w  #1, d6
    blo.s   .nog
    addq.w  #1, d5
    cmpi.w  #4, d6
    blo.s   .nog
    addq.w  #1, d5
    cmpi.w  #8, d6
    blo.s   .nog
    addq.w  #1, d5
    cmpi.w  #10, d6
    blo.s   .nog
    addq.w  #1, d5
.nog:
    move.w  d5, d3                          ; label at (row, col1)
    moveq   #1, d4
    move.w  d6, d0
    lsl.w   #2, d0
    lea     psg_lbl, a1
    move.l  (a1,d0.w), a1
    bsr     print_at
    lea     psg_off, a1                    ; value -> d1
    moveq   #0, d0
    move.b  (a1,d6.w), d0
    move.b  (a3,d0.w), d1
    moveq   #0, d2                          ; highlight offset (cur_row-2 == idx)
    move.b  cur_row, d0
    subq.b  #2, d0
    cmp.b   d6, d0
    bne.s   .pnh
    moveq   #$60, d2
.pnh:
    lea     psg_fmt, a1                    ; format dispatch
    move.b  (a1,d6.w), d0
    cmpi.b  #4, d0                          ; TBL: "--" when none ($FF), else the table # in hex2
    bne.s   .nottbl4
    cmpi.b  #$FF, d1
    bne.s   .ptbl_hex
    lea     str_none, a1                   ; no table -> "--"
    move.w  d5, d3
    moveq   #8, d4
    bsr     print_hl
    bra     .pnext
.ptbl_hex:
    moveq   #1, d0                          ; has a table -> fall through as hex2
.nottbl4:
    cmpi.b  #2, d0
    beq.s   .pmode
    cmpi.b  #3, d0
    beq.s   .prate
    moveq   #0, d3                          ; hex: value cell at (row, col8)
    move.w  d5, d3
    lsl.w   #6, d3
    addi.w  #8, d3
    add.w   d3, d3
    swap    d3
    ori.l   #$40000003, d3
    move.l  d3, (a0)
    move.b  d1, d3                          ; value
    move.b  d2, d4                          ; offset
    tst.b   d0
    beq.s   .ph1
    bsr     draw_hex2
    bra.s   .pnext
.ph1:
    bsr     draw_hex1
    bra.s   .pnext
.pmode:
    lea     mode_lbl, a1
    andi.w  #1, d1
    lsl.w   #2, d1
    move.l  (a1,d1.w), a1
    bra.s   .penum
.prate:
    lea     rate_lbl, a1
    andi.w  #3, d1
    lsl.w   #2, d1
    move.l  (a1,d1.w), a1
.penum:
    move.w  d5, d3                          ; print_hl(str, row, col8, offset d2)
    moveq   #8, d4
    bsr     print_hl
.pnext:
    addq.w  #1, d6
    cmp.w   d7, d6
    bne     .prow
    rts

render_fm:                                ; a0 = VDP_CTRL
    bsr     render_inst_hdr               ; INST + TYPE; a3 = instrum[cur_instr]
    moveq   #0, d6                         ; voice param: HLD VOL PAN TSP | ALGO FB AMS FMS
.vrow:
    moveq   #FM_VTOP, d3                     ; display row = FM_VTOP + idx
    add.w   d6, d3
    cmpi.w  #3, d6                           ; TSP (idx 3) moved to the right -> close its left-column gap (idx>3 up 1)
    bls.s   .vr_g1
    subq.w  #1, d3
.vr_g1:
    cmpi.w  #6, d6                           ; ALGO/FB/AMS/FMS (idx>=6) drop one row (FM-param separator)
    blo.s   .vr_pos
    addq.w  #1, d3
.vr_pos:
    moveq   #1, d4                           ; label col 1
    cmpi.w  #3, d6                           ; TSP (idx 3) -> below SWEEP: row 8, col 14
    bne.s   .vr_nts
    moveq   #8, d3
    moveq   #14, d4
    bra.s   .vr_lbl
.vr_nts:
    cmpi.w  #10, d6                          ; SWEEP (idx 10) -> below ROM with a gap: row 7, col 14
    bne.s   .vr_lbl
    moveq   #7, d3
    moveq   #14, d4
.vr_lbl:
    move.w  d6, d0
    lsl.w   #2, d0
    lea     voice_lbl, a1
    move.l  (a1,d0.w), a1
    bsr     print_at                         ; label at (d3, d4)
    moveq   #0, d0                           ; value at (d3, d4+7) -- clear high word for the VDP command
    move.w  d3, d0
    lsl.w   #6, d0
    move.w  d4, d1
    addq.w  #7, d1
    add.w   d1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     voice_off, a1
    moveq   #0, d0
    move.b  (a1,d6.w), d0
    move.b  (a3,d0.w), d3                  ; value
    moveq   #0, d4
    move.b  cur_row, d1                    ; highlight if cur_row-2 == voice idx
    subq.b  #2, d1
    cmp.b   d6, d1
    bne.s   .vnh
    cmpi.w  #NVOICE-1, d6                  ; FSWP shares its logical row with GROUP
    bne.s   .vhl
    tst.b   cur_col                        ; col 0 = FSWP; col 1 = GROUP
    bne.s   .vnh
.vhl:
    moveq   #$60, d4
.vnh:
    lea     voice_fmt, a1                  ; fmt 0 = hex1; 1 = hex2; 4 = TBL ("--" when $FF)
    move.b  (a1,d6.w), d1
    beq.s   .vh1
    cmpi.b  #4, d1
    bne.s   .vhex2
    cmpi.b  #$FF, d3                       ; TBL = none -> "--"
    bne.s   .vhex2
    move.w  #$2D, d0                       ; '-' tile (+ highlight offset), twice
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
    bra.s   .vdone
.vhex2:
    move.b  d3, d2
    lsr.b   #4, d3
    bsr     draw_hex1
    move.b  d2, d3
    bsr     draw_hex1
    bra.s   .vdone
.vh1:
    bsr     draw_hex1
.vdone:
    addq.w  #1, d6
    cmpi.w  #NVOICE, d6
    bne     .vrow
    moveq   #6, d3                          ; FM GROUP sits above FSWP in the right-hand voice column
    moveq   #14, d4
    lea     str_clu, a1
    bsr     print_at
    moveq   #0, d1
    move.b  (i_fgroup,a3), d1
    cmpi.b  #FMGRP_POWER, d1               ; malformed/legacy values display safely as OFF
    bls.s   .rfg_value
    moveq   #FMGRP_OFF, d1
.rfg_value:
    lsl.w   #2, d1
    lea     fmgroup_lbl, a1
    movea.l (a1,d1.w), a1
    moveq   #0, d2
    cmpi.b  #NVOICE+1, cur_row
    bne.s   .rfg_draw
    cmpi.b  #1, cur_col
    bne.s   .rfg_draw
    moveq   #$60, d2
.rfg_draw:
    moveq   #6, d3
    moveq   #21, d4
    bsr     print_hl
    bsr     render_bank                     ; ROM/SRAM tier-transfer cells (right of the voice params)
    moveq   #FM_OHDR, d3                    ; operator grid header (LFO moved to PROJECT screen)
    moveq   #1, d4
    lea     str_hdr_fm, a1
    bsr     print_at
    moveq   #0, d6                          ; operator row 0..3
.oprow:
    moveq   #0, d0                          ; "OPn" at (FM_OTOP+op, col1)
    move.w  d6, d0
    addi.w  #FM_OTOP, d0
    lsl.w   #6, d0
    addq.w  #1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  d6, d0
    add.w   d6, d0
    add.w   d6, d0                         ; op * 3
    lea     op_names, a1
    adda.w  d0, a1
    moveq   #2, d2
.oplbl:
    move.b  (a1)+, d0
    andi.w  #$00FF, d0
    move.w  d0, VDP_DATA
    dbra    d2, .oplbl
    moveq   #0, d5                         ; displayed param 0..10
.parm:
    moveq   #0, d0                         ; addr at (FM_OTOP+op, fm_scol[param])
    move.w  d6, d0
    addi.w  #FM_OTOP, d0
    lsl.w   #6, d0
    lea     fm_scol, a1
    moveq   #0, d1
    move.b  (a1,d5.w), d1
    add.w   d1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    cmpi.w  #FM_NPARM, d5                  ; SSG is packed in the AM byte, not an 11th stored byte
    beq.s   .pssg
    lea     fm_disp, a1                    ; display col d5 -> storage param d7 (AM shown last)
    moveq   #0, d7
    move.b  (a1,d5.w), d7
    move.w  d6, d0                         ; value = a3[i_op + op*10 + storage param]
    mulu.w  #FM_NPARM, d0
    add.w   d7, d0
    move.b  (i_op,a3,d0.w), d3
    bra.s   .pval
.pssg:
    moveq   #FM_NPARM, d7                  ; sentinel: draw the packed SSG shape
    move.w  d6, d0
    mulu.w  #FM_NPARM, d0
    move.b  (i_op+5,a3,d0.w), d3
    lsr.b   #4, d3
    cmpi.b  #8, d3                         ; malformed reserved nibble 1..7 behaves as OFF
    bhs.s   .pval
    moveq   #0, d3
.pval:
    moveq   #0, d4                          ; highlight if cur_row==NVOICE+2+op && cur_col==display col
    move.b  cur_row, d1
    subi.b  #NVOICE+2, d1
    cmp.b   d6, d1
    bne.s   .nhl
    move.b  cur_col, d1
    cmp.b   d5, d1
    bne.s   .nhl
    moveq   #$60, d4
.nhl:
    cmpi.b  #FM_NPARM, d7                  ; SSG -> two-character cell: -- or hex + blank
    bne.s   .nhsg
    tst.b   d3
    bne.s   .sgon
    move.w  #'-', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
    bra.s   .pnext
.sgon:
    bsr     draw_hex1
    move.w  #' ', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    bra.s   .pnext
.nhsg:
    cmpi.b  #5, d7                          ; AM -> a toggle box glyph, like the LFO / global-LFO screens
    bne.s   .nham
    moveq   #0, d0                          ; am 0/1 -> $7B off-box / $7D on-box
    move.b  d3, d0
    andi.w  #1, d0                         ; upper nibble is the independent SSG shape
    add.w   d0, d0
    addi.w  #$7B, d0
    add.w   d4, d0                          ; + highlight (inverse tile)
    move.w  d0, VDP_DATA
    bra.s   .pnext
.nham:
    lea     fm_pmax, a1                    ; max <= 15 -> show one nibble, else two
    move.b  (a1,d7.w), d1
    cmpi.b  #16, d1
    bhs.s   .wide
    bsr     draw_hex1
    bra.s   .pnext
.wide:
    bsr     draw_hex2
.pnext:
    addq.w  #1, d5
    cmpi.w  #FM_NCOL, d5
    bne     .parm
    addq.w  #1, d6
    cmpi.w  #4, d6
    bne     .oprow
    bsr     draw_algo_diagram             ; a3 still = instrum[cur_instr]
    moveq   #0, d5                         ; OP labels; enabled SSG shapes show as OPn:X
.eolbl:
    move.w  d5, d0                         ; d7 = this operator's SSG nibble, or 0 for OFF
    mulu.w  #FM_NPARM, d0
    moveq   #0, d7
    move.b  (i_op+5,a3,d0.w), d7
    lsr.b   #4, d7
    cmpi.b  #8, d7
    bhs.s   .eolshape
    moveq   #0, d7
.eolshape:
    moveq   #0, d0                          ; clear high word (swap below puts it in cmd low!)
    move.w  d5, d0
    lsl.w   #3, d0                         ; slot*8
    addi.w  #ENV_LBLROW*64+ENV_COL+1, d0   ; five-char label centered in the operator's 8-col lane
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  d5, d0                         ; op_names[slot*3 .. +2] = OP1/OP3/OP2/OP4
    add.w   d5, d0
    add.w   d5, d0
    lea     op_names, a1
    adda.w  d0, a1
    tst.b   d7
    bne.s   .eolon
    move.w  #' ', VDP_DATA                 ; OFF: " OPn "
    moveq   #2, d6
.eolcoff:
    move.b  (a1)+, d0
    andi.w  #$00FF, d0
    move.w  d0, VDP_DATA
    dbra    d6, .eolcoff
    move.w  #' ', VDP_DATA
    bra.s   .eolnext
.eolon:                                    ; ON: "OPn:X"
    moveq   #2, d6
.eolcon:
    move.b  (a1)+, d0
    andi.w  #$00FF, d0
    move.w  d0, VDP_DATA
    dbra    d6, .eolcon
    move.w  #':', VDP_DATA
    move.w  d7, d0
    lea     hexd, a1
    move.b  (a1,d0.w), d0
    andi.w  #$00FF, d0
    move.w  d0, VDP_DATA
.eolnext:
    addq.w  #1, d5
    cmpi.w  #4, d5
    bne     .eolbl
    rts

; draw the current algorithm's routing diagram (tilemap) for instrum a3
draw_algo_diagram:                        ; a0 = VDP_CTRL, a3 = instrument
    moveq   #0, d0
    move.b  (i_algo,a3), d0
    andi.w  #7, d0
    mulu.w  #ALGO_MAPSZ, d0
    lea     algo_maps, a2
    adda.w  d0, a2                         ; a2 = this algorithm's tilemap
    moveq   #0, d5                         ; tile row 0..ALGO_H-1
.ar:
    moveq   #0, d0                         ; addr at (ALGO_DIAG_ROW+row, ALGO_DIAG_COL)
    move.w  d5, d0
    addi.w  #ALGO_DIAG_ROW, d0
    lsl.w   #6, d0
    addi.w  #ALGO_DIAG_COL, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #ALGO_W-1, d6
.ac:
    moveq   #0, d1
    move.b  (a2)+, d1
    addi.w  #ALGO_TILEBASE, d1
    move.w  d1, VDP_DATA
    dbra    d6, .ac
    addq.w  #1, d5
    cmpi.w  #ALGO_H, d5
    bne.s   .ar
    rts

; ---- envelope diagram -----------------------------------------------------
; rasterise the current operator's ADSR shape into env_canvas, then DMA it.
; the envelope is y = f(x), so each column is one y -> no general line algo;
; consecutive columns are joined with a vertical run (env_colpix).
; env_rasterize: draw the curve into env_canvas (RAM only -- runs in the main
; loop, NOT in VBlank: it is far too heavy for the ~18k-cycle VBlank budget).
env_rasterize:
    lea     instrum, a3
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3                         ; a3 = instrum[cur_instr]
    lea     env_canvas, a1                 ; clear the whole bitmap (all 4 envelopes)
    move.w  #(ENV_TILES*32/4)-1, d0
    moveq   #0, d1
.declr:
    move.l  d1, (a1)+
    dbra    d0, .declr
    move.b  #0, env_slot                  ; draw each operator into its 64px sub-column
.deslot:
    moveq   #0, d0                         ; a4 = this slot's op params
    move.b  env_slot, d0
    mulu.w  #FM_NPARM, d0
    addi.w  #i_op, d0
    lea     0(a3,d0.w), a4
    moveq   #0, d0                         ; aPeak = (127-TL) * ENV_AMAX / 127
    move.b  (2,a4), d0
    neg.w   d0
    addi.w  #127, d0
    mulu.w  #ENV_AMAX, d0
    divu.w  #127, d0
    andi.l  #$FFFF, d0
    move.w  d0, d3                         ; d3 = aPeak
    moveq   #0, d0                         ; aSus = aPeak * (15-SL) / 15
    move.b  (9,a4), d0
    andi.w  #$0F, d0
    neg.w   d0
    addi.w  #15, d0
    mulu.w  d3, d0
    divu.w  #15, d0
    andi.l  #$FFFF, d0
    move.w  d0, d4                         ; d4 = aSus
    moveq   #0, d0                         ; aSus2 = aSus * (31-D2) / 31
    move.b  (7,a4), d0
    andi.w  #$1F, d0
    neg.w   d0
    addi.w  #31, d0
    mulu.w  d4, d0
    divu.w  #31, d0
    andi.l  #$FFFF, d0
    move.w  d0, d5                         ; d5 = aSus2
    moveq   #0, d6                         ; x base = slot*64 + 2 (1px inside the box left)
    move.b  env_slot, d6
    lsl.w   #6, d6
    addq.w  #2, d6
    lea     env_pts, a2                    ; build (x,a) breakpoints (widths halved)
    move.w  d6, (a2)+                      ; P0 x = base
    clr.w   (a2)+                          ;    a = 0
    moveq   #0, d0                         ; wA = (31-AR)>>1
    move.b  (4,a4), d0
    andi.w  #$1F, d0
    moveq   #31, d1
    sub.w   d0, d1
    lsr.w   #1, d1
    add.w   d1, d6
    move.w  d6, (a2)+                      ; P1 x
    move.w  d3, (a2)+                      ;    a = aPeak
    moveq   #0, d0                         ; wD1 = (31-D1)>>1
    move.b  (6,a4), d0
    andi.w  #$1F, d0
    moveq   #31, d1
    sub.w   d0, d1
    lsr.w   #1, d1
    add.w   d1, d6
    move.w  d6, (a2)+                      ; P2 x
    move.w  d4, (a2)+                      ;    a = aSus
    addi.w  #12, d6                        ; sustain hold (halved)
    move.w  d6, (a2)+                      ; P3 x
    move.w  d5, (a2)+                      ;    a = aSus2
    moveq   #0, d0                         ; wR = (31-RR)>>1
    move.b  (8,a4), d0
    andi.w  #$1F, d0
    moveq   #31, d1
    sub.w   d0, d1
    lsr.w   #1, d1
    add.w   d1, d6
    move.w  d6, (a2)+                      ; P4 x
    clr.w   (a2)+                          ;    a = 0
    bsr     env_decor                      ; box + dashed timing/amplitude guides (behind)
    move.w  #ENV_BOT, env_prevy            ; connector starts at this envelope's baseline
    lea     env_pts, a2                    ; draw the 4 segments
.deseg:
    move.w  (a2), d0
    move.w  2(a2), d1
    move.w  4(a2), d2
    move.w  6(a2), d3
    bsr     env_seg
    addq.l  #4, a2
    cmpa.l  #env_pts+16, a2
    bne.s   .deseg
    addq.b  #1, env_slot
    cmpi.b  #4, env_slot
    blo     .deslot
    rts

; env_upload: push ENV_CHUNK canvas tiles to VRAM and advance env_upos. Runs
; one chunk per idle VBlank frame -- a full 64-tile blit overruns H40 VBlank and
; tears the picture, so the upload is spread over several frames. Keeps env_ready
; set until the whole canvas (and the static nametable, written on the first
; chunk) has been sent. a0 = VDP_CTRL on entry.
env_upload:
    tst.b   env_ntdone                     ; nametable gets its own frame (128 words)
    bne.s   .eutiles
    st      env_ntdone
    move.b  #1, env_ready                  ; tiles follow on subsequent idle frames
    moveq   #0, d5
.eunrow:
    moveq   #0, d0                          ; clear high word (swap below puts it in cmd low!)
    move.w  d5, d0
    addi.w  #ENV_ROW, d0
    lsl.w   #6, d0
    addi.w  #ENV_COL, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.w  d5, d1
    mulu.w  #ENV_TW, d1
    addi.w  #ENV_TILEBASE, d1
    moveq   #ENV_TW-1, d2
.euncol:
    move.w  d1, VDP_DATA
    addq.w  #1, d1
    dbra    d2, .euncol
    addq.w  #1, d5
    cmpi.w  #ENV_TH, d5
    bne.s   .eunrow
    rts                                       ; nametable done -> tiles next frame
.eutiles:
    move.w  env_upos, d1                   ; VRAM addr = ENV_VRAM + env_upos*32
    lsl.w   #5, d1
    addi.w  #ENV_VRAM, d1                   ; addr spans $3400..$43FF (crosses $4000!)
    move.w  d1, d2                          ; A15,A14 -> command low word bits 1,0
    rol.w   #2, d2
    andi.w  #3, d2
    moveq   #0, d0
    move.w  d1, d0
    andi.w  #$3FFF, d0                      ; A13..A0 -> high word
    swap    d0
    or.w    d2, d0
    ori.l   #$40000000, d0
    move.l  d0, (a0)
    lea     env_canvas, a1                 ; source = env_canvas + env_upos*32
    move.w  env_upos, d1
    lsl.w   #5, d1
    adda.w  d1, a1
    move.w  #(ENV_CHUNK*16)-1, d0
.eutc:
    move.w  (a1)+, VDP_DATA
    dbra    d0, .eutc
    addi.w  #ENV_CHUNK, env_upos           ; next chunk, or finish the burst
    cmpi.w  #ENV_TILES, env_upos
    blo.s   .eumore
    clr.w   env_upos
    rts
.eumore:
    move.b  #1, env_ready                  ; more chunks -> keep going next idle frame
    rts

; env_seg: draw segment (d0=x0,d1=a0) -> (d2=x1,d3=a1); joins from env_prevy.
; clobbers d0-d7,a1; preserves a0,a2,a3.
env_seg:
    move.w  d2, d4
    sub.w   d0, d4                         ; dx
    bne.s   .esm
    move.w  d0, d5                         ; dx=0: single column at x0
    move.w  #ENV_BOT, d6
    sub.w   d3, d6
    bra.s   env_colpix
.esm:
    move.w  d0, d5                         ; x = x0
.esl:
    move.w  d3, d6                         ; a = a0 + (a1-a0)*(x-x0)/dx
    sub.w   d1, d6
    move.w  d5, d7
    sub.w   d0, d7
    muls.w  d7, d6
    divs.w  d4, d6
    add.w   d1, d6
    bpl.s   .esp
    moveq   #0, d6
.esp:
    cmpi.w  #ENV_AMAX, d6
    bls.s   .esc
    move.w  #ENV_AMAX, d6
.esc:
    move.w  #ENV_BOT, d7
    sub.w   d6, d7
    move.w  d7, d6                         ; d6 = y
    bsr     env_colpix
    addq.w  #1, d5
    cmp.w   d2, d5
    ble.s   .esl
    rts

; env_colpix: at column d5=x, fill from env_prevy to d6=y; clobbers d6,d7; keeps d0-d5
env_colpix:
    move.w  d6, d7                         ; d7 = target y
    move.w  env_prevy, d6                  ; d6 = old prev = start of the run
    move.w  d7, env_prevy                  ; remember target for the next column
    cmp.w   d7, d6                         ; iterate d6 from prev toward target d7
    ble.s   .ecu
.ecd:
    bsr     env_setpix
    subq.w  #1, d6
    cmp.w   d7, d6
    bge.s   .ecd
    rts
.ecu:
    bsr     env_setpix
    addq.w  #1, d6
    cmp.w   d7, d6
    ble.s   .ecu
    rts

; env_setpix: set colour-1 pixel at (d5=x,d6=y) in env_canvas; preserves all but flags
env_setpix:
    cmpi.w  #ENV_W, d5                     ; clamp: an off-canvas pixel would scribble
    bhs.s   .spclip                        ; past the 4 KB bitmap into the instrument pool
    cmpi.w  #ENV_H, d6
    bhs.s   .spclip
    movem.l d0-d2/a1, -(sp)
    move.w  d6, d0
    lsr.w   #3, d0
    mulu.w  #ENV_TW, d0                    ; tile_row * ENV_TW
    move.w  d5, d1
    lsr.w   #3, d1
    add.w   d1, d0                         ; + tile_col = tile index
    lsl.w   #5, d0                         ; * 32 bytes
    move.w  d6, d1
    andi.w  #7, d1
    lsl.w   #2, d1                         ; (y&7) * 4
    add.w   d1, d0
    move.w  d5, d1
    andi.w  #7, d1
    lsr.w   #1, d1                         ; (x&7) >> 1 = byte within the tile row
    add.w   d1, d0                         ; byte offset
    lea     env_canvas, a1
    move.b  #$10, d2                       ; even x -> high nibble
    btst    #0, d5
    beq.s   .spw
    move.b  #$01, d2                       ; odd x -> low nibble
.spw:
    or.b    d2, (a1,d0.w)
    movem.l (sp)+, d0-d2/a1
.spclip:
    rts

; env_hl: horizontal line/dash. d2=x0, d3=x1, d4=y, d7=0 solid / 1 dashed. keeps d2-d4,d7.
env_hl:
    move.w  d2, d5
.hll:
    tst.w   d7
    beq.s   .hlp
    btst    #0, d5                          ; dashed: only even columns
    bne.s   .hls
.hlp:
    move.w  d4, d6
    bsr     env_setpix
.hls:
    addq.w  #1, d5
    cmp.w   d3, d5
    ble.s   .hll
    rts

; env_vl: vertical line/dash. d4=x, d2=y0, d3=y1, d7=0 solid / 1 dashed. keeps d2-d4,d7.
env_vl:
    move.w  d2, d6
.vll:
    tst.w   d7
    beq.s   .vlp
    btst    #0, d6                          ; dashed: only even rows
    bne.s   .vls
.vlp:
    move.w  d4, d5
    bsr     env_setpix
.vls:
    addq.w  #1, d6
    cmp.w   d3, d6
    ble.s   .vll
    rts

; env_decor: bounding box (solid) + dashed timing/amplitude guides for env_slot.
; env_pts must hold the breakpoints; clobbers d0-d7,a1,a2.
env_decor:
    moveq   #0, d0                          ; box left = slot*64 + 1
    move.b  env_slot, d0
    lsl.w   #6, d0
    addq.w  #1, d0
    move.w  d0, d2                          ; box left
    move.w  d0, d3
    addi.w  #ENV_SUBW-3, d3                 ; box right (base+62)
    moveq   #ENV_BOXT, d4                   ; top edge
    moveq   #0, d7
    bsr     env_hl
    moveq   #ENV_BOXB, d4                   ; bottom edge
    moveq   #0, d7
    bsr     env_hl
    move.w  d2, d4                          ; left edge
    moveq   #ENV_BOXT, d2
    moveq   #ENV_BOXB, d3
    moveq   #0, d7
    bsr     env_vl
    moveq   #0, d0                          ; right edge
    move.b  env_slot, d0
    lsl.w   #6, d0
    addi.w  #ENV_SUBW-2, d0
    move.w  d0, d4
    moveq   #ENV_BOXT, d2
    moveq   #ENV_BOXB, d3
    moveq   #0, d7
    bsr     env_vl
    lea     env_pts, a2                    ; dashed vertical guides (1px inside the box)
    move.w  4(a2), d4                       ; P1.x (attack end)
    bsr     .vdash
    move.w  8(a2), d4                       ; P2.x (decay end)
    bsr     .vdash
    move.w  12(a2), d4                      ; P3.x (sustain end)
    bsr     .vdash
    moveq   #0, d0                          ; dashed horizontal guides: peak + sustain levels
    move.b  env_slot, d0
    lsl.w   #6, d0
    move.w  d0, d2
    addq.w  #2, d2                          ; curve left = base+2
    move.w  d0, d3
    addi.w  #ENV_SUBW-3, d3                 ; curve right = base+61
    lea     env_pts, a2
    move.w  #ENV_BOT, d4                     ; peak level y = ENV_BOT - aPeak
    sub.w   6(a2), d4
    moveq   #1, d7
    bsr     env_hl
    move.w  #ENV_BOT, d4                     ; sustain level y = ENV_BOT - aSus
    sub.w   10(a2), d4
    moveq   #1, d7
    bsr     env_hl
    rts
.vdash:
    moveq   #ENV_TOP, d2
    moveq   #ENV_BOT, d3
    moveq   #1, d7
    bra     env_vl

draw_hex1:                                ; d3 = value (low nibble), d4 = cursor offset
    move.b  d3, d0
    andi.w  #$000F, d0
    lea     hexd, a1
    move.b  (a1,d0.w), d0
    andi.w  #$00FF, d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

draw_hex2:
    move.b  d3, d0
    lsr.b   #4, d0
    bsr.s   .n
    move.b  d3, d0
.n:
    andi.w  #$000F, d0
    lea     hexd, a1
    move.b  (a1,d0.w), d0
    andi.w  #$00FF, d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

draw_cmd:
    moveq   #0, d0
    move.b  d3, d0
    bne.s   .v
    moveq   #'-', d0                       ; 0 = no command
    bra.s   .draw
.v:
    cmpi.b  #26, d0
    bhi.s   .ext
    addi.b  #$40, d0                       ; 1-26 -> 'A'-'Z' (H = HOP)
    bra.s   .draw
.ext:
    subi.w  #CMD_ALPHA, d0                 ; 27-33 -> dedicated alpha..theta tile
    cmpi.w  #CMD_EXT_COUNT, d0
    blo.s   .ext_ok
    moveq   #'?', d0                       ; corrupt/future command without a loaded glyph
    bra.s   .draw
.ext_ok:
    addi.w  #CMD_EXT_TILE, d0
    tst.w   d4                             ; extended glyphs have their own compact inverse bank
    beq.s   .ext_draw
    addi.w  #CMD_EXT_COUNT, d0
.ext_draw:
    move.w  d0, VDP_DATA
    rts
.draw:
    andi.w  #$00FF, d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

draw_note:
    cmpi.b  #$FF, d3
    bne.s   .real
    move.w  #'-', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
    move.w  d0, VDP_DATA
    rts
.real:
    moveq   #0, d0
    move.b  d3, d0
    divu.w  #12, d0
    move.l  d0, d1
    swap    d1
    andi.w  #$000F, d1
    add.w   d1, d1
    lea     note_names, a1
    move.b  (a1,d1.w), d2
    andi.w  #$00FF, d2
    add.w   d4, d2
    move.w  d2, VDP_DATA
    move.b  (1,a1,d1.w), d2
    andi.w  #$00FF, d2
    add.w   d4, d2
    move.w  d2, VDP_DATA
    andi.w  #$00FF, d0
    addi.w  #'0', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

; d3 = note (0-95) -> "<letter>[#]<octave>" padded to 3 cols at the VDP write pos.
; like draw_note but with no '-' separator for naturals (so "C4" / "C#4").
draw_note_compact:
    moveq   #0, d0
    move.b  d3, d0
    divu.w  #12, d0
    move.l  d0, d1
    swap    d1
    andi.w  #$000F, d1
    add.w   d1, d1
    lea     note_names, a1
    move.b  (a1,d1.w), d2                   ; pitch letter
    andi.w  #$00FF, d2
    move.w  d2, VDP_DATA
    move.b  (1,a1,d1.w), d2                 ; accidental ('-' natural / '#' sharp)
    cmpi.b  #'#', d2
    bne.s   .dncn
    andi.w  #$00FF, d2                      ; sharp -> emit '#', then octave (3 chars)
    move.w  d2, VDP_DATA
    andi.w  #$00FF, d0
    addi.w  #'0', d0
    move.w  d0, VDP_DATA
    rts
.dncn:
    andi.w  #$00FF, d0                      ; natural -> octave then a pad space (3 chars)
    addi.w  #'0', d0
    move.w  d0, VDP_DATA
    move.w  #' ', d0
    move.w  d0, VDP_DATA
    rts

; ============================================================
; multi-voice engine
; ============================================================
; set up all 10 channels from ch_config (4 bytes each: type, p1, p2, p3)
engine_init:
    lea     ch_state, a6
    lea     ch_config, a1
    moveq   #0, d2                        ; channel index = song track
.ci:
    move.b  (a1)+, d0                     ; type
    move.b  d0, c_type(a6)
    move.b  (a1)+, d1                     ; p1
    move.b  (a1)+, d3                     ; p2
    move.b  (a1)+, d4                     ; p3
    cmpi.b  #1, d0
    bne.s   .ci_psg
    move.b  d1, c_ympart(a6)              ; FM: part / chreg / key
    move.b  d3, c_ymchreg(a6)
    move.b  d4, c_ymkey(a6)
    bra.s   .ci_go
.ci_psg:
    move.b  d1, c_psgt(a6)                ; PSG square/noise: tone / vol base
    move.b  d3, c_psgv(a6)
.ci_go:
    move.b  d2, c_track(a6)
    bsr     init_ch
    lea     CHSIZE(a6), a6
    addq.b  #1, d2
    cmpi.b  #NCH, d2
    bne.s   .ci
    move.b  #GROOVE, g_gctr
    move.b  #0, g_seq
    rts

init_ch:                                  ; a6 = channel (c_type/config already set)
    move.b  #$FF, c_note(a6)
    move.w  #0, c_period(a6)
    move.b  #0, c_vol(a6)
    move.b  #0, c_estate(a6)
    move.b  #0, c_ectr(a6)
    move.b  #15, c_row(a6)
    move.b  #$FF, c_cstep(a6)            ; pre-start: first advance loads chain step 0
    move.b  #0, c_transp(a6)
    move.b  #0, c_trig(a6)
    move.b  #0, c_keyon(a6)
    move.b  #0, c_kshadow(a6)
    move.b  #$FF, c_hold(a6)             ; gate inactive (no auto key-off until a note sets it)
    move.b  #0, c_instr(a6)
    move.b  #0, c_modph(a6)
    move.b  #0, c_modph2(a6)
    move.b  #$FF, c_tbl(a6)
    move.b  #$FF, c_trow(a6)             ; so the first per-note table step lands on row 0
    move.l  #phrases, c_phrase(a6)
    move.b  #0, c_songpos(a6)            ; song row 0; chain = song[0][track]
    lea     song, a2
    moveq   #0, d0
    move.b  c_track(a6), d0
    move.b  (a2,d0.w), c_chain(a6)
    move.w  #$FFFF, c_shadowp(a6)
    move.b  #$FF, c_shadowa(a6)
    rts

invalidate_patches:                       ; instrument memory was replaced wholesale: no YM patch shadow is trustworthy
    clr.b   fm_pre_mask                    ; discard any predictions made from the previous instrument/song data
    lea     pshadow, a0
    moveq   #NCH-1, d0
.ip_all:
    move.b  #$FF, (a0)+
    dbra    d0, .ip_all
    rts

invalidate_cur_instr_patches:             ; current instrument record changed: invalidate channels using that slot
    movem.l d0-d1/a0/a6, -(sp)
    clr.b   fm_pre_mask                    ; editing during idle cancels the old background plan
    move.b  cur_instr, d1
    lea     pshadow, a0
    lea     ch_state, a6
    moveq   #NCH-1, d0
.icip_loop:
    cmp.b   c_instr(a6), d1
    bne.s   .icip_next
    move.b  #$FF, (a0)
.icip_next:
    addq.l  #1, a0
    lea     CHSIZE(a6), a6
    dbra    d0, .icip_loop
    movem.l (sp)+, d0-d1/a0/a6
    rts

fm_prewarm_plan:                          ; stopped normal load: predict each FM track's first playable instrument
    movem.l d0-d7/a0-a4, -(sp)             ; deliberately scans only the first populated SONG chain per track
    clr.b   fm_pre_mask                    ; (bounded work; later/unusual playback falls back to note-time patching)
    lea     fm_pre_inst, a0
    moveq   #5, d0
.fpp_clear:
    move.b  #$FF, (a0)+
    dbra    d0, .fpp_clear
    moveq   #0, d7                          ; FM track 0..5
.fpp_track:
    moveq   #0, d6                          ; SONG row 0..239: find this track's first valid chain
.fpp_song:
    move.w  d6, d0
    mulu.w  #NCH, d0
    add.w   d7, d0
    lea     song, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    cmpi.w  #NCHAINS, d1
    blo.s   .fpp_chain
    addq.w  #1, d6
    cmpi.w  #NSONGROWS, d6
    blo.s   .fpp_song
    bra     .fpp_next_track
.fpp_chain:
    mulu.w  #CHAIN_SIZE, d1
    lea     chains, a2
    adda.w  d1, a2                          ; a2 = first populated chain for this track
    moveq   #0, d5                          ; chain step 0..15
.fpp_step:
    moveq   #0, d1
    move.b  (a2), d1                       ; phrase reference (transpose does not affect patch choice)
    cmpi.w  #NPHRASES, d1
    bhs.s   .fpp_next_step
    lsl.w   #6, d1
    lea     phrases, a3
    adda.w  d1, a3                          ; a3 = phrase
    moveq   #15, d4                         ; phrase row 0..15
.fpp_phrase:
    moveq   #0, d0
    move.b  (a3), d0                       ; playable note?
    cmpi.w  #96, d0
    bhs.s   .fpp_next_row
    moveq   #0, d1
    move.b  1(a3), d1                      ; predicted instrument
    cmpi.w  #NINSTR, d1
    bhs.s   .fpp_next_row
    move.w  d1, d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a4
    move.b  (a4,d0.w), d0                  ; only FM(0) / PERC(5) need a YM channel patch
    beq.s   .fpp_found
    cmpi.b  #5, d0
    bne.s   .fpp_next_row
.fpp_found:
    lea     fm_pre_inst, a0
    move.b  d1, (a0,d7.w)
    bset    d7, fm_pre_mask
    bra.s   .fpp_next_track
.fpp_next_row:
    lea     4(a3), a3
    dbra    d4, .fpp_phrase
.fpp_next_step:
    lea     2(a2), a2
    addq.w  #1, d5
    cmpi.w  #16, d5
    blo.s   .fpp_step
.fpp_next_track:
    addq.w  #1, d7
    cmpi.w  #6, d7
    blo     .fpp_track
    movem.l (sp)+, d0-d7/a0-a4
    rts

fm_prewarm_service:                       ; stopped path: append up to MAXPATCH predicted patches to this SCB
    tst.b   playing
    bne.s   .fps_cancel                    ; playback owns the channels; never warm underneath sounding voices
    moveq   #0, d7                          ; FM track 0..5
    lea     ch_state, a6
.fps_loop:
    btst    d7, fm_pre_mask
    beq.s   .fps_next
    cmpi.b  #MAXPATCH, patch_done
    bhs.s   .fps_ret                       ; paced: the rest wait for a later stopped frame
    cmpi.w  #PATCH_CAP, d5
    bhi.s   .fps_ret
    lea     fm_pre_inst, a0
    moveq   #0, d1
    move.b  (a0,d7.w), d1
    cmpi.w  #NINSTR, d1
    bhs.s   .fps_drop
    bsr     emit_ch_patch                   ; silent: patch registers only, no frequency or $28 key-on
    lea     pshadow, a0
    move.b  d1, (a0,d7.w)                  ; mark warm only after the complete patch entered the SCB
    addq.b  #1, patch_done
.fps_drop:
    bclr    d7, fm_pre_mask
.fps_next:
    lea     CHSIZE(a6), a6
    addq.w  #1, d7
    cmpi.w  #6, d7
    blo.s   .fps_loop
.fps_ret:
    rts
.fps_cancel:
    clr.b   fm_pre_mask
    rts

; drop any legacy F1 A/V transient overrides; only request a full patch when one was live
clear_live_patch:
    move.b  live_algo, d0
    and.b   live_vol, d0
    and.b   live_fb, d0
    cmpi.b  #$FF, d0
    beq.s   .clp_clean
    move.b  #1, repatch
.clp_clean:
    move.b  #$FF, live_algo
    move.b  #$FF, live_vol
    move.b  #$FF, live_fb
    rts

ym_test_init:                             ; cold boot: initialise shadows without touching undocumented hardware
    clr.b   ym_test21
    clr.b   ym_test2c
    clr.b   ym_testdirty
    clr.b   csm_rate
    clr.b   csm_wire
    move.b  #2, csm_key
    rts

ym_test_reset:                            ; restore only test registers which may actually be active
    tst.b   ym_test21
    beq.s   .ytr_beta
    bset    #0, ym_testdirty              ; a non-zero alpha shadow needs one explicit $21=$00
.ytr_beta:
    tst.b   ym_test2c
    beq.s   .ytr_clear
    bset    #1, ym_testdirty              ; a non-zero beta shadow needs one explicit $2C=$00
.ytr_clear:
    clr.b   ym_test21
    clr.b   ym_test2c
    clr.b   csm_rate
    tst.b   csm_wire
    beq.s   .ytr_key
    clr.b   csm_wire
    bset    #2, ym_testdirty
.ytr_key:
    move.b  #2, csm_key                   ; never restore the old manual F3 key on transport reset
                                           ; retain already-pending zero commands in ym_testdirty
    rts

csm_refresh:                             ; after compose: apply the logical F3 gate, mixer and stem mask
    move.b  csm_rate, d0
    or.b    csm_wire, d0
    beq     .csr_done                     ; no CSM: no extra sound writes or mailbox work
    moveq   #2, d3                       ; default fallback = F3 key-off
    tst.b   ch3_spc
    beq.s   .csr_off
    tst.b   ch_state+2*CHSIZE+c_keyon
    beq.s   .csr_off
    tst.b   ch_state+2*CHSIZE+c_trig      ; defer until the note's patch/frequencies have been queued
    bne.s   .csr_off
    bsr     mix_effective
    btst    #2, d0
    beq.s   .csr_off
    tst.b   player_active
    beq.s   .csr_key
    move.w  player_mask, d0
    btst    #2, d0
    beq.s   .csr_off
.csr_key:
    moveq   #0, d0
    move.b  perc_keys, d0
    lea     perc_keymap, a0
    move.b  (a0,d0.w), d3
    lsl.b   #4, d3
    ori.b   #2, d3                       ; restore PERC's ordinary operator mask on a hand-back
    move.b  csm_rate, d0
    bra.s   .csr_save
.csr_off:
    moveq   #0, d0
.csr_save:
    cmp.b   csm_key, d3
    beq.s   .csr_rate
    move.b  d3, csm_key
    bset    #2, ym_testdirty
.csr_rate:
    cmp.b   csm_wire, d0
    beq.s   .csr_done
    move.b  d0, csm_wire
    bset    #2, ym_testdirty
.csr_done:
    rts

silence_all:                              ; STOP: cut every ringing voice -- FM key-off, PSG vol-off, wave DAC feed
    bsr     ym_test_reset                 ; test state never survives an ordinary transport stop
    move.b  #0, wave_on                   ; stop any wave-note DAC feed
    move.b  #$FF, mix_dac_owner
    lea     scb_data, a0                   ; PSG: all 4 voices -> max attenuation (silent)
    move.b  #$9F, (a0)+
    move.b  #$BF, (a0)+
    move.b  #$DF, (a0)+
    move.b  #$FF, (a0)+
    move.b  #4, scb_count
    lea     ym_data, a0                    ; FM: key-off F1-F6 ($28: op mask 0, chan 0,1,2,4,5,6)
    moveq   #0, d1
.sa_k:
    move.b  d1, d2
    cmpi.b  #3, d2
    blo.s   .sa_lo
    addq.b  #1, d2                          ; skip $28 value 3 (port-0 chan 3 is invalid)
.sa_lo:
    move.b  #0, (a0)+                       ; part 0
    move.b  #$28, (a0)+                     ; key on/off register
    move.b  d2, (a0)+                       ; channel, key bits 0 = off
    addq.b  #1, d1
    cmpi.b  #6, d1
    blo.s   .sa_k
    move.b  #6, ym_count
    bra     push_scb                        ; push (own BUSREQ); a restart re-emits via engine_play_reset

start_button:                             ; SONG Start is exactly the same all-track context launch as C+B
    tst.b   playing                       ; a stopped Start snapshots a SONG block selection for looping
    bne.s   .sb_dispatch                  ; a running Start only stops the current transport/loop
    clr.b   song_loop_active              ; ordinary starts discard any stale transient loop
    cmpi.b  #SCR_CHAIN, cur_screen         ; CHAIN Start: all tracks at this SONG-row/chain-step phase
    bne.s   .sb_song
    bsr     prepare_chain_all
    tst.b   d0                             ; an unlinked manually flipped chain refuses the launch
    beq.s   .sb_done
    bra.s   .sb_toggle
.sb_song:
    cmpi.b  #SCR_SONG, cur_screen
    bne.s   .sb_dispatch
    tst.b   sel_active
    beq.s   .sb_dispatch
    bsr     song_loop_capture
.sb_dispatch:
    cmpi.b  #SCR_SONG, cur_screen
    bne.s   .sb_toggle
    tst.b   proj_mode                     ; LIVE Start still launches the complete cursor row
    bne.s   .sb_toggle
    bra     play_context                  ; stopped: cursor start; running: ordinary stop
.sb_toggle:
    bra     toggle_play
.sb_done:
    rts

; Prepare CHAIN Start as an all-track audition of the chains referenced by the exact SONG row
; from which this editor context was entered. cur_chain may be manually flipped with A+Up/Down;
; validate the retained link so Start never launches a different, hidden arrangement context.
; Returns d0.b = 1 ready, 0 refused.
prepare_chain_all:
    lea     song, a1
    moveq   #0, d0
    move.b  cur_songrow, d0
    mulu.w  #NCH, d0
    moveq   #0, d1
    move.b  cur_chan, d1
    add.w   d1, d0
    move.b  (a1,d0.w), d0
    cmpi.b  #NCHAINS, d0
    bhs.s   .pca_bad
    cmp.b   cur_chain, d0
    bne.s   .pca_bad
    move.b  #3, play_mode
    move.b  cur_row, play_from             ; phase in 16-step chain space; each track wraps modulo its length
    bsr     song_edit_status_clear
    moveq   #1, d0
    rts
.pca_bad:
    moveq   #CHAIN_NO_LINK, d0
    bsr     song_edit_status_set
    moveq   #0, d0
    rts

toggle_play:
    move.b  playing, d0
    eori.b  #1, d0
    move.b  d0, playing
    bsr     clear_live_patch              ; play/stop = clean slate for A/V overrides
    move.b  playing, d0                   ; (ym_setup clobbered d0)
    tst.b   d0
    beq.s   .tp_stop
    cmpi.b  #3, play_mode                 ; CHAIN all-track audition is identical in SONG/LIVE projects
    beq.s   .tp_chain_all                 ; and bypasses LIVE's normal row-launch gate
    tst.b   proj_mode                     ; LIVE: Start launches the cursor row, not the full song
    bne.s   .tp_live
    bsr     prepare_song_start            ; SONG screen: absolute cursor row; other screens: row 0
    bsr     engine_play_reset
    bra.s   .tp
.tp_live:
    bsr     engine_play_reset             ; all-silent, then launch the cursor row
    tst.b   song_loop_active
    bne.s   .tp_live_loop
    bsr     live_launch_row
    bra.s   .tp
.tp_live_loop:
    bsr     live_launch_loop              ; selection: only its tracks, from its top populated cells
    bra.s   .tp
.tp_chain_all:
    bsr     engine_play_reset
    bra.s   .tp
.tp_stop:
    clr.b   song_loop_active              ; transport stop releases the snapshotted loop bounds
    bsr     silence_all                   ; STOP: silence any ringing FM / PSG / wave voice
    bsr     cont_restore_all              ; put back target patches borrowed by any active CONT bridges
    clr.b   play_mode                     ; discard any transient solo/all-chain audition context
.tp:
    rts

; Snapshot the visible SONG selection as absolute, inclusive transport bounds. Selection itself
; remains modal/highlighted; playback reads this private copy so later cursor/cancel actions cannot
; move the active loop. SONG selections are intentionally page-local (the editor's existing rule).
song_loop_capture:
    movem.l d0-d2, -(sp)
    moveq   #0, d0
    move.b  sel_row0, d0
    moveq   #0, d1
    move.b  cur_row, d1
    cmp.w   d1, d0
    bls.s   .slc_rows
    exg     d0, d1
.slc_rows:
    moveq   #0, d2
    move.b  song_page, d2
    lsl.w   #4, d2
    add.w   d2, d0
    add.w   d2, d1
    move.b  d0, song_loop_row0
    move.b  d1, song_loop_row1
    moveq   #0, d0
    move.b  sel_col0, d0
    moveq   #0, d1
    move.b  cur_col, d1
    cmp.w   d1, d0
    bls.s   .slc_cols
    exg     d0, d1
.slc_cols:
    move.b  d0, song_loop_col0
    move.b  d1, song_loop_col1
    move.b  song_loop_row0, play_from
    move.b  #1, song_loop_active
    movem.l (sp)+, d0-d2
    rts

prepare_song_start:                       ; stopped SONG-mode transport: choose the full-song launch row
    move.b  #0, play_mode
    move.b  #0, play_from                 ; outside SONG view, Start retains the master row-0 launch
    tst.b   song_loop_active              ; a selected SONG rectangle always starts from its top row
    beq.s   .pss_cursor
    move.b  song_loop_row0, play_from
    rts
.pss_cursor:
    cmpi.b  #SCR_SONG, cur_screen
    bne.s   .pss_done
    bsr     song_cursor_row               ; SONG view: page*16 + visible cursor row
    move.b  d0, play_from
.pss_done:
    rts

play_context:                             ; C+B: toggle audition of the current context
    cmpi.b  #SCR_SONG, cur_screen          ; LIVE on SONG: C+B launches the cursor's track (no toggle)
    bne.s   .pc_normal
    tst.b   proj_mode
    beq.s   .pc_normal
    bra     live_launch_track
.pc_normal:
    tst.b   proj_mode                      ; LIVE editor audition remains distinct from SONG clip launch:
    beq.s   .pc_toggle                     ; CHAIN/PHRASE/INSTR solo immediately, even over a running set
    move.b  cur_screen, d0
    cmpi.b  #SCR_CHAIN, d0
    beq.s   .pc_live_editor
    cmpi.b  #SCR_PHRASE, d0
    beq.s   .pc_live_editor
    cmpi.b  #SCR_INSTR, d0
    bne.s   .pc_toggle
.pc_live_editor:
    clr.b   song_loop_active              ; editor audition replaces any snapshotted SONG region
    tst.b   playing
    beq.s   .pc_start
    tst.b   play_mode                      ; a second C+B stops an existing editor audition
    bne.s   .pc_stop
    bsr     clear_live_patch               ; replace the running LIVE set with the isolated audition
    bsr     silence_all
    bsr     cont_restore_all               ; release any CONT bridge's borrowed target instruments first
    bra.s   .pc_start
.pc_toggle:
    tst.b   playing                        ; already playing -> stop
    beq.s   .pc_start
.pc_stop:
    move.b  #0, playing
    clr.b   song_loop_active              ; every context/transport stop releases selection-loop playback
    bsr     clear_live_patch              ; drop A/V overrides on stop
    bsr     silence_all                   ; ...and cut any ringing FM / PSG / wave voice
    bsr     cont_restore_all              ; restore target patches borrowed by CONT bridges
    clr.b   play_mode                     ; a later Start must not inherit the stopped audition mode
    rts
.pc_start:
    move.b  cur_screen, d0
    cmpi.b  #SCR_SONG, d0
    bne.s   .pc_ch
    bsr     prepare_song_start            ; SONG: exact absolute cursor row, then loop its contiguous block
    bra.s   .pc_go
.pc_ch:
    cmpi.b  #SCR_CHAIN, d0
    bne.s   .pc_ph
    move.b  #1, play_mode                 ; CHAIN: solo this track's chain
    move.b  cur_row, play_from            ; ...starting at the step under the cursor
    bra.s   .pc_go
.pc_ph:
    cmpi.b  #SCR_PHRASE, d0
    beq.s   .pc_phsolo
    cmpi.b  #SCR_INSTR, d0                ; INSTR (e.g. entered via C+-> from a phrase note): replay
    bne.s   .pc_done                      ;   the phrase/track we came from (cur_phrase/cur_chan persist)
.pc_phsolo:
    move.b  #2, play_mode                 ; PHRASE/INSTR: solo this track's phrase
.pc_go:
    move.b  #1, playing
    bsr     clear_live_patch              ; fresh A/V override state each audition
    bsr     engine_play_reset
.pc_done:
    rts

live_launch_track:                        ; C+B in LIVE: launch (cold) or queue (running) the cursor's track
    clr.b   song_loop_active              ; an explicit clip launch leaves selection-loop mode
    tst.b   playing
    bne.s   .ll_running
    move.b  #1, playing                     ; transport stopped -> start it + launch immediately
    bsr     clear_live_patch
    bsr     engine_play_reset
    bsr     live_cursor_pos               ; d1 = track, d2 = song row
    bsr     live_setup_chan
    lea     live_on, a0
    move.b  #1, (a0,d1.w)
    rts
.ll_running:
    bsr     live_cursor_pos               ; running -> quantize the launch
    bra     live_queue_track

live_cursor_pos:                          ; -> d1 = cursor track (col), d2 = song row (page*16 + cur_row)
    moveq   #0, d2
    move.b  song_page, d2
    lsl.w   #4, d2
    moveq   #0, d0
    move.b  cur_row, d0
    add.w   d0, d2
    moveq   #0, d1
    move.b  cur_col, d1
    rts

live_queue_track:                         ; d1 = track, d2 = songpos; launch / relaunch / quantized stop
    lea     song, a2                        ; cell = song[songpos][track]
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d1, d0
    move.b  (a2,d0.w), d3                  ; d3 = cell chain# ($FF = empty)
    lea     live_on, a0
    tst.b   (a0,d1.w)
    bne.s   .lqt_playing
    cmpi.b  #$FF, d3                        ; silent track: empty cell -> nothing
    beq.s   .lqt_ret
    lea     live_q, a0                       ; ...populated cell -> launch on the next master bar
    move.b  d2, (a0,d1.w)
    lea     live_when, a0
    move.b  #1, (a0,d1.w)
.lqt_ret:
    rts
.lqt_playing:
    cmpi.b  #$FF, d3                        ; playing track: empty cell -> quantized stop
    beq.s   .lqt_stop
    moveq   #0, d0                          ; a6 = this track's channel
    move.b  d1, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
    cmpi.b  #CONT_BRIDGE, c_chain(a6)     ; a bridge's c_songpos belongs to the old song
    beq.s   .lqt_relaunch                 ; any populated target cell explicitly replaces it
    move.b  c_songpos(a6), d0
    cmp.b   d2, d0
    beq.s   .lqt_stop                      ; cell == the currently-playing row -> stop
.lqt_relaunch:
    lea     live_q, a0                       ; else: relaunch when the current chain ends
    move.b  d2, (a0,d1.w)
    lea     live_when, a0
    move.b  #2, (a0,d1.w)
    rts
.lqt_stop:
    lea     live_when, a0
    move.b  #3, (a0,d1.w)                  ; stop at chain end
    rts

live_resolve_bar:                         ; master-bar boundary: start every at-bar (live_when==1) queue
    movem.l d0-d2/a0/a2/a6, -(sp)
    moveq   #0, d1
.lrb:
    lea     live_when, a0
    cmpi.b  #1, (a0,d1.w)
    bne.s   .lrb_next
    lea     live_q, a0
    moveq   #0, d2
    move.b  (a0,d1.w), d2                  ; queued songpos
    bsr     live_setup_chan               ; arm the track (d1 = track, d2 = songpos)
    lea     live_on, a0
    move.b  #1, (a0,d1.w)
    lea     live_when, a0
    move.b  #0, (a0,d1.w)                  ; consume the queue
.lrb_next:
    addq.b  #1, d1
    cmpi.b  #NCH, d1
    blo.s   .lrb
    movem.l (sp)+, d0-d2/a0/a2/a6
    rts

live_launch_row:                          ; LIVE Start: launch every populated track on the cursor row
    moveq   #0, d2                          ; songpos = song_page*16 + cur_row
    move.b  song_page, d2
    lsl.w   #4, d2
    moveq   #0, d0
    move.b  cur_row, d0
    add.w   d0, d2
    moveq   #0, d1                          ; track 0..NCH-1
.llr:
    lea     song, a2                        ; chain# at song[songpos][track]
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d1, d0
    move.b  (a2,d0.w), d0
    cmpi.b  #$FF, d0                        ; empty cell -> don't launch this track
    beq.s   .llr_next
    bsr     live_setup_chan                 ; arm the track (d1 = track, d2 = songpos)
    lea     live_on, a0
    move.b  #1, (a0,d1.w)
.llr_next:
    addq.b  #1, d1
    cmpi.b  #NCH, d1
    blo.s   .llr
    rts

live_launch_loop:                         ; LIVE Start + SONG selection: launch only selected track columns
    moveq   #0, d1
    move.b  song_loop_col0, d1
.lll_track:
    move.w  d1, d0                        ; find this track's first populated cell in the selected rows
    moveq   #0, d3
    move.b  song_loop_row0, d3
    bsr     song_loop_find
    cmpi.b  #$FF, d2
    beq.s   .lll_next                     ; an entirely empty selected column remains silent
    move.w  d3, d2
    bsr     live_setup_chan
    lea     live_on, a0
    move.b  #1, (a0,d1.w)
.lll_next:
    addq.b  #1, d1
    cmp.b   song_loop_col1, d1
    bls.s   .lll_track
    rts

; Find the next populated SONG cell for one track inside the snapshotted selection loop.
; in: d0.w = track, d3.w = desired starting row. out: d3.w = found row, d2.b = chain/$FF.
; Empty cells are skipped because SONG rows have no global duration; every track retains its
; established independent chain timing. At most the selected row count (<=16) is inspected.
song_loop_find:
    moveq   #0, d4
    move.b  song_loop_row0, d4
    moveq   #0, d5
    move.b  song_loop_row1, d5
    sub.w   d4, d5                        ; DBRA count: height - 1
    cmp.b   song_loop_row1, d3
    bls.s   .slf_cell
    move.w  d4, d3
.slf_cell:
    move.w  d3, d4
    mulu.w  #NCH, d4
    add.w   d0, d4
    lea     song, a2
    move.b  (a2,d4.w), d2
    cmpi.b  #$FF, d2
    bne.s   .slf_done
    addq.b  #1, d3
    cmp.b   song_loop_row1, d3
    bls.s   .slf_again
    moveq   #0, d3
    move.b  song_loop_row0, d3
.slf_again:
    dbra    d5, .slf_cell
    moveq   #-1, d2
.slf_done:
    rts

live_setup_chan:                          ; d1 = track, d2 = songpos; arm that channel to play from there
    clr.b   play_mode                     ; LIVE always traverses the arranged contiguous block, never a stale solo
    moveq   #0, d0
    move.b  d1, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
    move.b  #$FF, c_note(a6)
    move.b  #15, c_row(a6)
    move.b  #$FF, c_cstep(a6)             ; first advance loads chain step 0
    move.b  #0, c_transp(a6)
    move.b  #0, c_estate(a6)
    move.b  #0, c_vol(a6)
    move.b  #0, c_trig(a6)
    move.b  #0, c_keyon(a6)
    move.b  #$FF, c_kshadow(a6)           ; force a key-off of any stale note
    move.w  #$FFFF, c_shadowp(a6)
    move.b  #$FF, c_shadowa(a6)
    move.b  #$FF, c_tbl(a6)
    move.b  #$FF, c_trow(a6)
    move.l  #phrases, c_phrase(a6)
    move.b  d2, c_songpos(a6)             ; load the launch row's chain
    lea     song, a2
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d1, d0
    move.b  (a2,d0.w), c_chain(a6)
    rts

; reset every channel for playback per play_mode (kshadow=$FF forces a key-off,
; silencing any hanging FM note when switching context mid-play)
engine_play_reset:
    bsr     ym_test_reset                 ; every transport start begins from deterministic YM test state
    clr.b   fm_pre_mask                    ; an immediate start cancels unfinished speculative warming
    lea     fmgrp_owner, a0                ; FM GROUP ownership/chords/detune are transient transport state
    moveq   #16, d0                        ; 6 owners + 4 chords + busy guard + 6 fine offsets
.epr_fg:
    clr.b   (a0)+
    dbra    d0, .epr_fg
    lea     c_wbank, a0                   ; B command: clear per-channel wave-bank overrides ($FF = use iw_wave)
    moveq   #NCH-1, d0
.epr_wb:
    move.b  #$FF, (a0)+
    dbra    d0, .epr_wb
    lea     c_delay, a0                   ; D command: clear pending note-on delays
    moveq   #NCH-1, d0
.epr_dl:
    clr.b   (a0)+
    dbra    d0, .epr_dl
    lea     c_srate, a0                   ; S command: clear per-channel sample-rate overrides ($FF = use i_rate)
    moveq   #NCH-1, d0
.epr_sr:
    move.b  #$FF, (a0)+
    dbra    d0, .epr_sr
    lea     c_ssgmask, a0                 ; FM S command: no live SSG-EG overrides or pending $9x writes
    moveq   #(NCH*3)-1, d0
.epr_ssg:
    clr.b   (a0)+
    dbra    d0, .epr_ssg
    clr.b   s_set
    lea     c_fswpcfg, a0                 ; FM/PERC B command: no per-note FSWP overrides at play-start
    moveq   #NCH-1, d0
.epr_fswp:
    clr.b   (a0)+
    dbra    d0, .epr_fswp
    clr.w   c_fswpovr
    clr.b   b_set
    lea     c_eatk, a0                   ; E command: clear per-channel attack/decay overrides ($FF = use instrument)
    moveq   #(NCH*2)-1, d0
.epr_e:
    move.b  #$FF, (a0)+
    dbra    d0, .epr_e
    lea     lx_pvol, a0                   ; X command: reset per-channel PSG output level to full
    moveq   #NCH-1, d0
.epr_xp:
    move.b  #15, (a0)+
    dbra    d0, .epr_xp
    lea     c_slide, a0                   ; clear L portamento offsets + rates + the LFO TUNE offsets (contiguous)
    moveq   #(NCH*5)-1, d0
.epr_l:
    clr.b   (a0)+
    dbra    d0, .epr_l
    move.b  #GROOVE, g_gctr
    move.b  #0, groove_pos                ; restart the groove at play-start
    move.b  proj_groove, groove_sel       ; ...from the song default (G switches it live)
    move.b  #0, sync_cnt                   ; sync transport: set the port + arm a slave
    move.b  #0, sync_wait
    cmpi.b  #1, opt_sync                  ; OUT -> drive TR+TH 2-bit counter (control bits 5,6 = output)
    bne.s   .epr_syncp
    move.b  #$60, $00A1000B               ; port 2 control: TR(5) + TH(6) output
    move.b  #0, $00A10005                 ; counter starts at 0 on the lines
    bra.s   .epr_syncd
.epr_syncp:
    cmpi.b  #2, opt_sync                  ; PULSE -> drive TR only (Volca/PO clock); TH stays input
    bne.s   .epr_synci
    move.b  #$20, $00A1000B               ; port 2 control: TR(5) output
    move.b  #0, $00A10005                 ; pulse line starts low
    bra.s   .epr_syncd
.epr_synci:
    cmpi.b  #3, opt_sync                  ; IN / IN24 -> inputs; arm + latch (stale levels must not count)
    beq.s   .epr_doin
    cmpi.b  #5, opt_sync
    bne.s   .epr_syncoff
.epr_doin:
    move.b  #0, $00A1000B                 ; port 2 control: all input
    bsr     sync_read
    move.b  d0, sync_last
    move.b  #1, sync_wait                  ; armed: wait for the first external clock
    moveq   #0, d0                          ; row-clock head-start = divisor-1 so the FIRST clock plays
    cmpi.b  #5, opt_sync                  ;   row 0 with no startup race: IN(÷1)->0, IN24(÷6)->5.
    bne.s   .epr_inhs                      ;   (the slave SUBTRACTS the divisor, unlike the master which
    moveq   #5, d0                          ;    resets to 0 -- so g_gctr=GROOVE would drain GROOVE rows fast)
.epr_inhs:
    move.b  d0, g_gctr
    bra     .epr_syncd
.epr_syncoff:
    move.b  #0, $00A1000B                 ; OFF -> release the lines (inputs)
.epr_syncd:
    lea     phrase_plays, a0               ; reset I-command counts + AMP shadow at play-start
    move.w  #NPHRASES+NLFO-1, d0           ; phrase_plays (160) + lfo_amp (16) contiguous (>127: not moveq)
.rpc:
    clr.b   (a0)+
    dbra    d0, .rpc
    ; pshadow intentionally survives a transport reset: STOP only keyed voices off and the YM2612
    ; still holds its operator registers. Song/instrument replacement paths invalidate it explicitly.
    move.b  #0, g_wait                     ; W row-override off
    move.b  #0, clu_chord                 ; GROUP CHORD: no chord latched until a C sets one
    move.b  #0, clu_claim                 ; GROUP: T2/T3 start independently until a grouped T1 note claims them
    lea     lq_b0, a0                     ; clear all per-channel command slots (Q/X/O/U/F/C)
    move.w  #(c_cphase+NCH)-lq_b0-1, d0
.rlq:
    move.b  #0, (a0)+
    dbra    d0, .rlq
    lea     c_bend, a0                    ; clear P bend rates + R retrig slots
    move.w  #(c_rtctr+NCH)-c_bend-1, d0
.rlb:
    move.b  #0, (a0)+
    dbra    d0, .rlb
    lea     c_rtvol, a0                   ; clear the R decay state (c_rtvol + c_rtdrop) + any audition timer
    moveq   #(2*NCH)+1, d0
.rlrt:
    clr.b   (a0)+
    dbra    d0, .rlrt
    lea     live_on, a0                   ; LIVE: clear all per-track launch state (on/bar/q/when)
    move.w  #(live_when+NCH)-live_on-1, d0
.rlive:
    move.b  #0, (a0)+
    dbra    d0, .rlive
    moveq   #NCH-1, d7
    lea     ch_state, a6
.r:
    move.b  #$FF, c_note(a6)
    move.b  #15, c_row(a6)
    move.b  #$FF, c_cstep(a6)
    move.b  #0, c_transp(a6)
    move.b  #0, c_estate(a6)
    move.b  #0, c_vol(a6)
    move.b  #0, c_trig(a6)
    move.b  #0, c_keyon(a6)
    move.b  #$FF, c_kshadow(a6)
    move.w  #$FFFF, c_shadowp(a6)
    move.b  #$FF, c_shadowa(a6)
    move.b  #$FF, c_tbl(a6)              ; no table until the first note
    move.b  #$FF, c_trow(a6)             ; per-note table starts at row 0
    move.l  #phrases, c_phrase(a6)
    cmpi.b  #3, play_mode                 ; CHAIN Start: every track auditions its chain at cur_songrow
    beq     .chain_all
    tst.b   play_mode
    bne     .solo
    tst.b   proj_mode                     ; LIVE: every track starts muted; a launch wakes it
    bne     .mute
    moveq   #0, d1
    move.b  c_track(a6), d1               ; track index for either selection-loop or ordinary SONG setup
    tst.b   song_loop_active              ; selected SONG rectangle: only its track columns participate
    beq.s   .epr_song
    cmp.b   song_loop_col0, d1
    blo     .mute
    cmp.b   song_loop_col1, d1
    bhi     .mute
    move.w  d1, d0
    moveq   #0, d3
    move.b  song_loop_row0, d3
    bsr     song_loop_find                ; start at first populated cell; all-empty column stays silent
    cmpi.b  #$FF, d2
    beq.s   .epr_silent
    move.b  d3, c_songpos(a6)
    move.b  d2, c_chain(a6)
    bra     .next
.epr_song:
    lea     song, a2                       ; full song: begin at the exact play_from row. At block end,
                                           ;   advance_song walks back up and loops the contiguous block.
                                           ;   Empty at play_from = silent for this track.
    moveq   #0, d2
    move.b  play_from, d2
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d1, d0
    cmpi.b  #$FF, (a2,d0.w)               ; no content at the exact start row -> stay + silent
    beq.s   .epr_silent
.epr_load:
    move.b  d2, c_songpos(a6)
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d1, d0
    move.b  (a2,d0.w), c_chain(a6)
    bra     .next
.epr_silent:
    move.b  play_from, c_songpos(a6)
    move.b  #$FF, c_chain(a6)
    bra     .next
.chain_all:
    moveq   #0, d1                        ; fetch this track's chain from the retained source SONG row
    move.b  c_track(a6), d1
    moveq   #0, d2
    move.b  cur_songrow, d2
    move.w  d2, d0
    mulu.w  #NCH, d0
    add.w   d1, d0
    lea     song, a2
    move.b  (a2,d0.w), d2
    cmpi.b  #NCHAINS, d2
    bhs     .mute
    move.b  d2, c_chain(a6)
    move.b  cur_songrow, c_songpos(a6)
    mulu.w  #CHAIN_SIZE, d2
    lea     chains, a2
    adda.w  d2, a2                        ; a2 = this track's chain
    moveq   #0, d3                        ; count its populated contiguous steps (1..16)
.ca_len:
    cmpi.w  #16, d3
    bhs.s   .ca_phase
    move.w  d3, d0
    add.w   d0, d0
    cmpi.b  #$FF, (a2,d0.w)
    beq.s   .ca_phase
    addq.w  #1, d3
    bra.s   .ca_len
.ca_phase:
    tst.w   d3
    beq     .mute                          ; a referenced but empty chain remains silent
    moveq   #0, d0
    move.b  play_from, d0                  ; selected step modulo this track's chain length
.ca_mod:
    cmp.w   d3, d0
    blo.s   .ca_seed
    sub.w   d3, d0
    bra.s   .ca_mod
.ca_seed:
    subq.b  #1, d0                         ; first engine advance lands on the calculated step
    move.b  d0, c_cstep(a6)
    bra.s   .next
.solo:
    move.b  c_track(a6), d0               ; solo: only cur_chan is active
    cmp.b   cur_chan, d0
    bne.s   .mute
    cmpi.b  #1, play_mode
    bne.s   .phsolo
    move.b  cur_chain, c_chain(a6)         ; chain-solo
    move.b  play_from, d0                  ; ...from the cursor's chain step
    subq.b  #1, d0                         ; engine advances to play_from on tick 1
    move.b  d0, c_cstep(a6)
    bra.s   .next
.phsolo:                                  ; phrase-solo: load cur_phrase
    move.b  #0, c_chain(a6)               ; placeholder (non-$FF = active)
    moveq   #0, d0
    move.b  cur_phrase, d0
    lsl.w   #6, d0
    lea     phrases, a2
    adda.w  d0, a2
    move.l  a2, c_phrase(a6)
    bra.s   .next
.mute:
    move.b  #$FF, c_chain(a6)              ; inactive (silenced)
.next:
    lea     CHSIZE(a6), a6
    dbra    d7, .r
    rts

; ---- per tick: fold the 16 software FM LFOs into the SCB's YM write list. a5 = YM ptr, d5 = count
; (both in/out). Each on-LFO modulates its target channel's FM param additively around the
; channel's patch value and appends one YM write; the diff isn't needed because we only emit
; when the LFO is on. Resync resets phase on note / phrase / chain start per c_lfosync.
fmlfo_tick:
    movem.l d0-d4/d6-d7/a1-a4, -(sp)
    lea     c_lfopitch, a1                  ; clear all TUNE pitch offsets first (an off LFO -> no detune)
    moveq   #NCH-1, d0
.flt_pclr:
    clr.w   (a1)+
    dbra    d0, .flt_pclr
    lea     lfo_cfg, a2
    moveq   #0, d6                          ; LFO index = phase index 0..NLFO-1
.flt:
    move.b  (LF_FLAGS,a2), d0
    btst    #0, d0                          ; LFO enabled?
    beq     .fltn
    moveq   #0, d1                          ; a3 = target channel
    move.b  (LF_CHAN,a2), d1
    cmpi.b  #NCH, d1
    bhs     .fltn
    mulu.w  #CHSIZE, d1
    lea     ch_state, a3
    adda.w  d1, a3
    tst.b   cont_active                     ; during a CONT overlap the runtime bank is the source bank;
    beq.s   .flt_type                       ; do not let it touch target clips launched alongside bridges
    cmpi.b  #CONT_BRIDGE, c_chain(a3)
    bne     .fltn
.flt_type:
    cmpi.b  #1, c_type(a3)                  ; only FM channels carry these registers
    bne     .fltn
    move.b  (LF_FLAGS,a2), d0               ; resync mode: 0 note / 1 phrase / 2 free / 3 chain
    lsr.b   #1, d0
    andi.w  #3, d0
    cmpi.b  #LFRS_FREE, d0
    beq.s   .flnors
    move.b  c_lfosync(a3), d1               ; mode value maps to event bit: 0 note, 1 phrase, 3 chain
    btst    d0, d1
    beq.s   .flnors
    lea     lfo_phase, a4                    ; resync: restart 16-bit phase at offset*16 (hi byte)
    moveq   #0, d1
    move.b  (LF_POFF,a2), d1
    lsl.w   #4, d1
    lsl.w   #8, d1
    move.w  d6, d3
    add.w   d3, d3
    move.w  d1, (a4,d3.w)
.flnors:
    moveq   #0, d1                           ; advance 16-bit phase by the rate curve (full byte):
    move.b  (LF_RATE,a2), d1                 ; inc = (rate^2 >> 4) + rate -> fine at the slow end,
    move.w  d1, d3                            ; ~0 (frozen) at 0, ~3.9 Hz at FF
    mulu.w  d3, d3
    lsr.w   #4, d3
    add.w   d3, d1
    move.w  d6, d3
    add.w   d3, d3
    lea     lfo_phase, a4
    move.w  (a4,d3.w), d2
    add.w   d1, d2
    move.w  d2, (a4,d3.w)
    lsr.w   #8, d2                            ; integer part 0-255 -> shape per DIR
    move.b  (LF_FLAGS,a2), d3                 ; DIR (flags bits 3-4): 0 BOTH, 1 UP, 2 DOWN
    lsr.b   #3, d3
    andi.w  #3, d3
    beq.s   .dboth
    andi.w  #$7F, d2                          ; UP/DOWN: half phase = sawtooth at 2x rate
    cmpi.b  #2, d3
    bne.s   .flt1                             ; UP = rising ramp
    move.w  #127, d3                          ; DOWN = falling ramp
    sub.w   d2, d3
    move.w  d3, d2
    bra.s   .flt1
.dboth:
    cmpi.w  #128, d2                          ; full triangle fold -> -64..63
    blo.s   .flt1
    move.w  #255, d3
    sub.w   d2, d3
    move.w  d3, d2
.flt1:
    subi.w  #64, d2
    moveq   #0, d1
    move.b  (LF_DEPTH,a2), d1
    muls.w  d2, d1                           ; depth * tri
    asr.w   #5, d1                           ; >> 5 -> swing ~ +/- 2*depth
    move.w  d1, d0                           ; AMP bar: stash |delta|>>2 (cap 7) for this LFO
    bpl.s   .fmapos
    neg.w   d0
.fmapos:
    lsr.w   #2, d0
    cmpi.w  #7, d0
    bls.s   .fmacap
    moveq   #7, d0
.fmacap:
    lea     lfo_amp, a4
    move.b  d0, (a4,d6.w)
    move.b  (LF_PARM,a2), d0               ; --- TUNE (pitch) target: a per-channel fnum offset ---
    cmpi.b  #LFP_TUNE, d0
    bne.s   .flnottune
    tst.b   c_keyon(a3)                    ; only while a note is on
    beq     .fltn
    moveq   #0, d0
    move.b  c_track(a3), d0
    add.w   d0, d0                          ; track*2 -> c_lfopitch (word)
    lea     c_lfopitch, a4
    add.w   d1, (a4,d0.w)                  ; accumulate the LFO delta into the pitch offset
    cmpi.w  #YM_CAP, d5                    ; SCB headroom -> re-emit this channel's frequency this tick
    bhi     .fltn
    movea.l a3, a6                         ; channel-aware dispatch: ordinary FM uses $A4/$A0;
    bsr     ch_freq_send                   ;   PERC must preserve/re-emit its four CH3-special frequencies
    bra     .fltn
.flnottune:
    moveq   #0, d0                           ; param table entry -> a4 = {patch_off, reg, max}
    move.b  (LF_PARM,a2), d0
    cmpi.w  #FMLFO_NPARM, d0
    bhs     .fltn
    mulu.w  #6, d0
    lea     fmlfo_ptab, a4
    adda.w  d0, a4
    moveq   #0, d0                          ; the target channel's effective FM patch
    move.b  c_instr(a3), d0                ; (PERC parameter LFOs modulate BASE; TUNE was
    bsr     fm_patch_ptr_a1                 ;  special-cased above and retains PERC frequencies)
    moveq   #0, d3                           ; base = patch param value
    move.b  (a4), d3
    moveq   #0, d2
    move.b  (a1,d3.w), d2
    add.w   d1, d2                           ; + LFO delta
    bpl.s   .flc0
    moveq   #0, d2
.flc0:
    moveq   #0, d3
    move.b  (2,a4), d3                       ; clamp to the param's max
    cmp.w   d3, d2
    bls.s   .flc1
    move.w  d3, d2
.flc1:
    moveq   #0, d3                           ; compose register byte: (value<<shift)|(co<<coshift)
    move.b  (3,a4), d3                       ; shift
    lsl.b   d3, d2
    move.b  (4,a4), d3                       ; co-param patch off ($FF = register holds only this)
    cmpi.b  #$FF, d3
    beq.s   .flnoco
    moveq   #0, d0
    move.b  (a1,d3.w), d0                    ; co-param value from the patch
    move.b  (5,a4), d3                       ; co shift
    lsl.b   d3, d0
    or.b    d0, d2
.flnoco:
    move.b  c_ympart(a3), (a5)+             ; append YM write: part, reg+chreg, value
    move.b  (1,a4), d3
    add.b   c_ymchreg(a3), d3
    move.b  d3, (a5)+
    move.b  d2, (a5)+
    addq.w  #1, d5
.fltn:
    lea     LF_SIZE(a2), a2
    addq.w  #1, d6
    cmpi.w  #NLFO, d6
    bne     .flt
    lea     ch_state+c_lfosync, a3          ; consume the resync flags for next tick
    moveq   #NCH-1, d7
.flclr:
    clr.b   (a3)
    lea     CHSIZE(a3), a3
    dbra    d7, .flclr
    movem.l (sp)+, d0-d4/d6-d7/a1-a4
    rts

; FM LFO param table: {patch off, YM reg, max, shift, co-param patch off ($FF=none), co shift}.
; Packed registers (DT+MUL in $30, FB+ALGO in $B0) recompose the co-param from the patch.
fmlfo_ptab:
    dc.b i_op+0*10+2, $40, 127, 0, $FF, 0           ; 0  TL S1
    dc.b i_op+1*10+2, $44, 127, 0, $FF, 0           ; 1  TL S3
    dc.b i_op+2*10+2, $48, 127, 0, $FF, 0           ; 2  TL S2
    dc.b i_op+3*10+2, $4C, 127, 0, $FF, 0           ; 3  TL S4
    dc.b i_op+0*10+1, $30, 7, 4, i_op+0*10+0, 0     ; 4  DT S1 (packed w/ MUL)
    dc.b i_op+1*10+1, $34, 7, 4, i_op+1*10+0, 0     ; 5  DT S3
    dc.b i_op+2*10+1, $38, 7, 4, i_op+2*10+0, 0     ; 6  DT S2
    dc.b i_op+3*10+1, $3C, 7, 4, i_op+3*10+0, 0     ; 7  DT S4
    dc.b i_op+0*10+0, $30, 15, 0, i_op+0*10+1, 4    ; 8  MUL S1 (packed w/ DT)
    dc.b i_op+1*10+0, $34, 15, 0, i_op+1*10+1, 4    ; 9  MUL S3
    dc.b i_op+2*10+0, $38, 15, 0, i_op+2*10+1, 4    ; A  MUL S2
    dc.b i_op+3*10+0, $3C, 15, 0, i_op+3*10+1, 4    ; B  MUL S4
    dc.b i_fb,   $B0, 7, 3, i_algo, 0               ; C  FB (packed w/ ALGO)
    dc.b i_algo, $B0, 7, 0, i_fb, 3                 ; D  ALGO (packed w/ FB)
    dc.b i_op+0*10+4, $50, 31, 0, i_op+0*10+3, 6    ; AR1 attack  (packed w/ RS)
    dc.b i_op+1*10+4, $54, 31, 0, i_op+1*10+3, 6    ; AR3
    dc.b i_op+2*10+4, $58, 31, 0, i_op+2*10+3, 6    ; AR2
    dc.b i_op+3*10+4, $5C, 31, 0, i_op+3*10+3, 6    ; AR4
    dc.b i_op+0*10+6, $60, 31, 0, i_op+0*10+5, 7    ; D1R1 decay1 (packed w/ AM)
    dc.b i_op+1*10+6, $64, 31, 0, i_op+1*10+5, 7    ; D1R3
    dc.b i_op+2*10+6, $68, 31, 0, i_op+2*10+5, 7    ; D1R2
    dc.b i_op+3*10+6, $6C, 31, 0, i_op+3*10+5, 7    ; D1R4
    dc.b i_op+0*10+7, $70, 31, 0, $FF, 0            ; D2R1 decay2 (alone)
    dc.b i_op+1*10+7, $74, 31, 0, $FF, 0            ; D2R3
    dc.b i_op+2*10+7, $78, 31, 0, $FF, 0            ; D2R2
    dc.b i_op+3*10+7, $7C, 31, 0, $FF, 0            ; D2R4
    dc.b i_op+0*10+8, $80, 15, 0, i_op+0*10+9, 4    ; RR1 release (packed w/ SL)
    dc.b i_op+1*10+8, $84, 15, 0, i_op+1*10+9, 4    ; RR3
    dc.b i_op+2*10+8, $88, 15, 0, i_op+2*10+9, 4    ; RR2
    dc.b i_op+3*10+8, $8C, 15, 0, i_op+3*10+9, 4    ; RR4
    dc.b i_op+0*10+9, $80, 15, 4, i_op+0*10+8, 0    ; SL1 sustain (packed w/ RR)
    dc.b i_op+1*10+9, $84, 15, 4, i_op+1*10+8, 0    ; SL3
    dc.b i_op+2*10+9, $88, 15, 4, i_op+2*10+8, 0    ; SL2
    dc.b i_op+3*10+9, $8C, 15, 4, i_op+3*10+8, 0    ; SL4
LFP_TUNE    equ 34                  ; FM LFO param 34 = TUNE (pitch): no fmlfo_ptab entry, special-cased in fmlfo_tick
FMLFO_NPARM equ 35
    even

; ECHO: each engine tick (after the row advance, before compose), capture the input voice's
; (note,keyon,trig,instr) into the ring and drive the target voice(s) from the delayed slots --
; overriding their phrase, so the echo "owns" them. FM modes re-trigger via c_trig + compose_fm's
; patch/key path. (Tick = frame for now; becomes the groove tick when grooves land.)
is_echo_target:                           ; a6 = channel -> d0 = 1 if it's an echo target for echo_mode
    moveq   #0, d0
    tst.b   cont_active                    ; target echo is suspended until every source bridge retires
    bne.s   .iet_no
    tst.b   echo_mode
    beq.s   .iet_no
    moveq   #0, d1
    move.b  c_track(a6), d1
    move.b  echo_mode, d2
    moveq   #0, d3                          ; input base track: 0 (F-modes) or 6 (T-modes)
    cmpi.b  #2, d2
    bls.s   .iet_b
    moveq   #6, d3
.iet_b:
    addq.b  #1, d3                          ; target 1 = input+1
    cmp.b   d1, d3
    beq.s   .iet_yes
    cmpi.b  #2, d2                          ; target 2 = input+2, only in modes 2/4
    beq.s   .iet_t2
    cmpi.b  #4, d2
    bne.s   .iet_no
.iet_t2:
    addq.b  #1, d3
    cmp.b   d1, d3
    bne.s   .iet_no
.iet_yes:
    moveq   #1, d0
.iet_no:
    rts

echo_tick:
    tst.b   cont_active                    ; never route target-song echo through source bridge state
    bne     .et_ret
    tst.b   echo_mode
    beq     .et_ret
    moveq   #0, d2                          ; input base track: F1 (0) for modes 1/2, T1 (6) for 3/4
    move.b  echo_mode, d0
    cmpi.b  #2, d0
    bls.s   .et_inb
    moveq   #6, d2
.et_inb:
    moveq   #0, d0                          ; a0 = ring[head]
    move.b  echo_head, d0
    andi.w  #$3F, d0
    lsl.w   #2, d0
    lea     echo_ring, a0
    adda.w  d0, a0
    move.w  d2, d1                          ; a1 = input channel state
    mulu.w  #CHSIZE, d1
    lea     ch_state, a1
    adda.w  d1, a1
    move.b  c_note(a1), (a0)               ; capture note + instr always; hold + trig per voice type
    move.b  c_instr(a1), 3(a0)
    cmpi.b  #1, c_type(a1)
    bne.s   .et_cpsg
    move.b  c_keyon(a1), 1(a0)             ; FM input: hold = c_keyon, trig = c_trig
    move.b  c_trig(a1), 2(a0)
    bra.s   .et_cap
.et_cpsg:
    moveq   #0, d0                          ; PSG input: hold = (c_estate != 0)
    tst.b   c_estate(a1)
    beq.s   .et_ph
    moveq   #1, d0
.et_ph:
    move.b  d0, 1(a0)
    moveq   #0, d0                          ;            trig = attack just started (estate 1, ectr 0)
    cmpi.b  #1, c_estate(a1)
    bne.s   .et_pt
    tst.b   c_ectr(a1)
    bne.s   .et_pt
    moveq   #1, d0
.et_pt:
    move.b  d0, 2(a0)
.et_cap:
    addq.b  #1, d2                          ; target 1 = input+1, delay TAP1, reduction RD1, pan L
    move.b  echo_tap1, d0
    move.b  echo_rd1, d3
    move.b  #$C0, d5
    tst.b   echo_ster
    beq.s   .et_p1
    move.b  #$80, d5                        ; STER: tap1 = left
.et_p1:
    bsr     echo_replay
    move.b  echo_mode, d0                  ; target 2 (modes 2/4) = input+2, delay TAP2, RD2, pan R
    cmpi.b  #2, d0
    beq.s   .et_t2
    cmpi.b  #4, d0
    bne.s   .et_adv
.et_t2:
    addq.b  #1, d2
    move.b  echo_tap2, d0
    move.b  echo_rd2, d3
    move.b  #$C0, d5
    tst.b   echo_ster
    beq.s   .et_p2
    move.b  #$40, d5                        ; STER: tap2 = right
.et_p2:
    bsr     echo_replay
.et_adv:
    addq.b  #1, echo_head
.et_ret:
    rts

echo_replay:                              ; d2 = target track, d0 = tap delay, d3 = RD; drive from ring[head-tap]
    moveq   #0, d1
    move.b  echo_head, d1
    sub.b   d0, d1
    andi.w  #$3F, d1
    lsl.w   #2, d1
    lea     echo_ring, a0
    adda.w  d1, a0
    move.w  d2, d1
    mulu.w  #CHSIZE, d1
    lea     ch_state, a1
    adda.w  d1, a1
    move.b  (a0), c_note(a1)
    move.b  3(a0), c_instr(a1)
    cmpi.b  #1, c_type(a1)
    bne.s   .er_psg
    move.b  1(a0), c_keyon(a1)             ; FM target: re-key + patch via compose_fm's c_trig path
    move.b  2(a0), c_trig(a1)
    moveq   #15, d4                          ; RD level drop: ride the X-command carrier-TL path
    sub.b   d3, d4                           ; lx_vol = 15 - RD (full..silent); atten = RD*8 below stored
    bpl.s   .er_v
    moveq   #0, d4
.er_v:
    lea     lx_vol, a0
    move.b  d4, (a0,d2.w)
    lea     lx_dirty, a0
    move.b  #1, (a0,d2.w)
    lea     lo_b4, a0                        ; STER stereo: pan tap L/R ($C0 center = STER off; FM only)
    move.b  d5, (a0,d2.w)
    lea     lo_dirty, a0
    move.b  #1, (a0,d2.w)
    rts
.er_psg:
    tst.b   2(a0)                            ; PSG target: restart the AHD envelope on a note-on edge
    beq.s   .er_pret                         ;   (PSG mono -> no stereo; RD applied post-env in echo_psg_rd)
    move.b  #1, c_estate(a1)
    move.b  #0, c_ectr(a1)
    move.b  #0, c_vol(a1)
.er_pret:
    rts

; PSG echo RD -- runs in the .ch loop *after* env_ch has set c_vol from the envelope (FM rides lx_vol
; instead). For a PSG echo target, drop c_vol by the tap's RD (= +RD steps of attenuation, clamped).
echo_psg_rd:
    cmpi.b  #1, c_type(a6)                  ; FM target's RD goes through lx_vol -> nothing to do here
    beq.s   .epr_ret
    bsr     is_echo_target                  ; also confirms echo on + a6 is target1/target2 for the mode
    tst.b   d0
    beq.s   .epr_ret
    move.b  echo_rd1, d2
    cmpi.b  #8, c_track(a6)                 ; target 2 (T3) carries RD2; target 1 (T2) RD1
    bne.s   .epr_ap
    move.b  echo_rd2, d2
.epr_ap:
    moveq   #0, d1
    move.b  c_vol(a6), d1
    sub.b   d2, d1
    bpl.s   .epr_v
    moveq   #0, d1
.epr_v:
    move.b  d1, c_vol(a6)
.epr_ret:
    rts

; R retrigger decay (PSG) -- runs in the .ch loop after the envelope sets c_vol (FM rides lx_vol via
; compose_fm instead). Drop c_vol by c_rtdrop[track], the accumulated per-re-strike attenuation.
retrig_psg_rd:
    cmpi.b  #1, c_type(a6)                  ; FM target -> handled in the carrier-TL path, skip
    beq.s   .rpr_ret
    moveq   #0, d0
    move.b  c_track(a6), d0
    lea     c_rtdrop, a1
    move.b  (a1,d0.w), d1
    beq.s   .rpr_ret                        ; no decay
    moveq   #0, d2
    move.b  c_vol(a6), d2
    sub.b   d1, d2
    bpl.s   .rpr_w
    moveq   #0, d2
.rpr_w:
    move.b  d2, c_vol(a6)
.rpr_ret:
    rts

; R-command re-strike for a KIT instrument hosted on an FM track. KIT notes bypass
; compose_fm, so their c_trig would otherwise only try to key the silent FM voice.
; Restart the same kit/pad through the DAC, using dac_play_retrig so c_rtdrop selects
; a progressively quieter pre-shifted PCM pool. Preserve hold_tick's live registers.
retrig_kit_dac:
    movem.l d0-d2/a1/a4, -(sp)
    cmpi.b  #1, c_type(a6)                  ; only FM tracks can host KIT instruments
    bne.s   .rkd_done
    bsr     mix_is_audible                  ; muted track consumes retriggers but cannot steal the DAC
    tst.b   d0
    beq.s   .rkd_muted
    lea     instrum, a4
    moveq   #0, d2
    move.b  c_instr(a6), d2
    mulu.w  #INSTR_SIZE, d2
    cmpi.b  #1, (i_type,a4,d2.w)
    bne.s   .rkd_done
    tst.b   player_active                   ; stem passes expose the physical DAC as F6
    beq.s   .rkd_play
    move.w  player_mask, d0
    btst    #5, d0
    beq.s   .rkd_consume
.rkd_play:
    move.b  (i_kit,a4,d2.w), d0
    moveq   #0, d1
    move.b  c_note(a6), d1
    andi.w  #$0F, d1
    lea     0(a4,d2.w), a1                  ; same instrument retains its KIT, VOL and RATE
    bsr     dac_play_retrig
    move.b  c_track(a6), mix_dac_owner
.rkd_consume:
    move.b  #0, wave_on                     ; a KIT re-strike owns (or masks) the DAC path
    move.b  #0, c_keyon(a6)
    move.b  #0, c_trig(a6)                  ; do not fall through to the FM key-on composer
    bra.s   .rkd_done
.rkd_muted:
    move.b  #0, c_keyon(a6)
    move.b  #0, c_trig(a6)
.rkd_done:
    movem.l (sp)+, d0-d2/a1/a4
    rts

; --- Groove clock (Phase 1) -----------------------------------------------------------------------
; Grooves are the clock: each song row lasts active-groove[groove_pos] ticks (1 tick = 1 VBlank
; frame); groove_pos cycles through the groove (wraps at 16 or on a 0 entry = short groove). A flat
; groove (all GROOVE) reproduces the old fixed frames/row. TMPO/T are reconnected as a groove scaler
; in a later phase; for now they don't drive row timing.
; Register-clean (preserve d1/a0) as hygiene -- they run every tick on the engine's hot path.
; Verified: with a straight groove the SCB register-write stream is byte-identical to the old
; fixed-tempo path (audio differs only by sub-frame write phase, which is inaudible on hardware).
groove_cur:                               ; -> d0.b = tick-count for the current row (only d0 changes)
    movem.l d1/a0, -(sp)
    moveq   #0, d0
    move.b  groove_pos, d0
    cmpi.b  #NGROOVES, groove_sel         ; == 16 -> the CONT scratch groove (tempo glide, CONT.md 3.2)
    beq.s   .gc_scr
    moveq   #0, d1
    move.b  groove_sel, d1
    lsl.w   #4, d1                         ; groove_sel * 16 (GRVLEN)
    add.w   d0, d1
    lea     grooves, a0
    move.b  (a0,d1.w), d0
    bra.s   .gc_z
.gc_scr:
    lea     cont_scratch_grv, a0
    move.b  (a0,d0.w), d0                 ; cont_scratch_grv[groove_pos]
.gc_z:
    bne.s   .gc_ok
    moveq   #GROOVE, d0                    ; empty slot -> safe fallback (don't stall on a 0)
.gc_ok:
    movem.l (sp)+, d1/a0
    rts

groove_step:                              ; advance groove_pos to the next row's slot (no register change)
    movem.l d0-d1/a0, -(sp)
    moveq   #0, d0
    move.b  groove_pos, d0
    addq.b  #1, d0
    cmpi.b  #16, d0                        ; GRVLEN -> wrap
    bhs.s   .gs_wrap
    cmpi.b  #NGROOVES, groove_sel         ; the CONT scratch groove?
    beq.s   .gs_scr
    moveq   #0, d1                         ; next slot 0 (groove shorter than 16) -> wrap too
    move.b  groove_sel, d1
    lsl.w   #4, d1
    add.w   d0, d1
    lea     grooves, a0
    tst.b   (a0,d1.w)
    bne.s   .gs_set
    bra.s   .gs_wrap
.gs_scr:
    lea     cont_scratch_grv, a0
    tst.b   (a0,d0.w)                      ; cont_scratch_grv[pos+1] nonzero -> keep, else wrap
    bne.s   .gs_set
.gs_wrap:
    moveq   #0, d0
.gs_set:
    move.b  d0, groove_pos
    movem.l (sp)+, d0-d1/a0
    rts

; --- Sync clock (DE-9 controller port 2; native 2-bit counter, ports from SMSGGDJ) ---------------
; TR = data bit 5, TH = data bit 6 ($A10005); control $A1000B (bit set = that pin is an output).
; One count per engine tick (= 24 PPQN at groove 6). MASTER drives it, SLAVE reads (read-last)&3.
sync_read:                                ; -> d0.b = the 2-bit counter on TR+TH
    moveq   #0, d0
    move.b  $00A10005, d0
    lsr.b   #5, d0
    andi.b  #3, d0
    rts

sync_out:                                 ; OUT: one clock per row -> bump the 2-bit counter, drive TR+TH.
    moveq   #0, d0                          ; called from .do_adv (each row play), not every frame.
    move.b  sync_cnt, d0
    addq.b  #1, d0
    andi.b  #3, d0
    move.b  d0, sync_cnt
    lsl.b   #5, d0                          ; counter -> data bits 5,6
    move.b  d0, $00A10005
    rts

sync_pulse_out:                           ; PULSE: TR (bit5) high for one tick every 12 ticks (2 PPQN)
    moveq   #0, d0
    move.b  sync_cnt, d0
    bne.s   .spo_low
    move.b  #$20, $00A10005               ; tick 0 -> TR high (the clock edge)
    bra.s   .spo_inc
.spo_low:
    move.b  #0, $00A10005                 ; TR low for the other 11 ticks
.spo_inc:
    addq.b  #1, d0
    cmpi.b  #12, d0                          ; PULSE_DIV = 12 ticks per pulse
    blo.s   .spo_st
    moveq   #0, d0
.spo_st:
    move.b  d0, sync_cnt
    rts

sync_in_delta:                            ; IN: -> d3.b = engine ticks to run this frame (0-3); handles arming
    bsr     sync_read                     ; d0 = current counter
    moveq   #0, d3
    move.b  d0, d3
    sub.b   sync_last, d3                  ; d3 = (read - last) & 3 = clocks since last frame
    andi.b  #3, d3
    move.b  d0, sync_last
    tst.b   sync_wait                        ; armed, still waiting for the first clock?
    beq.s   .sid_ret
    tst.b   d3
    beq.s   .sid_zero                       ; no clock yet -> hold (stay armed)
    move.b  #0, sync_wait                  ; first clock = start; count as exactly one tick
    moveq   #1, d3                          ;   (don't over-count the idle->counter jump)
.sid_ret:
    rts
.sid_zero:
    moveq   #0, d3
    rts

engine_tick:
    tst.b   save_busy                     ; save/load owns SAVE_BASE: defer every engine-side mutation
    beq.s   .et_ready
    rts
.et_ready:
    move.b  #0, patch_done                ; FM operator-patch budget: reset the per-tick counter (MAXPATCH/tick)
    move.b  #0, fm_keypend                ; key-ons are collected after patch/frequency preparation
    move.b  opt_sync, d0                  ; detect MIDI-takeover entry/exit (silence + pin reconfig)
    cmp.b   sync_shadow, d0
    beq.s   .smc_done
    move.b  sync_shadow, d1
    move.b  d0, sync_shadow
    cmpi.b  #4, d0                         ; entering MIDI?
    beq.s   .smc_act
    cmpi.b  #4, d1                         ; ...or leaving MIDI?
    bne.s   .smc_done                      ; a change between non-MIDI modes -> leave to play-start
.smc_act:
    bsr     midi_mode_change
.smc_done:
    cmpi.b  #4, opt_sync                  ; SYNC=MIDI -> takeover: no advance, compose held voices
    beq     .midi
    tst.b   playing
    bne     .play
    tst.w   audit_ctr                     ; stopped: an INSTR audition running -> voice the channels (no advance)
    beq.s   .sil_start
    subq.w  #1, audit_ctr
    bra     .noadv
.sil_start:
    ; stopped: silence all channels (compose emits the change once)
    lea     scb_data, a3
    moveq   #0, d6
    lea     ym_data, a5
    moveq   #0, d5
    moveq   #NCH-1, d7
    lea     ch_state, a6
.sil:
    move.b  #0, c_vol(a6)
    move.b  #0, c_estate(a6)
    move.b  #0, c_keyon(a6)              ; FM: request key-off
    bsr     compose_ch
    lea     CHSIZE(a6), a6
    dbra    d7, .sil
    move.b  d6, scb_count
    move.b  d5, ym_count
    move.b  d6, d0
    or.b    d5, d0
    or.b    repatch, d0                   ; a pending patch re-push also needs a push
    or.b    g_lfo_dirty, d0               ; ...as does a global-LFO ($22) change
    or.b    ym_testdirty, d0              ; ...or an extended YM write/reset
    or.b    fm_pre_mask, d0               ; ...or background FM patch prewarming after a song load
    beq.s   .sret
    bsr     fm_prewarm_service            ; append up to two silent channel patches to this stopped SCB
    move.b  d5, ym_count                   ; include the newly appended patches in the published count
    bsr     push_scb
.sret:
    bsr     wave_silence                  ; stopped -> park any sounding wave
    rts
.play:
    cmpi.b  #3, opt_sync                  ; SYNC IN / IN24 -> external counter drives the tick (slave)
    beq.s   .play_slave
    cmpi.b  #5, opt_sync
    beq.s   .play_slave
    ; row advance is groove-driven: row lasts active-groove[groove_pos] ticks (1 tick = 1 frame)
    addq.b  #1, g_gctr
    bsr     groove_cur                    ; d0 = tick-count for the current row
    tst.b   g_wait                          ; W command: this-row tick-count override?
    beq.s   .nowait
    moveq   #0, d0
    move.b  g_wait, d0
.nowait:
    cmp.b   g_gctr, d0
    bhi     .noadv                         ; not enough ticks elapsed yet
    move.b  #0, g_gctr
    move.b  #0, g_wait                      ; W is one row only
    bsr     groove_step                   ; step the groove to the next row's slot
    move.b  #1, eng_adv                   ; playheads moved -> redraw the grid
    bra.s   .do_adv
.play_slave:
    bsr     sync_in_delta                 ; d3 = clocks received this frame (0-3)
    tst.b   sync_wait                      ; still armed (no clock yet)? hold silently -- don't play row 0 early
    bne.s   .noadv
    moveq   #1, d0                          ; SLAVE: IN = 1 clock/row; IN24 = ÷6 (2-bit 24 PPQN, ESP bridge)
    cmpi.b  #5, opt_sync
    bne.s   .slv_div
    moveq   #6, d0
.slv_div:
    add.b   d3, g_gctr
    cmp.b   g_gctr, d0
    bhi.s   .noadv                         ; no clock yet -> hold
    sub.b   d0, g_gctr                      ; lossless (a multi-clock frame carries the excess)
    move.b  #1, eng_adv
.do_adv:
    cmpi.b  #1, opt_sync                  ; SYNC OUT -> emit exactly one clock per row (on the row play),
    bne.s   .doa_nosync                   ;   so the slave (÷1) steps with the master, never ahead of it
    bsr     sync_out
.doa_nosync:
    addq.b  #1, live_bar                  ; master 16-row bar counter (LIVE launch quantize)
    andi.b  #15, live_bar
    bne.s   .no_barq                       ; new master bar -> resolve at-bar queued launches
    bsr     live_resolve_bar
    bsr     cont_glide_step               ; CONT: step the tempo glide one rung per master bar
.no_barq:
    moveq   #NCH-1, d7
    lea     ch_state, a6
.adv:
    bsr     is_echo_target                ; echo owns its targets -> don't run their phrase
    tst.b   d0
    bne.s   .adv_skip
    bsr     is_live_silent                ; LIVE: an un-launched track doesn't advance
    tst.b   d0
    bne.s   .adv_skip
    bsr     advance_ch
.adv_skip:
    lea     CHSIZE(a6), a6
    dbra    d7, .adv
.noadv:
    bsr     cont_load_service             ; CONT: fire a beat-quantized live swap on the downbeat
    cmpi.b  #2, opt_sync                  ; SYNC PULSE -> drive the Volca/PO pulse (TR, 2 PPQN); OUT now
    bne.s   .noout                         ;   emits per row in .do_adv, not per frame
    bsr     sync_pulse_out
.noout:
    bsr     echo_tick                     ; capture input + drive echo targets (overrides their phrase)
    ; per-channel envelope + compose (PSG -> a3/d6, FM -> a5/d5)
    lea     scb_data, a3
    moveq   #0, d6
    lea     ym_data, a5
    moveq   #0, d5
    moveq   #NCH-1, d7
    lea     ch_state, a6
.ch:
    bsr     is_live_silent                ; LIVE + un-launched/stopped track -> force-silence each tick
    tst.b   d0
    beq.s   .ch_play
    move.b  #0, c_vol(a6)
    move.b  #0, c_estate(a6)
    move.b  #0, c_keyon(a6)               ; key-off any held FM note
    bra.s   .ch_compose
.ch_play:
    bsr     env_ch
    bsr     table_cmd                     ; run the active table row's CMD column once per row entry
    bsr     hold_tick
    bsr     echo_psg_rd                   ; PSG echo target: attenuate by RD (after the envelope set c_vol)
    bsr     retrig_psg_rd                 ; PSG: R-command retrigger volume decay (also post-envelope)
.ch_compose:
    bsr     mix_is_audible                ; six-button mixer gates chip writes, not sequencing
    tst.b   d0
    bne.s   .ch_mixon
    bsr     compose_muted_ch              ; one-time FM key-off / PSG volume-off
    bra.s   .ch_muted
.ch_mixon:
    tst.b   player_active                 ; player stem pass: run the complete engine state, but only
    beq.s   .ch_emit                      ; let selected hardware voices reach the chip write lists
    moveq   #0, d0
    move.b  c_track(a6), d0
    move.w  player_mask, d1
    btst    d0, d1
    beq.s   .ch_muted
.ch_emit:
    bsr     compose_ch
.ch_muted:
    lea     CHSIZE(a6), a6
    dbra    d7, .ch
    bclr    #7, clu_claim                  ; C00 guard is one-tick only; the released ownership bits persist
    bsr     fmlfo_tick                    ; fold the 16 software FM LFOs into the YM write list (a5/d5)
    bsr     flush_fm_keyons               ; all prepared FM voices now start back-to-back
    bsr     csm_refresh
    move.b  d6, scb_count
    move.b  d5, ym_count
    move.b  d6, d0
    or.b    d5, d0
    or.b    repatch, d0                   ; a pending patch re-push also needs a push
    or.b    g_lfo_dirty, d0               ; ...as does a global-LFO ($22) change
    or.b    ym_testdirty, d0              ; ...or an extended YM write/reset
    beq.s   .nopush
    bsr     push_scb
.nopush:
    bsr     wave_rebake                   ; re-arm the sounding wave each frame (sustain + live edits)
    rts
.midi:                                    ; SYNC=MIDI takeover (MIDI.md §5): MIDI owns all 10 voices
    bsr     midi_poll                     ; clock in events from the S3 wire + dispatch -> sets voice state
    bra     .noadv                        ; compose held voices + push; the OUT/PULSE checks skip (opt_sync=4)

midi_mode_change:                          ; SYNC mode entered/left MIDI -> silence + port-2 pin reconfig
    bsr     midi_panic                      ; all-notes-off (clean slate on entry and on exit)
    cmpi.b  #4, opt_sync
    bne.s   .mmc_off
    move.b  #$00, $00A10005               ; TR data latch = 0: open-drain CLK only ever drives LOW, never 5V
    move.b  #$20, $00A1000B               ; MIDI idle: TR(5)=output-low = CLK low; TH(6)=DAT input (MIDI.md §3.1)
    lea     ch_state, a0                  ; seed each channel's default instrument = its index:
    moveq   #0, d0                        ;   ch1->instr0 .. ch10->instr9 across the 10 Genesis voices
.mmc_seed:                                ;   (MIDI_LESSONS_FROM_SMSGGDJ §3). Program Change overrides live.
    move.b  d0, c_instr(a0)
    lea     CHSIZE(a0), a0
    addq.b  #1, d0
    cmpi.b  #NCH, d0
    bne.s   .mmc_seed
    move.b  #0, midi_dbg_st               ; fresh MIDI monitor each session (OPTIONS readout, MIDI mode)
    move.b  #0, midi_dbg_d1
    move.b  #0, midi_dbg_d2
    move.w  #0, midi_dbg_ctr
    rts
.mmc_off:
    move.b  #0, $00A1000B                 ; left MIDI -> release the lines; play-start re-sets per mode
    rts

MIDI_CAP    equ 16     ; max events drained per frame -- bounds midi_poll's shift-in time
MIDI_SETTLE equ 12     ; midi_clock_bit LOW-phase settle (dbra count; matches SMSGGDJ; HW-tunable)

; Clock buffered events off the ESP32-S3 wire and dispatch them (MIDI.md §3.3).
; genmddj is the clock master: TR (bit5 of $A10005) = CLK output, TH (bit6) = DAT
; input (pins configured $20 by midi_mode_change). Per event the S3 presents a
; leading flag bit (1 -> a fixed 3-byte frame follows; 0 -> queue empty); the
; inter-frame gap serves as the idle gap that (re)aligns the S3 to the flag.
midi_poll:                                ; SYNC=MIDI: shift in events -> midi_dispatch
    lea     $00A10005, a0                 ; controller port-2 data reg
    move.b  #$20, $00A1000B               ; TR = OUTPUT (push-pull CLK); re-assert in case play-start (.epr_syncoff) cleared it
    move.b  #$00, (a0)                    ; CLK low = idle (the frame gap already let the S3 arm the flag)
    moveq   #MIDI_CAP-1, d7               ; cap events this frame
.mp_loop:
    bsr     midi_clock_bit                ; d0 = leading flag bit
    tst.b   d0
    beq.s   .mp_done                      ; 0 -> queue empty
    bsr     midi_clock_byte
    move.b  d0, d4                        ; status = type<<4 | channel
    bsr     midi_clock_byte
    move.b  d0, d5                        ; data 1
    bsr     midi_clock_byte
    move.b  d0, d6                        ; data 2
    move.b  d4, d0
    move.b  d5, d1
    move.b  d6, d2
    move.w  d7, -(sp)                     ; dispatch clobbers d0-d4/a0/a4/a6 -> save the loop counter
    bsr     midi_dispatch
    move.w  (sp)+, d7
    lea     $00A10005, a0                 ; restore the port pointer (midi_pgm reuses a0)
    dbra    d7, .mp_loop
.mp_done:
    move.b  #$00, (a0)                    ; leave CLK low (idle)
    rts

; 2-wire shift-in (MIDI.md §3.1): genmddj pulses CLK, samples DAT on the rising
; edge; the S3 changes DAT on the falling edge. MSB first. a0 = $A10005 throughout.
midi_clock_byte:                          ; -> d0.b = one byte, MSB first
    moveq   #8-1, d3
    moveq   #0, d1                         ; accumulator
.cby:
    bsr     midi_clock_bit                ; d0 = next bit
    add.b   d1, d1                         ; acc <<= 1
    or.b    d0, d1
    dbra    d3, .cby
    move.b  d1, d0
    rts

midi_clock_bit:                           ; -> d0.b = sampled DAT bit (0/1)
    ; CLK is PUSH-PULL, matching SMSGGDJ's proven takeover (sms_tracker/src/midi.asm) on this
    ; same MD2(SMS)+S3+bare-3-wire rig. TR stays an OUTPUT ($A1000B=$20, set in midi_mode_change +
    ; re-asserted in midi_poll); we drive its DATA latch ($A10005 bit5) actively high then low, so
    ; both edges are fast/clean with NO open-drain RC ramp -- the S3 (NEGEDGE ISR) always sees a
    ; valid high->low, instead of the open-drain scheme missing edges when the settle was too short
    ; for the pull-up ramp. Read DAT (TH=bit6) right after the high edge; the bit is already stable.
    move.b  #$20, (a0)                     ; CLK high: drive TR high (bit5); TH(bit6) stays input
    move.b  (a0), d0                       ; sample DAT immediately (no high-phase settle needed)
    move.b  #$00, (a0)                     ; CLK low: drive TR low -> clean falling edge; S3 sets next bit
    moveq   #MIDI_SETTLE, d2              ; LOW-phase settle: let the S3's edge ISR present the next bit
.cbi:
    dbra    d2, .cbi
    lsr.b   #6, d0                          ; DAT is bit 6 -> bit 0
    andi.b  #1, d0
    rts

; --- MIDI event dispatch (MIDI.md §3.4) -- d0=status (type<<4|chan), d1=data1, d2=data2 ---
midi_dispatch:
    move.b  d0, midi_dbg_st               ; MIDI monitor (OPTIONS, MIDI mode): capture the raw frame +
    move.b  d1, midi_dbg_d1               ; bump the event counter BEFORE any channel/type filtering, so a
    move.b  d2, midi_dbg_d2               ; climbing counter proves the console decoded something at all
    addq.w  #1, midi_dbg_ctr              ; (the console half of the two-sided diagnostic, MIDI_LESSONS §6)
    moveq   #0, d3
    move.b  d0, d3
    andi.b  #$0F, d3                       ; MIDI channel 0-15
    cmpi.b  #NCH, d3                        ; -> track (1:1 map for now); >=NCH has no voice -> ignore
    bhs     .md_done
    mulu.w  #CHSIZE, d3
    lea     ch_state, a6
    adda.w  d3, a6                          ; a6 = the addressed channel's state
    move.b  d0, d3
    lsr.b   #4, d3                          ; message type (high nibble)
    cmpi.b  #2, d3
    beq     midi_note_on
    cmpi.b  #1, d3
    beq     midi_note_off
    cmpi.b  #3, d3
    beq     midi_cc
    cmpi.b  #4, d3
    beq     midi_pgm
    cmpi.b  #5, d3
    beq     midi_bend
    cmpi.b  #7, d3
    beq     midi_panic
.md_done:
    rts

midi_note_on:                             ; a6=channel, d1=MIDI note 0-127, d2=velocity 1-127
    moveq   #0, d0
    move.b  d1, d0
    subi.w  #12, d0                         ; MIDI C0(12) -> genmddj note 0 (TODO: calibrate offset)
    bge.s   .mn_chkhi
    moveq   #0, d0                          ; clamp below
    bra.s   .mn_set
.mn_chkhi:
    cmpi.w  #95, d0
    bls.s   .mn_set
    moveq   #95, d0                         ; clamp above (0..95)
.mn_set:
    move.b  d0, c_note(a6)
    bset    #0, c_lfosync(a6)              ; note-on -> FM LFO note-resync
    lea     instrum, a4                     ; (re)start the macro table from instrum[c_instr]
    moveq   #0, d3
    move.b  c_instr(a6), d3
    mulu.w  #INSTR_SIZE, d3
    cmpi.b  #1, (i_type,a4,d3.w)           ; KIT (1) -> no macro table
    beq.s   .mn_notbl
    move.b  (i_tbl,a4,d3.w), c_tbl(a6)
    move.b  #$FF, c_tcrow(a6)
    move.b  #0, c_trow(a6)
    move.b  #0, c_tctr(a6)
    bra.s   .mn_trig
.mn_notbl:
    move.b  #$FF, c_tbl(a6)
.mn_trig:
    move.w  d2, -(sp)                       ; save velocity across note_trigger (which clobbers d2)
    bsr     note_trigger                   ; key-on with the channel's current instrument
    move.w  (sp)+, d2
    lsr.b   #3, d2                           ; velocity 1-127 -> carrier volume 0-15 (MIDI.md §4.1)
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     lx_vol, a4
    move.b  d2, (a4,d3.w)
    lea     lx_dirty, a4
    move.b  #1, (a4,d3.w)
    rts

midi_note_off:                            ; a6=channel -> release (matches the gate-expiry path)
    move.b  #0, c_keyon(a6)              ; FM key-off
    move.b  #3, c_estate(a6)             ; PSG/noise -> decay/release (env state 3; harmless on FM)
    rts

midi_pgm:                                 ; a6=channel, d1=PC 0-95 (MIDI.md §4.2): flat song/ROM/SRAM
    moveq   #0, d0
    move.b  d1, d0
    cmpi.b  #NINSTR, d0
    bcc.s   .mp_ext                        ; >=32 -> ROM/SRAM: copy into the channel's reserved slot
    move.b  d0, c_instr(a6)                ; 0-31 song pool -> just point c_instr (non-destructive)
    rts
.mp_ext:
    moveq   #0, d4                          ; reserved dest slot = NINSTR-NCH + track (22..31)
    move.b  c_track(a6), d4
    addi.w  #(NINSTR-NCH), d4
    move.w  d4, d2
    mulu.w  #INSTR_SIZE, d2
    lea     instrum, a2
    adda.l  d2, a2                          ; a2 = dest patch (survives sram_bank_setup)
    cmpi.b  #64, d0
    bcc.s   .mp_sram                        ; 64-95 SRAM library
    subi.w  #NINSTR, d0                      ; 32-63 ROM factory: slot 0-31, RAM->RAM
    mulu.w  #INSTR_SIZE, d0
    lea     fm_factory, a0
    adda.l  d0, a0
    moveq   #INSTR_SIZE-1, d3
.mp_rc:
    move.b  (a0)+, (a2)+
    dbra    d3, .mp_rc
    move.b  d4, c_instr(a6)
    rts
.mp_sram:
    subi.w  #64, d0                          ; SRAM slot 0-31
    bsr     sram_bank_setup                 ; a1=phys, d5=stride (clobbers d0/d1/d3/d5/a1; a2/d4 safe)
    beq.s   .mp_done                        ; no SRAM
    cmpi.b  #$FF, (a1)                       ; never-saved slot -> leave channel's instrument as-is
    beq.s   .mp_sunmap
    moveq   #INSTR_SIZE-1, d3
.mp_sr:
    move.b  (a1), (a2)+
    adda.l  d5, a1
    dbra    d3, .mp_sr
    move.b  d4, c_instr(a6)
.mp_sunmap:
    move.b  #0, $A130F1                      ; unmap SRAM
.mp_done:
    rts

midi_cc:                                   ; a6=channel, d1=CC#, d2=value 0-127 (MIDI.md §4.3)
    moveq   #0, d3
    move.b  c_track(a6), d3                ; d3 = track = override-array index
    moveq   #0, d0
    move.b  d1, d0                          ; CC number
    cmpi.b  #1, d0
    beq     .cc_fms
    cmpi.b  #2, d0
    beq     .cc_ams
    cmpi.b  #3, d0
    beq     .cc_lfo
    cmpi.b  #10, d0
    beq     .cc_pan
    cmpi.b  #11, d0
    beq     .cc_lvl
    cmpi.b  #20, d0
    beq     .cc_algo
    cmpi.b  #21, d0
    beq     .cc_fb
    cmpi.b  #74, d0
    beq     .cc_mtl
    rts                                     ; unmapped CC -> ignore
.cc_lvl:                                    ; CC11 -> carrier level (lx_vol 0-15)
    lsr.b   #3, d2
    lea     lx_vol, a4
    move.b  d2, (a4,d3.w)
    lea     lx_dirty, a4
    move.b  #1, (a4,d3.w)
    rts
.cc_fms:                                    ; CC1 -> FMS (lo_b4 bits 0-2)
    lsr.b   #4, d2
    andi.b  #7, d2
    lea     lo_b4, a4
    move.b  (a4,d3.w), d0
    andi.b  #$F8, d0
    or.b    d2, d0
    move.b  d0, (a4,d3.w)
    bra.s   .cc_b4dirty
.cc_ams:                                    ; CC2 -> AMS (lo_b4 bits 4-5)
    lsr.b   #5, d2
    andi.b  #3, d2
    lsl.b   #4, d2
    lea     lo_b4, a4
    move.b  (a4,d3.w), d0
    andi.b  #$CF, d0
    or.b    d2, d0
    move.b  d0, (a4,d3.w)
    bra.s   .cc_b4dirty
.cc_pan:                                    ; CC10 -> pan (lo_b4 bits 6-7): L / both / R
    moveq   #$C0, d0                         ; 43-84 = both
    cmpi.b  #43, d2
    bcs.s   .cc_panl
    cmpi.b  #85, d2
    bcc.s   .cc_panr
    bra.s   .cc_panset
.cc_panl:
    moveq   #$80, d0                         ; <43 = left (bit7)
    bra.s   .cc_panset
.cc_panr:
    moveq   #$40, d0                         ; >=85 = right (bit6)
.cc_panset:
    lea     lo_b4, a4
    move.b  (a4,d3.w), d1
    andi.b  #$3F, d1
    or.b    d0, d1
    move.b  d1, (a4,d3.w)
.cc_b4dirty:
    lea     lo_dirty, a4
    move.b  #1, (a4,d3.w)
    rts
.cc_algo:                                   ; CC20 -> ALGO (lq_b0 bits 0-2)
    lsr.b   #4, d2
    andi.b  #7, d2
    lea     lq_b0, a4
    move.b  (a4,d3.w), d0
    andi.b  #$F8, d0
    or.b    d2, d0
    move.b  d0, (a4,d3.w)
    bra.s   .cc_b0dirty
.cc_fb:                                     ; CC21 -> feedback (lq_b0 bits 3-5)
    lsr.b   #4, d2
    andi.b  #7, d2
    lsl.b   #3, d2
    lea     lq_b0, a4
    move.b  (a4,d3.w), d0
    andi.b  #$C7, d0
    or.b    d2, d0
    move.b  d0, (a4,d3.w)
.cc_b0dirty:
    lea     lq_dirty, a4
    move.b  #1, (a4,d3.w)
    rts
.cc_mtl:                                    ; CC74 -> modulator TL / brightness (lu_off, inverted)
    moveq   #127, d0
    sub.b   d2, d0                           ; brighter = lower TL
    lea     lu_off, a4
    move.b  d0, (a4,d3.w)
    lea     lu_dirty, a4
    move.b  #1, (a4,d3.w)
    rts
.cc_lfo:                                    ; CC3 -> global LFO rate+enable ($22 via g_lfo)
    tst.b   d2
    beq     .cc_lfooff
    subq.b  #1, d2
    lsr.b   #4, d2
    andi.b  #7, d2
    ori.b   #$08, d2                         ; LFO enable bit + rate 0-7
    move.b  d2, g_lfo
    bra.s   .cc_lfod
.cc_lfooff:
    move.b  #0, g_lfo
.cc_lfod:
    move.b  #1, g_lfo_dirty
    rts

midi_bend:                                 ; a6=channel, d1=bend LSB7, d2=bend MSB7 (center 64) -> c_pfine
    moveq   #0, d0
    move.b  c_track(a6), d0
    move.b  d2, d3
    subi.b  #64, d3                          ; coarse: MSB-64 = -64..+63 (TODO: 14-bit + range scale)
    lea     c_pfine, a0
    move.b  d3, (a0,d0.w)                    ; persists across MIDI notes (no per-note reset in midi_note_on)
    rts

midi_panic:                                ; all-notes-off (channel byte ignored); also used on mode entry/exit
    movem.l d7/a6, -(sp)
    moveq   #NCH-1, d7
    lea     ch_state, a6
.mpa:
    move.b  #0, c_keyon(a6)              ; FM key-off
    move.b  #0, c_vol(a6)                ; PSG/level -> silence
    move.b  #0, c_estate(a6)
    lea     CHSIZE(a6), a6
    dbra    d7, .mpa
    movem.l (sp)+, d7/a6
    rts

; ---- per-frame wave re-bake: re-push the sounding wave + re-arm (no phase reset on the
;      Z80 side, so it's seamless). a6/a1 set from wave_ch + its instrument. ----
wave_rebake:
    tst.b   wave_on
    beq.s   .wrx
    movea.l wave_ch, a6
    lea     instrum, a1
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a1
    movea.l a1, a4                        ; a4 = instrument for wave_env
    bsr     wave_env                      ; advance the AHD envelope one frame
    tst.b   c_estate(a6)                  ; envelope decayed to off?
    beq.s   .wr_done
    bsr     wave_lfo                      ; advance the 5 LFOs -> wbake_in (vol/warp/fold/drv/crush)
    bsr     mix_is_audible                ; muted WAVE keeps its env/LFO phase but emits no DAC writes
    tst.b   d0
    beq.s   .wrx
    bsr     wave_play                     ; bake (reads wbake_in) + push + re-arm
    rts
.wr_done:
    bsr     wave_silence                  ; env finished -> stop + park the DAC
.wrx:
    rts

; ---- stop a sounding wave (on STOP): clear the flag + tell the Z80 to park the DAC ----
wave_silence:
    tst.b   wave_on
    beq.s   .wsx
    move.b  #0, wave_on
    move.b  #$FF, mix_dac_owner
    move.w  #$0100, Z80_BUSREQ
.wsw:
    btst    #0, Z80_BUSREQ
    bne.s   .wsw
    addq.b  #1, Z80_RAM+$1FF4             ; bump WV_OFF -> Z80 parks the DAC, leaves wave mode
    move.w  #$0000, Z80_BUSREQ
.wsx:
    rts

; gate countdown: $FF = held; else decrement, and request key-off when it hits 0
; ---- FM pitch sweep (per-instrument downward F-number swoop -- the "FM kick" envelope) ----
; c_psweep is kept in 16-F-number units.  The packed instrument byte retains the old
; envelope duration: high nibble X starts at X*4 units (= X*64 F-num), low nibble Y
; removes Y units/frame (= Y*16 F-num/frame).  For any non-zero SWEEP setting the note
; selects only the YM octave block; the within-block target is that region's C F-number.
; This gives a repeatable kick-drum contour instead of following the note's pitch class.
get_fswp_cfg:                             ; a6 = channel -> d0.b active packed XY (B override or instrument)
    movem.l d1/a0, -(sp)
    moveq   #0, d1
    move.b  c_track(a6), d1
    move.w  c_fswpovr, d0
    btst    d1, d0
    beq.s   .gfc_inst
    lea     c_fswpcfg, a0
    move.b  (a0,d1.w), d0
    bra.s   .gfc_done
.gfc_inst:
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a0
    move.b  (i_psweep,a0,d0.w), d0
.gfc_done:
    movem.l (sp)+, d1/a0
    rts

fswp_note_reset:                          ; a6 = channel; a plain new note restores its instrument FSWP
    tst.b   b_set
    bne.s   .fnr_done                      ; this row's valid Bxy owns the new note
    movem.l d0-d1, -(sp)
    moveq   #0, d0
    move.b  c_track(a6), d0
    move.w  c_fswpovr, d1
    bclr    d0, d1
    move.w  d1, c_fswpovr
    movem.l (sp)+, d0-d1
.fnr_done:
    rts

init_psweep:                              ; a6 = channel; trigger offset = depth nibble * 4 units
    movem.l d0/a0, -(sp)
    bsr     get_fswp_cfg
    beq.s   .ip_z
    lsr.b   #4, d0                          ; depth (hi nibble) 0-15
    lsl.b   #2, d0                          ; x4 -> 0..60 units (0..960 F-number)
.ip_z:
    move.b  d0, c_psweep(a6)
    movem.l (sp)+, d0/a0
    rts
decay_psweep:                             ; a6 = channel; each tick, decay by rate units (1 unit = 16 F-num)
    movem.l d0-d1/a0, -(sp)
    move.b  c_psweep(a6), d0
    beq.s   .dp_done                        ; 0 = inactive (also non-FM channels -- they never set it)
    btst    #7, d0
    bne.s   .dp_done                        ; zero-offset target write is pending; compose must consume it
    bsr     get_fswp_cfg
    move.b  d0, d1
    andi.b  #$0F, d1                        ; rate (16-F-number units/tick)
    move.b  c_psweep(a6), d0                ; reload the current offset clobbered by get_fswp_cfg
    sub.b   d1, d0
    bhi.s   .dp_s                           ; positive remainder: continue the sweep
    move.w  #$0080, d0                      ; zero/underflow: force one final exact-target frequency write
.dp_s:
    move.b  d0, c_psweep(a6)
.dp_done:
    movem.l (sp)+, d0-d1/a0
    rts

hold_tick:                                ; a6 = channel
    bsr     decay_psweep                   ; FM pitch sweep decays once per tick
    moveq   #0, d0                          ; C command: advance the chord arp phase (0->1->2->0)
    move.b  c_track(a6), d0
    lea     c_chord, a1
    tst.b   (a1,d0.w)
    beq.s   .hnochord
    lea     c_cphase, a1
    move.b  (a1,d0.w), d1
    addq.b  #1, d1
    cmpi.b  #3, d1
    blo.s   .hcph
    moveq   #0, d1
.hcph:
    move.b  d1, (a1,d0.w)
.hnochord:
    moveq   #0, d0                          ; P command: accumulate bend rate into c_pfine (clamp +-127)
    move.b  c_track(a6), d0
    lea     c_bend, a1
    move.b  (a1,d0.w), d1
    beq.s   .hnobend
    ext.w   d1
    lea     c_pfine, a1
    move.b  (a1,d0.w), d2
    ext.w   d2
    add.w   d1, d2
    cmpi.w  #127, d2
    ble.s   .hbc1
    moveq   #127, d2
.hbc1:
    cmpi.w  #-127, d2
    bge.s   .hbc2
    move.w  #-127, d2
.hbc2:
    move.b  d2, (a1,d0.w)
.hnobend:
    moveq   #0, d0                          ; R command: retrigger countdown
    move.b  c_track(a6), d0
    lea     c_rtper, a1
    move.b  (a1,d0.w), d1
    beq.s   .hnort
    lea     c_rtctr, a1
    move.b  (a1,d0.w), d2
    subq.b  #1, d2
    bne.s   .hrtset
    move.b  d1, d2                          ; reached 0 -> reload period + re-trigger
    move.b  #1, c_trig(a6)                  ; FM: re-key
    move.b  #1, c_estate(a6)               ; PSG: restart the envelope attack
    move.b  #0, c_ectr(a6)
    movem.l d0/d3/a1, -(sp)                ; --- R decay: c_rtdrop += c_rtvol (clamp 15) ---
    lea     c_rtvol, a1
    move.b  (a1,d0.w), d3                   ; x = volume drop per re-strike
    beq.s   .hrt_nv                         ; x=0 -> plain retrigger, no decay
    lea     c_rtdrop, a1
    add.b   (a1,d0.w), d3
    cmpi.b  #15, d3
    bls.s   .hrt_cl
    moveq   #15, d3                          ; clamp to full attenuation
.hrt_cl:
    move.b  d3, (a1,d0.w)
    lea     lx_dirty, a1                   ; FM: force the carrier-TL recompute with the new drop
    move.b  #1, (a1,d0.w)
    cmpi.b  #15, d3                        ; decayed to silence -> stop retriggering (until a new note)
    bne.s   .hrt_nv
    lea     c_rtper, a1
    clr.b   (a1,d0.w)
.hrt_nv:
    movem.l (sp)+, d0/d3/a1                ; restore (a1 = c_rtctr for .hrtset)
    bsr     retrig_kit_dac                  ; KIT: restart the sample now; consume the fake FM trigger
.hrtset:
    move.b  d2, (a1,d0.w)
.hnort:
    move.b  c_hold(a6), d0
    cmpi.b  #$FF, d0
    beq.s   .hret
    subq.b  #1, d0
    move.b  d0, c_hold(a6)
    bne.s   .hret
    move.b  #0, c_keyon(a6)               ; gate expired -> FM key-off
    move.b  #3, c_estate(a6)               ; ...and PSG -> decay/release (env state 3); harmless on FM
    move.b  #0, c_ectr(a6)
    move.b  #$FF, c_hold(a6)
    bsr     cut_dac_if_sample              ; ...and a KIT/WAVE instrument -> stop the DAC playback
.hret:
    moveq   #0, d0                          ; L: ramp the portamento offset toward 0 by c_lrate
    move.b  c_track(a6), d0
    lea     c_lrate, a1
    move.b  (a1,d0.w), d1
    beq.s   .hr_nosl                         ; rate 0 = no glide
    ext.w   d1
    add.w   d0, d0
    lea     c_slide, a1
    move.w  (a1,d0.w), d2
    beq.s   .hr_nosl                         ; already at target
    bmi.s   .hr_neg
    sub.w   d1, d2                          ; positive offset -> decrease toward 0 (clamp)
    bpl.s   .hr_put
    moveq   #0, d2
    bra.s   .hr_put
.hr_neg:
    add.w   d1, d2                          ; negative offset -> increase toward 0 (clamp)
    bmi.s   .hr_put
    moveq   #0, d2
.hr_put:
    move.w  d2, (a1,d0.w)
.hr_nosl:
    moveq   #0, d0                          ; D command: pending note-on delay countdown
    move.b  c_track(a6), d0
    lea     c_delay, a1
    move.b  (a1,d0.w), d1
    beq.s   .hret2                          ; 0 = no delay pending
    subq.b  #1, d1
    move.b  d1, (a1,d0.w)
    bne.s   .hret2                          ; not expired yet
    bsr     note_trigger                    ; delay expired -> fire the held note (a6 = channel)
.hret2:
    rts

cut_dac_if_sample:                         ; a6=ch: if c_instr is KIT/WAVE, tell the Z80 to stop the DAC
    movem.l d0/a0, -(sp)
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a0
    move.b  (i_type,a0,d0.w), d0
    subq.b  #1, d0                          ; KIT(1)/WAVE(2) -> 0/1; FM/TONE/NOISE out of range
    cmpi.b  #1, d0
    bhi.s   .cds_no
    move.b  #0, wave_on
    move.b  #$FF, mix_dac_owner
    move.w  #$0100, Z80_BUSREQ
.cds_w:
    btst    #0, Z80_BUSREQ
    bne.s   .cds_w
    addq.b  #1, Z80_RAM+$1FF4              ; bump WV_OFF -> Z80 stops the DAC sample/wave
    move.w  #$0000, Z80_BUSREQ
.cds_no:
    movem.l (sp)+, d0/a0
    rts

advance_ch:                               ; a6 = channel
    move.b  #0, hop_ctr                    ; H command: reset the per-advance hop guard
    cmpi.b  #$FF, c_chain(a6)             ; inactive (muted/empty) -> stay silent
    beq     nt_done
    move.b  c_row(a6), d0
    addq.b  #1, d0
    cmpi.b  #16, d0
    blo     .gotrow
    cmpi.b  #CONT_BRIDGE, c_chain(a6)     ; CONT bridge: loop its own private phrase (keep c_phrase)
    beq.s   .cont_bridgeloop
    cmpi.b  #2, play_mode                 ; phrase-solo: loop the phrase
    bne.s   .nextchain
    moveq   #0, d0
    move.b  cur_phrase, d0
    lsl.w   #6, d0
    lea     phrases, a1
    adda.w  d0, a1
    move.l  a1, c_phrase(a6)
    moveq   #0, d0
    bra     .gotrow
.nextchain:
    bsr     advance_chain                 ; phrase ended -> next chain step
    cmpi.b  #$FF, c_chain(a6)             ; became inactive?
    beq     nt_done
    moveq   #0, d0
    bra     .gotrow                       ; pooled phrase row 0: count this new play for I/J
.cont_bridgeloop:
    moveq   #0, d1                          ; a queued replacement/stop resolves at this phrase edge
    move.b  c_track(a6), d1
    lea     live_when, a1
    move.b  (a1,d1.w), d2
    cmpi.b  #2, d2
    beq.s   .cont_live_join
    cmpi.b  #3, d2
    beq.s   .cont_live_stop
    moveq   #0, d0                          ; no queue: loop the private carry phrase
    move.b  d0, c_row(a6)
    bra     .nophs                          ; don't count a private buffer as a pooled phrase
.cont_live_join:
    bsr     cont_restore_track              ; target bank is whole again before the replacement starts
    lea     live_q, a1
    moveq   #0, d2
    move.b  (a1,d1.w), d2                  ; queued target song row
    bsr     live_setup_chan                 ; d1=track, d2=row; c_cstep=$FF so advance loads step 0
    lea     live_when, a1
    clr.b   (a1,d1.w)
    bsr     advance_chain
    moveq   #0, d0
    bra     .gotrow
.cont_live_stop:
    bsr     cont_restore_track
    lea     live_when, a1
    clr.b   (a1,d1.w)
    lea     live_on, a1
    clr.b   (a1,d1.w)
    lea     live_q, a1
    clr.b   (a1,d1.w)
    move.b  #$FF, c_chain(a6)
    move.b  #$FF, c_kshadow(a6)
    clr.b   c_keyon(a6)
    clr.b   c_estate(a6)
    clr.b   c_vol(a6)
    rts
.gotrow:
    move.b  d0, c_row(a6)
    tst.b   d0                              ; row 0 = a new phrase began on this track
    bne.s   .nophs
    bset    #1, c_lfosync(a6)              ; -> FM LFO phrase-resync flag
    movea.l c_phrase(a6), a1               ; bump this phrase's play count (for the I command)
    move.l  a1, d1
    sub.l   #phrases, d1
    lsr.l   #6, d1                          ; phrase number = offset / PHRASE_SIZE
    lea     phrase_plays, a1
    addq.b  #1, (a1,d1.w)
.nophs:
    movea.l c_phrase(a6), a1
    move.w  d0, d1                         ; d1 = row*4 (command/param offset)
    lsl.w   #2, d1
    cmpi.b  #1, c_type(a6)                 ; per-note FM reset: a note-on this row reverts the
    bne.s   .noreset                       ;   Q/X overrides to the instrument's stored patch
    cmpi.b  #$FF, (a1,d1.w)               ;   (note byte at row offset 0; $FF = rest = no reset)
    beq.s   .noreset                       ; the Q/X dispatch just below re-applies for this row
    move.b  live_algo, d2                  ; ...but only when an override is actually live:
    and.b   live_vol, d2                   ;   all three $FF = nothing changed = no patch re-push
    and.b   live_fb, d2
    cmpi.b  #$FF, d2
    beq.s   .noreset
    move.b  #$FF, live_algo
    move.b  #$FF, live_vol
    move.b  #$FF, live_fb
    move.b  #1, repatch
.noreset:
    move.b  #0, cmd_tsp                    ; J command: clear this row's repeat-gated transpose
    move.b  #0, k_set                      ; K command: clear this row's gate-override flag
    move.b  #0, c_set                      ; C command: clear this row's chord-set flag
    move.b  #0, f_set                      ; F command: clear this row's finetune-set flag
    move.b  #0, p_set                      ; P command: clear this row's bend-set flag
    move.b  #0, e_set                      ; E command: clear this row's envelope-reslope flag
    move.b  #0, x_set                      ; X command: clear this row's PSG-level flag
    move.b  #0, d_set                      ; D command: clear this row's delay flag
    move.b  #0, a_set                      ; A command: clear this row's table-switch flag
    move.b  #0, l_set                      ; L command: clear this row's slide flag
    move.b  #0, s_set                      ; FM S command: clear this row's SSG-EG-override flag
    move.b  #0, b_set                      ; FM/PERC B command: clear this row's FSWP-override flag
    move.b  #0, perc_cset                  ; PERC: clear this row's operator-mask-set flag
    cmpi.b  #$FF, (a1,d1.w)               ; R persists across empty rows: only a NEW NOTE here stops it
    beq.s   .rt_keep                       ;   (decay-to-silence in the fire is the other stop). rest -> keep
    moveq   #0, d2
    move.b  c_track(a6), d2
    lea     c_rtper, a2
    clr.b   (a2,d2.w)                       ; new note -> stop the old retrigger (re-set if this row has R)
    lea     c_rtdrop, a2
    clr.b   (a2,d2.w)                       ; ...and reset the decay
.rt_keep:
    move.b  (2,a1,d1.w), d2               ; phrase command (A-Z=1..26, alpha/beta/gamma=27..29)
    cmpi.b  #8, d2                         ; H = HOP -> jump to PR row (phrase-structural, stays here)
    beq     .cmd_hop
    cmpi.b  #9, d2                         ; I xx = iteration: gate the note by a repeat mask
    beq     .cmd_i
    cmpi.b  #10, d2                        ; J xy = repeat-gated transpose (sibling of I)
    beq     .cmd_j
    cmpi.b  #7, d2                         ; G xx = select active groove (global)
    beq     .cmd_g
    cmpi.b  #20, d2                        ; T xx = tempo (BPM, global)
    beq     .cmd_t
    cmpi.b  #23, d2                        ; W xy = set SCALE live (x = KEY, y = TYPE) -- global
    beq     .cmd_w
    cmpi.b  #26, d2                        ; Z xx = random note-gate (play with probability xx/256)
    beq     .cmd_z
    bsr     exec_cmd                       ; Q/X/O/U/F/C/P/R/Y/K/B voice commands (or none) -- shared
    bra     .cmddone                       ; then resolve this row's note
.cmd_i:
    moveq   #0, d2
    move.b  (3,a1,d1.w), d2              ; mask byte (one bit per repeat, mod 8)
    move.l  a1, d3                         ; phrase number from c_phrase
    sub.l   #phrases, d3
    lsr.l   #6, d3
    lea     phrase_plays, a4
    moveq   #0, d1
    move.b  (a4,d3.w), d1                 ; play count (bumped at row 0 this pass)
    subq.b  #1, d1                         ; -> 0-based repeat index
    andi.w  #7, d1                         ; mod 8 -> bit
    btst    d1, d2
    bne     .cmddone                       ; bit set -> play the note this repeat
    bra     nt_done                           ; bit clear -> suppress (rest)
.cmd_hop:
    addq.b  #1, hop_ctr                    ; runaway guard: H->H->... can't hang the tick
    cmpi.b  #32, hop_ctr
    bhs     .cmddone                       ; too many hops this advance -> bail, play the row
    bsr     advance_chain                 ; PHRASE H = simple hop: end the phrase, step the chain
    cmpi.b  #$FF, c_chain(a6)             ;   (-> next phrase, or loop/continue per the song). Param ignored.
    beq     nt_done                        ; chain became inactive -> stop this track
    moveq   #0, d0                          ; play row 0 of the served phrase THIS tick (H costs no step)
    bra     .gotrow
.cmd_t:
    moveq   #0, d2                          ; T xx = flat tempo: set the ACTIVE groove flat at xx BPM
    move.b  (3,a1,d1.w), d2               ;   (= 1250/xx ticks every row; flattens the swing)
    beq     .cmddone                        ; T00 -> ignore (no divide-by-zero)
    moveq   #0, d0                          ; frames-per-row = tempo_k/BPM (tempo_k = 1250 @60Hz / 1042 @50Hz)
    move.w  tempo_k, d0
    divu.w  d2, d0
    andi.l  #$FFFF, d0
    bne.s   .ct_nz
    moveq   #1, d0
.ct_nz:
    cmpi.w  #63, d0                         ; clamp tick count [1,63]
    bls.s   .ct_set
    moveq   #63, d0
.ct_set:
    move.l  a0, -(sp)                       ; preserve a0 (advance_ch's note path uses it)
    moveq   #0, d2
    move.b  groove_sel, d2
    lsl.w   #4, d2
    lea     grooves, a0
    adda.w  d2, a0
    moveq   #15, d2
.ct_wr:
    move.b  d0, (a0)+
    dbra    d2, .ct_wr
    move.l  (sp)+, a0
    bra     .cmddone
.cmd_w:
    move.b  (3,a1,d1.w), d2               ; W xy = live SCALE: x = KEY (0-B), y = TYPE (0..NSCALE-1)
    move.b  d2, d0
    lsr.b   #4, d0                          ; x nibble = KEY
    cmpi.b  #12, d0
    bhs.s   .cw_type                         ; x >= C -> leave KEY unchanged (lets you set TYPE only)
    move.b  d0, scale_key
.cw_type:
    andi.b  #$0F, d2                         ; y nibble = TYPE
    cmpi.b  #NSCALE, d2
    bhs.s   .cw_done                         ; y out of range -> leave TYPE unchanged
    move.b  d2, scale_type
.cw_done:
    bra     .cmddone
.cmd_g:
    move.b  (3,a1,d1.w), d2               ; G xx = switch the active groove (clamp 0-15)
    andi.b  #$0F, d2
    move.b  d2, groove_sel
    bra     .cmddone
.cmd_j:                                    ; J xy: x = repeat mask (mod 4), y = signed transpose
    moveq   #0, d2
    move.b  (3,a1,d1.w), d2               ; param: x = mask (hi nibble), y = transpose (lo nibble)
    move.l  a1, d3                         ; phrase # = (c_phrase - phrases) / PHRASE_SIZE
    sub.l   #phrases, d3
    lsr.l   #6, d3
    lea     phrase_plays, a4
    moveq   #0, d1
    move.b  (a4,d3.w), d1                 ; play count (bumped at row 0 this pass)
    subq.b  #1, d1                         ; 0-based repeat index
    andi.w  #3, d1                         ; mod 4 -> repeat bit (0-3)
    move.b  d2, d3
    lsr.b   #4, d3                         ; d3 = x mask (high nibble -> bits 0-3)
    btst    d1, d3                          ; transpose active on this repeat?
    beq     .cmddone                       ; no -> cmd_tsp stays 0
    andi.b  #$0F, d2                       ; y = transpose nibble
    cmpi.b  #8, d2                         ; sign-extend the 4-bit value
    blo.s   .cj_set
    subi.b  #16, d2                         ; 8..F -> -8..-1
.cj_set:
    move.b  d2, cmd_tsp                    ; applied in .cmddone alongside chain/instrument transpose
    bra     .cmddone
.cmd_z:                                   ; Z xx = random note-gate: play this note with probability xx/256
    moveq   #0, d2
    move.b  (3,a1,d1.w), d2               ; xx = play probability (0 = never, $FF ~ always)
    move.l  wave_rng, d3                   ; xorshift32 (shared with the random wave preset)
    move.l  d3, d4
    lsl.l   #7, d4
    eor.l   d4, d3
    move.l  d3, d4
    lsr.l   #5, d4
    eor.l   d4, d3
    move.l  d3, d4
    lsl.l   #3, d4
    eor.l   d4, d3
    move.l  d3, wave_rng
    swap    d3                             ; take a byte of the result (bits 16-23)
    andi.w  #$FF, d3
    cmp.b   d2, d3                          ; random < xx -> play; else suppress (rest)
    blo     .cmddone
    bra     nt_done
.cmddone:                                 ; phrase path only now (the table never reaches here)
    lsl.w   #2, d0
    moveq   #0, d2
    move.b  (a1,d0.w), d2                 ; note (0-95) or $FF
    cmpi.w  #$FF, d2
    beq     nt_done
    move.b  c_transp(a6), d3              ; + chain transpose (signed)
    ext.w   d3
    add.w   d3, d2
    lea     instrum, a4                    ; + per-instrument TSP (TONE/NOISE only)
    moveq   #0, d3
    move.b  (1,a1,d0.w), d3               ; phrase IN column = instrument #
    mulu.w  #INSTR_SIZE, d3
    adda.w  d3, a4
    cmpi.b  #5, (a4)                       ; PERC has no instrument TSP field: its overlaid
    beq.s   .notsp                         ;   ip_tsp byte is unrelated operator storage
    cmpi.b  #3, (a4)                       ; TONE/NOISE (3/4) transpose -> ip_tsp
    bhs.s   .psgtsp
    cmpi.b  #2, (a4)                        ; FM (0) + KIT (1) transpose -> i_tsp; WAVE (2): none
    beq.s   .notsp
    move.b  (i_tsp,a4), d3
    bra.s   .addtsp
.psgtsp:
    move.b  (ip_tsp,a4), d3
.addtsp:
    ext.w   d3
    add.w   d3, d2
.notsp:
    move.b  cmd_tsp, d3                    ; + J command repeat-gated transpose (signed; 0 if inactive)
    ext.w   d3
    add.w   d3, d2
    move.b  proj_tsp, d3                   ; + PROJECT master transpose (signed; global key shift)
    ext.w   d3
    add.w   d3, d2
    tst.w   d2                             ; test the NOTE (the gate above may have left
    bmi     nt_done                           ; cmpi flags -> would wrongly drop FM/KIT/WAVE)
    cmpi.w  #96, d2
    bhs     nt_done
    move.b  c_note(a6), d3                ; old note (FM portamento reference) before overwriting
    move.b  d2, c_note(a6)
    bsr     fm_slide_arm                  ; FM L: arm the fnum glide from the old note toward d2 (preserves all)
    movem.l d0/a0, -(sp)                    ; per-note state resets (d2 still holds the note this path needs):
    move.b  c_track(a6), d0                 ;   a new note clears C/F/P state unless that command is on its row,
    andi.w  #$00FF, d0                       ;   so chord/finetune/bend don't latch onto following notes
    tst.b   c_set
    bne.s   .crc
    lea     c_chord, a0
    clr.b   (a0,d0.w)
.crc:
    tst.b   f_set
    bne.s   .crf
    lea     c_pfine, a0                     ; no F this row -> drop the finetune (start at pitch)
    clr.b   (a0,d0.w)
.crf:
    tst.b   p_set
    bne.s   .crp
    lea     c_bend, a0                      ; no P this row -> stop the bend (c_pfine cleared above unless F)
    clr.b   (a0,d0.w)
.crp:
    tst.b   e_set                          ; no E this row -> drop the envelope re-slope (back to the instrument)
    bne.s   .cre
    lea     c_eatk, a0
    cmpi.b  #$FF, (a0,d0.w)                ; was an E active? FM needs a repatch to restore
    beq.s   .cre1                          ;   the instrument's true AR/RR on this note
    cmpi.b  #6, d0
    bhs.s   .cre1
    lea     pshadow, a0
    move.b  #$FF, (a0,d0.w)
    lea     c_eatk, a0
.cre1:
    move.b  #$FF, (a0,d0.w)
    lea     c_edcy, a0
    move.b  #$FF, (a0,d0.w)
.cre:
    tst.b   s_set                          ; no valid FM S on this note -> restore the instrument's stored SSG-EG
    bne.s   .crs
    lea     c_ssgmask, a0
    move.b  (a0,d0.w), d1                 ; operators covered by the previous note's override
    beq.s   .crs
    clr.b   (a0,d0.w)                     ; the override ends at this ordinary note
    lea     c_ssgdirty, a0
    or.b    d1, (a0,d0.w)                 ; emit each affected instrument $9x value before key-on
.crs:
    bsr     fswp_note_reset                ; no valid Bxy on this note -> restore instrument FSWP
    tst.b   x_set                          ; no X this row -> PSG output level back to full
    bne.s   .crx
    lea     lx_pvol, a0
    move.b  #15, (a0,d0.w)
.crx:
    movem.l (sp)+, d0/a0
    bset    #0, c_lfosync(a6)              ; note-on -> FM LFO note-resync flag
    move.b  (1,a1,d0.w), c_instr(a6)      ; phrase IN column -> channel's instrument
    bsr     perc_note_route                ; F3 PERC: note -> the C-masked operators' live frequency
    lea     instrum, a4                    ; (re)start the macro table -- FM/TONE/NOISE, not KIT/WAVE
    moveq   #0, d3
    move.b  c_instr(a6), d3
    mulu.w  #INSTR_SIZE, d3
    move.b  (i_type,a4,d3.w), d1          ; KIT (1) is a drum/sample DAC voice -> no macro table;
    cmpi.b  #1, d1                         ;   FM/WAVE/TONE/NOISE all get one (WAVE = TSP+VOL only)
    beq.s   .notabl
    tst.b   a_set                        ; A command: a table-switch this row -> keep c_tbl, don't reload i_tbl
    bne.s   .a_keep
    move.b  (i_tbl,a4,d3.w), c_tbl(a6)
.a_keep:
    move.b  #$FF, c_tcrow(a6)             ; note-on: re-arm so the (re)started row's CMD column fires
    tst.b   (i_tbs,a4,d3.w)               ; TBS 0 = per-note: step the playhead (don't restart)
    bne.s   .tbreset
    move.b  c_trow(a6), d1
    addq.b  #1, d1
    andi.b  #$0F, d1                       ; wrap 16 -> 0
    move.b  d1, c_trow(a6)
    bra.s   .tbctr
.tbreset:
    move.b  #0, c_trow(a6)               ; TBS>0 = per-tick: restart at row 0
.tbctr:
    move.b  #0, c_tctr(a6)
    bsr     table_hop                      ; note-on: resolve a HOP on the (re)started row
    bra.s   .notbset
.notabl:
    move.b  #$FF, c_tbl(a6)              ; KIT/WAVE: no macro table
.notbset:
    tst.b   d_set                        ; D command: a delayed note-on -> skip; hold_tick fires it later
    beq     note_trigger
    rts
; scale_snap: d0.b = note (0-95) in -> snapped-to-scale note out. Quantizes to the PROJECT
; SCALE (scale_key root + scale_type). CHROMATIC (type 0) is a passthrough. Clobbers d1/d2/a1.
scale_snap:
    tst.b   scale_type
    beq.s   .sn_ret                        ; CHROMATIC -> no change
    andi.l  #$000000FF, d0                 ; note (0-95), clean for divu.w
    move.w  d0, d2                          ; save note
    divu.w  #12, d0                         ; remainder(hi) = pitch class, quotient(lo) = octave
    swap    d0
    andi.l  #$0000000F, d0                 ; d0 = pc (0-11)
    moveq   #0, d1
    move.b  scale_key, d1
    andi.w  #$000F, d1                      ; key nibble (0-11; W command's x rides in the same range)
    cmpi.w  #12, d1
    blo.s   .sn_kok
    moveq   #0, d1                          ; invalid key -> C
.sn_kok:
    sub.w   d1, d0                          ; pc - key
    bpl.s   .sn_pos
    addi.w  #12, d0                         ; wrap to 0-11
.sn_pos:                                    ; d0 = rel (root-relative pitch class)
    moveq   #0, d1
    move.b  scale_type, d1
    andi.w  #$000F, d1
    lsl.w   #2, d1
    lea     scale_ptr, a1
    movea.l (a1,d1.w), a1
    move.b  (a1,d0.w), d1                   ; snapped rel (<= rel: snap down within the octave)
    andi.w  #$000F, d1
    sub.w   d1, d0                          ; delta = rel - snapped (0-11)
    sub.w   d0, d2                          ; note - delta
    bpl.s   .sn_ok
    moveq   #0, d2                          ; lowest-octave underflow -> clamp to note 0
.sn_ok:
    moveq   #0, d0
    move.w  d2, d0
.sn_ret:
    rts

; snap_note: d0.b = note -> snapped note. Same as scale_snap but preserves d1/d2/a1 (ONLY
; d0 changes), so it drops into the PSG period sites without disturbing their live registers.
snap_note:
    movem.l d1-d2/a1, -(sp)
    bsr     scale_snap
    movem.l (sp)+, d1-d2/a1
    rts

; ---- FM GROUP ownership ----------------------------------------------------
; An FM instrument with GROUP enabled may lead only from F1-F4. CHORD latches Cxy per
; possible root; UNISON/OCTAVE/POWER use fixed voicings and share ordinary C arps.
; Ownership mirrors PSG GROUP: an explicit follower note takes that voice back;
; the next root strike reclaims it. owner[] stores root+1 so cleared RAM means free.
fm_group_release:                         ; a6 = root channel; release/key-off its two owned followers
    movem.l d0-d4/a0-a1, -(sp)
    moveq   #0, d3
    move.b  c_track(a6), d3
    cmpi.b  #4, d3
    bhs.s   .fgr_done
    move.w  d3, d4
    addq.w  #1, d4                         ; owner token = root track + 1
    move.w  d3, d0
    addq.w  #1, d0                         ; first follower track
    moveq   #1, d2                         ; two followers
.fgr_loop:
    lea     fmgrp_owner, a0
    cmp.b   (a0,d0.w), d4
    bne.s   .fgr_next
    clr.b   (a0,d0.w)
    lea     fmgrp_fine, a0
    clr.b   (a0,d0.w)
    move.w  d0, d1
    mulu.w  #CHSIZE, d1
    lea     ch_state, a1
    adda.w  d1, a1
    clr.b   c_keyon(a1)
    clr.b   c_trig(a1)                    ; cancel a grouped patch/key that had not yet fitted this tick
    move.b  #$FF, c_hold(a1)
.fgr_next:
    addq.w  #1, d0
    dbra    d2, .fgr_loop
.fgr_done:
    movem.l (sp)+, d0-d4/a0-a1
    rts

fm_group_note_begin:                      ; a6 = channel receiving a real (not synthetic) note
    movem.l d0-d1/a0, -(sp)
    tst.b   fmgrp_busy
    bne.s   .fgnb_done
    moveq   #0, d0
    move.b  c_track(a6), d0
    cmpi.b  #6, d0
    bhs.s   .fgnb_done
    lea     fmgrp_owner, a0                ; any explicit F1-F6 note takes this physical voice back
    clr.b   (a0,d0.w)
    lea     fmgrp_fine, a0                 ; and drops any UNISON detune inherited from a root
    clr.b   (a0,d0.w)
    cmpi.b  #4, d0                         ; only F1-F4 can have two followers
    bhs.s   .fgnb_done
    moveq   #0, d1
    move.b  c_instr(a6), d1
    cmpi.b  #NINSTR, d1
    bhs.s   .fgnb_release
    mulu.w  #INSTR_SIZE, d1
    lea     instrum, a0
    adda.w  d1, a0
    tst.b   (i_type,a0)                    ; genuine FM only (never KIT/WAVE/PERC)
    bne.s   .fgnb_release
    move.b  (i_fgroup,a0), d1
    beq.s   .fgnb_release
    cmpi.b  #FMGRP_CHORD, d1
    bne.s   .fgnb_done                     ; fixed UNISON/OCTAVE/POWER modes need no latched C chord
    lea     fmgrp_chord, a0
    tst.b   (a0,d0.w)                      ; no latched C chord = no ownership
    bne.s   .fgnb_done
.fgnb_release:
    bsr     fm_group_release
.fgnb_done:
    movem.l (sp)+, d0-d1/a0
    rts

fm_group_claim_voice:                    ; a6=root; d0=track, d1=signed semitones, d2=owner,
                                         ; d3=signed F-num fine, d4=active, d5=GROUP mode
    movem.l d0-d7/a0-a4/a6, -(sp)
    movea.l a6, a3                         ; preserve the root pointer while a6 becomes the follower
    move.w  d3, d7                         ; preserve signed UNISON fine while d3 builds the channel address
    lea     fmgrp_owner, a0
    tst.b   d4
    bne.s   .fgcv_claim
    cmp.b   (a0,d0.w), d2                  ; a zero nibble only releases this root's ownership
    bne     .fgcv_done
    clr.b   (a0,d0.w)
    lea     fmgrp_fine, a0
    clr.b   (a0,d0.w)
    move.w  d0, d3
    mulu.w  #CHSIZE, d3
    lea     ch_state, a6
    adda.w  d3, a6
    clr.b   c_keyon(a6)
    clr.b   c_trig(a6)
    move.b  #$FF, c_hold(a6)
    bra     .fgcv_done
.fgcv_claim:
    move.w  d0, d3
    mulu.w  #CHSIZE, d3
    lea     ch_state, a6
    adda.w  d3, a6                         ; a6 = follower
    bsr     fm_group_release               ; if this follower was itself a root, stop its old cascade
    lea     fmgrp_owner, a0
    move.b  d2, (a0,d0.w)                  ; claim after downstream cleanup
    lea     fmgrp_fine, a0
    move.b  d7, (a0,d0.w)                  ; UNISON uses -2/+2; other modes store zero
    moveq   #0, d3
    move.b  c_note(a3), d3
    add.w   d1, d3
    cmpi.w  #95, d3
    bls.s   .fgcv_noteok
    moveq   #95, d3
.fgcv_noteok:
    move.b  d3, c_note(a6)
    move.b  c_instr(a3), c_instr(a6)       ; one FM patch fans out to all three physical voices
    move.b  c_tbl(a3), c_tbl(a6)           ; keep macro-table phase aligned with the root strike
    move.b  c_trow(a3), c_trow(a6)
    move.b  c_tctr(a3), c_tctr(a6)
    move.b  c_tcrow(a3), c_tcrow(a6)
    move.b  c_ttsp(a3), c_ttsp(a6)
    move.b  c_tvol(a3), c_tvol(a6)
    clr.b   c_trig(a6)
    clr.b   c_psweep(a6)
    bset    #0, c_lfosync(a6)
    moveq   #0, d4                          ; clear stale follower-only pitch/command state
    move.b  c_track(a6), d4
    lea     c_chord, a0
    cmpi.b  #FMGRP_CHORD, d5
    bne.s   .fgcv_copyarp
    clr.b   (a0,d4.w)                      ; CHORD followers are fixed intervals, never another arp
    lea     c_cphase, a0
    clr.b   (a0,d4.w)
    bra.s   .fgcv_arpdone
.fgcv_copyarp:                             ; fixed modes carry the root's ordinary Cxy arpeggio in tandem
    moveq   #0, d7
    move.b  c_track(a3), d7
    move.b  (a0,d7.w), d6
    move.b  d6, (a0,d4.w)
    lea     c_cphase, a0
    move.b  (a0,d7.w), d6
    move.b  d6, (a0,d4.w)
.fgcv_arpdone:
    lea     c_pfine, a0
    clr.b   (a0,d4.w)
    lea     c_bend, a0
    clr.b   (a0,d4.w)
    lea     c_lrate, a0
    clr.b   (a0,d4.w)
    move.w  d4, d5
    add.w   d5, d5
    lea     c_slide, a0
    clr.w   (a0,d5.w)
    lea     c_delay, a0
    clr.b   (a0,d4.w)
    lea     c_rtper, a0
    clr.b   (a0,d4.w)
    lea     c_rtdrop, a0
    clr.b   (a0,d4.w)
    lea     c_ssgmask, a0
    clr.b   (a0,d4.w)
    lea     c_ssgmode, a0
    clr.b   (a0,d4.w)
    lea     c_ssgdirty, a0
    clr.b   (a0,d4.w)
    lea     c_eatk, a0
    move.b  #$FF, (a0,d4.w)
    lea     c_edcy, a0
    move.b  #$FF, (a0,d4.w)
    move.w  c_fswpovr, d5
    bclr    d4, d5                          ; grouped followers use the instrument's stored FSWP
    move.w  d5, c_fswpovr
    lea     pshadow, a0
    move.b  #$FF, (a0,d4.w)                ; force the complete root patch onto this physical channel
    move.w  d4, -(sp)                      ; note_trigger owns the scratch registers
    bsr     note_trigger                   ; busy guard prevents this synthetic note from cascading again
    move.w  (sp)+, d4
    lea     lq_dirty, a0                   ; the forced full patch already carries default Q/X/O/U values
    clr.b   (a0,d4.w)                      ; (root-row live commands deliberately remain root-only)
    lea     lx_dirty, a0
    clr.b   (a0,d4.w)
    lea     lo_dirty, a0
    clr.b   (a0,d4.w)
    lea     lu_dirty, a0
    clr.b   (a0,d4.w)
.fgcv_done:
    movem.l (sp)+, d0-d7/a0-a4/a6
    rts

fm_group_trigger:                         ; a6=root after its own FM trigger state is ready
    movem.l d0-d7/a0-a4, -(sp)
    tst.b   fmgrp_busy
    bne     .fgt_done
    moveq   #0, d6
    move.b  c_track(a6), d6
    cmpi.b  #4, d6
    bhs     .fgt_done                      ; F5/F6 have no two-channel cascade available
    moveq   #0, d0
    move.b  c_note(a6), d0
    cmpi.b  #96, d0
    bhs     .fgt_release
    moveq   #0, d0
    move.b  c_instr(a6), d0
    cmpi.b  #NINSTR, d0
    bhs     .fgt_release
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a0
    adda.w  d0, a0
    tst.b   (i_type,a0)
    bne     .fgt_release
    moveq   #0, d5
    move.b  (i_fgroup,a0), d5
    beq     .fgt_release
    cmpi.b  #FMGRP_POWER, d5
    bhi     .fgt_release
    cmpi.b  #FMGRP_CHORD, d5
    bne.s   .fgt_begin
    lea     fmgrp_chord, a0
    moveq   #0, d7
    move.b  (a0,d6.w), d7
    beq     .fgt_release                   ; CHORD alone needs Cxy; fixed modes do not
.fgt_begin:
    move.b  #1, fmgrp_busy
    move.w  d6, d2
    addq.w  #1, d2                         ; owner token
    cmpi.b  #FMGRP_UNISON, d5
    beq.s   .fgt_unison
    cmpi.b  #FMGRP_OCTAVE, d5
    beq.s   .fgt_octave
    cmpi.b  #FMGRP_POWER, d5
    beq     .fgt_power
                                            ; CHORD: x/y are independently active semitone offsets
    move.w  d6, d0
    addq.w  #1, d0                         ; next channel
    move.w  d7, d1
    lsr.b   #4, d1
    moveq   #0, d3
    moveq   #0, d4
    tst.b   d1
    beq.s   .fgt_chord1
    moveq   #1, d4
.fgt_chord1:
    bsr     fm_group_claim_voice
    move.w  d6, d0
    addq.w  #2, d0                         ; channel after next
    move.w  d7, d1
    andi.w  #$0F, d1
    moveq   #0, d3
    moveq   #0, d4
    tst.b   d1
    beq.s   .fgt_chord2
    moveq   #1, d4
.fgt_chord2:
    bsr     fm_group_claim_voice
    bra.s   .fgt_apply_done
.fgt_unison:                               ; same note, gently spread below/above in raw F-number space
    move.w  d6, d0
    addq.w  #1, d0
    moveq   #0, d1
    moveq   #-FMGRP_DETUNE, d3
    moveq   #1, d4
    bsr     fm_group_claim_voice
    move.w  d6, d0
    addq.w  #2, d0
    moveq   #0, d1
    moveq   #FMGRP_DETUNE, d3
    moveq   #1, d4
    bsr     fm_group_claim_voice
    bra.s   .fgt_apply_done
.fgt_octave:                              ; one follower above and one below the root
    move.w  d6, d0
    addq.w  #1, d0
    moveq   #12, d1
    moveq   #0, d3
    moveq   #1, d4
    bsr     fm_group_claim_voice
    move.w  d6, d0
    addq.w  #2, d0
    moveq   #-12, d1
    moveq   #0, d3
    moveq   #1, d4
    bsr     fm_group_claim_voice
    bra.s   .fgt_apply_done
.fgt_power:                               ; classic power chord: root, fifth, octave
    move.w  d6, d0
    addq.w  #1, d0
    moveq   #7, d1
    moveq   #0, d3
    moveq   #1, d4
    bsr     fm_group_claim_voice
    move.w  d6, d0
    addq.w  #2, d0
    moveq   #12, d1
    moveq   #0, d3
    moveq   #1, d4
    bsr     fm_group_claim_voice
.fgt_apply_done:
    clr.b   fmgrp_busy
    bra.s   .fgt_done
.fgt_release:
    bsr     fm_group_release
.fgt_done:
    movem.l (sp)+, d0-d7/a0-a4
    rts

note_trigger:                             ; trigger the note-on (a6 = channel); also entered from hold_tick after a delay
    bsr     fm_group_note_begin            ; explicit FM notes release/reclaim GROUP ownership first
    ; GROUP uses explicit per-slave ownership rather than T1's latched instrument alone. A grouped
    ; T1 strike claims both slaves; an actual T2/T3 strike takes only that voice back. This state
    ; deliberately survives envelope decay/rests so an old slave note cannot appear mid-phrase.
    moveq   #0, d0
    move.b  c_track(a6), d0
    cmpi.b  #6, d0
    beq.s   .gn_master
    cmpi.b  #7, d0
    beq.s   .gn_t2
    cmpi.b  #8, d0
    beq.s   .gn_t3
    bra.s   .gn_done
.gn_master:
    moveq   #0, d1
    move.b  c_instr(a6), d1
    mulu.w  #INSTR_SIZE, d1
    lea     instrum, a1
    cmpi.b  #3, (i_type,a1,d1.w)          ; only a TONE instrument can own the PSG slaves
    bne.s   .gn_release
    tst.b   (i_cluster,a1,d1.w)
    beq.s   .gn_release                    ; GROUP=OFF explicitly releases both
    cmpi.b  #7, (i_cluster,a1,d1.w)       ; C00 on this same CHORD row wins over its root note
    bne.s   .gn_claim
    btst    #7, clu_claim
    bne.s   .gn_release
.gn_claim:
    move.b  #3, clu_claim
    bra.s   .gn_done
.gn_release:
    clr.b   clu_claim
    bra.s   .gn_done
.gn_t2:
    bclr    #0, clu_claim                  ; an explicit T2 note takes T2 back; T3 may remain grouped
    bra.s   .gn_done
.gn_t3:
    bclr    #1, clu_claim                  ; an explicit T3 note takes T3 back; T2 may remain grouped
.gn_done:
    moveq   #0, d0                          ; an immediate (re)trigger clears any pending delay
    move.b  c_track(a6), d0
    lea     c_delay, a1
    clr.b   (a1,d0.w)
    move.b  c_type(a6), d3
    beq     .square
    cmpi.b  #2, d3
    beq     .noise
    lea     instrum, a4                  ; FM channel: a KIT instrument plays a DAC sample
    moveq   #0, d2
    move.b  c_instr(a6), d2
    mulu.w  #INSTR_SIZE, d2
    cmpi.b  #1, (i_type,a4,d2.w)         ; i_type 1 = KIT
    bne.s   .nwkit
    ifne KIT_LESS
    move.b  #0, c_keyon(a6)              ; preserve legacy KIT records, but never touch/claim the DAC
    move.b  #0, c_trig(a6)
    rts
    else
    move.w  d2, -(sp)
    bsr     mix_is_audible                ; a muted logical track must not steal the shared DAC
    move.w  (sp)+, d2
    tst.b   d0
    beq.s   .kit_muted
    tst.b   player_active                 ; a stem pass without F6 must not leak its direct DAC path
    beq.s   .kit_audible
    move.w  player_mask, d0
    btst    #5, d0
    bne.s   .kit_audible
    move.b  #0, wave_on
    move.b  #$FF, mix_dac_owner
    move.b  #0, c_keyon(a6)
    move.b  #0, c_trig(a6)
    rts
.kit_audible:
    move.b  (i_kit,a4,d2.w), d0          ; kit index
    moveq   #0, d1
    move.b  c_note(a6), d1
    andi.w  #$0F, d1                     ; pad = note % 16 (wraps every octave-ish)
    lea     0(a4,d2.w), a1               ; a1 = the KIT instrument (for gain/rate)
    bsr     dac_play
    move.b  c_track(a6), mix_dac_owner
    move.b  #0, wave_on                  ; a sample takes the DAC -> end any wave note
    move.b  #0, c_keyon(a6)              ; DAC owns ch6 -> keep the FM voice silent
    move.b  #0, c_trig(a6)
    rts
.kit_muted:
    move.b  #0, c_keyon(a6)
    move.b  #0, c_trig(a6)
    rts
    endc
.nwkit:
    cmpi.b  #2, (i_type,a4,d2.w)         ; i_type 2 = WAVE -> wavetable on the DAC
    bne     .fmtrig
    move.w  d2, -(sp)
    bsr     mix_is_audible                ; muted WAVE notes advance in the phrase but do not steal DAC
    move.w  (sp)+, d2
    tst.b   d0
    beq     .wave_muted
    tst.b   player_active                 ; WAVE also bypasses compose_ch and must obey the F6 mask here
    beq.s   .wave_audible
    move.w  player_mask, d0
    btst    #5, d0
    bne.s   .wave_audible
    move.b  #0, wave_on
    move.b  #$FF, mix_dac_owner
    move.b  #0, c_keyon(a6)
    move.b  #0, c_trig(a6)
    rts
.wave_audible:
    lea     0(a4,d2.w), a1               ; a1 = the WAVE instrument
    move.b  #1, c_estate(a6)             ; start the AHD envelope at attack
    move.b  #0, c_vol(a6)
    move.b  #0, c_ectr(a6)
    clr.l   wlfo_phase                    ; reset the 6 LFO phases (vol/warp/fold/drive/crush/pitch)
    clr.w   wlfo_phase+4
    movea.l a1, a4                        ; a4 = instrument for wave_env / wave_lfo
    bsr     wave_env                      ; advance once (ATK 0 -> instant peak)
    bsr     wave_lfo                      ; fill wbake_in for the first bake
    bsr     wave_play                     ; bake (reads wbake_in) + push + arm
    move.b  #1, wave_on                  ; mark sounding -> engine re-bakes it every frame
    move.l  a6, wave_ch
    move.b  c_track(a6), mix_dac_owner
    move.b  #0, c_keyon(a6)              ; DAC owns ch6 -> keep the FM voice silent
    move.b  #0, c_trig(a6)
    rts
.wave_muted:
    move.b  #0, c_keyon(a6)
    move.b  #0, c_trig(a6)
    rts
.fmtrig:
    cmpi.b  #5, c_track(a6)              ; F6 hosts the DAC: an FM note here must drop ch6 out of
    bne.s   .fm_nodac                    ;   DAC mode ($2B off) or the FM voice stays muted
    move.w  #$0100, Z80_BUSREQ
.fm_dacw:
    btst    #0, Z80_BUSREQ
    bne.s   .fm_dacw
    addq.b  #1, Z80_RAM+$1FCE            ; bump DAC_FM -> Z80 dac_to_fm disables ch6 DAC ($2B off)
    move.w  #$0000, Z80_BUSREQ
    move.b  #0, wave_on
    move.b  #$FF, mix_dac_owner
.fm_nodac:
    ; on an FM note-on, revert each live override (Q/X/O/U) to the instrument's value -- unless
    ; that command is on this very row (its dirty flag was just set by the dispatch). Else a stale
    ; override sticks forever (same-instrument retriggers skip the patch re-emit).
    moveq   #0, d2
    move.b  c_track(a6), d2
    moveq   #0, d0
    move.b  c_instr(a6), d0
    bsr     fm_patch_ptr_a1
    movea.l a1, a3                          ; a3 = FM patch (PERC resolves through BASE)
    lea     lq_dirty, a4                    ; Q -> $B0 = (FB<<3)|ALGO
    tst.b   (a4,d2.w)
    bne.s   .fm_rq
    move.b  (i_fb,a3), d1
    andi.b  #7, d1
    lsl.b   #3, d1
    move.b  (i_algo,a3), d0
    andi.b  #7, d0
    or.b    d0, d1
    lea     lq_b0, a4
    move.b  d1, (a4,d2.w)
    lea     lq_dirty, a4
    move.b  #1, (a4,d2.w)
.fm_rq:
    lea     lx_dirty, a4                    ; X -> carrier volume = instrument i_vol
    tst.b   (a4,d2.w)
    bne.s   .fm_rx
    move.b  (i_vol,a3), d1
    lea     lx_vol, a4
    move.b  d1, (a4,d2.w)
    lea     lx_dirty, a4
    move.b  #1, (a4,d2.w)
.fm_rx:
    lea     lo_dirty, a4                    ; O -> $B4 = (pan<<6)|(AMS<<4)|FMS
    tst.b   (a4,d2.w)
    bne.s   .fm_ro
    move.b  (i_pan,a3), d1
    andi.b  #3, d1
    lsl.b   #6, d1
    move.b  (i_ams,a3), d0
    andi.b  #3, d0
    lsl.b   #4, d0
    or.b    d0, d1
    move.b  (i_fms,a3), d0
    andi.b  #7, d0
    or.b    d0, d1
    lea     lo_b4, a4
    move.b  d1, (a4,d2.w)
    lea     lo_dirty, a4
    move.b  #1, (a4,d2.w)
.fm_ro:
    lea     lu_dirty, a4                    ; U -> modulator TL offset = 0 (instrument's stored TL)
    tst.b   (a4,d2.w)
    bne.s   .fm_qok
    lea     lu_off, a4
    clr.b   (a4,d2.w)
    lea     lu_dirty, a4
    move.b  #1, (a4,d2.w)
.fm_qok:
    move.b  #1, c_trig(a6)               ; FM: (re)trigger the note
    move.b  #1, c_keyon(a6)
    tst.b   k_set                         ; K on this row -> keep its gate, skip the instrument HLD
    bne.s   .fm_hdone
    lea     instrum, a4                  ; HLD: gate time from the channel's instrument
    moveq   #0, d2                       ; (c_instr -- NOT cur_instr: the editor's current
    move.b  c_instr(a6), d2             ;  instrument must not change a playing FM voice's gate)
    mulu.w  #INSTR_SIZE, d2
    move.b  (i_hld,a4,d2.w), d2
    cmpi.b  #15, d2                      ; $F = hold until the next note
    bne.s   .hldcnt
    move.b  #$FF, c_hold(a6)
.fm_hdone:
    bsr     fm_group_trigger               ; grouped roots arm their followers after their own gate is ready
    rts
.hldcnt:
    add.b   d2, d2                       ; HLD*2 (+1 so HLD=0 still gates, and != $FF)
    addq.b  #1, d2
    move.b  d2, c_hold(a6)
    bra.s   .fm_hdone
.noise:                                   ; noise: MODE/RATE from the instrument, AHD vol
    lea     instrum, a4
    moveq   #0, d2
    move.b  c_instr(a6), d2
    mulu.w  #INSTR_SIZE, d2
    adda.w  d2, a4
    moveq   #0, d2
    move.b  (ip_rate,a4), d2              ; NF = rate (bits 0-1): 0/1/2 = clk/512/1024/2048, 3 = T3
    andi.b  #3, d2
    tst.b   (ip_mode,a4)                  ; mode 0 = RANDOM (white) -> FB feedback bit
    bne.s   .n_per
    ori.b   #4, d2
.n_per:
    move.w  d2, c_period(a6)              ; 3-bit SN76489 noise control
    move.b  #1, c_estate(a6)
    move.b  #0, c_ectr(a6)
    move.b  #0, c_vol(a6)
    rts
.square:
    moveq   #0, d0                         ; note from the channel (d2 isn't set when hold_tick fires a delayed note)
    move.b  c_note(a6), d0
    bsr     snap_note                      ; SCALE: quantize -> the slide target + period are the scaled pitch
    add.w   d0, d0
    movea.l note_base, a2                ; region PSG period table
    move.w  (a2,d0.w), d2                 ; d2 = new period (scaled)
    bsr     slide_arm                      ; L: arm portamento from the old c_period to d2 (preserves d2)
    move.w  d2, c_period(a6)
    move.b  #1, c_estate(a6)
    move.b  #0, c_ectr(a6)
    move.b  #0, c_vol(a6)
nt_done:
    rts

; next chain step; on chain end ($FF), advance the song row instead of looping
advance_chain:                            ; a6 = channel
    moveq   #0, d1
    move.b  c_cstep(a6), d1
    addq.b  #1, d1
    cmpi.b  #16, d1                       ; a fully populated chain has no $FF terminator
    blo.s   .ac_read
    cmpi.b  #1, play_mode                 ; chain solo/all-track audition wrap step 15 -> 0
    beq.s   .ac_wrap
    cmpi.b  #3, play_mode
    beq.s   .ac_wrap
    bra     advance_song                  ; arrangement playback advances to the next contiguous song row
.ac_wrap:
    moveq   #0, d1
.ac_read:
    lea     chains, a2
    moveq   #0, d0
    move.b  c_chain(a6), d0
    lsl.w   #5, d0                        ; * CHAIN_SIZE
    adda.w  d0, a2
    moveq   #0, d0
    move.b  d1, d0
    add.w   d0, d0                        ; step * 2
    move.b  (a2,d0.w), d2                 ; phrase# at this step
    cmpi.b  #$FF, d2
    bne.s   .step
    cmpi.b  #1, play_mode                 ; chain solo/all-track audition: loop chain (step 0)
    beq.s   .ac_empty_wrap
    cmpi.b  #3, play_mode
    bne.s   advance_song                  ; else: chain done -> next song row
.ac_empty_wrap:
    moveq   #0, d1
.step:
    move.b  d1, c_cstep(a6)
    bra     load_step                     ; d1 = step

; advance the channel's song row; load its chain at step 0 (loop song on $FF)
advance_song:                             ; a6 = channel
    moveq   #0, d3
    move.b  c_songpos(a6), d3
    addq.b  #1, d3
    moveq   #0, d0
    move.b  c_track(a6), d0
    tst.b   song_loop_active              ; explicit SONG selection loop overrides contiguous-block discovery
    beq.s   .as_regular
    bsr     song_loop_find                ; wraps at row1 -> row0 and skips empty cells inside the window
    cmpi.b  #$FF, d2
    bne     .ok
    lea     live_on, a1                   ; a selected column edited completely empty becomes silent
    move.b  #0, (a1,d0.w)
    move.b  #$FF, c_chain(a6)
    move.b  #$FF, c_kshadow(a6)
    move.b  #0, c_keyon(a6)
    move.b  #0, c_estate(a6)
    move.b  #0, c_vol(a6)
    rts
.as_regular:
    lea     live_when, a1                 ; LIVE chain-end queue for this track
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    cmpi.b  #3, d1                         ; 3 = STOP at chain end -> silence the track and return
    bne.s   .as_nostop
    move.b  #0, (a1,d0.w)
    lea     live_on, a1
    move.b  #0, (a1,d0.w)
    move.b  #$FF, c_chain(a6)
    move.b  #$FF, c_kshadow(a6)            ; force a key-off
    move.b  #0, c_keyon(a6)
    move.b  #0, c_estate(a6)               ; envelope off (else env_ch keeps it sounding)
    move.b  #0, c_vol(a6)
    rts
.as_nostop:
    cmpi.b  #2, d1                         ; 2 = relaunch at chain end -> jump to the queued songpos
    bne.s   .as_noq
    move.b  d0, d1
    lea     live_q, a1
    move.b  (a1,d1.w), d3                 ; target row = the queued songpos (instead of the next)
    lea     live_when, a1
    move.b  #0, (a1,d1.w)
.as_noq:
    move.w  d3, d4                        ; song[d3][track] = d3*NCH + track
    mulu.w  #NCH, d4
    add.w   d0, d4
    lea     song, a2
    move.b  (a2,d4.w), d2                 ; chain# at new row
    cmpi.b  #$FF, d2
    bne.s   .ok
    move.b  c_songpos(a6), d3             ; empty cell: walk up to the contiguous block top + loop it (SONG + LIVE)
.as_up:
    tst.b   d3
    beq.s   .as_top
    move.w  d3, d4
    subq.w  #1, d4
    mulu.w  #NCH, d4
    add.w   d0, d4
    cmpi.b  #$FF, (a2,d4.w)               ; row above empty -> d3 is the group top
    beq.s   .as_top
    subq.b  #1, d3
    bra.s   .as_up
.as_top:
    move.w  d3, d4
    mulu.w  #NCH, d4
    add.w   d0, d4
    move.b  (a2,d4.w), d2
.ok:
    move.b  d3, c_songpos(a6)
    move.b  d2, c_chain(a6)
    move.b  #0, c_cstep(a6)
    moveq   #0, d1                        ; chain step 0
    ; fall into load_step

load_step:                                ; a6 = channel; d1 = chain step
    tst.b   d1                              ; step 0 is the start of a chain (initial, SONG advance, or loop)
    bne.s   .ls_nosync
    bset    #3, c_lfosync(a6)               ; -> FM LFO chain-resync flag (mode value 3 maps to bit 3)
.ls_nosync:
    lea     chains, a2
    moveq   #0, d0
    move.b  c_chain(a6), d0
    lsl.w   #5, d0
    adda.w  d0, a2
    moveq   #0, d0
    move.b  d1, d0
    add.w   d0, d0                        ; step * 2
    move.b  (a2,d0.w), d2                 ; phrase#
    move.b  (1,a2,d0.w), c_transp(a6)     ; transpose
    moveq   #0, d3
    move.b  d2, d3
    lsl.w   #6, d3                        ; * PHRASE_SIZE
    lea     phrases, a1
    adda.w  d3, a1
    move.l  a1, c_phrase(a6)
    rts

is_live_silent:                           ; a6 = channel -> d0 = 1 if LIVE mode and this track is un-launched
    cmpi.b  #4, opt_sync                  ; MIDI takeover: never LIVE-silence (MIDI owns the voices)
    beq.s   .ils_no
    tst.b   play_mode                     ; explicit CHAIN/PHRASE C+B audition overrides LIVE launch gating
    bne.s   .ils_no
    moveq   #0, d0                         ; an owned FM follower belongs to its grouped root, not live_on[]
    move.b  c_track(a6), d0
    cmpi.b  #6, d0
    bhs.s   .ils_mode
    lea     fmgrp_owner, a0
    tst.b   (a0,d0.w)
    bne.s   .ils_no
.ils_mode:
    tst.b   proj_mode
    beq.s   .ils_no
    moveq   #0, d0
    move.b  c_track(a6), d0
    lea     live_on, a0
    tst.b   (a0,d0.w)
    bne.s   .ils_no
    moveq   #1, d0
    rts
.ils_no:
    moveq   #0, d0
    rts

; ============================================================
; exec_cmd -- the shared voice-command executor, including extended YM commands. a1 = row (cmd@+2,
; prm@+3), d1 = row offset, a6 = channel. Runs the command's effect and returns; the CALLER
; resolves the note (advance_ch falls into .cmddone) or not (table_cmd). The phrase-structural
; commands (H I J) and global ones (T W) are NOT here -- advance_ch keeps those inline. The
; local .cmddone is just an rts, so the handlers move in verbatim (they end `bra .cmddone`).
; ============================================================
exec_cmd:
    move.b  (2,a1,d1.w), d2               ; command code (A-Z=1..26, alpha/beta/gamma=27..29)
    cmpi.b  #CMD_ALPHA, d2                 ; alpha xx = masked YM test register $21
    beq     .cmd_alpha
    cmpi.b  #CMD_BETA, d2                  ; beta xx = masked YM DAC/test register $2C
    beq     .cmd_beta
    cmpi.b  #CMD_GAMMA, d2                 ; gamma xx = guarded F3 CSM timer request
    beq     .cmd_csm
    cmpi.b  #17, d2                        ; Q xy = one-shot ALGO(x)+FB(y) override
    beq     .cmd_q
    cmpi.b  #24, d2                        ; X xx = volume (carrier TL)
    beq     .cmd_x
    cmpi.b  #15, d2                        ; O xy = pan (FM L/R)
    beq     .cmd_o
    cmpi.b  #21, d2                        ; U xx = modulator TL (brightness)
    beq     .cmd_u
    cmpi.b  #11, d2                        ; K xx = note cut after xx ticks
    beq     .cmd_k
    cmpi.b  #6, d2                         ; F xx = finetune (signed period/F-num delta)
    beq     .cmd_f
    cmpi.b  #3, d2                         ; C xy = chord/arp (0,x,y semitones)
    beq     .cmd_c
    cmpi.b  #16, d2                        ; P xx = pitch bend (signed rate/tick)
    beq     .cmd_p
    cmpi.b  #18, d2                        ; R xx = retrigger every xx ticks
    beq     .cmd_r
    cmpi.b  #25, d2                        ; Y xy = FM LFO depth (AMS/FMS)
    beq     .cmd_y
    cmpi.b  #14, d2                        ; N xy = noise mode/rate (NO channel)
    beq     .cmd_n
    cmpi.b  #2, d2                          ; B xy = wave bank (select wave 0-15 for the channel)
    beq     .cmd_b
    cmpi.b  #4, d2                          ; D xx = delay the note-on by xx ticks
    beq     .cmd_d
    cmpi.b  #19, d2                         ; S xy = FM SSG-EG op mask/shape; KIT sample speed
    beq     .cmd_s
    cmpi.b  #1, d2                          ; A xx = switch/restart the macro table
    beq     .cmd_a
    cmpi.b  #13, d2                         ; M xx = amp mod / tremolo (FM AMS depth)
    beq     .cmd_m
    cmpi.b  #22, d2                         ; V xx = vibrato (FM FMS depth)
    beq     .cmd_v
    cmpi.b  #5, d2                          ; E xy = envelope re-slope (x=attack, y=decay; PSG/WAVE AHD)
    beq     .cmd_e
    cmpi.b  #12, d2                         ; L xx = slide / portamento (PSG period + FM fnum glide rate)
    beq     .cmd_l
    rts                                    ; not a voice command (or no command)
.cmd_alpha:
    moveq   #$38, d4                       ; musical subset only: phase hold, ugly bit, EG hold
    bra.s   .cmd_test
.cmd_beta:
    moveq   #$28, d4                       ; musical subset only: DAC bit 9 + DAC broadcast
    bra.s   .cmd_test
.cmd_csm:
    cmpi.b  #2, c_track(a6)
    bne     .cmddone
    moveq   #-1, d4                        ; distinct from the alpha/beta masks
.cmd_test:
    cmpi.b  #1, c_type(a6)                 ; only a physical FM channel may issue a YM test write
    bne     .cmddone
    move.l  a1, d3
    cmpi.l  #tbl_ram, d3
    blo.s   .ct_phrase
    cmpi.l  #tbl_ram+(NTABLE*TBL_ROWS*TROW), d3
    blo.s   .ct_current                     ; TABLE rows use the owning channel's current instrument
.ct_phrase:
    cmpi.b  #$FF, (a1,d1.w)                ; a rest can retain a hidden IN byte (default $00)
    beq.s   .ct_current                    ; only a new note changes the effective instrument
    moveq   #0, d3                         ; resolve the instrument without clobbering d0 (PHRASE row)
    move.b  (1,a1,d1.w), d3
    cmpi.b  #$FF, d3
    bne.s   .ct_havei
.ct_current:
    moveq   #0, d3
    move.b  c_instr(a6), d3
.ct_havei:
    cmpi.w  #NINSTR, d3
    bhs     .cmddone
    mulu.w  #INSTR_SIZE, d3
    lea     instrum, a4
    move.b  (i_type,a4,d3.w), d3
    tst.b   d4
    bmi.s   .ct_csm
    tst.b   d3
    beq.s   .ct_typeok                       ; genuine FM instrument
    cmpi.b  #5, d3                          ; PERC is also YM FM, but valid only on F3
    bne     .cmddone
    cmpi.b  #2, c_track(a6)
    bne     .cmddone
.ct_typeok:
    move.b  (3,a1,d1.w), d2
    and.b   d4, d2                          ; never expose timer/status/TEST-pin bits through a phrase
    cmpi.b  #CMD_ALPHA, (2,a1,d1.w)
    bne.s   .ct_beta
    move.b  d2, ym_test21
    bset    #0, ym_testdirty
    bra     .cmddone
.ct_beta:
    move.b  d2, ym_test2c
    bset    #1, ym_testdirty
    bra     .cmddone
.ct_csm:
    cmpi.b  #5, d3                          ; F3 PERC supplies all four independent frequencies
    bne     .cmddone
    move.b  (3,a1,d1.w), csm_rate
    bra     .cmddone
.cmd_q:
    cmpi.b  #1, c_type(a6)                 ; FM channels only
    bne     .cmddone
    move.b  (3,a1,d1.w), d2               ; PR = (ALGO<<4)|FB
    move.b  d2, d3
    lsr.b   #4, d3                         ; x nibble = ALGO 0-7
    andi.b  #7, d3
    andi.b  #7, d2                         ; y nibble = FB 0-7
    lsl.b   #3, d2                         ; -> $B0 value = (FB<<3)|ALGO
    or.b    d3, d2
    moveq   #0, d3                         ; per-channel live slot (this running channel, not F1)
    move.b  c_track(a6), d3
    lea     lq_b0, a4
    move.b  d2, (a4,d3.w)
    lea     lq_dirty, a4
    move.b  #1, (a4,d3.w)
    bra     .cmddone
.cmd_x:
    move.b  (3,a1,d1.w), d2               ; PR = new volume 0-15
    andi.b  #$0F, d2
    moveq   #0, d3
    move.b  c_track(a6), d3
    cmpi.b  #1, c_type(a6)                 ; FM -> live carrier TL; PSG (square/noise) -> live output level
    bne.s   .cx_psg
    lea     lx_vol, a4
    move.b  d2, (a4,d3.w)                 ; lx_vol[track] = live carrier volume (this channel)
    lea     lx_dirty, a4
    move.b  #1, (a4,d3.w)
    bra     .cmddone
.cx_psg:
    lea     lx_pvol, a4                    ; PSG: cap the envelope output at this level (0-15)
    move.b  d2, (a4,d3.w)
    move.b  #1, x_set                       ; X on this row -> note-on keeps the level (else back to full)
    bra     .cmddone
.cmd_o:
    cmpi.b  #1, c_type(a6)                 ; FM channels (DAC pan TBD)
    bne     .cmddone
    move.b  (3,a1,d1.w), d2               ; PR = x(L) y(R) nibbles -> $B4 pan bits 7/6
    moveq   #0, d3
    move.b  d2, d0
    andi.b  #$F0, d0                       ; x nibble set -> left on (bit7)
    beq.s   .o_nol
    ori.b   #$80, d3
.o_nol:
    andi.b  #$0F, d2                       ; y nibble set -> right on (bit6)
    beq.s   .o_nor
    ori.b   #$40, d3
.o_nor:
    moveq   #0, d0                          ; preserve the effective patch's AMS/FMS
    move.b  c_instr(a6), d0
    bsr     fm_patch_ptr_a1                 ; PERC -> BASE FM patch
    move.b  (i_ams,a1), d0
    andi.b  #3, d0
    lsl.b   #4, d0
    or.b    d0, d3
    move.b  (i_fms,a1), d0
    andi.b  #7, d0
    or.b    d0, d3
    moveq   #0, d0
    move.b  c_track(a6), d0
    lea     lo_b4, a4
    move.b  d3, (a4,d0.w)
    lea     lo_dirty, a4
    move.b  #1, (a4,d0.w)
    bra     .cmddone
.cmd_u:
    cmpi.b  #1, c_type(a6)
    bne     .cmddone
    move.b  (3,a1,d1.w), d2               ; PR = modulator TL offset 0-127 (added above stored TL)
    andi.b  #$7F, d2
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     lu_off, a4
    move.b  d2, (a4,d3.w)
    lea     lu_dirty, a4
    move.b  #1, (a4,d3.w)
    bra     .cmddone
.cmd_k:
    move.b  #1, k_set                      ; this row's note-on must keep K's gate, not the HLD
    move.b  (3,a1,d1.w), d2               ; K xx = key-off after xx ticks; K00 = cut now
    bne.s   .ck_hold
    move.b  #0, c_keyon(a6)                ; K00 = kill now: FM key-off...
    move.b  #0, c_vol(a6)                  ; ...PSG/noise silence...
    move.b  #0, c_estate(a6)               ; ...envelope off...
    move.b  #0, c_ectr(a6)
    move.b  #$FF, c_tbl(a6)               ; ...and stop the macro table (so it can't revive the note; kills in a table too)
    bsr     cut_dac_if_sample              ; ...and KIT/WAVE -> stop the DAC now
    bra     .cmddone
.ck_hold:
    move.b  d2, c_hold(a6)
    bra     .cmddone
.cmd_f:
    move.b  #1, f_set                      ; F on this row -> note-on keeps c_pfine
    move.b  (3,a1,d1.w), d2               ; F xx = signed fine pitch offset (period/F-num units)
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_pfine, a4
    move.b  d2, (a4,d3.w)
    bra     .cmddone
.cmd_c:
    moveq   #0, d3                          ; FM GROUP: F1-F4 may fan into the next two FM voices
    move.b  c_track(a6), d3
    cmpi.b  #4, d3
    bhs     .cc_psg
    cmpi.b  #1, c_type(a6)
    bne     .cc_psg
    moveq   #0, d2                          ; use the row instrument when present, else the sounding one
    move.b  (1,a1,d1.w), d2
    cmpi.b  #$FF, d2
    bne.s   .cc_fmhavei
    move.b  c_instr(a6), d2
.cc_fmhavei:
    cmpi.b  #NINSTR, d2
    bhs     .cc_psg
    mulu.w  #INSTR_SIZE, d2
    lea     instrum, a4
    adda.w  d2, a4
    tst.b   (i_type,a4)                    ; GROUP is valid only for genuine FM instruments
    bne     .cc_psg
    cmpi.b  #FMGRP_CHORD, (i_fgroup,a4)
    beq.s   .cc_fmchord
    cmpi.b  #FMGRP_UNISON, (i_fgroup,a4)
    blo     .cc_psg
    cmpi.b  #FMGRP_POWER, (i_fgroup,a4)
    bls.s   .cc_fmfixed
    bra     .cc_psg
.cc_fmchord:
    move.b  #1, c_set
    lea     c_chord, a4                    ; grouped C never becomes the root channel's ordinary arpeggio
    clr.b   (a4,d3.w)
    moveq   #0, d2
    move.b  (3,a1,d1.w), d2
    lea     fmgrp_chord, a4
    move.b  d2, (a4,d3.w)                  ; latch across later notes, like PSG GROUP=CHORD
    bne.s   .cc_fmapply
    bsr     fm_group_release               ; C00 immediately releases and keys off owned followers
    bra     .cmddone
.cc_fmapply:
    bsr     fm_group_trigger               ; update/reclaim an already-sounding root; the row note re-applies later
    bra     .cmddone
.cc_fmfixed:                               ; UNISON/OCTAVE/POWER: C is an ordinary arp shared by owned followers
    move.b  #1, c_set
    move.b  (3,a1,d1.w), d2
    lea     c_chord, a4
    move.b  d2, (a4,d3.w)
    lea     c_cphase, a4
    clr.b   (a4,d3.w)
    move.w  d3, d0
    addq.w  #1, d0                         ; owner token = root track + 1
    move.w  d3, d1
    addq.w  #1, d1
    lea     fmgrp_owner, a4
    cmp.b   (a4,d1.w), d0
    bne.s   .cc_fmfixed2
    lea     c_chord, a4
    move.b  d2, (a4,d1.w)
    lea     c_cphase, a4
    clr.b   (a4,d1.w)
.cc_fmfixed2:
    addq.w  #1, d1
    lea     fmgrp_owner, a4
    cmp.b   (a4,d1.w), d0
    bne     .cmddone
    lea     c_chord, a4
    move.b  d2, (a4,d1.w)
    lea     c_cphase, a4
    clr.b   (a4,d1.w)
    bra     .cmddone
.cc_psg:
    moveq   #0, d3                          ; GROUP CHORD: on T1 (track 6) with a CHORD instrument,
    move.b  c_track(a6), d3                 ;   C sets the T2/T3 offsets (latched), NOT a T1 arp
    cmpi.b  #6, d3
    bne.s   .cc_arp
    moveq   #0, d2                          ; the ROW's instrument (c_instr isn't loaded until after commands)
    move.b  (1,a1,d1.w), d2
    cmpi.b  #$FF, d2
    bne.s   .cc_havei
    move.b  c_instr(a6), d2                ; empty IN column -> keep the current instrument
.cc_havei:
    mulu.w  #INSTR_SIZE, d2
    lea     instrum, a4
    adda.w  d2, a4
    cmpi.b  #3, (i_type,a4)                ; TONE + GROUP == CHORD?
    bne.s   .cc_arp
    cmpi.b  #7, (i_cluster,a4)
    bne.s   .cc_arp
    move.b  #1, c_set                      ; a grouped C still counts as this row's C command
    move.b  (3,a1,d1.w), d2
    move.b  d2, clu_chord                  ; latch (hi<<4|lo) for T2/T3; T1's own chord stays 0 (root)
    beq.s   .cc_release                    ; C00 is an explicit release, not a permanent silent reservation
    move.b  #3, clu_claim                  ; a nonzero chord explicitly reclaims both slave voices
    bra     .cmddone
.cc_release:
    move.b  #$80, clu_claim                ; release both; guard against a grouped root note on this tick
    bra     .cmddone
.cc_arp:
    move.b  #1, c_set                      ; C on this row -> note-on keeps the chord
    move.b  (3,a1,d1.w), d2               ; C xy = chord offsets / (PERC) operator mask
    lea     c_chord, a4
    move.b  d2, (a4,d3.w)
    lea     c_cphase, a4
    move.b  #0, (a4,d3.w)                 ; restart the arp phase
    bra     .cmddone
.cmd_p:
    move.b  #1, p_set                      ; P on this row -> note-on keeps c_bend
    move.b  (3,a1,d1.w), d2               ; P xx = signed bend rate (period/F-num units per tick)
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_bend, a4
    move.b  d2, (a4,d3.w)
    bra     .cmddone
.cmd_r:
    move.b  (3,a1,d1.w), d2               ; R xy = retrigger every y ticks; x = volume drop/re-strike
    moveq   #0, d3
    move.b  c_track(a6), d3
    move.b  d2, d4                          ; x (high nibble) = cumulative volume drop per retrigger
    lsr.b   #4, d4
    lea     c_rtvol, a4
    move.b  d4, (a4,d3.w)
    lea     c_rtdrop, a4                   ; restate R -> restart the decay from full
    clr.b   (a4,d3.w)
    andi.b  #$0F, d2                        ; y (low nibble) = retrigger period in ticks
    lea     c_rtper, a4
    move.b  d2, (a4,d3.w)
    lea     c_rtctr, a4
    move.b  d2, (a4,d3.w)                 ; first retrig y ticks from now
    bra     .cmddone
.cmd_y:
    cmpi.b  #1, c_type(a6)                ; FM channels only
    bne     .cmddone
    move.b  (3,a1,d1.w), d2               ; Y xy = FM LFO depth: x=AMS (0-3), y=FMS (0-7).
    moveq   #0, d0                         ; Build $B4 from the effective patch pan; PERC
    move.b  c_instr(a6), d0               ; resolves through BASE just like its full patch.
    bsr     fm_patch_ptr_a1
    moveq   #0, d3
    move.b  (i_pan,a1), d3                ; keep the effective patch's pan bits
    lsl.b   #6, d3
    move.b  d2, d1                         ; AMS = high nibble -> bits 5-4
    lsr.b   #4, d1
    andi.b  #3, d1
    lsl.b   #4, d1
    or.b    d1, d3
    move.b  d2, d1                         ; FMS = low nibble -> bits 2-0
    andi.b  #7, d1
    or.b    d1, d3
    moveq   #0, d2
    move.b  c_track(a6), d2
    lea     lo_b4, a4
    move.b  d3, (a4,d2.w)
    lea     lo_dirty, a4
    move.b  #1, (a4,d2.w)
    bra     .cmddone
.cmd_m:                                   ; M xx = amp mod / tremolo: FM chip-LFO AMS depth 0-3 (PSG uses instrument TRM)
    cmpi.b  #1, c_type(a6)                ; FM channels only
    bne     .cmddone
    move.b  (3,a1,d1.w), d2
    andi.b  #3, d2                         ; AMS 0-3 -> $B4 bits 5-4
    lsl.b   #4, d2
    bra.s   .mv_b4
.cmd_v:                                   ; V xx = vibrato: FM chip-LFO FMS depth 0-7 (PSG uses instrument VIB)
    cmpi.b  #1, c_type(a6)                ; FM channels only
    bne     .cmddone
    move.b  (3,a1,d1.w), d2
    andi.b  #7, d2                         ; FMS 0-7 -> $B4 bits 2-0
.mv_b4:                                   ; d2 = this axis' $B4 bits; build (instrument pan)<<6 | axis, ride O/Y's shadow
    moveq   #0, d0
    move.b  c_instr(a6), d0
    bsr     fm_patch_ptr_a1                 ; PERC -> BASE FM patch
    moveq   #0, d3
    move.b  (i_pan,a1), d3
    lsl.b   #6, d3
    or.b    d2, d3
    moveq   #0, d2
    move.b  c_track(a6), d2
    lea     lo_b4, a4
    move.b  d3, (a4,d2.w)
    lea     lo_dirty, a4
    move.b  #1, (a4,d2.w)
    bra     .cmddone
.cmd_n:                                   ; N xy = noise control: x = mode (0 white / 1 periodic), y = rate (0-3)
    cmpi.b  #2, c_type(a6)                ; PSG noise channel only (c_type 2)
    bne     .cmddone
    moveq   #0, d2
    move.b  (3,a1,d1.w), d2               ; param = xy
    move.b  d2, d3
    lsr.b   #4, d3                         ; x = mode nibble
    andi.b  #3, d2                        ; y = rate (bits 0-1: clk/512/1024/2048, 3 = pitched/T3)
    tst.b   d3                             ; mode 0 = white (RANDOM) -> FB feedback bit (matches .noise)
    bne.s   .cn_per
    ori.b   #4, d2
.cn_per:
    move.w  d2, c_period(a6)              ; override the 3-bit SN76489 noise control
    bra     .cmddone
.cmd_b:                                   ; B is type-safe: FM/PERC FSWP override; WAVE bank select
    cmpi.b  #1, c_type(a6)                 ; all three instrument types live on an FM hardware track
    bne     .cmddone
    moveq   #0, d0                         ; resolve the command's effective instrument
    move.l  a1, d3
    cmpi.l  #tbl_ram, d3                   ; TABLE rows have no IN column -> use current instrument
    blo.s   .cb_phrase
    cmpi.l  #tbl_ram+(NTABLE*TBL_ROWS*TROW), d3
    blo.s   .cb_current
.cb_phrase:
    move.b  (1,a1,d1.w), d0
    cmpi.b  #$FF, d0
    bne.s   .cb_havei
.cb_current:
    move.b  c_instr(a6), d0
.cb_havei:
    cmpi.b  #NINSTR, d0                    ; malformed/empty references are inert
    bhs     .cmddone
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a4
    adda.w  d0, a4
    move.b  (i_type,a4), d0
    cmpi.b  #2, d0                         ; WAVE: retain historical bank select on F6 only
    beq.s   .cb_wave
    tst.b   d0                             ; genuine FM: Bxy is a per-note FSWP override
    beq.s   .cb_fswp
    cmpi.b  #5, d0                         ; PERC: same override, but only on its F3 host
    bne     .cmddone
    cmpi.b  #2, c_track(a6)
    bne     .cmddone
.cb_fswp:
    moveq   #0, d3
    move.b  c_track(a6), d3
    move.b  (3,a1,d1.w), d2               ; packed XY exactly matches the instrument's FSWP field
    lea     c_fswpcfg, a4
    move.b  d2, (a4,d3.w)
    move.w  c_fswpovr, d0
    bset    d3, d0
    move.w  d0, c_fswpovr
    move.b  #1, b_set                      ; a note on this row keeps the override; next plain note drops it
    bsr     init_psweep                    ; rest/TABLE B commands also restart the sounding sweep immediately
    tst.b   c_psweep(a6)
    bne     .cmddone
    move.b  #$80, c_psweep(a6)             ; zero depth/B00: force one exact-target frequency update
    bra     .cmddone
.cb_wave:
    cmpi.b  #5, c_track(a6)
    bne     .cmddone
    moveq   #0, d3
    move.b  c_track(a6), d3
    move.b  (3,a1,d1.w), d2               ; WAVE uses the low nibble as bank 0-F
    andi.b  #15, d2
    lea     c_wbank, a4
    move.b  d2, (a4,d3.w)
    bra     .cmddone
.cmd_d:                                   ; D xx = delay this row's note-on by xx ticks (all voices)
    move.b  (3,a1,d1.w), d2               ; xx = delay in ticks
    beq     .cmddone                        ; D00 = no delay (trigger now)
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_delay, a4
    move.b  d2, (a4,d3.w)                  ; arm the per-channel countdown
    move.b  #1, d_set                      ; -> .notbset skips the immediate trigger
    bra     .cmddone
.cmd_s:                                   ; S is type-safe and overloaded by the effective instrument:
                                            ; FM Sxy: x=logical OP1..OP4 mask, y=SSG-EG 0(off)/8-F.
                                            ; KIT Sxx: low two bits keep the existing DAC rate override.
                                            ; Every other instrument/channel combination ignores S.
    cmpi.b  #1, c_type(a6)                 ; both FM synthesis and KIT DAC notes live on an FM track
    bne     .cmddone
    moveq   #0, d0                         ; resolve the command's effective instrument
    move.l  a1, d3
    cmpi.l  #tbl_ram, d3                   ; exec_cmd is called with either a phrase/carry row or TABLE row
    blo.s   .cs_phrase
    cmpi.l  #tbl_ram+(NTABLE*TBL_ROWS*TROW), d3
    blo.s   .cs_current                    ; TABLE has no IN column: use the channel's current instrument
.cs_phrase:
    move.b  (1,a1,d1.w), d0               ; phrase row's IN takes effect after commands execute
    cmpi.b  #$FF, d0
    bne.s   .cs_havei
.cs_current:
    move.b  c_instr(a6), d0
.cs_havei:
    cmpi.b  #NINSTR, d0                   ; malformed/empty instrument references never touch command state
    bhs     .cmddone
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a4
    adda.w  d0, a4
    tst.b   (i_type,a4)
    beq.s   .cs_fm
    cmpi.b  #1, (i_type,a4)
    bne     .cmddone                       ; WAVE/TONE/NOISE/PERC: S has no meaning
    cmpi.b  #5, c_track(a6)
    bne     .cmddone                       ; KIT is valid only on the F6/DAC hardware track
    moveq   #0, d3                         ; KIT: preserve the historical S sample-rate command
    move.b  c_track(a6), d3
    move.b  (3,a1,d1.w), d2
    andi.b  #3, d2
    lea     c_srate, a4
    move.b  d2, (a4,d3.w)
    bra     .cmddone
.cs_fm:
    move.b  (3,a1,d1.w), d2               ; FM: high nibble is logical OP mask, low is YM SSG-EG shape
    move.b  d2, d0
    lsr.b   #4, d0
    andi.b  #$0F, d0
    beq     .cmddone                       ; mask 0 selects no operators -> ignore
    andi.b  #$0F, d2
    beq.s   .cs_valid                      ; 0 explicitly disables SSG-EG on the selected operators
    cmpi.b  #8, d2
    blo     .cmddone                       ; YM values 1-7 are reserved: reject rather than corrupt the shape
.cs_valid:
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_ssgmask, a4
    move.b  (a4,d3.w), d1                 ; dirty both the old and new selections so dropped ops restore
    or.b    d0, d1
    move.b  d0, (a4,d3.w)
    lea     c_ssgmode, a4
    move.b  d2, (a4,d3.w)
    lea     c_ssgdirty, a4
    or.b    d1, (a4,d3.w)
    move.b  #1, s_set                     ; a note on this row retains the just-installed override
    bra     .cmddone
.cmd_a:                                   ; A xx = switch/restart the channel's macro table to table 0-31
    move.b  (3,a1,d1.w), d2               ; table #
    andi.b  #$1F, d2                       ; clamp 0..NTABLE-1 (32 tables)
    move.b  d2, c_tbl(a6)
    move.b  #$FF, c_trow(a6)             ; restart: the note-on step / next tick lands on row 0
    move.b  #1, a_set                      ; note-on must not reload the instrument's i_tbl over it
    bra     .cmddone
.cmd_e:                                   ; E xy = envelope re-slope: PSG/WAVE x=attack y=decay ticks/step; FM carrier AR/RR (per-row)
    moveq   #0, d3
    move.b  c_track(a6), d3
    move.b  (3,a1,d1.w), d0               ; xy
    move.b  d0, d2
    lsr.b   #4, d0                         ; x = attack ticks/step
    andi.b  #$0F, d2                       ; y = decay ticks/step
    lea     c_eatk, a4
    move.b  d0, (a4,d3.w)
    lea     c_edcy, a4
    move.b  d2, (a4,d3.w)
    move.b  #1, e_set                       ; E on this row -> note-on keeps the re-slope (else it clears)
    cmpi.b  #6, d3                          ; FM track (F1-F6) -> force a repatch: the carrier AR/RR
    bhs    .cmddone                        ;   override is applied in emit_ch_patch
    lea     pshadow, a4
    move.b  #$FF, (a4,d3.w)
    bra     .cmddone
.cmd_l:                                   ; L xx = slide/portamento glide rate; note-on arms the offset (PSG: slide_arm in period units; FM: fm_slide_arm in fnum units, within-octave)
    move.b  (3,a1,d1.w), d2               ; xx = glide rate
    beq     .cmddone                        ; L00 = no slide (instant)
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_lrate, a4
    move.b  d2, (a4,d3.w)
    move.b  #1, l_set                      ; -> note-on slide_arm arms the glide from the previous pitch
    bra     .cmddone
.cmddone:                                 ; local: the handlers' "done" -> just return (no note here)
    rts

; table HOP: if c_trow's row has cmd H (8), jump c_trow to its param's low nibble (destination row)
; -- the H row plays no step, so e.g. H00 on row 4 loops rows 0-3. Chains with a 16-hop runaway
; guard. Structural (voice-agnostic: PSG/FM/WAVE), so it runs in the advance path, not table_cmd.
; a6 = channel. Preserves d0-d2/a1 (safe to call from the note-on path).
table_hop:
    movem.l d0-d2/a1, -(sp)
    moveq   #16, d2                        ; runaway guard
.th_loop:
    moveq   #0, d0
    move.b  c_tbl(a6), d0
    lsl.w   #6, d0                          ; table# * 64
    moveq   #0, d1
    move.b  c_trow(a6), d1
    lsl.w   #2, d1                          ; row * TROW
    add.w   d1, d0
    lea     tbl_ram, a1
    cmpi.b  #8, (t_cmd,a1,d0.w)            ; H in this row's CMD column?
    bne.s   .th_done
    move.b  (t_prm,a1,d0.w), d1            ; param low nibble = destination row
    andi.b  #$0F, d1
    move.b  d1, c_trow(a6)                 ; jump the playhead
    subq.b  #1, d2                          ; resolve a chained HOP (guarded)
    bne.s   .th_loop
.th_done:
    movem.l (sp)+, d0-d2/a1
    rts

; run the active table row's CMD column (cmd@+2, prm@+3) once on row entry, via exec_cmd.
; a6 = channel.
table_cmd:
    move.b  c_tbl(a6), d0
    cmpi.b  #$FF, d0
    beq.s   .tc_done                      ; no table
    cmpi.b  #1, c_type(a6)               ; voice active? FM keys on c_keyon, PSG on c_estate
    bne.s   .tc_psg
    tst.b   c_keyon(a6)
    bra.s   .tc_act
.tc_psg:
    tst.b   c_estate(a6)
.tc_act:
    beq.s   .tc_done                      ; voice off -> don't run table commands
    move.b  c_trow(a6), d1
    cmp.b   c_tcrow(a6), d1
    beq.s   .tc_done                      ; same row -> its CMD already ran
    move.b  d1, c_tcrow(a6)               ; mark this row's CMD done
    moveq   #0, d2                        ; a1 = tbl_ram + table*64 + row*TROW
    move.b  d0, d2
    lsl.w   #6, d2
    moveq   #0, d0
    move.b  d1, d0
    lsl.w   #2, d0
    add.w   d0, d2
    lea     tbl_ram, a1
    adda.w  d2, a1
    moveq   #0, d1                        ; a1 already points at the row -> offset 0
    bsr     exec_cmd                      ; run the row's voice command -- no note resolution
.tc_done:
    rts

; software AHD volume envelope for PSG voices, driven by the playing instrument's
; VOL/ATK/HLD/DCY (FM voices use the YM2612 hardware envelope instead).
env_ch:                                   ; a6 = channel
    move.b  #$FF, c_tvol(a6)              ; default: no table-VOL override (.tapply / FM tick sets it)
    cmpi.b  #1, c_type(a6)
    bne     .ec_psg
    ; --- FM voice: tick the macro table (advance + latch c_tvol/c_ttsp), then done. The FM
    ;     envelope is the YM2612's; compose_fm consumes c_ttsp (pitch) and c_tvol (carrier TL). ---
    clr.b   c_ttsp(a6)                     ; default: no table transpose
    move.b  c_tbl(a6), d0
    cmpi.b  #$FF, d0
    beq     .e_done                        ; FM, no table -> nothing to latch
    lea     instrum, a4
    moveq   #0, d1
    move.b  c_instr(a6), d1
    mulu.w  #INSTR_SIZE, d1
    adda.w  d1, a4
    cmpi.b  #2, (i_type,a4)                ; WAVE gates "active" on its AHD envelope; FM on c_keyon
    bne.s   .fmt_fmg
    tst.b   c_estate(a6)
    bra.s   .fmt_actg
.fmt_fmg:
    tst.b   c_keyon(a6)
.fmt_actg:
    beq.s   .fmt_latch                     ; voice idle -> hold the current row (don't churn)
    move.b  (i_tbs,a4), d2
    beq.s   .fmt_latch                     ; TBS 0 = per-note: no per-tick advance
    addq.b  #1, c_tctr(a6)
    move.b  c_tctr(a6), d1
    cmp.b   d2, d1
    blo.s   .fmt_latch
    move.b  #0, c_tctr(a6)
    move.b  c_trow(a6), d1
    addq.b  #1, d1
    andi.b  #$0F, d1
    move.b  d1, c_trow(a6)
    bsr     table_hop                      ; landed on a HOP row -> jump the playhead
.fmt_latch:
    moveq   #0, d3
    move.b  c_tbl(a6), d3
    lsl.w   #6, d3
    moveq   #0, d1
    move.b  c_trow(a6), d1
    lsl.w   #2, d1
    add.w   d1, d3
    lea     tbl_ram, a1
    move.b  (t_tsp,a1,d3.w), c_ttsp(a6)   ; signed TSP -> fm_freq_send (drives op4 on PERC)
    move.b  #$FF, c_tvol(a6)              ; default: no VOL override
    cmpi.b  #5, (i_type,a4)                ; PERC reads the TSP column ONLY -- VOL must not touch
    beq     .e_done                        ;   the patch (a4 still = instrum[c_instr] from above)
    move.b  (t_vol,a1,d3.w), c_tvol(a6)   ; non-PERC FM: VOL column ($FF = no change) -> carrier-TL override
    bra     .e_done
.ec_psg:
    lea     instrum, a4                    ; a4 = instrum[c_instr] -- the macro table advances even when the
                                           ;   volume envelope is idle, so a table keeps running through a DCY=0 decay
    move.b  c_estate(a6), d0
    moveq   #0, d1
    move.b  c_instr(a6), d1
    mulu.w  #INSTR_SIZE, d1
    adda.w  d1, a4
    moveq   #0, d3                         ; macro table: advance at TBS, arp the period
    move.b  c_tbl(a6), d3
    cmpi.b  #$FF, d3
    beq     .notbl
    move.b  (i_tbs,a4), d2
    beq.s   .tapply                         ; TBS 0 = per-note: no per-tick advance
    addq.b  #1, c_tctr(a6)
    move.b  c_tctr(a6), d1
    cmp.b   d2, d1
    blo.s   .tapply
    move.b  #0, c_tctr(a6)
    move.b  c_trow(a6), d1
    addq.b  #1, d1
    andi.b  #$0F, d1                        ; loop row 16 -> 0
    move.b  d1, c_trow(a6)
    bsr     table_hop                      ; landed on a HOP row -> jump the playhead (d3 preserved)
.tapply:
    lsl.w   #6, d3                          ; table# * 64  (TBL_ROWS*TROW)
    moveq   #0, d1
    move.b  c_trow(a6), d1
    lsl.w   #2, d1                          ; row * TROW
    add.w   d1, d3
    lea     tbl_ram, a1                    ; editable RAM tables
    move.b  (t_vol,a1,d3.w), c_tvol(a6)   ; VOL column ($FF = no change) -> live override
    move.b  (t_tsp,a1,d3.w), d3            ; signed TSP offset (column 1)
    ext.w   d3
    moveq   #0, d1
    move.b  c_note(a6), d1
    add.w   d1, d3                          ; effective note
    moveq   #0, d0                          ; C command: add the chord arp offset (0,+x,+y)
    move.b  c_track(a6), d0
    lea     c_chord, a1
    move.b  (a1,d0.w), d1
    beq.s   .echord_no
    lea     c_cphase, a1
    move.b  (a1,d0.w), d0
    beq.s   .echord_no
    cmpi.b  #1, d0
    bne.s   .echord_y
    lsr.b   #4, d1                          ; phase 1 -> +x
    bra.s   .echord_add
.echord_y:
    andi.b  #$0F, d1                        ; phase 2 -> +y
.echord_add:
    ext.w   d1
    add.w   d1, d3
.echord_no:
    bmi.s   .notbl
    cmpi.w  #96, d3
    bhs.s   .notbl
    move.w  d3, d0                          ; SCALE: quantize the effective note (c_note + table TSP + arp)
    bsr     snap_note
    move.w  d0, d3
    add.w   d3, d3
    movea.l note_base, a1                ; region PSG period table
    move.w  (a1,d3.w), c_period(a6)
.notbl:
    move.b  (ip_swp,a4), d3               ; SWP: per-tick pitch slide (signed period delta)
    beq.s   .noswp
    ext.w   d3
    add.w   c_period(a6), d3
    bgt.s   .swp1
    moveq   #1, d3                          ; clamp period 1..1023
    bra.s   .swpset
.swp1:
    cmpi.w  #1023, d3
    bls.s   .swpset
    move.w  #1023, d3
.swpset:
    move.w  d3, c_period(a6)
.noswp:
    move.b  c_estate(a6), d0              ; reload: the table-arp/chord path above clobbers d0
    beq     .e_done                        ; envelope idle -> the table already advanced; skip the envelope machine
    cmpi.b  #1, d0
    bne.s   .e_hold
    bsr     env_atk                        ; state 1 = attack (E may re-slope it per-channel)
    tst.b   d1
    bne.s   .a_ramp
    move.b  (ip_vol,a4), d1               ; ATK 0 -> instant to peak
    move.b  d1, c_vol(a6)
    move.b  #2, c_estate(a6)
    move.b  #0, c_ectr(a6)
    rts
.a_ramp:
    addq.b  #1, c_ectr(a6)                 ; one volume step per ATK ticks
    move.b  c_ectr(a6), d2
    cmp.b   d1, d2
    blo     .e_done
    move.b  #0, c_ectr(a6)
    move.b  c_vol(a6), d1
    addq.b  #1, d1
    move.b  (ip_vol,a4), d2
    cmp.b   d2, d1
    blo.s   .a_set
    move.b  d2, d1                          ; reached peak -> hold
    move.b  #2, c_estate(a6)
    move.b  #0, c_ectr(a6)
.a_set:
    move.b  d1, c_vol(a6)
    rts
.e_hold:
    cmpi.b  #2, d0
    bne.s   .e_decay
    move.b  (ip_hld,a4), d1               ; state 2 = hold
    cmpi.b  #$0F, d1
    beq     .e_done                        ; F = infinite
    tst.b   d1
    beq.s   .h_end                         ; 0 = no hold
    add.b   d1, d1                          ; HLD * 2 ticks
    addq.b  #1, c_ectr(a6)
    move.b  c_ectr(a6), d2
    cmp.b   d1, d2
    blo     .e_done
.h_end:
    move.b  #3, c_estate(a6)
    move.b  #0, c_ectr(a6)
    rts
.e_decay:
    bsr     env_dcy                        ; state 3 = decay (E may re-slope it per-channel)
    tst.b   d1
    bne.s   .d_ramp
    move.b  c_vol(a6), d1                 ; DCY 0 -> FAST decay: 4 volume levels per FRAME (~66ms 15->0),
    cmpi.b  #4, d1                          ;   a snappy percussion tail rather than a hard 1-frame cut
    bls.s   .d_fastcut
    subq.b  #4, d1
    move.b  d1, c_vol(a6)
    rts
.d_fastcut:
    move.b  #0, c_vol(a6)
    move.b  #0, c_estate(a6)
    rts
.d_ramp:
    addq.b  #1, c_ectr(a6)                 ; one step down per DCY ticks
    move.b  c_ectr(a6), d2
    cmp.b   d1, d2
    blo.s   .e_done
    move.b  #0, c_ectr(a6)
    move.b  c_vol(a6), d1
    beq.s   .d_off
    subq.b  #1, d1
    move.b  d1, c_vol(a6)
    bne.s   .e_done
.d_off:
    move.b  #0, c_estate(a6)
.e_done:
    rts

psg_xcap:                                 ; d0 = PSG env level (0-15) -> capped at the X-command level. clobbers d1/a1
    moveq   #0, d1
    move.b  c_track(a6), d1
    lea     lx_pvol, a1
    cmp.b   (a1,d1.w), d0
    bls.s   .xc_x                          ; level <= X -> keep
    move.b  (a1,d1.w), d0                  ; level > X -> cap at the X level
.xc_x:
    rts

; GROUP cluster: called at the PSG square's .fp_done (d1 = atten, d2 = final period, a6 = channel).
; T1 (track 6) snapshots its final period/level + this instrument's GROUP settings; T2 (7) / T3 (8)
; overwrite d1/d2 only while their bit in clu_claim remains owned by T1.
; Preserves a3/a5/a6/d5/d6 (the SCB pointers); modifies only d1/d2.
cluster_hook:
    movem.l d0/d3/d4/a1, -(sp)
    moveq   #0, d0
    move.b  c_track(a6), d0
    cmpi.b  #6, d0                          ; T1 = master -> snapshot
    bne    .chk_slave
    move.w  d2, clu_period
    moveq   #15, d3
    sub.b   d1, d3                          ; level = 15 - atten
    move.b  d3, clu_vol
    clr.b   clu_mode                        ; default OFF (also if T1 isn't a TONE)
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a1
    adda.w  d0, a1
    cmpi.b  #3, (i_type,a1)                ; TONE?
    bne    .chk_x
    move.b  (i_cluster,a1), clu_mode
    move.b  (i_crd1,a1), clu_rd1
    move.b  (i_crd2,a1), clu_rd2
.chk_x:
    movem.l (sp)+, d0/d3/d4/a1
    rts
.chk_slave:
    cmpi.b  #7, d0
    blo    .chk_x                          ; F1-F6 (not reached via .square anyway)
    cmpi.b  #8, d0
    bhi    .chk_x                          ; NO or beyond -> no group
    move.b  clu_mode, d3
    beq    .chk_x                          ; OFF -> slave plays its own note
    move.b  clu_claim, d4                  ; per-slave last-note-wins ownership
    cmpi.b  #7, d0
    bne.s   .chs_claim3
    btst    #0, d4
    beq    .chk_x                          ; T2 played explicitly after T1 claimed it
    bra.s   .chs_claimed
.chs_claim3:
    btst    #1, d4
    beq    .chk_x                          ; T3 played explicitly after T1 claimed it
.chs_claimed:
    cmpi.b  #7, d3                          ; CHORD -> nibble-driven pitch
    beq    .chk_chord
    subq.b  #7, d0                          ; d0: 0 = T2, 1 = T3
    moveq   #0, d4                          ; level = clu_vol - RD (clamp >=0)
    move.b  clu_vol, d4
    tst.b   d0
    bne    .chs_rd2
    sub.b   clu_rd1, d4
    bra    .chs_lvl
.chs_rd2:
    sub.b   clu_rd2, d4
.chs_lvl:
    bpl    .chs_mode
    moveq   #0, d4
.chs_mode:
    move.w  clu_period, d2                  ; derive the slave period from T1's final period
    cmpi.b  #1, d3
    beq    .m_uni1
    cmpi.b  #2, d3
    beq    .m_uni2
    cmpi.b  #3, d3
    beq    .m_fifth
    cmpi.b  #4, d3
    beq    .m_power
    cmpi.b  #5, d3
    beq    .m_oct1
    tst.b   d0                              ; mode 6 = OCTAVE2
    beq    .p_octup                        ;   T2 = octave up
    add.w   d2, d2                          ;   T3 = octave down
    bra    .p_clamp
.m_oct1:
    tst.b   d0
    beq    .p_octup                        ; T2 = octave up
    bra    .p_silent                       ; T3 unused
.m_power:
    tst.b   d0
    beq    .p_fifth                        ; T2 = fifth up
    bra    .p_octup                        ; T3 = octave up
.m_fifth:
    tst.b   d0
    beq    .p_fifth                        ; T2 = fifth up
    bra    .p_silent                       ; T3 unused
.m_uni1:
    tst.b   d0
    beq    .p_up1
    subq.w  #1, d2                          ; T3 = period - 1
    bra    .p_clamp
.m_uni2:
    tst.b   d0
    beq    .p_up2
    subq.w  #2, d2                          ; T3 = period - 2
    bra    .p_clamp
.p_up1:
    addq.w  #1, d2                          ; T2 = period + 1
    bra    .p_clamp
.p_up2:
    addq.w  #2, d2                          ; T2 = period + 2
    bra    .p_clamp
.p_octup:
    lsr.w   #1, d2                          ; period >> 1 = octave up
    bra    .p_clamp
.p_fifth:
    moveq   #0, d0                          ; period * 2 / 3 = a (just) fifth up
    move.w  d2, d0
    add.w   d0, d0
    divu.w  #3, d0
    move.w  d0, d2
    bra    .p_clamp
.chk_chord:                               ; d0 = track (7=T2 hi nibble, 8=T3 lo nibble)
    moveq   #0, d3
    move.b  clu_chord, d3
    cmpi.b  #7, d0
    bne    .cch_t3
    lsr.b   #4, d3                          ; T2 -> high nibble, uses RD1
    move.b  clu_rd1, d4
    bra    .cch_n
.cch_t3:
    andi.b  #$0F, d3                        ; T3 -> low nibble, uses RD2
    move.b  clu_rd2, d4
.cch_n:
    tst.b   d3
    beq    .p_silent                       ; nibble 0 -> voice off
    add.w   d3, d3                          ; semi_ratio[n] (word LUT)
    lea     semi_ratio, a1
    moveq   #0, d0
    move.w  (a1,d3.w), d0                   ; ratio (8.8)
    move.w  clu_period, d3
    mulu.w  d3, d0                          ; period * ratio
    lsr.l   #8, d0                          ; >> 8
    move.w  d0, d2                          ; slave period = period * 2^(-n/12)
    move.b  clu_vol, d3                     ; level = clu_vol - RD
    sub.b   d4, d3
    bpl    .cch_lv
    moveq   #0, d3
.cch_lv:
    move.b  d3, d4                          ; d4 = level for the shared tail
    bra    .p_clamp
.p_silent:
    moveq   #0, d4                          ; unused voice -> silent
.p_clamp:
    tst.w   d2                              ; clamp period 1..1023
    bgt    .pc_hi
    moveq   #1, d2
    bra    .pc_at
.pc_hi:
    cmpi.w  #1023, d2
    bls    .pc_at
    move.w  #1023, d2
.pc_at:
    moveq   #15, d1                          ; atten = 15 - level
    sub.b   d4, d1
    movem.l (sp)+, d0/d3/d4/a1
    rts

; Gate one track without changing its sequencer/envelope state. Shadows are updated to the
; actual silent hardware state, so an unmute naturally re-emits the current PSG level or FM key.
compose_muted_ch:                         ; a6=ch; a3/d6=PSG buf; a5/d5=YM buf
    cmpi.b  #1, c_type(a6)
    beq.s   .cmc_fm
    cmpi.b  #15, c_shadowa(a6)
    beq.s   .cmc_ret
    move.b  #15, c_shadowa(a6)
    move.b  c_psgv(a6), d0
    ori.b   #15, d0
    move.b  d0, (a3)+
    addq.b  #1, d6
    rts
.cmc_fm:
    tst.b   c_kshadow(a6)
    beq.s   .cmc_ret
    clr.b   c_kshadow(a6)
    move.b  #0, (a5)+
    move.b  #$28, (a5)+
    move.b  c_ymkey(a6), (a5)+
    addq.w  #1, d5
.cmc_ret:
    rts

compose_ch:                               ; a6=ch; a3/d6=PSG buf; a5/d5=YM buf
    move.b  c_type(a6), d0
    beq.s   .square
    cmpi.b  #2, d0
    beq     compose_noise
    bra     compose_fm
.square:
    move.b  c_tvol(a6), d0                ; live table VOL ($FF = none) overrides the envelope
    cmpi.b  #$FF, d0
    bne.s   .sq_tv
    move.b  c_vol(a6), d0
.sq_tv:
    bsr     psg_xcap                       ; X command: cap the PSG level (clobbers d1/a1)
    moveq   #15, d1
    sub.b   d0, d1                        ; attenuation = 15 - volume
    lea     instrum, a4                    ; a4 = instrum[c_instr] once for tremolo + vibrato
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a4
    bsr     psg_tremolo                   ; d1 += tremolo LFO (a4 = instrument)
    move.w  c_period(a6), d2
    bsr     psg_vibrato                   ; d2 += vibrato LFO (a4 = instrument; preserves d1)
    moveq   #0, d0                          ; F/P fine pitch -> period. SUBTRACT: a bigger SN76489
    move.b  c_track(a6), d0                 ;   period = a LOWER note, so +pfine must shorten the
    lea     c_pfine, a1                      ;   period to raise pitch -- same direction as FM's F-num
    move.b  (a1,d0.w), d0
    ext.w   d0
    sub.w   d0, d2
    moveq   #0, d0                          ; L: portamento glide offset (period units, ramps to 0)
    move.b  c_track(a6), d0
    add.w   d0, d0
    lea     c_slide, a1
    sub.w   (a1,d0.w), d2
    cmpi.b  #$FF, c_tbl(a6)                 ; C command (PSG): plain note only -- env_ch already
    bne.s   .fp_clamp                       ;   applies the chord on table notes (avoid double)
    moveq   #0, d0
    move.b  c_track(a6), d0
    lea     c_chord, a1
    moveq   #0, d3
    move.b  (a1,d0.w), d3                  ; packed (x<<4)|y
    beq.s   .fp_clamp
    lea     c_cphase, a1
    move.b  (a1,d0.w), d0                  ; arp phase
    beq.s   .fp_clamp                       ; phase 0 -> +0
    cmpi.b  #1, d0
    bne.s   .fc_y
    lsr.b   #4, d3                          ; phase 1 -> +x
    bra.s   .fc_off
.fc_y:
    andi.b  #$0F, d3                        ; phase 2 -> +y
.fc_off:
    moveq   #0, d0
    move.b  c_note(a6), d0
    add.w   d3, d0                          ; offset note = note + arp offset
    cmpi.w  #96, d0
    bhs.s   .fp_clamp                       ; out of range -> no arp this tick
    bsr     snap_note                      ; SCALE: quantize the arp note AND the base ref (below), so the arp
    add.w   d0, d0                          ;   lands on a scale note and the period delta stays consistent
    movea.l note_base, a1
    move.w  (a1,d0.w), d0                  ; period[snapped arp note]
    move.w  d0, -(sp)
    moveq   #0, d0
    move.b  c_note(a6), d0
    bsr     snap_note
    add.w   d0, d0
    movea.l note_base, a1
    move.w  (a1,d0.w), d3                  ; period[snapped base note]
    move.w  (sp)+, d0
    sub.w   d3, d0                          ; delta = arp period - base period
    add.w   d0, d2
.fp_clamp:
    tst.w   d2                              ; clamp period to [1, 1023]
    bgt.s   .fp_hi
    moveq   #1, d2
    bra.s   .fp_done
.fp_hi:
    cmpi.w  #1023, d2
    bls.s   .fp_done
    move.w  #1023, d2
.fp_done:
    bsr     cluster_hook                   ; GROUP: T1 snapshot / T2-T3 period+vol override
    cmp.w   c_shadowp(a6), d2
    beq.s   .sp
    move.w  d2, c_shadowp(a6)
    move.b  c_psgt(a6), d3
    move.b  d2, d0
    andi.b  #$0F, d0
    or.b    d0, d3
    move.b  d3, (a3)+
    addq.b  #1, d6
    move.w  d2, d0
    lsr.w   #4, d0
    andi.w  #$003F, d0
    move.b  d0, (a3)+
    addq.b  #1, d6
.sp:
    cmp.b   c_shadowa(a6), d1
    beq.s   .sa
    move.b  d1, c_shadowa(a6)
    move.b  c_psgv(a6), d3
    or.b    d1, d3
    move.b  d3, (a3)+
    addq.b  #1, d6
.sa:
    rts

; PSG noise compose: control byte ($E0|mode from c_period) + vol ($F0|atten)
compose_noise:                            ; a6=ch; a3/d6=PSG buf
    move.b  c_tvol(a6), d0                ; live table VOL ($FF = none) overrides the envelope
    cmpi.b  #$FF, d0
    bne.s   .no_tv
    move.b  c_vol(a6), d0
.no_tv:
    bsr     psg_xcap                       ; X command: cap the PSG level (clobbers d1/a1)
    moveq   #15, d1
    sub.b   d0, d1
    move.w  c_period(a6), d2
    cmp.w   c_shadowp(a6), d2
    beq.s   .nv
    move.w  d2, c_shadowp(a6)
    move.b  c_psgt(a6), d3                ; $E0
    move.b  d2, d0
    andi.b  #$07, d0                       ; noise mode 0-7
    or.b    d0, d3
    move.b  d3, (a3)+
    addq.b  #1, d6
.nv:
    cmp.b   c_shadowa(a6), d1
    beq.s   .nd
    move.b  d1, c_shadowa(a6)
    move.b  c_psgv(a6), d3                ; $F0
    or.b    d1, d3
    move.b  d3, (a3)+
    addq.b  #1, d6
.nd:
    move.w  c_period(a6), d0             ; rate 3 = pitched: steal T3 (chan 2) for the noise pitch
    andi.w  #3, d0                        ; (c_period is a WORD; the 3-bit noise control is its low byte)
    cmpi.w  #3, d0
    bne.s   .nret
    moveq   #0, d0
    move.b  c_note(a6), d0
    cmpi.w  #96, d0
    bhs.s   .nret                         ; no valid note yet -> leave T3 alone
    add.w   d0, d0
    movea.l note_base, a1                ; region PSG period table
    move.w  (a1,d0.w), d2                ; T3 period = notetable[note]
    move.b  d2, d3
    andi.b  #$0F, d3
    ori.b   #$C0, d3                     ; channel 2 tone latch + low nibble
    move.b  d3, (a3)+
    addq.b  #1, d6
    move.w  d2, d3
    lsr.w   #4, d3
    andi.w  #$3F, d3
    move.b  d3, (a3)+
    addq.b  #1, d6
    move.b  #$DF, (a3)+                  ; mute T3's own tone ($D0 vol latch | 15 = silent)
    addq.b  #1, d6
.nret:
    rts

; add the instrument's vibrato to a square period. VIB = (speed<<4)|depth; the LFO
; phase (c_modph) advances by speed each tick, indexing a 16-step signed sine.
; SMSGGDJ-style vibrato: triangle LFO on the period, phase += speed*4, 32 steps,
; depth -> exponential amplitude (vib_amp), delta = +-amp period units.
psg_vibrato:                              ; a6=ch, a4=instrument, d2=period (in/out); preserves d1
    moveq   #0, d0
    move.b  (ip_vib,a4), d0
    move.w  d0, d3
    andi.w  #$0F, d3                        ; depth index
    beq.s   .vret                          ; depth 0 = off
    lea     vib_amp, a1
    move.b  (a1,d3.w), d3                  ; exponential amplitude 0..60
    andi.w  #$F0, d0
    lsr.w   #2, d0                          ; speed * 4
    add.b   d0, c_modph(a6)               ; advance LFO phase
    moveq   #0, d0
    move.b  c_modph(a6), d0
    lsr.w   #3, d0
    andi.w  #$1F, d0                        ; step 0-31
    lea     vib_tri, a1
    move.b  (a1,d0.w), d0                  ; signed triangle -16..+16
    ext.w   d0
    muls.w  d3, d0                          ; amp * tri
    asr.w   #4, d0                          ; / 16 -> +-amp period units
    add.w   d0, d2
.vret:
    rts
vib_amp:    dc.b 0,1,2,3,4,5,6,8,10,13,17,22,28,36,46,60   ; SMSGGDJ exponential depth curve
vib_tri:    dc.b 0,2,4,6,8,10,12,14,16,14,12,10,8,6,4,2     ; 32-step signed triangle (x16)
            dc.b 0,-2,-4,-6,-8,-10,-12,-14,-16,-14,-12,-10,-8,-6,-4,-2
    even

; add the instrument's tremolo to a square attenuation (d1, 0=loud..15=silent).
; TRM = (speed<<4)|depth; own LFO phase (c_modph2). Preserves d2.
; SMSGGDJ-style tremolo: a one-directional triangular volume DIP (never louder
; than peak), phase += speed*4, 32 steps, dip = depth*tri(0..16..0)/16 (max = depth).
psg_tremolo:                              ; a6=ch, a4=instrument, d1=attenuation (in/out)
    moveq   #0, d0
    move.b  (ip_trm,a4), d0
    move.w  d0, d3
    andi.w  #$0F, d3                        ; depth
    beq.s   .tret                          ; depth 0 = off
    andi.w  #$F0, d0
    lsr.w   #2, d0                          ; speed * 4
    add.b   d0, c_modph2(a6)              ; advance LFO phase
    moveq   #0, d0
    move.b  c_modph2(a6), d0
    lsr.w   #3, d0
    andi.w  #$1F, d0                        ; step 0-31
    cmpi.w  #16, d0                        ; triangle 0 -> 16 -> 0 (peak dip at step 16)
    blo.s   .tup
    neg.w   d0
    addi.w  #32, d0
.tup:
    mulu.w  d3, d0                          ; depth * tri
    lsr.w   #4, d0                          ; dip = depth*tri/16  (0..depth)
    add.w   d0, d1                          ; dip volume = raise attenuation
    cmpi.w  #15, d1
    bls.s   .tret
    moveq   #15, d1                          ; clamp to silent
.tret:
    rts

; FM compose: emit YM writes (part,reg,value triples) into a5, count in d5
compose_fm:                               ; a6=ch; a5=YM ptr; d5=triple count
    moveq   #0, d0                          ; Q command: live $B0 (ALGO+FB) override for this channel?
    move.b  c_track(a6), d0
    lea     lq_dirty, a4
    tst.b   (a4,d0.w)
    beq.s   .cf_noq
    move.b  #0, (a4,d0.w)
    move.b  c_ympart(a6), (a5)+            ; emit $B0 + chreg = lq_b0[track] (morph the live timbre)
    move.b  #$B0, d1
    add.b   c_ymchreg(a6), d1
    move.b  d1, (a5)+
    lea     lq_b0, a4
    move.b  (a4,d0.w), (a5)+
    addq.w  #1, d5
.cf_noq:
    moveq   #0, d0                          ; X command: live carrier volume -> recompute carrier $40
    move.b  c_track(a6), d0
    lea     lx_dirty, a4
    tst.b   (a4,d0.w)
    beq.s   .cf_nox
    move.b  #0, (a4,d0.w)
    lea     lx_vol, a4
    move.b  (a4,d0.w), d1
    lea     c_rtdrop, a4                   ; R decay: extra carrier attenuation (cumulative per re-strike)
    sub.b   (a4,d0.w), d1
    bpl.s   .cf_xtl
    moveq   #0, d1
.cf_xtl:
    bsr     emit_x_tl
.cf_nox:
    move.b  c_tvol(a6), d1                ; table VOL column -> carrier TL (overrides X; per tick)
    cmpi.b  #$FF, d1
    beq.s   .cf_notvol
    bsr     emit_x_tl
.cf_notvol:
    moveq   #0, d0                          ; O command: live $B4 (pan / AMS / FMS)
    move.b  c_track(a6), d0
    lea     lo_dirty, a4
    tst.b   (a4,d0.w)
    beq.s   .cf_noo
    move.b  #0, (a4,d0.w)
    move.b  c_ympart(a6), (a5)+
    move.b  #$B4, d1
    add.b   c_ymchreg(a6), d1
    move.b  d1, (a5)+
    lea     lo_b4, a4
    move.b  (a4,d0.w), (a5)+
    addq.w  #1, d5
.cf_noo:
    moveq   #0, d0                          ; U command: live modulator TL offset -> recompute mod $40
    move.b  c_track(a6), d0
    lea     lu_dirty, a4
    tst.b   (a4,d0.w)
    beq.s   .cf_nou
    move.b  #0, (a4,d0.w)
    lea     lu_off, a4
    move.b  (a4,d0.w), d1
    bsr     emit_u_tl
.cf_nou:
    move.b  c_trig(a6), d0                  ; on a note trigger, emit this channel's operator patch
    beq     .nochg                          ;   (1 patch/tick, only if the SCB has room -- else defer)
    moveq   #0, d0
    move.b  c_track(a6), d0
    move.b  c_instr(a6), d1                 ; the note's own instrument
    lea     pshadow, a4
    cmp.b   (a4,d0.w), d1
    beq.s   .cf_keys                        ; that patch already loaded on this channel -> just key
    cmpi.b  #MAXPATCH, patch_done           ; already emitted MAXPATCH patches this tick? -> defer (retry next)
    bhs     .cf_defer
    cmpi.w  #PATCH_CAP, d5
    bhi     .cf_defer
    move.b  d1, (a4,d0.w)                   ; pshadow[track] = instrument loaded (Y or own); a later plain
    addq.b  #1, patch_done                  ;   note then has pshadow != c_instr -> re-patches = Y reverts
    bsr     emit_ch_patch                   ; d1 = chosen instrument's operator patch (before key-on)
    bra.s   .cf_emit
.cf_keys:
    bsr     emit_s_ssg                      ; same patch: apply/restore only the selected $9x registers
    cmpi.w  #YM_CAP, d5
    bhi     .cf_defer
.cf_emit:
    move.b  #0, c_trig(a6)
    bsr     init_psweep                    ; (re)load this instrument's pitch-sweep offset on the trigger
    move.b  #0, (a5)+                       ; key-off: part0, $28, ymkey
    move.b  #$28, (a5)+
    move.b  c_ymkey(a6), (a5)+
    addq.w  #1, d5
    bsr     ch_freq_send                   ; effective note (+ chord arp + fine) -> emit $A4/$A0
    moveq   #0, d0                          ; hold the key-on until every channel has prepared its patch/pitch
    move.b  c_track(a6), d0
    bset    d0, fm_keypend
    move.b  #1, c_kshadow(a6)
    rts
.cf_defer:
    rts                                     ; c_trig stays set -> retry next tick (no key-on yet)
.nochg:
    bsr     emit_s_ssg                      ; S on a rest/TABLE row can reshape the currently sounding note
    cmpi.b  #2, c_track(a6)               ; F3: a BASE/MODE edit re-emits the patch live (no re-key)
    bne.s   .nrepatch
    tst.b   perc_repatch
    beq.s   .nrepatch
    cmpi.b  #MAXPATCH, patch_done            ; respect the MAXPATCH/tick + SCB budget
    bhs.s   .nrepatch
    cmpi.w  #PATCH_CAP, d5
    bhi.s   .nrepatch
    addq.b  #1, patch_done
    move.b  #0, perc_repatch
    move.b  c_instr(a6), d1
    bsr     emit_ch_patch
.nrepatch:
    tst.b   c_keyon(a6)                     ; per-tick FM-freq re-send: only while the note is on
    beq.s   .nofreqres
    tst.b   c_psweep(a6)                    ; ...pitch sweep active -> re-send (it decays the pitch each tick)
    bne.s   .dofreqres
    cmpi.b  #$FF, c_tbl(a6)                 ; ...or a macro table is running (its TSP column arps the note;
    bne.s   .dofreqres                      ;   ch_freq_send diffs vs the pitch shadow, so it only emits on change)
    moveq   #0, d0                          ; ...or a pitch-mod (chord or bend) is active
    move.b  c_track(a6), d0
    lea     c_chord, a4
    tst.b   (a4,d0.w)
    bne.s   .dofreqres
    lea     c_bend, a4
    tst.b   (a4,d0.w)
    bne.s   .dofreqres
    add.w   d0, d0                          ; track*2 -> c_slide (word): an L glide is active -> re-send too
    lea     c_slide, a4
    tst.w   (a4,d0.w)
    beq.s   .nofreqres
.dofreqres:
    cmpi.w  #YM_CAP, d5                      ; SCB headroom -> drop this tick's re-send if full
    bhi.s   .nofreqres
    bsr     ch_freq_send
.nofreqres:
    move.b  c_keyon(a6), d0               ; key state changed (e.g. stop -> off)?
    cmp.b   c_kshadow(a6), d0
    beq.s   .done
    move.b  d0, c_kshadow(a6)
    move.b  #0, (a5)+
    move.b  #$28, (a5)+
    move.b  c_ymkey(a6), d3
    tst.b   d0
    beq.s   .off
    ori.b   #$F0, d3                        ; key-on
.off:
    move.b  d3, (a5)+
    addq.w  #1, d5
.done:
    rts

; Resolve an instrument number to the FM patch record that supplies channel/operator
; parameters. PERC owns its frequencies, MUL/DT overrides, HLD, table and FSWP, but
; every ordinary FM patch value comes from its BASE instrument. d0.b = instrument;
; returns a1 = effective patch, preserving all registers except d0/a1.
fm_patch_ptr_a1:
    andi.w  #$00FF, d0
    cmpi.w  #NINSTR, d0
    blo.s   .fpp_slot
    moveq   #NINSTR-1, d0
.fpp_slot:
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a1
    adda.w  d0, a1
    cmpi.b  #5, (i_type,a1)
    bne.s   .fpp_done
    moveq   #0, d0
    move.b  (i_pbase,a1), d0
    cmpi.w  #NINSTR, d0
    blo.s   .fpp_base
    moveq   #NINSTR-1, d0
.fpp_base:
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a1
    adda.w  d0, a1
.fpp_done:
    rts

flush_fm_keyons:                          ; append prepared F1-F6 $28 writes consecutively at the SCB tail
    moveq   #0, d4
    move.b  fm_keypend, d4
    beq.s   .ffk_ret
    clr.b   fm_keypend
    lea     ch_state, a6
    moveq   #0, d0                          ; physical FM track 0..5
.ffk_loop:
    btst    d0, d4
    beq.s   .ffk_next
    move.b  #0, (a5)+                       ; key-on: part 0, register $28
    move.b  #$28, (a5)+
    move.b  c_ymkey(a6), d3
    tst.b   ch3_spc                        ; PERC special mode keys only its selected F3 operators
    beq.s   .ffk_all
    cmpi.b  #2, d0
    bne.s   .ffk_all
    moveq   #0, d1
    move.b  perc_keys, d1                  ; editor/storage bits are OP1,OP3,OP2,OP4
    lea     perc_keymap, a1                ; $28 key bits are logical OP1,OP2,OP3,OP4
    move.b  (a1,d1.w), d1
    lsl.b   #4, d1
    or.b    d1, d3
    bra.s   .ffk_write
.ffk_all:
    ori.b   #$F0, d3
.ffk_write:
    move.b  d3, (a5)+
    addq.w  #1, d5
.ffk_next:
    lea     CHSIZE(a6), a6
    addq.w  #1, d0
    cmpi.w  #6, d0
    bne.s   .ffk_loop
.ffk_ret:
    rts

; Append channel a6's full FM operator patch (operators $30-$90 + $B0/$B4) into the SCB at (a5)+,
; advancing the triple count d5. Channel-aware: emits to c_ympart / (reg + c_ymchreg), reads c_instr.
emit_ch_patch:                              ; d1 = instrument # to patch from (caller passes c_instr)
    movem.l d1-d4/d6/a3-a4, -(sp)
    moveq   #0, d0
    move.b  d1, d0
    bsr     fm_patch_ptr_a1
    movea.l a1, a3                          ; a3 = patch source (PERC resolves through BASE)
    moveq   #0, d6                          ; operator slot 0..3 (register order)
.ecp_op:
    move.w  d6, d4                          ; param base = i_op + slot*FM_NPARM
    mulu.w  #FM_NPARM, d4
    addi.w  #i_op, d4
    move.w  d6, d2                          ; reg offset = slot*4 + channel reg
    lsl.w   #2, d2
    moveq   #0, d1
    move.b  c_ymchreg(a6), d1
    add.w   d1, d2
    move.b  (1,a3,d4.w), d1                 ; $30: (DT<<4)|MUL
    lsl.b   #4, d1
    move.b  (0,a3,d4.w), d0
    or.b    d1, d0
    move.b  #$30, d3
    bsr     .ecp_emit
    move.b  (2,a3,d4.w), d0                 ; $40: TL (+ carrier VOL attenuation)
    moveq   #0, d1
    move.b  (i_algo,a3), d1
    andi.w  #7, d1
    lea     carrier_mask, a4
    btst    d6, (a4,d1.w)
    beq.s   .ecp_nov
    moveq   #15, d1
    sub.b   (i_vol,a3), d1
    lsl.b   #3, d1
    add.b   d1, d0
    cmpi.b  #127, d0
    bls.s   .ecp_nov
    moveq   #127, d0
.ecp_nov:
    move.b  #$40, d3
    bsr     .ecp_emit
    move.b  (3,a3,d4.w), d1                 ; $50: (RS<<6)|AR
    lsl.b   #6, d1
    move.b  (4,a3,d4.w), d0
    or.b    d1, d0
    moveq   #0, d1                          ; E command: carrier AR = 31-2x while c_eatk is set
    move.b  (i_algo,a3), d1                 ;   (x = attack "ticks/step", 0 = instant -- mirrors the PSG)
    andi.w  #7, d1
    lea     carrier_mask, a4
    btst    d6, (a4,d1.w)
    beq.s   .ecp_noea
    moveq   #0, d1
    move.b  c_track(a6), d1
    lea     c_eatk, a4
    move.b  (a4,d1.w), d1
    cmpi.b  #$FF, d1
    beq.s   .ecp_noea
    add.b   d1, d1
    neg.b   d1
    addi.b  #31, d1                          ; 31, 29 .. 1
    andi.b  #%11000000, d0                  ; keep RS
    or.b    d1, d0
.ecp_noea:
    move.b  #$50, d3
    bsr     .ecp_emit
    move.b  (5,a3,d4.w), d1                 ; $60: (AM<<7)|D1R (SSG is packed in bits 7-4)
    andi.b  #1, d1
    lsl.b   #7, d1
    move.b  (6,a3,d4.w), d0
    or.b    d1, d0
    move.b  #$60, d3
    bsr     .ecp_emit
    move.b  (7,a3,d4.w), d0                 ; $70: D2R
    move.b  #$70, d3
    bsr     .ecp_emit
    move.b  (9,a3,d4.w), d1                 ; $80: (SL<<4)|RR
    lsl.b   #4, d1
    move.b  (8,a3,d4.w), d0
    or.b    d1, d0
    moveq   #0, d1                          ; E command: carrier RR = 15-y (min 1) while c_edcy is set
    move.b  (i_algo,a3), d1
    andi.w  #7, d1
    lea     carrier_mask, a4
    btst    d6, (a4,d1.w)
    beq.s   .ecp_noed
    moveq   #0, d1
    move.b  c_track(a6), d1
    lea     c_edcy, a4
    move.b  (a4,d1.w), d1
    cmpi.b  #$FF, d1
    beq.s   .ecp_noed
    neg.b   d1
    addi.b  #15, d1                          ; 15 .. 0
    bne.s   .ecp_edok
    moveq   #1, d1                           ; RR 0 = never releases -> floor at 1
.ecp_edok:
    andi.b  #%11110000, d0                  ; keep SL
    or.b    d1, d0
.ecp_noed:
    move.b  #$80, d3
    bsr     .ecp_emit
    move.b  (5,a3,d4.w), d0                 ; $90: SSG-EG shape 8-F, or 0 to clear stale SSG
    lsr.b   #4, d0
    cmpi.b  #8, d0
    bhs.s   .ecp_ssgok
    moveq   #0, d0
.ecp_ssgok:
    moveq   #0, d1                         ; an active S command overrides this logical operator only
    lea     ssg_opbit, a4                  ; storage slots are OP1,OP3,OP2,OP4; mask bits are OP1..OP4
    move.b  (a4,d6.w), d1
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_ssgmask, a4
    btst    d1, (a4,d3.w)
    beq.s   .ecp_ssgemit
    lea     c_ssgmode, a4
    move.b  (a4,d3.w), d0
.ecp_ssgemit:
    move.b  #$90, d3
    bsr     .ecp_emit
    addq.w  #1, d6
    cmpi.w  #4, d6
    bne     .ecp_op
    moveq   #0, d0                         ; a full patch resolves every pending SSG-EG register write
    move.b  c_track(a6), d0
    lea     c_ssgdirty, a4
    clr.b   (a4,d0.w)
    moveq   #0, d2                          ; $B0: (FB<<3)|ALGO -- reg = $B0 + channel reg
    move.b  c_ymchreg(a6), d2
    move.b  (i_fb,a3), d1
    lsl.b   #3, d1
    move.b  (i_algo,a3), d0
    or.b    d1, d0
    move.b  #$B0, d3
    bsr     .ecp_emit
    move.b  (i_pan,a3), d0                  ; $B4: (pan<<6)|(AMS<<4)|FMS
    lsl.b   #6, d0
    move.b  (i_ams,a3), d1
    andi.b  #3, d1
    lsl.b   #4, d1
    or.b    d1, d0
    move.b  (i_fms,a3), d1
    andi.b  #7, d1
    or.b    d1, d0
    move.b  #$B4, d3
    bsr     .ecp_emit
    movem.l (sp)+, d1-d4/d6/a3-a4
    rts
.ecp_emit:                                  ; emit triple (c_ympart, d3+d2, d0) -> (a5)+, d5++
    move.b  c_ympart(a6), (a5)+
    move.b  d3, d1
    add.b   d2, d1
    move.b  d1, (a5)+
    move.b  d0, (a5)+
    addq.w  #1, d5
    rts

; Emit the FM S command's pending per-operator $9x changes without repushing a 30-write patch.
; Active command values come from c_ssgmask/c_ssgmode; operators removed from the mask restore
; the currently selected FM instrument's stored shape. Non-FM instruments discard the live state
; and invalidate pshadow so the next genuine FM note must restore a complete patch.
emit_s_ssg:                                ; a6=channel, a5/d5=YM stream; preserves compose scratch
    movem.l d0-d4/d6/a1-a4, -(sp)
    moveq   #0, d4
    move.b  c_track(a6), d4
    lea     c_ssgdirty, a4
    moveq   #0, d6
    move.b  (a4,d4.w), d6
    beq     .ess_done
    moveq   #0, d0
    move.b  c_instr(a6), d0
    cmpi.b  #NINSTR, d0
    bhs     .ess_invalid
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a3
    adda.w  d0, a3
    tst.b   (i_type,a3)                    ; only a genuine FM instrument owns SSG-EG fields
    bne.s   .ess_invalid
    moveq   #0, d3                         ; operator storage slot: OP1,OP3,OP2,OP4
.ess_op:
    moveq   #0, d2                         ; convert storage slot to the user's logical OP1..OP4 mask bit
    lea     ssg_opbit, a4
    move.b  (a4,d3.w), d2
    btst    d2, d6
    beq.s   .ess_next
    cmpi.w  #YM_CAP, d5                    ; leave this and later bits dirty if the stream is already full
    bhi.s   .ess_save
    move.w  d3, d1                         ; instrument's stored fallback shape for this operator
    mulu.w  #FM_NPARM, d1
    move.b  (i_op+5,a3,d1.w), d0
    lsr.b   #4, d0
    cmpi.b  #8, d0
    bhs.s   .ess_defaultok
    moveq   #0, d0
.ess_defaultok:
    lea     c_ssgmask, a4                  ; selected by S -> replace fallback with the command's mode
    btst    d2, (a4,d4.w)
    beq.s   .ess_value
    lea     c_ssgmode, a4
    move.b  (a4,d4.w), d0
.ess_value:
    bclr    d2, d6                         ; this logical operator will be resolved by the following write
    move.b  c_ympart(a6), (a5)+
    move.w  d3, d1
    lsl.w   #2, d1
    addi.w  #$90, d1
    moveq   #0, d2
    move.b  c_ymchreg(a6), d2
    add.w   d2, d1
    move.b  d1, (a5)+
    move.b  d0, (a5)+
    addq.w  #1, d5
.ess_next:
    addq.w  #1, d3
    cmpi.w  #4, d3
    bne.s   .ess_op
.ess_save:
    lea     c_ssgdirty, a4
    move.b  d6, (a4,d4.w)
    bra.s   .ess_done
.ess_invalid:
    clr.b   (a4,d4.w)                      ; a4 still addresses c_ssgdirty
    lea     c_ssgmask, a4
    clr.b   (a4,d4.w)
    lea     pshadow, a4                    ; KIT/WAVE/PERC may have bypassed FM patching entirely
    move.b  #$FF, (a4,d4.w)
.ess_done:
    movem.l (sp)+, d0-d4/d6/a1-a4
    rts

ssg_opbit: dc.b 0, 2, 1, 3                 ; register slots OP1,OP3,OP2,OP4 -> logical mask bits
    even

; X command helper: emit the channel's carrier $40 (TL) with live volume d1 (0-15).
; carrier TL = stored TL + (15-vol)*8, clamped 127. a6=ch, a5/d5=SCB.
emit_x_tl:
    movem.l d1-d4/d6/a3-a4, -(sp)
    moveq   #0, d0
    move.b  c_instr(a6), d0
    bsr     fm_patch_ptr_a1
    movea.l a1, a3                          ; PERC volume operates on BASE carriers/TLs
    moveq   #15, d4
    sub.b   d1, d4
    lsl.b   #3, d4                          ; d4 = atten = (15-vol)*8
    moveq   #0, d6
.ext_op:
    moveq   #0, d0                          ; carrier in this algorithm?
    move.b  (i_algo,a3), d0
    andi.w  #7, d0
    lea     carrier_mask, a4
    btst    d6, (a4,d0.w)
    beq.s   .ext_next
    move.w  d6, d2                          ; param base = i_op + slot*FM_NPARM
    mulu.w  #FM_NPARM, d2
    addi.w  #i_op, d2
    move.b  (2,a3,d2.w), d0                 ; carrier TL + atten, clamp 127
    add.b   d4, d0
    cmpi.b  #127, d0
    bls.s   .ext_clamp
    moveq   #127, d0
.ext_clamp:
    move.b  c_ympart(a6), (a5)+
    move.w  d6, d2                          ; reg = $40 + slot*4 + chreg
    lsl.w   #2, d2
    move.b  c_ymchreg(a6), d3
    add.b   d3, d2
    move.b  #$40, d3
    add.b   d2, d3
    move.b  d3, (a5)+
    move.b  d0, (a5)+
    addq.w  #1, d5
.ext_next:
    addq.w  #1, d6
    cmpi.w  #4, d6
    bne     .ext_op
    movem.l (sp)+, d1-d4/d6/a3-a4
    rts

; U command helper: emit the channel's modulator $40 (TL) = stored TL + offset d1, clamp 127.
emit_u_tl:
    movem.l d1-d4/d6/a3-a4, -(sp)
    moveq   #0, d0
    move.b  c_instr(a6), d0
    bsr     fm_patch_ptr_a1
    movea.l a1, a3                          ; PERC brightness operates on BASE modulators/TLs
    move.b  d1, d4                          ; d4 = TL offset
    moveq   #0, d6
.eut_op:
    moveq   #0, d0                          ; modulator (NOT a carrier) in this algorithm?
    move.b  (i_algo,a3), d0
    andi.w  #7, d0
    lea     carrier_mask, a4
    btst    d6, (a4,d0.w)
    bne.s   .eut_next
    move.w  d6, d2
    mulu.w  #FM_NPARM, d2
    addi.w  #i_op, d2
    move.b  (2,a3,d2.w), d0
    add.b   d4, d0
    cmpi.b  #127, d0
    bls.s   .eut_clamp
    moveq   #127, d0
.eut_clamp:
    move.b  c_ympart(a6), (a5)+
    move.w  d6, d2
    lsl.w   #2, d2
    move.b  c_ymchreg(a6), d3
    add.b   d3, d2
    move.b  #$40, d3
    add.b   d2, d3
    move.b  d3, (a5)+
    move.b  d0, (a5)+
    addq.w  #1, d5
.eut_next:
    addq.w  #1, d6
    cmpi.w  #4, d6
    bne     .eut_op
    movem.l (sp)+, d1-d4/d6/a3-a4
    rts

; dispatch: F3 running a PERC instrument -> CH3 special-mode 4-frequency emit; everything else -> fm_freq_send.
ch_freq_send:
    cmpi.b  #2, c_track(a6)               ; F3 = track 2?
    bne     fm_freq_send
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a4
    cmpi.b  #5, (i_type,a4,d0.w)         ; PERC on F3?
    bne.s   .cfs_norm
    st      ch3_spc                        ; CH3 special mode on
    bra     perc_freq_send
.cfs_norm:
    clr.b   ch3_spc                        ; F3 not PERC -> special mode off
    clr.b   csm_rate                       ; switching to an ordinary F3 voice disarms CSM
    bra     fm_freq_send
; F3 PERC note routing. a6=ch, d2=note. FIXED: (re)load the stored cluster, key all four. PITCHED: op1=note,
; op2=note+C.hi, op3=note+C.lo (a 0 nibble skips that voice); op4 (table TSP) handled elsewhere.
perc_note_route:
    cmpi.b  #2, c_track(a6)
    bne     .pnr_ret
    movem.l d0-d7/a0-a2, -(sp)
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a0
    adda.w  d0, a0
    cmpi.b  #5, (i_type,a0)
    bne     .pnr_pop
    tst.b   (i_pmode,a0)
    bne.s   .pnr_pitched
    move.b  c_instr(a6), d0                ; FIXED: (re)load the stored cluster on a new patch
    cmp.b   perc_ld, d0
    beq.s   .pnr_fk
    move.b  d0, perc_ld
    lea     (i_op,a0), a1
    lea     perc_live, a2
    move.w  (a1), (a2)+
    move.w  (FM_NPARM,a1), (a2)+
    move.w  (2*FM_NPARM,a1), (a2)+
    move.w  (3*FM_NPARM,a1), (a2)+
.pnr_fk:
    move.b  #$0F, perc_keys
    bra.s   .pnr_pop
.pnr_pitched:
    move.b  #$FF, perc_ld                  ; pitched: perc_live is note-driven, not the stored cluster
    move.l  #$FFFFFFFF, perc_note          ; all display notes off until set below
    move.w  d2, d6                          ; d6 = note (survives fm_freq)
    moveq   #1, d7                          ; perc_keys: op0 (root) always
    lea     perc_live, a2
    move.w  d6, d0
    bsr     perc_note_fnum                 ; op0 = note
    move.w  d3, (a2)
    move.b  d6, perc_note                  ; display: op0 = root
    moveq   #0, d0                          ; C offsets from c_chord[track]
    move.b  c_track(a6), d0
    lea     c_chord, a1
    move.b  (a1,d0.w), d5
    tst.b   d5
    beq.s   .pnr_pk
    move.b  d5, d0                          ; op1 = note + hi nibble (skip if 0)
    lsr.b   #4, d0
    beq.s   .pnr_lo
    ext.w   d0
    add.w   d6, d0
    move.b  d0, perc_note+1
    bsr     perc_note_fnum
    move.w  d3, (2,a2)
    bset    #1, d7
.pnr_lo:
    moveq   #$0F, d0                        ; op2 = note + lo nibble (skip if 0)
    and.b   d5, d0
    beq.s   .pnr_pk
    ext.w   d0
    add.w   d6, d0
    move.b  d0, perc_note+2
    bsr     perc_note_fnum
    move.w  d3, (4,a2)
    bset    #2, d7
.pnr_pk:
    move.b  d7, perc_keys
.pnr_pop:
    movem.l (sp)+, d0-d7/a0-a2
.pnr_ret:
    rts
perc_note_fnum:                           ; d0 = note -> d3 = F-number word (clamped 0..95). clobbers d0-d2/d4/a1
    tst.w   d0
    bpl.s   .pnf_lo
    moveq   #0, d0
.pnf_lo:
    cmpi.w  #95, d0
    bls.s   .pnf_ok
    moveq   #95, d0
.pnf_ok:
    bsr     fm_freq
    move.w  d1, d3
    lsl.w   #8, d3
    or.w    d2, d3
    rts

; emit the 4 CH3-special operator frequencies + per-op MUL/DT. a6=ch (PERC), a5/d5=SCB.
; First (pitched mode) resolves op4 from the table TSP: table set + TBS=0 + this row's TSP != 0 -> op4 = root+TSP.
perc_freq_send:
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a1
    adda.w  d0, a1
    tst.b   (i_pmode,a1)
    bne.s   .pfs_pitched                    ; PITCHED -> derive op4 below
    move.b  #$0F, perc_keys                 ; FIXED: re-assert all four every emit so an R retrigger
    bra.s   .pfs_emit                       ;   (which re-keys via c_trig -> here) re-strikes all 4 ops
.pfs_pitched:
    cmpi.b  #$FF, (i_tbl,a1)               ; PITCHED: 4th voice needs a table...
    beq.s   .pfs_no4
    tst.b   (i_tbs,a1)                      ; ...with TBS=0 (per-note step)...
    bne.s   .pfs_no4
    move.b  c_ttsp(a6), d0                 ; ...and a non-zero TSP on this row
    ext.w   d0
    beq.s   .pfs_no4
    moveq   #0, d1
    move.b  perc_note, d1                  ; op4 = root + TSP
    add.w   d0, d1
    move.b  d1, perc_note+3
    move.w  d1, d0
    bsr     perc_note_fnum
    move.w  d3, perc_live+6
    bset    #3, perc_keys
    bra.s   .pfs_emit
.pfs_no4:
    bclr    #3, perc_keys                   ; pitched, no table voice -> op4 silent
    move.b  #$FF, perc_note+3
.pfs_emit:
    movem.l d0-d4/a2-a4, -(sp)
    moveq   #0, d0
    move.b  c_instr(a6), d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a2
    adda.w  d0, a2
    moveq   #0, d4                         ; non-zero = SWEEP target F-number (octave C)
    bsr     get_fswp_cfg
    tst.b   d0
    beq.s   .pfs_floor_done                ; SWEEP 00: preserve each operator's full frequency
    movea.l fnum_base, a4
    move.w  (a4), d4                       ; lowest tuned F-number in the current region
.pfs_floor_done:
    lea     (i_op,a2), a2                  ; a2 = op 0 params
    lea     perc_freg, a4                  ; per op: DT/MUL reg, freq-hi reg, freq-lo reg
    lea     perc_live, a3                  ; live (phrase-driven) operator frequencies
    moveq   #4-1, d3
.pfs_op:
    move.b  #0, (a5)+                       ; MUL/DT override: $3x = DT<<4 | MUL
    move.b  (a4)+, (a5)+
    moveq   #0, d0
    move.b  (p_dt,a2), d0
    lsl.b   #4, d0
    or.b    (p_mul,a2), d0
    move.b  d0, (a5)+
    addq.w  #1, d5
    move.w  (a3), d1                        ; fnum word from perc_live (phrase-driven)
    tst.w   d4                              ; SWEEP ignores pitch class but retains this operator's octave block
    beq.s   .pfs_floor_applied
    andi.w  #$F800, d1
    or.w    d4, d1
.pfs_floor_applied:
    moveq   #0, d0                          ; apply the same raw F-number sweep to every active CH3 operator
    move.b  c_psweep(a6), d0
    andi.w  #$007F, d0                      ; bit7 is the zero-offset final-write marker, not pitch
    lsl.w   #4, d0                          ; one sweep unit = 16 F-number steps
    beq.s   .pfs_swept
    move.w  d1, d2
    andi.w  #$07FF, d2                      ; retain block separately; slide inside the current block
    add.w   d0, d2
    cmpi.w  #2047, d2
    bls.s   .pfs_swok
    move.w  #2047, d2
.pfs_swok:
    andi.w  #$F800, d1
    or.w    d2, d1
.pfs_swept:
    move.b  #0, (a5)+                       ; freq HIGH: block<<3 | F[10:8]
    move.b  (a4)+, (a5)+
    move.w  d1, d2
    lsr.w   #8, d2
    andi.w  #$3F, d2
    move.b  d2, (a5)+
    addq.w  #1, d5
    move.b  #0, (a5)+                       ; freq LOW: F[7:0]
    move.b  (a4)+, (a5)+
    move.b  d1, (a5)+
    addq.w  #1, d5
    lea     FM_NPARM(a2), a2
    addq.l  #2, a3
    dbra    d3, .pfs_op
    ; A frequency refresh must not overwrite live Q/O/Y/M/V or software-LFO state.
    ; The full/repatch paths already establish BASE $B0/$B4 whenever the PERC
    ; instrument or its BASE changes, so only frequency and PERC MUL/DT belong here.
    cmpi.b  #$80, c_psweep(a6)              ; the exact target was emitted to all four operators
    bne.s   .pfs_done
    clr.b   c_psweep(a6)
.pfs_done:
    movem.l (sp)+, d0-d4/a2-a4
    rts
perc_freg:                                ; record rows are S1,S3,S2,S4; frequency routing is non-linear:
    dc.b $32, $AD, $A9                     ; OP1 <- supplementary pair 1
    dc.b $36, $AC, $A8                     ; OP3 <- supplementary pair 0
    dc.b $3A, $AE, $AA                     ; OP2 <- supplementary pair 2
    dc.b $3E, $A6, $A2                     ; OP4 <- normal CH3 frequency pair
perc_keymap:                              ; storage OP1,OP3,OP2,OP4 -> YM $28 OP1,OP2,OP3,OP4
    dc.b $0,$1,$4,$5,$2,$3,$6,$7,$8,$9,$C,$D,$A,$B,$E,$F
    even

; emit the FM channel's frequency ($A4/$A0) from c_note + chord arp offset + c_pfine fine.
; a6=ch, a5/d5=SCB. Clobbers d0-d4/a4 (compose-context scratch). Used at trigger + per-tick re-send.
fm_freq_send:
    moveq   #0, d0
    move.b  c_note(a6), d0                  ; effective note = c_note + table TSP + chord arp offset
    move.b  c_ttsp(a6), d3                  ; macro-table transpose (signed; 0 when no table)
    ext.w   d3
    add.w   d3, d0
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_chord, a4
    move.b  (a4,d3.w), d1
    beq.s   .ffs_nochord
    lea     c_cphase, a4
    move.b  (a4,d3.w), d3
    beq.s   .ffs_nochord
    cmpi.b  #1, d3
    bne.s   .ffs_cy
    lsr.b   #4, d1                          ; phase 1 -> +x
    bra.s   .ffs_cadd
.ffs_cy:
    andi.b  #$0F, d1                        ; phase 2 -> +y
.ffs_cadd:
    ext.w   d1
    add.w   d1, d0
.ffs_nochord:
    tst.w   d0                              ; clamp the effective note to the fnum table [0,95]
    bpl.s   .ffs_clo
    moveq   #0, d0
.ffs_clo:
    cmpi.w  #95, d0
    bls.s   .ffs_chi
    moveq   #95, d0
.ffs_chi:
    bsr     fm_freq                         ; d1=$A4, d2=$A0
    bsr     get_fswp_cfg                    ; SWEEP 00 follows the complete played note as usual
    tst.b   d0
    beq.s   .ffs_floor_done
    movea.l fnum_base, a4                  ; non-zero SWEEP: note chooses octave; target its lowest tuned F-number
    move.w  (a4), d2                       ; region-correct C F-number (644 NTSC / 650 PAL)
    andi.b  #$F8, d1                       ; retain block bits, replace within-block F-number high bits
    move.w  d2, d3
    lsr.w   #8, d3
    andi.b  #7, d3
    or.b    d3, d1
    andi.w  #$00FF, d2
.ffs_floor_done:
    moveq   #0, d0                          ; SWEEP + F/P fine + L slide + LFO TUNE -> raw 11-bit fnum delta
    move.b  c_psweep(a6), d0                ; sweep unit = 16 F-number steps; positive starts high
    andi.w  #$007F, d0                      ; bit7 requests the final zero-offset write
    lsl.w   #4, d0
    moveq   #0, d3
    move.b  c_track(a6), d3
    lea     c_pfine, a4
    move.b  (a4,d3.w), d4
    ext.w   d4
    add.w   d4, d0
    lea     fmgrp_fine, a4                  ; fixed UNISON spread is independent of the F/P command state
    move.b  (a4,d3.w), d4
    ext.w   d4
    add.w   d4, d0
    add.w   d3, d3                          ; track*2 -> c_slide/c_lfopitch (word arrays)
    lea     c_slide, a4
    add.w   (a4,d3.w), d0                   ; + L slide
    lea     c_lfopitch, a4
    add.w   (a4,d3.w), d0                   ; + LFO TUNE offset (total fnum delta)
    beq.s   .ffs_nofine
    move.w  d0, d3
    move.w  d1, d4
    andi.w  #7, d4
    lsl.w   #8, d4
    move.w  d2, d0
    andi.w  #$FF, d0
    or.w    d0, d4
    add.w   d3, d4
    bpl.s   .ffs_fhi
    moveq   #0, d4
.ffs_fhi:
    cmpi.w  #2047, d4
    bls.s   .ffs_fset
    move.w  #2047, d4
.ffs_fset:
    move.b  d4, d2
    andi.b  #$F8, d1
    move.w  d4, d0
    lsr.w   #8, d0
    andi.b  #7, d0
    or.b    d0, d1
.ffs_nofine:
    move.b  c_ympart(a6), (a5)+            ; freq hi: part, $A4+chreg, d1
    move.b  #$A4, d3
    add.b   c_ymchreg(a6), d3
    move.b  d3, (a5)+
    move.b  d1, (a5)+
    addq.w  #1, d5
    move.b  c_ympart(a6), (a5)+            ; freq lo: part, $A0+chreg, d2
    move.b  #$A0, d3
    add.b   c_ymchreg(a6), d3
    move.b  d3, (a5)+
    move.b  d2, (a5)+
    addq.w  #1, d5
    cmpi.b  #$80, c_psweep(a6)              ; final zero-offset write completed successfully
    bne.s   .ffs_done
    clr.b   c_psweep(a6)
.ffs_done:
    rts

; d0 = note (0-95) -> d1 = $A4 value (block<<3 | fnum hi), d2 = $A0 value (fnum lo)
fm_freq:
    bsr     scale_snap                      ; SCALE: quantize the effective note here -- the last step before
    andi.l  #$0000FFFF, d0                 ; the F-number lookup, after c_note + table TSP + arp (all FM + PERC)
    divu.w  #12, d0                         ; low = block(octave), high = semitone
    move.w  d0, d4                          ; block
    clr.w   d0
    swap    d0                             ; semitone
    add.w   d0, d0                         ; * 2
    movea.l fnum_base, a1                 ; region FM F-number table
    move.w  (a1,d0.w), d2                  ; fnum
    move.w  d2, d1
    lsr.w   #8, d1                         ; fnum >> 8
    andi.w  #$0007, d4
    lsl.w   #3, d4                         ; block << 3
    or.w    d4, d1                         ; $A4 value
    andi.w  #$00FF, d2                     ; $A0 value
    rts

emit_ym_tests:                            ; append pending alpha/beta globals; a2=dest, d7=count
    btst    #0, ym_testdirty
    beq.s   .eyt_beta
    bclr    #0, ym_testdirty
    move.b  #0, (a2)+                      ; alpha: part 0, register $21, safely masked value
    move.b  #$21, (a2)+
    move.b  ym_test21, (a2)+
    addq.b  #1, d7
.eyt_beta:
    btst    #1, ym_testdirty
    beq.s   .eyt_done
    bclr    #1, ym_testdirty
    move.b  #0, (a2)+                      ; beta: part 0, register $2C, safely masked value
    move.b  #$2C, (a2)+
    move.b  ym_test2c, (a2)+
    addq.b  #1, d7
.eyt_done:
    rts

push_scb:
    move.w  #$0100, Z80_BUSREQ
.w:
    btst    #0, Z80_BUSREQ
    bne.s   .w
    move.b  ch3_spc, Z80_RAM+$1FF6       ; PERC: CH3 special-mode flag -> Z80
    bclr    #2, ym_testdirty
    beq.s   .nocsm
    move.b  csm_wire, Z80_RAM+$1FF7
    move.b  csm_key, Z80_RAM+$1FF8
.nocsm:
    move.b  scb_count, d0                ; --- PSG section ---
    move.b  d0, Z80_RAM+$1F01
    beq.s   .nopsg
    ext.w   d0
    subq.w  #1, d0
    lea     scb_data, a4
    lea     Z80_RAM+$1F02, a3
.pcp:
    move.b  (a4)+, (a3)+
    dbra    d0, .pcp
.nopsg:
    moveq   #0, d7                        ; --- YM section (triples) ---
    lea     Z80_RAM+$1000, a2            ; YM write buffer (relocated to free Z80 RAM; 256-triple room)
    bsr     emit_ym_tests                 ; globals first: reset/apply before this tick's patches and key-ons
    moveq   #0, d0
    move.b  ym_count, d0                  ; composed note SCB follows the global test writes
    beq.s   .ymap
    add.b   d0, d7                        ; d7 remains the complete running triple count
    mulu.w  #3, d0
    subq.w  #1, d0
    lea     ym_data, a4
.ycp:
    move.b  (a4)+, (a2)+
    dbra    d0, .ycp
.ymap:
    tst.b   g_lfo_dirty                   ; global LFO changed -> emit $22 once (decoupled from F1)
    beq.s   .nolfo22
    move.b  #0, g_lfo_dirty
    moveq   #0, d0
    move.b  g_lfo, d0
    beq.s   .lfo22z                        ; 0 = off ($00); 1-8 = enable bit 3 | rate 0-7
    subq.b  #1, d0
    ori.b   #$08, d0
.lfo22z:
    move.b  #0, (a2)+                      ; YM triple: part0, reg $22, value
    move.b  #$22, (a2)+
    move.b  d0, (a2)+
    addq.b  #1, d7
.nolfo22:
    tst.b   repatch                       ; Q/X command or FM edit -> append F1's patch to THIS push
    beq.s   .noym
    cmpi.b  #PATCH_CAP, d7                 ; ...only with ~30 triples of headroom, else the patch overruns
    bhi.s   .noym                          ;    the buffer; leave repatch set and append it next tick instead
    move.b  #0, repatch
    bsr     ym_build_patch                ; appends into (a2)+, d7 += patch count (no race)
.noym:
    move.b  d7, Z80_RAM+$1F20            ; final ym_count = notes + (maybe) patch
    addq.b  #1, g_seq
    move.b  g_seq, Z80_RAM+$1F00
    move.w  #$0000, Z80_BUSREQ
    rts

; trigger a kit sample on the DAC: d0 = kit, d1 = pad (0..15).
; resolves (kit,pad) -> sample ROM addr via the directory, computes the Z80
; window bank/pointer, and pushes the DAC command (own BUSREQ). Empty pad = no-op.
dac_play:
    ifne KIT_LESS
    rts                                      ; no sample directory or PCM data exists in this build
dac_play_retrig:
    rts
    else
    movem.l d2-d6/a0, -(sp)
    moveq   #0, d6                          ; ordinary note-on uses the instrument's gain pool
    bra.s   dac_play_gain_ready
dac_play_retrig:
    movem.l d2-d6/a0, -(sp)
    moveq   #0, d6
    move.b  c_track(a6), d6
    lea     c_rtdrop, a0
    move.b  (a0,d6.w), d6                  ; each R attenuation step selects one quieter pool
dac_play_gain_ready:
    andi.w  #15, d0                         ; clamp kit 0..15 (guards an uninitialised i_kit)
    move.w  d0, d2                         ; member = pool + 16 (header) + (kit*16+pad)*16
    lsl.w   #4, d2
    add.w   d1, d2
    lsl.w   #4, d2                          ; *16 (member size)
    addi.w  #16, d2                         ; skip the magic header
    lea     sample_pool, a0
    move.l  (a0,d2.w), d3                  ; member offset (bytes from pool start)
    move.l  4(a0,d2.w), d4                 ; member length
    tst.l   d4
    beq     .dpx                           ; empty pad -> nothing
    moveq   #0, d5                          ; select a pre-shifted PCM pool without adding work
    move.b  (i_gain,a1), d5                ; to the Z80's timing-critical feed loop
    cmpi.b  #5, d5
    beq.s   .dp_mute
    cmpi.b  #4, d5
    bls.s   .dp_gvalid
    moveq   #0, d5                          ; malformed old reserved value -> full volume
.dp_gvalid:
    add.w   d5, d6                          ; retrigger decay is cumulative from the instrument VOL
    cmpi.w  #5, d6
    bhs.s   .dp_mute                        ; no quieter stored pool: replace the hit with silence
    tst.w   d6
    beq.s   .dp_addr
    move.l  12(a0), d5                     ; header stores the byte stride between gain pools
.dp_gloop:
    add.l   d5, d3
    subq.w  #1, d6
    bne.s   .dp_gloop
.dp_addr:
    adda.l  d3, a0                          ; a0 = absolute sample ROM address (A)
    bra.s   .dp_resolved
.dp_mute:
    lea     silence_sample, a0              ; a muted hit still replaces/cuts the previous hit
    moveq   #2, d4                          ; with a short centred sample, then naturally stops
.dp_resolved:
    move.l  a0, d3
    move.l  d3, d5                          ; bank = A >> 15
    lsr.l   #8, d5
    lsr.l   #7, d5
    andi.l  #$7FFF, d3                      ; ptr = $8000 | (A & $7FFF)
    ori.w   #$8000, d3
    move.w  #$0100, Z80_BUSREQ
.dpw:
    btst    #0, Z80_BUSREQ
    bne.s   .dpw
    move.b  d5, Z80_RAM+$1FB1              ; dbank lo / hi (Z80 little-endian)
    lsr.w   #8, d5
    move.b  d5, Z80_RAM+$1FB2
    move.b  d3, Z80_RAM+$1FB3              ; dptr lo / hi
    move.w  d3, d5
    lsr.w   #8, d5
    move.b  d5, Z80_RAM+$1FB4
    move.b  d4, Z80_RAM+$1FB5              ; dlen lo / hi
    move.w  d4, d5
    lsr.w   #8, d5
    move.b  d5, Z80_RAM+$1FB6
    moveq   #0, d5                        ; rate: S override (c_srate) or instrument i_rate -> window step + half
    moveq   #0, d6
    move.b  c_track(a6), d6
    lea     c_srate, a0
    move.b  (a0,d6.w), d5
    cmpi.b  #$FF, d5
    bne.s   .dp_sr
    move.b  (i_rate,a1), d5
.dp_sr:
    andi.w  #3, d5
    lea     rate_step, a0
    move.b  (a0,d5.w), Z80_RAM+$1FB8
    lea     rate_half, a0
    move.b  (a0,d5.w), Z80_RAM+$1FB9
    addq.b  #1, Z80_RAM+$1FB0              ; bump the DAC trigger
    move.w  #$0000, Z80_BUSREQ
.dpx:
    movem.l (sp)+, d2-d6/a0
    rts
    endc

; E command: effective AHD attack/decay = the per-channel override (c_eatk/c_edcy; $FF = none),
; else the instrument's ip_atk/ip_dcy. a6 = channel, a4 = instrument. Clobbers d1/d2, preserves a3.
env_atk:
    moveq   #0, d2
    move.b  c_track(a6), d2
    move.l  a3, -(sp)
    lea     c_eatk, a3
    move.b  (a3,d2.w), d1
    move.l  (sp)+, a3
    cmpi.b  #$FF, d1
    bne.s   .ea_x
    move.b  (ip_atk,a4), d1
.ea_x:
    rts
env_dcy:
    moveq   #0, d2
    move.b  c_track(a6), d2
    move.l  a3, -(sp)
    lea     c_edcy, a3
    move.b  (a3,d2.w), d1
    move.l  (sp)+, a3
    cmpi.b  #$FF, d1
    bne.s   .ed_x
    move.b  (ip_dcy,a4), d1
.ed_x:
    rts
slide_arm:                                ; L command: arm portamento. In: a6=ch, d2.w = new period. If l_set,
    moveq   #0, d0                          ; c_slide = new - old c_period (effective starts at old, glides to new);
    move.b  c_track(a6), d0                 ; else clear the glide. Preserves d2; clobbers d0/d3/a1.
    tst.b   l_set
    bne.s   .sa_on
    lea     c_lrate, a1
    clr.b   (a1,d0.w)
    add.w   d0, d0
    lea     c_slide, a1
    clr.w   (a1,d0.w)
    rts
.sa_on:
    move.w  d2, d3
    sub.w   c_period(a6), d3
    add.w   d0, d0
    lea     c_slide, a1
    move.w  d3, (a1,d0.w)
    rts

note_fnum_blk:                            ; d0.w = note (0-95) -> d1.w = 11-bit F-number, d3.w = block. Preserves d0/d2/d4/a1.
    movem.l d0/d2/d4/a1, -(sp)
    cmpi.w  #95, d0
    bls.s   .nf_ok
    moveq   #95, d0
.nf_ok:
    bsr     fm_freq                         ; d1 = $A4 (block<<3 | fnum hi), d2 = $A0 (fnum lo)
    move.w  d1, d3
    lsr.w   #3, d3
    andi.w  #7, d3                          ; block
    andi.w  #7, d1
    lsl.w   #8, d1
    andi.w  #$FF, d2
    or.w    d2, d1                          ; 11-bit fnum
    movem.l (sp)+, d0/d2/d4/a1
    rts

; FM L portamento (block-aware). In: a6=ch, d2.b=new note, d3.b=old note. Preserves all regs.
; c_slide = (old fnum re-expressed in the NEW note's block) - new fnum, so the glide starts at
; the old pitch and ramps to the new one regardless of a block (octave) boundary between them.
; Descending slides beyond ~an octave saturate the 11-bit fnum (clamp); ascending is unlimited.
fm_slide_arm:
    movem.l d0-d6/a1, -(sp)
    cmpi.b  #1, c_type(a6)                 ; FM channels only
    bne     .fsa_x
    moveq   #0, d6
    move.b  c_track(a6), d6
    add.w   d6, d6                          ; d6 = c_slide index (word array)
    lea     c_slide, a1
    tst.b   l_set
    beq.s   .fsa_clr                        ; no L this row -> stop any glide
    move.b  d3, d5                          ; d5 = old note (save before clobber)
    moveq   #0, d0
    move.b  d2, d0                          ; new note -> new fnum (d4), new block (d2)
    bsr     note_fnum_blk
    move.w  d1, d4                          ; d4 = new_fnum
    move.w  d3, d2                          ; d2 = new_block
    moveq   #0, d0
    move.b  d5, d0                          ; old note -> old fnum (d1), old block (d3)
    bsr     note_fnum_blk
    sub.w   d2, d3                          ; d3 = old_block - new_block
    beq.s   .fsa_set
    bmi.s   .fsa_rsh
.fsa_lsh:                                    ; old block higher -> scale old fnum up into the new block
    add.w   d1, d1
    cmpi.w  #2047, d1
    bls.s   .fsa_lc
    move.w  #2047, d1                        ; saturate (descending > ~octave)
.fsa_lc:
    subq.w  #1, d3
    bne.s   .fsa_lsh
    bra.s   .fsa_set
.fsa_rsh:                                    ; old block lower -> scale old fnum down into the new block
    lsr.w   #1, d1
    addq.w  #1, d3
    bne.s   .fsa_rsh
.fsa_set:
    sub.w   d4, d1                          ; c_slide = old(in new's block) - new
    move.w  d1, (a1,d6.w)
    bra.s   .fsa_x
.fsa_clr:
    clr.w   (a1,d6.w)
.fsa_x:
    movem.l (sp)+, d0-d6/a1
    rts

; ---- advance the wave AHD envelope one frame (a6 = channel, a4 = WAVE instrument).
; Mirrors the PSG software AHD: state 1 attack (0->VOL) -> 2 hold (HLD) -> 3 decay (->0)
; -> 0 off. Sets c_vol 0-15, which bake_wave uses as the per-frame amplitude. Clobbers d0-d2.
wave_env:
    moveq   #0, d0
    move.b  c_estate(a6), d0
    beq     .wend                           ; state 0 = off (c_vol stays 0)
    cmpi.b  #1, d0
    bne.s   .whld
    bsr     env_atk                          ; --- attack --- (E re-slope per-channel)
    tst.b   d1
    bne.s   .wa_ramp
    move.b  (ip_vol,a4), d1                 ; ATK 0 -> instant to peak
    move.b  d1, c_vol(a6)
    move.b  #2, c_estate(a6)
    move.b  #0, c_ectr(a6)
    rts
.wa_ramp:
    addq.b  #1, c_ectr(a6)                  ; one step up per ATK ticks
    move.b  c_ectr(a6), d2
    cmp.b   d1, d2
    blo     .wend
    move.b  #0, c_ectr(a6)
    move.b  c_vol(a6), d1
    addq.b  #1, d1
    move.b  (ip_vol,a4), d2
    cmp.b   d2, d1
    blo.s   .wa_set
    move.b  d2, d1                           ; reached peak -> hold
    move.b  #2, c_estate(a6)
    move.b  #0, c_ectr(a6)
.wa_set:
    move.b  d1, c_vol(a6)
    rts
.whld:
    cmpi.b  #2, d0
    bne.s   .wdcy
    move.b  (ip_hld,a4), d1                 ; --- hold ---
    cmpi.b  #$0F, d1
    beq     .wend                            ; F = infinite (sustain)
    tst.b   d1
    beq.s   .wh_end                          ; 0 = no hold
    add.b   d1, d1                            ; HLD*2 ticks
    addq.b  #1, c_ectr(a6)
    move.b  c_ectr(a6), d2
    cmp.b   d1, d2
    blo     .wend
.wh_end:
    move.b  #3, c_estate(a6)
    move.b  #0, c_ectr(a6)
    rts
.wdcy:
    bsr     env_dcy                          ; --- decay --- (E re-slope per-channel)
    tst.b   d1
    bne.s   .wd_ramp
    move.b  #0, c_vol(a6)                    ; DCY 0 -> instant cut
    move.b  #0, c_estate(a6)
    rts
.wd_ramp:
    addq.b  #1, c_ectr(a6)                  ; one step down per DCY ticks
    move.b  c_ectr(a6), d2
    cmp.b   d1, d2
    blo     .wend
    move.b  #0, c_ectr(a6)
    move.b  c_vol(a6), d1
    beq.s   .wd_off
    subq.b  #1, d1
    move.b  d1, c_vol(a6)
    bne.s   .wend
.wd_off:
    move.b  #0, c_estate(a6)
.wend:
    rts

; ---- per-frame: fill wbake_in (the 5 values bake_wave reads) from the instrument's LFO grid.
; VOLUME's base is the live AHD level (c_vol) so tremolo rides inside the envelope; the four
; shapers use their static OFFSET field as the base. a4 = instrument, a6 = channel.
wave_lfo:
    movem.l d3-d5/a2-a3, -(sp)
    moveq   #0, d0                          ; VOLUME: base = table VOL override, else env level
    move.b  c_tvol(a6), d0
    cmpi.b  #$FF, d0
    bne.s   .wl_tv
    move.b  c_vol(a6), d0
.wl_tv:
    moveq   #0, d1
    move.b  (iwl_vd,a4), d1                 ; depth
    moveq   #0, d2
    move.b  (iwl_vr,a4), d2                 ; rate
    moveq   #0, d3
    bsr     wlfo_one
    move.b  d0, wbake_in
    lea     wlfo_sfld, a2                  ; shapers WARP/FOLD/DRIVE/CRUSH -> slots 1..4
    moveq   #1, d3
.wls:
    moveq   #0, d5
    move.b  (a2)+, d5                      ; OFFSET field
    moveq   #0, d0
    move.b  (a4,d5.w), d0                  ; base = static offset value
    moveq   #0, d5
    move.b  (a2)+, d5                      ; RATE field
    moveq   #0, d2
    move.b  (a4,d5.w), d2
    moveq   #0, d5
    move.b  (a2)+, d5                      ; DEPTH field
    moveq   #0, d1
    move.b  (a4,d5.w), d1
    bsr     wlfo_one
    lea     wbake_in, a3
    move.b  d0, (a3,d3.w)
    addq.w  #1, d3
    cmpi.w  #6, d3                          ; 5 table params (warp/fold/drive/crush/pitch)
    bne.s   .wls
    movem.l (sp)+, d3-d5/a2-a3
    rts

; wlfo_one: d0=base(0-15), d1=depth, d2=rate, d3=phase index (0-4). Returns d0 = clamp(base +
; (depth*triangle(phase))>>6, 0, 15) and advances wlfo_phase[d3] by rate (only if depth>0).
wlfo_one:
    andi.w  #15, d1                         ; depth 0 -> static base, no LFO, no phase advance
    beq.s   .wo_ret
    andi.w  #15, d2
    lea     wlfo_phase, a3
    move.b  (a3,d3.w), d4
    add.b   d2, d4                          ; phase += rate (byte wraps = LFO period)
    move.b  d4, (a3,d3.w)
    andi.w  #$FF, d4
    move.w  d4, d2                          ; triangle: fold 0..255 -> 0..127, centre 64
    cmpi.w  #128, d2
    blo.s   .wo_t
    move.w  #255, d5
    sub.w   d2, d5
    move.w  d5, d2
.wo_t:
    subi.w  #64, d2                         ; tri in -64..63
    muls.w  d2, d1                          ; depth * tri
    asr.w   #6, d1                          ; / 64 -> swing +/- depth
    add.w   d1, d0
    bpl.s   .wo_c
    moveq   #0, d0
.wo_c:
    cmpi.w  #15, d0
    bls.s   .wo_ret
    moveq   #15, d0
.wo_ret:
    rts

wlfo_sfld:                                  ; LFO field table: OFFSET, RATE, DEPTH
    dc.b iw_warp, iwl_wr, iwl_wd           ; -> wbake_in[1]
    dc.b iw_fold, iwl_fr, iwl_fd           ; -> wbake_in[2]
    dc.b iw_drive, iwl_dr, iwl_dd          ; -> wbake_in[3]
    dc.b iw_crush, iwl_cr, iwl_cd          ; -> wbake_in[4]
    dc.b iw_pitch, iwl_pr, iwl_pd          ; -> wbake_in[5] (detune/vibrato, applied by wave_play)
    even

; ---- bake the base wave (a5) through the shaper chain into wave_bake (32 B).
; a1 = WAVE instrument. Chain (DESIGN.md $10.6): WARP -> DRIVE -> FOLD -> CRUSH -> x VOL.
; WARP skews the source index (pivot p=16+WARP); DRIVE is a tanh ROM table; FOLD reflects
; past +/-T; CRUSH drops low bits; VOL = the AHD env level (c_vol) scaling the deviation.
; Preserves a1/a4/a5/a6; clobbers a2/a3/d0-d7 (wave_play reloads d0-d7 from wave_bake after).
bake_wave:
    moveq   #0, d2
    move.b  wbake_in, d2                  ; VOL: env level x tremolo (filled by wave_lfo)
    moveq   #0, d6
    move.b  wbake_in+2, d6                 ; FOLD (modulated)
    andi.w  #15, d6
    lsl.w   #3, d6                          ; FOLD * 8
    move.w  #128, d3
    sub.w   d6, d3                          ; d3 = fold threshold T = 128 - FOLD*8
    moveq   #0, d5
    move.b  wbake_in+4, d5                 ; CRUSH (modulated)
    andi.w  #15, d5
    lsr.w   #1, d5                          ; crush: drop = CRUSH>>1 low bits (0-7)
    moveq   #0, d7                          ; DRIVE: a3 = drivetab + DRIVE*256 (modulated)
    move.b  wbake_in+3, d7
    andi.w  #15, d7
    lsl.w   #8, d7
    lea     drivetab, a3
    adda.w  d7, a3
    moveq   #0, d7                          ; WARP: d7 = pivot p = 16 + WARP (modulated)
    move.b  wbake_in+1, d7
    andi.w  #15, d7
    addi.w  #16, d7
    moveq   #0, d6                          ; d6 = output step i
    lea     wave_bake, a2
    moveq   #32-1, d4
.bkl:
    cmpi.w  #16, d6                         ; WARP: skew the source index over 0..31
    bhs.s   .bw2
    move.w  d6, d1                          ; i<16: j = (i * p) >> 4
    mulu.w  d7, d1
    lsr.w   #4, d1
    bra.s   .bwd
.bw2:
    move.w  d6, d1                          ; i>=16: j = p + ((i-16)*(32-p)) >> 4
    subi.w  #16, d1
    moveq   #32, d0
    sub.w   d7, d0
    mulu.w  d0, d1
    lsr.w   #4, d1
    add.w   d7, d1
.bwd:
    cmpi.w  #31, d1                          ; clamp j to 0..31
    bls.s   .bw3
    moveq   #31, d1
.bw3:
    moveq   #0, d0
    move.b  (a5,d1.w), d0                  ; s = base[j] (warped read)
    move.b  (a3,d0.w), d0                  ; DRIVE: tanh soft-clip (sample -> sample)
    subi.w  #128, d0                       ; d = deviation -128..127
    cmp.w   d3, d0                          ; FOLD: reflect past +/- T
    ble.s   .bf1
    move.w  d3, d1                          ; d > T -> 2T - d
    add.w   d1, d1
    sub.w   d0, d1
    move.w  d1, d0
    bra.s   .bfd
.bf1:
    move.w  d3, d1
    neg.w   d1                              ; -T
    cmp.w   d1, d0
    bge.s   .bfd
    add.w   d1, d1                          ; d < -T -> -2T - d
    sub.w   d0, d1
    move.w  d1, d0
.bfd:
    tst.w   d5                              ; CRUSH: drop low bits
    beq.s   .bcd
    asr.w   d5, d0
    lsl.w   d5, d0
.bcd:
    muls.w  d2, d0                          ; VOL: d * VOL / 16
    asr.w   #4, d0
    addi.w  #128, d0                       ; back to 0-255, clamp
    bpl.s   .bp1
    moveq   #0, d0
.bp1:
    cmpi.w  #255, d0
    bls.s   .bp2
    move.w  #255, d0
.bp2:
    move.b  d0, (a2)+
    addq.w  #1, d6                          ; next output step
    dbra    d4, .bkl
    rts

; WAVE note trigger: push the base wave + pitch increment into Z80 RAM, arm wave mode.
; a1 = WAVE instrument; reads c_note(a6). CRITICAL: the 68k cannot read its own work RAM
; while holding the Z80 bus, so the wave is read into d0-d7 BEFORE the BUSREQ and only
; written under it (mirrors dac_play, which computes from RAM before grabbing the bus).
wave_play:
    movem.l d0-d7/a2-a5, -(sp)
    moveq   #0, d0                         ; note -> phase increment (notetable + 192)
    move.b  c_note(a6), d0
    move.b  c_ttsp(a6), d1                 ; + table TSP (signed; 0 when no table)
    ext.w   d1
    add.w   d1, d0
    bpl.s   .wp_lo
    moveq   #0, d0
.wp_lo:
    cmpi.w  #96, d0
    bhs     .wpx
    bsr     snap_note                      ; SCALE: quantize the WAVE note before the increment lookup
    add.w   d0, d0
    movea.l note_base, a2                 ; region wave-increment table (periods block + 192)
    adda.w  #192, a2
    movea.w (a2,d0.w), a4                  ; a4 = increment (max ~$2140, no sign issue)
    move.w  a4, d0                          ; PITCH: increment += increment*(pitch-8)/128
    moveq   #0, d1                          ; pitch 8 = in tune; +-7 ~= +-1 semitone (proportional)
    move.b  wbake_in+5, d1
    subi.w  #8, d1
    muls.w  d1, d0
    asr.l   #7, d0
    adda.w  d0, a4
    moveq   #0, d2                         ; base wave: B override (c_wbank) or instrument iw_wave
    move.b  c_track(a6), d2
    lea     c_wbank, a2
    moveq   #0, d0
    move.b  (a2,d2.w), d0
    cmpi.b  #$FF, d0
    bne.s   .wp_wb
    move.b  (iw_wave,a1), d0
.wp_wb:
    andi.w  #15, d0
    lsl.w   #5, d0
    lea     wave_ram, a5
    adda.w  d0, a5
    bsr     bake_wave                      ; run the base wave through the shaper chain -> wave_bake
    movem.l wave_bake, d0-d7               ; read the 32 baked bytes (BEFORE the BUSREQ)
    move.w  #$0100, Z80_BUSREQ
.wpw:
    btst    #0, Z80_BUSREQ
    bne.s   .wpw
    lea     Z80_RAM+$1FD0, a3             ; write d0-d7 to WV_BUF, big-endian (no work-RAM
WB      macro                              ; access under BUSREQ: rol restores the reg)
    rol.l   #8, \1
    move.b  \1, (a3)+
    rol.l   #8, \1
    move.b  \1, (a3)+
    rol.l   #8, \1
    move.b  \1, (a3)+
    rol.l   #8, \1
    move.b  \1, (a3)+
    endm
    WB      d0
    WB      d1
    WB      d2
    WB      d3
    WB      d4
    WB      d5
    WB      d6
    WB      d7
    move.l  a4, d0                         ; WV_INC (LE)
    move.b  d0, Z80_RAM+$1FCC
    lsr.w   #8, d0
    move.b  d0, Z80_RAM+$1FCD
    addq.b  #1, Z80_RAM+$1FCB             ; bump the wave trigger -> Z80 arms wave mode
    move.w  #$0000, Z80_BUSREQ
.wpx:
    movem.l (sp)+, d0-d7/a2-a5
    rts
rate_step:  dc.b 1, 2, 4, 1               ; i_rate 0..3 = 1x/2x/4x/0.5x -> window step
rate_half:  dc.b 0, 0, 0, 1               ; i_rate 3 (0.5x) feeds each byte twice
    even

; push a YM2612 write list (part,reg,value triples) once: patch + key-on
; build YM ch0's patch from instrument 0's record and push it to the Z80.
; per op (n=0..3, reg offset n*4): $30=(DT<<4)|MUL $40=TL $50=AR $60=D1R
; $70=D2R $80=(SL<<4)|RR $90=SSG-EG; then $B0=(FB<<3)|ALGO, $B4=$C0 (L+R)
ym_setup:                                 ; editor/boot path: own BUSREQ, build into the mailbox, push
    move.w  #$0100, Z80_BUSREQ
.w:
    btst    #0, Z80_BUSREQ
    bne.s   .w
    move.b  #0, Z80_RAM+$1F01            ; psg_count = 0
    lea     Z80_RAM+$1000, a2            ; build straight into the YM buffer (free RAM at $1000)
    moveq   #0, d7
    bsr     ym_build_patch
    move.b  d7, Z80_RAM+$1F20            ; ym_count
    addq.b  #1, g_seq
    move.b  g_seq, Z80_RAM+$1F00
    move.w  #$0000, Z80_BUSREQ
    rts

; build F1's patch (part,reg,value triples) into (a2)+, advancing d7 by the count.
; caller sets a2 (dest) + d7 (running count). NO BUSREQ / push of its own, so it is
; safe to call both standalone (ym_setup) and mid-SCB (push_scb's repatch append).
ym_build_patch:
    lea     instrum, a3                   ; F1's instrument: its own song instrument while
    moveq   #0, d0                        ; playing, cur_instr only when editing -- so viewing
    tst.b   playing                       ; another instrument can't overwrite a playing FM voice
    beq.s   .ybcur
    move.b  ch_state+c_instr, d0          ; F1 = channel 0
    bra.s   .ybgot
.ybcur:
    move.b  cur_instr, d0
.ybgot:
    move.b  d0, pshadow                    ; this builder always writes F1's physical patch
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    move.b  live_algo, d0                ; effective ALGO = transient override or stored value
    cmpi.b  #$FF, d0
    bne.s   .haveal
    move.b  (i_algo,a3), d0
.haveal:
    move.b  d0, eff_algo
    move.b  live_vol, d0                 ; effective VOL = transient override or stored value
    cmpi.b  #$FF, d0
    bne.s   .havevl
    move.b  (i_vol,a3), d0
.havevl:
    move.b  d0, eff_vol
    move.b  live_fb, d0                  ; effective FB = transient override or stored value
    cmpi.b  #$FF, d0
    bne.s   .havefb
    move.b  (i_fb,a3), d0
.havefb:
    move.b  d0, eff_fb
    ; ($22 global LFO is no longer emitted here -- it's a per-push emit in push_scb, off any channel)
    moveq   #0, d6                        ; operator slot 0..3 (rows are in register order)
.op:                                      ; params: MUL DT TL RS AR AM D1 D2 RR SL
    move.w  d6, d5
    mulu.w  #FM_NPARM, d5
    addi.w  #i_op, d5                     ; param base = i_op + slot*10
    move.w  d6, d4
    lsl.w   #2, d4                        ; reg offset = slot*4 (S1,S3,S2,S4 = rows OP1,OP3,OP2,OP4)
    move.b  (1,a3,d5.w), d1               ; $30: (DT<<4)|MUL
    lsl.b   #4, d1
    move.b  (0,a3,d5.w), d0
    or.b    d1, d0
    move.b  #$30, d2
    bsr     .emit
    move.b  (2,a3,d5.w), d0               ; $40: TL (+ VOL attenuation if this op is a carrier)
    moveq   #0, d1
    move.b  eff_algo, d1
    andi.w  #7, d1
    lea     carrier_mask, a4
    btst    d6, (a4,d1.w)                 ; slot d6 a carrier in this algorithm?
    beq.s   .novol
    moveq   #15, d1                       ; atten = (15 - VOL) * 8
    sub.b   eff_vol, d1
    lsl.b   #3, d1
    add.b   d1, d0
    cmpi.b  #127, d0                      ; clamp (unsigned)
    bls.s   .novol
    moveq   #127, d0
.novol:
    move.b  #$40, d2
    bsr     .emit
    move.b  (3,a3,d5.w), d1               ; $50: (RS<<6)|AR
    lsl.b   #6, d1
    move.b  (4,a3,d5.w), d0
    or.b    d1, d0
    move.b  #$50, d2
    bsr     .emit
    move.b  (5,a3,d5.w), d1               ; $60: (AM<<7)|D1R (SSG is packed in bits 7-4)
    andi.b  #1, d1
    lsl.b   #7, d1
    move.b  (6,a3,d5.w), d0
    or.b    d1, d0
    move.b  #$60, d2
    bsr     .emit
    move.b  (7,a3,d5.w), d0               ; $70: D2R
    move.b  #$70, d2
    bsr     .emit
    move.b  (9,a3,d5.w), d1               ; $80: (SL<<4)|RR
    lsl.b   #4, d1
    move.b  (8,a3,d5.w), d0
    or.b    d1, d0
    move.b  #$80, d2
    bsr     .emit
    move.b  (5,a3,d5.w), d0               ; $90: SSG-EG shape 8-F, or 0 to clear stale SSG
    lsr.b   #4, d0
    cmpi.b  #8, d0
    bhs.s   .ybssgok
    moveq   #0, d0
.ybssgok:
    move.b  #$90, d2
    bsr     .emit
    addq.w  #1, d6
    cmpi.w  #4, d6
    bne     .op
    moveq   #0, d4                        ; $B0: (FB<<3)|ALGO
    move.b  eff_fb, d1
    lsl.b   #3, d1
    move.b  eff_algo, d0
    or.b    d1, d0
    move.b  #$B0, d2
    bsr     .emit
    move.b  (i_pan,a3), d0                ; $B4: (pan<<6)|(AMS<<4)|FMS
    lsl.b   #6, d0
    move.b  (i_ams,a3), d1
    andi.b  #3, d1
    lsl.b   #4, d1
    or.b    d1, d0
    move.b  (i_fms,a3), d1
    andi.b  #7, d1
    or.b    d1, d0
    move.b  #$B4, d2
    bsr     .emit
    rts
.emit:                                    ; emit triple: part0, (d2+d4), d0
    move.b  #0, (a2)+
    move.b  d2, d1
    add.b   d4, d1
    move.b  d1, (a2)+
    move.b  d0, (a2)+
    addq.w  #1, d7
    rts

; ============================================================
z80_load:
    move.w  #$0100, Z80_BUSREQ
    move.w  #$0100, Z80_RESET
.wb:
    btst    #0, Z80_BUSREQ
    bne.s   .wb
    lea     z80_blob, a1
    lea     Z80_RAM, a2
    move.w  #z80_blob_end-z80_blob-1, d0
.zc:
    move.b  (a1)+, (a2)+
    dbra    d0, .zc
    move.w  #$0000, Z80_RESET
    move.w  #$0000, Z80_BUSREQ
    moveq   #40, d0
.zd:
    dbra    d0, .zd
    move.w  #$0100, Z80_RESET
    rts

print_at:
    moveq   #0, d0
    move.w  d3, d0
    lsl.w   #6, d0
    add.w   d4, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
.pl:
    move.b  (a1)+, d1
    beq.s   .pd
    andi.w  #$00FF, d1
    move.w  d1, VDP_DATA
    bra.s   .pl
.pd:
    rts

; write NUL-terminated string a1 at the CURRENT VDP write address (no address reset,
; unlike print_at) -- for stitching strings + numbers on one line. Clobbers d1/a1.
put_str:
    move.b  (a1)+, d1
    beq.s   .qs_done
    andi.w  #$00FF, d1
    move.w  d1, VDP_DATA
    bra.s   put_str
.qs_done:
    rts

; like print_at but adds d2 (char offset, e.g. $60 for highlight) to each tile
print_hl:                                 ; a1=str, d3=row, d4=col, d2=char offset
    moveq   #0, d0
    move.w  d3, d0
    lsl.w   #6, d0
    add.w   d4, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
.phl:
    move.b  (a1)+, d1
    beq.s   .phd
    andi.w  #$00FF, d1
    add.w   d2, d1
    move.w  d1, VDP_DATA
    bra.s   .phl
.phd:
    rts

; INSTR per-field hint: draw the current field's hint on the bottom row, inverted and
; ">> "-prefixed. Keyed by (i_type, cur_row) for the top rows or by the op-grid column;
; Bottom-row context hint bar (row 27). Shared by the INSTR per-field hints and the
; PHRASE/TABLE per-command hints. Runs EVERY frame from the render dispatch; it redraws
; only when the shown hint changes (the hint_last word gate) -- a per-frame full-row
; redraw would spill VRAM writes past vblank and leave stale chars. need_clear
; invalidates hint_last ($FFFF) so a screen re-entry always redraws. Gated on opt_hints
; (blanks the row when off). a0 = VDP_CTRL. No-op on screens without a hint row.
;   key (d1): INSTR = cur_row<<8|cur_col (high byte <= $10); CMD = $8000|cmdval -- the
;   $8000 bit keeps the two key spaces disjoint. ptr (a1): the hint string, 0 = blank.
HINT_ROW   equ 27
HINT_OPS   equ FM_NCOL
hint_bar_draw:
    cmpi.b  #SCR_INSTR, cur_screen
    beq     .hb_instr
    cmpi.b  #SCR_PHRASE, cur_screen         ; PHRASE + TABLE both edit the command set
    beq     .hb_cmd
    cmpi.b  #SCR_TABLE, cur_screen
    beq     .hb_cmd
    rts                                     ; other screens have no hint row
; --- INSTR: hint keyed by the field (row:col) ---
.hb_instr:
    moveq   #0, d1
    move.b  cur_row, d1
    lsl.w   #8, d1
    move.b  cur_col, d1                     ; d1 = row<<8 | col (change key)
    lea     instrum, a3
    moveq   #0, d0
    move.b  cur_instr, d0
    mulu.w  #INSTR_SIZE, d0
    adda.w  d0, a3
    cmpi.b  #NVOICE+2, cur_row
    bhs     .hb_op
    tst.b   (i_type,a3)                    ; FM GROUP is the second cell on the shared FSWP row
    bne.s   .hb_top
    cmpi.b  #NVOICE+1, cur_row
    bne.s   .hb_top
    cmpi.b  #1, cur_col
    bne.s   .hb_top
    lea     str_hint_fmgroup, a1
    bra     .hb_apply
.hb_top:
    moveq   #0, d0                          ; top rows -> hint_type_ptr[i_type][cur_row]
    move.b  (i_type,a3), d0
    cmpi.b  #6, d0                          ; guard a stray type byte
    bhs     .hb_none
    lsl.w   #2, d0
    lea     hint_type_ptr, a1
    movea.l (a1,d0.w), a1
    moveq   #0, d0
    move.b  cur_row, d0
    lsl.w   #2, d0
    movea.l (a1,d0.w), a1
    bra     .hb_apply
.hb_op:
    moveq   #0, d0                          ; op grid -> hint_op[cur_col]
    move.b  cur_col, d0
    cmpi.b  #HINT_OPS, d0
    bhs     .hb_none
    cmpi.b  #FM_NPARM, d0                  ; SSG hint names the currently selected shape
    beq.s   .hb_ssg
    lsl.w   #2, d0
    lea     hint_op, a1
    movea.l (a1,d0.w), a1
    bra     .hb_apply
.hb_ssg:
    moveq   #0, d0
    move.b  cur_row, d0
    subi.w  #NVOICE+2, d0
    mulu.w  #FM_NPARM, d0
    move.b  (i_op+5,a3,d0.w), d0
    lsr.b   #4, d0                         ; raw 0/8-F -> table index 0/1-8
    cmpi.b  #8, d0
    blo.s   .hb_ssgoff
    subi.b  #7, d0
    bra.s   .hb_ssgptr
.hb_ssgoff:
    moveq   #0, d0
.hb_ssgptr:
    move.w  d0, d2                         ; include the value in the redraw key while cursor stays put
    lsl.w   #4, d2
    or.w    d2, d1
    lsl.w   #2, d0
    lea     ssg_hint_ptr, a1
    movea.l (a1,d0.w), a1
    bra     .hb_apply
.hb_none:
    suba.l  a1, a1                          ; keep the row:col key, no hint -> blank
    bra     .hb_apply
; --- PHRASE / TABLE: hint keyed by the command value under the cursor (CMD/PRM cols) ---
.hb_cmd:
    move.b  cur_col, d0
    subq.b  #2, d0                          ; only the CMD (2) and PRM (3) columns carry a command
    cmpi.b  #2, d0                          ; cur_col-2 in {0,1} -> pass; else blank
    bhs     .hb_cmdblank
    bsr     cmd_cell_addr                   ; a1 -> this row's CMD byte (C set: no cell -- TABLE selector row)
    bcs     .hb_cmdblank
    moveq   #0, d0
    move.b  (a1), d0                        ; command value 0..CMD_LAST
    cmpi.b  #CMD_LAST+1, d0
    bhs     .hb_cmdblank
    tst.b   d0
    beq     .hb_cmdblank                    ; 0 = no command ('-')
    move.w  #$8000, d1
    move.b  d0, d1                          ; d1 = $8000 | cmdval (change key)
    lsl.w   #2, d0
    lea     cmd_hint, a1
    movea.l (a1,d0.w), a1
    bra     .hb_apply
.hb_cmdblank:
    move.w  #$8000, d1                      ; a single "blank" key so it clears once, then gates
    suba.l  a1, a1
; --- shared gate + draw (d1 = key, a1 = hint ptr or 0) ---
.hb_apply:
    tst.b   opt_hints
    bne.s   .hb_gate
    suba.l  a1, a1                          ; hints off -> blank (position key kept so it clears once)
.hb_gate:
    cmp.w   hint_last, d1
    beq     .hb_ret
    move.w  d1, hint_last
    move.l  a1, d0
    beq     .hb_blank                       ; no hint -> clear the row
    lea     hint_linebuf, a2               ; build a full 38-col bar: '>' + ' ' + hint + pad + left cap
    moveq   #38-1, d0                        ;   (numeric codes: '<'/'>' char literals misparse in vasm)
.hb_fill:
    move.b  #$20, (a2)+                     ; fill 38 cols with spaces (also self-clears the old hint)
    dbra    d0, .hb_fill
    move.b  #0, (a2)                        ; NUL after col 38
    lea     hint_linebuf, a2
    move.b  #$3E, (a2)                      ; col 1 = '>' (the font '>' is a filled triangle)
    addq.l  #2, a2                          ; a2 -> col 3 (past "> ")
.hb_cp:
    move.b  (a1)+, d0                       ; copy the hint text (<=35 chars, never reaches col 38)
    beq.s   .hb_draw
    move.b  d0, (a2)+
    bra.s   .hb_cp
.hb_draw:
    moveq   #$60, d2                        ; inverse-video: the whole row is one bar
    moveq   #HINT_ROW, d3
    moveq   #1, d4
    lea     hint_linebuf, a1
    bsr     print_hl
    move.l  #$4DCC0003, (a0)               ; row 27, col 38: right cap = a filled LEFT triangle --
    move.w  #$089E, VDP_DATA               ;   inverse '>' ($9E) + h-flip ($0800), since the font '<' is hollow
.hb_ret:
    rts
.hb_blank:
    bsr     hint_clearrow
    rts
hint_clearrow:
    move.l  #$4D820003, (a0)               ; VDP address: HINT_ROW (27), col 1
    moveq   #38-1, d0
.hb_cr:
    move.w  #$20, VDP_DATA
    dbra    d0, .hb_cr
    rts

; -> a1 = current row's CMD byte on PHRASE/TABLE. Carry set = no command cell (the TABLE
;    row-0 selector). Reads work RAM directly (render context, no Z80 BUSREQ held).
cmd_cell_addr:
    cmpi.b  #SCR_PHRASE, cur_screen
    bne.s   .cca_tbl
    bsr     cur_phrase_addr                 ; a1 = phrase base
    moveq   #0, d0
    move.b  cur_row, d0
    lsl.w   #2, d0                          ; row * 4 (a phrase row = note/instr/cmd/prm)
    lea     2(a1,d0.w), a1                  ; + CMD offset (col 2)
    andi    #$FE, ccr                       ; clear carry -> have a cell
    rts
.cca_tbl:
    bsr     sanitize_cur_table             ; hint/command lookup also indexes the selected table
    moveq   #0, d1
    move.b  cur_row, d1
    subq.b  #1, d1                          ; cur_row 1-16 -> table row 0-15
    bmi.s   .cca_none                       ; row 0 = selector -> no command
    lea     tbl_ram, a1
    moveq   #0, d0
    move.b  cur_table, d0
    lsl.w   #6, d0                          ; table * 64
    lsl.w   #2, d1                          ; row * TROW (4)
    add.w   d1, d0
    lea     2(a1,d0.w), a1                  ; + t_cmd (2)
    andi    #$FE, ccr
    rts
.cca_none:
    ori     #$01, ccr                       ; set carry -> no cell
    rts

; ============================================================
; OPTIONS / PROJECT pages (SMSGGDJ-style field lists)
; ============================================================
draw_dec3:                                ; d3=0..255, d4=char offset; (a0) addr preset
    moveq   #0, d0
    move.b  d3, d0
    divu.w  #100, d0
    move.w  d0, d1
    add.w   #'0', d1
    add.w   d4, d1
    move.w  d1, VDP_DATA
    clr.w   d0
    swap    d0
    divu.w  #10, d0
    move.w  d0, d1
    add.w   #'0', d1
    add.w   d4, d1
    move.w  d1, VDP_DATA
    clr.w   d0
    swap    d0
    add.w   #'0', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

draw_dec4:                                ; d3.w = 0..9999, d4 = char offset; (a0) addr preset
    moveq   #0, d0
    move.w  d3, d0
    divu.w  #1000, d0
    move.w  d0, d1
    add.w   #'0', d1
    add.w   d4, d1
    move.w  d1, VDP_DATA
    clr.w   d0
    swap    d0
    divu.w  #100, d0
    move.w  d0, d1
    add.w   #'0', d1
    add.w   d4, d1
    move.w  d1, VDP_DATA
    clr.w   d0
    swap    d0
    divu.w  #10, d0
    move.w  d0, d1
    add.w   #'0', d1
    add.w   d4, d1
    move.w  d1, VDP_DATA
    clr.w   d0
    swap    d0
    add.w   #'0', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

draw_kb1:                                 ; d0.w = bytes -> "XX.YKB" (one decimal, ROUNDED UP, space-padded); addr preset; preserves d0-d3
    movem.l d0-d3, -(sp)
    andi.l  #$FFFF, d0                        ; clear the high word (divu is 32-bit)
    mulu.w  #10, d0                          ; bytes*10 (<= 239040)
    addi.l  #1023, d0                        ; ceil to the tenth: (bytes*10 + 1023) / 1024
    divu.w  #1024, d0                        ; d0.lo = total tenths of a KB (0..234)
    andi.l  #$FFFF, d0                        ; keep the quotient, drop the remainder
    divu.w  #10, d0                          ; d0.lo = KB whole part, d0.hi = tenth digit
    move.w  d0, d2                           ; KB
    clr.w   d0
    swap    d0                               ; tenth
    move.w  d0, d3                           ; tenth
    moveq   #0, d0
    move.w  d2, d0
    divu.w  #10, d0                          ; d0.lo = tens, d0.hi = ones
    move.w  d0, d1                           ; tens
    clr.w   d0
    swap    d0                               ; ones
    move.w  d0, d2                           ; ones
    moveq   #' ', d0                          ; tens digit, or a leading space when < 10 KB
    tst.w   d1
    beq.s   .kb_tw
    move.w  d1, d0
    add.w   #'0', d0
.kb_tw:
    move.w  d0, VDP_DATA
    move.w  d2, d0                            ; ones
    add.w   #'0', d0
    move.w  d0, VDP_DATA
    move.w  #'.', VDP_DATA
    move.w  d3, d0                            ; tenth
    add.w   #'0', d0
    move.w  d0, VDP_DATA
    move.w  #'K', VDP_DATA
    move.w  #'B', VDP_DATA
    movem.l (sp)+, d0-d3
    rts

groove_bpm:                               ; in d3.b = groove#; out d3.w = BPM (= 1250*len/sum). clobbers d0-d2/a0
    moveq   #0, d0
    move.b  d3, d0
    lsl.w   #4, d0
    lea     grooves, a0
    adda.w  d0, a0                          ; a0 -> the groove
    moveq   #0, d1                          ; length (ticks until a 0 / 16)
    moveq   #0, d2                          ; sum of those ticks
    moveq   #0, d3                          ; index (reuse d3 now the groove# is consumed)
.gb:
    moveq   #0, d0
    move.b  (a0,d3.w), d0
    beq.s   .gbd
    add.w   d0, d2
    addq.w  #1, d1
    addq.w  #1, d3
    cmpi.w  #16, d3
    bne.s   .gb
.gbd:
    moveq   #0, d3
    tst.w   d2
    beq.s   .gbr                            ; empty groove -> BPM 0
    moveq   #0, d0                          ; BPM = tempo_k * length / sum (tempo_k = 1250 @60Hz / 1042 @50Hz)
    move.w  tempo_k, d0
    mulu.w  d1, d0                          ; tempo_k * length
    divu.w  d2, d0                          ; / sum
    move.w  d0, d3
.gbr:
    rts

draw_dec_s:                               ; d3=signed byte, d4=offset; addr preset -> sign + 2 digits
    move.b  d3, d0
    ext.w   d0
    ext.l   d0                              ; clean 32-bit signed (divu uses the full long)
    moveq   #'+', d1
    tst.l   d0
    bpl.s   .ds
    moveq   #'-', d1
    neg.l   d0
.ds:
    add.w   d4, d1
    move.w  d1, VDP_DATA
    divu.w  #10, d0
    move.w  d0, d1
    andi.w  #$0F, d1
    add.w   #'0', d1
    add.w   d4, d1
    move.w  d1, VDP_DATA
    clr.w   d0
    swap    d0
    add.w   #'0', d0
    add.w   d4, d0
    move.w  d0, VDP_DATA
    rts

; NB: no per-render body clear -- clear_grid wipes on entry, and these fields are
; fixed-width so they self-overwrite; clearing rows 5-16 every render overran VBlank.
; ---- HELP: a button reference, built from help.txt -> build/help.i (makehelp.py) ----
; The page data (help_pages / help_pN) is generated from the editable help.txt and
; included with the ROM data (see `include "build/help.i"`). Body draws from row 8 so
; it clears the map-cross (rows 5-7). Per line: $FF ends the page, $00 = a blank row,
; $01,$00 = the @VERSION live stamp, else a NUL-terminated string -- drawn inverted
; (title highlight) if it contains a ':'.
HELP_ROW0  equ 8
HELP_COL0  equ 1
render_help:
    lea     help_pages, a3
    moveq   #0, d0
    move.b  help_page, d0                 ; d-pad-selected page
    lsl.w   #2, d0                          ; *4 (dc.l pointer table)
    movea.l (a3,d0.w), a2                  ; a2 = help_pages[help_page] -> page data
    moveq   #HELP_ROW0, d3                 ; d3 = screen row
.rh_line:
    move.b  (a2), d0
    cmpi.b  #$FF, d0                        ; page terminator?
    beq.s   .rh_done
    cmpi.b  #$01, d0                        ; @VERSION marker?
    beq.s   .rh_ver
    tst.b   d0                              ; $00 = blank row (empty string)?
    beq.s   .rh_blank
    moveq   #0, d2                          ; scan the line for ':' -> title highlight ($60) or 0
    movea.l a2, a4
.rh_scan:
    move.b  (a4)+, d1
    beq.s   .rh_draw
    cmpi.b  #':', d1
    bne.s   .rh_scan
    moveq   #$60, d2
.rh_draw:
    movea.l a2, a1
    moveq   #HELP_COL0, d4
    movem.l d3/a2, -(sp)
    bsr     print_hl                        ; a1=str d3=row d4=col d2=tile offset (0 / $60)
    movem.l (sp)+, d3/a2
.rh_adv:
    tst.b   (a2)+                           ; walk a2 past the NUL terminator
    bne.s   .rh_adv
    addq.b  #1, d3
    bra.s   .rh_line
.rh_blank:
    addq.l  #1, a2                          ; skip the empty string's NUL
    addq.b  #1, d3
    bra.s   .rh_line
.rh_ver:                                    ; live version + build stamp
    moveq   #HELP_COL0, d4
    lea     ver_str, a1
    movem.l d3/a2, -(sp)
    bsr     print_at
    movem.l (sp)+, d3/a2
    moveq   #HELP_COL0+6, d4
    lea     git_hash_str, a1
    movem.l d3/a2, -(sp)
    bsr     print_at
    movem.l (sp)+, d3/a2
    addq.l  #2, a2                          ; skip the $01 marker + its NUL
    addq.b  #1, d3
    bra.s   .rh_line
.rh_done:
    rts
    even

render_opts:                              ; VID(0) SYNC(1) PAL(2) -- render_kit idiom
    moveq   #3, d3                          ; read-only build stamp above the fields: VER  <ver> <git>
    moveq   #1, d4
    lea     str_o_ver, a1
    bsr     print_at
    moveq   #3, d3
    moveq   #9, d4
    lea     ver_str, a1
    bsr     print_at
    moveq   #3, d3
    moveq   #15, d4
    lea     git_hash_str, a1
    bsr     print_at
    moveq   #5, d3                          ; VIDEO (cur_row 0) at row 5
    moveq   #1, d4
    lea     str_o_vid, a1
    bsr     print_at
    moveq   #0, d2
    tst.b   cur_row
    bne.s   .ov
    moveq   #$60, d2
.ov:
    moveq   #0, d1
    move.b  opt_vid, d1
    cmpi.w  #2, d1
    bls.s   .ovc
    moveq   #2, d1
.ovc:
    lsl.w   #2, d1
    lea     vid_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #5, d3
    moveq   #10, d4                          ; value column at 10 (aligns with AUDITION)
    bsr     print_hl
    moveq   #6, d3                          ; CLOCK (cur_row 1) at row 6
    moveq   #1, d4
    lea     str_o_clock, a1
    bsr     print_at
    moveq   #0, d2
    cmpi.b  #1, cur_row
    bne.s   .ock
    moveq   #$60, d2
.ock:
    moveq   #0, d1
    move.b  opt_clock, d1
    cmpi.w  #2, d1
    bls.s   .okc
    moveq   #2, d1
.okc:
    lsl.w   #2, d1
    lea     vid_lbl, a1                      ; CLOCK shares the AUTO/NTSC/PAL value labels
    move.l  (a1,d1.w), a1
    moveq   #6, d3
    moveq   #10, d4
    bsr     print_hl
    moveq   #8, d3                          ; SYNC (cur_row 2) at row 8 (blank row after the region pair)
    moveq   #1, d4
    lea     str_o_sync, a1
    bsr     print_at
    moveq   #0, d2
    cmpi.b  #2, cur_row
    bne.s   .os
    moveq   #$60, d2
.os:
    moveq   #0, d1
    move.b  opt_sync, d1
    cmpi.w  #5, d1
    bls.s   .osc
    moveq   #5, d1
.osc:
    lsl.w   #2, d1
    lea     sync_lbl, a1
    move.l  (a1,d1.w), a1
    move.l  #$44140003, (a0)               ; blank the value field (row 8, cols 10-22) first, so the wide
    moveq   #13-1, d0                       ; "MIDI TAKEOVER" clears when you cycle back to a short mode
.os_clr:
    move.w  #' ', VDP_DATA
    dbra    d0, .os_clr
    moveq   #8, d3                          ; SYNC value at row 8
    moveq   #10, d4
    bsr     print_hl
    moveq   #10, d3                         ; COLOUR (cur_row 3) at row 10 (blank row after SYNC)
    moveq   #1, d4
    lea     str_o_pal, a1
    bsr     print_at
    move.l  #$45140003, (a0)                ; COLOUR digit at row 10 col 10
    move.b  opt_pal, d3
    moveq   #0, d4
    cmpi.b  #3, cur_row
    bne.s   .op
    moveq   #$60, d4
.op:
    bsr     draw_hex1
    moveq   #11, d3                         ; CLON (cur_row 4) at row 11
    moveq   #1, d4
    lea     str_o_clon, a1
    bsr     print_at
    moveq   #0, d2
    cmpi.b  #4, cur_row
    bne.s   .ocl
    moveq   #$60, d2
.ocl:
    moveq   #0, d1
    move.b  opt_clon, d1
    andi.w  #1, d1
    lsl.w   #2, d1
    lea     clon_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #11, d3                         ; CLONE value at row 11
    moveq   #10, d4
    bsr     print_hl
    moveq   #12, d3                         ; AUDIT (cur_row 5) at row 12
    moveq   #1, d4
    lea     str_o_audit, a1
    bsr     print_at
    move.l  #$46140003, (a0)                ; AUDITION toggle box at row 12 col 10 (like the LFO ON toggle)
    moveq   #0, d2
    cmpi.b  #5, cur_row
    bne.s   .oau
    moveq   #$60, d2                        ; highlight when this row is selected
.oau:
    moveq   #0, d1
    move.b  opt_audit, d1
    andi.w  #1, d1
    add.w   d1, d1                          ; 0/1 -> $7B off-box / $7D on-box
    addi.w  #$7B, d1
    add.w   d2, d1                          ; + highlight (inverse tile)
    move.w  d1, VDP_DATA                     ; AUDIT box
    moveq   #13, d3                          ; HINTS (cur_row 6) at row 13 -- toggles the INSTR hint row
    moveq   #1, d4
    lea     str_o_hints, a1
    bsr     print_at
    move.l  #$46940003, (a0)                ; HINTS toggle box at row 13 col 10
    moveq   #0, d2
    cmpi.b  #6, cur_row
    bne.s   .ohi
    moveq   #$60, d2
.ohi:
    moveq   #0, d1
    move.b  opt_hints, d1
    andi.w  #1, d1
    add.w   d1, d1                          ; 0/1 -> $7B off-box / $7D on-box
    addi.w  #$7B, d1
    add.w   d2, d1
    move.w  d1, VDP_DATA
    ; MIDI monitor (only in SYNC=MIDI): rolling decoded-event count + last status/d1/d2.
    ; The console half of the bring-up diagnostic (MIDI_LESSONS_FROM_SMSGGDJ §6): if the
    ; count climbs as you play, the console is decoding -> a silent voice is downstream
    ; (a stale bridge or the note protocol), not the read. Blank line above (row 14).
    cmpi.b  #4, opt_sync
    bne.s   .oo_clearmon                     ; not MIDI -> blank the monitor rows (don't leave stale text)
    moveq   #15, d3                          ; static labels only ("MIDI RX", "LAST"); the values are
    moveq   #1, d4                           ; live-refreshed every frame by render_midi_mon (not d7-gated)
    lea     str_o_midirx, a1
    bsr     print_at
    moveq   #16, d3
    moveq   #1, d4
    lea     str_o_midilast, a1
    bsr     print_at
    rts
.oo_clearmon:                                ; blank rows 15-16 cols 1-16 when leaving MIDI mode
    move.l  #$47820003, (a0)
    moveq   #16-1, d0
.oo_cm1:
    move.w  #' ', VDP_DATA
    dbra    d0, .oo_cm1
    move.l  #$48020003, (a0)
    moveq   #16-1, d0
.oo_cm2:
    move.w  #' ', VDP_DATA
    dbra    d0, .oo_cm2
    rts                                     ; OPTIONS = VID / CLOCK / SYNC / PALETTE / CLON / AUDIT / HINTS

; MIDI monitor VALUES, redrawn EVERY frame from .gd (not gated on d7) so the count/last
; bytes update live while you watch -- the previous d7-gated draw only refreshed on a
; cursor move. Absolute VDP addressing (a0 may have moved). Only on OPTIONS + MIDI mode.
render_midi_mon:
    cmpi.b  #SCR_OPTS, cur_screen
    bne.s   .mm_ret
    cmpi.b  #4, opt_sync
    bne.s   .mm_ret
    move.l  #$47920003, VDP_CTRL           ; row15 col9: 4-hex rolling event counter
    move.b  midi_dbg_ctr, d3
    moveq   #0, d4
    bsr     draw_hex2
    move.b  midi_dbg_ctr+1, d3
    moveq   #0, d4
    bsr     draw_hex2
    move.l  #$480C0003, VDP_CTRL           ; row16 col6: last status / data1 / data2
    move.b  midi_dbg_st, d3
    moveq   #0, d4
    bsr     draw_hex2
    move.w  #' ', VDP_DATA
    move.b  midi_dbg_d1, d3
    moveq   #0, d4
    bsr     draw_hex2
    move.w  #' ', VDP_DATA
    move.b  midi_dbg_d2, d3
    moveq   #0, d4
    bsr     draw_hex2
.mm_ret:
    rts

; Apply the two region settings live. VIDEO (opt_vid) -> eff_pal: tempo constant (tempo_k) + VDP
; display mode (V28 224-line / V30 240-line). CLOCK (opt_clock) -> pitch tables (note_base/fnum_base).
; AUTO on either reads the VDP status PAL bit. Call at boot (after load_config) and on every OPTIONS
; edit, so VIDEO/CLOCK take effect immediately. Clobbers d0/d1/a1/a2.
resolve_vid:
    move.b  opt_vid, d0                    ; --- VIDEO: tempo + VDP display mode ---
    cmpi.b  #2, d0                          ; AUTO -> detect the console from the VDP status PAL bit
    bne.s   .rv_vhave
    move.w  VDP_CTRL, d0                    ; VDP status word: bit 0 = 1 on a PAL console
.rv_vhave:
    andi.w  #1, d0
    move.b  d0, eff_pal
    move.w  #1250, tempo_k                  ; 60Hz: frames-per-row = 1250/BPM
    move.w  #$8174, d1                      ; VDP reg 1 = $74 (V28 / 224-line)
    tst.b   d0
    beq.s   .rv_vapply
    move.w  #1042, tempo_k                  ; 50Hz: 1042/BPM keeps the same real-time tempo for a given BPM
    move.w  #$817C, d1                      ; V30 / 240-line (PAL fills the taller frame)
.rv_vapply:
    move.w  d1, VDP_CTRL                    ; write the mode register (takes effect on the next frame)
    move.b  opt_clock, d0                  ; --- CLOCK: pitch tables (independent of VIDEO) ---
    cmpi.b  #2, d0                          ; AUTO -> VDP status PAL bit
    bne.s   .rv_chave
    move.w  VDP_CTRL, d0
.rv_chave:
    andi.w  #1, d0
    lea     notetable, a1                   ; NTSC PSG periods + wave increments
    lea     fm_fnum, a2                     ; NTSC FM F-numbers
    tst.b   d0
    beq.s   .rv_cpitch
    lea     notetable+PAL_NOTES, a1         ; PAL
    lea     fm_fnum_pal, a2
.rv_cpitch:
    move.l  a1, note_base
    move.l  a2, fnum_base
    rts

render_echo:                              ; MODE / TAP1 TAP2 / RD1 RD2 / STER
    moveq   #5, d3                          ; MODE (cur_row 0)
    moveq   #1, d4
    lea     str_e_mode, a1
    bsr     print_at
    moveq   #0, d2
    tst.b   cur_row
    bne.s   .e_m1
    moveq   #$60, d2
.e_m1:
    moveq   #0, d1
    move.b  echo_mode, d1
    cmpi.b  #4, d1
    bls.s   .e_mc
    moveq   #0, d1
.e_mc:
    lsl.w   #2, d1
    lea     emode_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #5, d3
    moveq   #8, d4
    bsr     print_hl
    moveq   #7, d3                          ; TAP1 (cur_row 1) at row 7
    moveq   #1, d4
    lea     str_e_tap1, a1
    bsr     print_at
    move.l  #$43900003, (a0)
    move.b  echo_tap1, d3
    moveq   #0, d4
    cmpi.b  #1, cur_row
    bne.s   .e_t1
    moveq   #$60, d4
.e_t1:
    bsr     draw_hex2
    moveq   #8, d3                          ; TAP2 (cur_row 2) at row 8
    moveq   #1, d4
    lea     str_e_tap2, a1
    bsr     print_at
    move.l  #$44100003, (a0)
    move.b  echo_tap2, d3
    moveq   #0, d4
    cmpi.b  #2, cur_row
    bne.s   .e_t2
    moveq   #$60, d4
.e_t2:
    bsr     draw_hex2
    moveq   #10, d3                         ; RD1 (cur_row 3) at row 10
    moveq   #1, d4
    lea     str_e_rd1, a1
    bsr     print_at
    move.l  #$45100003, (a0)
    move.b  echo_rd1, d3
    moveq   #0, d4
    cmpi.b  #3, cur_row
    bne.s   .e_r1
    moveq   #$60, d4
.e_r1:
    bsr     draw_hex2
    moveq   #11, d3                         ; RD2 (cur_row 4) at row 11
    moveq   #1, d4
    lea     str_e_rd2, a1
    bsr     print_at
    move.l  #$45900003, (a0)
    move.b  echo_rd2, d3
    moveq   #0, d4
    cmpi.b  #4, cur_row
    bne.s   .e_r2
    moveq   #$60, d4
.e_r2:
    bsr     draw_hex2
    moveq   #13, d3                         ; STER (cur_row 5) at row 13
    moveq   #1, d4
    lea     str_e_ster, a1
    bsr     print_at
    moveq   #0, d2
    cmpi.b  #5, cur_row
    bne.s   .e_s1
    moveq   #$60, d2
.e_s1:
    moveq   #0, d1
    move.b  echo_ster, d1
    andi.w  #1, d1
    lsl.w   #2, d1
    lea     e_onoff_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #13, d3
    moveq   #8, d4
    bsr     print_hl
    rts

render_groove:                            ; GRV selector (cur_row 0) + 16 tick values (cur_row 1-16)
    moveq   #3, d3                          ; "GRV" + groove number at row 3
    moveq   #1, d4
    lea     str_grv, a1
    bsr     print_at
    move.l  #$418A0003, (a0)               ; groove # cell (row 3, col 5)
    move.b  cur_groove, d3
    moveq   #0, d4
    tst.b   cur_row
    bne.s   .ng_nsel
    moveq   #$60, d4
.ng_nsel:
    bsr     draw_hex2
    moveq   #3, d3                          ; BPM readout (derived from this groove) at row 3, col 10
    moveq   #10, d4
    lea     str_bpm, a1
    bsr     print_at
    move.b  cur_groove, d3
    bsr     groove_bpm                     ; d3 = BPM (clobbers a0)
    lea     VDP_CTRL, a0
    move.l  #$419C0003, (a0)               ; (row 3, col 14)
    moveq   #0, d4
    bsr     draw_dec4
    moveq   #0, d6                          ; tick index 0..15
.gr:
    moveq   #0, d0                          ; clear high word (VDP command needs a clean 2nd word)
    move.w  d6, d0                          ; index label at (GRID_TOP+d6, col 1)
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    addq.w  #1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    move.b  d6, d3
    moveq   #0, d4
    bsr     draw_hex2
    moveq   #0, d0                          ; clear high word again before the value cell address
    move.w  d6, d0                          ; tick value at (GRID_TOP+d6, col 5)
    addi.w  #GRID_TOP, d0
    lsl.w   #6, d0
    addi.w  #5, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     grooves, a1                    ; a1 -> grooves[cur_groove*16 + d6]
    moveq   #0, d0
    move.b  cur_groove, d0
    lsl.w   #4, d0
    add.w   d6, d0
    move.b  (a1,d0.w), d3
    moveq   #0, d4                          ; highlight if cursor is on this tick (cur_row-1 == d6)
    move.b  cur_row, d0
    subq.b  #1, d0
    cmp.b   d6, d0
    bne.s   .gr_nh
    moveq   #$60, d4
.gr_nh:
    bsr     draw_hex2
    addq.w  #1, d6
    cmpi.w  #16, d6
    bne.s   .gr
    rts

render_proj:                              ; TMPO TSP MODE / NEW DEMO / SLOT / SAVE LOAD
    moveq   #3, d3                           ; song NAME at row 3 -- drawn FIRST (ample VBlank budget for the cursor highlight)
    moveq   #1, d4
    lea     str_pname, a1
    bsr     print_at
    lea     VDP_CTRL, a0                    ; (print_at may leave a0 off the control port)
    moveq   #3, d0                           ; chars at row 3, col 6 (computed like print_at)
    lsl.w   #6, d0
    addq.w  #6, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     song_title, a2
    moveq   #0, d5
.ppn_m:
    moveq   #0, d3
    move.b  (a2,d5.w), d3
    cmpi.b  #$FF, d3
    beq.s   .ppn_b
    tst.b   d3
    bne.s   .ppn_w
.ppn_b:
    moveq   #' ', d3
.ppn_w:
    move.w  d3, VDP_DATA
    addq.w  #1, d5
    cmpi.w  #8, d5
    bne.s   .ppn_m
    moveq   #4, d0                           ; clear the marker row (row 4, cols 6-13) so the old marker doesn't linger
    lsl.w   #6, d0
    addq.w  #6, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #8-1, d5
.ppn_mclr:
    move.w  #' ', VDP_DATA
    dbra    d5, .ppn_mclr
    ; (the song name is read-only on PROJECT -- rename only in FILES; no edit cursor here)
    moveq   #5, d3
    moveq   #1, d4
    lea     str_p_tmpo, a1
    bsr     print_at
    move.b  groove_sel, d3                 ; TMPO now shows the active groove's BPM (grooves are the clock)
    bsr     groove_bpm                     ; d3 = BPM (clobbers a0)
    lea     VDP_CTRL, a0
    move.l  #$42900003, (a0)
    moveq   #0, d4
    tst.b   cur_row
    bne.s   .pt
    moveq   #$60, d4
.pt:
    bsr     draw_dec4
    moveq   #6, d3
    moveq   #1, d4
    lea     str_tsp, a1
    bsr     print_at
    move.l  #$43100003, (a0)
    move.b  proj_tsp, d3
    moveq   #0, d4
    cmpi.b  #1, cur_row
    bne.s   .ps
    moveq   #$60, d4
.ps:
    bsr     draw_hex2                       ; raw byte: 01+ = up, FF- = down (like every TSP field)
    moveq   #7, d3
    moveq   #1, d4
    lea     str_mode, a1
    bsr     print_at
    moveq   #0, d2
    cmpi.b  #2, cur_row
    bne.s   .pm
    moveq   #$60, d2
.pm:
    moveq   #0, d1
    move.b  proj_mode, d1
    cmpi.w  #1, d1
    bls.s   .pmc
    moveq   #1, d1
.pmc:
    lsl.w   #2, d1
    lea     pmode_lbl, a1
    move.l  (a1,d1.w), a1
    moveq   #7, d3
    moveq   #8, d4
    bsr     print_hl
    moveq   #9, d3                           ; LFO (PROJECT stripped of save/load -> OPTIONS; sits right after MODE)
    moveq   #1, d4
    lea     str_p_lfo, a1
    bsr     print_at
    moveq   #0, d2                            ; highlight when the LFO row is the cursor
    cmpi.b  #3, cur_row
    bne.s   .plf
    moveq   #$60, d2
.plf:
    move.l  #$44900003, (a0)                ; row 9, col 8
    moveq   #0, d3                            ; box: g_lfo 0 = off ($7B), 1-8 = on ($7D) -- same as the LFO screen
    tst.b   g_lfo
    beq.s   .plf_box
    moveq   #1, d3
.plf_box:
    add.w   d3, d3
    addi.w  #$7B, d3
    add.w   d2, d3
    move.w  d3, VDP_DATA                      ; the on/off box glyph
    move.w  #' ', VDP_DATA                    ; gap
    tst.b   g_lfo                            ; rate digit beside it: 0-7 when on, blank when off
    bne.s   .plf_on
    move.w  #' ', VDP_DATA
    bra.s   .plf_d
.plf_on:
    moveq   #0, d3
    move.b  g_lfo, d3
    subq.b  #1, d3
    addi.w  #'0', d3
    add.w   d2, d3
    move.w  d3, VDP_DATA
.plf_d:
    moveq   #10, d3                          ; SLID: CONT tempo-glide length in bars (0=instant, 1-16)
    moveq   #1, d4
    lea     str_p_slid, a1
    bsr     print_at
    move.l  #$45100003, (a0)                ; row 10, col 8
    moveq   #0, d4
    cmpi.b  #4, cur_row
    bne.s   .psld
    moveq   #$60, d4
.psld:
    move.b  cont_slid, d3
    bsr     draw_hex2
    moveq   #12, d3                          ; SCALE KEY (cur_row 5) at row 12 (blank row after SLID) -- root note
    moveq   #1, d4
    lea     str_p_skey, a1
    bsr     print_at
    move.l  #$46100003, (a0)                ; row 12, col 8
    moveq   #0, d2
    cmpi.b  #5, cur_row
    bne.s   .pky
    moveq   #$60, d2
.pky:
    moveq   #0, d1
    move.b  scale_key, d1
    andi.w  #$0F, d1
    add.w   d1, d1                            ; key * 2 (2 chars per name)
    lea     key_names, a1
    move.b  (a1,d1.w), d3
    andi.w  #$00FF, d3
    add.w   d2, d3
    move.w  d3, VDP_DATA
    move.b  (1,a1,d1.w), d3
    andi.w  #$00FF, d3
    add.w   d2, d3
    move.w  d3, VDP_DATA
    moveq   #13, d3                          ; SCALE TYPE (cur_row 6) at row 13 -- the mode name
    moveq   #1, d4
    lea     str_p_styp, a1
    bsr     print_at
    moveq   #0, d2
    cmpi.b  #6, cur_row
    bne.s   .pty
    moveq   #$60, d2
.pty:
    moveq   #0, d1
    move.b  scale_type, d1
    andi.w  #$0F, d1
    lsl.w   #2, d1
    lea     scale_names, a1
    move.l  (a1,d1.w), a1
    moveq   #13, d3
    moveq   #8, d4
    bsr     print_hl
    moveq   #15, d3                          ; status line: SAVED / UNSAVED (blank row after SCALE)
    moveq   #1, d4
    lea     str_saved, a1
    tst.b   song_dirty
    beq.s   .pp_cl
    lea     str_unsaved, a1
.pp_cl:
    bsr     print_at
    moveq   #17, d3                          ; confirm prompt when a destructive action is armed
    moveq   #1, d4
    lea     str_blank15, a1
    tst.b   proj_armed
    beq.s   .pp_na
    lea     str_sure, a1
.pp_na:
    bra     print_at

edit_opts:                                ; B+dpad on OPTIONS: adjust the current field
    move.b  cur_row, d0
    beq.s   .eo_vid                          ; 0 = VIDEO
    cmpi.b  #1, d0
    beq.s   .eo_clock                        ; 1 = CLOCK
    cmpi.b  #2, d0
    beq.s   .eo_sync                         ; 2 = SYNC
    cmpi.b  #3, d0
    bne.s   .eo_n3
    lea     opt_pal, a1                     ; 3 = COLOUR (0..7)
    moveq   #7, d3
    moveq   #1, d4
    bra.s   .eo_apply
.eo_n3:
    cmpi.b  #4, d0
    bne.s   .eo_n4
    lea     opt_clon, a1                    ; 4 = CLON SLIM/DEEP
    moveq   #1, d3
    moveq   #1, d4
    bra.s   .eo_apply
.eo_n4:
    cmpi.b  #6, d0                            ; 6 = HINTS
    beq.s   .eo_hints
.eo_audit:
    lea     opt_audit, a1                   ; 5 = AUDIT ON/OFF
    moveq   #1, d3
    moveq   #1, d4
    bra.s   .eo_apply
.eo_hints:
    lea     opt_hints, a1                   ; 6 = HINTS ON/OFF (not persisted)
    moveq   #1, d3
    moveq   #1, d4
    bra.s   .eo_apply
.eo_vid:
    lea     opt_vid, a1
    moveq   #2, d3
    moveq   #1, d4
    bra.s   .eo_apply
.eo_clock:
    lea     opt_clock, a1
    moveq   #2, d3
    moveq   #1, d4
    bra.s   .eo_apply
.eo_sync:
    lea     opt_sync, a1
    moveq   #5, d3                          ; OFF/OUT/PULSE/IN/MIDI/IN24
    moveq   #1, d4
.eo_apply:
    bsr     adj_field                       ; SYNC cycles OFF/OUT/PULSE/IN/MIDI/IN24 -- MIDI now selectable
                                            ;   (ESP32-S3 note-takeover bridge wired + flashed 2026-07-06)
    bsr     resolve_vid                     ; VID edits take effect immediately (region + VDP mode + tempo)
    bsr     apply_palette                   ; re-apply UI palette (harmless for VID/SYNC)
    bsr     save_config                     ; persist OPTIONS to SRAM
    rts

; ---- 8 UI palettes: c0 background, c1 text/cursor-block, c2 cursor glyph (= bg). MD $0BGR. ----
    dc.b    "GMDJPAL0"              ; locator for the browser palette ROM-patcher (PALETTE.md §5)
pal_table:                          ; SMSGGDJ's 8 schemes (SMS 2:2:2 -> MD: 1->$4 2->$A 3->$E)
    dc.w $0000, $0EEE, $0000        ; 0 BLK   white on black (default)
    dc.w $0EEE, $0000, $0EEE        ; 1 WHT   black on white
    dc.w $0E40, $00EE, $0E40        ; 2 KIDD  yellow on sky blue (SMSGGDJ $34/$0F)
    dc.w $0002, $00AE, $0002        ; 3 AMBR  amber terminal
    dc.w $0400, $0EE0, $0400        ; 4 CYAN  cyan on navy
    dc.w $0404, $0E0E, $0404        ; 5 PINK  magenta on purple
    dc.w $0EA4, $0A0E, $0EA4        ; 6 NEON  neon pink on light blue
    dc.w $0440, $0AE4, $0440        ; 7 MINT  mint on dark teal

apply_palette:                            ; load pal_table[opt_pal] into CRAM colours 0-2
    lea     VDP_CTRL, a0
    move.l  #$C0000000, (a0)
    moveq   #0, d0
    move.b  opt_pal, d0
    mulu.w  #6, d0                          ; 3 words per palette
    lea     pal_table, a1
    adda.w  d0, a1
    move.w  (a1)+, VDP_DATA
    move.w  (a1)+, VDP_DATA
    move.w  (a1)+, VDP_DATA
    rts

; ---- config block in cart SRAM ($A130F1-gated). Persists the OPTIONS across power.
; Uses sram_at (stride-aware, like the directory/songs) at logical CONFIG_OFS, CLEAR of the
; directory signature (DIR_SIG=8). Fields step by d5: magic, pal, vid, sync, clon, audit, marker.
; (Was at hardcoded $200001+i, which collided with DIR_SIG on a linear cart -> wiped the song dir.)
save_config:
    movem.l d0-d5/a1, -(sp)
    moveq   #CONFIG_OFS, d0
    bsr     sram_at
    beq.s   .sc_x                            ; no SRAM -> nothing to do
    move.b  #$A5, (a1)                       ; magic
    adda.l  d5, a1
    move.b  opt_pal, (a1)
    adda.l  d5, a1
    move.b  opt_vid, (a1)
    adda.l  d5, a1
    move.b  opt_sync, (a1)
    adda.l  d5, a1
    move.b  opt_clon, (a1)
    adda.l  d5, a1
    move.b  opt_audit, (a1)
    adda.l  d5, a1
    move.b  #$5A, (a1)                       ; extended-config marker (audit present)
    adda.l  d5, a1
    move.b  opt_clock, (a1)                  ; CLOCK region (v0.13+)
    adda.l  d5, a1
    move.b  #$C3, (a1)                       ; CLOCK-present marker
    move.b  #0, $A130F1                      ; unmap (protect)
.sc_x:
    movem.l (sp)+, d0-d5/a1
    rts
load_config:                               ; called at boot (after sram_init) + after every OPTIONS edit
    movem.l d0-d5/a1, -(sp)
    moveq   #CONFIG_OFS, d0
    bsr     sram_at
    beq     .lcdone                          ; no SRAM -> keep boot defaults
    cmpi.b  #$A5, (a1)                       ; valid config?
    bne     .lcunmap
    adda.l  d5, a1
    move.b  (a1), opt_pal
    adda.l  d5, a1
    move.b  (a1), opt_vid
    adda.l  d5, a1
    move.b  (a1), opt_sync
    adda.l  d5, a1
    move.b  (a1), opt_clon
    cmpi.b  #1, opt_clon                    ; clamp a stale/garbage clone-depth byte to SLIM
    bls.s   .lcclok
    move.b  #0, opt_clon
.lcclok:
    adda.l  d5, a1                           ; -> opt_audit
    move.b  (a1), opt_audit
    adda.l  d5, a1                           ; -> extended-config marker
    move.b  #2, opt_clock                    ; default CLOCK = AUTO (overridden if the v0.13 field is present)
    cmpi.b  #$5A, (a1)                       ; marker present? (pre-audit configs lack it)
    bne.s   .lcauon                          ;   absent -> default AUDIT ON, CLOCK AUTO
    cmpi.b  #1, opt_audit                   ; clamp a stale/garbage audition byte to ON
    bhi.s   .lcauon
    adda.l  d5, a1                           ; -> CLOCK field
    move.b  (a1), d0
    adda.l  d5, a1                           ; -> CLOCK-present marker
    cmpi.b  #$C3, (a1)                       ; CLOCK field present (v0.13+ config)?
    bne.s   .lcsync                          ;   absent (v0.12 config) -> keep AUTO
    cmpi.b  #2, d0                            ; valid 0-2?
    bhi.s   .lcsync
    move.b  d0, opt_clock
    bra.s   .lcsync
.lcauon:
    move.b  #1, opt_audit
.lcsync:
.lcunmap:
    move.b  #0, $A130F1
.lcdone:
    movem.l (sp)+, d0-d5/a1
    rts

; Private host-player boot request. The renderer writes "PLY1" at logical SRAM
; CONFIG_OFS+9 followed by a big-endian 10-bit hardware-voice mask. Normal saves never
; contain this marker, so the tracker retains its ordinary blank/stopped boot behaviour.
; Keeping the request in SRAM lets an unmodified libretro API carry a .gmdj into the
; real ROM engine: the host only populates SAVE_RAM before the first emulated frame.
player_autoboot:
    movem.l d0-d7/a0-a3, -(sp)
    moveq   #CONFIG_OFS+9, d0
    bsr     sram_at
    beq     .pab_done
    cmpi.b  #'P', (a1)
    bne     .pab_unmap
    adda.l  d5, a1
    cmpi.b  #'L', (a1)
    bne     .pab_unmap
    adda.l  d5, a1
    cmpi.b  #'Y', (a1)
    bne     .pab_unmap
    adda.l  d5, a1
    cmpi.b  #'1', (a1)
    bne     .pab_unmap
    adda.l  d5, a1
    moveq   #0, d6                         ; render mask, big-endian like directory words
    move.b  (a1), d6
    lsl.w   #8, d6
    adda.l  d5, a1
    move.b  (a1), d6
    andi.w  #$03FF, d6
    move.b  #0, $A130F1                   ; unmap before the directory loader maps SRAM itself
    moveq   #0, d0                         ; first valid directory song
    bsr     dir_nth
    tst.l   d0
    bmi.s   .pab_done
    bsr     dir_load
    tst.b   load_ok                       ; v0.18+: never start after a rejected/corrupt payload
    beq.s   .pab_done
    move.w  d6, player_mask
    move.b  #1, player_active
    move.b  #0, opt_sync                  ; rendering always uses the emulated internal clock
    move.b  #0, sync_shadow
    move.b  #0, proj_mode                 ; play the arranged SONG even if the save was left in LIVE
    move.b  #0, play_mode
    move.b  #0, play_from
    move.b  #SCR_SONG, cur_screen
    move.b  #1, playing
    bsr     engine_play_reset
    move.b  #1, need_clear
    bra.s   .pab_done
.pab_unmap:
    move.b  #0, $A130F1
.pab_done:
    movem.l (sp)+, d0-d7/a0-a3
    rts

; SRAM probe: detect layout (odd-byte 8-bit vs linear) + size (mirror walk). Saves/restores the
; config bytes it clobbers. Result in sram_layout (0 none / 1 odd / 2 linear) + sram_size (KB).
sram_probe:
    movem.l d0-d7/a1, -(sp)
    move.b  #1, $A130F1                   ; map SRAM
    move.b  $00200001, d4                 ; stash the bytes we clobber (config lives here)
    move.b  $00200002, d5
    move.b  $00200003, d6
    move.b  #$5A, $00200001              ; layout: distinct values into 2 odd + 1 even byte
    move.b  #$3C, $00200002
    move.b  #$A7, $00200003
    moveq   #0, d0                          ; 0 = no SRAM
    cmpi.b  #$5A, $00200001
    bne     .sp_none
    cmpi.b  #$A7, $00200003              ; both odd bytes held their distinct values?
    bne     .sp_none
    moveq   #1, d0                          ; -> odd-byte SRAM
    cmpi.b  #$3C, $00200002              ; did the even byte stick too?
    bne.s   .sp_lay
    moveq   #2, d0                          ; -> linear SRAM
.sp_lay:
    move.b  d0, sram_layout
    moveq   #1, d7                          ; address shift: odd-byte = *2, linear = *1
    cmpi.b  #2, d0
    bne.s   .sp_szw
    moveq   #0, d7
.sp_szw:
    moveq   #64, d3                         ; default: the full declared range (no alias found)
    move.l  #8192, d2
    bsr.s   .sp_alias
    beq.s   .sp_8
    move.l  #16384, d2
    bsr.s   .sp_alias
    beq.s   .sp_16
    move.l  #32768, d2
    bsr.s   .sp_alias
    bne.s   .sp_set
    moveq   #32, d3
    bra.s   .sp_set
.sp_8:
    moveq   #8, d3
    bra.s   .sp_set
.sp_16:
    moveq   #16, d3
.sp_set:
    move.b  d3, sram_size
    bra.s   .sp_restore
.sp_none:
    move.b  #0, sram_layout               ; no SRAM
    move.b  #0, sram_size
.sp_restore:
    move.b  d4, $00200001                 ; restore the config bytes
    move.b  d5, $00200002
    move.b  d6, $00200003
    move.b  #0, $A130F1                   ; unmap (protect)
    movem.l (sp)+, d0-d7/a1
    rts
.sp_alias:                                ; d2 = logical offset, d7 = shift; Z set if it aliases logical 0
    move.b  #$11, $00200001              ; A at logical 0
    move.l  #$00200001, a1
    move.l  d2, d0
    lsl.l   d7, d0
    adda.l  d0, a1
    move.b  (a1), d1                     ; preserve the probed boundary (it may contain a saved song)
    move.b  #$22, (a1)                     ; B at the boundary
    cmpi.b  #$22, $00200001              ; logical 0 reads B -> the boundary aliases it
    sne     d0                            ; retain the comparison while restoring the boundary byte
    move.b  d1, (a1)
    tst.b   d0                            ; Z set = alias, matching the caller's BEQ branches
    rts

; ============================================================================================
; M8 song save/load: flat work-RAM block <-> cart SRAM. Stride from the probe (odd-byte x2/linear x1).
; The scattered song-level globals are staged into the head slot ($FF0000) on save, unpacked on load.
; ============================================================================================
GLOB_N     equ 12
GLOB_LFO_OFS equ $10                       ; reserved globals bytes $10-$6F hold 16 * 6-byte LFO records
GLOB_LFO_LEN equ NLFO*LF_SIZE
    ifgt GLOB_LFO_OFS+GLOB_LFO_LEN-256
        fail "FM LFO save image overruns the 256-byte globals block"
    endc
glob_tab:                                  ; song-level globals, in head-slot order ($FF0000+i)
    dc.l    proj_tsp, proj_mode, proj_groove, g_lfo
    dc.l    echo_mode, echo_tap1, echo_tap2, echo_rd1, echo_rd2, echo_ster
    dc.l    scale_key, scale_type          ; SCALE (appended: old saves read these slots as 0 = C CHROMATIC)
save_magic: dc.b "GMDDJ", 1                ; 5-char magic + version 1
def_title:  dc.b "SONG    "                ; 8-char default song name
str_pname:  dc.b "NAME",0
str_curs:   dc.b "~",0
    even

gather_globals:                            ; scattered globals -> head slot, then clear the reserved tail
    movem.l d0/a0-a2, -(sp)
    lea     glob_tab, a0
    lea     SAVE_BASE, a1
    moveq   #GLOB_N-1, d0
.gg:
    movea.l (a0)+, a2
    move.b  (a2), (a1)+
    dbra    d0, .gg
    move.w  #(256-GLOB_N)-1, d0            ; clear $FF000A..$FF00FF so the globals block saves clean
.ggz:
    clr.b   (a1)+
    dbra    d0, .ggz
    lea     lfo_cfg, a0                    ; persist the software-FM-LFO configuration, not its phase/meters
    lea     SAVE_BASE+GLOB_LFO_OFS, a1
    moveq   #GLOB_LFO_LEN-1, d0
.ggl:
    move.b  (a0)+, (a1)+
    dbra    d0, .ggl
    movem.l (sp)+, d0/a0-a2
    rts

scatter_globals:                           ; head slot -> scattered globals
    movem.l d0/a0-a2, -(sp)
    lea     glob_tab, a0
    lea     SAVE_BASE, a1
    moveq   #GLOB_N-1, d0
.sg:
    movea.l (a0)+, a2
    move.b  (a1)+, (a2)
    dbra    d0, .sg
    lea     SAVE_BASE+GLOB_LFO_OFS, a0
    lea     lfo_cfg, a1
    moveq   #GLOB_LFO_LEN-1, d0
.sgl:
    move.b  (a0)+, (a1)+
    dbra    d0, .sgl
    bsr     sanitize_lfo_cfg               ; reject unsafe/out-of-editor-range values in imported saves
    bsr     reset_lfo_runtime              ; configuration is song data; phase and AMP meters are transient
    bsr     sanitize_song                  ; loaded pools -> clamp indices (see below)
    movem.l (sp)+, d0/a0-a2
    rts

sanitize_lfo_cfg:                          ; clamp all loaded records to values the LFO editor can create
    movem.l d0-d2/a0, -(sp)
    lea     lfo_cfg, a0
    moveq   #NLFO-1, d0
.slf_rec:
    move.b  (LF_FLAGS,a0), d1
    andi.b  #$1F, d1                       ; bit0 ON, bits1-2 SYNC, bits3-4 DIR; discard reserved bits
.slf_dir:
    move.b  d1, d2
    lsr.b   #3, d2
    andi.b  #3, d2
    cmpi.b  #3, d2                         ; DIR 3 is invalid -> BOTH (0)
    bne.s   .slf_flags
    andi.b  #$E7, d1
.slf_flags:
    move.b  d1, (LF_FLAGS,a0)
    cmpi.b  #6, (LF_CHAN,a0)               ; software FM LFOs target F1-F6 only
    blo.s   .slf_param
    clr.b   (LF_CHAN,a0)
.slf_param:
    cmpi.b  #FMLFO_NPARM, (LF_PARM,a0)
    blo.s   .slf_depth
    clr.b   (LF_PARM,a0)
.slf_depth:
    cmpi.b  #15, (LF_DEPTH,a0)
    bls.s   .slf_poff
    move.b  #15, (LF_DEPTH,a0)
.slf_poff:
    cmpi.b  #15, (LF_POFF,a0)
    bls.s   .slf_next
    move.b  #15, (LF_POFF,a0)
.slf_next:
    lea     LF_SIZE(a0), a0
    dbra    d0, .slf_rec
    movem.l (sp)+, d0-d2/a0
    rts

reset_lfo_runtime:                         ; a song change restarts motion; phase/meters are never persisted
    movem.l d0/a0, -(sp)
    lea     lfo_phase, a0
    moveq   #(NLFO*2)-1, d0
.rlr_phase:
    clr.b   (a0)+
    dbra    d0, .rlr_phase
    lea     lfo_amp, a0
    moveq   #NLFO-1, d0
.rlr_amp:
    clr.b   (a0)+
    dbra    d0, .rlr_amp
    movem.l (sp)+, d0/a0
    rts

clear_lfo_bank:                            ; NEW/cold boot: all software LFOs off with fresh runtime state
    movem.l d0/a0, -(sp)
    lea     lfo_cfg, a0
    moveq   #GLOB_LFO_LEN-1, d0
.clb_cfg:
    clr.b   (a0)+
    dbra    d0, .clb_cfg
    bsr     reset_lfo_runtime
    movem.l (sp)+, d0/a0
    rts

; clamp every pool index in the just-loaded song so a valid-checksum but wrongly-BUILT
; save (a buggy converter, a hand-edit) can't index outside the pools at play time --
; the engine reads phrase IN / chain phrase# / song chain# unclamped on the hot path.
; Invalid refs go to $FF (empty); an out-of-range phrase/table command goes to 0 (none).
sanitize_song:
    movem.l d0-d1/a0, -(sp)
    lea     song, a0                       ; song cells: chain# < NCHAINS or $FF
    move.w  #NSONGROWS*NCH-1, d0
.sz_sg:
    move.b  (a0), d1
    cmpi.b  #$FF, d1
    beq.s   .sz_sg1
    cmpi.b  #NCHAINS, d1
    blo.s   .sz_sg1
    move.b  #$FF, (a0)
.sz_sg1:
    addq.l  #1, a0
    dbra    d0, .sz_sg
    lea     chains, a0                     ; chain steps: phrase# < NPHRASES or $FF (tsp byte = any)
    move.w  #NCHAINS*16-1, d0
.sz_ch:
    move.b  (a0), d1
    cmpi.b  #$FF, d1
    beq.s   .sz_ch1
    cmpi.b  #NPHRASES, d1
    blo.s   .sz_ch1
    move.b  #$FF, (a0)
.sz_ch1:
    addq.l  #2, a0
    dbra    d0, .sz_ch
    lea     phrases, a0                    ; phrase rows: note < 96 or $FF; IN < NINSTR or $FF; cmd <= CMD_LAST
    move.w  #NPHRASES*16-1, d0
.sz_ph:
    move.b  (a0), d1                        ; note
    cmpi.b  #$FF, d1
    beq.s   .sz_p1
    cmpi.b  #96, d1
    blo.s   .sz_p1
    move.b  #$FF, (a0)
.sz_p1:
    move.b  1(a0), d1                       ; instrument
    cmpi.b  #$FF, d1
    beq.s   .sz_p2
    cmpi.b  #NINSTR, d1
    blo.s   .sz_p2
    move.b  #$FF, 1(a0)
.sz_p2:
    cmpi.b  #CMD_LAST+1, 2(a0)              ; command 0..CMD_LAST (alpha/beta/gamma included)
    blo.s   .sz_p3
    move.b  #0, 2(a0)
.sz_p3:
    addq.l  #4, a0
    dbra    d0, .sz_ph
    lea     tbl_ram+t_cmd, a0
    move.w  #NTABLE*TBL_ROWS-1, d0
.sz_tb:
    cmpi.b  #CMD_LAST+1, (a0)
    blo.s   .sz_t1
    clr.b   (a0)
.sz_t1:
    addq.l  #TROW, a0
    dbra    d0, .sz_tb
    bsr     sanitize_fm_ssg_pool            ; old records have AM=0/1; reject malformed reserved nibbles
    movem.l (sp)+, d0-d1/a0
    rts

sanitize_fm_ssg_pool:                      ; validate the packed AM/SSG bytes in all song instruments
    movem.l d0/a0, -(sp)
    lea     instrum, a0
    moveq   #NINSTR-1, d0
.sfsp_loop:
    bsr     sanitize_fm_ssg_record
    lea     INSTR_SIZE(a0), a0
    dbra    d0, .sfsp_loop
    movem.l (sp)+, d0/a0
    rts

sanitize_fm_ssg_record:                    ; a0 = one 64-byte record; non-FM union data is untouched
    movem.l d0-d2/a0, -(sp)
    tst.b   (i_type,a0)
    bne.s   .sfsr_done
    cmpi.b  #FMGRP_POWER, (i_fgroup,a0)    ; old byte 63 was reserved: reject values outside the defined enum
    bls.s   .sfsr_groupok
    clr.b   (i_fgroup,a0)
.sfsr_groupok:
    lea     (i_op+5,a0), a0                ; each operator's packed AM/SSG byte
    moveq   #3, d2
.sfsr_op:
    moveq   #0, d0
    move.b  (a0), d0
    move.b  d0, d1
    andi.b  #1, d1                         ; ordinary AM switch
    lsr.b   #4, d0                         ; SSG nibble: only 0 or 8-F is meaningful
    beq.s   .sfsr_store
    cmpi.b  #8, d0
    bhs.s   .sfsr_valid
    moveq   #0, d0                         ; old/malformed reserved value -> SSG OFF
.sfsr_valid:
    lsl.b   #4, d0
    or.b    d0, d1
.sfsr_store:
    move.b  d1, (a0)                       ; also clears reserved bits 1-3
    lea     FM_NPARM(a0), a0
    dbra    d2, .sfsr_op
.sfsr_done:
    movem.l (sp)+, d0-d2/a0
    rts

; sram_setup: d0.b = 0-based slot -> a1 = SRAM physical base, d5.l = byte stride; maps SRAM.
;   returns Z set (beq) when there is no SRAM -- caller must abort.
sram_setup:
    tst.b   sram_layout
    beq.s   .ss_none
    moveq   #0, d3                          ; shift: linear=0, odd-byte=1
    cmpi.b  #1, sram_layout
    bne.s   .ss_lin
    moveq   #1, d3
.ss_lin:
    moveq   #1, d5
    lsl.l   d3, d5                          ; byte stride = 1<<shift
    moveq   #0, d1
    move.b  d0, d1
    mulu.w  #SAVE_SLOT, d1                  ; logical slot offset
    addi.l  #SRAM_SLOT0, d1                 ; song slots start after the config + instrument bank
    lsl.l   d3, d1                          ; physical delta = logical << shift
    lea     $00200001, a1
    adda.l  d1, a1
    move.b  #1, $A130F1                     ; map SRAM
    moveq   #1, d0                          ; Z clear = OK
    rts
.ss_none:
    moveq   #0, d0                          ; Z set = no SRAM
    rts

buffer_checksum:                           ; a0=bytes, d1.w=count-1 -> d2.w additive checksum (inputs preserved)
    movem.l d1/d4/a0, -(sp)
    moveq   #0, d2
.bc:
    moveq   #0, d4
    move.b  (a0)+, d4
    add.w   d4, d2
    dbra    d1, .bc
    movem.l (sp)+, d1/d4/a0
    rts

data_checksum:                             ; -> d2.w = checksum of the exact SAVE_BASE snapshot
    lea     SAVE_BASE, a0
    move.w  #SAVE_DATA-1, d1
    bra     buffer_checksum

data_longsum:                              ; -> d0.l = fast long-sum of the data block (unsaved test)
    movem.l d1/a0, -(sp)
    lea     SAVE_BASE, a0
    move.w  #(SAVE_DATA/32)-1, d1           ; 20832/32 = 651 iters, 8 longs each
    moveq   #0, d0
.dls:
    add.l   (a0)+, d0
    add.l   (a0)+, d0
    add.l   (a0)+, d0
    add.l   (a0)+, d0
    add.l   (a0)+, d0
    add.l   (a0)+, d0
    add.l   (a0)+, d0
    add.l   (a0)+, d0
    dbra    d1, .dls
    movem.l (sp)+, d1/a0
    rts

check_dirty:                               ; song_dirty = (data block != last saved); call on PROJECT entry
    movem.l d0/d1, -(sp)
    bsr     gather_globals                  ; fold current globals into the head slot first
    bsr     data_longsum
    moveq   #1, d1
    cmp.l   saved_sum, d0
    bne.s   .ckd
    moveq   #0, d1
.ckd:
    move.b  d1, song_dirty
    movem.l (sp)+, d0/d1
    rts

; ---- 4-byte-unit RLE (matches tools/rletest.py; 4-byte units crush empty phrase/chain rows).
; ctrl bit7=1 repeat: run=(c&7F)+2 then 1 unit; bit7=0 literal: n=(c&7F)+1 then n units. Decode is
; canonical; pair with a store-raw fallback so the stored size is never worse than raw. ----
rle_pack:                                  ; a0=src longs, d0=unit count, a1=dst -> a1=end of stream
    movem.l d2-d4/a2, -(sp)
.rp_top:
    tst.l   d0
    beq     .rp_end
    move.l  (a0), d1                       ; current unit value
    moveq   #1, d2                          ; run length
    lea     4(a0), a2
    move.l  d0, d3
    subq.l  #1, d3
.rp_runl:
    tst.l   d3
    beq.s   .rp_rune
    cmpi.w  #129, d2
    beq.s   .rp_rune
    cmp.l   (a2), d1
    bne.s   .rp_rune
    addq.l  #4, a2
    addq.w  #1, d2
    subq.l  #1, d3
    bra.s   .rp_runl
.rp_rune:
    cmpi.w  #2, d2
    blo.s   .rp_lit
    move.w  d2, d4                          ; --- repeat run ---
    subq.w  #2, d4
    ori.b   #$80, d4
    move.b  d4, (a1)+
    move.b  (a0), (a1)+                     ; the unit, byte-wise (stream is unaligned after the ctrl byte)
    move.b  1(a0), (a1)+
    move.b  2(a0), (a1)+
    move.b  3(a0), (a1)+
    move.w  d2, d4
    ext.l   d4
    sub.l   d4, d0
    lsl.l   #2, d4
    adda.l  d4, a0
    bra     .rp_top
.rp_lit:
    move.l  a0, a2                          ; --- literal run: scan to the next 2+ run ---
    moveq   #0, d2
    move.l  d0, d3
.rp_litl:
    cmpi.w  #128, d2
    beq.s   .rp_lite
    tst.l   d3
    beq.s   .rp_lite
    cmpi.l  #2, d3
    blo.s   .rp_littk
    move.l  (a2), d4
    cmp.l   4(a2), d4
    beq.s   .rp_lite
.rp_littk:
    addq.w  #1, d2
    addq.l  #4, a2
    subq.l  #1, d3
    bra.s   .rp_litl
.rp_lite:
    move.w  d2, d4
    subq.w  #1, d4
    move.b  d4, (a1)+
    move.w  d2, d4
    lsl.w   #2, d4                          ; d2 units = d2*4 bytes, byte-wise to the unaligned stream
    subq.w  #1, d4
.rp_litc:
    move.b  (a0)+, (a1)+
    dbra    d4, .rp_litc
    move.w  d2, d4
    ext.l   d4
    sub.l   d4, d0
    bra     .rp_top
.rp_end:
    movem.l (sp)+, d2-d4/a2
    rts

rle_unpack:                                ; a0=stream (byte), a1=dst longs (aligned), d0=unit count
    move.l  d2, -(sp)
.ru_top:
    tst.l   d0
    beq     .ru_end
    moveq   #0, d1
    move.b  (a0)+, d1
    btst    #7, d1
    beq.s   .ru_lit
    andi.w  #$7F, d1                        ; repeat: run = (c&7F)+2; read 1 unit byte-wise (stream unaligned)
    addq.w  #2, d1
    moveq   #0, d2
    move.b  (a0)+, d2
    lsl.l   #8, d2
    move.b  (a0)+, d2
    lsl.l   #8, d2
    move.b  (a0)+, d2
    lsl.l   #8, d2
    move.b  (a0)+, d2
.ru_repc:
    move.l  d2, (a1)+                       ; dst aligned -> move.l OK
    subq.l  #1, d0
    subq.w  #1, d1
    bne.s   .ru_repc
    bra     .ru_top
.ru_lit:
    andi.w  #$7F, d1                        ; literal: n = (c&7F)+1
    addq.w  #1, d1
    move.l  d1, d2                          ; d0 -= n; copy n*4 bytes byte-wise (stream unaligned)
    sub.l   d2, d0
    lsl.w   #2, d1
    subq.w  #1, d1
.ru_litc:
    move.b  (a0)+, (a1)+
    dbra    d1, .ru_litc
    bra     .ru_top
.ru_end:
    move.l  (sp)+, d2
    rts

; Validate an untrusted RLE blob without touching SAVE_BASE. In addition to checking that each
; run stays within the input and output bounds, this computes the checksum of the decompressed
; bytes. Exact input consumption is required, so appended garbage is rejected too.
rle_validate:                              ; a0=stream, d6.l=length -> d0=1 valid/0 bad, d2.w=checksum
    movem.l d1/d3-d5/a0, -(sp)
    move.l  #(SAVE_DATA/4), d0             ; remaining output units
    move.l  d6, d5                         ; remaining input bytes
    moveq   #0, d2
.rv_top:
    tst.l   d0
    beq.s   .rv_end
    tst.l   d5
    beq     .rv_bad
    subq.l  #1, d5
    moveq   #0, d1
    move.b  (a0)+, d1
    btst    #7, d1
    beq.s   .rv_lit
    andi.w  #$7F, d1                       ; repeat: run=(ctrl&7f)+2, followed by one unit
    addq.w  #2, d1
    moveq   #0, d3
    move.w  d1, d3
    cmp.l   d0, d3                         ; run > output remaining?
    bhi     .rv_bad
    cmpi.l  #4, d5                         ; complete repeated unit present?
    blo     .rv_bad
    subq.l  #4, d5
    moveq   #0, d4                         ; sum the unit once, then multiply by its run length
    moveq   #0, d1
    move.b  (a0)+, d1
    add.w   d1, d4
    moveq   #0, d1
    move.b  (a0)+, d1
    add.w   d1, d4
    moveq   #0, d1
    move.b  (a0)+, d1
    add.w   d1, d4
    moveq   #0, d1
    move.b  (a0)+, d1
    add.w   d1, d4
    mulu.w  d3, d4
    add.w   d4, d2
    sub.l   d3, d0
    bra.s   .rv_top
.rv_lit:
    andi.w  #$7F, d1                       ; literal: units=(ctrl&7f)+1
    addq.w  #1, d1
    moveq   #0, d3
    move.w  d1, d3
    cmp.l   d0, d3                         ; literal would exceed output?
    bhi     .rv_bad
    sub.l   d3, d0
    lsl.l   #2, d3                         ; bytes in literal
    cmp.l   d5, d3                         ; literal would read beyond blob?
    bhi     .rv_bad
    sub.l   d3, d5
    move.l  d3, d1
    subq.l  #1, d1
.rv_lsum:
    moveq   #0, d4
    move.b  (a0)+, d4
    add.w   d4, d2
    dbra    d1, .rv_lsum
    bra     .rv_top
.rv_end:
    tst.l   d5                             ; output complete: no trailing input is allowed
    bne.s   .rv_bad
    moveq   #1, d0
    bra.s   .rv_out
.rv_bad:
    moveq   #0, d0
.rv_out:
    movem.l (sp)+, d1/d3-d5/a0
    rts

; ---- SRAM song directory + compressed-blob heap (replaces the fixed slots; see COMPRESSION.md) ----
sram_at:                                   ; d0 = logical byte offset -> a1=phys, d5=stride; maps SRAM. Z set = no SRAM.
    tst.b   sram_layout
    beq.s   .sa_none
    moveq   #0, d3                          ; shift: linear=0, odd-byte=1
    cmpi.b  #1, sram_layout
    bne.s   .sa_lin
    moveq   #1, d3
.sa_lin:
    moveq   #1, d5
    lsl.l   d3, d5                          ; stride
    move.l  d0, d1
    lsl.l   d3, d1                          ; physical delta = logical << shift
    lea     $00200001, a1
    adda.l  d1, a1
    move.b  #1, $A130F1                     ; map SRAM
    moveq   #1, d0                          ; Z clear = ok
    rts
.sa_none:
    moveq   #0, d0
    rts

dir_rd:                                    ; d0 = entry index -> dir_ent[16] filled (preserves all regs)
    movem.l d0-d5/a0-a1, -(sp)
    mulu.w  #DIR_ENT, d0
    addi.l  #DIR_BASE, d0
    bsr     sram_at
    beq.s   .drd_x
    lea     dir_ent, a0
    moveq   #DIR_ENT-1, d1
.drd_l:
    move.b  (a1), (a0)+
    adda.l  d5, a1
    dbra    d1, .drd_l
.drd_x:
    movem.l (sp)+, d0-d5/a0-a1
    rts

dir_wr:                                    ; d0 = entry index <- dir_ent[16] (preserves all regs)
    movem.l d0-d5/a0-a1, -(sp)
    mulu.w  #DIR_ENT, d0
    addi.l  #DIR_BASE, d0
    bsr     sram_at
    beq.s   .dwr_x
    lea     dir_ent, a0
    moveq   #DIR_ENT-1, d1
.dwr_l:
    move.b  (a0)+, (a1)
    adda.l  d5, a1
    dbra    d1, .dwr_l
.dwr_x:
    movem.l (sp)+, d0-d5/a0-a1
    rts

sram_init:                                 ; once at boot: format the directory if this cart has no "GMD1" signature
    movem.l d0-d5/a0-a1, -(sp)
    tst.b   sram_layout
    beq     .si_x                            ; no SRAM -> nothing
    move.l  #DIR_SIG, d0                      ; read the 4-byte signature (stride-aware, byte-wise)
    bsr     sram_at
    moveq   #0, d0
    move.b  (a1), d0
    adda.l  d5, a1
    lsl.l   #8, d0
    move.b  (a1), d0
    adda.l  d5, a1
    lsl.l   #8, d0
    move.b  (a1), d0
    adda.l  d5, a1
    lsl.l   #8, d0
    move.b  (a1), d0
    cmpi.l  #$474D4431, d0                    ; "GMD1" present -> already initialised, leave the directory alone
    beq.s   .si_unmap
    lea     dir_ent, a0                       ; --- format: zero a scratch entry, write it to all 32 slots ---
    moveq   #DIR_ENT-1, d0
.si_z:
    move.b  #0, (a0)+
    dbra    d0, .si_z
    moveq   #0, d3
.si_l:
    move.l  d3, d0
    bsr     dir_wr
    addq.l  #1, d3
    cmpi.l  #DIR_N, d3
    blo.s   .si_l
    move.l  #DIR_SIG, d0                      ; stamp the signature so we don't re-format next boot
    bsr     sram_at
    move.b  #'G', (a1)
    adda.l  d5, a1
    move.b  #'M', (a1)
    adda.l  d5, a1
    move.b  #'D', (a1)
    adda.l  d5, a1
    move.b  #'1', (a1)
.si_unmap:
    move.b  #0, $A130F1
.si_x:
    movem.l (sp)+, d0-d5/a0-a1
    rts

dir_heapend:                               ; -> d0.l = heap bytes used = max(offset+len) over valid entries
    movem.l d1-d3/a0, -(sp)
    moveq   #0, d2                          ; running max
    moveq   #0, d3                          ; entry index
.dhe_l:
    move.l  d3, d0
    bsr     dir_rd
    lea     dir_ent, a0
    cmpi.b  #$A5, (a0)
    bne.s   .dhe_n
    moveq   #0, d0
    move.w  2(a0), d0                       ; offset
    moveq   #0, d1
    move.w  4(a0), d1                       ; len
    add.l   d1, d0
    cmp.l   d2, d0
    bls.s   .dhe_n
    move.l  d0, d2
.dhe_n:
    addq.l  #1, d3
    cmpi.l  #DIR_N, d3
    blo.s   .dhe_l
    move.l  d2, d0
    movem.l (sp)+, d1-d3/a0
    rts

dir_find:                                  ; -> d0 = index of first valid entry named song_title, else -1; dir_ent = it
    movem.l d1-d3/a1-a2, -(sp)
    moveq   #0, d3
.dfn_l:
    move.l  d3, d0
    bsr     dir_rd
    lea     dir_ent, a1
    cmpi.b  #$A5, (a1)
    bne.s   .dfn_n
    lea     6(a1), a1                       ; entry name
    lea     song_title, a2
    moveq   #8-1, d1
.dfn_c:
    move.b  (a1)+, d2
    cmp.b   (a2)+, d2
    bne.s   .dfn_n
    dbra    d1, .dfn_c
    move.l  d3, d0                          ; match
    bra.s   .dfn_x
.dfn_n:
    addq.l  #1, d3
    cmpi.l  #DIR_N, d3
    blo.s   .dfn_l
    moveq   #-1, d0
.dfn_x:
    movem.l (sp)+, d1-d3/a1-a2
    rts

dir_findfree:                              ; -> d0 = index of first free entry, else -1
    movem.l d3/a1, -(sp)
    moveq   #0, d3
.dff_l:
    move.l  d3, d0
    bsr     dir_rd
    lea     dir_ent, a1
    cmpi.b  #$A5, (a1)
    bne.s   .dff_f
    addq.l  #1, d3
    cmpi.l  #DIR_N, d3
    blo.s   .dff_l
    moveq   #-1, d0
    bra.s   .dff_x
.dff_f:
    move.l  d3, d0
.dff_x:
    movem.l (sp)+, d3/a1
    rts

dir_save:                                  ; frozen snapshot -> payload -> readback -> final valid marker
    movem.l d0-d7/a0-a3, -(sp)
    move.b  #1, save_busy                   ; VBlank may continue, but engine_tick cannot mutate saved data
    move.b  #FILE_ERR_NONE, files_error
    bsr     gather_globals
    bsr     data_checksum                   ; checksum the same frozen bytes that pack/raw will write
    move.w  d2, d4                          ; d4 = snapshot checksum
    lea     SAVE_BASE, a0                   ; compress the frozen snapshot -> rle_buf
    move.l  #(SAVE_DATA/4), d0
    lea     rle_buf, a1
    bsr     rle_pack
    move.l  a1, d6                          ; d6 = compressed length
    sub.l   #rle_buf, d6
    moveq   #0, d7                          ; raw flag
    cmpi.l  #SAVE_DATA, d6
    blo.s   .dsv_blob
    moveq   #1, d7                          ; store-raw fallback
    move.l  #SAVE_DATA, d6
.dsv_blob:
    bsr     dir_find                        ; same name already stored? delete it first (compacts) so a
    tst.l   d0                              ;   re-save reuses the space instead of orphaning the old blob
    bmi.s   .dsv_free
    bsr     dir_delete                      ; d4 checksum survives dir_delete's movem
.dsv_free:
    bsr     dir_findfree
    tst.l   d0
    bmi     .dsv_full                       ; directory full -> refuse + flag
    move.l  d0, d3                          ; d3 = entry index
    bsr     dir_heapend
    move.l  d0, d2                          ; d2 = heap offset for this blob
    move.l  d2, d0                          ; capacity: HEAP_BASE + heap_used + len <= size*1024
    add.l   d6, d0
    addi.l  #HEAP_BASE, d0
    moveq   #0, d1
    move.b  sram_size, d1
    lsl.l   #8, d1
    lsl.l   #2, d1
    cmp.l   d1, d0
    bhi     .dsv_full

    move.l  d3, -(sp)                      ; sram_at uses d3; retain the uncommitted directory index
    move.l  d2, d0                          ; phase 1: write the payload while no valid entry points at it
    addi.l  #HEAP_BASE, d0
    bsr     sram_at
    beq     .dsv_io_pop
    lea     rle_buf, a0
    tst.b   d7
    beq.s   .dsv_wsrc
    lea     SAVE_BASE, a0
.dsv_wsrc:
    move.l  d6, d1
    subq.l  #1, d1
.dsv_wl:
    move.b  (a0)+, (a1)
    adda.l  d5, a1
    dbra    d1, .dsv_wl
    move.b  #0, $A130F1

    move.l  d2, d0                          ; phase 2: remap and compare every stored payload byte
    addi.l  #HEAP_BASE, d0
    bsr     sram_at
    beq     .dsv_io_pop
    lea     rle_buf, a0
    tst.b   d7
    beq.s   .dsv_vsrc
    lea     SAVE_BASE, a0
.dsv_vsrc:
    move.l  d6, d1
    subq.l  #1, d1
.dsv_vl:
    moveq   #0, d0
    move.b  (a1), d0
    cmp.b   (a0)+, d0
    bne.s   .dsv_vbad
    adda.l  d5, a1
    dbra    d1, .dsv_vl
    move.b  #0, $A130F1
    move.l  (sp)+, d3

    lea     dir_ent, a0                     ; phase 3: write metadata with valid=0
    clr.b   (a0)
    move.b  d7, 1(a0)
    move.w  d2, 2(a0)
    move.w  d6, 4(a0)
    lea     6(a0), a1
    lea     song_title, a2
    moveq   #8-1, d1
.dsv_nm:
    move.b  (a2)+, (a1)+
    dbra    d1, .dsv_nm
    move.w  d4, 14(a0)
    move.l  d3, d0
    bsr     dir_wr

    move.l  d3, d0                          ; phase 4 / commit: valid byte is the final write
    mulu.w  #DIR_ENT, d0
    addi.l  #DIR_BASE, d0
    bsr     sram_at
    beq.s   .dsv_io
    move.b  #$A5, (a1)
    move.b  #0, $A130F1
    bsr     data_longsum
    move.l  d0, saved_sum
    clr.b   song_dirty
    clr.b   save_full
    bra.s   .dsv_done
.dsv_vbad:
    move.b  #0, $A130F1
.dsv_io_pop:
    move.l  (sp)+, d3
.dsv_io:
    move.b  #FILE_ERR_SAVE, files_error
    move.b  #1, need_clear
    bra.s   .dsv_done
.dsv_full:
    move.b  #1, save_full                   ; directory / SRAM full -> flag it for the FILES meter
.dsv_done:
    clr.b   save_busy
    movem.l (sp)+, d0-d7/a0-a3
    rts

dir_load:                                  ; stage + validate first; commit only a complete checksummed song
    movem.l d0-d7/a0-a3, -(sp)
    move.b  #1, save_busy                   ; keep engine mutations out of the eventual commit window
    clr.b   load_ok
    move.b  #FILE_ERR_NONE, files_error
    bsr     dir_load_stage                  ; d4=valid stage, d7=raw flag
    tst.b   d4
    beq.s   .dl_done
    bsr     dir_load_commit
.dl_done:
    clr.b   save_busy
    movem.l (sp)+, d0-d7/a0-a3
    rts

; Read and fully validate a directory entry into rle_buf without touching the working song.
; d0 = directory entry; returns d4=1 on success (d7=raw flag), else d4=0. dir_ent and
; rle_buf remain live for dir_load_commit. CONT uses this split to take its source snapshot
; only after the target is known-good, so a rejected second hop cannot destroy active bridges.
dir_load_stage:
    moveq   #0, d4
    bsr     dir_rd                          ; entry d0 -> dir_ent
    lea     dir_ent, a0
    cmpi.b  #$A5, (a0)
    bne     .dls_done                       ; invalid entry -> nothing
    moveq   #0, d7
    move.b  1(a0), d7                       ; raw flag must be exactly 0 or 1
    cmpi.b  #1, d7
    bhi     .dls_bad
    moveq   #0, d2
    move.w  2(a0), d2                       ; heap offset
    moveq   #0, d6
    move.w  4(a0), d6                       ; blob len
    tst.w   d6
    beq     .dls_bad
    cmpi.w  #SAVE_DATA, d6
    bhi     .dls_bad
    tst.b   d7
    beq.s   .dls_sizeok
    cmpi.w  #SAVE_DATA, d6                  ; raw blobs must be one exact snapshot
    bne     .dls_bad
.dls_sizeok:
    move.l  d2, d0                          ; directory offsets must also remain within detected SRAM
    add.l   d6, d0
    addi.l  #HEAP_BASE, d0
    moveq   #0, d1
    move.b  sram_size, d1
    lsl.l   #8, d1
    lsl.l   #2, d1
    cmp.l   d1, d0
    bhi     .dls_bad
    move.l  d2, d0                          ; read every blob type into staging, never SAVE_BASE
    addi.l  #HEAP_BASE, d0
    bsr     sram_at
    beq     .dls_bad
    lea     rle_buf, a0
    move.l  d6, d1
    subq.l  #1, d1
.dls_rl:
    move.b  (a1), (a0)+
    adda.l  d5, a1
    dbra    d1, .dls_rl
    move.b  #0, $A130F1

    tst.b   d7                             ; validate and checksum the staged, decompressed bytes
    bne.s   .dls_rawcheck
    lea     rle_buf, a0
    bsr     rle_validate
    tst.l   d0
    beq     .dls_bad
    bra.s   .dls_csum
.dls_rawcheck:
    lea     rle_buf, a0
    move.w  #SAVE_DATA-1, d1
    bsr     buffer_checksum
.dls_csum:
    lea     dir_ent, a0
    cmp.w   14(a0), d2
    bne     .dls_bad
    moveq   #1, d4
    rts
.dls_bad:
    move.b  #0, $A130F1                     ; safe even when validation failed before SRAM was mapped
    move.b  #FILE_ERR_CSUM, files_error     ; preserve the current song/title and make the failure explicit
    move.b  #1, need_clear
.dls_done:
    rts

; Commit a previously validated stage. d7 is the raw flag returned by dir_load_stage.
dir_load_commit:
    tst.b   d7                             ; validation passed: now and only now replace the working song
    beq.s   .dlc_unpack
    lea     rle_buf, a0
    lea     SAVE_BASE, a1
    move.w  #SAVE_DATA-1, d1
.dlc_rawcopy:
    move.b  (a0)+, (a1)+
    dbra    d1, .dlc_rawcopy
    bra.s   .dlc_name
.dlc_unpack:
    lea     rle_buf, a0
    lea     SAVE_BASE, a1
    move.l  #(SAVE_DATA/4), d0
    bsr     rle_unpack
.dlc_name:
    lea     dir_ent+6, a1                   ; title changes only with a successful song commit
    lea     song_title, a2
    moveq   #7, d1
.dlc_cn:
    move.b  (a1)+, (a2)+
    dbra    d1, .dlc_cn
    bsr     scatter_globals
    bsr     ym_test_reset                   ; also disarm the old song's CSM during a CONT load
    clr.b   song_loop_active              ; successful song replacement cannot inherit old SONG bounds
    bsr     invalidate_patches              ; the loaded song replaced every instrument definition
    move.b  proj_groove, groove_sel
    move.b  #1, g_lfo_dirty
    bsr     data_longsum
    move.l  d0, saved_sum
    clr.b   song_dirty
    move.b  #1, load_ok
    move.b  #1, need_clear
    rts

dir_delete:                                ; d0 = entry index -> free it + compact the heap (recover the hole)
    movem.l d0-d7/a0-a3, -(sp)
    clr.b   save_full                       ; freeing space clears the FULL warning
    move.b  #FILE_ERR_NONE, files_error
    move.l  d0, d6                          ; d6 = victim index (preserved across sram_at)
    bsr     dir_rd
    lea     dir_ent, a0
    cmpi.b  #$A5, (a0)
    bne     .dd_done                        ; not a valid entry
    moveq   #0, d4                          ; d4 = O (victim heap offset)
    move.w  2(a0), d4
    moveq   #0, d7                          ; d7 = L (victim blob length)
    move.w  4(a0), d7
    bsr     dir_heapend                     ; d0 = heap_end (includes the victim)
    move.l  d0, d1                          ; bytes to shift = heap_end - (O + L)
    sub.l   d4, d1
    sub.l   d7, d1
    tst.l   d1
    beq.s   .dd_fixup                        ; victim was the last blob -> nothing to move
    move.l  d1, d2                          ; d2 = move count (preserved across sram_at)
    move.l  d4, d0                          ; dst = HEAP_BASE + O
    addi.l  #HEAP_BASE, d0
    bsr     sram_at
    move.l  a1, a3                          ; a3 = dst phys
    move.l  d4, d0                          ; src = HEAP_BASE + O + L
    add.l   d7, d0
    addi.l  #HEAP_BASE, d0
    bsr     sram_at                          ; a1 = src phys, d5 = stride
.dd_ml:
    move.b  (a1), (a3)                       ; move one byte down by L (32-bit count -> manual loop, not dbra)
    adda.l  d5, a1
    adda.l  d5, a3
    subq.l  #1, d2
    bne.s   .dd_ml
.dd_fixup:
    moveq   #0, d3                          ; --- fix offsets: any entry with offset > O loses L ---
.dd_fl:
    move.l  d3, d0
    bsr     dir_rd
    lea     dir_ent, a0
    cmpi.b  #$A5, (a0)
    bne.s   .dd_fn
    moveq   #0, d1
    move.w  2(a0), d1
    cmp.l   d4, d1
    bls.s   .dd_fn
    sub.l   d7, d1
    move.w  d1, 2(a0)
    move.l  d3, d0
    bsr     dir_wr
.dd_fn:
    addq.l  #1, d3
    cmpi.l  #DIR_N, d3
    blo.s   .dd_fl
    move.l  d6, d0                          ; --- free the victim entry (valid = 0) ---
    bsr     dir_rd
    lea     dir_ent, a0
    move.b  #0, (a0)
    move.l  d6, d0
    bsr     dir_wr
    move.b  #0, $A130F1                     ; unmap
.dd_done:
    movem.l (sp)+, d0-d7/a0-a3
    rts

dir_count:                                 ; -> d0 = number of valid directory entries
    movem.l d1/a0, -(sp)
    bsr     dir_readall
    lea     dir_cache, a0
    moveq   #0, d0
    moveq   #DIR_N-1, d1
.dc_l:
    cmpi.b  #$A5, (a0)
    bne.s   .dc_n
    addq.l  #1, d0
.dc_n:
    lea     16(a0), a0
    dbra    d1, .dc_l
    movem.l (sp)+, d1/a0
    rts

dir_nth:                                   ; d0 = list position (Nth valid) -> d0 = directory index, or -1
    movem.l d1-d3/a0, -(sp)
    move.l  d0, d2                          ; target position
    bsr     dir_readall
    lea     dir_cache, a0
    moveq   #0, d1                          ; valid seen
    moveq   #0, d3                          ; dir index
.dn_l:
    cmpi.b  #$A5, (a0)
    bne.s   .dn_n
    cmp.l   d2, d1
    beq.s   .dn_f
    addq.l  #1, d1
.dn_n:
    lea     16(a0), a0
    addq.l  #1, d3
    cmpi.l  #DIR_N, d3
    blo.s   .dn_l
    moveq   #-1, d0
    bra.s   .dn_x
.dn_f:
    move.l  d3, d0
.dn_x:
    movem.l (sp)+, d1-d3/a0
    rts

dir_readall:                               ; SRAM directory -> dir_cache (512 B), one mapped pass
    movem.l d0-d5/a0-a1, -(sp)
    move.l  #DIR_BASE, d0
    bsr     sram_at
    beq.s   .dra_x
    lea     dir_cache, a0
    move.w  #(DIR_N*DIR_ENT)-1, d1
.dra_l:
    move.b  (a1), (a0)+
    adda.l  d5, a1
    dbra    d1, .dra_l
    move.b  #0, $A130F1
.dra_x:
    movem.l (sp)+, d0-d5/a0-a1
    rts

render_files:                              ; FILES body: SRAM/FREE + the slot list (songs + (empty)); C+B opens the actions
    tst.b   sram_layout
    beq     .rf_x
    movem.l d0-d7/a0-a3, -(sp)
    bsr     dir_readall
    lea     VDP_CTRL, a0
    moveq   #0, d7                          ; heap_used
    moveq   #0, d5                          ; valid count
    lea     dir_cache, a2
    moveq   #DIR_N-1, d6
.rf_scan:
    cmpi.b  #$A5, (a2)
    bne.s   .rf_sn
    addq.w  #1, d5
    moveq   #0, d0
    move.w  2(a2), d0
    moveq   #0, d1
    move.w  4(a2), d1
    add.l   d1, d0
    cmp.l   d7, d0
    bls.s   .rf_sn
    move.l  d0, d7
.rf_sn:
    lea     16(a2), a2
    dbra    d6, .rf_scan
    tst.b   files_menu                      ; list mode: cur_row IS the slot index (0..count = the (empty) slot)
    bne.s   .rf_clamp
    moveq   #0, d0
    move.b  cur_row, d0
    move.b  d0, opt_song
.rf_clamp:
    moveq   #0, d0                          ; clamp opt_song to [0, count]
    move.b  opt_song, d0
    cmp.w   d5, d0
    bls.s   .rf_clok
    move.b  d5, opt_song
.rf_clok:
    moveq   #3, d3                          ; --- SRAM read-out (row 3) ---
    moveq   #1, d4
    lea     str_o_sram, a1
    bsr     print_at
    move.l  #$41920003, (a0)
    move.b  sram_size, d3
    moveq   #0, d4
    bsr     draw_dec3
    lea     str_sram_od, a1
    cmpi.b  #2, sram_layout
    bne.s   .rf_lay
    lea     str_sram_li, a1
.rf_lay:
    moveq   #3, d3
    moveq   #12, d4
    bsr     print_at
    moveq   #4, d3                          ; --- FREE (row 4) ---
    moveq   #1, d4
    lea     str_o_free, a1
    bsr     print_at
    move.l  #$42120003, (a0)
    moveq   #0, d0
    move.b  sram_size, d0
    lsl.l   #8, d0
    lsl.l   #2, d0
    subi.l  #HEAP_BASE, d0
    sub.l   d7, d0
    lsr.l   #8, d0
    lsr.l   #2, d0
    cmpi.l  #256, d0
    blo.s   .rf_fk
    moveq   #-1, d0
.rf_fk:
    move.b  d0, d3
    moveq   #0, d4
    bsr     draw_dec3
    move.w  #'K', VDP_DATA
    tst.b   files_error                    ; explicit I/O/checksum errors take priority over FULL
    beq.s   .rf_full
    moveq   #4, d3
    moveq   #14, d4
    lea     str_save_bad, a1
    cmpi.b  #FILE_ERR_CSUM, files_error
    bne.s   .rf_status
    lea     str_csum_bad, a1
.rf_status:
    bsr     print_at
    bra.s   .rf_nofull
.rf_full:
    tst.b   save_full
    beq.s   .rf_nofull
    moveq   #4, d3
    moveq   #14, d4
    lea     str_o_full, a1
    bsr     print_at
.rf_nofull:
    move.l  #$44000003, (a0)               ; --- divider rule (row 8, below the map) ---
    moveq   #40-1, d3
.rf_dash:
    move.w  #'-', VDP_DATA
    dbra    d3, .rf_dash
    ; CONT owns the rule when a transition is live (SMSGGDJ-style): "CUED nn IN xxx"
    ; while a swap is armed, then "MATCH IN nnn" while the tempo glides; else "SONGS nn".
    tst.b   cont_pending
    bne     .rf_cued
    tst.b   glide_left
    bne     .rf_match
    move.l  #$441E0003, (a0)               ; " SONGS NN " centred on the rule
    move.w  #' ', VDP_DATA
    move.w  #'S', VDP_DATA
    move.w  #'O', VDP_DATA
    move.w  #'N', VDP_DATA
    move.w  #'G', VDP_DATA
    move.w  #'S', VDP_DATA
    move.w  #' ', VDP_DATA
    moveq   #0, d3
    move.b  d5, d3
    divu.w  #10, d3
    move.l  d3, d4
    andi.l  #$FFFF, d3
    add.w   #'0', d3
    move.w  d3, VDP_DATA
    swap    d4
    andi.l  #$FFFF, d4
    add.w   #'0', d4
    move.w  d4, VDP_DATA
    move.w  #' ', VDP_DATA
    cmpi.w  #16, d5
    bls     .rf_pgd
    move.l  #$44420003, (a0)
    move.w  #'P', VDP_DATA
    moveq   #0, d3
    move.b  opt_song, d3
    lsr.w   #4, d3
    addq.w  #1, d3
    add.w   #'0', d3
    move.w  d3, VDP_DATA
    move.w  #'/', VDP_DATA
    move.w  d5, d3
    addi.w  #15, d3
    lsr.w   #4, d3
    add.w   #'0', d3
    move.w  d3, VDP_DATA
    bra     .rf_pgd                          ; SONGS/page path done -> skip the CONT handlers
.rf_cued:                                    ; "CUED nn IN xxx": nn = target slot, xxx = rows until fire
    move.l  #$441A0003, (a0)                ; row 8, col 13 (inset on the rule)
    lea     str_cued, a1
    bsr     put_str
    moveq   #0, d3
    move.b  cont_target, d3
    moveq   #0, d4
    bsr     draw_hex2                        ; nn = target slot (hex, console-style)
    lea     str_cont_in, a1
    bsr     put_str                          ; " IN "
    moveq   #0, d0                          ; xxx = 16 - the ref track's within-phrase row
    move.b  cont_ref, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a1
    adda.w  d0, a1
    moveq   #16, d3
    sub.b   c_row(a1), d3
    moveq   #0, d4
    bsr     draw_dec3
    bra     .rf_pgd
.rf_match:                                   ; "MATCH IN nnn": rows of tempo glide remaining
    move.l  #$441A0003, (a0)                ; row 8, col 13
    lea     str_match_in, a1
    bsr     put_str
    moveq   #0, d0                          ; nnn = glide_left*16 - ref track's within-phrase row
    move.b  glide_left, d0
    lsl.w   #4, d0
    moveq   #0, d1
    move.b  cont_ref, d1
    mulu.w  #CHSIZE, d1
    lea     ch_state, a1
    adda.w  d1, a1
    moveq   #0, d1
    move.b  c_row(a1), d1
    sub.w   d1, d0
    cmpi.w  #255, d0                        ; clamp to the 3-digit field
    bls.s   .rf_m_ok
    move.w  #255, d0
.rf_m_ok:
    move.b  d0, d3
    moveq   #0, d4
    bsr     draw_dec3
    bra     .rf_pgd
.rf_pgd:
    moveq   #0, d2                          ; --- slot list (rows 7..22) ---  target = opt_song
    move.b  opt_song, d2
    moveq   #0, d4                          ; page base = opt_song & ~15
    move.b  opt_song, d4
    andi.w  #$FFF0, d4
    move.w  d5, d7                          ; the (empty) row sits at position = count, drawn first (frees d5)
    move.w  d7, d6
    sub.w   d4, d6
    bmi.s   .rf_songs
    cmpi.w  #16, d6
    bcc.s   .rf_songs
    addi.w  #9, d6
    moveq   #0, d1
    cmp.w   d2, d7
    bne.s   .rf_e0
    tst.b   files_menu                       ; full-row highlight only while the menu is open; else the char cursor shows selection
    beq.s   .rf_e0
    moveq   #$60, d1
.rf_e0:
    moveq   #0, d0
    move.w  d6, d0
    lsl.w   #6, d0
    addq.w  #3, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    tst.b   new_named                         ; show a name here only after one's been typed on this slot
    bne     .rf_emname
    cmp.w   d2, d7                            ; else "(EMPTY)", highlighted when the slot is selected
    bne.s   .rf_emptylbl
    moveq   #$60, d1
.rf_emptylbl:
    lea     str_o_empty, a3
.rf_em:
    moveq   #0, d0
    move.b  (a3)+, d0
    beq     .rf_songs
    add.w   d1, d0
    move.w  d0, VDP_DATA
    bra.s   .rf_em
.rf_emname:
    lea     song_title, a3
    moveq   #8-1, d0
.rf_emn:
    moveq   #0, d5
    move.b  (a3)+, d5
    add.w   d1, d5
    move.w  d5, VDP_DATA
    dbra    d0, .rf_emn
    bra     .rf_songs
.rf_songs:
    lea     dir_cache, a2
    moveq   #0, d7                          ; list position P
    moveq   #DIR_N-1, d3
.rf_ll:
    cmpi.b  #$A5, (a2)
    bne.s   .rf_ln
    move.w  d7, d6
    sub.w   d4, d6
    bmi.s   .rf_ln2
    cmpi.w  #16, d6
    bcc.s   .rf_ln2
    addi.w  #9, d6
    moveq   #0, d1
    cmp.w   d2, d7
    bne.s   .rf_h0
    tst.b   files_menu                       ; full-row highlight only while the menu is open
    beq.s   .rf_h0
    moveq   #$60, d1
.rf_h0:
    moveq   #0, d0
    move.w  d6, d0
    lsl.w   #6, d0
    addq.w  #3, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    lea     6(a2), a3
    moveq   #8-1, d0
.rf_nm:
    moveq   #0, d5
    move.b  (a3)+, d5
    add.w   d1, d5
    move.w  d5, VDP_DATA
    dbra    d0, .rf_nm
    moveq   #0, d0                          ; size (X.YKB) at col 12
    move.w  d6, d0
    lsl.w   #6, d0
    addi.w  #12, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #0, d0
    move.w  4(a2), d0
    bsr     draw_kb1
.rf_ln2:
    addq.w  #1, d7
.rf_ln:
    lea     16(a2), a2
    dbra    d3, .rf_ll
    tst.b   files_menu
    bne     .rf_menu                        ; menu open -> draw the sub-menu
    bsr     files_name_addr                  ; a1=buffer, d0=dir index (-1 = the (empty) slot)
    tst.l   d0
    bpl.s   .rf_curdraw                      ; real slot -> draw the cursor
    tst.b   new_named
    beq     .rf_done                         ; (empty) not yet named -> no char cursor (the (EMPTY) highlight shows it)
.rf_curdraw:
    lea     VDP_CTRL, a0                      ; (dir helpers may have clobbered a0)
    moveq   #0, d0
    move.b  opt_song, d0
    andi.w  #15, d0
    addi.w  #9, d0
    lsl.w   #6, d0
    addq.w  #3, d0
    moveq   #0, d1
    move.b  files_namecol, d1
    add.w   d1, d0
    add.w   d0, d0
    swap    d0
    ori.l   #$40000003, d0
    move.l  d0, (a0)
    moveq   #0, d0
    move.b  (a1,d1.w), d0
    addi.w  #$60, d0
    move.w  d0, VDP_DATA
    bra     .rf_done
.rf_menu:                                   ; --- action sub-menu on the right ---
    moveq   #10, d3                         ; SAVE (menu_row 0) at row 10 col 22 (below the divider)
    moveq   #22, d4
    moveq   #0, d2
    tst.b   menu_row
    bne.s   .rf_sm0
    moveq   #$60, d2
.rf_sm0:
    lea     str_p_save, a1
    bsr     print_hl
    moveq   #11, d3                         ; LOAD (menu_row 1)
    moveq   #22, d4
    moveq   #0, d2
    cmpi.b  #1, menu_row
    bne.s   .rf_sm1
    moveq   #$60, d2
.rf_sm1:
    lea     str_p_load, a1
    bsr     print_hl
    moveq   #12, d3                         ; CLEAR (menu_row 2)
    moveq   #22, d4
    moveq   #0, d2
    cmpi.b  #2, menu_row
    bne.s   .rf_sm2
    moveq   #$60, d2
.rf_sm2:
    lea     str_o_clr, a1
    bsr     print_hl
    moveq   #13, d3                         ; PURGE PHRASE (menu_row 3) -- working-song, not the slot
    moveq   #22, d4
    moveq   #0, d2
    cmpi.b  #3, menu_row
    bne.s   .rf_sm3
    moveq   #$60, d2
.rf_sm3:
    lea     str_purge_ph, a1
    bsr     print_hl
    moveq   #14, d3                         ; PURGE CHAIN (menu_row 4)
    moveq   #22, d4
    moveq   #0, d2
    cmpi.b  #4, menu_row
    bne.s   .rf_sm3b
    moveq   #$60, d2
.rf_sm3b:
    lea     str_purge_ch, a1
    bsr     print_hl
    moveq   #15, d3                         ; CANCEL (menu_row 5)
    moveq   #22, d4
    moveq   #0, d2
    cmpi.b  #5, menu_row
    bne.s   .rf_sm4
    moveq   #$60, d2
.rf_sm4:
    lea     str_o_cancel, a1
    bsr     print_hl
    moveq   #FILES_STATUS_ROW, d3           ; always erase the previous transient status first
    moveq   #22, d4                         ; (SURE? must disappear after navigation/timeout)
    lea     str_blank15, a1
    bsr     print_at
    move.b  proj_armed, d0                  ; status line: SURE? while any action is armed, else FREED nn
    cmpi.b  #CONF_SAVE, d0
    blo.s   .rf_freed
    cmpi.b  #CONF_PURGE_CHAIN, d0
    bhi.s   .rf_freed
.rf_sure:
    moveq   #FILES_STATUS_ROW, d3
    moveq   #22, d4
    lea     str_sure, a1
    bsr     print_at
    bra.s   .rf_done
.rf_freed:
    move.b  purge_freed, d0
    cmpi.b  #$FF, d0
    beq.s   .rf_done
    moveq   #FILES_STATUS_ROW, d3
    moveq   #22, d4
    lea     str_freed, a1                   ; "FREED " (6 ch) -> VDP auto-advances to col 28
    bsr     print_at
    move.b  purge_freed, d3
    moveq   #0, d4
    bsr     draw_hex2                        ; the count, right after
.rf_done:
    movem.l (sp)+, d0-d7/a0-a3
.rf_x:
    rts
draw_go_hl:                                ; draw "GO" at (d3=row, d4=col); highlight if cur_row==d6. a0=VDP_CTRL.
    moveq   #0, d2
    cmp.b   cur_row, d6
    bne.s   .dgh0
    moveq   #$60, d2
.dgh0:
    lea     str_go, a1
    bra     print_hl

; ---- instrument tiers: ROM factory bank + SRAM cross-song bank <-> the current song instrument ----
do_bank_action:                            ; row 1: col 2 = SRAM LOAD, col 3 = SRAM SAVE, col 4 = ROM LOAD
    cmpi.b  #3, cur_col
    bne.s   .dba_nc2
    move.b  bank_slot, d0                   ; col 3 = SRAM SAVE: instrument unchanged, no repaint
    bra     bank_save_instr
.dba_nc2:
    cmpi.b  #5, cur_col
    bne.s   .dba_ld
    move.b  rom_slot, d0                    ; col 5 = ROM LOAD (factory[rom_slot])
    bsr     rom_load_instr
    bra.s   .dba_redraw
.dba_ld:
    move.b  bank_slot, d0                   ; col 2 = SRAM LOAD
    bsr     bank_load_instr
.dba_redraw:
    bsr     invalidate_cur_instr_patches    ; slot number stayed the same, but its patch data may have changed
    move.b  #1, need_clear                  ; pulled in a new instrument -> repaint + re-rasterise envelopes
    move.b  #1, env_dirty
    rts

rom_load_instr:                            ; d0 = factory slot -> copy fm_factory[d0] into cur_instr (RAM->RAM)
    movem.l d0-d2/a0-a1, -(sp)
    andi.w  #$FF, d0
    cmpi.w  #NINSTR, d0
    bcc.s   .rli_done
    mulu.w  #INSTR_SIZE, d0
    lea     fm_factory, a0
    adda.l  d0, a0
    moveq   #0, d1
    move.b  cur_instr, d1
    mulu.w  #INSTR_SIZE, d1
    lea     instrum, a1
    adda.l  d1, a1
    moveq   #INSTR_SIZE-1, d2
.rli_c:
    move.b  (a0)+, (a1)+
    dbra    d2, .rli_c
    lea     instrum+i_pan, a1             ; ROM preset load -> force stereo L+R (only ROM, not SRAM/RAM)
    adda.l  d1, a1                          ; d1 still = cur_instr*INSTR_SIZE
    move.b  #3, (a1)
    lea     instrum, a0                    ; factory files may predate packed SSG / FM GROUP metadata
    adda.l  d1, a0
    bsr     sanitize_fm_ssg_record
.rli_done:
    movem.l (sp)+, d0-d2/a0-a1
    rts

sram_bank_setup:                           ; d0 = bank slot -> a1 = phys, d5 = stride; Z set = no SRAM
    tst.b   sram_layout
    beq.s   .sbs_none
    moveq   #0, d3                          ; stride shift: odd-byte = 1, linear = 0
    cmpi.b  #1, sram_layout
    bne.s   .sbs_lin
    moveq   #1, d3
.sbs_lin:
    moveq   #1, d5
    lsl.l   d3, d5
    moveq   #0, d1
    move.b  d0, d1
    mulu.w  #INSTR_SIZE, d1
    addi.l  #SRAM_BANK, d1                  ; logical = bank base + slot*64
    lsl.l   d3, d1
    lea     $00200001, a1
    adda.l  d1, a1
    move.b  #1, $A130F1                     ; map SRAM
    moveq   #1, d0                          ; Z clear = OK
    rts
.sbs_none:
    moveq   #0, d0
    rts

bank_save_instr:                           ; d0 = bank slot -> store cur_instr into SRAM bank slot
    movem.l d0-d5/a0-a1, -(sp)
    bsr     sram_bank_setup
    beq.s   .bsi_done
    moveq   #0, d1
    move.b  cur_instr, d1
    mulu.w  #INSTR_SIZE, d1
    lea     instrum, a0
    adda.l  d1, a0
    moveq   #INSTR_SIZE-1, d2
.bsi_w:
    move.b  (a0)+, (a1)
    adda.l  d5, a1
    dbra    d2, .bsi_w
    move.b  #0, $A130F1                     ; unmap (protect)
.bsi_done:
    movem.l (sp)+, d0-d5/a0-a1
    rts

bank_load_instr:                           ; d0 = bank slot -> load SRAM bank slot into cur_instr ($FF type = empty, skip)
    movem.l d0-d5/a0-a1, -(sp)
    bsr     sram_bank_setup
    beq.s   .bli_done
    cmpi.b  #$FF, (a1)                       ; first byte = i_type; $FF = never-saved slot
    beq.s   .bli_unmap
    moveq   #0, d1
    move.b  cur_instr, d1
    mulu.w  #INSTR_SIZE, d1
    lea     instrum, a0
    adda.l  d1, a0
    moveq   #INSTR_SIZE-1, d2
.bli_r:
    move.b  (a1), (a0)+
    adda.l  d5, a1
    dbra    d2, .bli_r
    lea     instrum, a0                    ; SRAM libraries may predate packed SSG-EG
    adda.l  d1, a0
    bsr     sanitize_fm_ssg_record
.bli_unmap:
    move.b  #0, $A130F1
.bli_done:
    movem.l (sp)+, d0-d5/a0-a1
    rts

save_song:                                 ; save the work-RAM image to SRAM slot (proj_slot-1)
    movem.l d0-d7/a0-a3, -(sp)
    move.b  proj_slot, d0                   ; refuse a slot beyond this cart's capacity (sram_slots)
    cmp.b   sram_slots, d0
    bhi     .sv_done
    bsr     gather_globals
    move.b  proj_slot, d0
    subq.b  #1, d0
    bsr     sram_setup                      ; a1 = phys base, d5 = stride
    beq     .sv_done                        ; no SRAM
    bsr     data_checksum                   ; d2 = checksum
    lea     save_magic, a0                  ; header: magic+version (6 bytes)
    moveq   #6-1, d1
.sv_hm:
    move.b  (a0)+, (a1)
    adda.l  d5, a1
    dbra    d1, .sv_hm
    move.w  d2, d4                          ; checksum hi, lo
    lsr.w   #8, d4
    move.b  d4, (a1)
    adda.l  d5, a1
    move.b  d2, (a1)
    adda.l  d5, a1
    lea     song_title, a0                  ; title (8 bytes)
    moveq   #8-1, d1
.sv_ht:
    move.b  (a0)+, (a1)
    adda.l  d5, a1
    dbra    d1, .sv_ht
    lea     SAVE_BASE, a0                   ; data block (SAVE_DATA bytes)
    move.w  #SAVE_DATA-1, d1
.sv_db:
    move.b  (a0)+, (a1)
    adda.l  d5, a1
    dbra    d1, .sv_db
    move.b  #0, $A130F1                     ; unmap
    bsr     data_longsum                    ; remember the saved state for the unsaved indicator
    move.l  d0, saved_sum
    clr.b   song_dirty
.sv_done:
    movem.l (sp)+, d0-d7/a0-a3
    rts

; ============================================================================
; CONT: song-to-song continuity (CONT.md). Snapshot the masked voices before a
; live load, then re-plant them as looping "bridges" after it so the groove never
; stops. v1: the bridge mechanism + a LIVE-style entry (non-carried voices go
; silent). The beat-quantized arm/fire, the tempo glide, and the SONG-restart
; entry are the next increments.
; ============================================================================

; Snapshot every masked, active track. The private phrase buffers and a shared pool of
; every instrument they actually reference live outside SAVE_BASE, so a validated load
; can replace the complete song image without changing the bridge on the next audio tick.
cont_snapshot_all:
    movem.l d5-d7/a0-a1/a6, -(sp)
    clr.b   cont_active                    ; a second CONT hop supersedes the previous target/backup set
    lea     carry_slot, a0                 ; carry_slot[] <- $FF (none)
    moveq   #NCH-1, d7
.csa_clr:
    move.b  #$FF, (a0)+
    dbra    d7, .csa_clr
    moveq   #0, d6                          ; d6 = cont_mask (loaded once; snapshot_one preserves it)
    move.w  cont_mask, d6
    moveq   #0, d5                          ; next free slot
    moveq   #0, d7                          ; track index
.csa_loop:
    btst    d7, d6
    beq.s   .csa_next                       ; track not flagged
    cmpi.b  #NCARRY, d5
    bhs.s   .csa_next                       ; pool full -> drop the excess
    move.w  d7, d0                          ; a6 = &ch_state[track]
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
    cmpi.b  #$FF, c_chain(a6)              ; inactive track -> nothing to carry
    beq.s   .csa_next
    lea     carry_slot, a0                 ; carry_slot[track] = slot
    move.b  d5, (a0,d7.w)
    bsr     cont_snapshot_one              ; d5=slot, a6=channel
    addq.b  #1, d5
.csa_next:
    addq.b  #1, d7
    cmpi.b  #NCH, d7
    blo.s   .csa_loop
    bsr     cont_snapshot_instr_all        ; retain all unique IN refs + each channel's current patch
    bsr     cont_snapshot_globals          ; source modulation remains authoritative during overlap
    movem.l (sp)+, d5-d7/a0-a1/a6
    rts

cont_snapshot_one:                         ; d5=slot, a6=channel. Clobbers d0-d1/a0-a1.
    movea.l c_phrase(a6), a0               ; source phrase (ptr into the phrases pool)
    move.w  d5, d0
    mulu.w  #PHRASE_SIZE, d0
    lea     carry_buf, a1
    adda.w  d0, a1                          ; dest = carry_buf[slot]
    moveq   #PHRASE_SIZE-1, d1
.cso_p:
    move.b  (a0)+, (a1)+
    dbra    d1, .cso_p
    move.w  d5, d0                          ; save the within-phrase phase for a beat-matched replant
    lea     carry_row, a1
    move.b  c_row(a6), (a1,d0.w)
    lea     carry_curinst, a1
    move.b  c_instr(a6), (a1,d0.w)          ; current held note may precede the next IN-bearing row
    rts

; Add source instrument d0 to the shared carry pool if it is not there already. If the
; bounded pool is full its map entry remains $FF; only tracks that need that entry will be
; declined after the target load, so no target data is ever overwritten speculatively.
cont_collect_instr:                        ; d0.b = source slot; preserves all registers
    movem.l d0-d4/a0-a2, -(sp)
    andi.w  #$00FF, d0
    cmpi.w  #NINSTR, d0
    bhs.s   .cci_done
    lea     carry_map, a0
    cmpi.b  #$FF, (a0,d0.w)
    bne.s   .cci_done
    moveq   #0, d1
    move.b  carry_icount, d1
    cmpi.w  #CARRY_NINSTR, d1
    bhs.s   .cci_done
    move.b  d1, (a0,d0.w)
    move.w  d0, d2
    mulu.w  #INSTR_SIZE, d2
    lea     instrum, a1
    adda.w  d2, a1
    move.w  d1, d2
    mulu.w  #INSTR_SIZE, d2
    lea     carry_instr, a2
    adda.w  d2, a2
    moveq   #INSTR_SIZE-1, d3
.cci_copy:
    move.b  (a1)+, (a2)+
    dbra    d3, .cci_copy
    addq.b  #1, carry_icount
.cci_done:
    movem.l (sp)+, d0-d4/a0-a2
    rts

cont_snapshot_instr_all:
    movem.l d0-d7/a0-a2, -(sp)
    clr.b   carry_icount
    lea     carry_map, a0
    moveq   #NINSTR-1, d0
.csia_map:
    move.b  #$FF, (a0)+
    dbra    d0, .csia_map
    lea     carry_borrow, a0
    moveq   #CARRY_NINSTR-1, d0
.csia_borrow:
    move.b  #$FF, (a0)+
    dbra    d0, .csia_borrow
    moveq   #0, d7                          ; track
.csia_track:
    lea     carry_slot, a0
    moveq   #0, d6
    move.b  (a0,d7.w), d6
    cmpi.b  #$FF, d6
    beq.s   .csia_next
    lea     carry_curinst, a0               ; include the note that is already sounding at the boundary
    moveq   #0, d0
    move.b  (a0,d6.w), d0
    bsr     cont_collect_instr
    move.w  d6, d0
    mulu.w  #PHRASE_SIZE, d0
    lea     carry_buf+1, a1                 ; scan the copied phrase's 16 IN columns
    adda.w  d0, a1
    moveq   #16-1, d5
.csia_phrase:
    moveq   #0, d0
    move.b  (a1), d0
    bsr     cont_collect_instr
    addq.l  #4, a1
    dbra    d5, .csia_phrase
.csia_next:
    addq.b  #1, d7
    cmpi.b  #NCH, d7
    blo.s   .csia_track
    moveq   #0, d7                          ; PERC records also depend on a separate FM base record
.csia_dep:
    cmp.b   carry_icount, d7                ; count may grow as dependencies are appended
    bhs.s   .csia_done
    move.w  d7, d0
    mulu.w  #INSTR_SIZE, d0
    lea     carry_instr, a0
    adda.w  d0, a0
    cmpi.b  #5, i_type(a0)
    bne.s   .csia_depnext
    moveq   #0, d0
    move.b  i_pbase(a0), d0
    bsr     cont_collect_instr
.csia_depnext:
    addq.b  #1, d7
    bra.s   .csia_dep
.csia_done:
    movem.l (sp)+, d0-d7/a0-a2
    rts

cont_snapshot_globals:
    movem.l d0/a0-a1, -(sp)
    lea     lfo_cfg, a0
    lea     carry_lfo_cfg, a1
    moveq   #GLOB_LFO_LEN-1, d0
.csg_cfg:
    move.b  (a0)+, (a1)+
    dbra    d0, .csg_cfg
    lea     lfo_phase, a0
    lea     carry_lfo_phase, a1
    moveq   #(NLFO*2)-1, d0
.csg_phase:
    move.b  (a0)+, (a1)+
    dbra    d0, .csg_phase
    move.b  g_lfo, carry_g_lfo
    move.b  proj_tsp, carry_proj_tsp
    move.b  scale_key, carry_scale_key
    move.b  scale_type, carry_scale_type
    movem.l (sp)+, d0/a0-a1
    rts

; Build a conservative target-bank usage mask. Every instrument referenced by any target phrase,
; plus every PERC base dependency, is protected from CONT's temporary carried-patch swap.
cont_mark_used_instr:
    movem.l d0-d1/d3/d7/a0, -(sp)
    moveq   #0, d3
    lea     phrases+1, a0                  ; IN byte in each four-byte phrase row
    move.w  #(NPHRASES*16)-1, d7
.cmu_phrase:
    moveq   #0, d0
    move.b  (a0), d0
    cmpi.b  #NINSTR, d0
    bhs.s   .cmu_pnext
    bset    d0, d3
.cmu_pnext:
    addq.l  #4, a0
    dbra    d7, .cmu_phrase
    lea     instrum, a0
    moveq   #NINSTR-1, d7
.cmu_perc:
    cmpi.b  #5, i_type(a0)
    bne.s   .cmu_inext
    moveq   #0, d0
    move.b  i_pbase(a0), d0
    cmpi.b  #NINSTR, d0
    bhs.s   .cmu_inext
    bset    d0, d3
.cmu_inext:
    lea     INSTR_SIZE(a0), a0
    dbra    d7, .cmu_perc
    move.l  d3, cont_used
    movem.l (sp)+, d0-d1/d3/d7/a0
    rts

; Restore every target slot displaced by the shared carried-instrument pool. The source records
; stay borrowed until the final bridge retires because several bridges may share one patch.
cont_restore_instr_all:
    movem.l d0-d4/a0-a2, -(sp)
    moveq   #0, d4
.cria_loop:
    cmp.b   carry_icount, d4
    bhs.s   .cria_done
    lea     carry_borrow, a0
    moveq   #0, d1
    move.b  (a0,d4.w), d1
    cmpi.b  #$FF, d1
    beq.s   .cria_next
    move.w  d4, d0
    mulu.w  #INSTR_SIZE, d0
    lea     carry_instr, a1
    adda.w  d0, a1                          ; target backup
    move.w  d1, d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a2
    adda.w  d0, a2
    moveq   #INSTR_SIZE-1, d2
.cria_copy:
    move.b  (a1)+, (a2)+
    dbra    d2, .cria_copy
    move.b  #$FF, (a0,d4.w)
.cria_next:
    addq.b  #1, d4
    bra.s   .cria_loop
.cria_done:
    movem.l (sp)+, d0-d4/a0-a2
    rts

cont_clear_echo_ring:
    movem.l d0/a0, -(sp)
    clr.b   echo_head
    lea     echo_ring, a0
    move.w  #256-1, d0
.ccer_loop:
    clr.b   (a0)+
    dbra    d0, .ccer_loop
    movem.l (sp)+, d0/a0
    rts

; While bridges exist the runtime modulation bank belongs to the source song. Once the last
; bridge retires, recover the target configuration from its committed SAVE_BASE snapshot.
cont_restore_source_globals:
    movem.l d0/a0-a1, -(sp)
    lea     carry_lfo_cfg, a0
    lea     lfo_cfg, a1
    moveq   #GLOB_LFO_LEN-1, d0
.crsg_cfg:
    move.b  (a0)+, (a1)+
    dbra    d0, .crsg_cfg
    lea     carry_lfo_phase, a0
    lea     lfo_phase, a1
    moveq   #(NLFO*2)-1, d0
.crsg_phase:
    move.b  (a0)+, (a1)+
    dbra    d0, .crsg_phase
    move.b  carry_g_lfo, g_lfo
    move.b  carry_proj_tsp, proj_tsp
    move.b  carry_scale_key, scale_key
    move.b  carry_scale_type, scale_type
    move.b  #1, g_lfo_dirty
    movem.l (sp)+, d0/a0-a1
    rts

cont_restore_target_globals:
    movem.l d0/a0-a1, -(sp)
    lea     SAVE_BASE+GLOB_LFO_OFS, a0
    lea     lfo_cfg, a1
    moveq   #GLOB_LFO_LEN-1, d0
.crtg_cfg:
    move.b  (a0)+, (a1)+
    dbra    d0, .crtg_cfg
    bsr     sanitize_lfo_cfg
    bsr     reset_lfo_runtime
    move.b  SAVE_BASE+3, g_lfo
    move.b  SAVE_BASE+0, proj_tsp
    move.b  SAVE_BASE+10, scale_key
    move.b  SAVE_BASE+11, scale_type
    move.b  #1, g_lfo_dirty
    bsr     cont_clear_echo_ring            ; target echo always begins from a clean, target-indexed history
    movem.l (sp)+, d0/a0-a1
    rts

; Retire one bridge. Target instrument slots and target modulation return atomically only
; when the final bridge has gone, preventing a shared borrowed patch from disappearing early.
cont_restore_track:                       ; a6=channel; preserves all registers
    movem.l d0-d2/a0-a2, -(sp)
    moveq   #0, d2
    move.b  c_track(a6), d2
    lea     carry_slot, a2
    cmpi.b  #$FF, (a2,d2.w)
    beq.s   .crt_done
    move.b  #$FF, (a2,d2.w)
    lea     pshadow, a0                    ; restored RAM differs from the chip's current patch
    move.b  #$FF, (a0,d2.w)
    tst.b   cont_active
    beq.s   .crt_done
    subq.b  #1, cont_active
    bne.s   .crt_done
    bsr     cont_restore_instr_all
    bsr     cont_restore_target_globals
.crt_done:
    movem.l (sp)+, d0-d2/a0-a2
    rts

; A manual transport stop retires every bridge immediately and restores all borrowed target slots.
cont_restore_all:
    movem.l d0-d1/d7/a0/a6, -(sp)
    moveq   #0, d7
    lea     ch_state, a6
.cra_loop:
    cmpi.b  #CONT_BRIDGE, c_chain(a6)
    bne.s   .cra_next
    bsr     cont_restore_track
    move.b  #$FF, c_chain(a6)
    move.b  #$FF, c_kshadow(a6)
    clr.b   c_keyon(a6)
    clr.b   c_estate(a6)
    clr.b   c_vol(a6)
    lea     live_on, a0
    clr.b   (a0,d7.w)
    lea     live_q, a0
    clr.b   (a0,d7.w)
    lea     live_when, a0
    clr.b   (a0,d7.w)
.cra_next:
    lea     CHSIZE(a6), a6
    addq.b  #1, d7
    cmpi.b  #NCH, d7
    blo.s   .cra_loop
    movem.l (sp)+, d0-d1/d7/a0/a6
    rts

; Plant after the target load. Allocate one protected target slot per distinct retained source
; instrument, remap every private phrase IN reference, and leave every target chain stopped.
cont_plant_all:
    movem.l d0-d7/a0-a1/a6, -(sp)
    bsr     cont_mark_used_instr           ; loaded target bank/phrases are now resident
    move.l  cont_used, d6
    clr.b   cont_active
    bsr     cont_clear_echo_ring            ; source instrument numbers must never survive in target echo history
    lea     carry_borrow, a0
    moveq   #CARRY_NINSTR-1, d0
.cpa_bclr:
    move.b  #$FF, (a0)+
    dbra    d0, .cpa_bclr
    moveq   #0, d7                          ; reserve target slots first; do not mutate the bank on failure
.cpa_reserve:
    cmp.b   carry_icount, d7
    bhs.s   .cpa_deps
    moveq   #NINSTR-1, d4
.cpa_findslot:
    btst    d4, d6
    beq.s   .cpa_gotslot
    dbra    d4, .cpa_findslot
    bra     .cpa_decline_all               ; insufficient free slots: target bank remains untouched
.cpa_gotslot:
    bset    d4, d6
    lea     carry_borrow, a0
    move.b  d4, (a0,d7.w)
    addq.b  #1, d7
    bra.s   .cpa_reserve
.cpa_deps:
    moveq   #0, d7                          ; rewrite retained PERC base references to borrowed target slots
.cpa_deploop:
    cmp.b   carry_icount, d7
    bhs.s   .cpa_swap_start
    move.w  d7, d0
    mulu.w  #INSTR_SIZE, d0
    lea     carry_instr, a0
    adda.w  d0, a0
    cmpi.b  #5, i_type(a0)
    bne.s   .cpa_depnext
    moveq   #0, d0
    move.b  i_pbase(a0), d0
    lea     carry_map, a1
    moveq   #0, d1
    move.b  (a1,d0.w), d1
    cmpi.b  #$FF, d1
    beq     .cpa_decline_all                ; an incomplete PERC/base pair cannot be planted safely
    lea     carry_borrow, a1
    move.b  (a1,d1.w), i_pbase(a0)
.cpa_depnext:
    addq.b  #1, d7
    bra.s   .cpa_deploop
.cpa_swap_start:
    moveq   #0, d7                          ; source records enter their reserved target slots;
.cpa_swap_loop:                             ; carry_instr becomes the displaced target-record backup
    cmp.b   carry_icount, d7
    bhs.s   .cpa_tracks
    move.w  d7, d0
    mulu.w  #INSTR_SIZE, d0
    lea     carry_instr, a0
    adda.w  d0, a0
    lea     carry_borrow, a1
    moveq   #0, d4
    move.b  (a1,d7.w), d4
    move.w  d4, d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a1
    adda.w  d0, a1
    moveq   #INSTR_SIZE-1, d1
.cpa_swap:
    move.b  (a0), d2
    move.b  (a1), d0
    move.b  d0, (a0)+
    move.b  d2, (a1)+
    dbra    d1, .cpa_swap
    addq.b  #1, d7
    bra.s   .cpa_swap_loop
.cpa_tracks:
    moveq   #0, d7                          ; track index
.cpa_loop:
    move.w  d7, d0                          ; a6 = &ch_state[track]
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
    lea     carry_slot, a0
    moveq   #0, d5
    move.b  (a0,d7.w), d5                  ; slot for this track ($FF = not carried)
    cmpi.b  #$FF, d5
    bne.s   .cpa_bridge
.cpa_notcarried:
                                              ; handover is LIVE-only: performer brings target tracks in manually
    move.b  #$FF, c_chain(a6)
    move.b  #0, c_vol(a6)
    move.b  #0, c_estate(a6)
    move.b  #0, c_keyon(a6)
    lea     live_on, a0                   ; old-song LIVE state must never survive onto an uncarried track
    clr.b   (a0,d7.w)
    lea     live_q, a0
    clr.b   (a0,d7.w)
    lea     live_when, a0
    clr.b   (a0,d7.w)
    bra     .cpa_next
.cpa_bridge:
    move.w  d5, d0                          ; c_phrase = &carry_buf[slot]
    mulu.w  #PHRASE_SIZE, d0
    lea     carry_buf, a0
    adda.w  d0, a0
    lea     carry_curinst, a1               ; current held instrument must have survived the bounded pool
    moveq   #0, d0
    move.b  (a1,d5.w), d0
    lea     carry_map, a1
    moveq   #0, d4
    move.b  (a1,d0.w), d4
    cmpi.b  #$FF, d4
    beq     .cpa_drop
    lea     carry_borrow, a1
    move.b  (a1,d4.w), d4                  ; d4 = remapped current instrument
    move.w  d4, d0
    mulu.w  #INSTR_SIZE, d0
    lea     instrum, a6
    cmpi.b  #2, (a6,d0.w)
    beq     .cpa_drop_rechan                ; WAVE depends on per-song waveform RAM, which was replaced
    lea     1(a0), a1                       ; validate every valid IN before changing any of them
    moveq   #16-1, d1
.cpa_validate:
    moveq   #0, d0
    move.b  (a1), d0
    cmpi.b  #NINSTR, d0
    bhs.s   .cpa_vnext
    lea     carry_map, a6
    moveq   #0, d2
    move.b  (a6,d0.w), d2
    cmpi.b  #$FF, d2
    beq     .cpa_drop_rechan
    lea     carry_borrow, a6
    move.b  (a6,d2.w), d2
    mulu.w  #INSTR_SIZE, d2
    lea     instrum, a6
    cmpi.b  #2, (a6,d2.w)
    beq     .cpa_drop_rechan                ; never combine a source WAVE patch with target waveform data
.cpa_vnext:
    addq.l  #4, a1
    dbra    d1, .cpa_validate
    move.w  d7, d0                          ; validation used a6 as scratch: recover channel pointer
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
    move.l  a0, c_phrase(a6)
    lea     1(a0), a1
    moveq   #16-1, d1
.cpa_in:
    moveq   #0, d0
    move.b  (a1), d0
    cmpi.b  #NINSTR, d0
    bhs.s   .cpa_innext
    lea     carry_map, a6
    moveq   #0, d2
    move.b  (a6,d0.w), d2
    lea     carry_borrow, a6
    move.b  (a6,d2.w), (a1)
.cpa_innext:
    addq.l  #4, a1
    dbra    d1, .cpa_in
    move.w  d7, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
    move.b  #CONT_BRIDGE, c_chain(a6)     ; sentinels
    move.b  d4, c_instr(a6)
    addq.b  #1, cont_active
    lea     live_on, a0                   ; bridge is the only logically active voice on this LIVE track
    move.b  #1, (a0,d7.w)
    lea     live_q, a0
    clr.b   (a0,d7.w)
    lea     live_when, a0
    clr.b   (a0,d7.w)
    move.b  #$FF, c_tbl(a6)                ; a bridge runs no macro table (table data is gone)
    move.w  d5, d0                          ; restore the snapshot phase (beat-match; plays out from here)
    lea     carry_row, a0
    move.b  (a0,d0.w), c_row(a6)
    bra.s   .cpa_next
.cpa_drop_rechan:
    move.w  d7, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a6
    adda.w  d0, a6
.cpa_drop:
    lea     carry_slot, a1
    move.b  #$FF, (a1,d7.w)
    bra     .cpa_notcarried
.cpa_next:
    addq.b  #1, d7
    cmpi.b  #NCH, d7
    blo     .cpa_loop
    tst.b   cont_active
    beq.s   .cpa_none
    bsr     cont_restore_source_globals
    move.w  #6*CHSIZE, d0                  ; no carried T1 -> stale GROUP ownership must not sound T2/T3
    lea     ch_state, a0
    adda.w  d0, a0
    cmpi.b  #CONT_BRIDGE, c_chain(a0)
    beq.s   .cpa_done
    clr.b   clu_claim
    clr.b   clu_mode
    bra.s   .cpa_done
.cpa_none:
    bsr     cont_restore_instr_all          ; allocated pool was unusable: return every target slot now
.cpa_done:
    movem.l (sp)+, d0-d7/a0-a1/a6
    rts

.cpa_decline_all:
    lea     carry_slot, a0
    moveq   #NCH-1, d0
.cpa_decline_loop:
    move.b  #$FF, (a0)+
    dbra    d0, .cpa_decline_loop
    clr.b   carry_icount                    ; no swaps occurred, so the normal track loop can mute safely
    bra     .cpa_tracks

; Driver: swap to save slot d0 (1-based) into a LIVE handover. Only the carried
; private phrases sound after the load; target chains enter when the performer
; explicitly triggers their SONG cells.
cont_do_load:                              ; d0 = target directory entry index -> load it live
    move.b  #1, save_busy                  ; one atomic validate -> snapshot -> commit transaction
    clr.b   load_ok
    move.b  #FILE_ERR_NONE, files_error
    bsr     dir_load_stage                 ; leave a known-good target staged before touching bridge backups
    tst.b   d4
    beq.s   .cdl_done                      ; bad target: current song and any active transition are untouched
    bsr     cont_snapshot_all
    bsr     cont_groove_avg                ; capture the OLD tempo (avg frames/row) for the glide
    move.b  d0, glide_from
    bsr     dir_load_commit
    move.b  #1, proj_mode                  ; CONT always lands in LIVE: no target track auto-starts
    clr.b   play_mode                      ; discard any saved/old chain or phrase audition mode
    bsr     cont_groove_avg               ; the NEW tempo
    move.b  d0, glide_to
    bsr     cont_plant_all
    bsr     cont_glide_start              ; ramp old->new over SLID bars (if they differ)
.cdl_done:
    clr.b   save_busy
    rts

; --- tempo glide: genmddj is groove-as-tempo, so glide a flat "scratch" groove (selected by
;     groove_sel==NGROOVES) one rung per master bar from the old avg to the new (CONT.md 3.2). ---
cont_groove_avg:                           ; -> d0.b = average frames/row of the active groove
    movem.l d1-d3/a0, -(sp)
    moveq   #0, d1
    move.b  groove_sel, d1
    cmpi.b  #NGROOVES, d1
    blo.s   .cga_real
    lea     cont_scratch_grv, a0
    bra.s   .cga_sum
.cga_real:
    lsl.w   #4, d1
    lea     grooves, a0
    adda.w  d1, a0
.cga_sum:
    moveq   #0, d0                          ; sum
    moveq   #0, d2                          ; count of nonzero slots
    moveq   #16-1, d3
.cga_l:
    moveq   #0, d1
    move.b  (a0)+, d1
    beq.s   .cga_skip
    add.w   d1, d0
    addq.w  #1, d2
.cga_skip:
    dbra    d3, .cga_l
    tst.w   d2
    beq.s   .cga_z
    divu.w  d2, d0
    andi.l  #$0000FFFF, d0                 ; quotient (low word); drop the remainder
    bra.s   .cga_out
.cga_z:
    moveq   #GROOVE, d0                      ; empty -> fallback
.cga_out:
    movem.l (sp)+, d1-d3/a0
    rts

cont_scratch_fill:                         ; d0.b -> fill all 16 cont_scratch_grv slots
    movem.l d0-d1/a0, -(sp)
    lea     cont_scratch_grv, a0
    moveq   #16-1, d1
.csf_l:
    move.b  d0, (a0)+
    dbra    d1, .csf_l
    movem.l (sp)+, d0-d1/a0
    rts

cont_glide_start:                          ; arm the glide if SLID>0, tempos differ, and not clock-slaved
    move.b  #0, glide_left
    tst.b   cont_slid
    beq.s   .cgs_ret
    move.b  glide_from, d0
    cmp.b   glide_to, d0
    beq.s   .cgs_ret                        ; already matched
    move.b  opt_sync, d0                    ; SYNC IN(3)/MIDI(4)/IN24(5) own tempo externally -> no glide
    cmpi.b  #3, d0
    bhs.s   .cgs_ret
    move.b  cont_slid, glide_left
    move.b  #NGROOVES, groove_sel           ; select the scratch groove
    move.b  glide_from, d0
    bsr     cont_scratch_fill
.cgs_ret:
    rts

cont_glide_step:                           ; once per master bar: step the ramp, hand off at the end
    tst.b   glide_left
    beq.s   .cgt_ret
    subq.b  #1, glide_left
    bne.s   .cgt_interp
    move.b  proj_groove, groove_sel         ; ramp done -> restore the real groove
    rts
.cgt_interp:
    movem.l d0-d3, -(sp)
    moveq   #0, d1                          ; total bars
    move.b  cont_slid, d1
    moveq   #0, d0                          ; bars remaining
    move.b  glide_left, d0
    moveq   #0, d2
    move.b  glide_from, d2
    moveq   #0, d3
    move.b  glide_to, d3
    sub.w   d3, d2                          ; from - to (signed)
    muls.w  d0, d2                          ; * remaining
    tst.w   d1
    beq.s   .cgt_flat
    divs.w  d1, d2                          ; / total
.cgt_flat:
    add.w   d3, d2                          ; + to = current tempo
    move.b  d2, d0
    bsr     cont_scratch_fill
    movem.l (sp)+, d0-d3
.cgt_ret:
    rts

; Arm a beat-quantized swap to save slot d0: cont_ref = the lowest flagged track, whose
; phrase downbeat (row 15->0) fires the swap so the transition lands on the beat. No-op
; when nothing is flagged (FILES then performs a normal validated directory load).
cont_load_arm:                             ; d0 = target directory entry index
    movem.l d0-d2/a0, -(sp)
    tst.w   cont_mask
    beq.s   .cla_done
    move.b  d0, cont_target
    move.w  cont_mask, d1                  ; lowest set bit -> reference track
    moveq   #0, d2
.cla_scan:
    btst    d2, d1
    bne.s   .cla_found
    addq.b  #1, d2
    cmpi.b  #NCH, d2
    blo.s   .cla_scan
    bra.s   .cla_done
.cla_found:
    move.b  d2, cont_ref
    move.w  d2, d0                          ; seed cont_lastrow from the ref voice's row
    mulu.w  #CHSIZE, d0
    lea     ch_state, a0
    adda.w  d0, a0
    move.b  c_row(a0), cont_lastrow
    move.b  #1, cont_pending
.cla_done:
    movem.l (sp)+, d0-d2/a0
    rts

; Serviced each tick from .noadv: fire the armed swap when cont_ref's row wraps to 0.
cont_load_service:
    tst.b   cont_pending
    beq.s   .cls_ret
    movem.l d0-d7/a0-a6, -(sp)
    moveq   #0, d0
    move.b  cont_ref, d0
    mulu.w  #CHSIZE, d0
    lea     ch_state, a0
    adda.w  d0, a0
    move.b  c_row(a0), d1                  ; current row
    move.b  cont_lastrow, d2
    move.b  d1, cont_lastrow
    tst.b   d1                              ; downbeat = at row 0 now...
    bne.s   .cls_out
    tst.b   d2                              ; ...and not at 0 last tick (a real 15->0 wrap)
    beq.s   .cls_out
    move.b  #0, cont_pending               ; FIRE the queued swap on this downbeat
    moveq   #0, d0
    move.b  cont_target, d0
    bsr     cont_do_load
    move.b  #1, vdirty                     ; fired -> refresh FILES (clear the CUED readout)
    bra.s   .cls_done
.cls_out:
    cmpi.b  #SCR_FILES, cur_screen         ; still armed while on FILES -> live CUED countdown
    bne.s   .cls_done
    move.b  #1, vdirty
.cls_done:
    movem.l (sp)+, d0-d7/a0-a6
.cls_ret:
    rts

; Toggle the CONT carry flag of the track under the SONG cursor (cur_col = track 0..NCH-1).
cont_toggle_track:
    moveq   #0, d0
    move.b  cur_col, d0
    cmpi.b  #NCH, d0
    bhs.s   .ctt_ret
    move.w  cont_mask, d1
    bchg    d0, d1                          ; flip the track's carry bit
    move.w  d1, cont_mask
    move.b  #1, vdirty                      ; redraw the SONG marker cues
.ctt_ret:
    rts

load_song:                                 ; load SRAM slot (proj_slot-1) into the work-RAM image
    movem.l d0-d7/a0-a3, -(sp)
    move.b  proj_slot, d0                   ; refuse a slot beyond this cart's capacity (sram_slots)
    cmp.b   sram_slots, d0
    bhi     .ld_done
    subq.b  #1, d0
    bsr     sram_setup
    beq     .ld_done                        ; no SRAM
    lea     save_magic, a0                  ; verify magic "GMDDJ"
    moveq   #5-1, d1
.ld_vm:
    move.b  (a1), d4
    cmp.b   (a0)+, d4
    bne     .ld_bad
    adda.l  d5, a1
    dbra    d1, .ld_vm
    adda.l  d5, a1                          ; skip version
    move.b  (a1), d6                        ; stored checksum (hi, lo)
    adda.l  d5, a1
    lsl.w   #8, d6
    move.b  (a1), d4
    adda.l  d5, a1
    move.b  d4, d6
    lea     song_title, a0                  ; title (8 bytes)
    moveq   #8-1, d1
.ld_ti:
    move.b  (a1), (a0)+
    adda.l  d5, a1
    dbra    d1, .ld_ti
    lea     SAVE_BASE, a0                   ; data block
    move.w  #SAVE_DATA-1, d1
.ld_db:
    move.b  (a1), (a0)+
    adda.l  d5, a1
    dbra    d1, .ld_db
    move.b  #0, $A130F1                     ; unmap
    bsr     data_checksum                   ; verify checksum
    cmp.w   d6, d2
    bne.s   .ld_bad2
    bsr     scatter_globals                 ; unpack the song globals
    bsr     invalidate_patches              ; legacy load also replaced the complete instrument bank
    bsr     ym_test_reset                   ; loaded songs never inherit undocumented chip-test state
    move.b  proj_groove, groove_sel         ; loaded default groove active
    move.b  #1, g_lfo_dirty                 ; re-emit the global LFO on the next SCB push
    bsr     data_longsum                    ; remember the loaded state for the unsaved indicator
    move.l  d0, saved_sum
    clr.b   song_dirty
    move.b  #1, need_clear
    bra.s   .ld_done
.ld_bad:
    move.b  #0, $A130F1                     ; unmap (magic/slot empty)
.ld_bad2:
.ld_done:
    movem.l (sp)+, d0-d7/a0-a3
    rts

edit_echo:                                ; B+dpad on ECHO: adjust MODE/TAP/RD/STER (a1 d2 d3 d4 -> adj_field)
    move.b  cur_row, d0
    beq.s   .ee_mode
    cmpi.b  #1, d0
    beq.s   .ee_tap1
    cmpi.b  #2, d0
    beq.s   .ee_tap2
    cmpi.b  #3, d0
    beq.s   .ee_rd1
    cmpi.b  #4, d0
    beq.s   .ee_rd2
    lea     echo_ster, a1                  ; row 5 = STER (0/1)
    moveq   #1, d3
    moveq   #1, d4
    bra     adj_field
.ee_mode:
    lea     echo_mode, a1                  ; 0..4 = off/F2/F2+F3/T2/T2+T3
    moveq   #4, d3
    moveq   #1, d4
    bra     adj_field
.ee_tap1:
    lea     echo_tap1, a1
    moveq   #63, d3
    moveq   #4, d4
    bra     adj_field
.ee_tap2:
    lea     echo_tap2, a1
    moveq   #63, d3
    moveq   #4, d4
    bra     adj_field
.ee_rd1:
    lea     echo_rd1, a1
    moveq   #15, d3
    moveq   #4, d4
    bra     adj_field
.ee_rd2:
    lea     echo_rd2, a1
    moveq   #15, d3
    moveq   #4, d4
    bra     adj_field

edit_groove:                              ; B+dpad: GRV selector (row 0) or a tick value (rows 1-16)
    tst.b   cur_row
    bne.s   .eg_val
    lea     cur_groove, a1                 ; row 0 = which groove to edit
    moveq   #15, d3
    moveq   #1, d4
    bra     adj_field
.eg_val:
    lea     grooves, a1                    ; rows 1-16 = grooves[cur_groove*16 + (cur_row-1)]
    moveq   #0, d0
    move.b  cur_groove, d0
    lsl.w   #4, d0
    moveq   #0, d1
    move.b  cur_row, d1
    subq.w  #1, d1
    add.w   d1, d0
    adda.w  d0, a1
    moveq   #63, d3                         ; tick count 0-63 (0 = end-of-groove marker)
    moveq   #4, d4
    bra     adj_field

edit_proj:                                ; B+dpad on PROJECT: adjust TMPO/TSP/MODE/LFO/NAME
    move.b  #1, song_dirty                  ; TMPO/TSP/MODE/LFO are saved globals
    move.b  cur_row, d0
    beq     .ep_tmpo
    cmpi.b  #1, d0
    beq     .ep_tsp
    cmpi.b  #2, d0
    beq.s   .ep_mode
    cmpi.b  #3, d0
    beq.s   .ep_lfo
    cmpi.b  #4, d0
    beq.s   .ep_slid
    cmpi.b  #5, d0
    beq.s   .ep_skey
    cmpi.b  #6, d0
    beq.s   .ep_stype
    rts                                       ; NAME is read-only on PROJECT (rename only in FILES)
.ep_slid:
    move.b  #0, song_dirty                  ; CONT (SLID) is a performance choice -> not saved, don't dirty
    lea     cont_slid, a1
    moveq   #16, d3                          ; 0-16 bars
    moveq   #1, d4
    bra     adj_field
.ep_skey:
    lea     scale_key, a1                   ; SCALE KEY 0-11 (C..B), wraps -- saved global
    moveq   #11, d3
    moveq   #1, d4
    bra     adj_wrap
.ep_stype:
    lea     scale_type, a1                  ; SCALE TYPE 0..NSCALE-1, wraps -- saved global
    moveq   #NSCALE-1, d3
    moveq   #1, d4
    bra     adj_wrap
.ep_mode:
    lea     proj_mode, a1
    moveq   #1, d3
    moveq   #1, d4
    bra     adj_field
.ep_lfo:
    lea     g_lfo, a1                        ; global FM LFO: 0=off, 1-8 = on at rate 0-7
    moveq   #8, d3
    moveq   #1, d4
    bsr     adj_field
    move.b  #1, g_lfo_dirty                   ; re-emit $22 on the next push -> new rate heard at once
    rts
.ep_tmpo:                                 ; TMPO = scale the active groove (every tick +-1): faster/slower, swing kept
    moveq   #0, d0                          ; d0 = delta added to every tick (+1 slower / -1 faster)
    btst    #2, d2                          ; Left  -> slower
    beq.s   .et1
    addq.w  #1, d0
.et1:
    btst    #1, d2                          ; Down  -> slower
    beq.s   .et2
    addq.w  #1, d0
.et2:
    btst    #3, d2                          ; Right -> faster
    beq.s   .et3
    subq.w  #1, d0
.et3:
    btst    #0, d2                          ; Up    -> faster
    beq.s   .et4
    subq.w  #1, d0
.et4:
    tst.w   d0
    beq.s   .et6                            ; no net change
    lea     grooves, a1                    ; a1 -> the active groove
    moveq   #0, d1
    move.b  groove_sel, d1
    lsl.w   #4, d1
    adda.w  d1, a1
    moveq   #15, d1
.et5:
    moveq   #0, d3
    move.b  (a1), d3
    beq.s   .etn                            ; 0 = end marker, leave it
    add.w   d0, d3
    cmpi.w  #1, d3                          ; clamp each tick to [1, 63]
    bge.s   .etc
    moveq   #1, d3
.etc:
    cmpi.w  #63, d3
    ble.s   .ets
    moveq   #63, d3
.ets:
    move.b  d3, (a1)
.etn:
    addq.l  #1, a1
    dbra    d1, .et5
.et6:
    rts
.ep_tsp:                                  ; signed-byte transpose like every other TSP: L/R +-1,
    lea     proj_tsp, a1                    ;   U/D +-octave, wrap $00<->$FF (01+ up, FF- down)
    moveq   #255, d3
    moveq   #12, d4
    bra     adj_field

proj_confirm:                              ; d0 = action id; Z set = confirmed (proceed), Z clear = armed
    cmp.b   proj_armed, d0
    bne.s   .pc_arm                          ; nothing/other armed -> arm this row
    move.w  g_ticks, d1
    sub.w   proj_arm_frame, d1
    cmpi.w  #CONFIRM_FRAMES, d1
    bhi.s   .pc_arm                          ; window passed -> re-arm
    clr.b   proj_armed                       ; second tap in time -> confirmed
    moveq   #0, d0
    rts
.pc_arm:
    move.b  d0, proj_armed
    move.w  g_ticks, proj_arm_frame
    move.b  #1, need_clear                   ; redraw so SURE? shows
    moveq   #1, d0
    rts

files_confirm_tick:                       ; cancel an armed FILES action as soon as its UI lifetime ends
    tst.b   proj_armed
    beq.s   .fct_ret
    cmpi.b  #SCR_FILES, cur_screen
    bne.s   .fct_clear
    tst.b   files_menu
    beq.s   .fct_clear
    move.w  g_ticks, d0
    sub.w   proj_arm_frame, d0
    cmpi.w  #CONFIRM_FRAMES, d0
    bls.s   .fct_ret
.fct_clear:
    clr.b   proj_armed
    move.b  #1, vdirty                      ; repaint the transient status row so stale SURE? is erased
.fct_ret:
    rts

files_action:                             ; B-tap on FILES: run the selected sub-menu action (menu must be open)
    tst.b   files_menu
    beq     .oa_ret                          ; list mode -> B-tap does nothing; C+B opens the menu
    move.b  menu_row, d0
    tst.b   d0
    beq     .oa_save
    cmpi.b  #1, d0
    beq     .oa_load
    cmpi.b  #2, d0
    beq     .oa_clear
    cmpi.b  #3, d0
    beq     .oa_purge_ph
    cmpi.b  #4, d0
    beq     .oa_purge_ch
    bra     .oa_done                         ; menu_row 5 = CANCEL -> just close the menu
.oa_save:
    moveq   #CONF_SAVE, d0
    bsr     proj_confirm
    bne     .oa_keepopen
    bsr     files_stop                       ; transport stops for the SRAM op
    bsr     dir_save                         ; saves the working song under song_title
    clr.b   new_named                        ; saved -> the (empty) slot resets to "(EMPTY)"
    bra     .oa_done
.oa_load:
    moveq   #CONF_LOAD, d0
    bsr     proj_confirm
    bne     .oa_keepopen
    tst.b   playing                          ; CONT: playing + flagged -> arm a beat-quantized live swap
    beq.s   .oa_load_stop                     ;   (no transport stop, no immediate load); else stop-and-load
    tst.w   cont_mask
    beq.s   .oa_load_stop
    bsr     dir_count                        ; resolve the cursor selection to a directory entry index
    moveq   #0, d1
    move.b  opt_song, d1
    cmp.l   d0, d1
    bcc.s   .oa_load_stop                    ; the (empty) slot -> can't CONT into a blank; fall to normal
    move.l  d1, d0
    bsr     dir_nth
    tst.l   d0
    bmi     .oa_done
    bsr     cont_load_arm                    ; d0 = dir entry index -> queue the swap (CUED on FILES)
    bra     .oa_done
.oa_load_stop:
    bsr     files_stop
    bsr     dir_count                        ; d0 = song count
    moveq   #0, d1
    move.b  opt_song, d1
    cmp.l   d0, d1
    bcc     .oa_newproj                      ; opt_song >= count -> the (empty) slot -> new blank project
    move.l  d1, d0
    bsr     dir_nth
    tst.l   d0
    bmi     .oa_done
    bsr     dir_load
    tst.b   load_ok
    beq     .oa_done                         ; failed load kept the working song and title intact
    clr.b   repatch                          ; the loaded bank invalidated legacy F1 override restoration
    bsr     fm_prewarm_plan                  ; stopped normal load: silently prepare likely first FM patches
    clr.b   new_named                        ; loaded a song -> the (empty) slot is "(EMPTY)" again
    bra     .oa_done
.oa_newproj:
    move.b  #FILE_ERR_NONE, files_error
    bsr     clear_song                       ; LOAD the (empty) slot = a fresh blank project
    bra     .oa_done
.oa_clear:
    moveq   #CONF_CLEAR, d0
    bsr     proj_confirm
    bne     .oa_keepopen
    bsr     dir_count
    moveq   #0, d1
    move.b  opt_song, d1
    cmp.l   d0, d1
    bcc     .oa_done                         ; (empty) slot -> nothing to clear
    move.l  d1, d0
    bsr     dir_nth
    tst.l   d0
    bmi     .oa_done
    bsr     dir_delete
    bra     .oa_done
.oa_purge_ph:
    moveq   #CONF_PURGE_PHRASE, d0
    bsr     proj_confirm
    bne.s   .oa_keepopen                      ; 1st tap -> armed (SURE? shows); menu stays open
    bsr     purge_phrases
    move.b  d0, purge_freed
    bra.s   .oa_keepopen
.oa_purge_ch:
    moveq   #CONF_PURGE_CHAIN, d0
    bsr     proj_confirm
    bne.s   .oa_keepopen
    bsr     purge_chains
    move.b  d0, purge_freed
.oa_keepopen:
    move.b  #1, need_clear                   ; redraw (SURE? / FREED nn); keep the menu open
    rts
.oa_ret:
    rts
.oa_done:
    clr.b   proj_armed
    move.b  #$FF, purge_freed                ; clear the purge readout when the menu closes
    clr.b   files_menu                       ; the action ran (or was a no-op) -> close the menu
    move.b  #1, need_clear
    rts

files_stop:                                ; stop the transport (clean stop path) before a save/load
    tst.b   playing
    beq.s   .fst_x
    bsr     toggle_play
.fst_x:
    rts

; --- FILES purge: clear unused records (clear-only, no renumber) so they vanish from the RLE save ---
purge_chains:                              ; clear chains not placed in the SONG -> d0.b = chains freed
    lea     purge_used, a0                  ; used-set <- 0
    move.w  #NCHAINS-1, d1
.puc_z:
    clr.b   (a0)+
    dbra    d1, .puc_z
    lea     song, a0                        ; mark every chain referenced by a SONG cell
    move.w  #(NSONGROWS*NCH)-1, d1
.puc_scan:
    moveq   #0, d2
    move.b  (a0)+, d2
    cmpi.b  #$FF, d2
    beq.s   .puc_sn
    lea     purge_used, a1
    st      (a1,d2.w)
.puc_sn:
    dbra    d1, .puc_scan
    moveq   #0, d0                           ; freed count
    moveq   #0, d3                           ; chain index
.puc_each:
    lea     purge_used, a1
    tst.b   (a1,d3.w)
    bne.s   .puc_next                        ; used -> keep
    lea     chains, a1                       ; unused: non-empty? (a placed phrase in any step)
    move.w  d3, d2
    mulu.w  #CHAIN_SIZE, d2
    adda.w  d2, a1                           ; a1 = chain base
    move.l  a1, a0
    moveq   #16-1, d2
.puc_ne:
    cmpi.b  #$FF, (a0)
    bne.s   .puc_clear
    addq.l  #2, a0
    dbra    d2, .puc_ne
    bra.s   .puc_next                        ; already empty -> nothing to free
.puc_clear:
    moveq   #CHAIN_SIZE-1, d2
.puc_cl:
    move.b  #$FF, (a1)+
    dbra    d2, .puc_cl
    addq.b  #1, d0
.puc_next:
    addq.w  #1, d3
    cmpi.w  #NCHAINS, d3
    blo.s   .puc_each
    rts

purge_phrases:                             ; clear phrases not reachable from the SONG (song->chain->step) -> d0.b = freed
    lea     purge_used, a0
    move.w  #NPHRASES-1, d1
.pup_z:
    clr.b   (a0)+
    dbra    d1, .pup_z
    lea     song, a0                         ; walk song -> each used chain's steps -> mark phrases
    move.w  #(NSONGROWS*NCH)-1, d1
.pup_scan:
    moveq   #0, d2
    move.b  (a0)+, d2
    cmpi.b  #$FF, d2
    beq.s   .pup_sn
    movem.l d1/a0, -(sp)                     ; preserve the song scan over the chain-step inner loop
    lea     chains, a1
    mulu.w  #CHAIN_SIZE, d2
    adda.w  d2, a1                           ; a1 = chain base
    moveq   #16-1, d3
.pup_step:
    moveq   #0, d4
    move.b  (a1), d4
    cmpi.b  #$FF, d4
    beq.s   .pup_st_n
    lea     purge_used, a0
    st      (a0,d4.w)
.pup_st_n:
    addq.l  #2, a1
    dbra    d3, .pup_step
    movem.l (sp)+, d1/a0
.pup_sn:
    dbra    d1, .pup_scan
    moveq   #0, d0                           ; freed count
    moveq   #0, d3                           ; phrase index
.pup_each:
    lea     purge_used, a1
    tst.b   (a1,d3.w)
    bne.s   .pup_next
    lea     phrases, a1                       ; unused: non-empty? (note != $FF or cmd != 0 in any row)
    move.w  d3, d2
    lsl.w   #6, d2
    adda.w  d2, a1                           ; a1 = phrase base
    move.l  a1, a0
    moveq   #16-1, d2
.pup_ne:
    cmpi.b  #$FF, (a0)
    bne.s   .pup_clear
    tst.b   (2,a0)
    bne.s   .pup_clear
    addq.l  #4, a0
    dbra    d2, .pup_ne
    bra.s   .pup_next                        ; already empty -> skip
.pup_clear:
    moveq   #16-1, d2                         ; 16 rows -> $FF,0,0,0 (the empty-phrase pattern)
.pup_cl:
    move.b  #$FF, (a1)+
    clr.b   (a1)+
    clr.b   (a1)+
    clr.b   (a1)+
    dbra    d2, .pup_cl
    addq.b  #1, d0
.pup_next:
    addq.w  #1, d3
    cmpi.w  #NPHRASES, d3
    blo.s   .pup_each
    rts

files_menu_toggle:                         ; FILES C+B: open/close the SAVE/LOAD/CLEAR sub-menu
    tst.b   sram_layout
    beq.s   .fmt_x                           ; no SRAM -> no menu
    tst.b   files_menu
    bne.s   .fmt_close
    move.b  cur_row, opt_song                ; freeze the selected slot
    move.b  #$FF, purge_freed                ; no purge readout until a purge runs this session
    clr.b   proj_armed                       ; no stale confirm carried into the menu
    move.b  #1, files_menu
    move.b  #1, need_clear
    rts
.fmt_close:
    clr.b   proj_armed                       ; closing immediately disarms SURE?; remember menu_row
    clr.b   files_menu
    move.b  #1, need_clear
.fmt_x:
    rts

files_name_addr:                          ; -> a1 = 8-byte name buffer for cur_row's slot, d0 = dir index (real) or -1 ((empty))
    movem.l d1-d2, -(sp)
    bsr     dir_count                        ; d0 = song count
    moveq   #0, d1
    move.b  cur_row, d1
    cmp.l   d0, d1
    bcc.s   .fna_empty                        ; cur_row >= count -> the (empty) slot
    move.l  d1, d0
    bsr     dir_nth                           ; list pos -> dir index
    tst.l   d0
    bmi.s   .fna_empty
    move.l  d0, d2
    bsr     dir_rd                            ; dir_ent <- entry (preserves regs)
    lea     dir_ent+6, a1                      ; -> the entry's 8-byte name
    move.l  d2, d0
    movem.l (sp)+, d1-d2
    rts
.fna_empty:
    lea     song_title, a1                    ; the (empty) slot edits the working song's name
    moveq   #-1, d0
    movem.l (sp)+, d1-d2
    rts

files_name_edit:                          ; d2 = d-pad bits: B+L/R move the name cursor, B+U/D cycle the char (the ring)
    btst    #2, d2                            ; Left -> cursor left
    beq.s   .fne_rt
    tst.b   files_namecol
    beq.s   .fne_red
    subq.b  #1, files_namecol
    bra.s   .fne_red
.fne_rt:
    btst    #3, d2                            ; Right -> cursor right (0..7)
    beq.s   .fne_ud
    cmpi.b  #7, files_namecol
    bhs.s   .fne_red
    addq.b  #1, files_namecol
    bra.s   .fne_red
.fne_ud:
    moveq   #1, d1                            ; Up -> next char in the ring
    btst    #0, d2
    bne.s   .fne_cyc
    moveq   #0, d1                            ; Down -> previous
    btst    #1, d2
    beq.s   .fne_x                            ; no L/R/U/D this frame
.fne_cyc:
    bsr     files_name_addr                   ; a1 = name buffer (d1 = dir preserved), d0 = index or -1
    move.l  d0, d4                            ; d4 = dir index (survives fname_step)
    bpl.s   .fne_haveidx                      ; real slot
    tst.b   new_named                         ; (empty) slot: first keystroke starts a fresh blank name
    bne.s   .fne_haveidx
    move.l  a1, -(sp)                          ; blank song_title (a1 = song_title here)
    moveq   #8-1, d0
.fne_blank:
    move.b  #' ', (a1)+
    dbra    d0, .fne_blank
    move.l  (sp)+, a1
    move.b  #1, new_named
.fne_haveidx:
    moveq   #0, d0
    move.b  files_namecol, d0
    adda.w  d0, a1
    move.l  a1, a2                            ; a2 = char ptr (survives fname_step)
    move.b  (a1), d3                          ; current char
    move.l  d1, d2                            ; d2 = direction for fname_step
    bsr     fname_step
    move.b  d3, (a2)                          ; write the cycled char back
    tst.l   d4
    bmi.s   .fne_red                          ; (empty) slot -> song_title edited in place, nothing to commit
    move.l  d4, d0
    bsr     dir_wr                            ; real slot -> commit the rename to SRAM
.fne_red:
    move.b  #1, need_clear
.fne_x:
    rts


copy_factory_bank:                        ; fm_factory (ROM) -> instrum (RAM): all NINSTR patches, 1:1
    lea     fm_factory, a1
    lea     instrum, a2
    move.w  #(NINSTR*INSTR_SIZE)-1, d0
.cfb:
    move.b  (a1)+, (a2)+
    dbra    d0, .cfb
    lea     instrum+i_pan, a2             ; force every loaded instrument's pan to centre (L+R)
    moveq   #NINSTR-1, d0
.cfp:
    move.b  #3, (a2)
    lea     INSTR_SIZE(a2), a2
    dbra    d0, .cfp
    rts

clear_song:                               ; blank project: phrases -> rests, chains + song empty ($FF)
    clr.b   new_named                       ; a fresh project: the (empty) slot reads "(EMPTY)" again
    clr.b   song_loop_active                ; NEW cannot retain a performance range from the old song
    lea     phrases, a2
    move.w  #NPHRASES*16-1, d0
.cz_p:
    move.b  #$FF, (a2)+
    move.b  #0, (a2)+
    move.b  #0, (a2)+
    move.b  #0, (a2)+
    dbra    d0, .cz_p
    lea     chains, a2
    move.w  #(NCHAINS*CHAIN_SIZE)-1, d0
.cz_c:
    move.b  #$FF, (a2)+
    dbra    d0, .cz_c
    lea     song, a2
    move.w  #(NSONGROWS*10)-1, d0
.cz_s:
    move.b  #$FF, (a2)+
    dbra    d0, .cz_s
    bsr     copy_factory_bank             ; NEW: dump the ROM factory library into instrument memory (1->1)
    bsr     sanitize_fm_ssg_pool          ; validate packed SSG and the formerly-reserved FM GROUP byte
    bsr     invalidate_patches              ; a new project replaced every definition behind the slot numbers
    lea     wave_factory, a1              ; NEW: seed the WAVE pool from the factory wave bank (GMDJWAV0)
    lea     wave_ram, a2
    move.w  #(16*32)-1, d0
.cz_w:
    move.b  (a1)+, (a2)+
    dbra    d0, .cz_w
    bsr     clear_lfo_bank                 ; NEW owns a fresh, silent software-LFO bank
    rts

Exception:
    bra.s   Exception

; ============================================================
; data
; ============================================================
str_title:  dc.b "GENMDDJ",0
str_hint_fmgroup: dc.b "GROUP: CHORD UNISON OCTAVE POWER",0
ver_str:    dc.b "V0.29",0                   ; app version (splash + ROM filename) -- bump +0.01 per release (V0.1, V0.11, V0.12, V0.14, V0.15, V0.16, ...; 0.13 skipped)
str_hdr_ph: dc.b "   NOTE IN CMD",0
str_hdr_ch: dc.b "   PHR TSP    ",0
str_hdr_sg: dc.b "   F1 F2 F3 F4 F5 F6 T1 T2 T3 NO",0
str_hdr_in: dc.b "              ",0
str_hdr_fm: dc.b "OP  ML DT TL RS AR D1 D2 RR SL AM SSG",0
str_scr_ph: dc.b "PHRASE",0
str_scr_ch: dc.b "CHAIN ",0
str_scr_sg: dc.b "SONG  ",0
str_scr_in: dc.b "INSTR ",0
str_scr_fm: dc.b "FM    ",0
str_scr_echo: dc.b "ECHO",0
str_e_mode: dc.b "MODE",0
str_e_tap1: dc.b "TAP1",0
str_e_tap2: dc.b "TAP2",0
str_e_rd1:  dc.b "RD1",0
str_e_rd2:  dc.b "RD2",0
str_e_ster: dc.b "STER",0
str_e_moff: dc.b "OFF  ",0
str_e_f2:   dc.b "F2   ",0
str_e_f2f3: dc.b "F2+F3",0
str_e_t2:   dc.b "T2   ",0
str_e_t2t3: dc.b "T2+T3",0
str_e_soff: dc.b "OFF",0
str_e_son:  dc.b "ON ",0
    even
emode_lbl:  dc.l str_e_moff, str_e_f2, str_e_f2f3, str_e_t2, str_e_t2t3
e_onoff_lbl: dc.l str_e_soff, str_e_son
str_scr_lfo: dc.b "FM LFO",0
str_scr_fi:  dc.b "FILES",0
str_scr_opt:  dc.b "OPTIONS",0
str_scr_proj: dc.b "PROJECT",0
str_scr_wave: dc.b "WAVFORM",0
str_scr_grv:  dc.b "GROOVE",0
str_scr_tb: dc.b "TABLE ",0
str_scr_help: dc.b "HELP  ",0
str_hdr_tb: dc.b "   V  TSP CMD",0
    even
table_scol: dc.b 4, 7, 11, 12             ; V(1) TSP(2) CMD-letter PRM(2) -> "A00" adjacent
op_names:   dc.b "OP1OP3OP2OP4"            ; rows in YM2612 register order (S1,S3,S2,S4)
fm_scol:    dc.b 5, 8, 11, 14, 17, 20, 23, 26, 29, 32, 35 ; 10 params + packed SSG
fm_disp:    dc.b 0, 1, 2, 3, 4, 6, 7, 8, 9, 5           ; display col -> storage param (AM shown last)
fm_pmax:    dc.b 15, 7, 127, 3, 31, 1, 31, 31, 15, 15   ; MUL DT TL RS AR AM D1 D2 RR SL (storage order)
fm_pstep:   dc.b 4, 4, 16, 1, 16, 1, 16, 4, 4, 4         ; B+U/D coarse step (<= range)
    even
ssg_hint_ptr: dc.l str_ssg_off, str_ssg_8, str_ssg_9, str_ssg_a, str_ssg_b, str_ssg_c, str_ssg_d, str_ssg_e, str_ssg_f
str_ssg_off: dc.b "SSG-EG OFF",0
str_ssg_8:   dc.b "SSG 8: LOOP; USE AR 1F",0
str_ssg_9:   dc.b "SSG 9: PLAY ONCE; USE AR 1F",0
str_ssg_a:   dc.b "SSG A: ZIGZAG LOOP; USE AR 1F",0
str_ssg_b:   dc.b "SSG B: ONCE THEN FULL; AR 1F",0
str_ssg_c:   dc.b "SSG C: INVERTED LOOP; AR 1F",0
str_ssg_d:   dc.b "SSG D: INVERTED THEN FULL; AR 1F",0
str_ssg_e:   dc.b "SSG E: INV ZIGZAG LOOP; AR 1F",0
str_ssg_f:   dc.b "SSG F: INVERTED ONCE; AR 1F",0
    even
str_inst:   dc.b "INST",0
str_wip:    dc.b "(WIP)",0
str_type:   dc.b "TYPE",0
str_kit:    dc.b "KIT",0
str_pads:   dc.b "PADS",0
    even
kit_rate_lbl: dc.l krn_1, krn_2, krn_4, krn_h   ; i_rate 0..3 = 1x/2x/4x/0.5x
krn_h:      dc.b ".5X",0
krn_1:      dc.b "1X ",0
krn_2:      dc.b "2X ",0
krn_4:      dc.b "4X ",0
kit_gain_lbl: dc.l kgn_f, kgn_8, kgn_4, kgn_2, kgn_1, kgn_0
kgn_f:      dc.b "F",0                     ; full, /2, /4, /8, /16, mute
kgn_8:      dc.b "8",0
kgn_4:      dc.b "4",0
kgn_2:      dc.b "2",0
kgn_1:      dc.b "1",0
kgn_0:      dc.b "0",0
    even
; OPTIONS / PROJECT page labels + enum tables (TSP/MODE reuse the FM/PSG strings)
str_o_ver:  dc.b "VER",0
str_o_vid:  dc.b "VIDEO",0
str_o_clock: dc.b "CLOCK",0
str_o_sync: dc.b "SYNC",0
str_o_midirx: dc.b "MIDI RX ",0
str_o_midilast: dc.b "LAST ",0
str_o_pal:  dc.b "COLOUR",0
str_o_clon: dc.b "CLONE",0
str_slim:   dc.b "SLIM ",0
str_deep:   dc.b "DEEP ",0
str_o_audit: dc.b "AUDITION",0
str_o_hints: dc.b "HINTS",0
str_aud_off: dc.b "OFF",0
str_aud_on:  dc.b "ON ",0
str_o_sram: dc.b "SRAM",0
str_sram_no: dc.b "NONE",0
str_sram_od: dc.b "K ODD",0
str_sram_li: dc.b "K LIN",0
str_o_songs: dc.b "SONGS",0
str_o_free:  dc.b "FREE",0
str_o_full:  dc.b "FULL",0
str_csum_bad: dc.b "CHECKSUM BAD",0
str_save_bad: dc.b "SAVE BAD",0
str_o_empty: dc.b "(EMPTY)",0
str_o_del:   dc.b "DELETE",0
str_o_clr:   dc.b "CLEAR",0
str_o_cancel: dc.b "CANCEL",0
str_purge_ph: dc.b "PURGE PHRASE",0
str_purge_ch: dc.b "PURGE CHAIN",0
str_freed:   dc.b "FREED ",0
str_p_tmpo: dc.b "TMPO",0
str_p_new:  dc.b "NEW",0
str_p_slot: dc.b "SLOT",0
str_p_lfo:  dc.b "LFO",0
str_p_slid: dc.b "SLID",0
str_p_skey: dc.b "KEY",0
str_p_styp: dc.b "SCALE",0
str_cued:   dc.b "CUED ",0
str_cont_in: dc.b " IN ",0
str_match_in: dc.b "MATCH IN ",0
str_p_save: dc.b "SAVE",0
str_p_load: dc.b "LOAD",0
str_saved:    dc.b "SAVED  ",0
str_unsaved:  dc.b "UNSAVED",0
str_sure:     dc.b "SURE? TAP AGAIN",0
str_cut_first: dc.b "CUT FIRST",0
str_no_room:   dc.b "NO ROOM",0
str_no_clip:   dc.b "NO CLIP",0
str_stop_first: dc.b "STOP FIRST",0
str_no_song_link: dc.b "NO SONG LINK",0
str_blank15:  dc.b "               ",0
str_go:     dc.b "GO",0
str_vid_n:  dc.b "NTSC",0
str_vid_p:  dc.b "PAL ",0
str_vid_a:  dc.b "AUTO",0
str_syn_o:  dc.b "OFF  ",0
str_syn_i:  dc.b "IN   ",0
str_syn_u:  dc.b "OUT  ",0
str_syn_p:  dc.b "PULSE",0
str_syn_m:  dc.b "MIDI TAKEOVER",0    ; note takeover, NOT a clock mode (field blanked before draw in render_opts)
str_syn_2:  dc.b "IN24 ",0
str_md_s:   dc.b "SONG",0
str_md_live: dc.b "LIVE",0
    even
vid_lbl:    dc.l str_vid_n, str_vid_p, str_vid_a
clon_lbl:   dc.l str_slim, str_deep
audit_lbl:  dc.l str_aud_off, str_aud_on
sync_lbl:   dc.l str_syn_o, str_syn_u, str_syn_p, str_syn_i, str_syn_m, str_syn_2   ; OFF=0 OUT=1 PULSE=2 IN=3 MIDI=4 IN24=5
pmode_lbl:  dc.l str_md_s, str_md_live
    even
str_voice:  dc.b "VOICE:",0
str_algo:   dc.b "ALGO",0
str_fb:     dc.b "FB",0
str_pan:    dc.b "PAN",0
str_ams:    dc.b "AMS",0
str_fms:    dc.b "FMS",0
str_psw:    dc.b "FSWP",0
str_hld:    dc.b "HLD",0
str_vol:    dc.b "VOL",0
str_lfo:    dc.b "LFO",0
str_global: dc.b "(GLOBAL)",0
str_atk:    dc.b "ATK",0
str_dcy:    dc.b "DCY",0
str_tsp:    dc.b "TSP",0
str_swp:    dc.b "SWP",0
str_vib:    dc.b "VIB",0
str_trm:    dc.b "TRM",0
str_tbl:    dc.b "TBL",0
str_grv:    dc.b "GRV",0
str_bpm:    dc.b "BPM",0
str_tbs:    dc.b "TBS",0
str_none:   dc.b "--",0
str_mode:   dc.b "MODE",0
str_rate:   dc.b "RATE",0
str_t_fm:   dc.b "FM",0
str_t_kit:  dc.b "KIT",0
str_t_wav:  dc.b "WAVE",0
str_t_ton:  dc.b "TONE",0
str_t_noi:  dc.b "NOISE",0
str_t_perc: dc.b "PERC",0
    ifne KIT_LESS
str_kit_unavailable: dc.b "KIT UNAVAILABLE",0
str_kit_preserved:   dc.b "DATA PRESERVED",0
    endc
str_random: dc.b "RANDOM  ",0               ; padded so a shorter value overwrites cleanly
str_period: dc.b "PERIODIC",0
str_r512:   dc.b "512     ",0
str_r1k:    dc.b "1K      ",0
str_r2k:    dc.b "2K      ",0
str_pitch:  dc.b "PITCHED ",0
str_clu:    dc.b "GROUP",0
str_crd1:   dc.b "RD1",0
str_crd2:   dc.b "RD2",0
str_cl_off: dc.b "OFF     ",0               ; padded 8 so a shorter value overwrites cleanly
str_cl_un1: dc.b "UNISON1 ",0
str_cl_un2: dc.b "UNISON2 ",0
str_cl_5th: dc.b "FIFTH   ",0
str_cl_pow: dc.b "POWER   ",0
str_cl_oc1: dc.b "OCTAVE1 ",0
str_cl_oc2: dc.b "OCTAVE2 ",0
str_cl_chd: dc.b "CHORD   ",0
str_fmg_uni: dc.b "UNISON  ",0
str_fmg_oct: dc.b "OCTAVE  ",0
    even
type_lbl:   dc.l str_t_fm, str_t_kit, str_t_wav, str_t_ton, str_t_noi, str_t_perc
mode_lbl:   dc.l str_random, str_period
rate_lbl:   dc.l str_r512, str_r1k, str_r2k, str_pitch
cluster_lbl: dc.l str_cl_off, str_cl_un1, str_cl_un2, str_cl_5th, str_cl_pow, str_cl_oc1, str_cl_oc2, str_cl_chd
fmgroup_lbl: dc.l str_cl_off, str_cl_chd, str_fmg_uni, str_fmg_oct, str_cl_pow
voice_lbl:  dc.l str_hld, str_vol, str_pan, str_tsp, str_tbl, str_tbs, str_algo, str_fb, str_ams, str_fms, str_psw  ; 11
voice_off:  dc.b i_hld, i_vol, i_pan, i_tsp, i_tbl, i_tbs, i_algo, i_fb, i_ams, i_fms, i_psweep
voice_max:  dc.b 15, 15, 3, 255, 31, 15, 7, 7, 3, 7, 255
voice_step: dc.b 4, 4, 1, 12, 16, 4, 4, 4, 1, 4, 16      ; HLD VOL PAN TSP TBL TBS | ALGO FB AMS FMS | SWEEP
voice_fmt:  dc.b 0, 0, 0, 1, 4, 0, 0, 0, 0, 0, 1         ; TSP=hex2 signed; TBL=4 (-- or hex2); SWEEP=hex2 (X=dep U/D, Y=rate L/R)
            even
nav_instr:  ; INSTR upper-half grid: [Up,Down,Left,Right] target cur_row, per voice cur_row 2-12
    dc.b 1,  3,  2,  12       ; cr2  HLD   (U=bank, R=GROUP)
    dc.b 2,  4,  3,  12       ; cr3  VOL   (R=SWEEP)
    dc.b 3,  6,  4,  5        ; cr4  PAN   (D=TBL skip TSP, R=TSP)
    dc.b 12, 6,  4,  5        ; cr5  TSP   (U=SWEEP, D=TBL, L=PAN)
    dc.b 4,  7,  6,  6        ; cr6  TBL   (U=PAN skip TSP)
    dc.b 6,  8,  7,  7        ; cr7  TBS
    dc.b 7,  9,  8,  8        ; cr8  ALGO
    dc.b 8,  10, 9,  9        ; cr9  FB
    dc.b 9,  11, 10, 10       ; cr10 AMS
    dc.b 10, 13, 11, 11       ; cr11 FMS   (D=OP grid skip SWEEP)
    dc.b 1,  5,  3,  12       ; cr12 FSWP/GROUP (special vertical navigation handled in move_cursor)
            even
    even
; PSG instrument field tables (TONE = first 10; NOISE = all 12)
psg_lbl:    dc.l str_vol, str_atk, str_hld, str_dcy, str_tsp, str_swp, str_vib, str_trm, str_tbl, str_tbs, str_mode, str_rate
psg_off:    dc.b ip_vol, ip_atk, ip_hld, ip_dcy, ip_tsp, ip_swp, ip_vib, ip_trm, i_tbl, i_tbs, ip_mode, ip_rate
psg_max:    dc.b 15, 15, 15, 15, 255, 255, 255, 255, 31, 15, 1, 3
psg_step:   dc.b 4, 4, 4, 4, 12, 16, 16, 16, 16, 4, 1, 1   ; TSP=12; SWP/VIB/TRM/TBL=16
psg_fmt:    dc.b 0, 0, 0, 0, 1, 1, 1, 1, 4, 0, 2, 3   ; 0 hex1, 1 hex2, 2 MODE, 3 RATE, 4 TBL(-- or hex2)
    even
; WAVE instrument field set (11 fields)
wave_lbl:   dc.l str_w_wave, str_vol, str_atk, str_hld, str_dcy, str_warp, str_drive, str_fold, str_crush, str_tbl, str_tbs
wave_off:   dc.b iw_wave, ip_vol, ip_atk, ip_hld, ip_dcy, iw_warp, iw_drive, iw_fold, iw_crush, i_tbl, i_tbs
wave_max:   dc.b 15, 15, 15, 15, 15, 15, 15, 15, 15, 31, 15
wave_step:  dc.b 1, 4, 4, 4, 4, 1, 1, 1, 1, 16, 4
wave_fmt:   dc.b 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0    ; all hex1 except TBL (hex2)
    even
; WAVE instrument grid: 8 rows, up to 3 columns each ($FF = empty cell). All cells are 0-15.
wgrid_srow: dc.b 6, 7, 9, 10, 11, 12, 13, 14         ; screen row per grid row (gap at 8 = header; blank 5)
wgrid_cc:   dc.b 1, 3, 3, 3, 3, 3, 3, 3             ; columns per row (for cursor clamping)
    even
wgrid_lbl:  dc.l str_w_wave, str_env, str_vol, str_warp, str_fold, str_drive, str_crush, str_w_pitch
wgrid_off:  dc.b iw_wave, $FF, $FF                  ; WAVE: base wave #
    dc.b ip_atk,  ip_hld,  ip_dcy                   ; ENV:  AHD attack / hold / decay
    dc.b ip_vol,  iwl_vr,  iwl_vd                   ; VOLUME: peak / tremolo rate / depth
    dc.b iw_warp, iwl_wr,  iwl_wd                   ; WARP:  offset / rate / depth
    dc.b iw_fold, iwl_fr,  iwl_fd                   ; FOLD
    dc.b iw_drive,iwl_dr,  iwl_dd                   ; DRIVE
    dc.b iw_crush,iwl_cr,  iwl_cd                   ; CRUSH
    dc.b iw_pitch,iwl_pr,  iwl_pd                   ; PITCH: detune / vibrato rate / depth
    even
str_env:    dc.b "ENV",0
str_w_pitch: dc.b "PITCH",0
str_grid_hdr: dc.b "OFF RAT DEP",0
    even
str_warp:   dc.b "WARP",0
str_drive:  dc.b "DRIVE",0
str_fold:   dc.b "FOLD",0
str_crush:  dc.b "CRUSH",0
    even
NVOICE     equ 11                           ; HLD VOL PAN TSP TBL TBS + ALGO FB AMS FMS + SWEEP (pitch sweep)
type_names: dc.b "FMKTWVTNNS"               ; 2 chars per type: FM KIT WAVE TONE NOISE
map_letters: dc.b "SCPIT"                   ; map order: SONG CHAIN PHRASE INSTR TABLE
str_play:   dc.b "PLAY",0
str_stop:   dc.b "STOP",0
str_wait:   dc.b "WAIT",0
hexd:       dc.b "0123456789ABCDEF"
note_names: dc.b "C-C#D-D#E-F-F#G-G#A-A#B-"
field_scol: dc.b 4, 9, 12, 13
field_boff: dc.b 0, 1, 2, 3
chain_scol: dc.b 4, 8
song_scol:  dc.b 4, 7, 10, 13, 16, 19, 22, 25, 28, 31
track_names: dc.b "F1F2F3F4F5F6T1T2T3NO"      ; 2 chars per channel
ch_config:                                      ; type, p1, p2, p3 per channel
    dc.b 1, 0, 0, 0          ; F1 = FM YM ch0
    dc.b 1, 0, 1, 1          ; F2 = FM YM ch1
    dc.b 1, 0, 2, 2          ; F3 = FM YM ch2
    dc.b 1, 1, 0, 4          ; F4 = FM YM ch3
    dc.b 1, 1, 1, 5          ; F5 = FM YM ch4
    dc.b 1, 1, 2, 6          ; F6 = FM YM ch5
    dc.b 0, $80, $90, 0      ; T1 = square PSG ch0
    dc.b 0, $A0, $B0, 0      ; T2 = square PSG ch1
    dc.b 0, $C0, $D0, 0      ; T3 = square PSG ch2
    dc.b 2, $E0, $F0, 0      ; NO = noise PSG ch3
scr_order:  dc.b SCR_SONG, SCR_CHAIN, SCR_PHRASE, SCR_INSTR, SCR_TABLE  ; map pos -> screen id
scr_pos:    dc.b 2, 1, 0, 3, $FF, 4         ; screen id -> map pos ($FF = off the row, FM)
; 2D map grid (3 rows x 5 cols): vrow*5 + hcol -> screen id ($FF = empty cell)
scr_grid:   dc.b SCR_OPTS, SCR_PROJ,   $FF, SCR_WAVE, SCR_HELP ; row 0 (above): HELP above TABLE
            dc.b SCR_SONG, SCR_CHAIN,  SCR_PHRASE, SCR_INSTR, SCR_TABLE  ; row 1 (main)
            dc.b SCR_FILES, SCR_GROOVE, $FF, SCR_LFO,  SCR_ECHO ; row 2 (below): FILES under SONG, LFO under INSTR, ECHO under TABLE
scr_vrow:   dc.b 1,1,1,1,1,1,2,0,0,0,2,2,2,0 ; screen id -> grid row (..LFO FILES HELP)
scr_hcol:   dc.b 2,1,0,3,3,4,4,0,1,3,1,3,0,4 ; screen id -> grid col (FILES=0, HELP=4)
scr_letter: dc.b "PCSIFTEOPWGLFH"           ; screen id -> map-cross letter (F=FILES, H=HELP)
    even
scr_tabs:                                   ; {header, name} per screen, indexed by SCR_*
    dc.l str_hdr_ph, str_scr_ph             ; 0  PHRASE
    dc.l str_hdr_ch, str_scr_ch             ; 1  CHAIN
    dc.l str_hdr_sg, str_scr_sg             ; 2  SONG
    dc.l str_hdr_in, str_scr_in             ; 3  INSTR
    dc.l str_hdr_in, str_scr_fm             ; 4  FM (vestigial)
    dc.l str_hdr_tb, str_scr_tb             ; 5  TABLE
    dc.l str_hdr_in, str_scr_echo           ; 6  ECHO
    dc.l str_hdr_in, str_scr_opt            ; 7  OPTIONS
    dc.l str_hdr_in, str_scr_proj           ; 8  PROJECT
    dc.l str_hdr_in, str_scr_wave           ; 9  WAVEFORM
    dc.l str_hdr_in, str_scr_grv            ; 10 GROOVE
    dc.l str_hdr_in, str_scr_lfo            ; 11 LFO
    dc.l str_hdr_in, str_scr_fi             ; 12 FILES
    dc.l str_hdr_in, str_scr_help           ; 13 HELP

tri_tile:                                   ; right-pointing playhead (tile $1F)
    dc.l $00000000
    dc.l $01000000
    dc.l $01100000
    dc.l $01110000
    dc.l $01110000
    dc.l $01100000
    dc.l $01000000
    dc.l $00000000


; M6-A FM test: a minimal patch on YM channel 1 + key-on.
; triples: part(0=ch1-3), reg, value. algorithm 7 (all ops are carriers),
; op1 loud, ops 2-4 muted -> a single sine-ish FM voice.
; default FM voice (instrument 0): algo 7 (all carriers), op1 loud, op2-4 muted
default_fm:                        ; YM2612 grand-piano test patch (Sega manual)
    dc.b 0, 2, 6, 3, 0,0,15,15     ; type, algo=2, fb=6, pan(L+R), ams, fms, HLD=hold, VOL=full
    dc.b 1, 7, 35, 1,31,0,5,2,1,1  ; slot0 S1: MUL DT TL RS AR AM D1 D2 RR SL ($30=71..$80=11)
    dc.b 13,0, 45, 2,25,0,5,2,1,1  ; slot1 S3 ($34=0D..$84=11)
    dc.b 3, 3, 38, 1,31,0,5,2,1,1  ; slot2 S2 ($38=33..$88=11)
    dc.b 1, 0, 0,  2,20,0,7,2,6,10 ; slot3 S4 carrier ($3C=01..$8C=A6)
    dc.b $FF, 1                    ; i_tbl(none) i_tbs (offsets 48/49)
    dcb.b 14, 0                    ; offsets 50-63 reserved
    even

default_tone:                      ; a basic TONE (PSG square) instrument
    dc.b 3                          ; i_type = TONE
    dc.b 0,0,0,0,0,0,0              ; offsets 1-7 (FM voice bytes, unused by PSG)
    dc.b $F, 0, $F, 3              ; ip_vol ip_atk ip_hld ip_dcy (full, instant atk, sustain, decay on release)
    dc.b 0, 0, 0, 0                ; ip_tsp ip_swp ip_vib ip_trm
    dc.b 0, 0, 1, 0                ; (offsets 16/17 unused) ip_mode(periodic) ip_rate
    dcb.b 28, 0                    ; offsets 20-47 unused
    dc.b $FF, 1                    ; i_tbl(none) i_tbs (offsets 48/49)
    dcb.b 14, 0                    ; offsets 50-63 reserved
    even

fm_marker:  dc.b "GMINSTR0"        ; factory FM bank locator for the browser patcher
            even
fm_factory:  incbin "build/fm_factory.bin"   ; 32 x 64 factory patches, baked from instrument-patches/ (makeinstruments.py)
            even

; carrier slots per algorithm (bit d6 set = record slot d6 is a carrier, in S1,S3,S2,S4
; register order). VOL attenuates only carriers so it scales output without retiming/timbre.
carrier_mask:
    dc.b $08,$08,$08,$08,$0C,$0E,$0E,$0F
    even

; --- SCALE quantize (PROJECT SCALE) : per type, a 12-entry table mapping pitch class 0-11 to
;     the nearest in-scale note rounding DOWN, root-relative. CHROMATIC = identity passthrough.
;     scale_snap indexes scale_ptr[type] then [rel]. Names/keys drive the PROJECT fields. ---
NSCALE     equ 14
sc_chrom:  dc.b 0,1,2,3,4,5,6,7,8,9,10,11
sc_major:  dc.b 0,0,2,2,4,5,5,7,7,9,9,11
sc_minor:  dc.b 0,0,2,3,3,5,5,7,8,8,10,10
sc_dorian: dc.b 0,0,2,3,3,5,5,7,7,9,10,10
sc_phryg:  dc.b 0,1,1,3,3,5,5,7,8,8,10,10
sc_lydian: dc.b 0,0,2,2,4,4,6,7,7,9,9,11
sc_mixo:   dc.b 0,0,2,2,4,5,5,7,7,9,10,10
sc_locr:   dc.b 0,1,1,3,3,5,6,6,8,8,10,10
sc_hmin:   dc.b 0,0,2,3,3,5,5,7,8,8,8,11
sc_mmin:   dc.b 0,0,2,3,3,5,5,7,7,9,9,11
sc_pmaj:   dc.b 0,0,2,2,4,4,4,7,7,9,9,9
sc_pmin:   dc.b 0,0,0,3,3,5,5,7,7,7,10,10
sc_blues:  dc.b 0,0,0,3,3,5,6,7,7,7,10,10
sc_whole:  dc.b 0,0,2,2,4,4,6,6,8,8,10,10
    even
scale_ptr:                                 ; nibble-indexed (16 entries); 14-15 fall back to CHROMATIC
    dc.l sc_chrom, sc_major, sc_minor, sc_dorian, sc_phryg, sc_lydian, sc_mixo, sc_locr
    dc.l sc_hmin, sc_mmin, sc_pmaj, sc_pmin, sc_blues, sc_whole, sc_chrom, sc_chrom
scale_names:                               ; SCALE TYPE labels (5 chars each, nibble-indexed)
    dc.l scn0, scn1, scn2, scn3, scn4, scn5, scn6, scn7
    dc.l scn8, scn9, scn10, scn11, scn12, scn13, scn14, scn14
scn0:  dc.b "CHROM",0
scn1:  dc.b "MAJOR",0
scn2:  dc.b "MINOR",0
scn3:  dc.b "DORIA",0
scn4:  dc.b "PHRYG",0
scn5:  dc.b "LYDIA",0
scn6:  dc.b "MIXO ",0
scn7:  dc.b "LOCRI",0
scn8:  dc.b "HARM ",0
scn9:  dc.b "MELO ",0
scn10: dc.b "P.MAJ",0
scn11: dc.b "P.MIN",0
scn12: dc.b "BLUES",0
scn13: dc.b "WHOLE",0
scn14: dc.b "-----",0
    even
key_names: dc.b "C C#D D#E F F#G G#A A#B "  ; SCALE KEY: 2 chars per pitch class (indexed by key*2)
    even

; macro tables: NTABLE tables x TBL_ROWS rows x TROW bytes (vol, arp, cmd, prm).
; vol $FF = "no change". Table 0 is a demo major arpeggio; the rest are empty.
psg_tables:
    dc.b $FF,0,0,0,  $FF,4,0,0,  $FF,7,0,0,  $FF,0,0,0
    dc.b $FF,4,0,0,  $FF,7,0,0,  $FF,0,0,0,  $FF,4,0,0
    dc.b $FF,7,0,0,  $FF,0,0,0,  $FF,4,0,0,  $FF,7,0,0
    dc.b $FF,0,0,0,  $FF,4,0,0,  $FF,7,0,0,  $FF,0,0,0
    rept (NTABLE-1)*TBL_ROWS       ; tables 1-31: empty rows (no change)
    dc.b $FF, 0, 0, 0
    endr
    even

; YM2612 F-numbers for one octave (C..B); block = note/12 selects the octave
fm_fnum:
    dc.w 644, 682, 723, 766, 811, 859, 910, 965, 1022, 1083, 1147, 1215
fm_fnum_pal:                              ; NTSC fnums * (NTSC ym clock / PAL ym clock) = *1.009205 (PAL clock is lower)
    dc.w 650, 688, 730, 773, 818, 867, 918, 974, 1031, 1093, 1158, 1226
    even
semi_ratio:                               ; GROUP CHORD: period * 2^(-n/12) in 8.8 fixed (n = semitones up, 1..15)
    dc.w 256, 242, 228, 215, 203, 192, 181, 171, 161, 152, 144, 136, 128, 121, 114, 108
    even

vdp_regs:
    dc.b $04, $74, $30, $3C, $07, $6C, $00, $00
    dc.b $00, $00, $00, $00, $81, $34, $00, $02
    dc.b $01, $00, $00, $FF, $FF, $00, $00, $80
vdp_regs_end:
    even

notetable:
    incbin "build/notes.bin"             ; 96 periods + 96 wave increments + 16x256 DRIVE
drivetab equ notetable+384               ; WAVE DRIVE table: drivetab + DRIVE*256 + sample
    even
z80_blob:
    incbin "build/driver.z80.bin"
z80_blob_end:
    even
    include "build/gitver.i"             ; git_hash_str (build stamp)
    include "build/help.i"               ; help_pages / help_pN -- HELP screen, from help.txt (makehelp.py)
    include "build/instr_hints.i"        ; hint_type_ptr / hint_op -- INSTR field hints, from instr_hints.txt
    include "build/cmd_hints.i"          ; cmd_hint -- PHRASE/TABLE command hints, from cmd_hints.txt
    even
splash_tiles:
    incbin "build/splash_tiles.bin"
splash_map:
    incbin "build/splash_map.bin"
    even
algo_tiles:
    incbin "build/algo_tiles.bin"
algo_maps:
    incbin "build/algo_maps.bin"
    even
    dc.b    "GMDJFON0"              ; locator for the browser font ROM-patcher (PALETTE.md §7)
font_data:
    incbin "build/font.bin"
font_end:
    even
cmd_symbol_tiles:
    incbin "build/cmd_symbols.bin"       ; alpha,beta,gamma,delta,epsilon,zeta,theta; normal then inverse
cmd_symbol_tiles_end:
    even
    dc.b    "GMDJWAV0"              ; locator for the browser wave ROM-patcher (factory WAVE bank)
wave_factory:
    incbin "build/wave_bank.bin"   ; 16 default waves x 32 steps; clear_song seeds wave_ram from here (makewaves.py)
    even

; WAVE-screen tiles (MD 4bpp, colour 1) -> loaded at tile $E0. Lines sit near the inner
; edges with a 1px gap to the canvas content (1px interior padding on the box border).
wave_tiles:
    dc.l 0,0,0,0,0,0,0,$11111111                 ; $E0 centre line  (pixel row 7, the very bottom)
    dc.l 0,0,0,0,0,0,$11111111,0                  ; $E1 top edge     (pixel row 6)
    dc.l 0,$11111111,0,0,0,0,0,0                   ; $E2 bottom edge  (pixel row 1)
    dc.l $10,$10,$10,$10,$10,$10,$10,$10           ; $E3 left edge    (pixel col 6)
    dc.l $01000000,$01000000,$01000000,$01000000,$01000000,$01000000,$01000000,$01000000 ; $E4 right edge (col 1)
    dc.l 0,0,0,0,0,0,$11,$10                       ; $E5 top-left corner
    dc.l 0,0,0,0,0,0,$11000000,$01000000           ; $E6 top-right corner
    dc.l $10,$11,0,0,0,0,0,0                        ; $E7 bottom-left corner
    dc.l $01000000,$11000000,0,0,0,0,0,0           ; $E8 bottom-right corner

; AMP live bar: 8 height tiles ($E9..$F0), a 4px-wide column filling from the bottom (1..8px)
bar_tiles:
    dc.l 0,0,0,0,0,0,0,$00111100
    dc.l 0,0,0,0,0,0,$00111100,$00111100
    dc.l 0,0,0,0,0,$00111100,$00111100,$00111100
    dc.l 0,0,0,0,$00111100,$00111100,$00111100,$00111100
    dc.l 0,0,0,$00111100,$00111100,$00111100,$00111100,$00111100
    dc.l 0,0,$00111100,$00111100,$00111100,$00111100,$00111100,$00111100
    dc.l 0,$00111100,$00111100,$00111100,$00111100,$00111100,$00111100,$00111100
    dc.l $00111100,$00111100,$00111100,$00111100,$00111100,$00111100,$00111100,$00111100

    ifeq KIT_LESS
silence_sample:
    dc.b $80,$80                           ; muted KIT trigger: centred DAC sample, no click
sample_pool:                              ; kit directory (16x16) + shifted PCM pools (makesamples.py)
    incbin "build/samples.bin"
    even
    endc

    dcb.b ROM_SIZE-*, $FF                  ; pad to the full ROM (errors if pool overflows it)
ROM_END:
