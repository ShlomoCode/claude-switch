---- MODULE SessionPins ----
CONSTANT Safe
VARIABLE s

Local == {"local-a", "local-b"}
Other == {"other-view"}
Pins == Local \cup Other

Init ==
    \E source \in SUBSET Pins, target \in SUBSET Pins, transferred \in SUBSET Local:
        s = [source |-> source, target |-> target, transferred |-> transferred,
             output |-> target, done |-> FALSE]

Eligible == s.source \cap s.transferred

Copy ==
    /\ ~s.done
    /\ s' = [s EXCEPT !.done = TRUE,
                      !.output = IF Safe /\ Eligible /= {}
                                 THEN (s.target \cap Other) \cup Eligible
                                 ELSE s.target]

Spec == Init /\ [][Copy]_s
TransferredPinsPresent == s.done => Eligible \subseteq s.output
OtherPinsPreserved == s.output \cap Other = s.target \cap Other
NoNewPinsForMissingRecords == s.output \ s.target \subseteq s.transferred
====
