" Observes use of commands, maps and abbreviations via `:h CmdAtom`, gathers statistics on use

" inspired by plug.vim, plug#end()

if !get(g:, 'cartographer_enabled', 1)
	finish
endif
if $CARTOGRAPHER ==# "0"
	echom "cartographer disabled via environment"
	finish
endif

if !has("nvim")
	throw "cartographer: can't install hooks - need neovim"
endif
if !exists('##CmdAtom')
	throw "cartographer: this Neovim build does not support the `CmdAtom` autocmd event (:h CmdAtom); cartographer requires it and has no fallback"
endif

" run later to capture late-loaded scripts
lua vim.defer_fn(function() require('cartographer').install() end, 0)

if exists('g:plugs')
\ && !empty(filter(values(g:plugs)[:], { _, ent -> has_key(ent, 'for') || has_key(ent, 'on') }))
	echohl Error
	echom "Cartographer: lazy plugs detected, won't be able to analyse all commands/maps"
	echom "(remove any 'for' or 'on' entries in your plug config)"
	echohl None
endif

function! CartographerHookComplete(arglead, cmdline, cursorpos)
	let m = matchstr(a:cmdline, '^\vCartographer(H%[ook]|U%[nhook])\s+\zs\S+\ze\s+')

	if m ==# 'command'
		return filter(getcompletion(a:arglead, 'command'), { _, cmd -> cmd[0] =~# '[A-Z]' })
	elseif m ==# 'mapping'
		return getcompletion(a:arglead, 'mapping')
	elseif m ==# 'abbrev'
		" only insert-mode abbrevs: :cabbrev usage can't be tracked (see doc/cartographer.txt)
		let l:abbrevs = ''
		redir => l:abbrevs
		silent! execute 'iabbrev'
		redir END
		let to_filter = map(split(abbrevs, "\n"), { _, t -> split(t, '\s\+')[1] })
	else
		let to_filter = ['command', 'mapping', 'abbrev']
	endif

	return filter(to_filter, { _, x -> a:arglead ==# '' || x[0:len(a:arglead)-1] ==# a:arglead })
endfunction

command! -bang -bar CartographerLog lua require('cartographer').show_log(<q-bang>)
command! -bar -nargs=* -bang -complete=customlist,CartographerHookComplete CartographerHook lua require('cartographer').hook({<f-args>}, <q-bang>)
command! -bar -nargs=* -complete=customlist,CartographerHookComplete CartographerUnhook lua require('cartographer').unhook({<f-args>})

command! -bar CartographerDontSave aug CartographerExit | au! | aug END
command! -bar -bang CartographerRejects lua require('cartographer').rejects(<q-bang>)

augroup CartographerExit
	autocmd!
	autocmd VimLeave * lua require('cartographer').save_stats()
augroup END
