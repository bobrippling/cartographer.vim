# Cartographer.vim

Track use of `:command`s, `:map`s and `:iabbrev`s to gather statistics on use, to help trim down a `.vimrc` and co.

## Installation

```vim
Plug 'bobrippling/cartographer.vim'
```

Or via your favourite package manager

## tl;dr usage

- Install the plugin
- Use commands/mappings
- `:checkhealth cartographer`
- Delete unused commands/mappings/plugins listed above

## Usage

All your user-commands, mappings and insert-mode abbreviations are watched by
cartographer and statistics on their use will be gathered. Nothing is
replaced or wrapped: cartographer observes Neovim's `CmdAtom` autocmd event
(`:h CmdAtom`) and matches what it sees against the live command/mapping
tables, so your definitions are left completely untouched.

A short summary of used scripts can be viewed with `:CartographerLog`. Pass `!` to view unused scripts.

For a more detailed summary, Cartographer uses Neovim's `:checkhealth` to display unused commands and mappings. These are shown as warnings and used mappings have their usage count shown, along with the time of their first and last use. An error is shown if no mappings or no commands in a script are used.

### Requirements and limitations

- Requires a Neovim build with the `CmdAtom` autocmd event (`:h CmdAtom`), an
  experimental feature not present in stock/stable Neovim at the time of
  writing. Cartographer will refuse to load without it (no fallback).
- Only **interactive** use is tracked: typing a command/mapping, or using a
  macro, counts; invoking the same command programmatically (`:execute`,
  `:normal`, from another autocmd, ...) does not.
- `:cabbrev` (command-line abbreviations) usage is **not** tracked:
  command-line abbreviation expansion happens before `CmdAtom` can observe
  it, so there is no reliable signal to detect it from. `:iabbrev`
  (insert-mode abbreviations) usage is still tracked.

## TODO

- [x] `:CartographerUnhook`
- [x] Hook `:abbrev`s
- [x] Fix `:NoTrim <...>`
- [x] `-complete` for `:Cartographer*` commands
- [x] Fix `:PlugInstall`'s breaking of hooks
- [x] Handle `<buffer>` commands and mappings
- [x] Handle mappings with lua callbacks?
- [ ] A way to re-source files
