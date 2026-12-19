------------------------------ MODULE IOSKeyboardLifecycle ------------------------------
(***************************************************************************)
(* Spec 053 MF15: the iOS keyboard extension lifecycle as TLC sees it.     *)
(*                                                                         *)
(* Models `KeyboardViewController` (iOS/Keyboard/KeyboardViewController.swift),*)
(* its process-wide MF14 two-slot pool `attachedControllers` (weak refs,   *)
(* oldest first), `evictionInProgress`, `detachedWhileShown`, and the      *)
(* idle-unload timer of `IOSKey2TextEngine` (iOS/Shared/IOSKey2TextEngine.swift).*)
(*                                                                         *)
(* The environment is hostile on purpose: iOS may deinit a controller with *)
(* or without `viewDidDisappear`, send host text activity to any loaded    *)
(* controller (including pre-warmed ones), delay the idle timer forever    *)
(* (process suspension), and free a `KeyboardModel` some time after the    *)
(* controller drops it (SwiftUI keeps it until the run loop drains).       *)
(*                                                                         *)
(* `Fixes = {}` is `origin/main` (Build 202612141206); `Fixes = AllFixes`  *)
(* is MF15. Same module, two .cfg files, so the red counterexamples stay   *)
(* reproducible; run-tlc.sh also drops one fix at a time (mutation).       *)
(* `{"deinitCleanup", "activityGuard"}` is commit 6751841; attach steps    *)
(* below find its eviction race (Astra audit P1, 2026-12-16).              *)
(*                                                                         *)
(* Autorelease: UIKit drains an autorelease pool around every main-thread  *)
(* event, so a dropped KeyboardModel is freed before the next event        *)
(* (IOSKeyboardLifecycleMF15Tests: 3 objects inside the appear event, 2    *)
(* after it). Main-thread actions therefore need `pendingFree = 0`.        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    VC,             \* controller identities; recycled after deinit
    NIL,            \* a weak pool entry whose controller is gone
    MaxSlots,       \* KeyboardViewController.maxAttachedControllers (2)
    Fixes           \* subset of AllFixes; {} = origin/main

VARIABLES
    alive,         \* [VC -> BOOLEAN]  viewDidLoad ran, deinit not yet
    phase,         \* [VC -> {"hidden","appearing","shown"}]  what iOS last told it
    hasModel,      \* [VC -> BOOLEAN]  holds KeyboardModel + SwiftUI tree in `view`
    detached,      \* [VC -> BOOLEAN]  detachedWhileShown
    pool,          \* Seq(VC \cup {NIL})  attachedControllers, oldest first
    evicting,      \* evictionInProgress
    passiveEvicts, \* evictions caused by layout/foreground since the last main-queue turn
    pendingFree,   \* KeyboardModel objects dropped but not yet deallocated
    modelLoaded,   \* IOSKey2TextEngine.modelLoaded
    timer,         \* idle unload work item: "off" | "armed" | "stale" (generation moved)
    att,           \* NIL, or the controller inside attachKeyboardIfNeeded() (main thread busy)
    victimsQ,      \* controllers that attach still has to evict
    cleanups       \* controllers whose deinit ran on a background thread; cleanup queued on main

vars == <<alive, phase, hasModel, detached, pool, evicting, passiveEvicts,
          pendingFree, modelLoaded, timer, att, victimsQ, cleanups>>
attVars == <<att, victimsQ, cleanups>>

-----------------------------------------------------------------------------
(* Helpers *)

PoolLive   == { pool[i] : i \in { j \in 1..Len(pool) : pool[j] # NIL } }
Held       == { v \in VC : hasModel[v] }
LiveVCs    == { v \in VC : alive[v] }
liveVC     == Cardinality(LiveVCs)
\* What the flight recorder calls `liveModels`: KeyboardModel objects in memory.
liveModels == Cardinality(Held) + pendingFree
Visible(v) == alive[v] /\ phase[v] # "hidden"      \* view.window != nil
Drop(s, v) == SelectSeq(s, LAMBDA e : e # NIL /\ e # v)
Freed(v)   == IF hasModel[v] THEN 1 ELSE 0
\* Between main-thread events with no queued deinit cleanup: the state UIKit hands to
\* the next event. Inside attachKeyboardIfNeeded() the pool is legitimately partial.
Settled    == att = NIL /\ cleanups = {}

AllFixes == {"deinitCleanup", "activityGuard", "evictNoSchedule"}
Fix(x)   == x \in Fixes
\* A main-thread UIKit event: no attach is running on the main thread, and the previous
\* event's autorelease pool has drained.
Drained  == pendingFree = 0 /\ att = NIL

\* `attachKeyboardIfNeeded()`, split into three steps so a background deinit can run
\* between them (Astra audit P1, 2026-12-16):
\*   ShowKeyboard  drop NIL and self, take the oldest entries off the pool while full;
\*   AttachEvict   evict one of them (`hideKeyboard(false)` -> `detachKeyboard()`);
\*   AttachFinish  append self, build the model.
\* 6751841 cancels the idle unload at the start only; MF15 evictNoSchedule makes evict()
\* never schedule and cancels again after appending self.
ShowKeyboard(v, passive) ==
    LET q       == Drop(pool, v)
        k       == IF Len(q) >= MaxSlots THEN Len(q) - MaxSlots + 1 ELSE 0
        victims == { q[i] : i \in 1..k }
        rest    == SubSeq(q, k + 1, Len(q))
    IN  /\ pool'        = rest
        /\ detached'    = [detached EXCEPT ![v] = FALSE]
        /\ evicting'    = (evicting \/ victims # {})
        /\ passiveEvicts' = IF passive /\ victims # {} THEN passiveEvicts + 1 ELSE passiveEvicts
        /\ timer'       = "off"   \* showKeyboard() and attach cancel the idle unload first
        /\ att'         = v
        /\ victimsQ'    = victims
        /\ UNCHANGED <<hasModel, pendingFree, cleanups>>

\* One eviction. A victim freed in the background meanwhile is skipped (`.value?.evict()`).
\* The victim's model outlives this event: UIKit autoreleased its hosting controller
\* before evict() ran (IOSKeyboardLifecycleMF15Tests). detachKeyboard() also drops NIL
\* entries and, in 6751841, schedules the idle unload when the pool is then empty.
AttachEvict ==
    /\ att # NIL
    /\ \E u \in victimsQ :
         /\ victimsQ' = victimsQ \ {u}
         /\ IF alive[u]
              THEN /\ hasModel'    = [hasModel EXCEPT ![u] = FALSE]
                   /\ detached'    = [detached EXCEPT ![u] = TRUE]
                   /\ pendingFree' = pendingFree + Freed(u)
                   /\ pool'        = Drop(pool, u)
                   /\ timer'       = IF ~Fix("evictNoSchedule") /\ Drop(pool, u) = <<>>
                                      THEN "armed" ELSE timer
              ELSE UNCHANGED <<hasModel, detached, pendingFree, pool, timer>>
    /\ UNCHANGED <<alive, phase, evicting, passiveEvicts, modelLoaded, att, cleanups>>

AttachFinish ==
    /\ att # NIL /\ victimsQ = {}
    /\ pool'     = pool \o <<att>>
    /\ hasModel' = [hasModel EXCEPT ![att] = TRUE]
    /\ timer'    = IF Fix("evictNoSchedule") THEN "off" ELSE timer
    /\ att'      = NIL
    /\ UNCHANGED <<alive, phase, detached, evicting, passiveEvicts, pendingFree, modelLoaded,
                   victimsQ, cleanups>>

\* `hideKeyboard(commitToHost:)` -> `detachKeyboard()`: drop the model, drop NIL and self
\* from the pool, schedule the idle unload when the pool is empty. `disappeared()` calls
\* `cancelPending()` before that, so the new timer is not stale.
Detach(v) ==
    /\ hasModel'    = [hasModel EXCEPT ![v] = FALSE]
    /\ pendingFree' = pendingFree + Freed(v)
    /\ pool'        = Drop(pool, v)
    /\ timer'       = IF Drop(pool, v) = <<>> THEN "armed" ELSE timer

\* `rebuildIfDetachedWhileShown()`
Heal(v, passive) ==
    /\ detached[v] /\ ~hasModel[v]
    /\ ShowKeyboard(v, passive)

-----------------------------------------------------------------------------
(* Initial state: a fresh keyboard process. *)

Init ==
    /\ alive         = [v \in VC |-> FALSE]
    /\ phase         = [v \in VC |-> "hidden"]
    /\ hasModel      = [v \in VC |-> FALSE]
    /\ detached      = [v \in VC |-> FALSE]
    /\ pool          = <<>>
    /\ evicting      = FALSE
    /\ passiveEvicts = 0
    /\ pendingFree   = 0
    /\ modelLoaded   = FALSE
    /\ timer         = "off"
    /\ att           = NIL
    /\ victimsQ      = {}
    /\ cleanups      = {}

-----------------------------------------------------------------------------
(* iOS -> controller *)

\* viewDidLoad (recorded as `vcInit`). Pre-warmed controllers may never appear.
VcInit(v) ==
    /\ Drained
    /\ ~alive[v] /\ v \notin cleanups      \* identity recycled only after its cleanup
    /\ alive'    = [alive EXCEPT ![v] = TRUE]
    /\ phase'    = [phase EXCEPT ![v] = "hidden"]
    /\ hasModel' = [hasModel EXCEPT ![v] = FALSE]
    /\ detached' = [detached EXCEPT ![v] = FALSE]
    /\ UNCHANGED <<pool, evicting, passiveEvicts, pendingFree, modelLoaded, timer>>
    /\ UNCHANGED attVars

\* viewWillAppear (recorded as `appear` before showKeyboard)
AppearWill(v) ==
    /\ Drained
    /\ alive[v] /\ phase[v] = "hidden"
    /\ phase' = [phase EXCEPT ![v] = "appearing"]
    /\ ShowKeyboard(v, FALSE)
    /\ UNCHANGED <<alive, modelLoaded>>

\* viewDidAppear: rebuild a keyboard lost since viewWillAppear (MF13)
AppearDid(v) ==
    /\ Drained
    /\ alive[v] /\ phase[v] = "appearing"
    /\ phase' = [phase EXCEPT ![v] = "shown"]
    /\ IF hasModel[v]
         THEN UNCHANGED <<hasModel, detached, pool, evicting, passiveEvicts, pendingFree, timer>>
              /\ UNCHANGED attVars
         ELSE ShowKeyboard(v, FALSE)
    /\ UNCHANGED <<alive, modelLoaded>>

\* viewDidDisappear (recorded as `disappear` after hideKeyboard)
Disappear(v) ==
    /\ Drained
    /\ alive[v] /\ phase[v] # "hidden"
    /\ phase'    = [phase EXCEPT ![v] = "hidden"]
    /\ detached' = [detached EXCEPT ![v] = FALSE]
    /\ Detach(v)
    /\ UNCHANGED <<alive, evicting, passiveEvicts, modelLoaded>>
    /\ UNCHANGED attVars

\* deinit (recorded as `vcDeinit`), with or without a prior viewDidDisappear.
\* origin/main: the weak pool entry turns into NIL and nothing is scheduled.
\* MF15: drop NIL entries; schedule the idle unload when that freed the last slot
\* (a pre-warmed controller that never held a slot does not restart the timer).
Deinit(v) ==
    /\ Drained
    /\ alive[v]
    /\ alive'       = [alive EXCEPT ![v] = FALSE]
    /\ phase'       = [phase EXCEPT ![v] = "hidden"]
    /\ hasModel'    = [hasModel EXCEPT ![v] = FALSE]
    /\ detached'    = [detached EXCEPT ![v] = FALSE]
    /\ pendingFree' = pendingFree + Freed(v)
    /\ IF Fix("deinitCleanup")
         THEN /\ pool'  = Drop(pool, v)
              \* dropFreedControllers(): any entry removed (this one or a NIL left by a
              \* background deinit whose cleanup is still queued) and the pool is now empty.
              /\ timer' = IF Len(Drop(pool, v)) < Len(pool) /\ Drop(pool, v) = <<>>
                          THEN "armed" ELSE timer
         ELSE /\ pool'  = [i \in 1..Len(pool) |-> IF pool[i] = v THEN NIL ELSE pool[i]]
              /\ UNCHANGED timer
    /\ UNCHANGED <<evicting, passiveEvicts, modelLoaded>>
    /\ UNCHANGED attVars

\* deinit on a background thread: the weak pool entry reads nil at once, while hosting-view
\* removal and dropFreedControllers() are queued on the main thread (`DispatchQueue.main.async`
\* in deinit). Not a main-thread event: it can run in the middle of an attach on main.
DeinitBg(v) ==
    /\ alive[v] /\ v # att
    /\ alive'       = [alive EXCEPT ![v] = FALSE]
    /\ phase'       = [phase EXCEPT ![v] = "hidden"]
    /\ hasModel'    = [hasModel EXCEPT ![v] = FALSE]
    /\ detached'    = [detached EXCEPT ![v] = FALSE]
    /\ pendingFree' = pendingFree + Freed(v)
    /\ pool'        = [i \in 1..Len(pool) |-> IF pool[i] = v THEN NIL ELSE pool[i]]
    /\ victimsQ'    = victimsQ \ {v}
    /\ cleanups'    = cleanups \cup {v}
    /\ UNCHANGED <<evicting, passiveEvicts, modelLoaded, timer, att>>

\* The queued dropFreedControllers(): drop NIL entries; schedule the idle unload when that
\* freed the last slot. origin/main has no such cleanup.
DeinitCleanup ==
    /\ Drained
    /\ \E u \in cleanups : cleanups' = cleanups \ {u}
    /\ IF Fix("deinitCleanup")
         THEN LET kept == SelectSeq(pool, LAMBDA e : e # NIL)
              IN  /\ pool'  = kept
                  /\ timer' = IF Len(kept) < Len(pool) /\ kept = <<>> THEN "armed" ELSE timer
         ELSE UNCHANGED <<pool, timer>>
    /\ UNCHANGED <<alive, phase, hasModel, detached, evicting, passiveEvicts, pendingFree,
                   modelLoaded, att, victimsQ>>

\* textWillChange / textDidChange / selectionWillChange / selectionDidChange.
\* iOS may send them to any loaded controller, including a pre-warmed or hidden one.
\* origin/main cancels the idle unload unconditionally; MF15 only when it rebuilds.
HostActivity(v) ==
    /\ Drained
    /\ alive[v]
    /\ IF detached[v] /\ ~hasModel[v]
         THEN ShowKeyboard(v, FALSE)
         ELSE /\ pool' = IF hasModel[v] THEN Drop(pool, v) \o <<v>> ELSE pool
              /\ timer' = IF Fix("activityGuard") THEN timer ELSE "off"
              /\ UNCHANGED <<hasModel, detached, evicting, passiveEvicts, pendingFree>>
              /\ UNCHANGED attVars
    /\ UNCHANGED <<alive, phase, modelLoaded>>

\* viewWillLayoutSubviews and NSExtensionHostWillEnterForeground reach every
\* controller in a window; both are gated by evictionInProgress.
LayoutOrForeground(v) ==
    /\ Drained
    /\ Visible(v) /\ ~evicting
    /\ Heal(v, TRUE)
    /\ UNCHANGED <<alive, phase, modelLoaded>>

\* touchesBegan reaches `view` only when the keyboard UI is gone.
Touch(v) ==
    /\ Drained
    /\ Visible(v) /\ ~hasModel[v]
    /\ ShowKeyboard(v, FALSE)
    /\ UNCHANGED <<alive, phase, modelLoaded>>

\* didReceiveMemoryWarning, delivered to every live controller in one turn.
\* The newest pool entry, if alive, evicts the others. origin/main unloads CoreML only
\* through `model?.handleMemoryWarning()`, i.e. only if some controller holds a model.
MemoryWarning ==
    /\ Drained
    /\ LiveVCs # {}
    /\ LET newest  == IF pool # <<>> THEN pool[Len(pool)] ELSE NIL
           trim    == newest # NIL
           victims == IF trim THEN PoolLive \ {newest} ELSE {}
           unload  == Held # {}
       IN  /\ pool'        = IF trim THEN <<newest>> ELSE pool
           /\ hasModel'    = [u \in VC |-> IF u \in victims THEN FALSE ELSE hasModel[u]]
           /\ detached'    = [u \in VC |-> IF u \in victims THEN TRUE ELSE detached[u]]
           /\ pendingFree' = pendingFree + Cardinality(victims)
           /\ evicting'    = (evicting \/ victims # {})
           /\ modelLoaded' = IF unload THEN FALSE ELSE modelLoaded
           /\ timer'       = IF unload THEN "off" ELSE timer
    /\ UNCHANGED <<alive, phase, passiveEvicts>>
    /\ UNCHANGED attVars

-----------------------------------------------------------------------------
(* Key2Text engine *)

\* prewarm / first convert on the worker queue (recorded as `modelLoad`)
ModelLoad ==
    /\ ~modelLoaded
    /\ \E v \in VC : hasModel[v] /\ Visible(v)
    /\ modelLoaded' = TRUE
    /\ UNCHANGED <<alive, phase, hasModel, detached, pool, evicting, passiveEvicts, pendingFree, timer>>
    /\ UNCHANGED attVars

\* a keystroke decode (sampled as `decode`); bumps `generation`
Decode(v) ==
    /\ Drained
    /\ modelLoaded /\ hasModel[v] /\ Visible(v)
    /\ timer' = IF timer = "armed" THEN "stale" ELSE timer
    /\ UNCHANGED <<alive, phase, hasModel, detached, pool, evicting, passiveEvicts,
                   pendingFree, modelLoaded>>
    /\ UNCHANGED attVars

\* performIdleUnloadIfStillIdle with matching generations and a loaded model
\* (recorded as `modelUnload`).
IdleUnload ==
    /\ timer = "armed" /\ modelLoaded
    /\ modelLoaded' = FALSE
    /\ timer' = "off"
    /\ UNCHANGED <<alive, phase, hasModel, detached, pool, evicting, passiveEvicts, pendingFree>>
    /\ UNCHANGED attVars

\* The timer fires and does nothing: nothing loaded, or `generation` moved
\* (performIdleUnloadIfStillIdle gives up; Inv_TimerNeverStale shows it cannot happen).
IdleTimerNoop ==
    /\ timer \in {"armed", "stale"} /\ (timer = "stale" \/ ~modelLoaded)
    /\ timer' = "off"

IdleTimerFire ==
    \/ IdleUnload
    \/ /\ IdleTimerNoop
       /\ UNCHANGED <<alive, phase, hasModel, detached, pool, evicting, passiveEvicts,
                      pendingFree, modelLoaded>>
       /\ UNCHANGED attVars

-----------------------------------------------------------------------------
(* Run loop *)

\* SwiftUI releases a dropped KeyboardModel when the run loop drains.
FreeModel ==
    /\ pendingFree > 0 /\ att = NIL
    /\ pendingFree' = pendingFree - 1
    /\ UNCHANGED <<alive, phase, hasModel, detached, pool, evicting, passiveEvicts,
                   modelLoaded, timer>>
    /\ UNCHANGED attVars

\* the DispatchQueue.main.async in evict()
MainTurn ==
    /\ Drained
    /\ evicting \/ passiveEvicts > 0
    /\ evicting' = FALSE
    /\ passiveEvicts' = 0
    /\ UNCHANGED <<alive, phase, hasModel, detached, pool, pendingFree, modelLoaded, timer>>
    /\ UNCHANGED attVars

-----------------------------------------------------------------------------

Next ==
    \/ \E v \in VC :
         \/ VcInit(v) \/ AppearWill(v) \/ AppearDid(v) \/ Disappear(v) \/ Deinit(v) \/ DeinitBg(v)
         \/ HostActivity(v) \/ LayoutOrForeground(v) \/ Touch(v) \/ Decode(v)
    \/ MemoryWarning \/ ModelLoad \/ IdleTimerFire
    \/ FreeModel \/ MainTurn
    \/ AttachEvict \/ AttachFinish \/ DeinitCleanup

\* The timer eventually fires (the process eventually runs) and the run loop drains.
Fairness ==
    /\ WF_vars(IdleTimerFire)
    /\ WF_vars(FreeModel)
    /\ WF_vars(MainTurn)
    /\ WF_vars(AttachEvict \/ AttachFinish)
    /\ WF_vars(DeinitCleanup)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties *)

TypeOK ==
    /\ alive \in [VC -> BOOLEAN]
    /\ phase \in [VC -> {"hidden", "appearing", "shown"}]
    /\ hasModel \in [VC -> BOOLEAN]
    /\ detached \in [VC -> BOOLEAN]
    /\ \A i \in 1..Len(pool) : pool[i] \in VC \cup {NIL}
    /\ evicting \in BOOLEAN
    /\ modelLoaded \in BOOLEAN
    /\ timer \in {"off", "armed", "stale"}
    /\ pendingFree \in 0..MaxSlots + 1
    /\ att \in VC \cup {NIL}
    /\ victimsQ \subseteq VC
    /\ cleanups \subseteq VC
    /\ Fixes \subseteq AllFixes

\* At most MaxSlots controllers hold a keyboard (MF14).
Inv_BoundedLiveModels == Cardinality(Held) <= MaxSlots

\* KeyboardModel objects in memory: MaxSlots between UIKit events, one more inside the
\* event that evicts (TLC finds liveModels = 3 for `liveModels <= MaxSlots`; see run-tlc.sh).
Inv_BoundedLiveModelObjects ==
    /\ liveModels <= MaxSlots + 1
    /\ Drained => liveModels <= MaxSlots

\* The strict form, kept to reproduce the in-event counterexample.
Inv_StrictLiveModelObjects == liveModels <= MaxSlots

\* A controller holds a model iff it is a live pool entry; a dead one holds nothing.
Inv_PoolConsistent == att = NIL =>
    /\ PoolLive = Held
    /\ \A v \in Held : alive[v]

\* A shown keyboard is attached, or marked to heal on the next activity.
Inv_NoBlankVisibleKeyboard == att = NIL =>
    \A v \in VC : (alive[v] /\ phase[v] = "shown") => (hasModel[v] \/ detached[v])

\* Layout and the host foreground notification evict at most one keyboard per turn.
Inv_NoEvictionCascade == passiveEvicts <= 1

\* An attached keyboard never has a pending idle unload (why hostActivity needs no cancel).
\* Checked whenever the main thread is between events, even with a deinit cleanup still
\* queued (Astra audit P1: that cleanup sees the new pool and neither arms nor cancels).
Inv_AttachedTimerOff == (att = NIL /\ Held # {}) => timer = "off"

\* No decode moves `generation` while the idle unload is armed: an armed timer
\* never goes stale, so performIdleUnloadIfStillIdle never gives up silently.
Inv_TimerNeverStale == timer # "stale"

\* Deallocated controllers never block the idle unload: with no live controller
\* holding a keyboard, a loaded model always has a pending timer.
Inv_NoStalePoolEntries == (Settled /\ PoolLive = {} /\ modelLoaded) => timer # "off"

\* Literal task wording: with no live controller, the model eventually unloads.
\* Expected to fail on BOTH models: iOS may create and show a new controller first.
Liveness_IdleModelUnloadsLiteral == (liveVC = 0 /\ modelLoaded) ~> ~modelLoaded

\* While no controller is alive, the model eventually unloads.
Liveness_IdleModelUnloads ==
    (liveVC = 0 /\ modelLoaded) ~> (~modelLoaded \/ liveVC > 0)

\* While no controller holds a keyboard, the model eventually unloads
\* (catches pre-warmed or hidden controllers that are alive but idle).
Liveness_PoolEmptyUnloads ==
    (PoolLive = {} /\ modelLoaded) ~> (~modelLoaded \/ PoolLive # {})

=============================================================================
