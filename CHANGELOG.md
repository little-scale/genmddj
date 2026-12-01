# Changelog

All notable changes to genmddj. Versions increment by **0.01**.

## v0.29 — 2026-12-01

### Added
- Experimental **`γxx`** CSM command in PHRASE and TABLE for PERC on F3. Nonzero
  values clock the YM2612's hardware retriggers; `γ00` returns to ordinary PERC.
  CSM follows F3's note gate and mixer state, and yields Timer A to KIT/WAVE
  without changing DAC playback cadence. The other four Greek glyphs remain reserved.

### Fixed
- Extended YM commands no longer replace the PHRASE row index while checking the
  instrument, so a command on a rest cannot accidentally replay another row's note.
- Alpha, Beta and Gamma on command-only PHRASE rows now check the channel's
  current instrument instead of the hidden IN value. This fixes Beta being
  silently ignored when a valid FM patch is playing but slot 00 is not FM.

## v0.28 — 2026-11-19

### Added
- **Start from CHAIN** now auditions every chain referenced by the originating SONG row, beginning
  at the cursor's chain-step phase and looping each populated chain independently. Shorter chains
  phase by modulo length, empty tracks stay silent, and C+B retains its distinct selected-track
  solo. A manually flipped chain that no longer matches its retained SONG cell refuses the
  ambiguous launch with `NO SONG LINK` instead of starting unrelated material.
- A dedicated seven-glyph extended command bank: alpha, beta, gamma, delta, epsilon, zeta and
  theta. Alpha and beta are currently selectable after `Z`; the remaining five glyphs are
  reserved for future commands and are not accepted in song data.
- PHRASE and TABLE commands **`αxx`** and **`βxx`** provide guarded access to the YM2612's global test
  registers `$21` and `$2C` from genuine FM/PERC instruments. Alpha is masked to `$38`
  (phase hold, output-MSB distortion and envelope hold); beta is masked to `$28` (DAC ninth bit
  and experimental DAC routing). Transport start, Stop and song load restore any test register
  that was actually activated, while ordinary playback never writes either undocumented register.
  In a TABLE, the command is validated against the owning FM/PERC channel's current instrument
  before the global register write is queued.

## v0.27 — 2026-11-08

### Added
- On the SONG screen, an active block selection is now also a transient performance loop:
  release A after selecting the rectangle, then press **Start**. Playback starts at the selected
  top row, enables only the selected track columns, skips empty cells inside each independently
  timed track, and wraps at the selected bottom row. The same bounds work in SONG and LIVE modes,
  remain visibly selected during playback, and are released on Stop without changing song data.

## v0.26 — 2026-11-06

### Added
- A second, explicitly named **KITLESS** build flow. Every ordinary `make` now writes both the
  normal ROM and `build/genmddj-kitless.bin`; `make kitless` can rebuild only the latter. The
  KITLESS output is a 128 KB ROM instead of the normal 2 MB image. It keeps the full
  tracker, save layout, FM/PSG/PERC/WAVE synthesis and tools-compatible data structures, but does
  not build or embed the PCM sample pool and skips KIT in the instrument type cycle. KIT records
  encountered in a full-ROM save remain unmodified and safely silent, with `KIT UNAVAILABLE`
  shown in the editor, so the save can return to the full ROM without losing those instruments.
- Six-button pads now provide a transient per-track performance mixer without displacing any
  three-button gesture: **X** toggles the selected track's mute, **Y** toggles its membership
  in a multi-track solo set, and **Z** clears all mutes and solos. Muted tracks keep sequencing
  so FM/PSG/WAVE voices return in time; one-shot KIT samples resume on their next hit. SONG
  headers identify explicit mutes and solos with `M` / `S`. The mixer is not written to SRAM,
  while the existing **C+B** context-play behaviour remains unchanged.

### Changed
- HELP no longer has a global long-hold shortcut, so lingering on the heavily used A modifier
  cannot unexpectedly change screens. HELP remains available above TABLE in the screen map:
  `C+Up` enters it and `C+Down` returns to TABLE. The obsolete boot prompt was removed.

### Fixed
- **PERC now reliably enables YM2612 Channel 3 special mode without requiring KIT/WAVE DAC
  activity.** The Z80 explicitly applies `$27` mode transitions before draining the matching
  frequency/key writes, while keeping Timer-A reset writes confined to real DAC overflows so no
  sample cadence is lost. Returning F3 to an ordinary FM instrument also restores normal mode.
  Warm retriggers, carrier/modulator level commands, pan/chip-LFO commands and non-pitch software
  LFO parameters now consistently read PERC's referenced **BASE** patch; frequency refreshes no
  longer overwrite those live controls. PITCHED PERC also ignores the unrelated PSG transpose
  byte that shares its union record.
- **PERC operator pitch routing** now matches the YM2612 CH3-special *audible slot* layout:
  `OP1=A9/AD`, `OP3=A8/AC`, `OP2=AA/AE`, and `OP4=A2/A6`. The editor/storage rows remain
  `OP1, OP3, OP2, OP4`, while selective PITCH-mode key masks translate that order into register
  `$28`'s logical `OP1, OP2, OP3, OP4` bits. The software-TUNE-LFO path is also channel-aware,
  so targeting F3 can no longer overwrite OP4's independent frequency with the phrase note.
- **C+B editor audition in LIVE mode** now works from CHAIN, PHRASE and INSTR. These screens
  immediately replace a running LIVE set with the established isolated chain/phrase audition,
  bypassing LIVE's unlaunched-track gate; a second C+B stops it. SONG keeps its distinct
  quantized per-track clip-launch behaviour.
- FM GROUP cold starts no longer let the three-patch YM2612 write burst overwrite editor
  state. The 68K-side YM staging stream now has a dedicated bounded RAM region, so combinations
  such as `GROUP=CHORD`, `TBL=00`, `TBS=1` keep the selected table at `00` instead of corrupting
  it to the YM key-on register number `28`. Invalid transient table selectors are also repaired
  before any table-memory access.

## v0.25 — 2026-10-21

### Added
- The FILES header now shows the currently loaded song name, so the working song remains
  identifiable while browsing or preparing a live LOAD.
- FM instruments now have an **OFF / CHORD / UNISON / OCTAVE / POWER GROUP** field stored in the
  formerly reserved final byte of their existing 64-byte record. On F1-F4, CHORD uses `Cxy`
  to play the same patch on the next two physical FM channels at +x / +y semitones; a zero
  nibble leaves that follower silent and `C00` releases both. UNISON spreads those followers
  by −2 / +2 raw F-number units, OCTAVE places them one octave above and below, and POWER
  adds a perfect fifth and octave (+7 / +12); ordinary `Cxy` arpeggios move the whole fixed
  stack together. Explicit notes on a follower take that
  channel back until the next grouped root note, matching the established PSG GROUP ownership
  model. F5/F6 cannot lead a three-voice group.
  The editor presents GROUP directly above FSWP, with matching vertical cursor navigation and
  mutually exclusive selection highlighting.
- Phrase/TABLE command **`Bxy`** now provides a type-safe, per-note FSWP override for FM and
  PERC instruments, using the same packed depth/rate format as the instrument field. `B00`
  disables the sweep for that note, a later note without `B` restores the stored setting, and
  rest/TABLE commands can restart a sounding sweep. WAVE instruments retain their established
  `B` wave-bank command; incompatible instrument/channel combinations ignore it.

### Changed
- The bounded FM patch scheduler now admits three complete cold patches per tick, allowing an FM
  GROUP root and both followers to start together while remaining within the Z80 mailbox's measured
  per-frame drain budget. Denser unrelated cold-note rows continue to serialize after that limit.
- The FM operator-grid column heading is now **SSG** instead of **SG**, using the available
  right-edge space to make its SSG-EG purpose clearer.
- CONT song loads now always enter **LIVE** mode and carry only the source tracks marked with
  `*`. The target song's tracks remain stopped until they are launched by the performer; launching
  a populated target clip replaces that track's bridge at its next phrase boundary, while an empty
  target cell leaves the old phrase playing until an explicit stop is requested.
- CONT's performance-only **SLID** setting now defaults to four bars. It moves from the source
  groove tempo toward the target groove tempo once per bar; `0` changes immediately, and the glide
  is disabled while genmddj is following an external clock.
- The FM and PERC sweep field is now labelled **FSWP** (F-number sweep) in the instrument
  editor, distinguishing it from the PSG instrument's separate `SWP` control.
- FM and PERC **FSWP** now slides the YM2612's raw F-number smoothly instead of stepping
  through semitones. Any non-zero FSWP uses the played note only to select an octave and
  returns to that octave's C F-number, giving kick instruments a repeatable landing pitch;
  `00` retains normal pitched-note behaviour. The packed `XY` control and envelope duration
  remain compatible: `X` sets depth in 64-F-number steps and `Y` sets the return rate in
  16-F-number steps per video frame. PERC keeps each CH3 operator's octave while applying
  the same C-relative contour to all four.

### Fixed
- CONT now validates a target save before disturbing the playing song. A corrupt or malformed
  target leaves the source song and any active handover intact.
- Carried CONT phrases preserve every distinct instrument they reference, including the currently
  sounding patch and PERC base-patch dependencies. Temporary patches use only target-bank slots
  that are not referenced by the target song, and the displaced target patches are restored when
  the last bridge ends or transport stops. If no safe slots are available, or the source patch is
  WAVE-based, that bridge is declined instead of overwriting target data.
- CONT overlap now keeps the source song's software-LFO state, YM global LFO, transpose and scale
  active for carried voices, suspends target echo during the overlap, and restores the target song's
  global state when the final bridge retires.
- LIVE launches clear stale CHAIN/PHRASE solo state, advance through complete 16-step chains, and
  continue down each track's contiguous SONG block. Same-row target launches can replace a bridge,
  and loading an empty target cell no longer stops it accidentally.
- FM and PERC FSWP now emits its final zero-offset frequency update, so fast sweeps return
  to the intended note instead of stopping on their last non-zero offset.

### Tools
- The browser instrument patcher can view and edit the new FM GROUP field. Native `.gmi` data
  preserves it, while TFI/VGI imports and type changes initialize it safely.

## v0.24 — 2026-10-10

### Added
- FM instruments now expose the YM2612's per-operator **SSG-EG** envelopes as a new `SG`
  column: `--` disables it and `8`–`F` select the eight hardware shapes. Context hints name
  each shape, the envelope labels show `OPn:X` when active, and the HELP screen includes a
  compact reference. The setting is saved losslessly in the existing 64-byte instrument
  record, with old songs and patches loading SSG-EG off.
- The phrase/TABLE `S` command is now safely overloaded by instrument type. On a genuine FM
  instrument, `Sxy` applies shape `y` (`0` or `8`–`F`) to the logical OP1–OP4 mask `x` for
  that channel, restoring the instrument on the next ordinary note; on KIT it retains its
  existing sample-rate meaning, and incompatible instrument/channel combinations ignore it.
- The software FM-LFO screen now offers **CHAIN** sync alongside NOTE, PHRASE and FREE.
  CHAIN restarts the LFO whenever its target track enters chain step 0, including initial
  playback, SONG chain changes and chain loops, without resetting between phrases.

### Fixed
- Leaving HELP now clears its `N/M` page counter instead of leaving it visible beneath the
  title of the destination screen.

## v0.23 — 2026-10-07

### Fixed
- Normal SONG and CHAIN phrase wraps now advance the shared play-count used by the deterministic
  `I` note gate and `J` transpose commands. Repeat masks such as `I55` and `IAA` therefore alternate
  correctly outside PHRASE solo; private CONT bridge loops remain excluded from pooled phrase counts.
- The 16-entry software FM-LFO bank is now stored and restored per song instead of leaking between
  songs as session state. Existing saves remain compatible and load with an empty LFO bank; transient
  phase/meters restart on LOAD or NEW, LFO-only edits participate in the UNSAVED check, and imported
  configuration bytes are range-checked before use.

## v0.22 — 2026-09-27

### Changed
- **TONE GROUP ownership is now per slave voice.** A grouped T1 note claims T2/T3, while an
  explicit note on T2 or T3 takes only that channel back for independent playback; on a shared
  row the slave note wins. A later grouped T1 note reclaims both, a T1 `GROUP=OFF` note releases
  both, and `C00` now clears and releases the CHORD voices. Ownership remains stable through
  rests and envelope decay so masked material cannot appear unexpectedly mid-phrase.

### Tools
- The browser palette patcher can now import a complete eight-palette `.gmpalset`, complementing
  its existing Export All function. Imports are validated in full before any palette is changed.

### Docs
- Documented the hardware-tested sync connection between SMSGGDJ on a SEGA Game Gear and
  GENMDDJ on a SEGA Nomad using the Chipbridge GG sync-link-port PCB.

## v0.21 — 2026-08-22

### Added
- **Experimental SONG structural editing.** Hold **A + Start** to close an already-empty
  current cell or block selection, shifting only the affected tracks upward across the complete
  240-row SONG. Hold **C + Start** to insert a SONG clipboard block at the cursor channel, shifting
  its destination track columns downward. A copied empty SONG block can therefore insert blank
  space, including a complete row when all ten tracks are copied. Insertions are transactional:
  **`NO ROOM`** refuses any operation that would discard populated tail cells or exceed SONG
  bounds; **`NO CLIP`** rejects a missing or non-SONG clipboard; and gap closing reports
  **`CUT FIRST`** rather than deleting populated cells. Ordinary cut and **C,C** overwrite-paste
  remain unchanged. Structural edits are stopped-only, run atomically outside the video interrupt,
  and report **`STOP FIRST`** during playback. The feature remains labelled experimental so its
  interaction can be revised after longer use.

## v0.20 — 2026-08-20

### Fixed
- KIT/DAC instruments now restart their sample on every `R` retrigger tick instead of routing the
  event into the silent FM key-on path. Retrigger decay selects progressively quieter pre-shifted
  sample pools, preserving deterministic DAC feed timing and the instrument's RATE setting.
- Pressing **Start** from SONG view now begins on the exact visible cursor row (including pages
  `01`–`0E`) and loops that row's contiguous block. With external sync selected, ordinary **Start**
  or **C+B** automatically arms WAIT at that row; Start from other editor screens retains the
  full-song row-`00` behaviour. The redundant special **B+Start** gesture has been removed, and
  Start is handled atomically so transport-reset scratch values cannot immediately stop it again.
- SONG edits, inserts, cuts, copies, pastes and drill-down now address the visible absolute row
  on pages `01`–`0E` instead of silently reading or overwriting the corresponding page-`00` row.
  Multi-row pastes stop at the end of SONG, PHRASE and CHAIN storage, and SONG block selections
  remain page-local so their anchor cannot change meaning while the selection is active.

## v0.19 — 2026-08-14

### Added
- **Experimental GENMDDJ Player prototype.** A preliminary native offline player/renderer
  loads an extracted `.gmdj` into the real ROM engine through Genesis Plus GX and writes
  16-bit stereo WAV output. It can also render ten hardware-voice stems for DAW mixing.
  This is an early experiment rather than a finished end-user player.

### Changed
- The browser palette patcher now loads palettes directly from a ROM, exports a re-checksummed
  patched ROM, imports/exports individual palettes, and supports palette/colour copy, paste,
  reordering and direct hexadecimal editing.
- MIDI sync/takeover documentation now points to the shared **Chipbridge** hardware and
  Pico-family firmware project.
- Paste is now a **clean C double-tap**, leaving **B double-tap** exclusively for minting and
  cloning SONG/CHAIN references. C chords, navigation and block cancellation do not count.
- New chain/phrase allocation searches upward cyclically from the current reference and protects
  empty records that are still referenced.
- Every FILES action (**SAVE, LOAD, CLEAR, PURGE PHRASE, PURGE CHAIN**) now requires two taps;
  the first displays **`SURE?`**. Purge labels are expanded in full. The first menu opening after
  boot selects **CANCEL**, then later openings remember the last action for that powered session.
- Cutting a single note, instrument, command/parameter, phrase or chain now primes that value
  for the next B-tap insert, making cut-then-insert a direct move workflow.

### Fixed
- Editing chain and phrase references now uses unsigned bounds, so valid phrase values `$80`–`$BF`
  no longer collapse to zero while incrementing or decrementing.
- FILES confirmation text now disappears as soon as its action is cancelled or its confirmation
  window expires, matching the underlying two-tap safety state. Its status line is separated from
  the action list by a blank row.
- Simultaneous FM notes now prepare their patches and frequencies before adjacent key-on writes,
  preventing F2 from starting one video frame after F1 on a two-voice cold trigger. Ordinary
  transport restarts retain valid per-channel patch shadows instead of reloading unchanged patches.
- A normally loaded song now prewarms the first predicted FM/PERC patch for each FM track while
  stopped, at two silent patches per frame. Immediate playback safely falls back to normal patching,
  note-entry audition counts as warming its physical channel, and live CONT transitions never
  prewarm underneath sounding voices.
- SONG-mode CONT transitions now resume newly loaded and carried tracks on the same sequencer row;
  carried boundary notes are rebuilt after the load reset instead of returning one row late or silent.

## v0.18 — 2026-08-13

### Added
- **Per-instrument KIT volume.** KIT instruments now have six deterministic, shift-scaled
  levels (`F / 8 / 4 / 2 / 1 / 0`), including mute, while preserving the relative balance
  between pads. The quieter PCM copies are baked into the ROM so DAC feed timing and sample
  pitch remain unchanged; the browser kit patcher emits the same compatible pool layout.

### Changed
- The diagnostic VBlank tick counter is no longer shown in the top-right of the UI. Its
  internal frame clock remains available for input timing and confirmation windows.

### Fixed
- **Transactional song saves.** The engine now freezes saved-data mutations while FILES takes
  its snapshot; the checksum is calculated from that exact snapshot; the payload is written and
  read back before its directory entry is marked valid.
- **Non-destructive load failures.** Raw and RLE payloads are fully bounds-checked and checksum-
  validated in staging memory (including CONT loads). A failure keeps the current song and title
  intact and FILES displays **`CHECKSUM BAD`**.
- **SONG play-from-cursor.** **C+B** starts on the exact cursor row, then loops back to the top
  of the contiguous block after reaching its end.
- **DEEP chain clone aliasing.** A phrase referenced more than once by the source chain is now
  cloned once and reused by the matching rows, preserving the source structure and consuming
  only one new phrase slot per unique phrase number.

## v0.17 — 2026-07-09

### Added
- **Scale quantize.** Two PROJECT fields — **KEY** (C…B) and **SCALE** (14 modes: CHROM, MAJOR,
  MINOR, DORIAN, PHRYG, LYDIAN, MIXO, LOCRIAN, HARM, MELO, P.MAJ, P.MIN, BLUES, WHOLE) — snap
  every played note onto a scale during **playback**, leaving the written note untouched (a cell
  can read `C#` but sound as `C`). Quantization is the **last step before the note→frequency
  lookup**, so transpose (PROJECT/table TSP), the `C` chord arp and the `L` portamento all land
  in key (the slide glides *to* the snapped pitch); sub-semitone `F`/`P`/vibrato ride on top.
  Pitched voices only (FM/TONE/WAVE/PERC — never KIT or NOISE). Default **C / CHROMATIC** is a
  passthrough (normal playback is byte-identical). Saved with the song. (MANUAL §9.)
- The **`W` command** now sets the scale live from a phrase (`x` = KEY, `y` = TYPE), replacing
  its little-used "row lasts xx frames" meaning — the MIDI-nibble control for the two fields.

### Changed
- **OPTIONS** labels the MIDI sync mode **`MIDI TAKEOVER`** (not just `MIDI`), so it reads clearly
  as note input rather than a clock mode.
- PROJECT tidy-ups: the SCALE fields sit in their own spaced group, KEY/SCALE **wrap** at the
  ends, and the vestigial song-name edit cursor (name editing is FILES-only) was removed.

## v0.16 — 2026-07-08

### Added
- **MIDI note takeover (`SYNC: MIDI`) — now working on real hardware.** The headline: an
  external MIDI keyboard / DAW plays genmddj's ten voices live over the shared **ESP32-S3 link
  bridge**, with the sequencer stepped aside. The first ten MIDI channels map 1:1 onto the
  console voices (**1–6 → F1–F6**, **7–9 → T1–T3**, **10 → NO**), with velocity, pitch-bend and
  note-off (FM key-off / PSG release). Each voice keeps a console-side "current instrument" — a
  sticky stand-in for a PHRASE row's INSTR column — seeded on entry to `ch#−1` and changed live
  by **Program Change** (0–31 song pool / 32–63 ROM factory / 64–95 SRAM). **Hardware-verified
  on a Mega Drive 2**, and on the sibling **SMSGGDJ** over the same bridge. (MANUAL §13.)
- **On-screen MIDI monitor** (OPTIONS, in MIDI mode) — a live `MIDI RX nnnn` decoded-event
  counter + `LAST ss d1 d2` last-frame readout; the console half of the two-sided bring-up
  diagnostic.
- **CONT transition cues** — the SONG arrangement header shows a per-track `*` (flagged to
  carry) / `>` (bridging) marker beside each voice label, and the FILES divider shows
  `CUED nn IN xxx` then `MATCH IN nnn` while a live song swap is queued / gliding.
- **HELP command reference** — two new HELP pages listing every A–Z phrase/table command with
  its one-line description (generated from `cmd_hints.txt`).

### Changed
- **MIDI CLK is now driven push-pull** (matching SMSGGDJ), not open-drain — the fix that made
  takeover work on this MD2+S3 rig: open-drain's pull-up RC ramp meant the bridge missed most
  clock edges, so notes decoded as garbage. Also: per-channel default instruments seeded on
  MIDI entry; `midi_poll` re-asserts TR=output each frame; `MIDI_SETTLE` 8 → 12.

### Added
- **CONT — song-to-song continuity.** A LIVE-set performance layer: load the next song
  without stopping. Per-track **CONT flags** on SONG (toggle + `*` / `>` cues), a
  **beat-quantized live load** (arm now, fire on the downbeat), **beat-matched bridges**
  when entering a new song, a **tempo glide** (SLID length on PROJECT) that ramps between
  songs, and **FILES → LOAD / CUED** wiring. Boots OFF (a per-set choice).
- **HELP screen** (above TABLE) — a read-only, **paged button reference**. Open it from
  **any** screen by holding **A ~3 s**; the D-pad turns pages (with an `N/M` counter); the
  body is generated from an editable `help.txt`. First boot shows `HOLD A TO VIEW HELP`.
- **On-console hints** — the bottom row shows a one-line reminder for the item under the
  cursor: per **INSTR** field (per type + FM operator columns) and per **PHRASE/TABLE
  command**. Edited in `instr_hints.txt` / `cmd_hints.txt`; shared **OPTIONS → HINTS**
  toggle (default ON).
- **MIDI input (experimental)** — a 2-wire shift-in (`midi_poll`) feeding note-on/off for
  FM **and** PSG voices, selectable in **OPTIONS → SYNC**. IN24 clock-sync is
  hardware-verified; note-takeover is still being brought up on hardware.

### Changed
- **DAC sample rate doubled** — the Z80 tight-loop feed lifts PCM playback from ~5327 Hz to
  **10653 Hz** (M9), with a shrunk Timer-A flag-clear race window.
- **HELP is now data, not code** — generated from `help.txt` at build time.

### Fixed
- **Audition double-note** on hardware — an asymmetric pad debounce.
- **YM2612 post-write busy window** is guarded before the `$27` re-park (Z80).
- **TONE / KIT / NOISE** instruments no longer show phantom FM-operator columns
  (single-column fields).
- Pool indices are **sanitised on song load** (guards a corrupt save).

### Engine
- Up to **MAXPATCH** FM operator patches per tick (was 1).
- **E command** now re-slopes FM carriers (AR/RR) — the deferred FM half.
- Retired the vestigial `SCR_FM` screen id.

### Tools
- **`make test`** — a headless regression harness (DAC pacing, KIT end-stop, SCB delivery,
  boot smoke) + a **user-tools consistency checker**.
- New build-time generators: `makehelp.py`, `makehints.py`, `makecmdhints.py`.

## v0.14 — 2026-07-02

_(v0.13 skipped.)_

### Added
- **GROUP** (TONE instruments) — a TONE instrument played on **T1** can drive **T2** and **T3**
  from it, for fat sounds from a single melody line. Modes: **UNISON1/2** (±1/±2 register detune),
  **FIFTH**, **POWER** (fifth + octave), **OCTAVE1/2**, and **CHORD** (the `C` command sets the
  T2/T3 semitone offsets — high nibble T2, low nibble T3, latched). **RD1/RD2** attenuate the T2/T3
  voices below T1. T2/T3 follow T1's timing, envelope, sweep and vibrato. (MANUAL §5.)
- **Region-aware playback** — OPTIONS split the old (inert) region setting into **VIDEO**
  (NTSC/PAL/AUTO → refresh rate: tempo constant + VDP 224/240-line mode) and **CLOCK**
  (NTSC/PAL/AUTO → sound-chip crystal: PAL vs NTSC pitch tables for PSG, wavetable and FM).
  `AUTO` reads the console; the two axes are independent, so a **PAL-60 mod** (60 Hz video +
  PAL crystal) plays in time *and* in tune. Takes effect immediately. Hardware-verified.

### Changed
- **OPTIONS** — aligned the value column and spaced the list (blank rows after VIDEO and SYNC);
  **AUDITION** is a toggle box.
- **Instrument patcher** shows the patch index in **hex**, matching the console.
- Standardised the PSG square voices to **T1–T3** across the manual, docs and tools (matching the
  on-screen labels). `als2genmddj` still accepts legacy `S1`–`S3` in MML input.

### Docs
- MANUAL: a GROUP section; README notes manual emulator testing was done in Richard Bannister's
  macOS **Genesis Plus**.

## v0.12 — 2026-07-01

### Fixed
- **Noise pitched mode** — placing notes in the `NO` track now clocks the noise generator from
  tone 2 (periodic *and* white noise follow the pitch). It was silently ignored before.
- **`D` (delay) on a tone** — a delayed note played the wrong pitch (it looked like a transpose);
  the delayed note now sounds at its written pitch.
- **`K00` now truly kills the note** — silence + envelope off + stop the macro table, so nothing
  (including a table's VOL column) can revive it. Works in phrases and tables alike.
- **Macro table stopping early** — a table now runs independently of the volume envelope, so it
  keeps arping/driving through a fast decay and a note's tail instead of freezing when the volume
  hits zero (very visible with `DCY=0`).
- **`DCY=0`** is now a fast multi-step decay rather than an instant cut, avoiding a click.

### Changed
- **`X` command extended to the PSG** — it now caps the output level of the square and noise
  voices (0–15), not just FM, and is per-row (resets to full on the next note unless `X` is set).
- **`E` command is per-row** — the attack/decay re-slope applies only to its row and clears on the
  next note-on.
- **Editor defaults** — a new value in a table **V** column, and a new command (phrase B-tap insert
  or a blank table **CMD** cell), now inherit the **last** value entered (the CMD default carries
  both the letter *and* its parameter).
- **Double-tap** window widened 16 → 24 frames (~0.4 s), and a double-tap on an **empty** chain/
  phrase reference cell now mints a fresh **blank** (a double-tap on a populated cell still clones).
- **OPTIONS** — value column aligned at col 10, and **AUDITION** shows an on/off toggle box (like
  the LFO / FM AM switches) instead of ON/OFF text.
- **LIVE mode** — a track queued to stop at chain end (C+B a playing chain in SONG) now shows an
  **X** marker where its playhead triangle would be.

### Docs
- README Releases callout is version-agnostic and links `CHANGELOG.md`.

## v0.11 — 2026-07-01

### Fixed
- **Hung / ringing notes on stop** — stopping the transport (Start or C+B) now silences every
  voice: FM key-off on all six channels, all four PSG voices to zero, and the wave DAC feed
  stopped. Previously a keyed-on note (especially an instrument held with `HLD=$F`) or a PSG
  voice could ring on after Stop.
- **PROJECT master transpose (TSP)** now actually transposes the song — it was editable and
  saved, but never applied to the notes.

### Changed
- **FM editor:** the operator **AM** switch moved to the end of the operator row and now shows
  the same on/off toggle box (`{`/`}`) as the LFO screens — it was a digit sitting in the
  middle of the envelope.
- **Splash** shortened to ~2.0 s (PAL) / ~1.7 s (NTSC). Start still skips it.
- **PERC** (YM2612 CH3 special-mode percussion) confirmed on real hardware — no longer flagged
  experimental.

### Tools (`user-tools/`)
- **Save tool:** auto-detects and gunzips gzipped saves (Genesis Plus / Bannister battery RAM)
  on load, and a new **gzip output** option writes them back — so a save round-trips between a
  flashcart `.srm` and an emulator `.sav`. Layout detection now keys on the `GMD1` directory
  signature; the config block reads/writes at the current offset; VID/SYNC labels corrected.
- **Bank editor:** brought up to the current save format — `GMD1` layout detection, gzip in/out,
  and a faithful save that preserves config + songs while editing the SRAM instrument bank.
- **Wave editor:** fixed the `.gmdj` data-size / waves offset (it was rejecting current songs as
  "built for a different version").
- **de-re-interleaver:** sanity readout updated to the current save format.

### Docs
- Expanded README Quickstart (controls, the data model, the screen map, a six-step walkthrough),
  user-tools data-flow diagrams, and corrected `PRESETS.md` record-tail offsets.

## v0.1 — 2026-06-30

First public release — the full tracker: the 68k → SCB → Z80 engine, PSG + 6-operator FM voices,
the complete screen set (SONG / CHAIN / PHRASE / INSTR / FM / TABLE / WAVE / GROOVE / ECHO /
PROJECT / OPTIONS), grooves, the A–Z command set, samples + wavetables + ECHO, LIVE mode,
save/load (hardware-verified on a real cartridge), and DE-9 sync.
