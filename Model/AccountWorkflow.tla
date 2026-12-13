---- MODULE AccountWorkflow ----
EXTENDS FiniteSets

CONSTANT Safe
VARIABLE s
Accounts == {"source", "target", "new"}
None == "none"
Kinds == {"open", "add", "login", "transfer"}

Init ==
    s = [load |-> "pending", saved |-> {"source", "target"},
         loaded |-> {}, signed |-> {"source"}, running |-> {},
         remembered |-> "source", selected |-> None, op |-> None,
         destination |-> None, outcome |-> None, before |-> {},
         committed |-> FALSE, backedUp |-> FALSE, confirmed |-> FALSE,
         closedOthers |-> FALSE, overlap |-> FALSE]

LoadOK ==
    /\ s.load = "pending"
    /\ s' = [s EXCEPT !.load = "ready", !.loaded = s.saved]
LoadFails ==
    /\ s.load = "pending"
    /\ s' = [s EXCEPT !.load = "error"]
Select(a) ==
    /\ a \in s.loaded
    /\ s.op = None
    /\ s' = [s EXCEPT !.selected = a]
Source == IF s.running = {} THEN s.remembered
          ELSE IF s.remembered \in (s.signed \cap s.running) THEN s.remembered
          ELSE None
Allowed == IF Safe THEN s.load = "ready" /\ s.op = None ELSE TRUE
Start(kind, a) ==
    [s EXCEPT !.op = kind, !.destination = a, !.outcome = None,
              !.before = s.running, !.committed = FALSE, !.backedUp = FALSE,
              !.confirmed = FALSE, !.closedOthers = FALSE, !.overlap = (s.op /= None)]
Add ==
    /\ Allowed
    /\ "new" \notin s.loaded
    /\ s' = [Start("add", "new") EXCEPT !.saved = s.loaded \cup {"new"}, !.loaded = s.loaded \cup {"new"}]
Open ==
    /\ Allowed
    /\ s.selected \in s.loaded
    /\ s' = Start("open", s.selected)
RequestLogin ==
    /\ Allowed
    /\ s.selected \in (s.loaded \ s.signed)
    /\ s' = Start("login", s.selected)
ConfirmLogin ==
    /\ s.op = "login" /\ ~s.confirmed
    /\ s' = [s EXCEPT !.confirmed = TRUE]
CloseOtherWindows ==
    /\ s.op = "login" /\ s.confirmed
    /\ s' = [s EXCEPT !.running = s.running \cap {s.destination}, !.closedOthers = TRUE]
OpenDone ==
    /\ s.op \in (Kinds \ {"transfer"})
    /\ (s.op /= "login" \/ s.running \subseteq {s.destination})
    /\ s' = [s EXCEPT !.op = None, !.outcome = "opened", !.running = s.running \cup {s.destination}]
OpenFails ==
    /\ s.op \in (Kinds \ {"transfer"})
    /\ s' = [s EXCEPT !.op = None, !.outcome = "launchFailed"]
Focus(a) ==
    /\ a \in (s.running \cap s.signed)
    /\ s' = [s EXCEPT !.remembered = a]
SignIn ==
    /\ s.destination \in s.running
    /\ s.destination \notin s.signed
    /\ s' = [s EXCEPT !.signed = s.signed \cup {s.destination}, !.remembered = s.destination]
Cancel ==
    /\ s.op = "login" /\ ~s.confirmed
    /\ s' = [s EXCEPT !.op = None, !.outcome = "cancelled"]
Quit(a) ==
    /\ a \in s.running
    /\ s' = [s EXCEPT !.running = s.running \ {a}]
Remove(a) ==
    /\ s.load = "ready" /\ s.op = None
    /\ a \in (s.loaded \ s.running)
    /\ s' = [s EXCEPT !.saved = s.saved \ {a}, !.loaded = s.loaded \ {a},
                      !.signed = s.signed \ {a},
                      !.remembered = IF s.remembered = a THEN None ELSE s.remembered,
                      !.selected = IF s.selected = a THEN None ELSE s.selected]
Transfer ==
    /\ Allowed
    /\ Source \in (s.loaded \cap s.signed)
    /\ s.selected \in (s.loaded \cap s.signed)
    /\ Source /= s.selected
    /\ s' = Start("transfer", s.selected)
HistoryCommit ==
    /\ s.op = "transfer" /\ s.running = {} /\ ~s.committed
    /\ s' = [s EXCEPT !.committed = TRUE, !.backedUp = TRUE]
TransferFails ==
    /\ s.op = "transfer" /\ ~s.committed
    /\ s' = [s EXCEPT !.op = None, !.outcome = "transferFailed"]
OpenAfterCommit ==
    /\ s.op = "transfer" /\ s.committed
    /\ s' = [s EXCEPT !.op = None, !.outcome = "switched", !.running = {s.destination},
                      !.remembered = s.destination]
LaunchFailsAfterCommit ==
    /\ s.op = "transfer" /\ s.committed
    /\ s' = [s EXCEPT !.op = None, !.outcome = IF Safe THEN "launchFailedAfterCommit" ELSE "transferFailed"]

Next ==
    \/ LoadOK \/ LoadFails \/ Add \/ Open \/ RequestLogin \/ ConfirmLogin \/ CloseOtherWindows
    \/ OpenDone \/ OpenFails \/ SignIn \/ Cancel \/ Transfer \/ HistoryCommit \/ TransferFails
    \/ OpenAfterCommit \/ LaunchFailsAfterCommit
    \/ \E a \in Accounts: Select(a) \/ Focus(a) \/ Quit(a) \/ Remove(a)

Spec == Init /\ [][Next]_s
TypeOK == /\ s.saved \subseteq Accounts /\ s.loaded \subseteq Accounts
          /\ s.running \subseteq s.saved /\ s.signed \subseteq s.saved
          /\ s.op \in (Kinds \cup {None}) /\ s.destination \in (Accounts \cup {None})
ReadErrorPreservesSaved == s.load = "error" => s.saved = {"source", "target"}
SingleOperation == ~s.overlap
CommitRemainsVisible == s.committed => s.backedUp /\ s.outcome /= "transferFailed"
LoginClosesOnlyAfterConsent == s.closedOthers => s.confirmed
SelectionIsSaved == s.selected \in (s.loaded \cup {None})
RememberedSourceIsSignedIn == s.remembered \in (s.signed \cup {None})
====
