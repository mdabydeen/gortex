#!/usr/bin/env bash
# Timing check for PR #2852 "Keep function-value callers consistent across
# indexing paths" (head 28f6a228d5da57529b35b70a1f1445b7f015cb4e).
#
# The change makes the fn-value callback gate look up each registration's full
# edge key first, refresh weaker name-only rows in place (ReindexEdges) and add
# only the new rows (AddBatch). A chunk with both now opens two SQLite write
# transactions instead of one. This check times that on one machine:
#
#   A  main: the commit this check was started on (HEAD^)
#   B  A merged with the PR head (git merge-tree)
#
# Both arms get the same test file in internal/indexer (written below), are
# built once each, and run alternately A B B A, two pairs per block.
#
#   PART=1  full index of this repository (tracked path): wall time, the
#           fn-value pass's own time, a whole-graph rerun of the gate
#   PART=2  the same for go.uber.org/zap v1.28.0 (tracked and configured
#           paths), plus the equality of callers across the two paths
#   PART=3  save latency on zap (zapcore/json_encoder_test.go, a line added
#           and removed above its fn-value uses) and write transactions per save
#
# Each part ends with RESULT lines. Start it with three parts and 120 minutes.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 1
export CGO_ENABLED=1
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g -fno-strict-aliasing}" CGO_CXXFLAGS="${CGO_CXXFLAGS:--O2 -g -fno-strict-aliasing}"
PART=${PART:-1}
PR=2852
PR_SHA=28f6a228d5da57529b35b70a1f1445b7f015cb4e
ZAP_TAG=v1.28.0
BLOCKS=${CHECK_BLOCKS:-6}          # A B B A blocks: 6 blocks = 12 pairs = 12 runs per arm
MIN_BLOCKS=${CHECK_MIN_BLOCKS:-3}  # never fewer than 6 pairs unless the hard limit is near
JOB_MIN=${CHECK_JOB_MINUTES:-120}  # must match the minutes given to the wrapper
BUDGET=$(( (JOB_MIN - 25) * 60 ))  # no new block past this (seconds from start)
HARD=$(( (JOB_MIN - 12) * 60 ))    # not even the minimum blocks past this
START=$SECONDS

case "$PART" in
1|2|3) ;;
*) echo "parts 1 to 3 only; part $PART has nothing to do"; exit 0 ;;
esac

work=${RUNNER_TEMP:-/tmp}/pr2852-part$PART
rm -rf "$work"
mkdir -p "$work/bin" "$work/logs"
MEASURE=$work/measure.txt
: > "$MEASURE"

fail_setup() {
	echo "RESULT setup: $*"
	exit 1
}

echo "== environment"
echo "checkout $(git rev-parse HEAD)  part $PART"
go version
echo "cpus $(nproc)"
free -m | head -2
df -h "${RUNNER_TEMP:-/tmp}" | tail -1
git --version
python3 --version
CC_BIN=$(go env CC)
echo "CGO_ENABLED=$(go env CGO_ENABLED) CC=$CC_BIN: $({ "$CC_BIN" --version 2>/dev/null || echo 'not found'; } | head -1)"
echo "CGO_CFLAGS=$CGO_CFLAGS"

echo "== commits"
A=$(git rev-parse HEAD^)
git fetch -q origin main 2>/dev/null || true
if ! git cat-file -e "$PR_SHA^{commit}" 2>/dev/null; then
	git fetch -q origin "$PR_SHA" 2>/dev/null ||
		git fetch -q origin "+refs/pull/$PR/head:refs/remotes/pr/$PR" 2>/dev/null || true
fi
git cat-file -e "$PR_SHA^{commit}" 2>/dev/null || fail_setup "the PR head $PR_SHA could not be fetched"
live=$(git ls-remote origin "refs/pull/$PR/head" 2>/dev/null | cut -f1)
[ -z "$live" ] || [ "$live" = "$PR_SHA" ] || echo "note: the PR head is now $live; this check measures $PR_SHA"
# Started on the PR head instead of main: measure against main.
if git merge-base --is-ancestor "$PR_SHA" "$A" 2>/dev/null; then
	echo "note: HEAD^ contains the PR; arm A is origin/main"
	A=$(git rev-parse origin/main)
	git merge-base --is-ancestor "$PR_SHA" "$A" && fail_setup "origin/main already contains the PR"
fi
base=$(git merge-base "$A" "$PR_SHA")
echo "A (main) $A"
echo "origin/main $(git rev-parse -q --verify origin/main || echo unknown)"
echo "PR head $PR_SHA, merge base $base"
export GIT_AUTHOR_NAME=check GIT_AUTHOR_EMAIL=check@example.com GIT_COMMITTER_NAME=check GIT_COMMITTER_EMAIL=check@example.com
merged=$(git merge-tree --write-tree "$A" "$PR_SHA" 2>&1)
mt=$?
if [ $mt -eq 0 ]; then
	B=$(git commit-tree "$(echo "$merged" | head -1)" -p "$A" -p "$PR_SHA" -m "check: main with PR $PR") || fail_setup "commit-tree"
	git worktree add -q --detach "$work/B" "$B" || fail_setup "worktree B"
elif [ $mt -eq 1 ]; then
	echo "$merged" | head -20
	fail_setup "the PR does not merge cleanly into $A"
else
	# A git without merge-tree --write-tree: merge in the worktree.
	echo "merge-tree unavailable (exit $mt); merging in a worktree"
	git worktree add -q --detach "$work/B" "$A" || fail_setup "worktree B"
	git -C "$work/B" merge -q --no-edit --no-ff "$PR_SHA" || fail_setup "the PR does not merge cleanly into $A"
	B=$(git -C "$work/B" rev-parse HEAD)
fi
echo "B (main + PR) $B"
git diff --quiet "$A" "$B" -- internal/resolver/fn_value_gate.go && fail_setup "B has the same fn_value_gate.go as A"
git diff --stat "$A" "$B" | tail -5
git worktree add -q --detach "$work/A" "$A" || fail_setup "worktree A"

# The test file, the same bytes in both arms.
cat > "$work/pr2852_timing_test.go" <<'PR2852_GO_EOF'
package indexer

// Timing check for "keep function-value callers consistent across indexing
// paths". check-2852.sh drops this file, unchanged, into internal/indexer of
// both arms (main, and main merged with the change), builds one test binary
// per arm and runs them alternately. It uses only API both arms have.
//
// It runs only when PR2852_MODE is set:
//
//	index     index one repository (PR2852_PATH=tracked: TrackRepo, the
//	          production path; configured: IndexAll, the config fixture) and
//	          report the wall time, the fn-value pass's own row from the
//	          framework report, and a direct whole-graph rerun of the gate.
//	save      track zap, then save zapcore/json_encoder_test.go PR2852_SAVES
//	          times, adding and removing one line above its fn-value uses, and
//	          report the save latency and the write transactions per save.
//	equality  count the distinct sources pointing at the symbols named in the
//	          change's description, after a configured index, a tracked index
//	          and a save on the tracked one.

import (
	"context"
	"fmt"
	"hash/fnv"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"
	"go.uber.org/zap/zaptest/observer"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/graph/store_sqlite"
	"github.com/zzet/gortex/internal/parser"
	"github.com/zzet/gortex/internal/parser/languages"
	"github.com/zzet/gortex/internal/resolver"
	"github.com/zzet/gortex/internal/search"
)

const (
	pr2852SaveFile   = "zapcore/json_encoder_test.go"
	pr2852SaveAnchor = "zapcore.LowercaseLevelEncoder"
	pr2852DerivedLog = "incremental derived passes complete"
)

type pr2852Target struct {
	label, name, suffix string
}

// The symbols of the change's description, in zap v1.28.0.
var pr2852Targets = []pr2852Target{
	{"ISO8601TimeEncoder", "ISO8601TimeEncoder", "zapcore/encoder.go::ISO8601TimeEncoder"},
	{"LowercaseLevelEncoder", "LowercaseLevelEncoder", "zapcore/encoder.go::LowercaseLevelEncoder"},
	{"ShortCallerEncoder", "ShortCallerEncoder", "zapcore/encoder.go::ShortCallerEncoder"},
	{"SugaredLogger.Warn", "Warn", "sugar.go::SugaredLogger.Warn"},
}

func TestPR2852Check(t *testing.T) {
	mode := os.Getenv("PR2852_MODE")
	if mode == "" {
		t.Skip("PR2852_MODE is not set")
	}
	switch mode {
	case "index":
		pr2852Index(t)
	case "save":
		pr2852Save(t)
	case "equality":
		pr2852Equality(t)
	default:
		t.Fatalf("unknown PR2852_MODE %q", mode)
	}
}

func pr2852Env(t *testing.T, name string) string {
	t.Helper()
	v := os.Getenv(name)
	if v == "" {
		t.Fatalf("%s is not set", name)
	}
	return v
}

func pr2852EnvInt(name string, fallback int) int {
	if v, err := strconv.Atoi(os.Getenv(name)); err == nil && v > 0 {
		return v
	}
	return fallback
}

func pr2852Tag() string {
	return fmt.Sprintf("arm=%s pair=%s", os.Getenv("PR2852_ARM"), os.Getenv("PR2852_PAIR"))
}

// pr2852Open opens a fresh SQLite store and a MultiIndexer over all language
// extractors. repos lists the configured repositories; nil is the empty config
// TrackRepo starts from. The caller closes both with pr2852Close.
func pr2852Open(t *testing.T, logger *zap.Logger, repos []config.RepoEntry) (*MultiIndexer, *store_sqlite.Store) {
	t.Helper()
	dir := t.TempDir()
	store, err := store_sqlite.Open(filepath.Join(dir, "g.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	gc := &config.GlobalConfig{Repos: repos}
	gc.SetConfigPath(filepath.Join(dir, "config.yaml"))
	if err := gc.Save(); err != nil {
		t.Fatal(err)
	}
	cm, err := config.NewConfigManager(gc.ConfigPath())
	if err != nil {
		t.Fatal(err)
	}
	reg := parser.NewRegistry()
	languages.RegisterAll(reg)
	return NewMultiIndexer(store, reg, search.NewNull(), cm, logger), store
}

func pr2852Close(t *testing.T, mi *MultiIndexer, store *store_sqlite.Store) {
	t.Helper()
	if err := mi.Close(context.Background()); err != nil {
		t.Errorf("close indexer: %v", err)
	}
	if err := store.Close(); err != nil {
		t.Errorf("close store: %v", err)
	}
}

// pr2852FnValueRows sums the fn-value pass's rows of every framework report
// the index logged (resolver.SynthCount, key per_synthesizer).
func pr2852FnValueRows(entries []observer.LoggedEntry) (millis int64, edges, rows int) {
	for _, entry := range entries {
		for _, field := range entry.Context {
			if field.Key != "per_synthesizer" {
				continue
			}
			per, ok := field.Interface.([]resolver.SynthCount)
			if !ok {
				continue
			}
			for _, count := range per {
				if count.Name == resolver.SynthFnValueCallback {
					millis += count.Millis
					edges += count.Edges
					rows++
				}
			}
		}
	}
	return millis, edges, rows
}

func pr2852IntField(entry observer.LoggedEntry, key string) (int64, bool) {
	for _, field := range entry.Context {
		if field.Key != key {
			continue
		}
		switch field.Type {
		case zapcore.Int64Type, zapcore.Int32Type, zapcore.Int16Type, zapcore.Int8Type,
			zapcore.Uint64Type, zapcore.Uint32Type, zapcore.Uint16Type, zapcore.Uint8Type:
			return field.Integer, true
		}
	}
	return 0, false
}

// pr2852Rerun times one whole-graph pass of the gate over the indexed store,
// where every registration is already present.
func pr2852Rerun(store graph.Store) (d time.Duration, txns int64, ok bool) {
	defer func() {
		if r := recover(); r != nil {
			fmt.Printf("INFO rerun panicked: %v\n", r)
			ok = false
		}
	}()
	before := store_sqlite.WriteTransactionsBegun()
	start := time.Now()
	resolver.ResolveFnValueCallbacks(store)
	return time.Since(start), store_sqlite.WriteTransactionsBegun() - before, true
}

func pr2852Index(t *testing.T) {
	root := pr2852Env(t, "PR2852_REPO_PATH")
	name := pr2852Env(t, "PR2852_REPO_NAME")
	path := os.Getenv("PR2852_PATH")
	if path == "" {
		path = "tracked"
	}
	core, logs := observer.New(zapcore.InfoLevel)
	entry := config.RepoEntry{Name: name, Path: root}
	var repos []config.RepoEntry
	if path == "configured" {
		repos = []config.RepoEntry{entry}
	}
	mi, store := pr2852Open(t, zap.New(core), repos)
	defer pr2852Close(t, mi, store)

	txBefore := store_sqlite.WriteTransactionsBegun()
	start := time.Now()
	var result *IndexResult
	switch path {
	case "configured":
		results, err := mi.IndexAll()
		if err != nil {
			t.Fatal(err)
		}
		result = results[name]
	case "tracked":
		r, err := mi.TrackRepo(entry)
		if err != nil {
			t.Fatal(err)
		}
		result = r
	default:
		t.Fatalf("unknown PR2852_PATH %q", path)
	}
	wall := time.Since(start)
	indexTx := store_sqlite.WriteTransactionsBegun() - txBefore
	nodes, edges, failed := 0, 0, 0
	if result != nil {
		nodes, edges, failed = result.NodeCount, result.EdgeCount, len(result.FailedFiles)
	}
	fnMillis, fnEdges, fnRows := pr2852FnValueRows(logs.TakeAll())
	fnValue := "NA"
	if fnRows > 0 {
		fnValue = strconv.FormatInt(fnMillis, 10)
	}

	// Three reruns; the median is reported.
	var reruns []time.Duration
	var rerunTx int64
	for i := 0; i < 3; i++ {
		d, tx, ok := pr2852Rerun(store)
		if !ok {
			reruns = nil
			break
		}
		reruns = append(reruns, d)
		rerunTx = tx
	}
	rerun := "NA"
	if len(reruns) > 0 {
		sort.Slice(reruns, func(i, j int) bool { return reruns[i] < reruns[j] })
		rerun = strconv.FormatFloat(float64(reruns[len(reruns)/2])/float64(time.Microsecond), 'f', 1, 64)
	}
	fmt.Printf("MEASURE kind=index repo=%s path=%s %s wall_ms=%.1f fnvalue_ms=%s fnvalue_rows=%d fnvalue_edges=%d rerun_us=%s rerun_tx=%d index_tx=%d nodes=%d edges=%d failed_files=%d\n",
		name, path, pr2852Tag(), float64(wall)/float64(time.Millisecond), fnValue, fnRows, fnEdges, rerun, rerunTx, indexTx, nodes, edges, failed)
}

// pr2852Variant is the saved file: odd saves add one comment line above the
// first fn-value use, even saves take it out again, so the uses' lines move by
// one on every save.
func pr2852Variant(t *testing.T, orig string, k int) string {
	t.Helper()
	at := strings.Index(orig, pr2852SaveAnchor)
	if at < 0 {
		t.Fatalf("RESULT setup: %s has no %s", pr2852SaveFile, pr2852SaveAnchor)
	}
	lineStart := strings.LastIndex(orig[:at], "\n") + 1
	if k%2 == 0 {
		return orig
	}
	return orig[:lineStart] + "\t\t// check save " + strconv.Itoa(k) + "\n" + orig[lineStart:]
}

func pr2852Percentile(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return math.NaN()
	}
	i := int(math.Ceil(p*float64(len(sorted)))) - 1
	if i < 0 {
		i = 0
	}
	if i >= len(sorted) {
		i = len(sorted) - 1
	}
	return sorted[i]
}

func pr2852MedianInt(values []int64) float64 {
	if len(values) == 0 {
		return math.NaN()
	}
	s := append([]int64(nil), values...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	if len(s)%2 == 1 {
		return float64(s[len(s)/2])
	}
	return float64(s[len(s)/2-1]+s[len(s)/2]) / 2
}

func pr2852MeanInt(values []int64) float64 {
	if len(values) == 0 {
		return math.NaN()
	}
	var sum int64
	for _, v := range values {
		sum += v
	}
	return float64(sum) / float64(len(values))
}

// pr2852Sources counts the distinct sources of calls and references into the
// target (the depth-one callers and usages) and hashes their sorted IDs.
func pr2852Sources(store graph.Store, target pr2852Target) (int, string) {
	id := ""
	for _, name := range []string{target.name, target.label} {
		for _, node := range store.FindNodesByName(name) {
			if node != nil && strings.HasSuffix(node.ID, target.suffix) {
				id = node.ID
				break
			}
		}
		if id != "" {
			break
		}
	}
	if id == "" {
		return -1, "none"
	}
	set := make(map[string]struct{})
	for _, edge := range store.GetInEdges(id) {
		if edge != nil && (edge.Kind == graph.EdgeCalls || edge.Kind == graph.EdgeReferences) {
			set[edge.From] = struct{}{}
		}
	}
	ids := make([]string, 0, len(set))
	for from := range set {
		ids = append(ids, from)
	}
	sort.Strings(ids)
	h := fnv.New32a()
	_, _ = h.Write([]byte(strings.Join(ids, "\n")))
	return len(ids), fmt.Sprintf("%08x", h.Sum32())
}

func pr2852Save(t *testing.T) {
	root := pr2852Env(t, "PR2852_REPO_PATH")
	name := pr2852Env(t, "PR2852_REPO_NAME")
	saves := pr2852EnvInt("PR2852_SAVES", 30)
	warm := pr2852EnvInt("PR2852_WARM_SAVES", 2)
	pause := time.Duration(pr2852EnvInt("PR2852_PAUSE_MS", 100)) * time.Millisecond

	core, logs := observer.New(zapcore.InfoLevel)
	mi, store := pr2852Open(t, zap.New(core), nil)
	defer pr2852Close(t, mi, store)
	entry := config.RepoEntry{Name: name, Path: root}
	if _, err := mi.TrackRepo(entry); err != nil {
		t.Fatal(err)
	}
	logs.TakeAll()
	fileNodes := len(store.GetFileNodes(name + "/" + pr2852SaveFile))

	path := filepath.Join(root, filepath.FromSlash(pr2852SaveFile))
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	orig := string(raw)
	time.Sleep(time.Second)

	var latencies []float64
	var txns, turns, fwTxns, fwMillis []int64
	var reused, resolved int64
	logged := 0
	for k := 1; k <= warm+saves; k++ {
		if err := os.WriteFile(path, []byte(pr2852Variant(t, orig, k)), 0o644); err != nil {
			t.Fatal(err)
		}
		tx0, turns0 := store_sqlite.WriteTransactionsBegun(), store.WriterTurns()
		start := time.Now()
		_, err := mi.IncrementalReindexRepo(name, []string{path})
		elapsed := time.Since(start)
		tx, turn := store_sqlite.WriteTransactionsBegun()-tx0, store.WriterTurns()-turns0
		if err != nil {
			t.Fatalf("save %d: %v", k, err)
		}
		var fwTx, fwMs int64
		seen := false
		for _, e := range logs.TakeAll() {
			if e.Message != pr2852DerivedLog {
				continue
			}
			seen = true
			if v, ok := pr2852IntField(e, "framework_txns"); ok {
				fwTx += v
			}
			if v, ok := pr2852IntField(e, "framework_ms"); ok {
				fwMs += v
			}
			if k > warm {
				if v, ok := pr2852IntField(e, "fn_value_reused"); ok {
					reused += v
				}
				if v, ok := pr2852IntField(e, "fn_value_resolved"); ok {
					resolved += v
				}
			}
		}
		time.Sleep(pause)
		if k <= warm {
			continue
		}
		latencies = append(latencies, float64(elapsed)/float64(time.Millisecond))
		txns = append(txns, tx)
		turns = append(turns, turn)
		fwTxns = append(fwTxns, fwTx)
		fwMillis = append(fwMillis, fwMs)
		if seen {
			logged++
		}
	}
	sorted := append([]float64(nil), latencies...)
	sort.Float64s(sorted)
	var sum float64
	for _, v := range latencies {
		sum += v
	}
	isoSources, isoHash := pr2852Sources(store, pr2852Targets[0])
	fmt.Printf("MEASURE kind=save repo=%s %s saves=%d p50_ms=%.3f p95_ms=%.3f mean_ms=%.3f max_ms=%.3f tx_med=%.1f tx_mean=%.2f turns_med=%.1f fwtx_med=%.1f fwtx_mean=%.2f fwms_med=%.1f fn_reused=%d fn_resolved=%d derived_logged=%d file_nodes=%d iso_sources=%d iso_hash=%s\n",
		name, pr2852Tag(), len(latencies), pr2852Percentile(sorted, 0.50), pr2852Percentile(sorted, 0.95), sum/float64(len(latencies)), sorted[len(sorted)-1],
		pr2852MedianInt(txns), pr2852MeanInt(txns), pr2852MedianInt(turns), pr2852MedianInt(fwTxns), pr2852MeanInt(fwTxns), pr2852MedianInt(fwMillis),
		reused, resolved, logged, fileNodes, isoSources, isoHash)
}

func pr2852Equality(t *testing.T) {
	root := pr2852Env(t, "PR2852_REPO_PATH")
	name := pr2852Env(t, "PR2852_REPO_NAME")
	entry := config.RepoEntry{Name: name, Path: root}
	type counts struct {
		n    int
		hash string
	}
	count := func(store graph.Store) []counts {
		out := make([]counts, len(pr2852Targets))
		for i, target := range pr2852Targets {
			out[i].n, out[i].hash = pr2852Sources(store, target)
		}
		return out
	}

	mi, store := pr2852Open(t, zap.NewNop(), []config.RepoEntry{entry})
	if _, err := mi.IndexAll(); err != nil {
		t.Fatal(err)
	}
	configured := count(store)
	pr2852Close(t, mi, store)

	mi, store = pr2852Open(t, zap.NewNop(), nil)
	defer pr2852Close(t, mi, store)
	if _, err := mi.TrackRepo(entry); err != nil {
		t.Fatal(err)
	}
	tracked := count(store)

	path := filepath.Join(root, filepath.FromSlash(pr2852SaveFile))
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(pr2852Variant(t, string(raw), 1)), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := mi.IncrementalReindexRepo(name, []string{path}); err != nil {
		t.Fatal(err)
	}
	saved := count(store)
	for i, target := range pr2852Targets {
		fmt.Printf("MEASURE kind=equality %s sym=%s configured=%d tracked=%d saved=%d configured_hash=%s tracked_hash=%s saved_hash=%s\n",
			pr2852Tag(), target.label, configured[i].n, tracked[i].n, saved[i].n, configured[i].hash, tracked[i].hash, saved[i].hash)
	}
}
PR2852_GO_EOF
sum=$(sha256sum "$work/pr2852_timing_test.go" | cut -c1-16)
echo "test file sha256 $sum"
for arm in A B; do
	[ ! -e "$work/$arm/internal/indexer/pr2852_timing_test.go" ] || fail_setup "arm $arm already has pr2852_timing_test.go"
	cp "$work/pr2852_timing_test.go" "$work/$arm/internal/indexer/pr2852_timing_test.go"
done

echo "== build"
for arm in A B; do
	t0=$SECONDS
	if ! (cd "$work/$arm" && go test -trimpath -c -o "$work/bin/$arm.test" ./internal/indexer/) > "$work/logs/build-$arm.log" 2>&1; then
		tail -n 60 "$work/logs/build-$arm.log"
		fail_setup "the test binary of arm $arm did not build"
	fi
	echo "built arm $arm in $((SECONDS - t0)) s"
	listed=$(cd "$work/$arm/internal/indexer" && "$work/bin/$arm.test" -test.list '^TestPR2852Check$' 2>&1)
	echo "arm $arm tests listed: ${listed:-none}"
	[ "$listed" = TestPR2852Check ] || fail_setup "TestPR2852Check is not in the test binary of arm $arm"
done

echo "== sources"
ZAP_SRC=$work/zap-src
ZAP_RUN=$work/zap-run
GORTEX_SRC=$work/src-gortex
get_zap() {
	if git clone -q --depth 1 --branch "$ZAP_TAG" https://github.com/uber-go/zap.git "$ZAP_SRC" 2>/dev/null; then
		return 0
	fi
	echo "clone failed; taking zap $ZAP_TAG from the module cache"
	rm -rf "$ZAP_SRC"
	local dir
	dir=$(go mod download -json "go.uber.org/zap@$ZAP_TAG" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["Dir"])') || return 1
	cp -R "$dir" "$ZAP_SRC" && chmod -R u+w "$ZAP_SRC" &&
		git -C "$ZAP_SRC" init -q && git -C "$ZAP_SRC" add -A &&
		git -C "$ZAP_SRC" -c user.name=check -c user.email=check@example.com commit -qm "zap $ZAP_TAG"
}
fresh_zap() {
	rm -rf "$ZAP_RUN" && cp -a "$ZAP_SRC" "$ZAP_RUN"
}
if [ "$PART" = 1 ]; then
	git worktree add -q --detach "$GORTEX_SRC" "$A" || fail_setup "worktree of the indexed tree"
	echo "indexing this repository at $A: $(git -C "$GORTEX_SRC" ls-files | wc -l) tracked files"
else
	get_zap || fail_setup "zap $ZAP_TAG could not be fetched"
	echo "zap $ZAP_TAG at $(git -C "$ZAP_SRC" rev-parse HEAD), $(git -C "$ZAP_SRC" ls-files | wc -l) files"
	grep -q 'zapcore.LowercaseLevelEncoder' "$ZAP_SRC/zapcore/json_encoder_test.go" || fail_setup "zapcore/json_encoder_test.go has no fn-value use to move"
fi

# run_one <arm> <pair> <label> [NAME=value ...]: one process of one arm's
# test binary; its MEASURE lines go to $MEASURE.
run_one() {
	local arm=$1 pair=$2 label=$3
	shift 3
	local log="$work/logs/run-$label-$arm-$pair.log" t0=$SECONDS status
	(cd "$work/$arm/internal/indexer" && env PR2852_ARM="$arm" PR2852_PAIR="$pair" "$@" \
		"$work/bin/$arm.test" -test.run '^TestPR2852Check$' -test.v -test.count=1 -test.timeout 30m) > "$log" 2>&1
	status=$?
	if ! grep -q '^MEASURE ' "$log"; then
		echo "run $label arm $arm pair $pair: no MEASURE line (exit $status); last 60 lines:"
		tail -n 60 "$log"
		return 1
	fi
	grep '^MEASURE ' "$log" >> "$MEASURE"
	echo "$(date -u +%T) $label arm $arm pair $pair: $((SECONDS - t0)) s $(grep '^MEASURE ' "$log" | tail -1 | grep -oE '(wall_ms|fnvalue_ms|p95_ms|tx_med|fwtx_med)=[^ ]+' | tr '\n' ' ')"
	if [ $status -ne 0 ]; then
		echo "run $label arm $arm pair $pair exited $status"
		tail -n 30 "$log"
		return 1
	fi
}

# unit <arm> <pair>: one A or B run of this part's measurement.
unit() {
	local arm=$1 pair=$2
	case "$PART" in
	1)
		git -C "$GORTEX_SRC" clean -fdxq
		run_one "$arm" "$pair" index-gortex PR2852_MODE=index PR2852_PATH=tracked \
			PR2852_REPO_NAME=gortex PR2852_REPO_PATH="$GORTEX_SRC"
		;;
	2)
		fresh_zap && run_one "$arm" "$pair" index-zap-tracked PR2852_MODE=index PR2852_PATH=tracked \
			PR2852_REPO_NAME=zap PR2852_REPO_PATH="$ZAP_RUN" &&
			fresh_zap && run_one "$arm" "$pair" index-zap-configured PR2852_MODE=index PR2852_PATH=configured \
			PR2852_REPO_NAME=zap PR2852_REPO_PATH="$ZAP_RUN"
		;;
	3)
		fresh_zap && run_one "$arm" "$pair" save-zap PR2852_MODE=save PR2852_SAVES=30 PR2852_WARM_SAVES=2 \
			PR2852_REPO_NAME=zap PR2852_REPO_PATH="$ZAP_RUN"
		;;
	esac
}

echo "== runs (A B B A; pair 0 is the warm-up and is not counted)"
RUN_FAILED=""
STOP_NOTE=""
t0=$SECONDS
if unit A 0 && unit B 0; then
	est=$((2 * (SECONDS - t0)))
	for b in $(seq 1 "$BLOCKS"); do
		now=$((SECONDS - START))
		if [ "$b" -gt "$MIN_BLOCKS" ] && [ $((now + est)) -gt "$BUDGET" ]; then
			STOP_NOTE="stopped after $((b - 1)) blocks: the next block (about $est s) would pass the time budget"
			break
		fi
		if [ $((now + est)) -gt "$HARD" ]; then
			STOP_NOTE="stopped after $((b - 1)) blocks, below the minimum: the next block (about $est s) would pass the job limit"
			break
		fi
		p1=$((2 * b - 1))
		p2=$((2 * b))
		tb=$SECONDS
		unit A $p1 && unit B $p1 && unit B $p2 && unit A $p2 || {
			RUN_FAILED="a run of block $b failed"
			break
		}
		est=$((SECONDS - tb))
	done
else
	RUN_FAILED="the warm-up run failed"
fi
[ -z "$STOP_NOTE" ] || echo "note: $STOP_NOTE"

if [ "$PART" = 2 ] && [ -z "$RUN_FAILED" ]; then
	echo "== equality (configured index, tracked index, save on the tracked one)"
	for arm in B A; do
		fresh_zap && run_one "$arm" 0 equality-zap PR2852_MODE=equality PR2852_REPO_NAME=zap PR2852_REPO_PATH="$ZAP_RUN" ||
			echo "RESULT equality arm $arm: the equality run failed (see the log above)"
	done
fi

echo "== measurements"
cat "$MEASURE"

cat > "$work/aggregate.py" <<'PR2852_PY_EOF'
import math
import random
import statistics as st
import sys

measure_path, part = sys.argv[1], sys.argv[2]
rows = []
with open(measure_path) as f:
    for line in f:
        if not line.startswith("MEASURE "):
            continue
        kv = {}
        for tok in line.split()[1:]:
            if "=" in tok:
                k, v = tok.split("=", 1)
                kv[k] = v
        rows.append(kv)


def num(v):
    try:
        x = float(v)
    except (TypeError, ValueError):
        return None
    return None if math.isnan(x) else x


def pairs(kind, metric, **filt):
    out = {}
    for r in rows:
        if r.get("kind") != kind or any(r.get(k) != v for k, v in filt.items()):
            continue
        p = int(r.get("pair", "0") or 0)
        v = num(r.get(metric))
        if p <= 0 or v is None:
            continue
        out.setdefault(p, {})[r.get("arm")] = v
    return {p: x for p, x in out.items() if "A" in x and "B" in x}


T975 = [12.706, 4.303, 3.182, 2.776, 2.571, 2.447, 2.365, 2.306, 2.262, 2.228,
        2.201, 2.179, 2.160, 2.145, 2.131, 2.120, 2.110, 2.101, 2.093, 2.086]


def boot_ci(rs, n=10000):
    rng = random.Random(2852)
    meds = sorted(st.median([rng.choice(rs) for _ in rs]) for _ in range(n))
    return meds[int(0.025 * n)], meds[int(0.975 * n) - 1]


def t_ci(rs):
    logs = [math.log(r) for r in rs]
    if len(logs) < 2:
        return float("nan"), float("nan")
    m, s = st.mean(logs), st.stdev(logs)
    t = T975[len(logs) - 2] if len(logs) - 2 < len(T975) else 1.96
    h = t * s / math.sqrt(len(logs))
    return math.exp(m - h), math.exp(m + h)


def ratio(name, kind, metric, gate=None, **filt):
    pp = pairs(kind, metric, **filt)
    good = [(p, x["B"] / x["A"]) for p, x in sorted(pp.items()) if x["A"] > 0 and x["B"] > 0]
    for p, x in sorted(pp.items()):
        r = x["B"] / x["A"] if x["A"] > 0 else float("nan")
        print(f"DETAIL {name} pair={p} A={x['A']:.3f} B={x['B']:.3f} ratio={r:.3f}")
    if len(good) < 3:
        why = "no per-pass time in the logs" if not pp else "fewer than 3 pairs with both values above 0"
        print(f"RESULT {name} ratio=n/a ci=n/a pairs={len(good)} ({why})" + (" pass=no" if gate else ""))
        return
    rs = [r for _, r in good]
    med = st.median(rs)
    lo, hi = boot_ci(rs)
    tlo, thi = t_ci(rs)
    a_med = st.median([x["A"] for x in pp.values()])
    b_med = st.median([x["B"] for x in pp.values()])
    verdict = ""
    if gate is not None:
        ok = hi < gate and len(good) >= 6
        verdict = f" pass={'yes' if ok else 'no'}"
    note = "" if len(good) >= 6 else " (fewer than 6 pairs)"
    print(f"RESULT {name} ratio={med:.3f} ci=[{lo:.3f},{hi:.3f}]{verdict} pairs={len(good)} "
          f"A={a_med:.3f} B={b_med:.3f} {metric} medians; geo-mean t-interval [{tlo:.3f},{thi:.3f}]{note}")


def medians(kind, metric, **filt):
    out = {}
    for r in rows:
        if r.get("kind") != kind or any(r.get(k) != v for k, v in filt.items()):
            continue
        if int(r.get("pair", "0") or 0) <= 0:
            continue
        v = num(r.get(metric))
        if v is not None:
            out.setdefault(r.get("arm"), []).append(v)
    return {arm: st.median(v) for arm, v in out.items() if v}


def fmt(d, arm):
    return f"{d[arm]:.2f}" if arm in d else "n/a"


if part == "1":
    ratio("index-gortex", "index", "wall_ms", repo="gortex", path="tracked")
    ratio("fnvalue-gortex", "index", "fnvalue_ms", repo="gortex", path="tracked")
    ratio("fnvalue-rerun-gortex", "index", "rerun_us", repo="gortex", path="tracked")
    e = medians("index", "fnvalue_edges", repo="gortex")
    n = medians("index", "edges", repo="gortex")
    print(f"RESULT fnvalue-edges-gortex A={fmt(e, 'A')} B={fmt(e, 'B')} (fn-value edges landed in the index; graph edges A={fmt(n, 'A')} B={fmt(n, 'B')})")
elif part == "2":
    for path in ("tracked", "configured"):
        sfx = "" if path == "tracked" else "-configured"
        ratio(f"index-zap{sfx}", "index", "wall_ms", repo="zap", path=path)
        ratio(f"fnvalue-zap{sfx}", "index", "fnvalue_ms", repo="zap", path=path)
        ratio(f"fnvalue-rerun-zap{sfx}", "index", "rerun_us", repo="zap", path=path)
    eq = {}
    for r in rows:
        if r.get("kind") == "equality":
            eq.setdefault(r.get("arm"), []).append(r)
    parts = []
    match = "n/a"
    for arm in ("B", "A"):
        rs = eq.get(arm, [])
        if not rs:
            parts.append(f"{arm}: no run")
            continue
        cells = [f"{r['sym']}={r['configured']}/{r['tracked']}/{r['saved']}" for r in rs]
        same = all(r["configured"] == r["tracked"] == r["saved"] and int(r["configured"]) >= 0
                   and r["configured_hash"] == r["tracked_hash"] == r["saved_hash"] for r in rs)
        if arm == "B":
            match = "yes" if same else "no"
        parts.append(f"{arm} ({'same' if same else 'differs'}): " + " ".join(cells))
    print(f"RESULT equality match={match} distinct sources configured/tracked/saved; " + "; ".join(parts) + " (A for reference)")
elif part == "3":
    ratio("save-p95", "save", "p95_ms", gate=1.10, repo="zap")
    ratio("save-p50", "save", "p50_ms", repo="zap")
    ratio("save-mean", "save", "mean_ms", repo="zap")
    tx = medians("save", "tx_med", repo="zap")
    txm = medians("save", "tx_mean", repo="zap")
    fw = medians("save", "fwtx_med", repo="zap")
    fwm = medians("save", "fwtx_mean", repo="zap")
    turns = medians("save", "turns_med", repo="zap")
    print(f"RESULT write-tx-per-save A={fmt(tx, 'A')} B={fmt(tx, 'B')} (median per save; mean A={fmt(txm, 'A')} B={fmt(txm, 'B')}; "
          f"framework family A={fmt(fw, 'A')} B={fmt(fw, 'B')}, mean A={fmt(fwm, 'A')} B={fmt(fwm, 'B')}; "
          f"write-gate turns A={fmt(turns, 'A')} B={fmt(turns, 'B')})")
    fn = medians("save", "fn_resolved", repo="zap")
    fr = medians("save", "fn_reused", repo="zap")
    lg = medians("save", "derived_logged", repo="zap")
    fnodes = medians("save", "file_nodes", repo="zap")
    print(f"RESULT save-coverage file_nodes A={fmt(fnodes, 'A')} B={fmt(fnodes, 'B')}; fn-value candidates per run resolved A={fmt(fn, 'A')} B={fmt(fn, 'B')}, "
          f"reused A={fmt(fr, 'A')} B={fmt(fr, 'B')}; saves with a derived-pass log A={fmt(lg, 'A')} B={fmt(lg, 'B')} of 30")
PR2852_PY_EOF

echo "== results (part $PART)"
python3 -I "$work/aggregate.py" "$MEASURE" "$PART" > "$work/results.txt" 2>&1
agg=$?
cat "$work/results.txt"
[ -z "$STOP_NOTE" ] || echo "RESULT note: $STOP_NOTE"
if [ -n "$RUN_FAILED" ]; then
	echo "RESULT run: $RUN_FAILED (part $PART; the lines above use the pairs that finished)"
	exit 1
fi
if [ $agg -ne 0 ] || ! grep -q '^RESULT ' "$work/results.txt"; then
	echo "no RESULT line from the aggregation (exit $agg); last 40 lines of the measurements:"
	tail -n 40 "$MEASURE"
	exit 1
fi
echo "part $PART done in $(((SECONDS - START) / 60)) min"
exit 0
