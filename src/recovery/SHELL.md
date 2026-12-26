# Recovery RAM shell

The locally authorized serial console and the temporary Recovery SSH account
use a small Rust shell. Paths refer to private RAM. Use `df -h` to inspect its
current capacity and `df -i` to check free file slots. Save important data
elsewhere before ending the service. The installed Fedora environment has a
separate shell and filesystem.

Run `help`, `man grep` or `apropos disk` to find command syntax. Use
`ukerec help` for the [authorized Recovery services](COMMANDS.md). Only
those services can request changes outside the workspace. The RAM shell
cannot launch programs, run scripts, change owners or create links. It
rejects symbolic links, hard-linked files and special files.

## Inspect a report

```sh
mkdir logs
printf 'start\nError 4\nretry\nokay\n' > logs/boot
grep -rinE -C 1 'error|warn' logs
grep -Eo '[0-9]+' logs/boot
awk '$2 > 1 {print NR,$1,$2*2}' logs/boot
sed -n '2,3p' logs/boot
sed '/retry/d' logs/boot
sed -E 's#[0-9]+#[&]#g' logs/boot
ukerec status --json | jq -r '.slot'
echo '{"jobs":[{"id":3},{"id":7}]}' | jq '.jobs[].id'
```

* `grep` supports `-E -F -i -n -v -r -w -o -c -C N -h -H -q -l`.
  Combine short flags and use `--` before a pattern starting with a dash.
  Patterns support anchors, dot, classes, ranges and star. Extended mode adds
  grouping, alternatives, plus and question mark. Backreferences, counted
  repeats and named character classes are unavailable. Complex searches
  may reach the pattern work limit.
* `awk` accepts one print action, a comparison or a pattern, `-F` with a
  literal separator, fields including `$0` and `$NF`, `NR`, `NF`, quoted
  strings and arithmetic with `+ - * / %`. Use commas between print values.
  `sed` accepts a single print or delete command addressed by line, range
  or pattern, or a single substitution with optional `g`, `i` and `p`.
* `jq` reads one JSON value and supports `.`, simple member names, array
  indexes, iteration, pipes and final `length` on strings or containers.
  Output is compact. `-r` prints raw strings. Input is limited to 32 nesting
  levels and 4,096 values.

## Work with temporary files

```sh
find logs -name 'b*' -type f -size +1c
ls -lah logs
tree -L 3
du -sh *
seq 8 | split -l 4 - part
comm -12 partaa partab
diff -u partaa partab
cat partaa partab | shuf -n 3
echo partaa partab | xargs -n 1 wc -l
sha256sum partaa partab > checks
sha256sum -c checks
tar -czf samples.tgz partaa partab
tar -tf samples.tgz
mkdir copy
cd copy
tar -xf ../samples.tgz
hexdump -C partaa
```

* `find` joins predicates with logical AND. Sizes use 512-byte blocks by
  default. Use `c` for bytes or `k M G` for powers of 1,024. Prefix with
  `+` or `-` for greater or less than. `du` counts file bytes. The literal
  `*` argument to `du` selects non-hidden entries. Other commands accept
  literal filenames unless their own options take patterns.
* `readlink -f` normalizes paths. `chmod` accepts owner-only octal modes,
  such as `600` or `700`. `truncate -s` takes an absolute byte count.
  `mktemp [-d]` accepts an optional name ending in `XXXXXX`. `sync`
  flushes named objects or the RAM root directory. RAM remains volatile.
* `comm` needs sorted inputs. `diff` outputs one unified hunk between
  common edges. Use `-q` for a summary. `split` creates up to 128 new
  pieces. `xargs` splits up to 256 whitespace-separated words into at most
  64 batches, without shell parsing. It rejects option-like input and
  accepts only echo, basename, dirname, stat, wc, sha256sum, file, cat,
  realpath and readlink.
* `sha256sum`, `sha512sum`, `b2sum` and `hexdump -C` can read binary files.
  All three digests accept `-c`. `gzip FILE` and `gunzip FILE.gz` preserve
  their inputs. `tar` supports `-cf`, `-czf`, `-tf`, `-tzf`, `-xf` and
  `-xzf`. Archives contain only regular files with simple names of at most
  99 bytes. Extraction rejects directories, links, duplicate names and
  existing destinations. Use a new directory. A write error may leave
  partial output there. For ZIP archives use the Recovery file service.
  Use the installed Fedora tools for XZ or Zstandard.

## Interactive controls

Serial input stays in no-echo mode to protect credentials. Tab completes
command names and selected `ukerec` subcommands. Use arrows or Ctrl+A and
Ctrl+E to move, Ctrl+R to recall a recent command by prefix, Ctrl+C to
cancel the current input line and Ctrl+L to clear the screen. Only selected
non-sensitive commands enter the 16-entry history. Run `history -c` on
a line by itself to clear it. The shell accepts up to 32 session aliases
for read-only builtins with fixed flags, for example `alias ll='ls -lah'`
and `unalias ll`.

`more` and `less` show 20 lines per page, configurable with `-n N`. Submit
`n`, `b`, `g`, `G`, `/text` or `q` for next, previous, first, last,
forward search or exit. `nano FILE` opens a line editor. Enter each
operation on its own line. Line numbers start at 1.

| Input | Action |
| --- | --- |
| `i N text` | Insert before line N. Use the next line number to append. |
| `s N text` | Replace line N. |
| `d N` | Delete line N. |
| `p N` | Show 16 lines starting at N. |
| `w` | Write the buffer to its original path. |
| `q` or `q!` | Quit or discard unsaved edits. |

## Limits

Commands accept quotes, escapes, pipelines, redirection, `&&`, `||` and
`;`. Use `echo $?` for the last stage status. `time` measures elapsed time.
`timeout` checks a cooperative deadline for selected read-only builtins
and limits `sleep`. It reports status 124 on expiry. A blocking system
call can delay the next deadline check. Total sleep is capped at five
seconds per command line.

The shell accepts 512 bytes and 16 stages per command line. Text pipelines
use UTF-8. Each stage, individual file, compressed archive and expanded
archive has a 64 KiB limit. Traversals are limited to 64 levels, 4,096
entries and 2 MiB of path data. Use the authorized file service for larger
transfers.
