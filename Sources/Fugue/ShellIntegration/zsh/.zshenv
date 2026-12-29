# Restore startup lookup immediately so user profiles and nested shells stay native.
if [[ ${FUGUE_ZSH_ZDOTDIR+x} == x ]]; then
    'builtin' 'export' ZDOTDIR=$FUGUE_ZSH_ZDOTDIR
else
    'builtin' 'unset' ZDOTDIR
fi
'builtin' 'unset' FUGUE_ZSH_ZDOTDIR
'builtin' 'typeset' __fugue_zsh_integration="${${(%):-%x}:A:h:h}/startup.zsh"
'builtin' 'typeset' __fugue_zsh_env="${ZDOTDIR-$HOME}/.zshenv"
[[ ! -r $__fugue_zsh_env ]] || 'builtin' 'source' "$__fugue_zsh_env"
'builtin' 'unset' __fugue_zsh_env

if [[ -o interactive && -o rcs ]]; then
    __fugue_zsh_initialize() {
        local result=$?
        builtin emulate -L zsh -o no_aliases
        precmd_functions=(${precmd_functions:#__fugue_zsh_initialize})
        builtin source "$__fugue_zsh_integration"
        builtin unset __fugue_zsh_integration
        __fugue_zsh_prompt
        builtin unfunction __fugue_zsh_initialize
        return $result
    }
    'builtin' 'typeset' -ga precmd_functions
    precmd_functions+=(__fugue_zsh_initialize)
else
    'builtin' 'unset' __fugue_zsh_integration
fi
