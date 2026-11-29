#!/bin/bash
# End-to-end test of Cartographer's CmdAtom-based usage detection, with real
# keystrokes.
#
# Why this exists, instead of being part of test/cartographer.vader: no
# single-process Vader block (`Do`, replayed via `normal! @x`, nor `Execute`,
# sourced synchronously) can make a real `CmdAtom` event fire - per `:h
# CmdAtom`'s documented input table, neither `:normal` nor a script-fed macro
# register counts as atom-generating input. The only input path confirmed to
# reliably produce `CmdAtom` events in a headless instance is a genuine
# external RPC request, i.e. a second `nvim` process talking to a first one
# over `--server`/`--remote-send`/`--remote-expr`. That's what this script
# does; it needs no dependency beyond `nvim` itself.
#
# test/cartographer.vader covers the pure detection/parsing logic directly
# (via lua/cartographer.lua's `M._test` table) with synthetic CmdAtom data,
# which doesn't need any of this.

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1

NVIM=${NVIM:-nvim}
TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/cartographer-integration.XXXXXX")
SOCK="$TMPDIR/sock"
STATE="$TMPDIR/state"
mkdir -p "$STATE"

fail=0
checks=0

cleanup() {
	"$NVIM" --headless --server "$SOCK" --remote-send ':qa!<CR>' >/dev/null 2>&1
	if [ -n "${SERVER_PID:-}" ]; then
		kill "$SERVER_PID" >/dev/null 2>&1
	fi
	rm -rf "$TMPDIR"
}
trap cleanup EXIT

cat > "$TMPDIR/init.vim" <<'VIMEOF'
set nocompatible
call setline(1, 'hello world foo bar')

" a plain mapping
nnoremap <F13> :let g:itg_mapping_rhs_ran = 1<CR>

" a composite mapping (>=2 subatoms, like `<F6>` -> "xw" in :h cmdatom)
nnoremap <F14> xw

" a command, and a mapping that runs it (single-subatom "collapse" case)
command! TestIntegrationCmd let g:itg_cmd_ran = 1
nnoremap <F15> :TestIntegrationCmd<CR>

" a command with a name unique enough to exercise prefix-abbreviated typing
command! ZzzUniqueIntegrationTestCmd let g:itg_prefix_cmd_ran = 1

" an insert-mode abbreviation
iabbrev itgabbrevlhs itgabbrevrhs
VIMEOF

XDG_STATE_HOME="$STATE" "$NVIM" --headless --listen "$SOCK" -u NONE -i NONE \
	--cmd "set rtp^=$ROOT" \
	-c "source $ROOT/plugin/cartographer.vim" \
	-c "source $TMPDIR/init.vim" \
	>"$TMPDIR/server.log" 2>&1 &
SERVER_PID=$!

for _ in $(seq 1 50); do
	[ -S "$SOCK" ] && break
	sleep 0.1
done
if [ ! -S "$SOCK" ]; then
	echo "integration.sh: server never created its socket; see $TMPDIR/server.log" >&2
	cat "$TMPDIR/server.log" >&2
	exit 1
fi

send(){ "$NVIM" --headless --server "$SOCK" --remote-send "$1" >/dev/null 2>&1; }
expr(){ "$NVIM" --headless --server "$SOCK" --remote-expr "$1" 2>/dev/null; }

# give the deferred `install()` a moment to run before we start
sleep 0.3

check_uses(){
	local desc="$1" ty="$2" name="$3" want="$4"
	checks=$((checks + 1))
	local got
	got=$(expr "luaeval('(function() local ok, u = pcall(require(\"cartographer\").uses, \"$ty\", \"$name\"); return ok and u or -1 end)()')")
	if [ "$got" = "$want" ]; then
		echo "ok   - $desc ($ty \"$name\" == $want)"
	else
		echo "FAIL - $desc: expected $ty \"$name\" uses == $want, got $got"
		fail=1
	fi
}

send '<F13>'
check_uses "a plain mapping is tracked" mapping '<F13>' 1

send '<F14>'
check_uses "a composite mapping's lhs is tracked" mapping '<F14>' 1

send ':TestIntegrationCmd<CR>'
check_uses "a directly-typed command is tracked" command TestIntegrationCmd 1

send '<F15>'
check_uses "a command invoked via a mapping is tracked too" command TestIntegrationCmd 2
check_uses "...and so is the mapping that ran it" mapping '<F15>' 1

send ':ZzzUniqueIntegrationTestCmd<CR>'
check_uses "a command typed in full is tracked" command ZzzUniqueIntegrationTestCmd 1
send ':ZzzUniqueInteg<CR>'
check_uses "...and so is the same command typed as an unambiguous prefix" command ZzzUniqueIntegrationTestCmd 2

send 'iitgabbrevlhs <Esc>'
check_uses "an iabbrev is tracked" abbrev itgabbrevlhs 1

echo
echo "$checks check(s), $([ "$fail" = 0 ] && echo all passed || echo SOME FAILED)"
exit "$fail"
