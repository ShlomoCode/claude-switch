#!/bin/sh
set -eu

cd "$(dirname "$0")"
everystate --version

for spec in AccountWorkflow HistoryTransfer TranscriptRouting Inspection SessionPins; do
    printf '\n%s\n' "$spec"
    everystate -json "$spec.tla"
done

if [ "${1:-}" != "--regressions" ]; then
    exit 0
fi

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT HUP INT TERM

expect_counterexample() {
    spec=$1
    invariant=$2
    printf 'SPECIFICATION Spec\n%s\nINVARIANT %s\nCHECK_DEADLOCK FALSE\n' "${3:-CONSTANT Safe = FALSE}" "$invariant" > "$scratch/case.cfg"
    result=0
    everystate -json -config "$scratch/case.cfg" "$spec.tla" > "$scratch/result.json" || result=$?
    if [ "$result" -ne 12 ] || ! grep -Fq "\"name\":\"$invariant\"" "$scratch/result.json"; then
        cat "$scratch/result.json"
        return 1
    fi
    printf '%s\n' "$invariant"
}

printf '\nExpected counterexamples before fixes\n'
expect_counterexample AccountWorkflow ReadErrorPreservesSaved
expect_counterexample AccountWorkflow SingleOperation
expect_counterexample AccountWorkflow CommitRemainsVisible
expect_counterexample HistoryTransfer ValidatedBeforeMutation
expect_counterexample HistoryTransfer NoUntrackedPartialResult
expect_counterexample TranscriptRouting MissingDoesNotExposePriorText
expect_counterexample Inspection WindowCanHandleEvents 'CONSTANTS Background = FALSE FreshOnly = TRUE'
expect_counterexample Inspection OldInspectionNeverPublished 'CONSTANTS Background = TRUE FreshOnly = FALSE'
expect_counterexample SessionPins TransferredPinsPresent
