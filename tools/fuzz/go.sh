#!/bin/sh
# go.sh <json|http|ws|form> <seconds> [switches of libFuzzer]: runs a built fuzzer, e.g. tools/fuzz/go.sh http 60.
# Tracked regression inputs live in tools/fuzz/corpus/<name>/; newly discovered inputs stay in build/fuzz/corpus/<name>/.
set -u
here=$(cd "$(dirname "$0")" && pwd)
name=$1
seconds=$2
shift 2
root=$(cd "$here/../.." && pwd)
work="$root/build/fuzz"

mkdir -p "$work/found" "$work/corpus/$name" "$here/corpus/$name"
[ ! -f "$here/$name.dict" ] || set -- "$@" "-dict=$here/$name.dict"
ASAN_OPTIONS=detect_leaks=0 "$work/$name" \
	-max_total_time="$seconds" -timeout=60 -max_len=1200 \
	-artifact_prefix="$work/found/$name-" -print_final_stats=1 \
	"$@" "$work/corpus/$name" "$here/corpus/$name" >"$work/$name.log" 2>&1
code=$?
grep -E '^(ERROR|SUMMARY|Done|stat::number|stat::average)|ERROR: |in pieces|^at once|^pieces' "$work/$name.log" | cut -c1-600
grep -E 'cov: ' "$work/$name.log" | sed -n '$p' | cut -c1-120
if [ "$code" -ne 0 ]; then
	tail -n 50 "$work/$name.log"
fi
exit $code
