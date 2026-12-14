#!/usr/bin/env bash
# Runs in the Codespace. `bash run-7994.sh test` builds and tests; `bash run-7994.sh ship` signs, pushes and opens the PR.
set -uo pipefail
REPO=/workspaces/paradedb
BR=fix/7994-preserve-equivalent-orderings
BIN=$HOME/.pgrx/19.0/pgrx-install/bin
PORT=28819
LOG=$HOME/r7994
mkdir -p "$LOG"
cd "$REPO" || { echo "no $REPO"; exit 1; }

res() { echo "RESULT $1: $2" | tee -a "$LOG/summary"; }

if [ "${1:-}" = "test" ]; then
  : > "$LOG/summary"
  if ! git diff --quiet || ! git diff --cached --quiet; then echo "STOP: uncommitted changes in $REPO"; exit 1; fi
  rm -f pg_search/tests/pg_regress/expected/issue_7994.out
  df -h / | tail -1
  avail=$(df --output=avail -BG / | tail -1 | tr -dc 0-9)
  if [ "$avail" -lt 20 ]; then rm -rf target/debug/incremental target/debug/deps/*.rlib.tmp; sudo apt-get clean; df -h / | tail -1; fi

  git fetch -q origin "$BR" && git checkout -q -B "$BR" FETCH_HEAD || { echo "STOP: fetch failed"; exit 1; }
  git log --oneline -1

  # pgvector into the pgrx-managed PostgreSQL 19, as CI does
  if [ ! -f "$("$BIN/pg_config" --sharedir)/extension/vector.control" ]; then
    rm -rf /tmp/pgvector && git clone -q --depth 1 --branch v0.8.7 https://github.com/pgvector/pgvector.git /tmp/pgvector \
      && make -s -C /tmp/pgvector PG_CONFIG="$BIN/pg_config" -j"$(nproc)" >"$LOG/pgvector.log" 2>&1 \
      && make -s -C /tmp/pgvector PG_CONFIG="$BIN/pg_config" install >>"$LOG/pgvector.log" 2>&1
  fi
  [ -f "$("$BIN/pg_config" --sharedir)/extension/vector.control" ] && res pgvector ok || { res pgvector FAILED; exit 1; }

  # 1. Without the fix: the new regression SQL must hit the reported error
  git checkout -q HEAD~1 -- scan/src/scan/deferred_lookup.rs
  ( cd pg_search && cargo pgrx stop pg19 >/dev/null 2>&1; \
    cargo pgrx install --package pg_search --pg-config "$BIN/pg_config" >"$LOG/build_before.log" 2>&1 && \
    cargo pgrx start pg19 >>"$LOG/build_before.log" 2>&1 )
  built=$?
  git checkout -q HEAD -- scan/src/scan/deferred_lookup.rs
  [ $built -eq 0 ] || { res build_before FAILED; tail -30 "$LOG/build_before.log"; exit 1; }
  "$BIN/dropdb" -h localhost -p $PORT --if-exists i7994 && "$BIN/createdb" -h localhost -p $PORT i7994
  "$BIN/psql" -h localhost -p $PORT -d i7994 -f pg_search/tests/pg_regress/sql/issue_7994.sql >"$LOG/before.out" 2>&1
  if grep -q "SanityCheckPlan\|Failed to create execution plan" "$LOG/before.out"; then res before_fix "bug reproduced"; else res before_fix "NOT reproduced"; fi
  grep -m2 "ERROR" "$LOG/before.out"

  # 2. With the fix
  cargo fmt --all -- --check >"$LOG/fmt.log" 2>&1 && res fmt ok || res fmt FAILED
  ( cd pg_search && cargo pgrx regress pg19 --add issue_7994 >"$LOG/regress_new.log" 2>&1 )
  exp=pg_search/tests/pg_regress/expected/issue_7994.out
  if [ -f "$exp" ] && ! grep -q "ERROR" "$exp" && [ "$(grep -cE '^ +1$' "$exp")" -ge 3 ] && grep -qE '^ +3$' "$exp"; then
    res after_fix "query runs, returns 1 / 1,2,3 / 1"; else res after_fix FAILED; fi
  ( cd pg_search && cargo pgrx regress pg19 issue_7994 >"$LOG/regress_rerun.log" 2>&1 ) && res regress_issue_7994 ok || res regress_issue_7994 FAILED
  ( cd pg_search && cargo pgrx regress pg19 vector_search_pushdown vector_distinct_pushdown pdb_vector mpp_joinscan \
      joinscan_sortby_score rank_join_literal_lookup join_hash_dynamic_filters_sparse >"$LOG/regress_related.log" 2>&1 ) \
    && res regress_related ok || res regress_related FAILED
  git status --short pg_search/tests/pg_regress/expected | grep -v issue_7994 && res related_expected "CHANGED" || true

  # 3. Unit test that covers preserved_ordering, then clippy as CI runs it
  cargo test -p scan --no-default-features --features pg19 -- preserved_ordering >"$LOG/unit.log" 2>&1 && res unit_preserved_ordering ok || res unit_preserved_ordering FAILED
  cargo clippy -p scan --all-targets --no-default-features --features pg19 -- -D warnings --no-deps >"$LOG/clippy.log" 2>&1 && res clippy ok || res clippy FAILED

  # Regression setup disables mutable sweeps with ALTER SYSTEM; put that back
  "$BIN/psql" -h localhost -p $PORT -d postgres -qc "ALTER SYSTEM RESET paradedb.mutable_sweep_interval; SELECT pg_reload_conf();" >/dev/null 2>&1
  echo; echo "========== SUMMARY =========="; cat "$LOG/summary"; echo "============================="
  [ -f "$HOME/send.sh" ] && bash "$HOME/send.sh"
  exit 0
fi

if [ "${1:-}" = "ship" ]; then
  [ "$(git rev-parse --abbrev-ref HEAD)" = "$BR" ] || { echo "STOP: not on $BR"; exit 1; }
  [ "$(git config gpg.format)" = ssh ] && [ -f "$(git config user.signingkey)" ] || { echo "STOP: SSH signing not configured"; exit 1; }
  git fetch -q origin claude/7994-runner && git show FETCH_HEAD:pr-7994.md >"$LOG/pr.md" || { echo "STOP: no PR body"; exit 1; }
  export GIT_COMMITTER_NAME="Sumeeth HB" GIT_COMMITTER_EMAIL="sumeethofficial@gmail.com"
  git add pg_search/tests/pg_regress/expected/issue_7994.out
  git commit -q --amend --no-edit -S || { echo "STOP: commit failed"; exit 1; }
  git push -q -f origin "$BR" || { echo "STOP: push failed"; exit 1; }
  url=$(gh pr create --repo paradedb/paradedb --base main --head "sumeethofficial-svg:$BR" \
        --title "fix: keep join-key orderings through deferred fetch and decode" --body-file "$LOG/pr.md" 2>&1 | tail -1)
  echo "PR: $url"
  num=${url##*/}
  if [[ "$num" =~ ^[0-9]+$ ]]; then
    printf -- '---\nheader: stability\n---\n\n- A vector Top K over joined tables that breaks ties on a join key no longer fails planning with a `SanityCheckPlan` error.\n' \
      >"docs/project/changelog/unreleased/$num.bugfix.mdx"
    git add "docs/project/changelog/unreleased/$num.bugfix.mdx"
    git commit -q -S -m "docs: add changelog fragment for #$num" && git push -q origin "$BR" && echo "CHANGELOG pushed"
  else
    echo "STOP: PR not created: $url"
  fi
  git log --format='%h %G? %an / %cn  %s' -2
  exit 0
fi
echo "usage: bash run-7994.sh test|ship"
