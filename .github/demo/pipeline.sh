#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
shopt -s nullglob

# The run and commit identify a plan. The attempt only names the output file.
: "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}" "${GITHUB_SHA:?}"
: "${ITEM_COUNT:?}" "${UNIT_COUNT:?}"
[[ $ITEM_COUNT =~ ^[1-9][0-9]*$ && $UNIT_COUNT =~ ^[1-9][0-9]*$ ]] || exit 2

matrix() {
    local stage=$1 count=$2 cap=$3
    jq -cn --argjson n "$count" --argjson cap "$cap" '
        ([$n, $cap] | min) as $size |
        {include: [range(1; $size + 1) | {slot: ., workers: $size}]}
    ' > "$stage.json"
    printf '%s=%s\n' "$stage" "$(cat "$stage.json")" >> "$GITHUB_OUTPUT"
}

# Each synthetic item is built once. Its identifier is reused by every unit
# mapped to it and must survive both the stage boundary and the retry.
expected() {
    local stage=$1 slot=${2:-1} workers=${3:-1} n=$UNIT_COUNT
    if [[ $stage == build ]]; then n=$ITEM_COUNT; fi
    awk -v n="$n" -v m="$ITEM_COUNT" -v start="$slot" -v step="$workers" \
        -v key="$GITHUB_RUN_ID/$GITHUB_SHA" 'BEGIN {
        for (i = start; i <= n; i += step)
            printf "%06d\t%s/item-%04d\n", i, key, 1 + (i-1) % m
    }' | sort
}

collect() {
    local files=(receipts/"$1"-*.tsv)
    if (( ${#files[@]} )); then sort "${files[@]}"; fi
}

verify() {
    local stage=$1
    expected "$stage" > wanted.tsv
    collect "$stage" > actual.tsv
    if ! cmp -s wanted.tsv actual.tsv; then
        echo "::error::Missing, duplicate or incorrect receipts in $stage"
        exit 1
    fi
    printf '%s verified: %s receipts\n' "$stage" "$(wc -l < actual.tsv)" | tee -a "$GITHUB_STEP_SUMMARY"
}

batch() {
    local stage=$1 slot=$2 workers=$3
    [[ $slot =~ ^[1-9][0-9]*$ && $workers =~ ^[1-9][0-9]*$ ]] || exit 2
    (( slot <= workers )) || exit 2
    case "$stage" in
        build) ;;
        dev) verify build ;;
        promotion) verify build; verify dev ;;
        *) exit 2 ;;
    esac
    mkdir -p out
    local out="out/$stage-$slot-$GITHUB_RUN_ATTEMPT.tsv"
    expected "$stage" "$slot" "$workers" > shard.tsv
    collect "$stage-$slot" > prior.tsv
    comm -13 shard.tsv prior.tsv > unexpected.tsv
    if [[ -s unexpected.tsv ]]; then
        echo "::error::Receipt does not belong to this batch or is duplicated"
        exit 1
    fi
    comm -23 shard.tsv prior.tsv > remaining.tsv
    if [[ $stage == dev && $slot == 3 && $GITHUB_RUN_ATTEMPT == 1 ]]; then
        head -n 7 remaining.tsv > "$out"
        echo "Intentional interruption after 7 units in dev batch 3." | tee -a "$GITHUB_STEP_SUMMARY"
        exit 42
    fi
    cp remaining.tsv "$out"
    printf '%s batch %s: resumed %s, processed %s\n' \
        "$stage" "$slot" "$(wc -l < prior.tsv)" "$(wc -l < "$out")" | tee -a "$GITHUB_STEP_SUMMARY"
}

case "$1" in
    plan)
        matrix build "$ITEM_COUNT" 3
        matrix dev "$UNIT_COUNT" 6
        matrix promotion "$UNIT_COUNT" 4
        {
            echo '## Synthetic pipeline'
            echo "Simulate $ITEM_COUNT items and $UNIT_COUNT units. Nothing is published or deployed."
            echo 'Dev batch 3 stops after seven units on the first attempt.'
            echo 'Promotion requires every dev batch to succeed. Only rerun failed jobs.'
        } >> "$GITHUB_STEP_SUMMARY"
        ;;
    batch) batch "$2" "$3" "$4" ;;
    audit)
        verify build
        if [[ ${DEV_RESULT:-} == failure && $GITHUB_RUN_ATTEMPT == 1 && ${PROMOTION_RESULT:-} == skipped ]]; then
            # The failed batch remains red. Check exactly which units are missing.
            expected dev > all.tsv
            expected dev 3 6 | tail -n +8 > missing.tsv
            comm -23 all.tsv missing.tsv > partial.tsv
            collect dev > actual.tsv
            cmp partial.tsv actual.tsv
            collect promotion > promoted.tsv
            [[ ! -s promoted.tsv ]]
            echo "Interrupted as expected: $(wc -l < actual.tsv) dev receipts, no promotion." | tee -a "$GITHUB_STEP_SUMMARY"
        else
            verify dev
            verify promotion
            echo "All synthetic units verified exactly once per stage." | tee -a "$GITHUB_STEP_SUMMARY"
        fi
        ;;
    *) exit 2 ;;
esac
