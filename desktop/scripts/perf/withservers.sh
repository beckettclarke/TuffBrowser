#!/bin/bash
# withservers.sh <command...> : serves the bench pages while the command runs, at
#   http://127.0.0.1:4192/   a host uBO Lite's scriptlets have entries for
#   http://[::1]:4191/       a host nothing has entries for
# (Not port 4190: WebKit refuses it.) The pages are made on first use (make-site.py).
here=$(cd "$(dirname "$0")" && pwd); site="${TUFF_BENCH_SITE:-${TMPDIR:-/tmp}/tuff-bench-site}"
[ -f "$site/heavy.html" ] || python3 "$here/make-site.py" "$site" >/dev/null
python3 "$here/server.py" "$site" 4192 2>/dev/null & s4=$!
python3 "$here/server6.py" "$site" 4191 2>/dev/null & s6=$!
trap 'kill $s4 $s6 2>/dev/null' EXIT
sleep 0.8
"$@"
