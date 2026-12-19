--------------------------- MODULE IOSKeyboardLifecycleTrace ---------------------------
(***************************************************************************)
(* Spec 053 MF15: trace validation of real-device flight-recorder rows      *)
(* against IOSKeyboardLifecycle. validate_trace.py writes TraceData.tla     *)
(* (TraceLog: one record per row of one contiguous window) and runs TLC.    *)
(*                                                                         *)
(* A window starts in any reachable state: before row 1 every action is    *)
(* allowed and unobserved (`l = 0`). From then on each step either is the  *)
(* action that records row l+1, with the recorded counters, or is an       *)
(* action the recorder never writes (layout, touch, host activity,         *)
(* viewDidAppear of a build without `shown`, a decode between sampled     *)
(* rows, a no-op timer, a model free, a main-queue turn, the evict/append  *)
(* steps inside an attach, a queued deinit cleanup). TLC reports `TraceNotDone` violated iff some  *)
(* behavior of the model explains the whole window.                        *)
(*                                                                         *)
(* Recording points (KeyboardViewController.swift):                         *)
(*   vcInit     viewDidLoad, after the counter     -> state after the step *)
(*   appear     viewWillAppear, BEFORE showKeyboard -> state before the step*)
(*   shown      viewDidAppear, keyboard attached    -> state after the step *)
(*   disappear  viewDidDisappear, after hide        -> state after the step *)
(*   vcDeinit   deinit (main or background thread), model not yet freed    *)
(*                                                  -> state after the step *)
(*   modelLoad / modelUnload  worker queue          -> state after the step *)
(*   decode     every 5th decode or a memory jump   -> state after the step *)
(***************************************************************************)
EXTENDS IOSKeyboardLifecycle, TraceData

VARIABLES l, dec   \* rows matched so far; decodes since row 1

traceVars == <<vars, l, dec>>

Row == TraceLog[l + 1]

\* The counters this step recorded, read after the step ...
Recorded(e) ==
    /\ Row.e = e
    /\ liveVC' = Row.vc /\ liveModels' = Row.mdl /\ modelLoaded' = Row.ml /\ dec' = Row.dec
    /\ l' = l + 1

\* ... or before it (`appear` is written before showKeyboard runs).
RecordedBefore(e) ==
    /\ Row.e = e
    /\ liveVC = Row.vc /\ liveModels = Row.mdl /\ modelLoaded = Row.ml /\ dec = Row.dec
    /\ dec' = dec
    /\ l' = l + 1

Unrecorded == UNCHANGED <<l, dec>>

\* A non-decode row: no decode happens in this step, so the count must already match.
RecordedNoDecode(e) == dec' = dec /\ Recorded(e)

\* Decodes before row 1 are not counted; after it each one adds 1.
DecodeCount == dec' = IF l = 0 THEN dec ELSE dec + 1

TraceInit == Init /\ l = 0 /\ dec = 0

TraceNext ==
    \/ /\ l = 0 /\ Next /\ Unrecorded                      \* warm-up into any reachable state
    \/ /\ l < Len(TraceLog)
       /\ \/ \E v \in VC : VcInit(v)     /\ RecordedNoDecode("vcInit")
          \/ \E v \in VC : AppearWill(v) /\ RecordedBefore("appear")
          \/ \E v \in VC : AppearDid(v)  /\ RecordedNoDecode("shown")
          \/ \E v \in VC : Disappear(v)  /\ RecordedNoDecode("disappear")
          \/ \E v \in VC : Deinit(v)     /\ RecordedNoDecode("vcDeinit")
          \/ \E v \in VC : DeinitBg(v)   /\ RecordedNoDecode("vcDeinit")
          \/ ModelLoad                   /\ RecordedNoDecode("modelLoad")
          \/ IdleUnload                  /\ RecordedNoDecode("modelUnload")
          \/ MemoryWarning               /\ RecordedNoDecode("memWarn")
          \/ \E v \in VC : Decode(v) /\ DecodeCount /\ l' = l + 1 /\ Recorded("decode")
          \* not sampled: leaves the sampled decode for a decode row, else may reach Row.dec
          \/ \E v \in VC : Decode(v) /\ DecodeCount /\ l' = l
                           /\ dec' + (IF Row.e = "decode" THEN 1 ELSE 0) <= Row.dec
          \/ /\ \/ \E v \in VC : AppearDid(v) \/ HostActivity(v) \/ LayoutOrForeground(v) \/ Touch(v)
                \/ IdleTimerNoop /\ UNCHANGED <<alive, phase, hasModel, detached, pool, evicting,
                                                passiveEvicts, pendingFree, modelLoaded>>
                                 /\ UNCHANGED attVars
                \/ FreeModel \/ MainTurn \/ AttachEvict \/ AttachFinish \/ DeinitCleanup
             /\ Unrecorded

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

\* Violated (with a witness behavior) iff the whole window is explained.
TraceNotDone == l < Len(TraceLog)

=============================================================================
