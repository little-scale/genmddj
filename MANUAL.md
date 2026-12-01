# genmddj — User Manual

An LSDJ-inspired music tracker for the **Sega Mega Drive / Genesis**. It drives the
console's two sound chips — the **YM2612** (six 4-operator FM voices plus an 8-bit PCM
sample channel) and the **SN76489 PSG** (three squares and a noise channel) — from just
the D-pad and three buttons.

Build the ROM with `make` → `build/genmddj.bin`, then run it on a flashcart (Mega
EverDrive) or in an emulator. Nothing loads or plays until you ask.

Every `make` also creates `build/genmddj-kitless.bin` for a constrained emulator or cartridge:
an otherwise complete 128 KB version with no PCM sample pool. `make kitless` may be used when
only that variant needs rebuilding.
The instrument TYPE selector skips KIT, while FM, PSG, PERC and WAVE remain available. Saves
use the same layout as the full ROM. A KIT record loaded from a full-ROM save is retained but
silent and marked `KIT UNAVAILABLE`, so returning that save to the full ROM loses no KIT data.

> genmddj is a port of **SMSGGDJ**, the author's Master System / Game Gear tracker, so
> if you know that one most of this will feel familiar — the data model, the modifier-key
> control scheme, tables, grooves and sync all carry over. What's new on the Mega Drive:
> the full **FM voice editor**, **PCM samples + wavetables on the YM2612 DAC**, real
> per-channel FM stereo, ten voices, and a roomier 40-column screen.

---

## 1. Getting started

1. Put `genmddj.bin` on your flashcart's SD card, or open it in an emulator.
2. On boot you'll see the genmddj splash (with the build stamp), then the tracker opens
   on a fresh song. A new song comes preloaded with the **factory instruments**, so it
   can make sound right away.
3. Drop a note or two in a **PHRASE**, point a **CHAIN** and the **SONG** screen at it,
   and press **Start**.

The ten voices are:

- **F1–F6** — the six **YM2612 FM** voices. **F6** doubles as the host for PCM samples
  and wavetables (the DAC), so when a sample plays, F6's FM voice steps aside.
- **T1–T3** — the three **SN76489 PSG square** voices.
- **NO** — the PSG **noise** voice (also used for drum kits and pitched periodic-noise bass).

---

## 2. The controls

genmddj uses the **D-pad**, **A**, **B**, **C**, and **Start**. The trick — inherited
from SMSGGDJ — is that the buttons are **modifiers**: whichever one you're *already
holding* when you press another decides the action. There are **no simultaneous-press
timing windows** to nail (only *paste* and *mint/clone* use a quick double-tap).

Think of it as:

- **B = the item button** — insert, edit, audition a note or value.
- **A = a held modifier** — block-select, and switching channel / page.
- **C = the project / navigation button** — move between screens, and play-from-here.
- **Start = transport** — play / stop.

| You do this | It does this |
|---|---|
| **D-pad** | Move the cursor (hold to repeat) |
| **B** tap | **Insert / edit / audition** the cell under the cursor — repeats the last value you entered for that column |
| **B** hold + D-pad | **Edit** the value under the cursor. Left/Right = small step (±1 / ±1 semitone); Up/Down = big step (±octave / ±$10) |
| **B** double-tap | On a *reference* cell (a SONG chain# or CHAIN phrase#), an *empty* cell **mints** a fresh chain/phrase; a *populated* cell **clones** it (see *Cloning*) |
| **B** hold + **A** tap | **Copy** the field under the cursor to the clipboard |
| **B** hold + **C** tap | **Cut** the field and prime its value for the next B-tap insert |
| **A** hold + **B** tap | Enter **block select** (grid screens — see below) |
| **A** hold + Left/Right | Switch **channel** — which track's CHAIN/PHRASE you're looking at |
| **A** hold + Up/Down | Flip to the prev/next **phrase** (PHRASE) or **chain** (CHAIN); **page** the view (SONG) |
| **C** hold + D-pad | **Move between screens** (the screen map, §3) — context-following |
| **C** clean double-tap | **Paste** the clipboard here. Chords, navigation and block-cancel C taps are ignored |
| **C** + **B** | **Play from here / solo** the current thing (§3). On FILES it opens the action menu |
| **Start** | **Play / stop.** From SONG it starts on the exact cursor row, or loops an active block selection; from other editor screens it starts at row 0. LIVE mode launches the cursor row/selection |
| **X** (six-button pad) | Toggle **mute** on the selected SONG track/current channel (`M` in the SONG header) |
| **Y** (six-button pad) | Toggle that track in/out of the **solo set** (`S`; several tracks may be soloed) |
| **Z** (six-button pad) | Clear every track mute and solo; **Mode** is currently unused |
| **A** hold, then **Start** tap | **Experimental, SONG only:** close the current empty cell/selection and shift those tracks upward |
| **C** hold, then **Start** tap | **Experimental, SONG only:** insert the copied SONG cell/block at the cursor channel and shift its destination tracks downward |

You never have to time two simultaneous presses.

### Block select (copy / cut a region)

On **SONG**, **CHAIN** or **PHRASE**: **hold A, then tap B**. You enter **block select**
anchored at the cursor.

- **D-pad** stretches the selection box.
- **B** = **copy** the block and exit.
- **A** = **cut** (copy + clear) and exit.
- **C** = cancel.

Then **cleanly double-tap C** to paste: the block drops in at the cursor, and each column lands
back on its own column type, so nothing gets scrambled.

On **SONG**, the selection can also become a performance loop. Release A after drawing the
rectangle, then press **Start**: playback begins at the rectangle's top row, only its selected
track columns are enabled, and every track wraps at the selected bottom row. Empty cells inside
the vertical range are skipped; an entirely empty selected column stays silent. Tracks retain
their normal independent chain timing, so different chain lengths still form polymeters. This
works in both SONG and LIVE modes. The rectangle remains highlighted while it plays; Start stops
and releases the transport loop while leaving the edit selection available for another launch.
Selections remain limited to the current 16-row SONG page.

### Experimental SONG gap closing and insertion

There are two explicit structural operations on **SONG**. They are labelled experimental so
their feel can be revised after longer use, but their button assignments are unambiguous: hold
the named modifier first, then tap **Start**. Neither operation uses B. Stop the transport before
using them; attempting either while playing displays **STOP FIRST**.

#### Close an empty gap — hold A, tap Start

Place the cursor on an empty SONG cell, or block-select an empty rectangle, then hold **A** and
tap **Start**. Only the selected track column(s) shift upward, by the height of the gap, across
the complete 240-row SONG. The vacated cells at the end become empty.

This operation never deletes populated cells. If the current cell or any selected cell contains
a chain, nothing changes and SONG displays **CUT FIRST**. Cut the material normally so it is
preserved in the clipboard, then select the newly empty gap again if it spans multiple cells and
use **A + Start** to close it.

#### Insert a copied block — hold C, tap Start

First copy a cell or block from **SONG**. Move the cursor to the desired destination row and
channel, then hold **C** and tap **Start**. The copied block is inserted at the cursor: only its
destination track column(s) shift downward by the block height. Its original source channel does
not matter. For example, a block copied from F2 can be inserted at F5 by placing the cursor on F5.

A copied empty SONG block is valid, so it can open a blank gap. To insert a complete blank row,
copy an empty ten-track SONG row, move to the target row with the cursor on F1, then use
**C + Start**. Copying one empty cell instead inserts space in only the current track.

Insertion is all-or-nothing. **NO ROOM** means the block would extend past the NO track or row
`EF`, or would push populated tail cells beyond row `EF`; no data is changed. **NO CLIP** means
there is no valid SONG clipboard block. The shift itself runs atomically outside the video
interrupt so a large move cannot be interrupted partway through.

These operations are deliberately separate from ordinary editing:

- **C,C** remains overwrite-paste and never shifts surrounding entries.
- Normal single-cell and block cut still copy and clear without closing a gap automatically.
- **A + Start** closes space; **C + Start** opens space and inserts the copied block.

A single-field cut (**hold B, tap C**) also makes that note, instrument, command and
parameter, phrase, or chain the next value inserted by B. This makes cut-then-insert a quick
move operation; cutting an already-empty cell leaves the previous insert memory unchanged.

### Transport: full-song vs play-from-here

There are two ways to start sound:

- **Start** is your all-track master transport. From **SONG**, it starts on the exact cursor row.
  From **CHAIN**, it auditions all chains referenced by the SONG row you entered from, beginning
  at the cursor's chain-step phase. From the other editor screens, it starts at row 0.
- **C + B** plays **from where you are**, so you can audition a section while you work:
  - **SONG** — matches Start: it begins on the **exact cursor row**, then loops the cursor's **contiguous block**
    from its top when the block end is reached. (A *block* is a run of rows with no fully-empty
    row in it — see §4. With the cursor on row 3 of a rows-2–4 block, the first pass is
    3 → 4, then it loops 2 → 3 → 4.)
  - **CHAIN** — solos that track's chain from the cursor step.
  - **PHRASE** — solos that phrase.
  - **INSTR** — replays the phrase/track you arrived from (handy after drilling in from a note).

In **LIVE**, SONG retains its performance meaning: C+B launches or queues only the selected
track's SONG clip while the other launched tracks continue. CHAIN, PHRASE and INSTR retain their
editor meaning instead: C+B immediately replaces the running set with an isolated audition of
that context. Press C+B again to stop it. A CHAIN audition loops only that chain; it does not
traverse the surrounding SONG rows.

**Start from CHAIN** is the all-track counterpart to its C+B solo audition. Every populated
track on the retained SONG row starts at the same chain-step phase and loops its own chain.
Shorter chains wrap by their own populated length, so starting at step 5 begins a two-step chain
at step 1. Empty tracks remain silent. If A+Up/Down has manually flipped the displayed chain away
from the chain referenced by that SONG cell, Start refuses the ambiguous launch and briefly shows
**NO SONG LINK**; C+B can still audition that unlinked chain by itself.

Press **Start** again to stop.

### Six-button track mixer

With a Mega Drive six-button pad, **X / Y / Z** provide a performance mixer without changing
the existing three-button gestures. **X** toggles an explicit mute on the selected track.
**Y** toggles solo membership; when any solo exists, only soloed, non-muted tracks are heard,
and multiple tracks can be in the solo set. **Z** clears both masks. Explicit mute wins if a
track is both muted and soloed.

This is an audio gate, not a transport operation: muted tracks continue through their phrases,
chains, envelopes and commands. Unmuting therefore returns at the current musical position rather
than restarting the clip. A currently playing one-shot KIT sample is cut and waits for its next
hit; held FM, PSG and WAVE voices resume from their current state. Mixer state is performance-only,
is not saved in SRAM, and survives ordinary song loads until **Z** clears it or the console reboots.
On SONG, the header gap shows `M` for an explicit mute or `S` for a soloed track; a live CONT
bridge marker `>` takes display priority.

### Auditioning notes as you write

On **PHRASE**, while the transport is **stopped**, inserting a note or scrubbing its pitch
— **or B-tapping the instrument column** — **prelistens** the row (its note + instrument)
on that track. On **INSTR**, **B-tap** auditions **C-4** of the current instrument. Both
are gated by **OPTIONS → AUDITION** (default **ON**).

---

## 3. The screens

Hold **C** and press the D-pad to move around this map (it follows context — e.g. from a
PHRASE, `C+←` goes to the CHAIN that holds it, again to that SONG cell; `C+→` goes to that
note's INSTR):

```
   OPTIONS  PROJECT            WAVE      HELP
   SONG     CHAIN    PHRASE    INSTR     TABLE
   FILES    GROOVE             FM LFO    ECHO
```

Navigation stops at the edges; it doesn't wrap. A mini-map in the top-right of every
screen highlights where you are. The top bar shows the screen name, song title, BPM, play
state, sync status and the position `SS:CC:PP` (song row : chain step : phrase row). The
right margin shows the ten channel activity meters, the current octave, and the current
instrument.

- **SONG** — the arrangement: ten columns of chain numbers (F1–F6, T1–T3, NO), one per
  voice, with a per-track playhead.
- **CHAIN** — a list of phrases (each with a transpose), played in order.
- **PHRASE** — 16 steps of note / instrument / command. The heart of it.
- **INSTR** — design one instrument. For an **FM** instrument this screen *is* the full
  FM voice editor (§6).
- **FM LFO** — the software LFO bank that modulates FM voices (below INSTR).
- **TABLE** — a 16-row automation sequencer an instrument can run.
- **GROOVE** — swing and timing.
- **WAVE** — draw the 16 wavetable shapes (above INSTR).
- **ECHO** — a tempo-synced delay (below TABLE).
- **PROJECT** — this song: tempo, transpose, mode, default groove/LFO; the song name
  (read-only here — rename on FILES).
- **FILES** — save, load and manage songs on the cartridge (below SONG).
- **OPTIONS** — this machine: video region, sync, palette, clone depth, audition, hints.
- **HELP** — a read-only, paged **button reference** above TABLE. From TABLE, use **`C+↑`**
  to enter HELP and **`C+↓`** to return to TABLE. The plain D-pad turns pages (Left/Up =
  previous, Right/Down = next, wrapping) with a **`N/M` page counter** under the title.

---

## 4. Making a song

genmddj is built in layers, smallest first — the LSDJ idea:

1. **PHRASE** — write a short pattern: 16 steps, each a note, an instrument number, and
   optionally a command. Tap **B** on an empty step to drop the current instrument's note;
   **B**-hold + D-pad to change it. ↑↓ moves between steps (wraps F→0); ←→ moves between
   the NOTE / INSTR / CMD / PRM columns.
2. **CHAIN** — list the phrases you want, one per row, in order. Add a **transpose** in the
   right column to reuse a phrase a few semitones up or down.
3. **SONG** — place chains into the ten track columns, row by row, to build the
   arrangement. Each track reads down its own column.

**Switching which track you're editing:** on CHAIN or PHRASE, **A-hold + Left/Right**
flips between the ten voices' chains/phrases.

**How a column plays:** each track plays its chains down the SONG column and, when it hits
an empty cell, **loops back to the top of its current contiguous block** (the run of filled
cells it's in). So a gap-free column plays whole and loops; an empty cell is a section break,
and the blocks above/below it loop separately. Tracks loop independently, so columns of
different lengths create polymeters. From SONG, **Start** and **C+B** begin on the exact cursor
row, then return to that block's top when they loop (§2). Start from another editor screen begins
every column at row 0, except CHAIN's contextual all-track audition described in §2.
(In **LIVE** mode the SONG grid is a clip
launcher — §10.)

### Quick duplicates and cloning

A SONG cell holds a **chain number**, a CHAIN cell holds a **phrase number** — they're
references, so:

- **B tap** on an empty reference cell inserts the **last** chain/phrase number.
- **B double-tap** on an empty reference cell **mints the next free upward** (blank)
  chain/phrase, wrapping at the pool end.
- **B double-tap** on a *populated* reference cell **clones** it into a fresh slot and
  repoints the cell at the copy, so editing it leaves the original alone.

**OPTIONS → CLONE** sets how a SONG chain clones:

- **SLIM** (default) — the new chain reuses the **same phrases** (sharing them). Cheap;
  good for the same melody re-arranged or transposed. Editing a shared phrase changes
  every chain that uses it.
- **DEEP** — copies each **unique phrase** the chain uses once, preserving repeated references
  inside the chain. The cloned chain is independent from the original without splitting one
  repeated phrase into several unrelated copies (more phrase slots than SLIM).

A CHAIN phrase clone is always an independent copy. If there's no free slot (or DEEP
won't fit), nothing is cloned. Empty slots that are still referenced are protected and never
reused as allocation targets.

**Tidy up before saving:** on FILES, **PURGE PHRASE** / **PURGE CHAIN** blank phrases/chains that
aren't reachable from the SONG, so they drop out of the next save (§8).

---

## 5. Instruments

Every instrument has a **TYPE**, set on the INSTR screen. Put an instrument's number next
to a note in a PHRASE to play that note with that sound. The six types:

- **FM** — a full **YM2612 four-operator** voice. Plays on F1–F6. The flagship type, with
  its own editor (§6).
- **TONE** — a **PSG square** wave. Plays on T1–T3. Volume, an AHD volume envelope,
  transpose, vibrato / pitch-sweep / tremolo, and an optional table. (Ports from SMSGGDJ.)
- **NOISE** — the **PSG noise** voice (NO). White or periodic noise, at fixed rates or
  **pitched** (which borrows T3 to tune it — great for periodic-noise bass).
- **KIT** — a **sample drum kit** on the YM2612 DAC (hosted on F6). The **note picks the
  pad** (positionally: pad 0 = kick, 1 = snare, 2 = hat, …). The **KIT** field chooses
  which ROM kit (e.g. 808 / 909 / C78 / 606 / speech). **VOL** sets the whole kit to
  `F`, `8`, `4`, `2`, `1`, or mute (`0`) while preserving the level differences between
  its pads. **RATE** plays it at 1× / 2× / 4× / ½× (the `S` command overrides per note).
- **WAVE** — a **wavetable** voice on the DAC (F6). Pick one of the 16 user waves you draw
  on the WAVE screen; pitched melodically.
- **PERC** — YM2612 **CH3 special-mode percussion**: F3's four operators tuned
  independently for metallic/inharmonic percussion. Its frequency rows follow the chip's
  operator-register order, **OP1 / OP3 / OP2 / OP4**, and each row drives that named operator.
  **BASE** selects the FM instrument that supplies the algorithm, feedback, envelopes, levels,
  pan and LFO sensitivities; PERC supplies the independent frequencies and per-operator MUL/DT,
  plus its own HLD, table and FSWP. Live FM level, pan and modulation controls operate on that
  base patch. PERC is valid on F3 only. (Advanced.)

A new song's instruments come from the **factory bank**. You can edit any of the 32 song
instruments freely; **LOAD** pulls a factory or user-bank instrument into a song slot, and
**SAVE-TO-BANK** stashes a working instrument to your cross-song user library (these
soft-action fields live on the INSTR screen and work for every type).

### INSTR fields (common)

Timing is in **ticks** — one tick = one video frame (1/60 s NTSC, 1/50 s PAL). Volume is
the 0–F musical scale.

- **VOL** `0`–`F` — peak / hold level (`F` = loudest). On FM it scales the **carrier**
  operator's level; on PSG it sets attenuation. KIT uses six inexpensive, shift-based
  steps (`F / 8 / 4 / 2 / 1 / 0`), approximately 6 dB apart; lower settings deliberately
  reduce sample resolution as well as level.
- **ATK / HLD / DCY** `0`–`F` — a software **AHD** envelope (PSG voices): ramp up (attack),
  hold at VOL, ramp down (decay). On **FM**, the chip's own per-operator envelope owns the
  shape — here **HLD** sets the key-off timing only (**`F` = hold until the next note**),
  and ATK/DCY don't apply.
- **TSP** — transpose this instrument ±semitones.
- **TBL / TBL SPD** — a table to run, and its speed. `1`–`F` = step one row every N ticks;
  **`0`** = step one row **per played note** (the row carries across notes — good for arps
  against the phrase). See §7.

Type-specific fields (vibrato/sweep/tremolo on PSG, the noise MODE/RATE, KIT VOL/RATE,
the WAVE selector) appear only for the types that use them. A command in a PHRASE overrides
the matching field for that note.

### GROUP — stacking T2/T3 onto T1 (TONE only)

A **TONE** instrument played on **T1** can take over **T2** and **T3** and drive them from
T1 — fat detuned unisons, fifths, octaves and chords, all from a single melody line. Set it
with the **GROUP** field on the TONE instrument; when it's not OFF, two extra fields **RD1 /
RD2** appear below it. T2/T3 then follow T1's timing, envelope, sweep and vibrato, and their
own phrase notes are ignored until that slave voice receives a new note of its own. It only
engages on **T1** — the same instrument played on T2 or T3 sounds as a normal tone.

GROUP ownership is **per slave voice** and follows the most recent explicit note-on:

- A grouped T1 note claims both T2 and T3.
- A new note on T2 takes T2 back for independent playback; T3 remains grouped. A T3 note does
  the equivalent for T3. Merely placing an instrument number on an empty row does not release it.
- If T1 and a slave both contain notes on the same row, the slave's own note wins for that voice.
- A later grouped T1 note claims both voices again. A T1 note using a TONE instrument with
  **GROUP=OFF** releases both.

Ownership does not change merely because an envelope decays, a rest is reached or playback is
cut with `K00`; this prevents old masked slave material from appearing halfway through a phrase.

| GROUP | T2 | T3 |
|---|---|---|
| **OFF** | — | — (all three independent) |
| **UNISON1 / 2** | T1 period **+1 / +2** | period **−1 / −2** (detuned unison) |
| **FIFTH** | a fifth above T1 | silent |
| **POWER** | a fifth above | an octave above |
| **OCTAVE1** | an octave above | silent |
| **OCTAVE2** | an octave above | an octave **below** |
| **CHORD** | `C` high nibble | `C` low nibble (see below) |

UNISON detunes by nudging the raw 10-bit tone-counter register, so it's a gentle few-cents
shimmer low down and spreads wider toward the top of the range — chip character; pick the
level that suits your register.

**RD1 / RD2** drop T2 / T3 below T1's level (`0` = same as T1, `F` = silent), echo-style —
so a two/three-voice stack doesn't overpower the mix.

**CHORD** is driven by the **`C` command** on T1's phrase: the two nibbles are semitone
offsets — **high = T2, low = T3**, and `0` in a nibble keeps that voice silent. `C 47` = T2
+4 (major third) and T3 +7 (fifth), a major triad over T1's root. The chord **latches** (it
holds across the following notes until you change it, so the command column stays free for
other commands). `C 00` clears the chord **and releases T2/T3**; a later non-zero `C` or grouped
T1 note claims them again. In CHORD mode `C` no longer arps — T1 stays on its root.

---

## 6. The FM editor (INSTR, FM type)

When an instrument's TYPE is **FM**, the INSTR screen becomes the full YM2612 voice
editor. Navigate with the plain D-pad; **B-hold + D-pad** edits the field under the cursor;
**B tap** auditions the patch.

**Voice header**

- **ALGO** `0`–`7` — operator routing. genmddj draws an **operator-routing diagram** and
  marks the **carrier** rows in the grid, so you can see which operators are the audible
  output (what VOL / `X` scale) vs the modulators (the timbre, moved by `U`).
- **FB** `0`–`7` — operator-1 self-feedback.
- **LFO** `0`–`7` — the chip-wide YM2612 LFO **rate**. This is a **global** field: it's one
  rate shared by *every* FM voice (stored with the song), and the per-note `M`/`V`/`Y`
  commands and the AMS/FMS depths only do anything when it's non-zero.
- **AMS / FMS** — this voice's LFO amplitude / frequency sensitivity.
- **PAN** — L / R / LR (real per-channel FM stereo; the `O` command sets it per note).
- **FSWP** `XY` — a downward raw **YM2612 F-number sweep** for kick drops and other
  pitch transients. With FSWP enabled, the played note selects the **octave only**: the
  sweep always ends on C, the lowest tuned F-number in that octave. It begins `X × 64`
  F-number steps above that target and falls by `Y × 16` steps every video frame. For
  example, `42` begins 256 F-number steps above the octave's C and returns at 32 steps per
  frame. `00` is off and preserves normal note pitch; `X0` keeps a fixed offset, while `0Y`
  goes directly to the octave's C. This makes the kick contour consistent when phrases use
  different notes merely to select registers. On a PERC instrument, every active CH3
  operator keeps its own octave block but uses the same C target and SWP contour. The
  envelope has the same number of frames on PAL and NTSC hardware, so it lasts slightly
  longer in real time on PAL.
- **GROUP** — on **F1-F4**, the next two physical FM channels can follow using the same
  instrument patch. **CHORD** takes their independent semitone offsets from `Cxy`: `x` is
  the next channel and `y` the channel after that, so `C47` makes a major triad. A zero
  nibble leaves that follower silent and `C00` releases both. **UNISON** plays the root on
  all three channels with the two followers spread by −2 / +2 raw F-number units (roughly
  a few cents either side). **OCTAVE** places the followers one octave above and one octave
  below the root. **POWER** places the followers a perfect fifth and an octave above the root
  (+7 / +12 semitones). In UNISON, OCTAVE and POWER, `Cxy` remains the ordinary arpeggio
  and is copied to the owned followers so the stack moves together. **OFF** disables the cascade.
  F5/F6 cannot lead because two later FM channels do not exist.

FM GROUP ownership follows the same last-note-wins rule as PSG GROUP. A grouped root note
claims each active follower; an explicit note on a follower takes only that physical channel
back, including when both notes share a row. A later grouped root note reclaims it. GROUP uses
the root instrument's stored patch, HLD, FSWP and aligned macro-table start on each follower;
other live per-channel commands remain local to the channel where they are written. If that
explicit follower note itself uses a GROUP-enabled instrument on F1-F4, it becomes a new root
and can claim its own next two channels; the most recent root continues to win per channel.

**The 4-operator grid** — one row per operator, in YM2612 register order (**OP1, OP3, OP2,
OP4** — that's the chip's true slot order, so each row reads as the operator it drives):

- **DT / MUL** — detune / frequency multiple.
- **TL** `0`–`7F` — total level (operator level). The carrier op's TL is the audible
  volume (gated by VOL); a modulator's TL is its brightness.
- **RS/KS, AR** — rate scaling / attack rate.
- **D1R / D2R** — first decay / second (sustain) decay rate.
- **SL / RR** — sustain level / release rate.
- **AM** — enable this operator's amplitude modulation from the LFO.
- **SSG** — the operator's hardware **SSG-EG** envelope. `--` is off; `8`–`F` select the
  eight YM2612 shapes. The bottom hint names the selected behaviour, and an enabled
  operator is labelled `OPn:X` beneath its envelope diagram (for example `OP3:A`). Use
  **AR `1F`** for predictable SSG-EG behaviour. On a carrier it produces audible amplitude
  motion; on a modulator it usually produces repeating timbral or brightness motion.

| SSG | Behaviour |
|---:|---|
| `8` | Loop |
| `9` | Play once |
| `A` | Zigzag loop |
| `B` | Play once, then full volume |
| `C` | Inverted loop |
| `D` | Inverted play, then full volume |
| `E` | Inverted zigzag loop |
| `F` | Inverted play once |

**INIT** resets the patch to a basic sine. Because the engine reads instruments straight
from RAM on every note, you can **leave the song playing and edit a patch live** — every
change is heard on the next trigger, no stop/start.

**FM LFO screen** (below INSTR): a software LFO bank that can modulate FM voices beyond the
chip's single global LFO — assign an LFO to a channel and set its parameter, rate and
depth. The channel column reads F1–F6. All 16 LFO configurations are saved with the song;
their running phase is transient and restarts when another song is loaded or a new blank
project is created. **SYNC** selects when an LFO phase restarts: **NOTE** on every note,
**PHRSE** on every phrase, **CHAIN** whenever that track enters chain step 0, or **FREE**
for uninterrupted running. CHAIN therefore resets at initial playback, on a SONG chain
change, and when a chain loops, but not between the phrases inside that chain.

---

## 7. Wavetables and tables

### Wavetables (WAVE screen)

**16 user waves, 32 steps each, 8-bit.** The screen is an etch-a-sketch: all 32 steps
shown as centred bars around a centre line (`$80`). The YM2612 DAC is true 8-bit linear,
so the drawn byte plays directly.

| Gesture | Action |
|---|---|
| Plain ←→ | move the step cursor (no draw) |
| **B-hold + ↑↓** | raise / lower the current step (the pen) |
| **B-hold + ←→** | **draw** — step to the neighbour and set it to the pen level (sweep to paint ramps/flats) |
| **B-hold + C** | **stamp a preset** (sine → tri → saw → square → 25% → 12.5% → organ → random) |
| **C-hold + ←→** | select which wave (0–15) |
| Start / C+B | audition the wave as a held note |

The drawn wave is the raw base shape, shared across instruments; a WAVE instrument's volume
gates it.

### Tables (TABLE screen)

A **table** is a 16-row automation strip an instrument runs while a note holds — a **VOL**
column, a **TSP** (transpose, for arpeggios) column, and a **CMD** column. Assign one to an
instrument (TBL / TBL SPD), or trigger one with the `A` command. Row 0 selects which of the
**32** tables you're editing.

- All three columns are live on **FM and PSG**: TSP arps (feeds the PSG period / FM
  F-number), VOL overrides the channel volume per row (`--` = no change), and CMD runs the
  row's command once on entry through the **same** executor as a phrase command.
- **`H` (HOP)** inside a table **loops** it (jumps the playhead to its param's row), so a
  looping table runs with no wasted step — the way you build LSDJ-style arps, stutters and
  evolving timbres.
- Tables apply to **FM / TONE / NOISE** (all columns) and **WAVE** (TSP + VOL + HOP). KIT
  (sample) voices don't run tables.

### Echo (ECHO screen)

A tempo-synced delay built into the engine — now FM-capable, not PSG-only. It copies a
source voice and replays it, quieter and delayed, on target voices:

- **MODE** — off / F2 / F2+F3 / T2 / T2+T3 (which voices echo).
- **TAP1 / TAP2** — each tap's delay **in rows**, so it tracks tempo and swing.
- **RD1 / RD2** — how much quieter each tap is.
- **STER** — stereo ping-pong (taps panned L/R).

Echo only sounds on a target voice when your song isn't using it; the moment a note plays
there, the song takes the channel back.

---

## 8. Command reference

A command sits in a PHRASE step's **CMD/PRM** columns (or a TABLE row) and shapes that
note. Edit the letter with **B-hold + ←→** (↑↓ does nothing on a CMD cell); edit the
parameter `xy` with **B-hold + D-pad**. Most take a two-digit hex parameter.

> **Hint row.** Whenever the cursor is on a **CMD** or **PRM** cell (PHRASE or TABLE), the
> bottom screen row shows a one-line reminder of the selected command — e.g. `R` reads
> *RETRIGGER, PERIOD + DECAY*. The **INSTR** editor has the same row per field. Both are
> edited in `cmd_hints.txt` / `instr_hints.txt` and share the **OPTIONS → HINTS** toggle
> (default **ON**).

**Pitch & note**

| Cmd | Name | What it does | Voices |
|---|---|---|---|
| `C` | Chord / arp | Loop through note, +x, +y semitones each tick (`C00` off); on **T1 TONE GROUP=CHORD** it sets T2/T3, and on an **F1-F4 FM GROUP=CHORD** instrument it sets the next two FM voices (§5/§6) | FM + PSG |
| `F` | Finetune | Signed micro-detune (period / F-number units) | PSG + FM |
| `P` | Pitch bend | Continuous bend, signed rate per tick; persists until `P00` | PSG + FM |
| `L` | Slide | Glide (portamento) to this note at a given rate | PSG + FM |
| `J` | Jump (transpose) | On the plays selected by 4-bit mask `x`, transpose by signed `y` (KIT: swaps the pad) | all |

**Level & timbre (FM)**

| Cmd | Name | What it does |
|---|---|---|
| `X` | Volume | Carrier total level 0–15 (accent). On PSG, level comes from VOL instead |
| `U` | Brightness | Modulator total level / brightness offset 0–127 |
| `Q` | Algo / FB | One-shot ALGO(x) + FB(y) override |
| `O` | Pan | x = left on, y = right on (per-channel FM stereo) |
| `M` | Tremolo | Chip-LFO amplitude depth 0–3 (needs the LFO rate non-zero) |
| `V` | Vibrato | Chip-LFO frequency depth 0–7 (needs the LFO rate non-zero) |
| `Y` | LFO depth | Set AMS(x) + FMS(y) for this note |

**Envelope & gate**

| Cmd | Name | What it does | Voices |
|---|---|---|---|
| `E` | Envelope | Re-slope the AHD ramps: x = attack, y = decay | PSG / WAVE |
| `K` | Kill | Cut the note after xy ticks (`K00` = now; also stops samples) | all |
| `D` | Delay | Delay the note-on by xy ticks | all |
| `R` | Retrigger | Re-fire every `y` ticks; `x` = volume drop per re-strike (decays to silence; persists across empty rows until a new note). `x=0` = plain retrigger | all |
| `Z` | Probability | Play with chance xy/256 (`Z00` never, `ZFF` always, `Z80` ≈ 50/50) | all |

**Voice-specific**

| Cmd | Name | What it does | Voices |
|---|---|---|---|
| `N` | Noise | x = mode (0 white / 1 periodic), y = rate 0–3 | NOISE |
| `B` | FSWP / wave bank | FM/PERC: override FSWP with packed `xy`; WAVE: select wave `y` | FM / PERC / WAVE |
| `S` | SSG-EG / sample rate | FM: `x` selects operators and `y` sets SSG-EG; KIT: DAC walk rate 0–3 | FM / KIT |

**Extended YM2612 test commands**

After `Z`, the PHRASE and TABLE command selectors contain three Greek-symbol commands. Alpha and beta are
global YM2612 writes, despite being placed on one track, and are accepted only when the row's
effective instrument is a genuine FM instrument or a valid F3 PERC instrument. For all three
extended commands, a PHRASE row with a note uses that note's instrument. On a command-only
PHRASE row or in a TABLE, the tracker uses the channel's current instrument. This lets you
apply or clear a test effect mid-note without retriggering it.

| Cmd | Register | Safe parameter bits | Suggested values |
|---|---|---|---|
| `αxx` | YM2612 `$21` | `xx & $38` | `00` reset; `08` phase hold; `10` output-MSB distortion; `20` envelope hold; combinations allowed |
| `βxx` | YM2612 `$2C` | `xx & $28` | `00` reset; `08` ninth DAC bit; `20` DAC broadcast/routing; `28` both |

The mask is deliberate: `α` cannot enable the timer/status-read test bits on which GENMDDJ's
KIT/WAVE driver depends, and `β` cannot change the incompletely understood TEST-pin direction.
Transport start, Stop and ordinary song load reset any activated register to `00`; when neither
command has been used, ordinary playback never touches these undocumented registers. Multiple
extended commands reached on the same engine tick follow track-processing order, so the last value wins.
Start with low monitoring volume, particularly for `β20` / `β28`, because DAC routing can cause
large clicks or unexpectedly loud output. Behaviour may differ between YM2612/YM3438 hardware
and emulators.

**`γxx` (gamma): CSM on F3 PERC.** Composite Sine Mode uses Timer A to send hardware key pulses
to all four operators, using the PERC patch's split operator frequencies. It is a retrigger clock,
not a replacement for the pitch fields. Enter it in a PHRASE or in a TABLE owned by F3 PERC.
`γ00` returns to ordinary PERC. `01`–`FF` set the timer's high byte; larger values give faster
pulses, nonlinearly. Try `γ80` (~104 Hz), `γC0` (~208 Hz) and `γF0` (~832 Hz) on NTSC;
PAL is slightly slower. The extreme upper values can be loud or abrasive, so start with low
monitoring volume. Try a held FIXED PERC note with a fast-attack BASE patch and compare against
`γ00`. CSM pulses all four operators even if a PITCHED PERC patch normally selects fewer.
Chips and emulator cores may sound different.

CSM needs a keyed, audible F3 PERC voice. A cut or mute pauses it; Stop, transport restart, song
load or switching F3 to ordinary FM clears it. KIT and WAVE have priority over Timer A: while
either is streaming, F3 uses normal PERC keying; CSM returns when DAC playback ends if the F3
note is still active and CSM is still set. v0.28 and older ROMs cannot play the Gamma command;
use a separate copy of the save if you intend to go back to an older ROM.

The extended glyph bank reserves `δ` (delta), `ε` (epsilon), `ζ` (zeta) and
`θ` (theta), but these four symbols are not selectable commands and are rejected if encountered
in song data.

On a genuine **FM or PERC instrument**, `Bxy` overrides the instrument's stored FSWP for
that note, using the same packed control: `x` is the initial F-number offset and `y` is the
return rate. `B00` explicitly disables FSWP for the note. The override persists through
empty rows, but the next note without `B` restores the instrument setting. A `B` on an empty
PHRASE row or in a TABLE restarts the currently sounding sweep immediately. PERC accepts the
command only on its F3 hardware channel. On a WAVE instrument, `B` retains its existing wave-
bank meaning; incompatible instrument/channel combinations ignore it.

On a genuine **FM instrument**, `Sxy` is a per-note SSG-EG override. The high nibble is a
logical operator mask: bit `1` = OP1, `2` = OP2, `4` = OP3 and `8` = OP4, so `F` selects
all four operators. The low nibble is `0` to turn SSG-EG off on those operators, or `8`–`F`
for the eight hardware shapes shown in the INSTR editor. For example, `S58` selects OP1 +
OP3 and gives both shape `8`; `SF0` temporarily turns SSG-EG off for every operator.

The override affects only that FM channel and does not edit the instrument. A following
note without `S` restores the instrument's stored `SSG` settings. An `S` on an empty phrase
row or in a TABLE can reshape the currently sounding FM note. A zero operator mask or the
reserved shape values `1`–`7` are ignored. On a **KIT instrument on F6**, `S00`–`S03` retain
their existing sample-rate meaning. `S` is ignored for WAVE, TONE, NOISE and PERC instruments,
and for any incompatible hardware channel.

**Tables, grooves & timing**

| Cmd | Name | What it does |
|---|---|---|
| `A` | Table | Run / restart a macro table (0–31) on this note (a one-shot override) |
| `H` | Hop | PHRASE: end the phrase **immediately** and step the chain (loops/continues per the song; the H row takes no time). TABLE: loop to a row. Runaway-guarded |
| `I` | Iteration | Gate the note by an 8-bit **play-count** mask — vary a phrase across its repeats without cloning |
| `G` | Groove | Switch the active groove (global) |
| `T` | Tempo | Set a flat tempo in BPM (global) |
| `W` | Scale | Set the **SCALE** live (global): `x` = KEY (0–B = C…B), `y` = TYPE — same two fields as PROJECT (§9). `x` = C–F leaves the key unchanged (set type only) |

### Varying a phrase — the I / J / Z trio

`I`, `J` and `Z` make **one phrase sound different across its repeats**, so you avoid
cloning just to add a fill:

- **`I`** — *whether* the note plays, on a fixed schedule (the 8-bit play-count mask:
  `FF` always; `55` plays passes 1, 3, 5 and 7; `AA` plays passes 2, 4, 6 and 8;
  `0F`/`F0` play the first/last four of eight).
- **`J`** — *what pitch* (or which drum pad) it plays, transposing on a 4-bit schedule.
- **`Z`** — *whether* it plays, by random chance.

`I` and `J` are deterministic and loop with the phrase's play count (a fill lands in the
same place every time); `Z` adds genuine randomness. Combine them and a single 16-step
phrase carries a whole evolving part.

---

## 9. Timing, grooves, transpose

**Grooves are the clock.** A groove is a 16-value list of tick-counts per row (one tick =
one video frame), so an uneven pair like `8,4` shuffles the feel. There are **16 grooves**;
the GROOVE screen edits the current one (move the cursor up onto the number to pick which),
and the `G` command switches groove mid-song.

Tempo *is* the groove. **TMPO** (on PROJECT) shows the BPM of the current groove and steps
through the achievable BPMs, scaling the whole groove together so your swing is kept. The
`T` command sets a flat tempo by BPM.

**TSP** (on PROJECT) transposes the whole song ±semitones — handy for matching a vocalist
or another instrument. It doesn't move sample drums.

### Scale quantize (PROJECT — SCALE)

Two PROJECT fields — **KEY** (C…B) and **SCALE** (the mode) — force every played note onto a
scale **during playback**, so you can't hit a wrong note. It's applied to the *pitch that
plays*, not the note you wrote: a phrase cell can still read `C#`, but with `KEY C` / `SCALE
MAJOR` it **sounds as `C`** (snapped down to the nearest in-scale note). The written data is
never changed, and audition plays the snapped pitch so you hear what you'll get.

- Default is **C / CHROMATIC** = every semitone allowed = no change.
- Modes: `CHROM · MAJOR · MINOR · DORIA(n) · PHRYG(ian) · LYDIA(n) · MIXO(lydian) · LOCRI(an)
  · HARM(onic min) · MELO(dic min) · P.MAJ / P.MIN (pentatonic) · BLUES · WHOLE`(-tone).
- Applies to **pitched voices only** — FM, TONE, WAVE, PERC. **KIT** (samples) and **NOISE**
  are never snapped.
- Quantization is the **last step before the note becomes a frequency**, so everything that
  shifts a note first is respected: **transpose** (PROJECT TSP, table `TSP`), the **`C` chord
  arp**, and the **`L` portamento** all land on scale notes (the slide glides *to* the snapped
  pitch). Sub-semitone effects — fine-tune `F`, bend `P`, vibrato — ride on top afterward.
- The scale is **saved with the song**, and the **`W` command** (§8) sets it live from a
  phrase (`x` = key, `y` = type).

---

## 10. Live mode

**PROJECT → MODE: LIVE** turns the SONG screen into a performance launcher (the title
reads **LIVE**). Each track loops its chain independently, and you trigger changes by hand:

- **C + B** on a populated cell **launches** that track from there. It's quantized: stopped
  → starts now; running with that track silent → on the next master 16-row bar; running and
  already playing → at the current chain's end.
- **C + B** on an empty cell (or the track's currently-playing cell) **stops** that track at
  the next boundary.
- **Start** launches every populated track on the cursor row.
- **A-hold + Up/Down** pages the 240-row view.

A launched track shows its own playhead and loops the top of its contiguous chain group on
an empty cell. Switch back to **MODE: SONG** for normal start-to-finish playback.

### Continuous song handover (CONT)

CONT lets selected tracks from the playing song continue while a different saved song is
loaded. It is a live-performance bridge rather than an automatic arrangement change: the old
material keeps playing, and you decide when each target-song clip takes over.

1. While the source song is playing, go to SONG and place the cursor in each track you want
   to carry. **Hold A and tap C** to toggle its CONT flag. A `*` beside the track name means
   it is armed.
2. If required, set **PROJECT → SLID** to the tempo-transition length: `0` is immediate and
   `1`–`16` is the number of bars. SLID defaults to `4`, is a performance setting rather than
   saved song data, and is ignored while genmddj is following an external clock.
3. Open FILES, select the target song, choose **LOAD**, and complete the normal two-tap
   confirmation. The load is queued and fires when the lowest-numbered armed track next reaches
   phrase row `0`; FILES reports the queued transition.
4. After the swap, genmddj is in LIVE mode. Each carried track is marked `>` and loops a private
   copy of the source phrase it was playing. Target-song tracks do **not** start automatically.
5. Return to SONG and use **C + B** on a populated target cell to bring that track in. On a
   carried track, the target clip replaces the old phrase at the next phrase boundary. Use
   **C + B** on an empty cell to request a quantized stop.

The source song's global software-LFO/YM-LFO state, transpose and scale remain in force while
any old phrase is still bridged; the target song's values take over after the last bridge retires.
Target echo is held inactive during the overlap for the same reason. Pressing Start to stop the
transport retires every bridge and restores any target instruments temporarily displaced by it.

CONT preserves all FM/TONE/NOISE/KIT/PERC instruments referenced by each carried phrase,
including PERC's FM base patches. It never overwrites an instrument slot used by the target song.
If the target has no safe temporary slots, the affected bridge is declined cleanly. WAVE
instruments cannot currently be carried because the shared wave bank belongs to the newly loaded
song. CONT carries the current 16-row phrase, not the source chain progression; active TABLE state
is not carried across the load.

---

## 11. Saving & loading — the FILES screen

Songs live in the cartridge's battery-backed save RAM (or your emulator's `.sav` file).
Reach FILES with **C-hold + Down** from SONG. The header shows the currently loaded song name,
independently of the save slot highlighted in the list.

FILES shows a **packed list** of your saved songs (16 per page, `Pn/m`), each with its
8-character name and stored size in KB, then a trailing **`(EMPTY)`** slot whenever there's
room — up to **32** songs. A small **SRAM / FREE** readout sits under the map.

**Moving and naming**

- **Up / Down** — pick a slot (including the trailing empty one).
- **B-hold + Left / Right** — move the name cursor across the 8 characters.
- **B-hold + Up / Down** — cycle the character under the cursor (blank → A–Z → specials, or
  down → 0–9). On a saved slot this renames it live; the `(EMPTY)` slot starts a fresh name
  on your first keystroke, which becomes the new song's name on SAVE. The name travels
  inside the song.

**The action menu** — **C-hold + B** opens it on the right; **Up/Down** choose an action.
Every action below requires **two B taps** within the confirmation window; the first shows
**`SURE?`**, and the second runs it:

- The first time the menu opens after boot, its cursor starts on **CANCEL**. Later openings
  remember the last selected action for the current powered session only.
- The confirmation/result line appears one blank row below the action list.

- **SAVE** — write the working song to the selected slot (overwrites an existing one; on the
  empty slot, creates a new file). *Saving only happens when you press SAVE* — edits aren't
  auto-saved, so save often.
- **LOAD** — load the selected song. On the **empty** slot, blanks the working song for a
  fresh start. A normal load stops playback. If playback is running and one or more SONG tracks
  have CONT flags, loading a saved slot instead queues the live handover described in §10.
- **CLEAR** — delete the slot and close the gap (remaining songs slide down).
- **PURGE PHRASE / PURGE CHAIN** — blank phrases / chains **not reachable** from the SONG, so they
  drop out of the next save. Acts on the **working** song (save afterwards to bank it). The
  header shows **`FREED nn`**. They never renumber the rest, so nothing
  in your song breaks.

A refused save (directory or SRAM full) shows **FULL** by the FREE meter. SAVE freezes the
working snapshot, checksums those exact bytes, writes and reads back the payload, and only then
makes its directory entry valid. **CHECKSUM BAD** means LOAD rejected a damaged or malformed
song; the current working song remains untouched. A fresh cart is formatted on first boot. On a
real cart with a battery, SAVE persists instantly; in an emulator the `.sav` is usually written
when you quit, so save in genmddj **then** close the emulator normally.

---

## 12. Options

Settings that belong to the **machine**, not the song (they persist in SRAM):

- **VID** — video region: **AUTO** (default, auto-detect at boot), **PAL**, or **NTSC**.
  Affects tuning and tempo math.
- **SYNC** — clock sync mode, plus **MIDI note takeover** (§13).
- **PALETTE** — UI colour scheme.
- **CLONE** — **SLIM** or **DEEP**, how a SONG chain clones (§4).
- **AUDITION** — note-entry prelisten on PHRASE/INSTR, **ON** by default (§2).

---

## 13. Syncing to other gear

genmddj can lock its tempo to another machine over **controller port 2**, using the same
2-bit wire protocol as SMSGGDJ — so it can cross-sync with another genmddj, an SMSGGDJ /
GGDJ, or analog-clock gear. Set it on **OPTIONS → SYNC**:

- **OFF** — no sync (default).
- **OUT** — this unit is the **master**; it sends one clock per row while playing. A unit set
  to **IN** locks to it at any tempo. (Hardware-tested two-MD OUT→IN.)
- **PULSE** — a simple analog pulse for Volca / Pocket Operator gear.
- **IN** — **follow** an OUT master (one row per clock). Press **Start** or **C+B** and
  it waits — the top bar shows **WAIT** — until the clock starts, then locks on. While
  following, the master drives the timing (your groove is ignored, restored when you leave IN).
- **IN24** — follow a **24-PPQN** source (e.g. the **smsggdj-link-esp32** Ableton Link
  bridge); same WAIT-then-lock behaviour.
- **MIDI TAKEOVER** — an external MIDI keyboard / DAW plays the ten voices live through the
  ESP32-S3 bridge (this is note input, **not** a clock — see below).

Cross-sync uses the identical wire protocol both ways: genmddj `OUT` ↔ SMSGGDJ `IN`, and
either unit's `IN24` follows the Link bridge.

### MIDI note takeover (SYNC = MIDI TAKEOVER)

With **SYNC = MIDI TAKEOVER**, genmddj becomes a **10-voice MIDI sound module**: the sequencer steps
aside and an external MIDI keyboard or DAW plays the chip voices live, through the
**ESP32-S3 link bridge** (the same 3-wire controller-port link the clock sync uses). Keep the
transport **stopped** — takeover runs on its own. *(Hardware-verified on a Mega Drive 2; the
sibling SMSGGDJ plays over the identical bridge and protocol.)*

**Channels map 1:1 onto the console voices** — the first ten MIDI channels drive the ten
voices in order (channels 11–16 are ignored):

| MIDI channel | Console voice | Type |
|---|---|---|
| 1–6 | F1–F6 | FM |
| 7–9 | T1–T3 | PSG square |
| 10 | NO | PSG noise |

**The instrument is never sent over MIDI.** MIDI carries only the note (+ velocity), Program
Change, and pitch bend — no patch data. Each voice **remembers its own current instrument on
the console side**, exactly like a *sticky* version of a PHRASE row's **INSTR** column:

- On entering MIDI mode each channel is seeded to a **default instrument = its channel number
  − 1**: ch 1 → instrument `00`, ch 2 → `01`, … ch 10 → `09`. This is recomputed **every time
  you enter MIDI mode**, so it also resets any Program Changes back to the default map.
- Each incoming note plays that channel's *remembered* instrument; the note number sets the
  pitch, velocity sets the volume, pitch-bend bends it, and note-off releases the voice.

**Match the instrument type to the voice.** A voice only makes sound if the instrument's type
fits the hardware: FM voices (ch 1–6) need **FM** instruments, the square voices (ch 7–9) need
**TONE**, the noise voice (ch 10) needs **NOISE**. A fresh console loads the **all-FM factory
pool**, so out of the box **only the FM channels (1–6) sound**. To play the PSG voices, put
TONE instruments in slots `06`–`08` and a NOISE in `09` (or load a song that already has them)
— matching the default channel→instrument map.

**Program Change** picks a channel's instrument live (wire value is 0-based; most DAWs show it
1-based, so "Program 1" = PC 0 = slot `00`):

| Program Change | Selects (for that channel) |
|---|---|
| 0–31 | On-board **song-pool** instrument `00`–`1F` (just repoints — non-destructive) |
| 32–63 | A **ROM factory** patch (all FM — no use for the PSG channels) |
| 64–95 | An **SRAM library** patch |

Because Program Change also has to land on a *type-matching* instrument, the PSG channels can
only usefully Program-Change to TONE/NOISE instruments you keep in the song pool or SRAM — the
ROM factory bank is all FM.

---

## 14. Quick reference

```
MOVE          D-pad
INSERT/EDIT   B tap  /  B hold + D-pad   (L/R small, U/D big)
AUDITION      B tap on a note (PHRASE, stopped) or INSTR
PASTE         C clean double-tap
COPY          B hold + A tap
CUT/MOVE      B hold + C tap  → next B tap repeats the cut value
MINT/CLONE    B double-tap on a SONG chain# / CHAIN phrase#
BLOCK SELECT  A hold + B tap  → D-pad extend, B copy, A cut, C cancel
SONG GAP      A hold, Start tap           (experimental; empty cell/selection)
SONG INSERT   C hold, Start tap           (experimental; copied SONG block)
CHANNEL       A hold + Left/Right        (CHAIN / PHRASE)
FLIP/PAGE     A hold + Up/Down           (phrase / chain / SONG page)
SCREENS       C hold + D-pad
PLAY FROM HERE  C + B                    (solo the current screen)
PLAY SONG     Start                      (SONG/LIVE: cursor row)
SYNC WAIT     Start or C + B             (SYNC IN / IN24)
```

```
SCREEN MAP
   OPTIONS  PROJECT                   WAVE
   SONG     CHAIN    PHRASE   INSTR    TABLE
   FILES    GROOVE            FM LFO   ECHO

VOICES   F1 F2 F3 F4 F5 F6   (FM; F6 also hosts samples/wavetables)
         T1 T2 T3            (PSG square)
         NO                  (PSG noise / drums)
```

## 15. The companion tools (`user-tools/`)

A suite of **browser tools** (just open the `.html` — no install) for getting music and
sounds into genmddj and customising the ROM. They move data between a handful of file types:

```
FILE TYPES
  .bin       a genmddj ROM (what you flash / emulate)
  .gmdj      one song (this suite's song container)
  .srm/.sav  a cartridge save (config + instrument bank + up to 32 songs)
  .gmi       one instrument (a YM2612 patch)        .genkit  one sample drum kit
  .wav  a sample   .vgm  a game chip-log   .als/.mid/MML  music sources   .adv  an Ableton Operator patch
```

```
CUSTOMISE THE ROM      (drop a .bin, edit, export a re-checksummed .bin)

   .gmi .tfi .vgi .adv .vgm ──► instrument patcher ─┐
   .wav .genkit ─────────────► kit patcher ─────────┤
                                palette patcher ─────┼──►  patched .bin ──►  flashcart / emulator
                                font patcher ────────┤
   .gmdj  (or .bin defaults) ─► wave editor ─────────┘


MAKE & MANAGE SONGS / SAVES

   .als .mid / MML ──► als2genmddj ──► .gmdj ──┐
                                               ├──► save tool ──► .srm/.sav ──► flashcart / emulator
   .gmi ──► bank editor ──► instrument bank ───┘        │
                                                        └─ de-re-interleaver:  EverDrive 64K ⇄ 32K logical
```

Each tool — what it does · **in** → **out**:

- **palette patcher** — recolour the 8 UI palettes (picks snap to legal Sega colours).
  **a `.bin`** → a patched **`.bin`**.
- **font patcher** — redraw the 8×8 UI font (96 glyphs + an auto-derived inverse set; system-font
  import). **a `.bin`** (or a system font) → a patched **`.bin`**, or **`font.bin`** for a build bake.
- **instrument patcher** — edit, **audition** (a register-level OPN2 piano), convert, and rip the 32
  FM patches. **a `.bin`, or `.gmi`/`.tfi`/`.vgi`/`.adv`, or a `.vgm`/`.vgz` game log** → a patched
  **`.bin`**, or **`.gmi`/`.tfi`/`.vgi`/`.adv`**.
- **kit / sample patcher** — build sample drum kits (per-pad trim / gain / tanh / fade; drag `.wav`s
  onto pads). **a `.bin`, `.wav` files, or a `.genkit`** → a patched **`.bin`**, a **`.genkit`**, or **`.wav`**.
- **wave editor** — draw the 16 wavetables (canvas, presets, or an `f(x)=` expression). **a `.bin`**
  (the factory defaults every NEW song uses) **or a `.gmdj`** (one song's waves) → the same, edited.
- **save tool** — extract songs from a cart save, edit config (palette / video / sync), keep the
  instrument bank, and build a fresh save. **a `.srm`/`.sav` and/or `.gmdj` songs** → a 32 KB (1-song)
  or 64 KB (3-song) **`.srm`/`.sav`**, plus extracted **`.gmdj`** songs.
- **bank editor** — manage the 32-slot SRAM instrument library (shared across songs). **a `.srm`/`.sav`
  + `.gmi` per slot** → the save with its bank rewritten (songs/config untouched).
- **de-re-interleaver** — convert a save between EverDrive's 64 KB odd-byte layout and the 32 KB
  logical layout. **a `.srm`** → the converted **`.srm`**.
- **als2genmddj** — get music in and out: Ableton **`.als`** & MIDI **`.mid`** ⇄ **`.gmdj`**, **MML
  text** ⇄ **`.gmdj`**, and one Ableton Operator **`.adv`** ⇄ a **`.gmi`** instrument. Includes a song viewer.
- **build-time bakers** (run by `make`, not in the browser) — the factory instruments, samples, note
  tables, font, and default palettes/waves are baked from source; edit the source files and rebuild.

Full detail (formats, the conversion maths, the marker-locator scheme) is in
[`user-tools/README.md`](user-tools/README.md), `PRESETS.md`, `PALETTE.md`, and `ALS.md`.

Have fun. Save often.
