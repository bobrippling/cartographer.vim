#!/bin/bash

usage(){
	echo >&2 "Usage: $0 [--types] [--tests]"
	exit 2
}

types=false
tests=false
for arg
do
	case "$arg" in
		--types) types=true ;;
		--tests) tests=true ;;
		*) usage ;;
	esac
done

if ! $types && ! $tests
then
	types=true
	tests=true
fi

if $tests
then
	if test -e vader.vim
	then vader_rtp='vader.vim'
	else vader_rtp='../vader.vim'
	fi

	# for running locally, may need:
	# :so plugin/cartographer.vim
	# :so ../vader.vim/plugin/vader.vim

	nvim -u NONE -i NONE +"set rtp+=$vader_rtp" +"set rtp+=." -c 'Vader! test/*' >/dev/null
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
