#!/usr/bin/env bash
# A save in a worktree stops only one commit build in a row. While the next
# one takes long, saves are refused and native edits are allowed.
# The tested commit merges this fix with three others for saves in worktrees.
#   part 1  the new tests, with the change and without each piece of it
#   part 2  every indexer test of a file about saves or commit builds
#   part 3  formatting, vet, the linter, the edit tools, the hooks and what
#           the daemon answers them
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g -fno-strict-aliasing}" CGO_CXXFLAGS="${CGO_CXXFLAGS:--O2 -g -fno-strict-aliasing}"
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
dir=internal/indexer
merge=$(git rev-parse HEAD^)
fix=$(git rev-parse "$merge^1^1") text=$(git rev-parse "$merge^2")
base=$(git rev-parse "$fix^")
once=TestByteMutationStopsNoTwoCommitBuildsInARow
long=TestByteMutationIsRefusedDuringALongCommitBuild
part=${PART:-1}
tmp=$(mktemp -d)
bad=0
result() { # result <ok|BAD> <text> <log>
	echo "RESULT $1 $2"
	[ "$1" = ok ] && return
	bad=1
	grep -E '^ *--- FAIL|^panic:|DATA RACE|^FAIL' "$3" | head -n 40
	grep -E -B 60 -A 3 '^--- FAIL|^panic:|DATA RACE' "$3" | grep -vE '^=== |^ *--- (PASS|SKIP)' | cut -c1-600 | head -n 400
	tail -n 15 "$3" | cut -c1-600
}
run() { # run <binary> <log> <test flags>...
	local bin=$1 log=$2
	shift 2
	(cd "$dir" && "$bin" -test.v -test.timeout 70m "$@") > "$log" 2>&1
	echo $? > "$log.code"
}
gotest() { # gotest <package> <log> <pattern> <count>
	go test "${flags[@]}" -v -timeout 50m -count="$4" -run "$3" "./$1" > "$2" 2>&1
	echo $? > "$2.code"
}
passed() { # passed <text> <log> <least number of passed tests>
	local n
	n=$(grep -c '^--- PASS' "$2")
	if [ "$(cat "$2.code")" = 0 ] && [ "$n" -ge "$3" ]; then
		result ok "$1: $n passed" "$2"
	else
		result BAD "$1: exit $(cat "$2.code"), $n passed" "$2"
	fi
}
fails() { # fails <text> <log> <failing tests> <reason in the log>
	local n
	n=$(grep -E '^ *--- FAIL' "$2" | grep -vcE "FAIL: ($once|$long) ")
	if [ "$n" = "$3" ] && [ "$(grep -cF -- "$4" "$2")" = "$3" ]; then
		result ok "without $1: $n fail with \"$4\"" "$2"
	else
		result BAD "without $1: $n fail, not as expected ($3 times \"$4\")" "$2"
	fi
}
names() { # names <test file>...
	cat "$@" | grep -oE '^func Test[A-Za-z0-9_]+\(t ' | sed -E 's/^func (.*)\(t $/\1/' | sort -u
}
pattern() { # pattern < names
	echo "^($(paste -sd'|' -))\$"
}
build() { # build <binary>
	go test "${flags[@]}" -c -o "$1" "./$dir" > "$tmp/build" 2>&1 || { result BAD "build of $(basename "$1")" "$tmp/build"; exit 1; }
}
without() { # without <binary> <file>: the fix with this file as before
	git checkout -q "$base" -- "$dir/$2" || exit 2
	build "$1"
	git checkout -q "$fix" -- "$dir/$2" || exit 2
}
finish() {
	[ $bad = 0 ] && echo 'RESULT all good' || echo 'RESULT something failed'
	exit $bad
}

git log -1 --format='tested merge %H' "$merge"
git log -1 --format='this fix     %H %s' "$fix"
git log -1 --format='hook text    %H %s' "$text"
git log -1 --format='base         %H %s' "$base"

if [ "$part" = 1 ]; then
	build "$tmp/all"
	git checkout -q "$fix" -- internal cmd || exit 2
	build "$tmp/alone"
	without "$tmp/nohold" checkout_coordinator.go
	without "$tmp/nolimit" checkout_byte_mutation.go
	without "$tmp/nomark" checkout_mutation_refusal.go
	git checkout -q HEAD -- internal cmd || exit 2

	run "$tmp/alone" "$tmp/1" -test.count=20 -test.run "^($once|$long)\$" &
	run "$tmp/all" "$tmp/2" -test.count=20 -test.run "^($once|$long)\$" &
	wait
	passed 'with this fix alone, 20 times' "$tmp/1" 40
	passed 'with all fixes, 20 times' "$tmp/2" 40
	run "$tmp/nohold" "$tmp/3" -test.run "^$once\$" &
	run "$tmp/nolimit" "$tmp/4" -test.run "^$long\$" &
	run "$tmp/nomark" "$tmp/5" -test.run "^$long\$" &
	wait
	fails 'the protected build' "$tmp/3" 2 'build 2 is published'
	fails 'the limit' "$tmp/4" 2 'the save is refused before its request ends'
	fails 'refusals of a withdrawn view' "$tmp/5" 1 'native edits are allowed'

	answer=TestFileCoverageObservedStaleRefusalAndSuccessfulAdmission
	gotest cmd/gortex "$tmp/6" "^$answer\$" 5
	passed 'the answer to the hook, 5 times' "$tmp/6" 5
	git checkout -q "$base" -- cmd/gortex/daemon_controller_view.go || exit 2
	gotest cmd/gortex "$tmp/7" "^$answer\$" 1
	git checkout -q HEAD -- cmd || exit 2
	fails 'the answer for a withdrawn view' "$tmp/7" 1 'expected: "read_only"'
	words=TestStaleRefusalTextOfEveryAdmission
	gotest internal/hooks "$tmp/8" "^$words\$" 1
	passed 'the refusal text' "$tmp/8" 1
	git checkout -q "$base" -- internal/hooks/mutation_fallback.go || exit 2
	gotest internal/hooks "$tmp/9" "^$words\$" 1
	git checkout -q HEAD -- internal || exit 2
	fails 'the current text' "$tmp/9" 1 'not recognized: view_read_only: physical'
	finish
fi

if [ "$part" = 3 ]; then
	git diff --name-only "$base" "$merge" -- '*.go' | xargs gofmt -l > "$tmp/fmt"
	[ -s "$tmp/fmt" ] && result BAD 'formatting' "$tmp/fmt" || result ok 'formatting' "$tmp/fmt"
	go vet "${flags[@]}" "./$dir" ./internal/hooks ./cmd/gortex > "$tmp/vet" 2>&1 && result ok 'go vet' "$tmp/vet" || result BAD 'go vet' "$tmp/vet"

	gotest internal/hooks "$tmp/hooks" . 1
	passed 'every test of the hooks' "$tmp/hooks" 600
	names cmd/gortex/daemon_controller_*{coverage,refusal,view,probe}*_test.go cmd/gortex/probe_view*_test.go > "$tmp/names"
	gotest cmd/gortex "$tmp/answers" "$(pattern < "$tmp/names")" 1
	passed 'what the daemon answers hooks' "$tmp/answers" 35
	{
		names internal/mcp/*_test.go | grep -E '^Test(SymbolEdit|EditFile|WriteFile|ByteEdit|EditAck|BatchEdit)'
		names internal/mcp/{view_mutation_recovery,checkout_precommit_refusal,batch_reconciliation,source_pending_refusal,linked_pending_view}_test.go
	} | sort -u > "$tmp/names"
	gotest internal/mcp "$tmp/tools" "$(pattern < "$tmp/names")" 1
	passed 'edit tools' "$tmp/tools" 120

	# The linter, in the version the CI uses.
	version=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml)
	name="golangci-lint-$version-linux-amd64"
	if (cd "$tmp" && for f in "$name.tar.gz" "golangci-lint-$version-checksums.txt"; do
		curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/$f" || exit 1
	done && grep " $name.tar.gz\$" "golangci-lint-$version-checksums.txt" | sha256sum -c - && tar xzf "$name.tar.gz") > "$tmp/lint" 2>&1; then
		"$tmp/$name/golangci-lint" run --timeout=20m "./$dir/..." ./internal/hooks/... ./cmd/gortex/... > "$tmp/lint" 2>&1 &&
			result ok "golangci-lint $version" "$tmp/lint" || result BAD "golangci-lint $version" "$tmp/lint"
	else
		result BAD 'golangci-lint could not be installed' "$tmp/lint"
	fi
	finish
fi

mapfile -t files < <(grep -lE 'acquirePhysicalDemand|BeginCheckout(Physical)?Mutation|commitStageReached|BuildCommitLayer\(|resolveCommitLayer|newCheckoutMutationFixture' $dir/*_test.go | grep -v performance)
names "${files[@]}" > "$tmp/names"
echo "$(wc -l < "$tmp/names") tests in ${#files[@]} files"
build "$tmp/all"
for half in 0 1; do
	awk -v half=$half 'NR % 2 == half' "$tmp/names" > "$tmp/names.$half"
	run "$tmp/all" "$tmp/wide.$half" -test.run "$(pattern < "$tmp/names.$half")" &
done
wait
for half in 0 1; do
	log=$tmp/wide.$half
	all=$(wc -l < "$tmp/names.$half")
	pass=$(grep -c '^--- PASS' "$log")
	skip=$(grep -c '^--- SKIP' "$log")
	text="saves and commit builds, half $((half + 1)): $pass passed, $skip skipped of $all"
	if [ "$(cat "$log.code")" = 0 ] && [ $((pass + skip)) = "$all" ] && [ "$pass" -ge 150 ]; then
		result ok "$text" "$log"
		continue
	fi
	result BAD "$text, exit $(cat "$log.code")" "$log"
	# Alone and three times: does it always fail, or only under load?
	grep -E '^--- FAIL' "$log" | awk '{print $3}' | sort -u | head -n 10 | while read -r test; do
		run "$tmp/all" "$tmp/again" -test.count=3 -test.run "^$test\$"
		echo "again alone: $test passes $(grep -c "^--- PASS: $test " "$tmp/again") of 3"
	done
done
finish
