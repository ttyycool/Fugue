# ZLE redraws the entire prompt, including hard line breaks, after SIGWINCH.
[[ -o interactive ]] || return
[[ ${FUGUE_SHELL_INTEGRATION-} != 0 ]] || return

__fugue_zsh_prompt() {
    local result=$?
    if [[ ${__fugue_zsh_command_started-} == 1 ]]; then
        builtin printf '\033]133;D;%s\007' "$result"
    fi
    if [[ -o prompt_percent ]]; then
        local marker=$'%{\e]133;A;redraw=1;cl=line\a%}'
        [[ $PS1 != "$marker"* ]] || PS1=${PS1#"$marker"}
        PS1=$marker$PS1
    fi
    __fugue_zsh_command_started=0
}

__fugue_zsh_command() {
    builtin printf '\033]133;C\007'
    __fugue_zsh_command_started=1
}

autoload -Uz add-zsh-hook
add-zsh-hook precmd __fugue_zsh_prompt
add-zsh-hook preexec __fugue_zsh_command
