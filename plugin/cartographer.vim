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
	throw "cartographer: can't observe commands/mappings - need neovim"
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

command! -bang -bar CartographerLog lua require('cartographer').show_log(<q-bang>)

command! -bar CartographerDontSave aug CartographerExit | au! | aug END
command! -bar -bang CartographerRejects lua require('cartographer').rejects(<q-bang>)

augroup CartographerExit
	autocmd!
	autocmd VimLeave * lua require('cartographer').save_stats()
augroup END
