#!/bin/sh
# build.sh <json|http|ws|form>: builds a libFuzzer + AddressSanitizer target into build/fuzz/ without modifying runik/.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
name=$1
root=$(cd "$here/../.." && pwd)
work="$root/build/fuzz"
clang=${CLANG:-$root/.odin/clang}
[ -x "$clang" ] || clang=$(command -v clang)

rm -rf "$work/runik" "$work/$name.ir"
mkdir -p "$work/$name.ir"
cp -R "$root/runik" "$work/runik"
ln -sfn "$root/.odin" "$work/.odin"
cp "$here/connection.odin" "$work/runik/http/fuzz.odin"
# The hook calls the two procedures that fill in the defaults of a server. They are private to their file.
perl -0pi -e 's/\@\(private="file"\)\n(_options_apply_defaults|_limits_apply_defaults)/\@(private)\n$1/g' "$work/runik/http/server.odin"
# The reader of forms is private to the core, and its target calls it alone.
perl -0pi -e 's/\@\(private\)\n(Form_Part|read_multipart|read_urlencoded)/$1/g' "$work/runik/form.odin"

"$root/.odin/odin" build "$here/$name" \
	-collection:fuzz_root="$work" \
	-build-mode:llvm-ir -o:speed -debug -sanitize:address -use-single-module -no-entry-point \
	-out:"$work/$name.ir"

case $(uname) in
Darwin) more="-framework Security -framework CoreFoundation" ;;
*) more="-lm -lpthread -ldl" ;;
esac
# The IR does not say for which processor Odin wrote it, and the oldest x86-64 cannot do all of it.
case $(uname -m) in
x86_64) cpu="-march=x86-64-v2" ;;
*) cpu="" ;;
esac
# Odin already applied AddressSanitizer to the IR; compile with fuzzer coverage only, then link both runtimes.
"$clang" $cpu -O1 -g -Wno-override-module -Wno-backend-plugin -fsanitize=fuzzer-no-link -c "$work/$name.ir"/*.ll -o "$work/$name.o"
"$clang" -fsanitize=fuzzer,address "$work/$name.o" $more -o "$work/$name"
