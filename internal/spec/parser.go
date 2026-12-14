package spec

import (
	"strings"
)

// ShellFlavor selects which family of escape/quote rules tokenizes a line.
type ShellFlavor int

const (
	FlavorPosix      ShellFlavor = iota // bash/zsh/xonsh/nushell: ' " ` quote, \ escapes
	FlavorFish                          // ' " quote; backslash escapes inside single quotes too
	FlavorPowerShell                    // ' " quote, ` escapes (NOT a quote char)
	FlavorCmd                           // " quotes, ^ escapes
)

func (f ShellFlavor) esc() rune {
	switch f {
	case FlavorPosix, FlavorFish:
		return '\\'
	case FlavorPowerShell:
		return '`'
	default: // Cmd
		return '^'
	}
}

func (f ShellFlavor) isQuote(ch rune) bool {
	switch f {
	case FlavorPosix:
		return ch == '\'' || ch == '"' || ch == '`'
	case FlavorFish, FlavorPowerShell:
		return ch == '\'' || ch == '"'
	default: // cmd.exe has no single-quote string syntax
		return ch == '"'
	}
}

// CommandToken is one word of the tokenized command line.
type CommandToken struct {
	Token            string
	Complete         bool
	IsOption         bool
	IsQuoted         bool
	IsQuoteContinued bool
	IsPersistent     bool
	// IsRaw marks every token after a bare `--`: positional-only.
	IsRaw bool
	// TokenLength is how many CHARACTERS this token occupies on the command
	// line, including surrounding quote chars ("checkout -> 9, "a b" -> 5).
	TokenLength int
	// Separated marks an option token whose value was attached with `=`
	// (--opt=value). The resolver must not confuse it with --opt value.
	Separated bool
	// Unsplit retains the whole shell word before `=` splitting, so a
	// required option value can consume it as one unit.
	Unsplit *UnsplitToken
}

// UnsplitToken is the pre-split word an attached-value token came from.
type UnsplitToken struct {
	Word        string
	Offset      int
	TokenLength int
	Complete    bool
	Parts       int
}

// WholeToken reconstructs the token as it appeared before `=` splitting.
func (u *UnsplitToken) WholeToken() CommandToken {
	return CommandToken{
		Token:       u.Word[u.Offset:],
		Complete:    u.Complete,
		TokenLength: u.TokenLength,
	}
}

// ParseCommand tokenizes a command line with POSIX rules, taking only the
// last pipeline segment (`a | b && c` completes `c`).
func ParseCommand(line string) []CommandToken {
	return ParseCommandFor(line, FlavorPosix)
}

// ParseCommandFor tokenizes with a specific shell's escape/quote rules.
//
// KEY: four active states (reading-quoted, reading-quote-continued,
// reading-flag, reading-cmd) preserve upstream's state machine exactly, so
// the parity tests hold. Long options split at `=` ONLY while a flag is being
// read — splitting any word at `=` would break `env FOO=bar git ch`.
func ParseCommandFor(line string, flavor ShellFlavor) []CommandToken {
	last := strings.TrimLeft(lastSegment(line, flavor), " \t")
	tokens, spans := lex(last, flavor)
	sanitize(tokens, flavor)
	retainUnsplitWords(tokens, spans, last)
	markRawAfterDashdash(tokens)
	return tokens
}

// lastSegment returns the substring just past the last top-level compound
// delimiter (||, &&, ;, |), honoring quote and escape parity.
func lastSegment(line string, flavor ShellFlavor) string {
	runes := []rune(line)
	esc := flavor.esc()
	best := 0
	var quote *rune
	escapedNext := false
	for i := 0; i < len(runes); i++ {
		ch := runes[i]
		escaped := escapedNext
		escapedNext = ch == esc && !escaped
		if quote != nil {
			// POSIX and PowerShell single quotes treat the escape char
			// literally. PowerShell embeds an apostrophe by doubling it.
			if ch == *quote && (!escaped || (*quote == '\'' && flavor != FlavorFish)) {
				if *quote == '\'' && flavor == FlavorPowerShell && i+1 < len(runes) && runes[i+1] == '\'' {
					i++
					escapedNext = false
				} else {
					quote = nil
				}
			}
			continue
		}
		if flavor.isQuote(ch) && !escaped {
			q := ch
			quote = &q
			continue
		}
		if !escaped {
			if (ch == '|' || ch == '&') && i+1 < len(runes) && runes[i+1] == ch {
				i++
				best = i + 1
				escapedNext = false
			} else if ch == ';' || ch == '|' {
				best = i + 1
			}
		}
	}
	return line[byteOf(line, best):]
}

// byteOf maps a rune index of s to its byte offset.
func byteOf(s string, runeIdx int) int {
	n := 0
	for i := range s {
		if n == runeIdx {
			return i
		}
		n++
	}
	return len(s)
}

type span struct{ start, end int } // rune indexes into the lexed segment

func lex(command string, flavor ShellFlavor) ([]CommandToken, []span) {
	var tokens []CommandToken
	var spans []span
	runes := []rune(command)
	n := len(runes)

	var readingQuoted, readingQuoteContinued, readingFlag, readingCmd bool
	var readingIdx int
	var quoteChar rune
	esc := flavor.esc()
	var escapedNext, skipDoubledQuote bool

	slice := func(startCh, endCh int) string {
		if startCh < 0 || startCh > n || endCh < startCh || endCh > n {
			return ""
		}
		return string(runes[startCh:endCh])
	}

	for idx := 0; idx < n; idx++ {
		ch := runes[idx]
		escaped := escapedNext
		escapedNext = ch == esc && !escaped
		if skipDoubledQuote {
			skipDoubledQuote = false
			continue
		}
		reading := readingQuoted || readingQuoteContinued || readingFlag || readingCmd

		if !reading && flavor.isQuote(ch) {
			readingQuoted, readingIdx, quoteChar = true, idx, ch
			continue
		} else if !reading && ch == '-' {
			readingFlag, readingIdx = true, idx
			continue
		} else if !reading && !isSpace(ch) {
			readingCmd, readingIdx = true, idx
			continue
		}

		nextChar := rune(0)
		hasNext := idx+1 < n
		if hasNext {
			nextChar = runes[idx+1]
		}

		switch {
		case readingQuoted && ch == quoteChar && (!escaped || (quoteChar == '\'' && flavor != FlavorFish)):
			if quoteChar == '\'' && flavor == FlavorPowerShell && hasNext && nextChar == '\'' {
				skipDoubledQuote = true
				continue
			}
			nextIsSpace := !hasNext || isSpace(nextChar)
			if !nextIsSpace {
				// `"hello"world` — keep reading as quote-continued
				readingQuoted, readingQuoteContinued = false, true
			} else {
				readingQuoted = false
				complete := hasNext && isSpace(runes[idx+1])
				tokens = append(tokens, CommandToken{
					Token:       decodeQuoted(slice(readingIdx+1, idx), flavor, quoteChar),
					Complete:    complete,
					IsQuoted:    true,
					TokenLength: idx - readingIdx + 1,
				})
				spans = append(spans, span{readingIdx, idx + 1})
			}
		case readingQuoteContinued && isSpace(ch) && !escaped:
			readingQuoteContinued = false
			tokens = append(tokens, CommandToken{
				Token:            slice(readingIdx, idx),
				Complete:         true,
				IsQuoted:         true,
				IsQuoteContinued: true,
				TokenLength:      idx - readingIdx,
			})
			spans = append(spans, span{readingIdx, idx})
		case readingFlag && (isSpace(ch) || ch == '='):
			readingFlag = false
			tokens = append(tokens, CommandToken{
				Token:       slice(readingIdx, idx),
				Complete:    true,
				IsOption:    true,
				TokenLength: idx - readingIdx,
				Separated:   ch == '=',
			})
			spans = append(spans, span{readingIdx, idx})
			if ch == '=' && idx+1 == n {
				// `--flag=` with nothing after: an empty in-progress value.
				tokens = append(tokens, CommandToken{})
				spans = append(spans, span{n, n})
			}
		case readingCmd && isSpace(ch) && !escaped:
			readingCmd = false
			tokens = append(tokens, CommandToken{
				Token:       slice(readingIdx, idx),
				Complete:    true,
				TokenLength: idx - readingIdx,
			})
			spans = append(spans, span{readingIdx, idx})
		}
	}

	// Flush a trailing in-progress token.
	if readingQuoted || readingQuoteContinued || readingFlag || readingCmd {
		spans = append(spans, span{readingIdx, n})
		switch {
		case readingQuoted:
			tokens = append(tokens, CommandToken{
				Token:       decodeQuoted(slice(readingIdx+1, n), flavor, quoteChar),
				IsQuoted:    true,
				TokenLength: n - readingIdx,
			})
		case readingQuoteContinued:
			tokens = append(tokens, CommandToken{
				Token:            slice(readingIdx, n),
				IsQuoted:         true,
				IsQuoteContinued: true,
				TokenLength:      n - readingIdx,
			})
		default:
			tokens = append(tokens, CommandToken{
				Token:       slice(readingIdx, n),
				IsOption:    readingFlag,
				TokenLength: n - readingIdx,
			})
		}
	}
	return tokens, spans
}

func isSpace(ch rune) bool { return ch == ' ' || ch == '\t' }

func decodeQuoted(token string, flavor ShellFlavor, quote rune) string {
	if flavor == FlavorPowerShell && quote == '\'' {
		return strings.ReplaceAll(token, "''", "'")
	}
	return token
}

// sanitize unescapes `<esc> ` → ` ` in non-quoted tokens and unwraps
// quote-continued tokens (strips their embedded quote characters).
func sanitize(tokens []CommandToken, flavor ShellFlavor) {
	esc := flavor.esc()
	escSpace := string([]rune{esc, ' '})
	for i := range tokens {
		t := &tokens[i]
		if !t.IsQuoted && strings.Contains(t.Token, escSpace) {
			t.Token = strings.ReplaceAll(t.Token, escSpace, " ")
		}
		if t.IsQuoteContinued && t.Token != "" {
			quote := []rune(t.Token)[0]
			qs := string(quote)
			// \" -> sentinel -> "" -> unchanged -> sentinel -> "
			sentinel := "\x1b"
			var protected string
			switch {
			case flavor == FlavorPowerShell && quote == '\'':
				protected = strings.ReplaceAll(t.Token, "''", sentinel)
			case quote == '\'' && flavor != FlavorFish:
				protected = t.Token
			default:
				protected = strings.ReplaceAll(t.Token, string([]rune{esc, quote}), sentinel)
			}
			t.Token = strings.ReplaceAll(
				strings.ReplaceAll(protected, qs, ""), sentinel, qs)
		}
	}
}

// retainUnsplitWords reattaches the whole pre-split word to every token of an
// `--opt=value` group, so a REQUIRED option value can consume it as one unit.
func retainUnsplitWords(tokens []CommandToken, spans []span, command string) {
	runes := []rune(command)
	start := 0
	for start < len(tokens) {
		if !tokens[start].Separated {
			start++
			continue
		}
		end := start
		var word strings.Builder
		for {
			word.WriteString(tokens[end].Token)
			if !tokens[end].Separated {
				break
			}
			word.WriteByte('=')
			if end+1 >= len(tokens) || spans[end+1].start != spans[end].end+1 {
				break
			}
			end++
		}
		rawEnd := spans[end].end
		if tokens[end].Separated {
			rawEnd++
		}
		complete := tokens[end].Complete
		if tokens[end].Separated && rawEnd < len(runes) {
			complete = true
		} else if tokens[end].Separated {
			complete = false
		}
		if rawEnd > len(runes) {
			rawEnd = len(runes)
		}
		tokenLength := runeLen(runes[spans[start].start:rawEnd])
		full := word.String()
		offset := 0
		groupLen := end - start + 1
		for part := 0; part < groupLen; part++ {
			t := &tokens[start+part]
			if t.Separated {
				t.Unsplit = &UnsplitToken{
					Word:        full,
					Offset:      offset,
					TokenLength: tokenLength,
					Complete:    complete,
					Parts:       groupLen - part,
				}
			}
			offset += len(t.Token)
			if t.Separated {
				offset++
			}
			sub := t.TokenLength
			if t.Separated {
				sub++
			}
			if sub > tokenLength {
				tokenLength = 0
			} else {
				tokenLength -= sub
			}
		}
		start = end + 1
	}
}

func runeLen(rs []rune) int { return len(rs) }

func markRawAfterDashdash(tokens []CommandToken) {
	after := false
	for i := range tokens {
		t := &tokens[i]
		if after {
			t.IsRaw = true
			t.IsOption = false
		} else if t.Token == "--" && t.Complete {
			after = true
		}
	}
}
