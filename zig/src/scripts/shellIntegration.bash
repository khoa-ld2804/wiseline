# wiseline bash integration — loaded via bash's --init-file in a wrapped
# session, or sourced from ~/.bashrc through the generated init.sh.
if [ -n "${WIS_INTEGRATION_LOADED:-}" ]; then
	return 0 2>/dev/null || true
fi
WIS_INTEGRATION_LOADED=1

# Source the user's startup files ONLY when bash skipped them because we
# were passed as --init-file. The variable is unset immediately so nested
# shells — which DO read ~/.bashrc — take the other branch.
if [ "${WIS_BASH_INIT_FILE:-}" = "1" ]; then
	unset WIS_BASH_INIT_FILE
	if [ -z "$WISTERM_LOGIN" ]; then
		if [ -r ~/.bashrc ]; then
			. ~/.bashrc
		fi
	else
		if [ -r /etc/profile ]; then
			. /etc/profile
		fi
		if [ -r ~/.bash_profile ]; then
			. ~/.bash_profile
		elif [ -r ~/.bash_login ]; then
			. ~/.bash_login
		elif [ -r ~/.profile ]; then
			. ~/.profile
		fi
	fi
fi

__wis_escape_value() {
	# Process text byte by byte, not by codepoint. The result is left in
	# __wis_escaped so callers need no subshell.
	builtin local LC_ALL=C str="${1}" i byte token out=''
	for (( i=0; i < "${#str}"; ++i )); do
		byte="${str:$i:1}"
		if [ "$byte" = "\\" ]; then
			token="\\\\"
		elif [ "$byte" = ";" ]; then
			token="\\x3b"
		elif [ "$byte" = $'\n' ]; then
			token="\x0a"
		elif [ "$byte" = $'\e' ]; then
			token="\\x1b"
		elif [ "$byte" = $'\a' ]; then
			token="\\x07"
		else
			token="$byte"
		fi
		out+="$token"
	done
	__wis_escaped=$out
}

__wis_update_cwd() {
	__wis_escape_value "$PWD"
	builtin printf '\e]6973;CWD;%s\a' "$__wis_escaped"
}

__wis_precmd() {
	__wis_update_cwd
	__wis_update_prompt
}

__wis_update_prompt() {
	if [[ "$__wis_custom_PS1" == "" || "$__wis_custom_PS1" != "$PS1" ]]; then
		__wis_original_PS1=$PS1
		if [[ $WISTERM_TESTING == "1" ]]; then
			__wis_original_PS1="> "
		fi
		# Prompt escapes rather than command substitutions: no subshell.
		__wis_custom_PS1="\[\e]6973;PS\a\]$__wis_original_PS1\[\e]6973;PE\a\]"
		PS1="$__wis_custom_PS1"
	fi
}

__wis_prompt_cmd_original() {
	for cmd in "${__wis_original_prompt_command[@]}"; do
		eval "${cmd:-}"
	done
	__wis_precmd
}

# handles a user's PROMPT_COMMAND resetting their prompt after our hook
__wis_prompt_cmd_safe() {
	for cmd in "${__wis_original_prompt_command[@]}"; do
		eval "${cmd:-}"
	done
	if [[ "$PS1" != "$__wis_safe_PS1" ]]; then
		__wis_precmd
		__wis_safe_PS1="$PS1"
	fi
}

# PROMPT_COMMAND may be an array (bash 5.1+): keep every element.
__wis_original_prompt_command=("${PROMPT_COMMAND[@]}")
unset PROMPT_COMMAND
if [[ -n "${__wis_original_prompt_command:-}" && "${__wis_original_prompt_command:-}" != "__wis_precmd" ]]; then
	PROMPT_COMMAND=__wis_prompt_cmd_original
else
	PROMPT_COMMAND=__wis_precmd
fi

__wis_precmd
