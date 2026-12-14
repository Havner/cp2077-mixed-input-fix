# RE notes — Cyberpunk 2077 input device switching (2.31)

Reverse-engineering record behind MixedInputFix, kept chronological (each
section documents what was known at that point; later sections supersede
earlier ones). Static analysis of `Cyberpunk2077.exe` (GOG 2.31, exe dated
2025-10-05) done with python + capstone/pefile — the analysis scripts and
recipes live in `tools/`. Goal: find and suppress the KBM<->PAD active-device
flip that causes input hint flicker and (after 20m-1h) the mixed-input freeze
(see bug.md).

## The device-switch machinery (all VAs for 2.31)

Central object: an **input device manager** (exact RTTI name unknown; lives inside
the input system, obtained via handle at `manager+0x98`-adjacent getters).
Layout (partial):

| offset | meaning |
|--------|---------|
| +0x50  | ptr to owner (leads to BlackboardSystem via +0xC0) |
| +0x98  | `Handle<InputDevice>` current device |
| +0xC0  | per-device table (0x68-stride records; +0x38 id, +0x3C active flag) |
| +0xCC  | device count |
| +0x320 | listener/settings object (+0x1E8 flag feeds Scheme calc; vtbl+0x1B8 = OnInputSystemEvent) |
| +0x344 | "ready" flag (blackboard IDs resolved) |
| +0x360 | spinlock |

Device object: `+0xA4` = uint32 script enum `InputDevice { KBM=0, PAD=1 }`.
Device-change tracker (same/related object): `+0xF0` 0x20-byte change record,
`+0x110` "changed this frame" bool.

Key functions:

| VA (2.31) | addr-lib hash | role |
|-----------|---------------|------|
| `0x1401059ac` | **2236947577** | **OnDeviceActivated(this, DeviceDesc*, bool active)** — updates device table, sets current device (+0x98), calls blackboard updater. THE flip point. NOTE: 2nd arg is a pointer to a 0x18-byte POD descriptor (IDs), NOT a handle/object ptr — deref of desc[0] as pointer crashes. The device *object* comes from the device table record (+0x18) inside SetCurrentDevice. |
| `0x140105a8c` | (offset 0001:00104a8c) | UpdateDeviceSchemeBlackboard — GetUint/SetUint InputSchemes.Device (+ Scheme) only on change |
| `0x140105328` | — | InitDeviceBlackboard — force-writes Device/Scheme/3rd field + InitializedInputHintManagerList variant |
| `0x140105bc8` | — | SetCurrentDevice (only called from OnDeviceActivated + its cold path) |
| `0x140107930` | — | GetCurrentDeviceHandle(out, &this->0x98) |
| `0x14010586c` | — | DeviceToScriptEnum: returns device->0xA4 |
| `0x140106160` | — | DeviceToIndex |
| `0x14010654c` | — | input system per-frame Update: iterates connect/disconnect/activated lists, dispatches device-change event via listener vtbl+0x1B8 when tracker flag (+0x110) set |
| `0x14060d1ec` | — | IBlackboard::SetUint(this, BlackboardID*, uint32*, bool forceFire) |
| `0x14060d288` | — | IBlackboard::GetUint |
| `0x1425e586c` | — | writes 4th InputSchemes field; on equal value force-fires listeners (vtbl+0x158) |
| `0x1425ed160` | — | settings setter: writes listener+0x1E8 flag then UpdateDeviceSchemeBlackboard |

Blackboard ID globals (.data, resolved at runtime):
`0x143472D50` = InputSchemes blackboard ID, `0x143472D38` = Device field,
`0x143472D30` = Scheme field, `0x143472D40` = 4th field, `0x143472D48` = variant
(InitializedInputHintManagerList).

CName interning helpers: "InputSchemes" `0x141893c50`, "Device" `0x1418d61a0`,
"Scheme" `0x1418ca86c` (all callers are the giant native blackboard-def bootstrap
`0x140824108..0x14082f593` — dead end for finding writers, they use cached IDs).

Useful anchors: `inkSystem::ProcessInputEvents` = addr-lib hash 673454961
(VA 0x14039bb18); IK_MouseX/Y/Z = 228/229/230; pad keys ~130..155 (IK_Pad_Last=155).
"SetUint" RTTI registration string at `0x142e8b3d0` → script thunk `0x14130fa58` →
impl `0x14060d1ec` (found via rip-ref numpy scan; CName imm64 search: fnv1a64).

## The hint-icon authority (v0.6 findings, re-verified 2026-07-19)

The visible button-hint flicker is driven by NEITHER of the above. Verified chain:
`inkInputDisplayController::SetInputAction` thunk (`0x1412a2a50`, via RTTI string
"SetInputAction" @ 0x142e86a68 -> registration 0x141860de4) stores the action
CName at controller+0x128 and calls the icon refresh `0x1404a3090`
(**addr-lib hash 4042789608**). The refresh reads:

```
rcx = *[0x143495C70]        ; InkSystem singleton
rdi = [rcx + 0x210]         ; hint/input manager object
r12d = [rdi + 0x1e0]        ; current device, input::EInputDevice
cmp r12d, 1                 ; KBD_MOUSE == 1, pads are 2..9
```

`[[InkSystem]+0x210]+0x1E0` is the single authority for hint icons. Its writer
was not isolated statically (offset +0x1E0 too common; likely a method of the
manager reached per input event). Failed attempts (documented so they are not
repeated): game-side OnDeviceActivated sticky (never fires during flicker);
ink pointer-mode switch 0x14039b390 hash 1690311569 suppression (kills cursor
for ALL devices - it manages pointer objects, runs ~90/s, boot value 0 is
"uninitialized" not "pad mode"; and hints still flickered while fully no-op'd).

## The fix (MixedInputFix plugin)

This plugin's v0.6 "device latch": hooks the hint icon refresh (hash
4042789608) and ProcessInputEvents (hash 673454961). Reads
`[[InkSystem]+0x210]+0x1E0`; remembers the last gamepad value (2..9) seen there;
whenever it reads KBD_MOUSE(1) and a pad is known, writes the pad value back
(before every hint refresh + once per UI input pump). Vanilla until a pad is
used.

Hard-learned: the game's CrashReporter reacts to first-chance access violations,
so even SEH-guarded probing of unmapped addresses kills the process — never rely
on guarded reads of untrusted pointers inside the game.

Build and install: see README.md.

**Confirmed working** (short menu test): log shows boot field=1 (KBM,
untouched), first gamepad input (a Steam Controller) sets field=5 (XINPUT_PAD,
memorized), then every mouse event flips 5->1 and is restored before icon
resolution ("restored pad device 5 over KBM"). Button hints stopped flickering
entirely; mouse cursor still appears/hides on device switch (vanilla
pointer-mode machinery, deliberately untouched).

Caveat for the freeze prognosis: the underlying writer still flips the field per
mouse event and its change-notification still fires (hint refreshes still run,
they just resolve to unchanged icons). If freeze accumulation is per *visible*
hint change -> fixed; if per *notification* -> may persist. If it persists, next
step: find the field's writer at runtime (hardware watchpoint on
[[InkSystem]+0x210]+0x1E0, log RIP) and silence the notification itself.

Verification (v0.6): `red4ext\logs\mixedinputfix-*.log` shows
"v0.6 device latch active"; after first pad input, "hint device 1 -> N" then
"restored pad device N over KBM" lines while hints stay on gamepad.

## The field's writer (v0.8 findings, 2026-07-19)

The v0.7 watchpoint diagnostic (one menu session, 2026-07-19 13:01) captured a
single writer RIP for both flip directions: `exe+0x269a54` = the instruction
after `mov [rcx+0x1e0], edi` at `0x140269a4e`, inside the InkSystem method
**`0x140269954`** (offset `0001:00268954`, addr-lib hash **3719303744**).
Anatomy (signature: `void (InkSystem* this)`):

```
provider = [this+0x300]            ; device state provider, bail if null
id  = provider->vtbl[+0x220]()     ; physical device id (rbp), -1 = none
val = provider->vtbl[+0x218]()     ; input::EInputDevice value (edi)
if id == [this+0x310] && val == [mgr+0x1E0]: return      ; edge detection
if [this+0x310] != -1:             ; handle-check branch: for some new-device
    ...                            ;   types sets [this+0x318]=1 and returns
[this+0x310] = id; [this+0x318] = 0
broadcast id  -> listeners at this+0x10   (0x140bdcb8c)
if [mgr+0x1E0] != val:
    [mgr+0x1E0] = val
    broadcast val -> listeners at mgr+0x30 (0x140caab14)   ; the hint hide/churn
```

Both broadcast helpers are plain listener-array iterations (lock + 0x38-stride
callback records). Single call site: `0x140269860`, a device poller (NOT
per-frame, as first assumed: it only runs on device-changing input events -
see "Runtime mode switching" below) that derives the same device value itself (`[this+0xC0]` record, classification via
`0x1404a4de8`, else default KBM) and propagates its own isKBM bool via
`0x14026984c` *before* calling the writer — so cursor-related machinery does
not depend on the writer running. Confirmed independently: .text byte-writes
to the pointer-mode cursor flag `InkSystem+0x28A` exist only at `0x14039b7a1`
inside the pointer-mode fn `0x14039b390` (which reads none of
`+0x300/+0x310/+0x318/mgr+0x1E0`) and in a small standalone setter
`0x140268b64` (`SetCursorFlag(this, bool)`, writes +0x289/+0x28A — likely the
target of the caller's isKBM propagation chain; found later by the improved
`tools/storescan.py`, the original narrower scan missed it). Neither reads
the suppressed state, hence skipping the writer wholesale is cursor-safe.

v0.8 = hook hash 3719303744; recompute `val` via the same `vtbl+0x218` vcall;
pads 2..9 pass through (and are remembered), KBM after a known pad returns
without calling the original (no write, no broadcasts). v0.6 latch kept as
`[fallback:...]`-logged watchdog for other writers (session init etc.).
Double-call safety of the vcall (the detour calls it once, the original then
calls it again in pass-through) was later verified: the getter is pure — see
the observer-run section.

## The contextual-hints layout flicker (v0.9 findings, 2026-07-19)

v0.8 test feedback: everything fixed except the bottom-right contextual HUD
hints widget (crouch/dodge/shoot), which kept flickering between its two
*layout* variants (KBM vs pad — combos differ per device) while showing pad
icons in both. Root cause found in the vanilla game scripts, decompiled with
the redscript decompiler (not included in this repo; more complete than the
REDmod source dump):

- The widget's hints are pushed by the PSM input-context transitions
  (`cyberpunk\player\psm\inputContextTransitions.swift`,
  `InputContextTransitionEvents` and subclasses, `Show*/Remove*InputHints`).
- `ConsumeControllerChange()` (line ~616) polls the native
  `GameObject::PlayerLastUsedKBM()` each update; any flip sets
  `m_hasControllerChanged`, which re-enters the active base context and
  re-pushes the entire hint set → the visible layout flicker. The pushed hint
  *contents* also branch on `PlayerLastUsedKBM()` (lines ~272/392), so a
  script-only patch of the trigger could strand a stale KBM layout.
- `PlayerLastUsedKBM` is a **virtual** native (`GameObject` vfunc, thunk does
  `call [vtbl+0x210]`), so the impl is class-dependent — but every flickering
  consumer is redscript, and all script calls go through the single
  registered native handler found via recipe 1: name string `0x142c1a840` →
  registration `0x1410864d4` → handler **`0x1404d70e8`** (offset
  `0001:004d60e8`, addr-lib hash **1037639234**), single rip-ref (unique to
  this function). Handler shape: `(context, frame, out bool*, rtti)`, result
  byte written through r8 if non-null.

Sibling natives (same recipe, v0.9.1): `PlayerLastUsedPad` handler
`0x14188e878` (offset `0001:0188d878`, hash **1291656829**, vcall
`[vtbl+0x208]`) — forced true after pad use; `PlayerLastUsedPS5Pad` handler
`0x141cad8d0` (offset `0001:01cac8d0`, hash **2647269205**) — its body is
`GetLastUsedDevice vcall [vtbl+0x218] == 9 (PROSPERO)`, so we force
`lastPad == 9`. The vtbl triple +0x208/+0x210/+0x218 = Pad/KBM/device-enum
GameObject vfuncs.

v0.9 = hook the handler, call original, force `*out = false` once
`g_lastPadDevice != 0`. This makes ALL script device checks sticky-pad
(hint layouts, shards/codex layout, car-color-picker navigation, crouch
toggle nuances in locomotionTransitions.swift:2317) — consistent with the
mod's sticky-gamepad premise; native engine callers don't use the handler.
Related script symbols if ever needed again: `InputSchemesDef` blackboard
(`Device`, `Scheme`, `IsKeyboardConnected`, `InitializedInputHintManagerList`),
`OnInputSchemeUpdated` (scheme, not device), native widget controller
`InputHintManagerGameController`.

## Known side effect: menu shortcut keys in controller mode (2026-07-22)

Reported on Nexus as "MAP BUTTON BUG" (closed *not a bug*): with the plugin in
`controller` mode, tapping M/J/P/K/I no longer opens map/journal/perks/
crafting/inventory. Holding M still opens the map; the other four do nothing at
all. This is inherent to pinning, not a defect — but the *why* is worth writing
down, because the report will recur.

The gate is `inGameMenuGameController.swift:225-234`:

```swift
isPlayerLastUsedKBM = this.GetPlayerControlledObject().PlayerLastUsedKBM();
if HOLD_COMPLETE && !isPlayerLastUsedKBM || BUTTON_RELEASED && isPlayerLastUsedKBM {
    if OpenMapMenu | OpenJournalMenu | OpenPerksMenu | OpenInventoryMenu { OpenShortcutMenu(...) }
    else if OpenCraftingMenu { TryOpenCraftingMenu(...) }
```

Pinning forces `PlayerLastUsedKBM()` false, so only the hold branch survives.
Two facts from the game's own input config explain the rest:

- `r6/config/inputUserMappings.xml:267-296` — `OpenHubMenu` **and**
  `OpenMapMenu` are both bound to `IK_Pad_Start` (and `IK_PS4_TOUCH_PRESS`).
  That shared physical button is the entire reason the device check exists:
  tap = hub menu, hold = map. Scripts have no per-event device information
  (`ListenerAction` exposes only `GetName`/`GetType`/`GetValue`/
  `IsButtonJustPressed`/`IsButtonJustReleased`/`IsAction` — verified across all
  277 call sites), so the last-used-device flag *is* the disambiguation
  mechanism. Journal/perks/crafting/inventory are keyboard-only (`IK_J`/`IK_P`/
  `IK_K`/`IK_I`, no pad binding at all).
- `r6/config/inputContexts.xml:1436` and `:2196+` — of the five actions, only
  `OpenMapMenu` declares a `<hold timeout="0.4">` and lists
  `BUTTON_HOLD_COMPLETE` in its `acceptedEvents`; the others accept
  `BUTTON_PRESSED`/`BUTTON_RELEASED` only. They therefore **cannot emit a hold
  event under any circumstances**, so when pinned both branches are unreachable
  and they are dead on tap and on hold alike.

That second point is arguably a latent CDPR bug the plugin merely exposes: the
script assumes every action in that list has a working hold path, and four of
them do not. Vanilla hides it because `isKBM` flips true the moment the
keyboard is touched, so the RELEASED branch always covers those four.

Fixing this belongs in a **companion redscript mod**, not here — it is a
preference change, needs a redscript dependency, and touching game scripts is
outside this plugin's native-only design. Sketch, if it is ever built:
`@wrapMethod(gameuiInGameMenuGameController) OnAction`, purely additive (the
vanilla RELEASED branch never fires while pinned), guarded by
`if !PlayerLastUsedKBM()` so it stays inert in `kbm` mode and unpinned vanilla.
Journal/perks/inventory/crafting can open on `BUTTON_RELEASED` unconditionally
— no pad binding and no possible hold event means no double-fire risk. The map
is the only ambiguous case: `OpenMapMenu` does accept `BUTTON_RELEASED` and
Start is bound to it, so an unconditional handler would open hub *and* map on
every Start tap. Discriminator that needs no device info: a pad Start press
fires `OpenHubMenu` and `OpenMapMenu` together, whereas `IK_M` fires only
`OpenMapMenu` — so defer the open briefly (the pattern already used at
`:217 DelayedHandleQuickLoad`) and cancel if `OpenHubMenu` arrived in the same
input frame, or if `HOLD_COMPLETE` already fired this press cycle. The
same-frame coincidence is inferred from the binding table and should be
confirmed with a small logging redscript before relying on it.

## Known issue: crouch/dodge loss under simultaneous dual-device input (vanilla, 2026-07-24)

Reported on Nexus for `kbm` mode: with an analog stick used for movement while
KBM is the primary device, crouch and dodge become unreliable (character stuck
crouched, or failing to crouch/dodge at all), which makes `kbm` mode largely
unusable. The mirror exists in `controller` mode: moving the mouse to look
around while on a gamepad makes the crouch button do nothing until the mouse
stops.

**It is a vanilla bug**, reproduced identically with the plugin disabled
(`enabled=false`), and it is confined to crouch/dodge (and, in some layouts,
scan/quickmelee) — every other action taps fine from one device while the other
streams analog input. So it is neither the scripts nor the pin: the crouch/dodge
PSM enter-conditions gate purely on action states
(`IsActionJustTapped(n"ToggleCrouch")` / `IsActionJustPressed(n"Crouch")` /
`IsActionJustTapped(n"Dodge")`, `locomotionTransitions.swift:622-651`), whose
only device branch is `PlayerLastUsedKBM()` (already pinned) plus the
`InputSchemes.Scheme` *preference* (LEGACY/AGILE/ALTERNATIVE, `orphans.swift:3131`,
constant during play).

### What the probe showed

Diagnostic: a redscript `PlayerPuppet.OnAction` listener (`@wrapMethod`, registered
via `OnGameAttached`) logging name/type/value/JustPressed/JustReleased for
Crouch/ToggleCrouch/Dodge/Dodge{Forward,Back,Left,Right}/QuickMelee/Jump. Kept
out of the shipped mod.

- **Controller mode, Alternative layout, mouse flood.** Baseline: R3 →
  `ToggleCrouch`, B → `Dodge` (the Alternative overlay). Under flood: R3 emits
  **`QuickMelee`** (its Legacy/base position) and B emits `ToggleCrouch` **and**
  `Dodge` together (the merged base binding). Press *and* release both arrive
  cleanly — nothing is dropped; the pad has simply been **re-layered** off the
  selected overlay onto the default layer.
- **KBM mode, stick flood.** The KBM crouch key delivers `PRESSED` but the
  matching `RELEASED` is withheld until a context teardown (`RELEASE_ALL`,
  `inputContexts.xml:1367`) flushes it seconds later — the action latches held.
  The binding is present in the default layer, so this is a lost *edge*, not a
  missing binding. Layout changes the outcome: LEGACY crouches but will not
  dodge (native double-tap), ALTERNATIVE does both — and even after the KBM keys
  are added to every layout's variant, LEGACY dodge still fails.

### Mechanism (as far as we tracked it)

The button->action mapping is resolved in **layers**: the default layer alone
for KBM, or the default layer plus **one** selected controller layout
(Legacy/Agile/Alternative) for a gamepad. The plugin pins the UI / last-used
device (the InkSystem field and the `PlayerLastUsed*` natives) but **not** this
mapping resolver — which is why the bug is identical with the plugin on or off.
When the non-pinned device streams input the resolver re-layers, and any binding
that lived only in the momentarily-inactive layer — or its release edge — is
lost.

The controller layouts additionally behave **differently at the native level**:
the same KBM `ToggleCrouch` key emitted a `HOLD_COMPLETE` under one layout and
not another, even though `inputContexts.xml` contains no `<hold>` for
`ToggleCrouch` (only for `Crouch`, `:1385`) and draws no per-layout distinction.
So the per-scheme modifier behaviour (LEGACY's tap/double-tap merge vs
ALTERNATIVE's two straight single-press buttons) is applied *above* the base XML
— native, or a scheme definition we did not locate. This layer-dependent native
step was the remaining unknown; the quickmelee test below narrows it to a generic
per-button tap/hold arbitration (auto-engaged whenever one physical button hosts
both a tap and a hold action), so the layout's only role is deciding which
buttons are double-mapped. The workaround sidesteps it either way.

### Workaround (kbm mode) and why it works

Set the controller layout to **Alternative**, and in `inputUserMappings.xml` add
the player's keyboard crouch key to `ToggleCrouch_Button_Alternative` and
`Dive_Button_Alternative`, and their dodge key to `Dodge_Button_Alternative`.
Two independent reasons it holds up:

- Alternative puts crouch and dodge on **separate single-press buttons** (R3 and
  B), so there is no tap/hold/double-tap classifier to corrupt — the same
  single-edge shape KBM already uses. LEGACY/AGILE keep them merged on one
  button and stay broken regardless of bindings.
- The flood reverts to the selected scheme's (pad-only) variant, so a KBM key
  not listed there loses its release edge; listing it there keeps it alive.

The mirror fix for `controller` mode (crouch on R3 dying under mouse-look) is the
analogous edit in the reverted-to default layer, and is **confirmed** (2026-07-24):
point the default `ToggleCrouch_Button` and `Dive_Button` at `IK_Pad_RightThumb`
and `QuickMelee_Button` at `IK_Pad_LeftShoulder` — i.e. make the default pad
layout mirror Alternative, so crouch/dodge land on separate single-press buttons
(Dodge is already on B, so it needs no change). With that, R3 crouches while the
mouse floods. It is a heavier edit than the kbm workaround — it rewrites the base
controller layout rather than one variant — so it is left to individual setups
rather than shipped. A true fix for either side would need a native hook holding
the pinned device's mapping layer applied while the other device streams, which
is outside this plugin's native-only, UI-pinning scope.

Residual, and the cleanest confirmation of the mechanism: Alternative frees the
crouch/dodge buttons by merging **quickmelee + scan** onto LeftShoulder (tap =
quickmelee via `IsActionJustTapped(n"QuickMelee")`, `weaponTransitions.swift:1191`,
whose `CanQuickMelee` has no device gate; hold = `VisionHold`,
`inputContexts.xml:1413`). Under mouse flood the probe logs `QuickMelee`
PRESSED/RELEASED **identically to the non-flood case** — the raw edges are intact
— yet no quickmelee fires and scan wins every time. Commenting the scan binding
off LeftShoulder (leaving quickmelee alone on the button) makes quickmelee fire
under flood again. So the casualty is not `IsActionJustTapped` in the abstract,
and there is nothing quickmelee-specific in native: it is a **generic per-button
tap-vs-hold arbitration the engine auto-engages only when one physical button
hosts both a tap action and a hold action** (here quickmelee-tap +
`VisionHold`-hold). That arbitration collapses to the hold side under flood (scan
wins); a button carrying a single action needs no arbitration and its tap
survives — which is exactly why Alternative's *separated* crouch/dodge work while
its still-merged quickmelee/scan does not, and what the "per-layout native step"
above really reduces to. Not separately fixable in Alternative — un-merging
quickmelee would need its own dedicated single-press button, which is exactly the
button Alternative spent to split crouch/dodge; a controller has no spare for all
four. The scheme only lets you choose which pair eats the arbitration.

### Game 2.5: lost release edges, and the on-press workaround (2026-10-27)

With the workaround above in place, 2.5 regressed: in `controller` mode pad
dodge (B) stops responding while the mouse streams (here gyro-to-mouse while
aiming), recovering a moment after the mouse stops; toggle crouch (R3) fails
the same way, less consistently; `kbm` mode mirrors it with the stick + C /
LControl. The scripts are not the cause: `DodgeDecisions` / `WantsToDodge`
(`locomotionTransitions.script:2737` / `:322`) are unchanged from 2.31 apart
from an additive Switch-only `IsPatternJustActivated` alternative, and no
device-dependent logic was added on that path.

A probe on `DodgeDecisions` and `CrouchDecisions` (their `OnAction` listener
plus `EnterCondition` / `ToStand`) shows the mechanism:

- Pad only: `PRESSED`, `RELEASED` ~0.06-0.12 s later, `IsActionJustTapped`
  true on the release frame, the action fires.
- Under the flood: **every press reaches the script listener, no release
  does.** Dodge: ~25 `PRESSED` over 7 s with no `RELEASED` in between,
  `GetActionValue` stuck at 1, `IsActionJustTapped` never true. Same for
  `ToggleCrouch`, and in `kbm` mode with the stick. The one `RELEASED` arrives
  after the flood stops, far too late to count as a tap. Move input
  (`IsMoveInputConsiderable`, `MoveX`/`MoveY`) is unaffected.
- `IsActionJustPressed` is no substitute: with the action latched at 1 it is
  false for every press after the first. `IsActionJustHeld` never fires for
  `ToggleCrouch` (no `<hold>` declared for it).

So it is the same lost-release edge as the 2.31 `kbm`-mode observation above,
now hitting the pad too. Both actions trigger only on a tap: dodge in
`WantsToDodge` (`:352`), toggle crouch in every consumer -
`UpdateInputToggles` (`:752`), `CheckCrouchEnterCondition` (`:781`),
`CrouchEnterCondition` / `CrouchExitCondition` (`:804` / `:820`),
`CrouchSprintDecisions.ToCrouch` (`:1750`), `SlideDecisions.ToStand`
(`:2490`).

**Workaround: `mods/MixedInputCrouchDodgeWorkaround.reds` (experimental).** A `PlayerPuppet`
input listener records the `PRESSED` edges, which do survive, and turns each
into a one-frame "just pressed" keyed on `GameInstance.GetFrameNumber` (engine
time as a `Float` has only 1/16 s resolution at typical uptimes, too coarse to
tell frames apart). It is true for every caller during the first frame that
asks after the press - the same shape as a native tap, so all consumers agree
and vanilla's transition order survives (sprint -> slide still beats sprint ->
crouch). Each tap consumer listed above is replaced with its 2.5 body, only the
tap swapped for the press; the late release then means nothing. Alternative
layout only: there both buttons carry a single action, so a press is
unambiguous.

Approaches tried and dropped on the way: acting on the press in one decision
only (a crouch transition then beats slide out of sprint, and the vanilla tap
on the release toggles straight back elsewhere), and acting only once a press
has gone 0.3 s without a release (works, but the delay is clearly felt).

Open: in `controller` mode the audio crackles while the mouse floods; not
observed in `kbm` mode with the stick. Not investigated. Other players report
crackling with mixed input on a PS5 controller, so it is probably an engine
issue with dual-device input rather than something these script changes cause.

## Porting to a new game patch

Since 2026-12-14 the plugin supports exactly one game build per release
(decision after the 2.51 port: every patch so far needed real porting work,
and the old per-version table + runtime offset sampling never saved one).
`Query()` declares the exact exe file version (`MIF_GAME_FILEVER`), so RED4ext
skips the plugin on any other build. Everything build-specific is in the
"Game binding" section at the top of `src/main.cpp`. Per patch:

1. **Update the RED4ext.SDK submodule and the exe path** in `tools/cp77.py`.
2. **Hashes still resolve** (check with a Python lookup in
   `cyberpunk2077_addresses.json`; Select-String on the 134 MB file is far
   too slow). A missing hash means RED4ext's resolver dialog and a dead game.
   Current: InkSystem instance 2635337807, hint refresh 4042789608,
   ProcessInputEvents 673454961, device poller 2711228681, PlayerLastUsed
   KBM/Pad/PS5Pad handlers 1037639234/1291656829/2647269205 (re-find via
   recipe 1 from the name strings), plus the script-API construction hashes
   (rtti::Function ctor 3595897725, CGlobalFunction vtable 3637513294,
   registration counter 4107604748, SDK OpcodeHandlers). **Also check every
   SDK hash compiled into the DLL** (scan the DLL for the values in the SDK's
   `Detail/AddressHashes.hpp`): 2.51 broke `CGlobalFunction_ctor` that way.
3. **The writer**: dumpfunc.py the poller (or, if it vanished, find the code
   that stores `[mgr+field]` after two provider vcalls — see "2.51 port").
   If it is a function again, a plain detour is simpler than the block hook.
   If still inlined: new `WriterBlock_Off`, regenerate `WriterSig` with
   `tools/mksig.py` (block + the 2 exit instructions, ≥5 bytes), re-check that
   nothing branches into the overwritten bytes, that volatile registers are
   dead at both sites, and that the frame layout (`.pdata` unwind codes)
   still matches `writer_inline.asm`.
4. **Struct offsets** (all visible in the writer block): `InkSystem+0x210` ->
   manager, `manager+0x1F8` -> the field (input::EInputDevice, KBD_MOUSE=1,
   pads 2..9), `InkSystem+0x300` -> device provider, `vtbl+0x228` -> value
   getter. Cross-check the field with the hint refresh
   (`mov r12d,[rdi+OFF]; cmp r12d,1`).
5. **Enum values**: input::EInputDevice from RED4ext.SDK
   `Scripting/Natives/Generated/input/EInputDevice.hpp`.
6. **Bump `MIF_GAME_FILEVER` and `GameLabel`**, rebuild, test in game
   (verbose log: banner, suppressions, a script-API mode switch, clean exit
   summary).

The `.diag` watchpoint (README) finds the field's writer RIPs when static
analysis gets stuck.

(The entries below are the historical record; until 2026-12-14 the plugin
had a per-version `kBindings` table with a sampled fallback for unknown
builds.)

**2.5 port (2026-10-26, file version 3.0.88.46235).** All seven hashes still
resolved; the 2.31 offsets failed fallback verification (0/10 in range). The
writer (now `0x140190a80`) is instruction-for-instruction the same shape with
two moved displacements: field `mgr+0x1E0 -> +0x1F8`, provider vfuncs shifted
by 0x10 (id getter `+0x220 -> +0x230`, value getter `+0x218 -> +0x228`);
`+0x210`/`+0x300`/`+0x310`/`+0x318` unchanged. The hint refresh (`0x140787680`)
confirms `mov r12d,[rdi+0x1f8]; cmp r12d,1`. The three script thunks keep their
`(ctx, frame, out*, rtti)` shape (PS5 still `== 9`). Enum gained
`NINTENDO_TOUCH = 10` (EID_COUNT 11) — Switch 2 only, left outside the pad
range. Fastest re-derivation: dumpfunc.py the *writer* — one function shows
all four offsets.

**2.51 port (2026-12-14, file version 3.0.88.65183): the writer was inlined.**
Hash 3719303744 is gone from the address library and RED4ext terminates the
game at load (the resolver dialog, before any fail-soft logic of ours runs).
Six other hashes still resolve. The writer no longer exists as a function: the
compiler inlined it into its only caller, the device poller
(`0x14396d030`, hash **2711228681**, entry `mov r11,rsp; push rbx; sub
rsp,70h`; `.pdata` splits it into many small shrink-wrapped chunks, so walk
the contiguous ranges back to the real entry). The inlined block sits at
poller+0x25c (`0x14396d28c..0x14396d3c7`), is instruction-for-instruction the
2.5 writer, with unchanged offsets (`+0x210/+0x1F8/+0x300`, vfuncs
`+0x230/+0x228`, `+0x310/+0x318`). It loads InkSystem from the singleton
(`mov rbx,[rip+X]`) instead of taking `this`, is entered by `je` from
`0x14396d147` and by fall-through from `0x14396d287`, and every exit goes to
`0x14396d3c7` (only reached from the block). Found by scanning functions
that touch `+0x300/+0x310/+0x318` and do two `+0x2xx` vcalls (one hit with a
`[rcx+0x1f8]` store).

Hook design (src/writer_inline.asm + InlineWriter section in main.cpp): Detours
hooks at both ends of the block. Entry stub → `DeviceWriter_Detour`, then
resume the poller at the exit trampoline: the block never runs in the
poller's frame. The "original writer" (`MIF_RunInlineWriter`) builds a frame
laid out exactly like the poller's at that point (`push rbx; sub rsp,70h`,
saves rdi@60 r12@58 rsi@68 rbp@98 r15@40 r13@50 — read from the block's
chained unwind info) and jumps into the block's entry trampoline. The exit
stub recognises that frame by a cookie (`rsp ^ const` at `[rsp+28h]`, a slot
neither the block nor the unwind data uses; block scratch is
`[rsp+30h..40h)`), restores, and returns. Because the layouts match, the
game's unwind data for the block describes the synthetic frame, and the
stubs carry matching unwind codes of their own, so exception dispatch and
crash-dump stack walks stay correct. With a callable "original" again, the
disengaged per-frame PIE path works unchanged. Exit hook is attached before
the entry hook (and detached after it): once the entry is live, every
block run returns through the exit hook.

Location is by signature, not offset: the 322-byte block plus the 7
relocated exit bytes, wildcarding only the singleton rip displacement
(verified separately against hash 2635337807) and call rel32s, searched in
the first 0x800 bytes of the poller (exactly one match required). The
signature contains all five binding displacements, so on an unlisted build a
match counts as verification (Trusted, no sampling), and a mismatch disables
the fix (nothing could be sampled without the writer). Volatile registers
and flags are dead at both patch sites (the block overwrites them first; the
exit's first instructions overwrite rax/rcx).

Unchanged behaviour worth knowing: after the block the poller re-reads the
field and, when it is not KBM, re-creates the `Wwise_Motion` (haptics)
output for the device (PS5 = 9 takes a separate path). So while the field is
pinned to a pad, every poller run (every device-change event, including
suppressed ones) takes that branch. Presumably the same in earlier builds,
where the poller continued the same way after the writer call returned. Not
checked against 2.31/2.5 binaries, but tested in game 2026-12-14: no
vibration cuts while moving the mouse during pad rumble.

First in-game test of the port (2026-12-14, logs 22-17-52 and 22-22-56
verbose): `offsets:2.51/exact writer:inline`, engagement on first pad input,
510 + 768 suppressions, script-API mode switches (redscript and CET) engaging
one frame later on the writer thread (i.e. the synthetic block run through
`MIF_RunInlineWriter` and the exit hook works), `fallbackRestores=0`, clean
exit with session summary.

**2.51: script API natives (CGlobalFunction ctor inlined too).** The second
load failure was SDK hash `CGlobalFunction_ctor` (0xFA6B24D0), used by
`CGlobalFunction::Create`. Neither the psiberx fork nor WopsS SDK master has
a fix (checked 2026-12-14). The game inlines the global-native constructor
at each of its registration sites (15k calls to the base ctor), e.g.
`0x1402b8f80`: `rtti::Function::Function(this, name, name, 3)` (hash
3595897725, named in the address library), vtable `0x144416f90` (hash
3637513294), `index = counter++ + 0xFF` (counter `0x144f41bc4`, hash
4107604748), `table[index] = handler`, `[this+0xF0] = index`. The table
matters: the interpreter (`0x14030c740`) checks `flags.isStatic` and reads
static handlers from **OpcodeHandlers** (`0x144f41e30`, SDK hash) and member
handlers from **CBaseFunction_Handlers** (`0x144f81e30`, as written by the
still-hashed CClassFunction ctor). `CreateGlobalNative` in main.cpp repeats
that sequence for game file version >= 3.0.88.65183 (older builds keep the
SDK path). Two more SDK hashes are missing in 2.51 but unreachable from the
plugin: `Memory_Vault_Free` (only in allocator vtables of stack-local
allocators, never called) and `Memory_PoolStorage_OOM` (allocation failure
only).

## Status 2026-07-19 (post 2h test) and the world-map hint issue

2h mixed-input gameplay session with v0.6: **no freeze** (previously 20-60 min).
Minor regression found: on a few screens (world map confirmed) hints show pad
variant on entry, disappear on mouse move, and do NOT return on pad input.
Theory (consistent with the latch design): the field's writer edge-detects for
its notifications. Mouse -> writes KBM + broadcasts "switched to KBM" (map's
gamepad-specific hint bar hides); latch restores pad value; next pad input ->
writer compares new(pad) == current(pad, ours) -> no broadcast -> bar never
re-shows. Fix plan: hook the WRITER and skip KBM writes entirely (no write, no
hide broadcast, churn gone too). v0.7 adds an opt-in HW-watchpoint diagnostic
(marker file `MixedInputFix.diag` next to the DLL) that logs writer RIPs as
exe-relative offsets; see README.md.

Additional consumers of `[[InkSystem]+0x210]+0x1E0` found statically (scan for
functions that load singleton->+0x210 and read +0x1E0 — useful when assessing
side effects of writer-level suppression): 0x140636ee4 (+cmp 1), 0x140636fc0,
0x14063b768, 0x1408fcb1c, 0x1427d6db0, 0x1427fd998, 0x1427fdc24, 0x1428c0f6c
(cursor-flags logic, cmp field vs 1), 0x1402ec9c4. The manager object is also
reachable at 0x1404a3758 (two +0x210 loads, likely another hint-path helper).

## Freeze reproduction evidence (observer run, 2026-07-19)

One deliberate crash run with the plugin in an "observer mode" build (all
hooks attached but passive: no value changed, no suppression — pure vanilla
behavior with counting; a small local patch gating every value write behind
an #if). Intensive mixed-input play; the game froze after **26.8 min**
(historical vanilla range 20-60 min). 16,417 log lines, counters logged
every 100th event.

Final counters (lower bounds, logger batches may cut up to ~100 events):

| counter | value at freeze |
|---------|-----------------|
| writer device transitions | 25,800 (13,200 of them pad->KBM) |
| hint refreshes observing KBM with pad known | 1,563,700 |
| script `PlayerLastUsedKBM` == true with pad known | 22,200 |
| share of KBM observations from refresh hook vs frame pump | ~98% / ~2% |

Analysis results:

- **Refreshes per pad->KBM flip ≈ 105-135, flat across the whole session** (no
  growth trend minute-over-minute). Whatever accumulates toward the freeze is
  invisible in call counts — per-flip work is constant at this level.
- **Death was abrupt, mid-burst**: final minutes were sustained mixed input
  (~4,500 refreshes/s at the end), log cadence perfectly steady (100 events
  per ~22 ms) up to the very last line, then silence. No slowdown, no
  widening gaps before the freeze.
- **Key interpretive datum (empirical, across dozens of vanilla sessions)**:
  freeze time is *consistently* inversely proportional to input-flip
  intensity — intensive play always freezes at ~20-25 min, calm play at 60+
  min, with low variance at a given intensity. A per-event race/lottery would
  give an exponential
  (high-variance) time distribution at fixed intensity; the observed
  consistency instead indicates **deterministic accumulation toward a fixed
  threshold** — a per-flip (or per-refresh) resource cost (memory, handles,
  pool/queue entries) that exhausts a fixed budget. Pool exhaustion followed
  by an infinite wait also matches the abrupt full-speed stop. This run's
  totals (~13.2k pad->KBM flips / ~1.56M KBM refreshes) estimate that budget
  at this intensity; a second observer run comparing counters at freeze would
  identify which counter the threshold tracks (optional — the fix removes the
  events regardless).
- The run also captured the provider getter (`exe+0x26a258`, logged by the
  v0.8 one-time diagnostic): disassembled — spinlock-guarded read of a cached
  value at provider+0x28, nothing else. **Pure getter confirmed**; the
  detour's extra call is provably harmless.

Why the fix works either way: v0.6 already prevented the freeze for 2h+ while
leaving all broadcasts running — it stopped only the *icon swaps* (refreshes
resolved to unchanged pad icons). So the accumulating cost is incurred at or
downstream of the actual icon change (plausibly icon resource load/swap).
v0.8/0.9 remove the flip events entirely, upstream of all of it.

## Fix validation run (v1.1.0, controller mode, 2026-08-01)

The counterpart to the observer run: same intensive mixed-input play, but with
the shipping fix live (v1.1.0, `mode:controller`, `offsets:2.31/exact`, all
hooks on, verbose). Single session **16:26:40 -> 23:47:02 = ~7h20m wall clock**;
one ~93-min idle gap in the middle (17:34 -> 19:07, game paused/AFK), so
**~5h47m active play**. Ended with a clean `session summary` footer (normal
shutdown, not a freeze). No error/warn/crash/fallback lines anywhere in the log.

Session-summary counters at shutdown:

| counter | value | observer-run analogue |
|---------|-------|-----------------------|
| writer switch-to-KBM **suppressed** | **45,413** | 13,200 pad->KBM flips **executed** at freeze |
| writer `device 1->5` pass-throughs | 90,000+ | (benign pad-direction writes; no KBM broadcast) |
| script `PlayerLastUsedKBM` forced to 0 | 197,398 | 22,200 script KBM-with-pad observed at freeze |
| script `PlayerLastUsedPad` forced to 1 | 5 | — |
| `PlayerLastUsedPS5` forced | 0 | — |
| **`fallbackRestores`** (v0.6 latch fired) | **0** | — |

What it proves vs the observer run:

- **Suppression removes the freeze, doesn't delay it.** The observer established
  the freeze tracks *executed* pad->KBM flips and died at ~13,200 of them. This
  run **suppressed 45,413** of those exact toxic events — **~3.4x the observer's
  fatal count** — over ~5.8h active play with zero freeze and no slowdown. The
  cost accumulates only when the KBM flip (and its hint-hide broadcast) actually
  executes; blocked at the writer, it never accrues.
- **The writer hook is the sole flip point in practice.** `fallbackRestores=0`
  means the v0.6 latch watchdog never fired once — the v0.8 writer detour
  (`0x140269954`, hash 3719303744) caught 100% of the switches on its own. No
  other writer of `[[InkSystem]+0x210]+0x1E0` showed up during real gameplay,
  empirically confirming the v0.8 static conclusion.
- **The 90k `device 1->5` pass-throughs are harmless**, as predicted: pad-
  direction writes that carry no KBM broadcast and no icon churn. The 197k
  script `PlayerLastUsedKBM->0` forces are cheap bool writes, not the icon-swap
  path — hence irrelevant to accumulation despite dwarfing the observer's 22.2k.

This is the longest clean soak on record and the strongest single data point
for the fix. The exact-match path here is behaviourally identical to the shipped
1.0.0, so it also revalidates what is live on Nexus; 1.1.0 itself stays held
back per the release decision. (Note: being the fix build, this run cannot
identify *which* resource the freeze threshold tracks — that still needs a
second observer run — but per the observer analysis the fix works by prevention
regardless.)

## Runtime mode switching (script API, 2026-10-26, 2.5)

The script API (`scripts/MixedInputFix.Global.reds`) lets redscript mods
switch between controller, kbm and inhibited at runtime. A newly set mode is
*disengaged* (all three layers vanilla) until the device it pins is observed
through the writer or the latch, so that the switch reaches the field as a
normal writer transition with its broadcasts. A latch write instead would be
the silent, broadcast-less field change behind the v0.6 world-map regression.

Bug found with the vehicle example mod: on foot in kbm mode, enter the car
with the pad (kbm suppresses that input), the mod switches to controller, the
pad stays in use -> controller never engaged until the mouse and then the pad
were moved again. Cause: the writer is not called per frame. 2.5 chain:
writer `0x140190a80` <- its only caller, the poller `0x140190970` (calls the
writer unconditionally) <- only from `0x1422fa970`, an input-event
processor that calls the poller only under per-event device conditions
(compares the event's device class against the current one). So a mode set
while its pinned device is already the current one waits for the next device
*change*, which never comes while that device stays in use.

Fix: `ProcessInputEvents_Detour` (runs every UI frame) also calls
`DeviceWriter_Detour` while the mode is disengaged (not inhibited, offsets
trusted). It runs only on the game's own writer thread (recorded by the
detour), so it never races the game's call. When the device in use is the
pinned one, it engages and passes through as a real transition; otherwise the
writer's edge detection makes it a no-op. Confirmed in game: engage now lands
8-9 ms (one frame) after a kbm -> controller switch with the pad already in
use, and every engage logged on the writer thread (PIE and the writer share
it).

## Open questions / future work

- All three fix layers confirmed in gameplay testing (world map fixed, cursor
  stays on the gamepad variant, contextual HUD hints keep their layout,
  CrystalCoat UI stable); long-session validation summarized in the README
  version history.
- Semantics of the writer's handle-check branch (`[this+0x318]=1` + skip for
  certain new-device types) — unknown, untouched by the v0.8 hook.
- Root cause of the freeze: narrowed to deterministic accumulation per icon
  change with an exhaustion threshold (see the observer-run section); exact
  leaking resource not identified — the fix works by prevention. A watchdog
  crash dump (`%LOCALAPPDATA%\CD Projekt Red\Cyberpunk 2077\`) would pinpoint
  it if ever needed.
- Possible future feature: a reset hotkey so the pinned device can be
  switched intentionally mid-session. Now a small redscript mod on top of
  the script API (see "Runtime mode switching").
- `tools/` has the analysis scripts + recipes (see its README.md), including
  consolidated CLI versions of the one-off recon scripts used throughout
  these notes (dumpfunc/findnative/storescan/logstats).

## History of failed approaches (do not retry blindly)

1. **v0.1-0.3, game-side sticky** (hook OnDeviceActivated 2236947577): correct
   analysis of the InputSchemes-blackboard machinery, but that path never fires
   during hint flicker — it handles connect/disconnect/init, not per-input
   switching. v0.1/0.2 also crashed: 2nd arg is a POD descriptor, not an object
   pointer, and even SEH-guarded bad derefs kill the game via CrashReporter.
2. **v0.5, pointer-mode suppression** (hook 0x14039b390, hash 1690311569):
   suppressing while byte [InkSystem+0x28A]==0 blocked the function from boot
   (0 = uninitialized, not pad mode), which prevented pointer-object creation ->
   cursor dead for all devices; and hints flickered regardless (pointer mode is
   cursor-only). Function is legit for cursor experiments: runs ~90/s, flag
   +0x28A (1=mouse-ish), speed +0x28C, pointer handles +0x2D8/+0x2E0.
