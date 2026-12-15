# wiseline fish integration — applied via fish --init-command.
# A profile can source this file before the wrapped spawn sources it again;
# compare the actual wrapper definition so a theme replacing fish_prompt
# becomes the new original, while our own wrapper never recurses.
set -l __wis_current_prompt (string join \x1f -- (functions fish_prompt))
if set -q __wis_fish_prompt_wrapper; and test "$__wis_current_prompt" = "$__wis_fish_prompt_wrapper"
	return 0
end

functions --erase is_user_prompt
if not functions --copy fish_prompt is_user_prompt
	function is_user_prompt; printf '> '; end
end

function __wis_prompt_start; printf '\e]6973;PS\a'; end
function __wis_prompt_end; printf '\e]6973;PE\a'; end

function __wis_escape_value
	echo $argv \
	| string replace -a '\\' '\\\\' \
	| string replace -a ';' '\\x3b' \
	| string replace -a \e '\\x1b' \
	| string replace -a \a '\\x07' \
	| string split \n | string join '\x0a' \
	;
end
function __wis_update_cwd --on-event fish_prompt
	set __wis_cwd (__wis_escape_value "$PWD")
	printf "\e]6973;CWD;%s\a" $__wis_cwd
end

if [ "$WISTERM_TESTING" = "1" ]
	function is_user_prompt; printf '> '; end
end

function fish_prompt
	# Evaluate the user's prompt first so it sees the original $status and
	# $pipestatus before marker printf calls change them.
	set --local __user_prompt (is_user_prompt | string collect --allow-empty --no-trim-newlines)
	__wis_prompt_start
	printf '%s' "$__user_prompt"
	__wis_prompt_end
end

set -g __wis_fish_prompt_wrapper (string join \x1f -- (functions fish_prompt))
