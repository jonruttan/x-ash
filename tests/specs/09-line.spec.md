## ash/line -- the line editor's seams

The editor carries no grammar. The shell fills its two seams: `%ash-paint`
displays a line with the tokenizer's own verdicts on words, operators and
strings, and `%ash-complete` answers a word by where it stands: a command from
the reserved words, the builtins and the executables on PATH, and an argument
or a redirection target as a path, by the shell's own globbing.

### with no terminal, painting returns the line unchanged

```sh
(do (import ash/line) (let ((s "if true; then echo \"a b\"; fi # c")) (Str8 =? (%ash-paint s) s)))
```
---
    #t

With colour on, a line is coloured by the tokens of the shell's colouring
Lexer, each drawn as the bytes it read. These cases force colour on and set
the codes to markers, since the harness has no terminal and its codes are
empty.  The reset after a span is taken out: up to v0.39.0 it is empty for
the same reason, and from v0.40.0 x/tool/syntax writes `\x1b[0m` after every
span that has a code.

### each token takes its colour, and a string or comment left open runs to the end

```sh
(do (import ash/line)
    (eval (lit (set! %ansi? #t)) (module x/repl/ansi))
    (%line-set! (lit %ash-c-reserved-word) "<k>")
    (%line-set! (lit %ash-c-builtin) "<b>")
    (%line-set! (lit %ash-c-string) "<s>")
    (%line-set! (lit %ash-c-variable) "<v>")
    (%line-set! (lit %ash-c-comment) "<c>")
    (let ((r (list (%ash-paint "if x \"a b\" $y 'c' 2>e # z")
                   (%ash-paint "echo \"a $(b \"c\") d")
                   (%ash-paint "b\" c" () "echo \"a ")
                   (%ash-paint "x='a"))))
      (eval (lit (set! %ansi? #f)) (module x/repl/ansi))
      (List map (fn (_ s) (Str8 replace "\x1b[0m" "" s)) r)))
```
---
    ("<k>if x <s>\"a b\" <v>$y <s>'c' 2>e <c># z" "<b>echo <s>\"a $(b \"c\") d" "<s>b\" c" "x='a")

The completer reads the buffer through one method, `before`, the text to the
left of the cursor; a stand-in with that method is enough to test it, and
lets these cases run on a platform that has no editor to build a buffer with.

The stand-in reads its text with `field` where the platform names a method's
reader that, and with `member` where it names it that, as v0.15.0 does.

### the word being completed ends at the cursor and starts after a separator

```sh
(do (import ash/line)
    (def-class %spec-buf () text
      (method before (self) (guard (_ (member (lit text))) (field (lit text)))))
    (%ash-word-at (new %spec-buf text "echo one | gre")))
```
---
    "gre"

### a reserved word and a builtin complete from their own tables

```sh
(do (import ash/line)
    (let ((r (%ash-complete (new %spec-buf text "whi"))))
      (list (first r) (List includes? "while" (rest r)))))
```
---
    ("whi" #t)

### an empty word offers nothing

```sh
(do (import ash/line)
    (%ash-complete (new %spec-buf text "")))
```
---
    ("")

### where the word stands: a command, an argument to one, or a redirection target

The shell's own tokens for the text before the word decide it, so a reserved
word counts only where a command would stand.

```sh
(do (import ash/line)
    (List map (fn (_ s) (let ((p (%ash-word-place s))) (list (symbol->str (first p)) (rest p))))
      (list "" "ls " "echo a | " "if " "cat < " "echo if " "cd " "(cd a; ")))
```
---
    (("command" ()) ("argument" "ls") ("command" ()) ("command" ()) ("redirect" "cat") ("argument" "echo") ("argument" "cd") ("command" ()))

The path cases complete inside a directory made for this file alone: `sfile`,
`.hidden`, and the directories `src` and `sub`.  Its random name is cut from
each answer so the expectations do not depend on it.

### an argument completes as a file or a directory, and a directory ends in /

```sh
(do (import ash/line) (import x/sys/file)
    (def %spec-tmp (File temp "/tmp/x-ash-complete-"))
    (File close (first %spec-tmp))
    (File unlink (rest %spec-tmp))
    (def %spec-dir (rest %spec-tmp))
    (File mkdir %spec-dir)
    (File mkdir (Str8 append %spec-dir "/src"))
    (File mkdir (Str8 append %spec-dir "/sub"))
    (File write-all (Str8 append %spec-dir "/sfile") "")
    (File write-all (Str8 append %spec-dir "/.hidden") "")
    (def %spec-cut
      (fn (_ r) (List map (fn (_ n) (Str8 sub (Str8 length %spec-dir) (Str8 length n) n)) (rest r))))
    (%spec-cut (%ash-complete (new %spec-buf text (Str8 append "ls " (Str8 append %spec-dir "/s"))))))
```
---
    ("/sfile" "/src/" "/sub/")

### cd's argument completes as a directory only

```sh
(%spec-cut (%ash-complete (new %spec-buf text (Str8 append "cd " (Str8 append %spec-dir "/s")))))
```
---
    ("/src/" "/sub/")

### a dotfile is offered only to a word that starts with a dot

```sh
(list (%spec-cut (%ash-complete (new %spec-buf text (Str8 append "ls " (Str8 append %spec-dir "/")))))
      (%spec-cut (%ash-complete (new %spec-buf text (Str8 append "ls " (Str8 append %spec-dir "/."))))))
```
---
    (("/sfile" "/src/" "/sub/") ("/.hidden"))

### a redirection target completes as a path, and so does a command holding a /

```sh
(list (%spec-cut (%ash-complete (new %spec-buf text (Str8 append "echo x > " (Str8 append %spec-dir "/sf")))))
      (%spec-cut (%ash-complete (new %spec-buf text (Str8 append %spec-dir "/sf")))))
```
---
    (("/sfile") ("/sfile"))

### a word with nothing to match offers nothing

```sh
(null? (rest (%ash-complete (new %spec-buf text (Str8 append "ls " (Str8 append %spec-dir "/zz"))))))
```
---
    #t

### a relative word completes from the directory cd moved to

```sh
(do (sh-eval (Str8 append "cd " %spec-dir))
    (let ((r (%ash-complete (new %spec-buf text "ls s"))))
      (sh-eval "cd - >/dev/null")
      r))
```
---
    ("s" "sfile" "src/" "sub/")

### a word starting ~/ is looked up under HOME and offered as typed

```sh
(let ((home (sh-var-get "HOME")))
  (sh-eval (Str8 append "HOME=" %spec-dir))
  (let ((r (%ash-complete (new %spec-buf text "ls ~/s"))))
    (sh-eval (Str8 append "HOME=" home))
    r))
```
---
    ("~/s" "~/sfile" "~/src/" "~/sub/")

### a quote or a backslash keeps a blank inside the word

```sh
(List map (fn (_ s) (%ash-word-at (new %spec-buf text s)))
  (list "cd \"Star T" "ls Star\\ T" "ls 'a b' c" "echo \"a b\"|gre"))
```
---
    ("\"Star T" "Star\\ T" "c" "gre")

### the word stands for its text with the quotes taken off

An unclosed quote runs to the end, and in double quotes a backslash is kept
before a byte it does not quote.

```sh
(List map %ash-unquote
  (list "\"Star T" "Star\\ T" "'it'\\''s" "\"a\\$b\\c\"" "plain"))
```
---
    ("Star T" "Star T" "it's" "a$b\\c" "plain")

### a name goes back as it is, or in double quotes when it needs them

```sh
(let ((w (%ash-writer "Sta")))
  (list (w "Star Trek" #t) (w "Star " #f) (w "Stars" #t) (w "a$b" #t) (w "#x" #t)))
```
---
    ("\"Star Trek\"" "\"Star " "Stars" "\"a\\$b\"" "\"#x\"")

### a word begun with a quote keeps it, and a ~/ stays outside

```sh
(list ((%ash-writer "'Sta") "it's" #t)
      ((%ash-writer "'Sta") "Stars" #t)
      ((%ash-writer "\"Sta") "Stars" #t)
      ((%ash-writer "~/M") "~/My Files/" #t))
```
---
    ("'it'\\''s'" "'Stars'" "\"Stars\"" "~/\"My Files/\"")

The quoting cases complete in the same directory, holding a file
`Stand By Me` and the directories `Star Trek` and `Star Wars`.

### a name holding a blank is answered with the word as typed, its text, and how to write it back

The editor writes the names back one at a time as Tab goes through them,
and the part they share, `Sta`, adds nothing to the word.

```sh
(do (File write-all (Str8 append %spec-dir "/Stand By Me") "")
    (File mkdir (Str8 append %spec-dir "/Star Trek"))
    (File mkdir (Str8 append %spec-dir "/Star Wars"))
    (sh-eval (Str8 append "cd " %spec-dir))
    (let ((r (%ash-complete (new %spec-buf text "ls Sta"))))
      (sh-eval "cd - >/dev/null")
      (let ((typed (first r)))
        (list (first typed) (first (rest typed)) (rest r)
              (List map (fn (_ n) ((first (rest (rest typed))) n #t)) (rest r))))))
```
---
    ("Sta" "Sta" ("Stand By Me" "Star Trek/" "Star Wars/") ("\"Stand By Me\"" "\"Star Trek/\"" "\"Star Wars/\""))

### a quoted word completes from its text, and cd's from the directories

```sh
(do (sh-eval (Str8 append "cd " %spec-dir))
    (let ((r (%ash-complete (new %spec-buf text "cd \"Star T"))))
      (sh-eval "cd - >/dev/null")
      (let ((typed (first r)))
        (list (first typed) (first (rest typed)) (rest r)
              ((first (rest (rest typed))) (first (rest r)) #t)))))
```
---
    ("\"Star T" "Star T" ("Star Trek/") "\"Star Trek/\"")

### the directory made for these cases is removed

```sh
(do (File unlink (Str8 append %spec-dir "/Stand By Me"))
    (File rmdir (Str8 append %spec-dir "/Star Trek"))
    (File rmdir (Str8 append %spec-dir "/Star Wars"))
    (File unlink (Str8 append %spec-dir "/sfile"))
    (File unlink (Str8 append %spec-dir "/.hidden"))
    (File rmdir (Str8 append %spec-dir "/src"))
    (File rmdir (Str8 append %spec-dir "/sub"))
    (File rmdir %spec-dir)
    (File exists? %spec-dir))
```
---
    #f
