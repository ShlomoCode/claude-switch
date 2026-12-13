---- MODULE TranscriptRouting ----
EXTENDS FiniteSets

CONSTANT Safe
VARIABLE s
Project == {"one", "two"}
None == "none"
Values == Project \cup {None, "old"}
Init ==
    \E available \in SUBSET Project:
      s = [available |-> available, output |-> [p \in Project |-> "old"],
           processed |-> {}]

Restore(p) ==
    /\ p \notin s.processed
    /\ s' = [s EXCEPT !.output[p] = IF p \in s.available THEN p
             ELSE IF Safe THEN None
             ELSE IF s.available = {} THEN "old" ELSE CHOOSE other \in s.available : TRUE,
             !.processed = s.processed \cup {p}]
Next == \E p \in Project: Restore(p)
Spec == Init /\ [][Next]_s
TypeOK == s.output \in [Project -> Values] /\ s.processed \subseteq Project
CorrectProject == \A p \in s.processed: s.output[p] \in {p, None}
MissingDoesNotExposePriorText == \A p \in (s.processed \ s.available): s.output[p] = None
====
