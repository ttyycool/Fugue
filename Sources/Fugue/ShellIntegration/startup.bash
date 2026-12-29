# Loaded through ENV before the first interactive prompt. Never edits user files.
if [ -z "${BASH_VERSION-}" ]; then return; fi
case $- in *i*) ;; *) return ;; esac

if [ -n "${FUGUE_BASH_MODE-}" ]; then
    __fugue_bash_mode=$FUGUE_BASH_MODE
    __fugue_bash_original_env=${FUGUE_BASH_ENV-}
    if [ "${FUGUE_BASH_ENV+x}" = x ]; then
        export ENV=$FUGUE_BASH_ENV
    else
        unset ENV
    fi
    if [ "${FUGUE_BASH_DEFAULT_HISTORY-}" = 1 ]; then HISTFILE=$HOME/.bash_history; fi
    unset FUGUE_BASH_MODE FUGUE_BASH_ENV FUGUE_BASH_DEFAULT_HISTORY

    if [ "$__fugue_bash_mode" = bash ]; then
        set +o posix
        shopt -u inherit_errexit 2>/dev/null
        [ ! -r /etc/profile ] || source /etc/profile
        for __fugue_profile in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
            if [ -r "$__fugue_profile" ]; then source "$__fugue_profile"; break; fi
        done
        unset __fugue_profile
    elif [ -n "$__fugue_bash_original_env" ] && [ "$__fugue_bash_original_env" != "${BASH_SOURCE[0]}" ]; then
        [ ! -r "$__fugue_bash_original_env" ] || source "$__fugue_bash_original_env"
    fi
    unset __fugue_bash_mode __fugue_bash_original_env
fi

__fugue_prompt() {
    local result=$?
    if [ "${__fugue_command_started-}" = 1 ]; then
        builtin printf '\033]133;D;%s\007' "$result"
    fi
    # PS1/PS2 stay unchanged: old Readline mishandles added invisible markers.
    builtin printf '\033]133;A;redraw=last;cl=line\007'
    __fugue_command_started=0
}

__fugue_command() {
    builtin printf '\033]133;C\007'
    __fugue_command_started=1
}

if [ "${FUGUE_SHELL_INTEGRATION-}" != 0 ]; then
    source "${BASH_SOURCE[0]%/*}/bash-preexec.sh"
    case " ${precmd_functions[*]} " in *" __fugue_prompt "*) ;; *) precmd_functions+=(__fugue_prompt) ;; esac
    case " ${preexec_functions[*]} " in *" __fugue_command "*) ;; *) preexec_functions+=(__fugue_command) ;; esac
fi
