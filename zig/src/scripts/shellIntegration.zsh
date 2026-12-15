# wiseline zsh integration — sourced from the generated zsh-dotdir .zshrc.
if [[ -n "${WIS_INTEGRATION_LOADED:-}" ]]; then
	return 0
fi
WIS_INTEGRATION_LOADED=1

autoload -U add-zsh-hook

__wis_prompt_start() {
	builtin printf '\e]6973;PS\a'
}

__wis_prompt_end() {
	builtin printf '\e]6973;PE\a'
}

__wis_escape_value() {
	builtin emulate -L zsh
	builtin local LC_ALL=C str="$1" i byte token out=''
	for (( i = 0; i < ${#str}; ++i )); do
		byte="${str:$i:1}"
		if [ "$byte" = "\\" ]; then
			token="\\\\"
		elif [ "$byte" = ";" ]; then
			token="\\x3b"
		elif [ "$byte" = $'\n' ]; then
			token="\\x0a"
		elif [ "$byte" = $'\e' ]; then
			token="\\x1b"
		elif [ "$byte" = $'\a' ]; then
			token="\\x07"
		else
			token="$byte"
		fi
		out+="$token"
	done
	builtin print -r "$out"
}

__wis_update_cwd() {
	builtin printf '\e]6973;CWD;%s\a' "$(__wis_escape_value "${PWD}")"
}

__wis_precmd() {
	__wis_update_cwd
	if [[ $WISTERM_TESTING == "1" ]]; then
		PS1="%{$(__wis_prompt_start)%}> %{$(__wis_prompt_end)%}"
	fi
}

if (( ${+widgets[zle-line-init]} )); then
	zle -A zle-line-init __wis_orig_zle_line_init
	__wis_zle_line_init() {
		__wis_prompt_start
		zle __wis_orig_zle_line_init
		__wis_prompt_end
	}
else
	__wis_zle_line_init() {
		__wis_prompt_start
		__wis_prompt_end
	}
fi
zle -N zle-line-init __wis_zle_line_init

add-zsh-hook precmd __wis_precmd
