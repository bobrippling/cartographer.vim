#!/bin/bash

usage(){
	echo >&2 "Usage: $0 [--types] [--tests] [--integration]"
	exit 2
}

types=false
tests=false
integration=false
for arg
do
	case "$arg" in
		--types) types=true ;;
		--tests) tests=true ;;
		--integration) integration=true ;;
		*) usage ;;
	esac
done

if ! $types && ! $tests && ! $integration
then
	types=true
	tests=true
	# --integration is slower and needs a Neovim build supporting `:h CmdAtom`,
	# so it's opt-in rather than part of the default run.
fi

if $tests
then
	if test -e vader.vim
	then vader_rtp='vader.vim'
	else vader_rtp='../vader.vim'
	fi

	# Explicitly `:source` both plugin files rather than relying on them being
	# auto-sourced from 'runtimepath' (via `set rtp+=...` then normal plugin
	# auto-loading): that depends on 'loadplugins' being on, which isn't
	# guaranteed for every `-u NONE` invocation/environment.
	#
	# XDG_STATE_HOME is pointed at a throwaway directory so this never reads
	# or writes the real $XDG_STATE_HOME/cartographer.log.
	test_state=$(mktemp -d)
	trap 'rm -rf "$test_state"' EXIT

	XDG_STATE_HOME="$test_state" nvim -u NONE -i NONE \
		+"set rtp+=$vader_rtp" +"set rtp+=." \
		-c "source $vader_rtp/plugin/vader.vim" \
		-c "source plugin/cartographer.vim" \
		-c 'Vader! test/*' >/dev/null
fi

if $integration
then
	./test/integration.sh
fi

if $types
then
	if ! type lua-language-server >/dev/null
	then
		echo >&2 "$0: no lua-language-server in \$PATH"
		exit 1
	fi

	# configpath is relative to --check dir
	lua-language-server \
		--configpath=../.luarc.json \
		--check=lua
fi
