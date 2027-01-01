## sh-eval `printf`

`printf FORMAT [ARGUMENT...]` is a builtin, as in busybox ash. FORMAT is gone
over until the arguments run out, and a missing argument is the empty string,
or 0 where a number is wanted.

Expectations match busybox ash, but for a missing or empty number: POSIX has
it 0, as `dash` and `bash` do, and busybox reports it.

### it is a builtin, and the format repeats

```sh
(do (sh-eval "( PATH=; printf '%s|' \"$(type printf)\"; printf '%s-%s,' a b c; printf 'x%d|' )") ())
```
---
    printf is a shell builtin|a-b,c-,x0|

### a format that takes no argument is written once

```sh
(do (sh-eval "( printf 'once|' a b; printf -- '-%s|' c; printf '%%|' )") ())
```
---
    once|-c|%|

### width, precision and flags on a string

```sh
(do (sh-eval "( printf '%5s|%-5s|%.2s|%5.1s|%c|%3c|' ab ab hello hello hey x )") ())
```
---
       ab|ab   |he|    h|h|  x|

### width and precision from the arguments

A negative width is the flag `-`, and a negative precision is none.

```sh
(do (sh-eval "( printf '%*d|%*d|%.*s|%.*s|' 5 42 -5 42 2 hello -1 hello )") ())
```
---
       42|42   |he|hello|

### signed numbers

```sh
(do (sh-eval "( printf '%d|%05d|%+d|% d|%.3d|%8.3d|%-5d|%05d|' 7 42 7 5 5 5 5 -42 )") ())
```
---
    7|00042|+7| 5|005|     005|5    |-0042|

### unsigned numbers, in decimal, octal and hex

A negative number is written as its two's complement in 64 bits.

```sh
(do (sh-eval "( printf '%u|%o|%x|%X|%#x|%#o|%#x|%#06x|%x|' 8 8 255 255 255 8 0 255 -1 )") ())
```
---
    8|10|ff|FF|0xff|010|0|0x00ff|ffffffffffffffff|

### what an argument may write a number as

Decimal, octal after a 0, hex after 0x, a sign, blanks before it, and a quote
with the character whose byte is meant.

```sh
(do (sh-eval "( printf '%d|' 010 0x1F -0x10 +3 '  4' \"'A\" '\"x' )") ())
```
---
    8|31|-16|3|4|65|120|

### the largest and the smallest

```sh
(do (sh-eval "( printf '%d|' 9223372036854775807 -9223372036854775808; printf '%u|%x|' 18446744073709551615 18446744073709551615 )") ())
```
---
    9223372036854775807|-9223372036854775808|18446744073709551615|ffffffffffffffff|

### an argument that is no number

It is reported and written as 0, the rest of the output goes on, and the
status is 1.

```sh
(do (sh-eval "( printf '%d|' 1 abc 12abc 08 9223372036854775808 2 2>/dev/null; printf '%s|' $? \"$(printf '%d' abc 2>&1 >/dev/null)\" )") ())
```
---
    1|0|0|0|0|2|1|ash: printf: invalid number 'abc'|

### a conversion there is none of ends the output

```sh
(do (sh-eval "( printf 'ab%rcd' 2>/dev/null; printf '|%s,' $?; printf 'ab%' 2>/dev/null; printf '|%s,' $?; printf 2>/dev/null; echo $? )") ())
```
---
    ab|1,ab|1,2

### escapes in the format

```sh
(do (sh-eval "( printf 'a\\tb\\101\\x42\\q\\\\|' | tr '\\t' T; printf 'x\\cy' z; echo )") ())
```
---
    aTbAB\q\|x

### `%b` reads the escapes of its argument

An octal escape there may have a 0 before its digits, and `\c` ends the output.

```sh
(do (sh-eval "( printf '%s|' 'a\\tb'; printf '%b|' 'a\\0101\\102'; printf '%5b|' 'x\\ty' | tr '\\t' T; printf '%b|' 'p\\cq' r; echo )") ())
```
---
    a\tb|aAB|  xTy|p

### a NUL byte is written

```sh
(do (sh-eval "( printf 'a\\0b\\0' | od -An -tx1 | tr -d ' \\n'; printf '|'; printf '%b' 'a\\0b' | od -An -tx1 | tr -d ' \\n'; printf '|'; printf '%3c' '' | od -An -tx1 | tr -d ' \\n' )") ())
```
---
    61006200|610062|202000

### a floating-point format goes to the `printf` on PATH

```sh
(do (sh-eval "( d=$(mktemp -d); printf '#!/bin/sh\\necho \"found: $*\"\\n' > \"$d/printf\"; chmod 755 \"$d/printf\"; PATH=\"$d:$PATH\"; r=$(printf '%.2f' 1.5); printf '%s, %d' \"$r\" 2; rm -rf \"$d\" )") ())
```
---
    found: %.2f 1.5, 2

### the status of output that could not be written

```sh
(do (sh-eval "( printf a >&-; echo $? )") ())
```
---
    1
