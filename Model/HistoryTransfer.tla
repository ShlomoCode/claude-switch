---- MODULE HistoryTransfer ----
EXTENDS FiniteSets

CONSTANT Safe
VARIABLE s
Files == {"metadata", "transcript", "obsolete", "trust", "pins"}
Before == [f \in Files |-> "old"]
After == [f \in Files |-> IF f = "obsolete" THEN "absent" ELSE "new"]
None == "none"

Init ==
    s = [phase |-> "idle", files |-> Before, identity |-> "initial",
         captured |-> None, running |-> TRUE, backup |-> FALSE,
         pending |-> FALSE, mutated |-> {}, wrongIdentity |-> FALSE,
         targetOpened |-> FALSE]

Start ==
    /\ s.phase = "idle" /\ ~s.pending
    /\ s' = [s EXCEPT !.phase = "closing", !.captured = s.identity]
ExternalQuit ==
    /\ s.running
    /\ s' = [s EXCEPT !.running = FALSE]
ExternalOpen ==
    /\ ~s.running
    /\ s' = [s EXCEPT !.running = TRUE]
IdentityChanges ==
    /\ s.running /\ s.phase \in {"idle", "closing"}
    /\ s' = [s EXCEPT !.identity = IF s.identity = "initial" THEN "other" ELSE "initial"]
Revalidate ==
    /\ s.phase = "closing" /\ ~s.running
    /\ IF Safe /\ s.identity /= s.captured
       THEN s' = [s EXCEPT !.phase = "failed"]
       ELSE s' = [s EXCEPT !.phase = "planning", !.wrongIdentity = (s.identity /= s.captured)]
PlanningFails ==
    /\ s.phase \in {"closing", "planning"}
    /\ s' = [s EXCEPT !.phase = "failed"]
SaveBackup ==
    /\ s.phase = "planning" /\ ~s.running
    /\ s' = [s EXCEPT !.phase = "writing", !.backup = TRUE, !.pending = TRUE]
Write(f) ==
    /\ s.phase = "writing" /\ ~s.running /\ f \notin s.mutated
    /\ s' = [s EXCEPT !.files[f] = After[f], !.mutated = s.mutated \cup {f}]
Interrupt ==
    /\ s.phase = "writing"
    /\ IF Safe
       THEN s' = [s EXCEPT !.phase = "recovery"]
       ELSE s' = [s EXCEPT !.phase = "failed", !.pending = FALSE]
RollbackFile(f) ==
    /\ s.phase = "recovery" /\ s.pending /\ ~s.running /\ f \in s.mutated
    /\ s' = [s EXCEPT !.files[f] = Before[f], !.mutated = s.mutated \ {f}]
RollbackDone ==
    /\ s.phase = "recovery" /\ s.pending /\ ~s.running /\ s.mutated = {}
    /\ s' = [s EXCEPT !.phase = "failed", !.pending = FALSE]
Commit ==
    /\ s.phase = "writing" /\ ~s.running /\ s.mutated = Files
    /\ s' = [s EXCEPT !.phase = "committed", !.pending = FALSE]
OpenTarget ==
    /\ s.phase = "committed"
    /\ s' = [s EXCEPT !.phase = "done", !.targetOpened = TRUE, !.running = TRUE]

Next ==
    \/ Start \/ ExternalQuit \/ ExternalOpen \/ IdentityChanges \/ Revalidate \/ PlanningFails
    \/ SaveBackup \/ Interrupt \/ RollbackDone \/ Commit \/ OpenTarget
    \/ \E f \in Files: Write(f) \/ RollbackFile(f)
Spec == Init /\ [][Next]_s
TypeOK == /\ s.files \in [Files -> {"old","new","absent"}]
          /\ s.mutated \subseteq Files /\ s.identity \in {"initial","other"}
ValidatedBeforeMutation == s.mutated /= {} => ~s.wrongIdentity
PriorVersionProtected == s.files /= Before => s.backup
NoUntrackedPartialResult == s.files /= Before /\ s.files /= After => s.pending
FailedKeepsPriorVersion == s.phase = "failed" => s.files = Before
OpenShowsCommittedVersion == s.targetOpened => s.files = After /\ ~s.pending
====
