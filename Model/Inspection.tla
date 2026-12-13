---- MODULE Inspection ----
EXTENDS Naturals

CONSTANTS Background, FreshOnly
VARIABLE s
None == 0
MaxRequests == 3
Init ==
    s = [requested |-> 1, inspecting |-> None, completed |-> None,
         published |-> None, publishedAt |-> None, windowEvent |-> FALSE,
         interfaceBlocked |-> FALSE]

Request ==
    /\ ~s.interfaceBlocked /\ s.requested < MaxRequests
    /\ s' = [s EXCEPT !.requested = @ + 1]
Start ==
    /\ s.inspecting = None /\ s.requested > s.completed
    /\ s' = [s EXCEPT !.inspecting = s.requested, !.interfaceBlocked = ~Background]
WindowEvent ==
    /\ ~s.interfaceBlocked
    /\ s' = [s EXCEPT !.windowEvent = ~@]
Finish ==
    /\ s.inspecting /= None
    /\ IF ~FreshOnly \/ s.inspecting = s.requested
       THEN s' = [s EXCEPT !.completed = s.inspecting, !.published = s.inspecting,
                           !.publishedAt = s.requested, !.inspecting = None, !.interfaceBlocked = FALSE]
       ELSE s' = [s EXCEPT !.completed = s.inspecting, !.inspecting = None, !.interfaceBlocked = FALSE]

Next == Request \/ Start \/ WindowEvent \/ Finish
Spec == Init /\ [][Next]_s
WindowCanHandleEvents == ~s.interfaceBlocked
OldInspectionNeverPublished == s.published = s.publishedAt
====
