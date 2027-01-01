; eval.x -- Combined token-list evaluator for ASH shell
;
; Replaces parser.x + old eval.x. Works directly on the flat
; token list from sh-tokenize using recursive descent that
; evaluates as it goes.
;
; Grammar (precedence low to high):
;   list      = and_or ((';'|'&'|newline) and_or)*
;   and_or    = pipeline (('&&'|'||') pipeline)*
;   pipeline  = command ('|' command)*
;   command   = compound | simple
;   compound  = if | while | for | '(' list ')'
;   simple    = (word|redirect)+
; --- Shell state ---

(module ash/eval)
(import ash/prims
  convert char->integer string-length string-ref substring string-append
  make-string
  string=? string? length reverse append map filter drop nth last fx<? fx+
  sh-fork sh-exec sh-wait sh-exit sh-getpid sh-open-read sh-open-write
  sh-open-append sh-open-rdwr sh-open-new sh-open-existing sh-close sh-dup2
  sh-pipe sh-getenv sh-setenv sh-unsetenv sh-environ sh-chdir sh-getcwd
  sh-path-file-type sh-path-size sh-path-mode sh-lpath-file-type
  sh-path-mtime sh-path-permits? sh-read-file sh-read-line-fd
  sh-read-hit-eof? sh-read-all-fd
  sh-list-dir sh-sort-strings sh-fd-write sh-fd-write-bytes ash-int-type ash-join
  ash-number->str str-append-2 token-read-str fx* set-first! set-rest!)
(import ash/tokens
  sh-tokenize mk-tok-word sh-digit? sh-op-start? sh-ws? sh-hd-jit sh-hd-raw
  sh-hd-jit-tick!)

; This file is most of the bundle, and reading it leaves about 22M objects of
; garbage for 0.2M live.  The loader sweeps as each file ends, which here is
; too late: an image writer held all of it at once, 1.8 GB.  So the load
; sweeps as it goes, before a section header every 1.5M objects or so.  An
; import from a state image runs none of this.
(import x/core/doors heap-collect io-write-to-str)
(def %sh-collect heap-collect)

(def %sh-status 0)
; The last command's status, read from outside through sh-status: the name
; itself is rebound by every command, and an import holds a copy.
(def sh-status (fn (_) %sh-status))

; $$ IS THIS PROCESS'S, and it is read once because it cannot change for the
; life of a shell.  That makes it a value a state image must
; not carry: the image is written by another process, and a shell booted from
; it would report the WRITER's pid for $$ forever.  Re-read after a load, the
; same way it is read here.
(def %sh-pid (sh-getpid))
; Process-only state is put down for an image write by a thunk, not by name:
; the writer clears a symbol in the child's root, and these names are this
; module's.  A thunk made here closes over the module's binding.
(set! %image-transients (pair (fn (_) (set! %sh-pid ())) %image-transients))
(set! %image-recache-hooks
  (pair (fn (_) (set! %sh-pid (sh-getpid))) %image-recache-hooks))
; --- Cursor: mutable box holding remaining token list ---

(def %mk-cursor (fn (_ tokens) (pair tokens ())))

(def %cursor-peek
  (fn (_ cur) (if (null? (first cur)) () (first (first cur)))))

(def %cursor-advance!
  (fn (_ cur) (set-first! cur (rest (first cur))) ()))

(def %cursor-empty? (fn (_ cur) (null? (first cur))))

; The cursor set to TS, which a walk over the token list found, and left alone
; when it stands there already.
(def %sh-cursor-to!
  (fn (_ cur ts) (match ((same? ts (first cur)) ()) (#t (set-first! cur ts)))))
; --- Token predicates ---

(def %tok-is-word?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-word)) #t)
      ((eq? (first tok) (lit tok-lit)) #t)
      ((eq? (first tok) (lit tok-sq)) #t)
      (#t (eq? (first tok) (lit tok-dq))))))

; A bare word, marked or not, or a tok-lit: a bare word the marking walk found
; to expand to itself (%sh-lit-word?).
(def %tok-is-bare?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-word)) #t)
      (#t (eq? (first tok) (lit tok-lit))))))

; The digits of `2>err`, which the tokenizer reads apart from any other word
; because they run straight into a redirection operator.
(def %tok-is-io? (fn (_ tok) (eq? (first tok) (lit tok-io))))

; A reserved word is one only where the grammar can take one: `done` closes a
; loop in `echo x; done` and is an argument in `echo done`, and a quoted "done"
; is never one.  %sh-mark-walk goes over each complete command's tokens once,
; before the command runs, and marks each bare word that stands where a
; reserved word is recognized with its role (%sh-keyword-role); these read the
; mark, so every later scan -- stop words, nesting, skipped branches -- agrees
; on which words are syntax.  The mark is a word's third element; a fourth is
; the plan its expansion keeps (%sh-tok-plan), and an unmarked word that keeps
; one has nil for its mark.
(def %tok-is-reserved-word?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-word))
        (match
          ((null? (rest (rest tok))) ())
          ((null? (first (rest (rest tok)))) ())
          (#t #t)))
      (#t ()))))

; The role TOK was marked with, or nil when it is no marked word.
(def %tok-role
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-word))
        (match ((null? (rest (rest tok))) ()) (#t (first (rest (rest tok))))))
      (#t ()))))

; The same mark on an operator: a paren the walk found where a case pattern
; stands, which closes no subshell and is counted by nothing.
(def %tok-pattern-paren?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-op))
        (match ((null? (rest (rest tok))) ()) (#t #t)))
      (#t ()))))

; --- Reserved words, by position ---------------------------------------------
;
; A reserved word is recognized as the first word of a command, as the word
; after a reserved word other than `case`, `for` or `in`, as the `in` of a case
; and the `in` or `do` of a for, and as an `esac` where a case clause's pattern
; would start.  The walk's state is what the next token may be:
;
;   cmd           where any reserved word is one
;   arg           a word of a command already begun
;   target        the word a redirection names
;   for-name      the variable after `for`
;   for-list      after that variable, where `in` and `do` are reserved
;   case-subject  the word after `case`
;   case-in       after the subject, where `in` is reserved
;   pattern       where a clause's pattern starts, and `esac` may end the case
;   pattern-word  inside a pattern, before its `)`; after a `|` as well, so
;                 `a|esac)` is two patterns
;
; and, while there are aliases, two more, where no reserved word is one but an
; alias still is (see %sh-alias-prefix?):
;
;   prefix        after the assignments and redirections in front of a
;                 command's name, where the name has not come yet
;   ptarget       the word a redirection names, when the redirection is one
;                 of those
(def %sh-redirect-ops (list "<" ">" ">>" "<<" "<<-" "<&" ">&" "<>" ">|"))

; Where a reserved word leaves the walk.  `for` and `case` wait for a name and
; a subject, and the words after `in` are a list; after any other reserved
; word, another may follow, as in `fi fi` or `} then`.
(def %sh-reserved-word-next
  (list (pair "for" (lit for-name)) (pair "case" (lit case-subject))
        (pair "in" (lit arg))))

(def %sh-for-list-words (list "in" "do"))

(def %sh-mark-reserved?
  (fn (_ val state)
    (match
      ((eq? state (lit cmd)) (%sh-word-in? val sh-reserved-words))
      ((eq? state (lit for-list)) (%sh-word-in? val %sh-for-list-words))
      ((eq? state (lit case-in)) (string=? val "in"))
      ((eq? state (lit pattern)) (string=? val "esac"))
      (#t ()))))

(def %sh-mark-after-reserved-word
  (fn (_ val state)
    (if (eq? state (lit case-in))
      (lit pattern)
      (let ((next (%sh-table-get val %sh-reserved-word-next)))
        (if (null? next) (lit cmd) next)))))

(def %sh-mark-after-word
  (fn (_ tok state)
    (match
      ((eq? state (lit for-name)) (lit for-list))
      ((eq? state (lit case-subject)) (lit case-in))
      ((eq? state (lit pattern)) (lit pattern-word))
      ((eq? state (lit pattern-word)) (lit pattern-word))
      ((null? %sh-aliases) (lit arg))
      ((%sh-alias-prefix? tok state) (lit prefix))
      (#t (lit arg)))))

; Whether a command's name is still to come after TOK: TOK is an assignment
; word or the digits of `2>err` where the name could have stood, or the word a
; redirection there names.  POSIX substitutes an alias for the command's name
; wherever it stands, so `X=1 >log ll` reads `ll` as `ll` alone does.
(def %sh-alias-prefix?
  (fn (_ tok state)
    (match
      ((eq? state (lit ptarget)) #t)
      ((not (or (eq? state (lit cmd)) (eq? state (lit prefix)))) ())
      ((eq? (first tok) (lit tok-io)) #t)
      ((eq? (first tok) (lit tok-word)) (%is-assignment? (first (rest tok))))
      (#t ()))))

(def %sh-mark-after-op
  (fn (_ op state)
    (match
      ((%sh-word-in? op %sh-redirect-ops)
        (if (or (eq? state (lit cmd)) (eq? state (lit prefix)))
          (lit ptarget)
          (lit target)))
      ((string=? op ";;") (lit pattern))
      ((eq? state (lit pattern)) (if (string=? op ")") (lit cmd) (lit pattern)))
      ((eq? state (lit pattern-word)) (if (string=? op "|") state (lit cmd)))
      (#t (lit cmd)))))

; A newline ends a command, but a for or a case may wait across one for its
; `in`, its `do` or its next pattern.
(def %sh-mark-after-newline
  (fn (_ state)
    (match
      ((eq? state (lit for-list)) state)
      ((eq? state (lit case-in)) state)
      ((eq? state (lit pattern)) state)
      (#t (lit cmd)))))

(def %sh-mark-reserved-word?
  (fn (_ tok state)
    (if (eq? (first tok) (lit tok-word))
      (%sh-mark-reserved? (first (rest tok)) state)
      ())))

; A case clause's parens are the case's: the `(` a pattern may open with and
; the `)` that ends one close no subshell, so they are marked here and the
; walks that count parens step over them.  Only where a pattern stands -- the
; `)` of `$(cmd)` inside a clause's body is a paren like any other.
(def %sh-mark-pattern-paren?
  (fn (_ op state)
    (and (or (string=? op "(") (string=? op ")"))
         (or (eq? state (lit pattern)) (eq? state (lit pattern-word))))))

; --- Complete commands -------------------------------------------------------
;
; A script runs one complete command at a time: each is read to its end and
; run before the next is read (POSIX 2.3).  An alias defined by a command is
; therefore in effect from the next command on, not for the rest of its own
; line, and a function's body is read, aliases and all, when the function is
; defined.  So the walk marks one complete command and stops: it answers
; (MARKED . REST), the command's tokens, marked, and the tokens after it, from
; the newline that ends it.
;
; A complete command ends at a newline outside every construct, unless the
; line ends in `&&`, `||` or `|`, or in the `()` of a function whose body is
; on the next line.  DEPTH counts the constructs open, by the nesting the skip
; walks count (%sh-role-delta, %sh-paren-delta): a reserved word that opens or
; closes one, and a paren, except a case pattern's.  It is not floored: past a
; closer that closes nothing no newline ends the command, and the command is
; refused at that closer all the same.

; Answers the tokens in order, each word that stands where a reserved word is
; recognized given a third element, its role (%sh-keyword-role), and each
; paren that belongs to a case pattern a third element #t; and a word that
; names an alias where one is substituted replaced by the alias's value, marked
; in turn.  AX is the substitutions in progress (see %sh-alias-pop), nil when
; there are none.
(def %sh-mark-walk
  (fn (self toks state depth acc ax)
    (match
      ((null? toks) (pair (reverse acc) ()))
      ((if (null? ax) () (%sh-alias-ends? ax toks))
        (self toks state depth acc (%sh-alias-pop ax toks ())))
      ((eq? (first (first toks)) (lit tok-newline))
        (if (%sh-mark-ends? depth acc)
          (pair (reverse acc) toks)
          (self (rest toks) (%sh-mark-after-newline state) depth
                (pair (first toks) acc) ax)))
      ((eq? (first (first toks)) (lit tok-op))
        (do
          (def op (first (rest (first toks))))
          (def tok (if (%sh-mark-pattern-paren? op state)
                     (list (lit tok-op) op #t)
                     (first toks)))
          (self (rest toks) (%sh-mark-after-op op state)
                (fx+ depth (%sh-paren-delta tok)) (pair tok acc) ax)))
      ((%sh-mark-reserved-word? (first toks) state)
        (do
          (def word (first (rest (first toks))))
          (def role (%sh-keyword-role word))
          (self (rest toks) (%sh-mark-after-reserved-word word state)
                (fx+ depth (%sh-role-delta role))
                (pair (list (lit tok-word) word role) acc) ax)))
      ((if (null? %sh-aliases) () (%sh-alias-here? (first toks) state toks ax))
        (%sh-alias-substitute self toks state depth acc ax))
      (#t (self (rest toks) (%sh-mark-after-word (first toks) state) depth
                (pair (%sh-lit-or-word (first toks)) acc) ax)))))

; A bare word that expands to itself becomes a tok-lit here, once, and each run
; takes its text as its one field with no expansion walk.  It has no quote, no
; backslash, no `$` or backquote, no glob character but a `[` that no class
; closes, which is no pattern (the `[` of every test), no tilde, and no `=`,
; which could make it an assignment; and it is not empty, since an empty bare
; word is no field at all.  A reserved word where one stands is marked before
; this is asked, and keeps its mark.
(def %sh-lit-or-word
  (fn (_ tok)
    (match
      ((%sh-lit-word? tok) (list (lit tok-lit) (first (rest tok))))
      (#t tok))))

(def %sh-lit-word?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-word))
        (%sh-lit-text? (first (rest tok)) 0 (string-length (first (rest tok)))))
      (#t ()))))

(def %sh-lit-text?
  (fn (self s i n)
    (match
      ((fx<? i n)
        (match
          ((%sh-lit-char? (string-ref s i)) (self s (fx+ i 1) n))
          ((= (string-ref s i) #\[)
            (match
              ((fx<? (%sh-glob-class-end s (fx+ i 1) n) 0)
                (self s (fx+ i 1) n))
              (#t ())))
          (#t ())))
      (#t (fx<? 0 n)))))

(def %sh-lit-char?
  (fn (_ c)
    (match
      ((= c #\') ())
      ((= c #\") ())
      ((= c #\\) ())
      ((= c #\`) ())
      ((= c #\$) ())
      ((= c #\*) ())
      ((= c #\?) ())
      ((= c #\[) ())
      ((= c #\~) ())
      ((= c #\=) ())
      (#t #t))))

; Whether a newline here ends the complete command in ACC, the tokens before
; it, latest first.
(def %sh-mark-ends?
  (fn (_ depth acc)
    (match
      ((not (= depth 0)) ())
      ((null? acc) ())
      ((not (eq? (first (first acc)) (lit tok-op))) #t)
      (#t (not (%sh-mark-goes-on? (first (rest (first acc))) (rest acc)))))))

(def %sh-mark-goes-on?
  (fn (_ op before)
    (match
      ((string=? op "&&") #t)
      ((string=? op "||") #t)
      ((string=? op "|") #t)
      ((not (string=? op ")")) ())
      ((null? before) ())
      (#t (%tok-is-op? (first before) "(")))))

; The complete command at the head of TOKENS, marked, and the tokens after it.
(def %sh-mark-command
  (fn (_ tokens) (%sh-mark-walk tokens (lit cmd) 0 () ())))

; Every complete command in TOKENS, marked, with the aliases in effect now.
(def %sh-mark-keywords
  (fn (self tokens)
    (if (null? tokens)
      ()
      (do
        (def marked (%sh-mark-command tokens))
        (append (first marked) (self (rest marked)))))))

; --- Alias substitution ------------------------------------------------------
;
; An unquoted word naming an alias, where a command's name stands, is read as
; the alias's value instead (POSIX 2.3.1).  So is the word after a value that
; ends in a blank, which is what lets `alias sudo='sudo '` reach the alias
; after it.  A reserved word is recognized first, and a word the substitution
; of an alias has produced is not substituted by that alias again, however
; deep, so `alias ls='ls -F'` stops.
;
; AX holds the substitutions in progress, innermost first, behind the place a
; word is substituted after a blank: (AFTER-BLANK . SUBSTITUTIONS), each
; substitution (NAME END . BLANK?), END the tokens after the value, and nil
; when there is nothing to hold.  A value's tokens are new, so the walk reaches
; each END exactly once.
;
; The aliases are this process's, as its variables are, so a state image does
; not carry them.
(def %sh-aliases ())
(set! %image-transients (pair (fn (_) (set! %sh-aliases ())) %image-transients))

(def %sh-alias-here?
  (fn (_ tok state toks ax)
    (match
      ((not (eq? (first tok) (lit tok-word))) ())
      ((not (%sh-alias-place? state toks ax)) ())
      ((null? (%sh-table-get (first (rest tok)) %sh-aliases)) ())
      ((not (%sh-alias-plain? (first (rest tok)))) ())
      ((null? ax) #t)
      (#t (not (%sh-alias-in-use? (first (rest tok)) (rest ax)))))))

(def %sh-alias-place?
  (fn (_ state toks ax)
    (match
      ((eq? state (lit cmd)) #t)
      ((eq? state (lit prefix)) #t)
      ((null? ax) ())
      (#t (same? toks (first ax))))))

; A word with a quote, a backslash or an expansion in it is not the name it
; spells, and is never substituted.
(def %sh-alias-plain?
  (fn (_ name)
    (not (or (sh-str-has-char? name #\\) (sh-str-has-char? name #\')
             (sh-str-has-char? name #\") (sh-str-has-char? name #\$)
             (sh-str-has-char? name #\`)))))

(def %sh-alias-in-use?
  (fn (self name subs)
    (match
      ((null? subs) ())
      ((string=? name (first (first subs))) #t)
      (#t (self name (rest subs))))))

; The walk goes on over the value's tokens and then the ones after the word, in
; the state the word was in: the value's first word stands where the name did.
; It stands after a blank, too, if the name did.
(def %sh-alias-substitute
  (fn (_ walk toks state depth acc ax)
    (do
      (def name (first (rest (first toks))))
      (def value (%sh-table-get name %sh-aliases))
      (def more (append (sh-tokenize value) (rest toks)))
      (walk more state depth acc
        (pair more (pair (pair name (pair (rest toks) (%sh-ends-blank? value)))
                         (if (null? ax) () (rest ax))))))))

(def %sh-ends-blank?
  (fn (_ s)
    (do
      (def n (string-length s))
      (if (fx<? 0 n)
        (or (= (string-ref s (fx+ n -1)) #\space)
            (= (string-ref s (fx+ n -1)) #\tab))
        ()))))

(def %sh-alias-ends?
  (fn (_ ax toks)
    (if (null? (rest ax)) () (same? toks (first (rest (first (rest ax))))))))

; The substitutions whose values end here, taken off.  If one of them ended in
; a blank, the word here is one an alias may be substituted for.
(def %sh-alias-pop
  (fn (self ax toks blank?)
    (do
      (def subs (rest ax))
      (if (if (null? subs) () (same? toks (first (rest (first subs)))))
        (self (pair (first ax) (rest subs)) toks
              (if (null? (rest (rest (first subs)))) blank? #t))
        (do
          (def after (if (null? blank?) (first ax) toks))
          (if (if (null? after) (null? subs) ()) () (pair after subs)))))))

(def %tok-is-op?
  (fn (_ tok op)
    (match
      ((eq? (first tok) (lit tok-op)) (string=? (first (rest tok)) op))
      (#t ()))))

(def %tok-is-newline?
  (fn (_ tok) (eq? (first tok) (lit tok-newline))))

(def %tok-word-val
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-newline)) ())
      (#t (first (rest tok))))))
; --- Match helpers ---

; Take the operator OP at the cursor, answering whether it was there.  It is
; asked for a separator after every command, so it reads the token in place --
; (first cur) is the token list, a token is (LABEL VALUE ...) -- and binds
; nothing.
(def %match-op
  (fn (_ cur op)
    (match
      ((null? (first cur)) ())
      ((eq? (first (first (first cur))) (lit tok-op))
        (match
          ((string=? (first (rest (first (first cur)))) op) (%sh-take-tok cur))
          (#t ())))
      (#t ()))))

; Step the cursor past the token there, answering that it was taken.
(def %sh-take-tok
  (fn (_ cur)
    (%cursor-advance! cur)
    #t))

(def %skip-newlines
  (fn (_ cur)
    (match
      ((null? (first cur)) ())
      ((eq? (first (first (first cur))) (lit tok-newline))
        (do (%cursor-advance! cur) (%skip-newlines cur)))
      (#t ()))))
; --- Reserved word check ---

; --- Word sets --------------------------------------------------------------
;
; A set of words is a LIST of words.  Written as a chain of string=? it reads
; as logic when it is data, and every addition means editing the logic rather
; than the list.
;
; A pair walk, not (List index-of): the tokenizer asks this of every word and
; the arithmetic parser of every operator at every precedence level, and the
; class method is tens of thousands of heap objects a call.  string=? is
; unchecked -- a nil argument crashes it -- so anything but a string is simply
; not in the set.
(def %sh-word-in?
  (fn (_ word words) (if (string? word) (%sh-word-walk word words) ())))

(def %sh-word-walk
  (fn (self word words)
    (match
      ((null? words) ())
      ((string=? word (first words)) #t)
      (#t (self word (rest words))))))

; A TABLE is an alist of (key . value) keyed by string; %sh-table-get is the
; only thing that knows that.  Dispatch throughout this file is a table plus
; this lookup, rather than a `match` welding each key to its handler -- so the
; set of keys and what they do stay one fact instead of two.
(def %sh-table-get
  (fn (self key table)
    (match
      ((null? table) ())
      ((string=? key (first (first table))) (rest (first table)))
      (#t (self key (rest table))))))

(def %sh-table-without
  (fn (self key table)
    (match
      ((null? table) ())
      ((string=? key (first (first table))) (rest table))
      (#t (pair (first table) (self key (rest table)))))))

; Every entry for KEY gone, for a table that may hold several.
(def %sh-table-without-all
  (fn (self key table)
    (match
      ((null? table) ())
      ((string=? key (first (first table))) (self key (rest table)))
      (#t (pair (first table) (self key (rest table)))))))

(def %sh-words-without
  (fn (self word words)
    (match
      ((null? words) ())
      ((string=? word (first words)) (rest words))
      (#t (pair (first words) (self word (rest words)))))))

; --- Shell variables ---------------------------------------------------------
;
; A variable is exported or it is not.  An exported one lives in the process
; environment, which is what a child is given; any other lives in %sh-vars, a
; table only this process reads.  A name is in one place at a time.  A name
; exported before it has a value is kept in %sh-export-marks, so that the value
; it gets later goes to the environment: `export x; x=1` exports 1.
;
; Both belong to this process, so a state image carries neither: each is a
; transient, and a shell that loads an image starts with them empty.
(def %sh-vars ())
(def %sh-export-marks ())
(set! %image-transients
  (pair (fn (_) (set! %sh-vars ())) (pair (fn (_) (set! %sh-export-marks ())) %image-transients)))

; The commands `hash` has been asked to remember, (NAME . PATH), latest first.
; Assigning or unsetting PATH forgets them, as it does in dash and bash (see
; %sh-hash).
(def %sh-hashed ())
(set! %image-transients (pair (fn (_) (set! %sh-hashed ())) %image-transients))

(def %sh-hashed-forget
  (fn (_ name) (when (string=? name "PATH") (set! %sh-hashed ()))))

; The value of NAME, or () when it is unset.
(def sh-var-get
  (fn (_ name)
    (do
      (def v (%sh-table-get name %sh-vars))
      (if (null? v) (sh-getenv name) v))))

(def %sh-var-exported?
  (fn (_ name)
    (match
      ((not (null? (sh-getenv name))) #t)
      ((%sh-word-in? name %sh-export-marks) #t)
      (#t ()))))

; The names `readonly` has marked.  The mark belongs to this process, as the
; variables do, so a state image carries none.
(def %sh-readonly-names ())
(set! %image-transients (pair (fn (_) (set! %sh-readonly-names ())) %image-transients))

(def %sh-readonly? (fn (_ name) (%sh-word-in? name %sh-readonly-names)))

; An assignment to a marked name, or an unset of one, is refused here.  POSIX
; makes it an error of the special builtin that tried it, which ends a shell
; that is not interactive: the raise does that, and sh-report says nothing
; more, the refusal having been written here.
(def %sh-readonly-refuse
  (fn (_ name)
    (do (%stderr "ash: " name ": is read only\n") (error (lit %sh-reported)))))

; Assign NAME where it already lives: the environment when it is exported,
; the table otherwise.  Under `set -a` every name assigned is exported, so one
; the table holds moves out of it.
;
; A name the table holds is not exported: every way into the environment or
; the export marks takes a name out of the table.  So a name found there is
; set in place, without asking the environment about it.
; IFS, kept for %sh-ifs.  Every unquoted expansion asks for it, and a variable
; is found by walking the shell's variables and then the environment, so the
; answer is kept until IFS is set or unset: %sh-var-set! and %sh-var-unset!,
; which every change of a variable goes through, empty it.  A prefix assignment
; and its putting back unset the name first, so they empty it too.  Above the
; setter, which the file calls as it loads.
(def %sh-ifs-kept ())
(set! %image-transients (pair (fn (_) (set! %sh-ifs-kept ())) %image-transients))

(def %sh-ifs-forget
  (fn (_ name) (match ((string=? name "IFS") (set! %sh-ifs-kept ())) (#t ()))))

(def %sh-var-set!
  (fn (_ name value)
    (match ((%sh-readonly? name) (%sh-readonly-refuse name)) (#t ()))
    (match ((null? %sh-hashed) ()) (#t (%sh-hashed-forget name)))
    (%sh-ifs-forget name)
    (match
      ((%sh-var-in-table? name)
        (set! %sh-vars (pair (pair name value) (%sh-table-without name %sh-vars))))
      ((%sh-var-exported? name) (%sh-var-set-env name value))
      ((null? %sh-opt-allexport)
        (set! %sh-vars (pair (pair name value) (%sh-table-without name %sh-vars))))
      (#t (%sh-var-set-exported name value)))))

; Whether NAME is one of the shell's own variables, with `set -a` off.
(def %sh-var-in-table?
  (fn (_ name)
    (match
      ((null? %sh-opt-allexport)
        (match ((null? (%sh-table-get name %sh-vars)) ()) (#t #t)))
      (#t ()))))

(def %sh-var-set-env
  (fn (_ name value)
    (set! %sh-export-marks (%sh-words-without name %sh-export-marks))
    (sh-setenv name value)))

(def %sh-var-set-exported
  (fn (_ name value)
    (set! %sh-vars (%sh-table-without name %sh-vars))
    (sh-setenv name value)))

; Unset NAME everywhere, the export attribute included.
(def %sh-var-unset!
  (fn (_ name)
    (match ((%sh-readonly? name) (%sh-readonly-refuse name)) (#t ()))
    (match ((null? %sh-hashed) ()) (#t (%sh-hashed-forget name)))
    (%sh-ifs-forget name)
    (set! %sh-vars (%sh-table-without name %sh-vars))
    (set! %sh-export-marks (%sh-words-without name %sh-export-marks))
    (sh-unsetenv name)))

(%sh-collect)
; --- Variables that belong to a call ----------------------------------------
;
; `local x` inside a function gives x a value for the call and puts the old
; one back when the call ends.  %sh-call-fn pushes a frame for each call and
; pops it on the way out, and `local` records a name's whole state there --
; its value, and whether it was exported -- before changing it.
;
; The scope is dynamic: a function called from this one sees the local, which
; is what every shell that has `local` does.
;
; A name is saved every time it is named, and the frame is restored
; front-to-back, so the oldest state recorded is the one applied last.  Two
; `local x` in one call need no lookup to sort out.
;
; The frame belongs to this process, as the variables do, so no state image
; carries one.
(def %sh-locals ())
(set! %image-transients (pair (fn (_) (set! %sh-locals ())) %image-transients))

(def %sh-var-state
  (fn (_ name)
    (let ((v (sh-var-get name)))
      (if (null? v) () (pair v (%sh-var-exported? name))))))

(def %sh-local-save!
  (fn (_ name)
    (when (%sh-readonly? name) (%sh-readonly-refuse name))
    (set! %sh-locals
      (pair (pair (pair name (%sh-var-state name)) (first %sh-locals))
            (rest %sh-locals)))))

(def %sh-var-restore!
  (fn (_ entry)
    (let ((name (first entry)) (state (rest entry)))
      ; A `readonly` on a local is the call's too: the name carried no mark
      ; when it was saved, so it carries none afterwards.
      (set! %sh-readonly-names (%sh-words-without name %sh-readonly-names))
      (%sh-var-unset! name)
      (unless (null? state)
        (%sh-var-set! name (first state))
        (when (rest state) (%sh-var-export! name))))))

(def %sh-restore-frame
  (fn (self frame)
    (match
      ((null? frame) ())
      (#t (do (%sh-var-restore! (first frame)) (self (rest frame)))))))

(def %sh-push-locals!
  (fn (_) (set! %sh-locals (pair () %sh-locals))))

(def %sh-pop-locals!
  (fn (_)
    (def frame (first %sh-locals))
    (set! %sh-locals (rest %sh-locals))
    (%sh-restore-frame frame)))

; Give NAME the export attribute: a value it holds in the table moves to the
; environment, and a name with no value is marked.
(def %sh-var-export!
  (fn (_ name)
    (let ((v (%sh-table-get name %sh-vars)))
      (match
        ((not (null? v))
          (do
            (set! %sh-vars (%sh-table-without name %sh-vars))
            (sh-setenv name v)))
        ((%sh-var-exported? name) ())
        (#t (set! %sh-export-marks (pair name %sh-export-marks)))))))

(def sh-reserved-words
  (list "if" "then" "elif" "else" "fi"
        "while" "until" "for" "do" "done"
        "case" "in" "esac" "!" "{" "}"))

; The reserved words that close a construct, and so end the command list in
; front of them: `then` ends a condition, `done` a loop body.  The rest open
; one or, like `in` and `!`, stand inside one.
(def %sh-closing-words
  (list "then" "elif" "else" "fi" "do" "done" "esac" "}"))

; The operators that end a command list the same way a closing word does.
(def %sh-stop-ops (list ")" ";;"))

; What nests, for the skip walks: every compound opens with one of these and
; closes with one of those, and the skippers count depth with them. `{` and
; `}` are included because a `;` inside a brace group belongs to the group, and
; `f() { ...; }` balances the same pair.
(def %sh-block-openers (list "if" "while" "until" "for" "case" "{"))
(def %sh-block-closers (list "fi" "done" "esac" "}"))

(def %reserved-word?
  (fn (_ word) (%sh-word-in? word sh-reserved-words)))

; What a reserved word does, as the lists above say it, read once when the
; marking walk marks the word and kept as its mark, so that the scans that
; follow -- every list, stage and skip, each time it runs -- answer with `eq?`:
;
;   opens   it opens a construct, which nests
;   closes  it closes one, and ends the list in front of it
;   ends    it ends the list in front of it and closes nothing: `then`, `do`
;   stays   it does neither: `in`, `!`
(def %sh-keyword-role
  (fn (_ word)
    (match
      ((%sh-word-in? word %sh-block-openers) (lit opens))
      ((%sh-word-in? word %sh-block-closers) (lit closes))
      ((%sh-word-in? word %sh-closing-words) (lit ends))
      (#t (lit stays)))))

; The nesting a role contributes.
(def %sh-role-delta
  (fn (_ role)
    (match ((eq? role (lit opens)) 1) ((eq? role (lit closes)) -1) (#t 0))))

; Whether a role ends the command list in front of its word.
(def %sh-role-ends?
  (fn (_ role)
    (match ((eq? role (lit closes)) #t) ((eq? role (lit ends)) #t) (#t ()))))

; --- Stop-word helper ---

(def %at-stop-word?
  (fn (_ cur)
    (match
      ((null? (first cur)) #t)
      (#t (%sh-stop-tok? (first (first cur)))))))

; Whether TOK ends the command list in front of it: a closing word, or `)` or
; `;;`, punctuation no script means literally.  A closing word ends the list
; wherever %sh-mark-keywords marked it, which is only where a command could
; start: `echo done` is an argument.  With no construct open to take it, the
; list ends there all the same, and %sh-refuse-leftover refuses the word.
(def %sh-stop-tok?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-word)) (%sh-role-ends? (%tok-role tok)))
      ((eq? (first tok) (lit tok-op)) (%sh-word-in? (first (rest tok)) %sh-stop-ops))
      (#t ()))))

; Nothing may be left unread.  A parser that evaluates as it reads stops in
; front of a token it cannot take -- a word after `fi`, a `)` that closes
; nothing -- and what follows it would never run: POSIX makes that a syntax
; error, where saying nothing turns a typo into a script that quietly ends
; halfway.  Every bounded run of tokens is checked as it finishes: a pipeline
; stage, a subshell body, a function body, and the whole input.
(def %sh-refuse-leftover
  (fn (_ cur)
    (match
      ((null? (first cur)) ())
      (#t (%sh-unexpected (first (first cur)))))))

(def %sh-unexpected
  (fn (_ tok)
    (error (string-append "parse error: unexpected "
                          (match
                            ((%tok-is-newline? tok) "newline")
                            (#t (%tok-word-val tok)))))))

; A body of its own -- a subshell's, a function's -- read to its end.  The
; status is the shell's, which the commands in the body have set.
(def %sh-eval-body
  (fn (_ body)
    (match
      ((null? body) ())
      (#t (%sh-eval-body-at (%mk-cursor body))))))

(def %sh-eval-body-at
  (fn (_ cur)
    (%eval-list cur)
    (%sh-refuse-leftover cur)))

; Take the word WORD at the cursor, or refuse what stands there instead.
(def %expect-word
  (fn (_ cur word)
    (match
      ((null? (first cur)) (%sh-expected word))
      ((%tok-spells? (first (first cur)) word) (%sh-take-tok cur))
      (#t (%sh-expected word)))))

; Whether TOK is a bare word spelled WORD, marked or not.
(def %tok-spells?
  (fn (_ tok word)
    (match
      ((%tok-is-bare? tok) (string=? (first (rest tok)) word))
      (#t ()))))

(def %sh-expected
  (fn (_ word) (error (string-append "parse error: expected " word))))
; --- Variable expansion ---

; Expansion walks the whole word, not just a leading $. What it understands:
;   $NAME     a name is [A-Za-z_][A-Za-z0-9_]*, ending at the first character
;             that is not one -- which is what makes `pre$X.txt` work
;   ${NAME}   the braces delimit, for the cases where the run would not end
;             where you meant it to
;   $?  $$    the last status and the shell's pid
;   $         anything else -- a literal dollar, as in `echo 50$`
;
; An unset variable expands to the empty string unless `set -u` is on.

; sh-digit? is tokens.x's.  These classify characters out of string-ref, so
; they compare with the unchecked integer door -- see ash/prims.x.
(def %sh-name-start?
  (fn (_ c)
    (match
      ((fx<? c #\A) ())
      ((not (fx<? #\Z c)) #t)
      ((= c #\_) #t)
      ((fx<? c #\a) ())
      (#t (not (fx<? #\z c))))))

(def %sh-name-char?
  (fn (_ c) (match ((%sh-name-start? c) #t) (#t (sh-digit? c)))))

; Is WORD a NAME: a letter or underscore, then letters, digits and
; underscores?  What every variable and function is called.
(def %sh-name?
  (fn (_ word)
    (match
      ((= (string-length word) 0) ())
      ((%sh-name-start? (string-ref word 0))
        (= (%sh-name-end word 1 (string-length word)) (string-length word)))
      (#t ()))))

(def %sh-bad-name
  (fn (_ who name) (%stderr "ash: " who ": " name ": bad variable name\n")))

; A word a special builtin -- `export`, `readonly`, `unset` -- was to take as
; a name, refused when it is not one.  POSIX ends a script over a special
; builtin's error: the raise does, the report being written here.
(def %sh-name-or-refuse!
  (fn (_ who name)
    (unless (%sh-name? name)
      (do (%sh-bad-name who name) (error (lit %sh-reported))))))

; `set -u`: expanding an unset parameter is an error -- `$X`, `${X}` and
; `${#X}`, a name, a positional past the last, or `$!` before any list has run
; in the background.  `$@` and `$*` never are.  `${X:-default}` and `${X+alt}`
; exist precisely to ask about an unset parameter, and POSIX exempts them, so
; they go through %sh-var-value directly.
; An expansion's error, written where it happens rather than where it is
; caught.  The standard error in force is the one the message belongs on -- a
; subshell's, a pipeline stage's, a command substitution's -- and unwinding
; puts the shell's own back first, so a report written after it would go to the
; wrong place.  The raise carries the sentinel sh-report knows not to write
; again.  A simple command's own redirections are not in force yet, since a
; word is expanded before they are applied, which is where both shells write
; it too.
(def %sh-expansion-error
  (fn (_ text)
    (do (%stderr "ash: " text "\n") (error (lit %sh-reported)))))

(def %sh-var-value-checked
  (fn (_ name)
    (match
      ((null? %sh-opt-nounset) (%sh-var-value name))
      ((%sh-param-unset? name)
        (%sh-expansion-error (string-append name ": parameter not set")))
      (#t (%sh-var-value name)))))

; --- Positional parameters and the function table ---------------------------
;
; %sh-args holds $1 upward, as a plain list of strings.  It is SAVED AND
; RESTORED around a function call rather than being a stack: a shell function's
; parameters are dynamically scoped to the call, which is exactly what
; save/restore expresses, and nothing here is re-entrant in a way a list of
; frames would help with.
; --- Shell options ----------------------------------------------------------
;
; `set -e` exit on a failed command, `-u` treat an unset parameter as an error,
; `-x` trace commands to stderr, `-a` export every variable assigned, `-C`
; refuse `>` over a regular file, `-o pipefail` fail a pipeline when any stage
; fails.  `set +e` and friends turn them off, which is why each is a cell
; rather than a flag set once.
(def %sh-opt-errexit ())
(def %sh-opt-nounset ())
(def %sh-opt-xtrace ())
(def %sh-opt-noglob ())
(def %sh-opt-allexport ())
(def %sh-opt-noclobber ())
(def %sh-opt-pipefail ())

; errexit must not fire in a condition. `if false; then`, `false || echo`,
; `! cmd` and a `while` test all run commands whose failure is the point; POSIX
; exempts those contexts, and %sh-should-exit? asks whether any is open.
(def %sh-cond-depth 0)

(def %sh-in-condition
  (fn (_ thunk)
    (set! %sh-cond-depth (fx+ %sh-cond-depth 1))
    (guard (e (%sh-condition-raised e))
      (%sh-condition-ran (thunk)))))

(def %sh-condition-ran
  (fn (_ r)
    (set! %sh-cond-depth (fx+ %sh-cond-depth -1))
    r))

(def %sh-condition-raised
  (fn (_ e)
    (set! %sh-cond-depth (fx+ %sh-cond-depth -1))
    (error e)))

(def %sh-should-exit?
  (fn (_ status)
    (match
      (%sh-opt-errexit (match ((= status 0) ()) (#t (= %sh-cond-depth 0))))
      (#t ()))))

(def %sh-args ())
(def sh-args! (fn (_ v) (set! %sh-args v)))
(def %sh-functions ())
(def %sh-fn-depth 0)
(def %sh-dot-depth 0)
(def %sh-return-status 0)

; `set -x` echoes the command as a person would have typed it, so it joins
; with a space whatever IFS happens to be.  Both joins are one concatenation
; however many parameters there are (ash-join).
(def %sh-join-args (fn (_ args) (ash-join " " args)))

; WHAT GOES BETWEEN THE PARAMETERS in `$*`: the first character of IFS, and
; nothing at all when IFS is empty -- `IFS=:` makes `"$*"` `a:b:c`, `IFS=`
; makes it `abc`.  An unset IFS is a space because %sh-ifs answers the
; default.  Only the first character is used, however many IFS holds.
(def %sh-ifs-join-char
  (fn (_)
    (let ((ifs (%sh-ifs)))
      (if (= (string-length ifs) 0) "" (substring ifs 0 1)))))

(def %sh-join-params (fn (_ args) (ash-join (%sh-ifs-join-char) args)))

; $0 is the shell itself, or what it was started to run: the script's path, or
; the name given after a `-c` command.  $1 upward index into %sh-args.  Out of
; range is the empty string, which is POSIX and is what `test -z "$1"` relies
; on.
(def %sh-arg0 "ash")
(def sh-arg0! (fn (_ v) (set! %sh-arg0 v)))
(def %sh-arg-at
  (fn (_ n)
    (if (= n 0)
      %sh-arg0
      (if (> n (length %sh-args))
        ""
        (nth (- n 1) %sh-args)))))

; The variables whose name is punctuation.  Thunks, because each is a question
; about the shell's current state rather than a stored value.
(def %sh-special-vars
  (list (pair "?" (fn (_) (ash-number->str %sh-status)))
        (pair "$" (fn (_) (ash-number->str %sh-pid)))
        (pair "!" (fn (_) (if (null? %sh-bg-pid) "" (ash-number->str %sh-bg-pid))))
        (pair "-" (fn (_) (%sh-flags)))
        (pair "#" (fn (_) (ash-number->str (length %sh-args))))
        ; $@ AND $* ARE THE SAME STRING ONLY HERE.  Quoted, they are not the
        ; same thing at all: `"$@"` is one field per parameter and never
        ; reaches this table -- %sh-add-all-params answers it directly, because
        ; a table of strings cannot say "several fields".  What is left for
        ; both to share is the unquoted reading, where the string is built
        ; and then split again, and the JOIN is on IFS either way.
        (pair "@" (fn (_) (%sh-join-params %sh-args)))
        (pair "*" (fn (_) (%sh-join-params %sh-args)))))

(def %sh-var-value
  (fn (_ name)
    (match
      ; A name that begins with a letter or underscore is a variable's: no
      ; special's name does, so the table is not asked.
      ((= (string-length name) 0) (%sh-var-value-of-name name))
      ((%sh-name-start? (string-ref name 0)) (%sh-var-value-of-name name))
      (#t (%sh-var-value-special name (%sh-table-get name %sh-special-vars))))))

(def %sh-var-value-special
  (fn (_ name special)
    (match
      ((null? special)
        (match
          ((%all-digits? name) (%sh-arg-at (%sh-digits-int name)))
          (#t (%sh-var-value-of-name name))))
      (#t (special)))))

; An unset variable expands to the empty string, which is POSIX default --
; there is no `set -u` here to make it an error.
(def %sh-var-value-of-name
  (fn (_ name)
    (def v (sh-var-get name))
    (match ((null? v) "") (#t v))))

; The end of the name run starting at I.
(def %sh-name-end
  (fn (self s i n)
    (match
      ((fx<? i n)
        (match ((%sh-name-char? (string-ref s i)) (self s (fx+ i 1) n)) (#t i)))
      (#t i))))

; The index of the closing brace at or after I, or -1.
; The `}` closing a `${` opened before I, or -1.  Depth-aware, so a default
; that is itself an expansion -- `${X:-${Y}}` -- closes where it should.
(def %sh-brace-end
  (fn (self s i n depth)
    (if (not (fx<? i n))
      (- 0 1)
      (do
        (def c (string-ref s i))
        (match
          ((= c #\{) (self s (fx+ i 1) n (fx+ depth 1)))
          ((= c #\}) (if (= depth 0) i (self s (fx+ i 1) n (fx+ depth -1))))
          ; A backslash and a quoted string hide a brace, as they do in
          ; %sh-cs-end and in the tokenizer's reading of the same text:
          ; `${x:-\}}` and `${x:-"}"}` each close at the last brace.
          ((= c #\\) (self s (fx+ i 2) n depth))
          ((= c #\') (self s (%sh-skip-quoted s (fx+ i 1) n #\') n depth))
          ((= c #\") (self s (%sh-skip-quoted s (fx+ i 1) n #\") n depth))
          (#t (self s (fx+ i 1) n depth)))))))

; Inside double quotes a backslash is literal EXCEPT before one of $ ` " \ and
; newline -- so `"a\db"` keeps its backslash and `"a\$b"` does not.  Outside
; quotes a backslash escapes whatever follows it.
(def %sh-dq-escapable?
  (fn (_ c)
    (or (= c #\$) (= c #\`) (= c #\")
        (= c #\\) (= c #\newline))))

; Whether a backslash escapes C in LABEL: anything outside quotes, one of those
; five inside double quotes, and the same less `"` in a here-document's body,
; where `"` is ordinary text and `\"` stays as it is written.
(def %sh-escapable-in?
  (fn (_ label c)
    (match
      ((= label %sh-label-bare) #t)
      ((if (= c #\") (= label %sh-label-heredoc) ()) ())
      (#t (%sh-dq-escapable? c)))))

; Quoting is a property of regions within a word, not of the word. `X="a b"`
; arrives as one word token whose raw text still carries its quotes (see
; %sh-word-body in tokens.x), and `pre'lit'$X` is three regions. So the walk
; carries a label:
;
;   0  unquoted   quotes open regions, backslash escapes anything, $ expands
;   1  '...'      everything literal until the closing quote
;   2  "..."      $ expands, backslash escapes only the POSIX five
;
; A tok-word starts in label 0; a tok-dq starts in label 2 (its outer quotes were
; stripped by the reader); a tok-sq never reaches here. The label-switching
; quote characters are not emitted, which is what removes them from the field.
; --- Command substitution ----------------------------------------------------
;
; `$(...)` and the older backtick form run the text as a shell script in a
; child whose stdout is a pipe, and answer what it printed with trailing
; newlines removed.
;
; The status is not propagated: expansion happens while the command's words are
; collected, and %sh-run-cmd overwrites %sh-status with the command's own
; status afterwards. So `echo $(false)` reports echo's 0, and
; `X=$(false); echo $?` reports 0 where a POSIX shell says 1.

; The index of the `)` closing a substitution opened before I, or -1.  Quoted
; regions and escaped characters hide their parens, matching the tokenizer's
; own scan.
;
; Both scan every character of a substitution each time the word holding it is
; expanded, so they step on the integer doors and read the character where
; each arm asks for it: a binding per character costs more than the reads.
(def %sh-skip-quoted
  (fn (self s i n q)
    (match
      ((fx<? i n)
        (match
          ((= (string-ref s i) q) (fx+ i 1))
          ((= (string-ref s i) #\\)
            (match ((= q #\") (self s (fx+ i 2) n q)) (#t (self s (fx+ i 1) n q))))
          (#t (self s (fx+ i 1) n q))))
      (#t i))))

(def %sh-cs-end
  (fn (self s i n depth)
    (match
      ((fx<? i n)
        (match
          ((= (string-ref s i) #\() (self s (fx+ i 1) n (fx+ depth 1)))
          ((= (string-ref s i) #\))
            (match ((= depth 0) i) (#t (self s (fx+ i 1) n (fx+ depth -1)))))
          ((= (string-ref s i) #\')
            (self s (%sh-skip-quoted s (fx+ i 1) n #\') n depth))
          ((= (string-ref s i) #\")
            (self s (%sh-skip-quoted s (fx+ i 1) n #\") n depth))
          ((= (string-ref s i) #\\) (self s (fx+ i 2) n depth))
          ; A dollar-single-quote to its closing quote, past any `\'` in it;
          ; `$$` whole, so the quote after it is a single quote.
          ((= (string-ref s i) #\$)
            (match
              ((%sh-hd-char-at? s (fx+ i 1) n #\')
                (self s (fx+ (%sh-dsq-end s (fx+ i 2) n) 1) n depth))
              ((%sh-hd-char-at? s (fx+ i 1) n #\$) (self s (fx+ i 2) n depth))
              (#t (self s (fx+ i 1) n depth))))
          (#t (self s (fx+ i 1) n depth))))
      (#t (- 0 1)))))

; The index of the closing backtick, or -1.  A backslash escapes one character.
(def %sh-bt-end
  (fn (self s i n)
    (if (>= i n)
      (- 0 1)
      (let ((c (string-ref s i)))
        (if (= c #\\)
          (self s (+ i 2) n)
          (if (= c #\`) i (self s (+ i 1) n)))))))

; Inside backquotes a backslash keeps its literal meaning except before `$`, a
; backquote or another backslash, where POSIX takes it off before the command
; runs: that is what lets `\`` open a substitution inside one, and `\$` pass
; a `$` for the inner command to expand.
(def %sh-bt-escapable?
  (fn (_ c) (match ((= c #\$) #t) ((= c #\`) #t) (#t (= c #\\)))))

(def %sh-bt-unescape-from
  (fn (self s i n start pieces)
    (match
      ((fx<? (fx+ i 1) n)
        (match
          ((= (string-ref s i) #\\)
            (if (%sh-bt-escapable? (string-ref s (fx+ i 1)))
              (self s (fx+ i 2) n (fx+ i 2)
                (pair (substring s (fx+ i 1) (fx+ i 2))
                      (pair (substring s start i) pieces)))
              (self s (fx+ i 2) n start pieces)))
          (#t (self s (fx+ i 1) n start pieces))))
      (#t (ash-join "" (reverse (pair (substring s start n) pieces)))))))

(def %sh-bt-unescape
  (fn (_ text)
    (if (%sh-has-backslash? text)
      (%sh-bt-unescape-from text 0 (string-length text) 0 ())
      text)))

; Trailing newlines come off, and only trailing ones -- `$(printf 'a\n\nb\n')`
; keeps the blank line in the middle.
(def %sh-rstrip-newlines
  (fn (_ out)
    (def back
      (fn (self e)
        (if (= e 0)
          0
          (if (= (string-ref out (- e 1)) #\newline)
            (self (- e 1))
            e))))
    (let ((e (back (string-length out))))
      (if (= e (string-length out)) out (substring out 0 e)))))

; The exit status of the last command substitution the command being expanded
; has performed, or () while it has performed none.  A command with no command
; name completes with it, which is what makes `if out=$(cmd)` test cmd.
(def %sh-subst-status ())

(def %sh-cmd-subst
  (fn (_ src)
    (let ((p (%sh-pipe-create)))
      (let ((read-fd (first p)) (write-fd (rest p)))
        (let ((pid (sh-fork)))
          (if (= pid 0)
            (do
              (sh-close read-fd)
              (%sh-move-fd write-fd 1)
              ; The substituted text is its own script, with no traps, which a
              ; subshell does not inherit, and outside any condition:
              ; `v=$(false; echo x) || true` still stops at the `false` under
              ; -e, in dash and bash alike.
              (set! %sh-cond-depth 0)
              (set! %sh-traps ())
              ; A failing substitution answers what it managed to print, the
              ; way a shell does, and its error goes to stderr.
              (%sh-in-child
                (fn (_) (do (sh-eval-extracted src) %sh-status))))
            ; Read before wait: a child whose output exceeds the pipe buffer
            ; blocks in write() until someone drains it, so waiting first would
            ; deadlock on any substitution larger than a pipe.
            (do
              (sh-close write-fd)
              (let ((out (sh-read-all-fd read-fd)))
                (sh-close read-fd)
                (set! %sh-subst-status (sh-wait pid))
                (%sh-rstrip-newlines out)))))))))

; --- FIELD SPLITTING -------------------------------------------------------
;
; The expander answers a list of fields, not a string. A word is split on
; whitespace after it expands, and only the expanded part is split:
;
;   X="a b"; cmd $X          two arguments
;   X="a b"; cmd "$X"        one
;   for f in $(cat list)     once per line, not once for the whole file
;   cmd $EMPTY               no argument at all
;   cmd "$EMPTY"             one empty argument
;
; The walker carries (fields cur started). `started` separates "an empty field"
; from "no field": literal text and quote marks set it, expanded text sets it
; only for the characters it contributes -- which is why `cmd "$EMPTY"` yields
; an empty argument and `cmd $EMPTY` yields none.

(def %sh-ws-char?
  (fn (_ c) (match ((= c #\space) #t) ((= c #\tab) #t) (#t (= c #\newline)))))

; The non-empty runs between whitespace, in order.
; --- IFS ---------------------------------------------------------------------
;
; POSIX treats the characters of IFS two ways:
;
;   whitespace in IFS   a run of them is one delimiter; a leading or trailing
;                       run produces no field, so `a  b` is two fields
;   anything else       each occurrence delimits, so adjacent ones make empty
;                       fields: IFS=: over `a::b` is three
;
; A non-whitespace delimiter may have IFS whitespace either side, which belongs
; to it. IFS set but empty means no splitting at all.

(def %sh-ifs-default " \t\n")

; A shell starts with IFS set to that, whatever the environment held: POSIX
; lets a shell ignore an inherited IFS, and dash and bash both do.  So `$IFS`
; has a value to save, and `old=$IFS; IFS=:; ...; IFS=$old` puts splitting
; back.  It is an ordinary assignment, so IFS stays unexported unless the
; environment handed one in.  An image is written by another process, so a
; process that loads one sets it again, the way $$ is read again.
(%sh-var-set! "IFS" %sh-ifs-default)
(set! %image-recache-hooks
  (pair (fn (_) (%sh-var-set! "IFS" %sh-ifs-default)) %image-recache-hooks))

; OPTIND is 1 when a shell starts, whatever the environment held, as POSIX has
; the shell set it and dash and bash do; getopts reads it from there.  Set
; again in a process that loads an image, as IFS is.
(%sh-var-set! "OPTIND" "1")
(set! %image-recache-hooks
  (pair (fn (_) (%sh-var-set! "OPTIND" "1")) %image-recache-hooks))

; The prompts are shell variables with POSIX's defaults: PS1 before each
; command, `# ` for the superuser and `$ ` for anyone else; PS2 before each line
; that continues one; PS4 before each line `set -x` writes.  A value the
; environment hands in is kept, and like IFS they are set again in a process
; that loads an image.
(def %sh-prompt-defaults!
  (fn (_)
    (do
      (when (null? (sh-var-get "PS1"))
        (%sh-var-set! "PS1" (if (= (Sys geteuid) 0) "# " "$ ")))
      (when (null? (sh-var-get "PS2")) (%sh-var-set! "PS2" "> "))
      (when (null? (sh-var-get "PS4")) (%sh-var-set! "PS4" "+ ")))))
(%sh-prompt-defaults!)
(set! %image-recache-hooks
  (pair (fn (_) (%sh-prompt-defaults!)) %image-recache-hooks))

; What a prompt variable shows: its value expanded as double-quoted text is,
; each time it is shown, or nothing when it is unset.  The expansion runs with
; tracing off, so a substitution in PS4 is not itself traced -- which would
; expand PS4 again -- and a value that fails to expand is shown as written, so
; a bad PS1 cannot stop the shell from reading.
(def sh-prompt
  (fn (_ name)
    (let ((v (sh-var-get name)) (trace %sh-opt-xtrace))
      (if (null? v)
        ""
        (do
          (set! %sh-opt-xtrace ())
          (let ((text (guard (e v) (%sh-expand-str-dq v))))
            (set! %sh-opt-xtrace trace)
            text))))))

; IFS as the shell has it now, kept since it was last set or unset (see
; %sh-ifs-kept).
(def %sh-ifs
  (fn (_)
    (match
      ((null? %sh-ifs-kept) (%sh-ifs-keep (sh-var-get "IFS")))
      (#t %sh-ifs-kept))))

(def %sh-ifs-keep
  (fn (_ v)
    (set! %sh-ifs-kept (match ((null? v) %sh-ifs-default) (#t v)))
    %sh-ifs-kept))

(def %sh-in-ifs? (fn (_ c ifs) (sh-str-has-char? ifs c)))

(def sh-str-has-char?
  (fn (_ text c) (%sh-has-char-from? text c 0 (string-length text))))

; Whether TEXT holds C at I or after, before N.
(def %sh-has-char-from?
  (fn (self text c i n)
    (match
      ((fx<? i n)
        (match ((= (string-ref text i) c) #t) (#t (self text c (fx+ i 1) n))))
      (#t ()))))

; Whether TEXT holds an IFS character at I or after, before N.
(def %sh-has-ifs-from?
  (fn (self text ifs i n)
    (match
      ((fx<? i n)
        (match
          ((%sh-in-ifs? (string-ref text i) ifs) #t)
          (#t (self text ifs (fx+ i 1) n))))
      (#t ()))))

; How far a run of IFS WHITESPACE reaches from I.
(def %sh-ifs-ws-end
  (fn (self text i n ifs)
    (match
      ((fx<? i n)
        (match
          ((%sh-ws-char? (string-ref text i))
            (match
              ((%sh-in-ifs? (string-ref text i) ifs) (self text (fx+ i 1) n ifs))
              (#t i)))
          (#t i)))
      (#t i))))

; The fields of TEXT, N long, which holds a character of IFS.  A leading run
; of IFS whitespace is skipped rather than delimiting.
(def %sh-ifs-split
  (fn (_ text n ifs)
    (def i (%sh-ifs-ws-end text 0 n ifs))
    (%sh-ifs-fields text i n ifs i () ())))

; The fields of TEXT from I, walked by index: FROM is where the field in hand
; began, and a field is cut out once, when it ends.  STARTED? is whether one is
; in hand, which an empty field between two non-whitespace delimiters is.
(def %sh-ifs-fields
  (fn (self text i n ifs from started? acc)
    (match
      ((fx<? i n)
        (match
          ((%sh-in-ifs? (string-ref text i) ifs)
            (%sh-ifs-delimiter self text i n ifs from started? acc
              (%sh-ifs-ws-end text i n ifs)))
          (#t (self text (fx+ i 1) n ifs (match (started? from) (#t i)) #t acc))))
      (#t (reverse
            (match (started? (pair (substring text from n) acc)) (#t acc)))))))

; A delimiter at I, its IFS whitespace reaching AFTER-WS.  Any IFS whitespace
; around it is taken with it, and at most ONE non-whitespace delimiter.
(def %sh-ifs-delimiter
  (fn (_ fields text i n ifs from started? acc after-ws)
    (def hard? (%sh-ifs-hard-at? text after-ws n ifs))
    (def j (%sh-ifs-ws-end text (match (hard? (fx+ after-ws 1)) (#t after-ws))
                           n ifs))
    (match
      ; A whitespace-only delimiter never makes an empty field; a
      ; non-whitespace one does.
      (hard? (fields text j n ifs j (fx<? j n) (pair (substring text from i) acc)))
      (started? (fields text j n ifs j () (pair (substring text from i) acc)))
      (#t (fields text j n ifs j () acc)))))

; Whether an IFS character that is not whitespace stands at I.
(def %sh-ifs-hard-at?
  (fn (_ text i n ifs)
    (match
      ((fx<? i n)
        (match
          ((%sh-ws-char? (string-ref text i)) ())
          (#t (%sh-in-ifs? (string-ref text i) ifs))))
      (#t ()))))

; --- The word being built ---------------------------------------------------
;
; Three values travel through the expansion walk: the fields finished so far
; (reversed), the field currently being built, and whether anything has started
; it. A named constructor and accessors carry them, so no caller depends on the
; list layout.
;
; The field in hand is a list of pieces, not a string: pieces are pushed in
; reverse and joined once, when the field closes, so building an n-character
; word is one cons per character rather than a fresh copy each time.
;
; --- A finished field -------------------------------------------------------
;
; A field is its text plus two things pathname expansion would otherwise
; re-derive by scanning it: whether it holds a live wildcard (so it is a
; pattern) and whether it holds an escape this walk wrote (so the literal text
; differs from the text in hand). The walk knows both as it writes.
; first/rest chains, not (nth n): nth is (List ref), a class dispatch that
; costs far more heap than a raw pair walk for the same reach.
(def sh-field (fn (_ text glob? esc?) (list text glob? esc?)))
(def %sh-field-text  (fn (_ f) (first f)))
(def %sh-field-glob? (fn (_ f) (first (rest f))))
(def %sh-field-esc?  (fn (_ f) (first (rest (rest f)))))

; The field as the user wrote it: escapes off, and only if this walk put any
; there.  A backslash that ARRIVED in the text -- out of a variable's value --
; is not an escape and is not touched, which is the difference `x='a\*b'`
; showed: unescaping unconditionally ate it.
(def %sh-field-plain
  (fn (_ f)
    (match
      ((%sh-field-esc? f) (%sh-glob-unescape (%sh-field-text f)))
      (#t (%sh-field-text f)))))

(def %sh-acc (fn (_ fields pieces started glob? esc?)
               (list fields pieces started glob? esc?)))
(def %sh-acc-fields  (fn (_ a) (first a)))
(def %sh-acc-pieces  (fn (_ a) (first (rest a))))
(def %sh-acc-started (fn (_ a) (first (rest (rest a)))))
(def %sh-acc-glob?   (fn (_ a) (first (rest (rest (rest a))))))
(def %sh-acc-esc?    (fn (_ a) (first (rest (rest (rest (rest a)))))))

(def %sh-acc-empty (%sh-acc () () () () ()))

; The field in hand, materialized.  Only the two closers below need it.
(def %sh-acc-cur
  (fn (_ a) (ash-join "" (reverse (%sh-acc-pieces a)))))

; One piece, and what it contributes to the field in hand.  Anything literal
; starts a field, which is what makes `cmd ""` an empty argument.  Both flags
; are sticky: one wildcard anywhere makes the whole field a pattern.
(def %sh-acc-add-piece
  (fn (_ a text glob? esc?)
    (%sh-acc (%sh-acc-fields a)
             (pair text (%sh-acc-pieces a))
             #t
             (match ((%sh-acc-glob? a) #t) (#t glob?))
             (match ((%sh-acc-esc? a) #t) (#t esc?)))))

; Bare text: its metacharacters are live, so META? is what makes the field a
; pattern, and nothing here is escaped.
(def %sh-acc-add
  (fn (_ a text meta?) (%sh-acc-add-piece a text meta? ())))

; Quoted or escaped text: its metacharacters go in ESCAPED, so they make no
; pattern -- and the escape is what the field will have to walk back off.
(def %sh-acc-add-literal
  (fn (_ a text meta?)
    (%sh-acc-add-piece a
      (match (meta? (sh-glob-escape-all text)) (#t text))
      ()
      meta?)))

; An unquoted expansion's result: its wildcards are live (`X='*'; echo $X`
; globs), but a backslash in a value is an ordinary character, not an escape.
; The glob machinery reads a backslash as an escape, so a literal one goes in
; doubled and %sh-field-plain takes it back off.
(def %sh-acc-add-value
  (fn (_ a text)
    (match
      ((%sh-has-glob-inert? text)
        (%sh-acc-add-piece a
          (%sh-escape-chars text %sh-glob-inert)
          (%sh-has-active-glob? text)
          #t))
      (#t (%sh-acc-add a text (%sh-has-active-glob? text))))))

; Take the mark back off: the field in hand is not a field after all.  Only
; "$@" with no positional parameters needs this -- see %sh-add-args.
(def %sh-acc-unstart
  (fn (_ a) (%sh-acc (%sh-acc-fields a) (%sh-acc-pieces a) ()
                     (%sh-acc-glob? a) (%sh-acc-esc? a))))

; Mark the field open without adding to it -- what a quote mark does.
(def %sh-acc-open
  (fn (_ a) (%sh-acc (%sh-acc-fields a) (%sh-acc-pieces a) #t
                     (%sh-acc-glob? a) (%sh-acc-esc? a))))

; The field in hand, as a field.
(def %sh-acc-field
  (fn (_ a) (sh-field (%sh-acc-cur a) (%sh-acc-glob? a) (%sh-acc-esc? a))))

; Close the field in hand and begin the next one -- which starts clean, so the
; flags do not leak from one field of a word into the next.
(def %sh-acc-break
  (fn (_ a)
    (%sh-acc (pair (%sh-acc-field a) (%sh-acc-fields a)) () () () ())))

; Close the word: the field in hand becomes one iff anything started it.
(def %sh-acc-finish
  (fn (_ a)
    (reverse
      (match
        ((%sh-acc-started a) (pair (%sh-acc-field a) (%sh-acc-fields a)))
        (#t (%sh-acc-fields a))))))

(%sh-collect)
; --- Keeping quoted glob characters literal ---------------------------------
;
; Pathname expansion happens after the word is built, by which point `"*"` and
; `*` are the same character, so the accumulator carries the difference as a
; backslash: quoted or escaped text goes in with its glob metacharacters
; escaped, the notation %sh-glob-at understands and %sh-glob-unescape removes.
; A backslash is escaped too, so the unescape is exact.
; A metacharacter must be escaped to survive as itself; an active one is a
; wildcard. Every metacharacter is active but the backslash, so the active set
; is written as that subtraction rather than a second list to keep in step.
(def %sh-glob-meta (list #\* #\? #\[ #\\))
(def %sh-glob-active (filter (fn (_ c) (not (= c #\\))) %sh-glob-meta))

(def %sh-char-in?
  (fn (self c chars)
    (match
      ((null? chars) ())
      ((= c (first chars)) #t)
      (#t (self c (rest chars))))))

; The rest of that set: metacharacters that are not wildcards -- the backslash,
; and anything that ever joins it.  BELOW %sh-char-in? ON PURPOSE: these three
; are values computed as this file loads, not function bodies resolved when
; called, so a name they use has to already exist.
(def %sh-glob-inert
  (filter (fn (_ c) (not (%sh-char-in? c %sh-glob-active))) %sh-glob-meta))

; Scan first, build only if needed: text out of an expansion has not been
; through the walk, so it is the one thing still worth scanning -- for escaping
; if it goes in quoted, or for a pattern if bare.  The scan runs per character
; of every value, so it steps on the integer doors.
(def %sh-has-char-in?
  (fn (_ text chars) (%sh-has-char-in-from? text chars 0 (string-length text))))

; Whether TEXT holds one of CHARS at I or after, before N.
(def %sh-has-char-in-from?
  (fn (self text chars i n)
    (match
      ((fx<? i n)
        (match
          ((%sh-char-in? (string-ref text i) chars) #t)
          (#t (self text chars (fx+ i 1) n))))
      (#t ()))))

(def %sh-has-glob-meta? (fn (_ text) (%sh-has-char-in? text %sh-glob-meta)))
(def %sh-has-active-glob? (fn (_ text) (%sh-has-char-in? text %sh-glob-active)))
(def %sh-has-glob-inert? (fn (_ text) (%sh-has-char-in? text %sh-glob-inert)))

; Build with every character of CHARS escaped.  NO SCAN to decide whether to:
; every caller already knows there is one, either from the run scan that found
; the end of this text or from %sh-has-char-in? on an expansion's result.
(def %sh-escape-chars
  (fn (_ text chars) (%sh-escape-from text chars 0 0 (string-length text) ())))

; TEXT from I with each of CHARS escaped: the text from START up to each one is
; cut out once, and a backslash goes in before the character.
(def %sh-escape-from
  (fn (self text chars i start n pieces)
    (match
      ((fx<? i n)
        (match
          ((%sh-char-in? (string-ref text i) chars)
            (self text chars (fx+ i 1) i n
                  (pair "\\" (pair (substring text start i) pieces))))
          (#t (self text chars (fx+ i 1) start n pieces))))
      (#t (ash-join "" (reverse (pair (substring text start n) pieces)))))))

; Quoted text: nothing in it may match, so every metacharacter goes in escaped.
(def sh-glob-escape-all (fn (_ text) (%sh-escape-chars text %sh-glob-meta)))

; --- Splicing expanded text in --------------------------------------------
;
; Every piece after the first STARTS a field, so the one in hand is closed
; ahead of it.
(def %sh-add-pieces
  (fn (self a pieces)
    (match
      ((null? pieces) a)
      (#t (self (%sh-acc-add-value (%sh-acc-break a) (first pieces))
                (rest pieces))))))

; Splice expanded TEXT into the accumulator, splitting it on IFS.
;
; A value that holds no IFS character is not split: it JOINS the field in hand
; whole (`p${X}s` is one word made of three), as every value does when IFS is
; empty.  Only a character of IFS counts: with IFS=: a space is text.
(def %sh-add-split
  (fn (_ a text)
    (def ifs (%sh-ifs))
    (def n (string-length text))
    (match
      ((%sh-has-ifs-from? text ifs 0 n)
        (%sh-add-split-fields a text n ifs (%sh-ifs-split text n ifs)))
      ; An empty value changes nothing.
      ((fx<? 0 n) (%sh-acc-add-value a text))
      (#t a))))

; Splice the FIELDS of TEXT, N long, which holds a character of IFS.  The
; first field joins the field in hand and each later one starts its own.  An
; IFS character at the start closes the field in hand, and one at the end
; closes the last field, so what follows starts another.  A start that holds an
; IFS character other than whitespace is an empty first field, which joins the
; field in hand and so closes it once, whatever whitespace comes with it.  A
; value of IFS whitespace alone has no fields, and closes a field in hand that
; has started.
(def %sh-add-split-fields
  (fn (_ a text n ifs fields)
    (def opened
      (match
        ((null? (%sh-acc-started a)) a)
        ((null? fields) (%sh-acc-break a))
        ((= 0 (string-length (first fields))) a)
        ((%sh-in-ifs? (string-ref text 0) ifs) (%sh-acc-break a))
        (#t a)))
    (match
      ((null? fields) opened)
      (#t (%sh-add-split-closed text n ifs
            (%sh-add-pieces (%sh-acc-add-value opened (first fields))
                            (rest fields)))))))

; FILLED, closed when TEXT ends in an IFS character.
(def %sh-add-split-closed
  (fn (_ text n ifs filled)
    (match
      ((%sh-in-ifs? (string-ref text (fx+ n -1)) ifs) (%sh-acc-break filled))
      (#t filled))))

; "$@" -- one field per positional parameter.
;
; Every other special answers a string, and inside quotes a string is one
; field. `"$@"` is the exception `cmd "$@"` rests on: it forwards each
; parameter as its own argument, with the spaces inside any of them intact.
;
; The parameters splice like other pieces: the first joins the field in hand,
; so `"x$@"` starts `x` on the first; each later one begins its own; the last
; is left open so `"$@y"` closes onto it. They go in as literal text -- quoted
; parameters are not split again and do not glob.
;
; With no parameters `"$@"` contributes nothing and produces no empty argument,
; so `cmd "$@"` with none passes none, where `cmd ""` passes one empty string.
; The field the opening quote started is un-started here, and only when nothing
; else has gone into it: `"x$@"` with no parameters is still the one field `x`.
(def %sh-add-args
  (fn (self a args)
    (if (null? args)
      (if (null? (%sh-acc-pieces a)) (%sh-acc-unstart a) a)
      (let ((filled (%sh-acc-add-literal a (first args)
                      (%sh-has-glob-meta? (first args)))))
        (if (null? (rest args))
          filled
          (self (%sh-acc-break filled) (rest args)))))))

; The positional parameters unquoted, as fields of their own that are not split
; again: the first joins the field in hand, and each later one closes it and
; begins the next.  An empty parameter adds nothing, so a field only it began
; is no field, while it still closes the one before it: with two empty
; parameters `x$*y` is `x` and `y`.
(def %sh-add-params
  (fn (self a args)
    (match
      ((null? args) a)
      (#t
        (do
          (def filled
            (if (fx<? 0 (string-length (first args)))
              (%sh-acc-add-value a (first args))
              a))
          (match
            ((null? (rest args)) filled)
            ((null? (%sh-acc-started filled)) (self filled (rest args)))
            (#t (self (%sh-acc-break filled) (rest args)))))))))

; `$@` and `$*`, and the same in braces; NAME is "@" or "*".  Quoted, "$@" is a
; field per parameter (%sh-add-args) and "$*" one field, the parameters joined
; on IFS's first character.  Unquoted, both are that joined text, which field
; splitting then splits apart again -- but with IFS empty there is no character
; to join on and nothing splits, so the parameters go in as fields of their own
; (%sh-add-params).  Where nothing is split -- an assignment, a `case` word --
; they are the joined text either way, and so is `$@` in a here-document's
; body, which is one text and has no fields to give it.
(def %sh-add-all-params
  (fn (_ a name label split?)
    (match
      ((= label %sh-label-heredoc)
        (%sh-add-expansion a label (%sh-var-value "*") split?))
      ((= label %sh-label-dq)
        (if (string=? name "@")
          (%sh-add-args a %sh-args)
          (%sh-add-expansion a label (%sh-var-value name) split?)))
      ((if (%sh-splitting? split?) (= 0 (string-length (%sh-ifs))) ())
        (%sh-add-params a %sh-args))
      (#t (%sh-add-expansion a label (%sh-var-value name) split?)))))

; Fields already built, each with what it holds, spliced in: the first joins
; the field in hand and each later one begins its own.
(def %sh-add-fields
  (fn (self a fields)
    (if (null? fields)
      a
      (let ((f (first fields)))
        (let ((filled (%sh-acc-add-piece a (%sh-field-text f)
                        (%sh-field-glob? f) (%sh-field-esc? f))))
          (if (null? (rest fields))
            filled
            (self (%sh-acc-break filled) (rest fields))))))))

; The word of `${x:-word}` or `${x:+word}` where the expansion stood.  Inside
; double quotes, and in a here-document's body, where quotes inside `${ }` are
; still quotes, it is one string with its own quotes taken off; outside them
; its fields splice in as they were written, so a quoted part is neither split
; nor globbed and an unquoted part is both.
(def %sh-add-word
  (fn (_ a label word split?)
    (if (if (= label %sh-label-dq) #t (= label %sh-label-heredoc))
      (let ((fs (%sh-expand-str word %sh-label-dq () ())))
        (let ((text (if (null? fs) "" (%sh-field-plain (first fs)))))
          (%sh-acc-add-literal a text (%sh-has-glob-meta? text))))
      ; The word stands in the expansion's place, so it is read as that place
      ; is: split where splitting is on, and a pattern in a pattern.
      (%sh-add-fields a
        (%sh-expand-str word %sh-label-bare
          (match
            ((eq? split? (lit pattern)) split?)
            ((%sh-splitting? split?) (lit fields))
            (#t ()))
          ())))))

; Whether SPLIT? has a word's expansions split into fields: `#t` or `fields`
; do, and a pattern, like nil, does not.
(def %sh-splitting?
  (fn (_ split?)
    (match
      ((eq? split? (lit pattern)) ())
      (#t split?))))

; One expansion's worth of text.  Split only when splitting is on AND we are
; outside quotes -- inside `"..."` a value keeps its spaces, which is the
; entire point of quoting it.
(def %sh-add-expansion
  (fn (_ a label text split?)
    (match
      ; An unquoted expansion's RESULT is subject to both splitting and
      ; globbing -- `X='*'; echo $X` globs, `echo "$X"` does not.  In a
      ; pattern a backslash it holds escapes the character after it, as one
      ; written in the pattern would, so it goes in as it is.
      ((= label %sh-label-bare)
        (match
          ((eq? split? (lit pattern))
            (%sh-acc-add a text (%sh-has-active-glob? text)))
          ((%sh-splitting? split?) (%sh-add-split a text))
          (#t (%sh-acc-add-value a text))))
      (#t (%sh-acc-add-literal a text (%sh-has-glob-meta? text))))))

; Push a word's fields onto a REVERSED accumulator, in order.  Both callers
; build their word list backwards and reverse at the end.
(def %sh-push-fields
  (fn (self fields acc)
    (if (null? fields) acc (self (rest fields) (pair (first fields) acc)))))

; --- ${NAME OP WORD} --------------------------------------------------------
;
; The parameter expansion operators.  Each is a NAME, whether a `:` in front of
; it means "null counts as unset", and what it does -- so they are a table and
; the walk that finds them is written once.
;
;   ${X:-w} ${X-w}   w when X is unset (or null, with the colon)
;   ${X:=w} ${X=w}   as above, and ASSIGN it
;   ${X:?w} ${X?w}   as above, but raise w
;   ${X:+w} ${X+w}   w when X is SET -- the inverted one
;   ${#X}            the length of X
;   ${X#p} ${X##p}   shortest / longest PREFIX matching the glob p, removed
;   ${X%p} ${X%%p}   shortest / longest SUFFIX, removed

; Every value operator answers from the same four facts, so they share a
; signature: the name (for `=`), the current value, whether the operator FIRED,
; and the word as written.  The word is expanded only when the operator fires,
; so `${x:-$(cmd)}` runs nothing when x is set.
;
; For `-` and `+` the word stands where the expansion stood, with the quoting
; it was written with, and the caller expands it there (see %sh-add-word).
; `=` assigns the word's value and `?` reports it, so those two take it
; expanded, its quotes and escapes off.
(def %sh-in-place (fn (_ word) (pair (lit in-place) word)))

(def %sh-word-value
  (fn (_ word)
    (let ((fs (%sh-expand-str word %sh-label-bare () ())))
      (if (null? fs) "" (%sh-field-plain (first fs))))))

(def %sh-param-default
  (fn (_ name val fired? word) (if fired? (%sh-in-place word) val)))

; Only a variable can be assigned this way: a positional parameter or a special
; that the operator would assign is refused, `${1:=x}` with no parameters.
(def %sh-param-assign
  (fn (_ name val fired? word)
    (match
      ((not fired?) val)
      ((not (%sh-name? name))
        (%sh-expansion-error (string-append name ": bad variable name")))
      (#t (do (def v (%sh-word-value word)) (%sh-var-set! name v) v)))))

(def %sh-param-error
  (fn (_ name val fired? word)
    (if fired?
      (let ((v (%sh-word-value word)))
        (%sh-expansion-error
          (string-append name ": "
            (if (= (string-length v) 0) "parameter not set" v))))
      val)))

; `+` fires on the opposite condition to the other three: it wants the word
; when the parameter IS set.  The caller inverts before calling, so this is
; written like its neighbours.
(def %sh-param-alt
  (fn (_ name val fired? word) (if fired? (%sh-in-place word) "")))

(def %sh-param-value-ops
  (list (pair "-" %sh-param-default)
        (pair "=" %sh-param-assign)
        (pair "?" %sh-param-error)
        (pair "+" %sh-param-alt)))

; --- Prefix and suffix trimming ---------------------------------------------
;
; %sh-glob-at answers "does this pattern match this WHOLE span", so trimming is
; a search for the span that matches: a prefix is s[0,k) and a suffix s[k,n).
; Scanning k upward finds the shortest prefix and the longest suffix; downward
; finds the other two.  One walk, a direction, and which end.
(def %sh-span-match
  (fn (self pat s from to k step)
    (if (or (< k 0) (> k (string-length s)))
      (- 0 1)
      (if (%sh-glob-at pat 0 (string-length pat) s (from k) (to k))
        k
        (self pat s from to (+ k step) step)))))

(def %sh-trim-prefix
  (fn (_ val pat longest?)
    (let ((n (string-length val)))
      (let ((k (%sh-span-match pat val (fn (_ k) 0) (fn (_ k) k)
                 (if longest? n 0) (if longest? (- 0 1) 1))))
        (if (< k 0) val (substring val k n))))))

(def %sh-trim-suffix
  (fn (_ val pat longest?)
    (let ((n (string-length val)))
      (let ((k (%sh-span-match pat val (fn (_ k) k) (fn (_ k) n)
                 (if longest? 0 n) (if longest? 1 (- 0 1)))))
        (if (< k 0) val (substring val 0 k))))))

(def %sh-param-trim-ops
  (list (pair "#"  (fn (_ val pat) (%sh-trim-prefix val pat ())))
        (pair "##" (fn (_ val pat) (%sh-trim-prefix val pat #t)))
        (pair "%"  (fn (_ val pat) (%sh-trim-suffix val pat ())))
        (pair "%%" (fn (_ val pat) (%sh-trim-suffix val pat #t)))))

; Longest first, so `##` is never read as `#` and `:-` never as `-`.
(def %sh-param-op-names
  (list ":-" ":=" ":?" ":+" "##" "%%" "-" "=" "?" "+" "#" "%"))

; --- Reading ${...} apart ----------------------------------------------------

(def %sh-str-starts?
  (fn (_ s prefix)
    (let ((n (string-length prefix)))
      (if (> n (string-length s))
        ()
        (string=? (substring s 0 n) prefix)))))

; `tail`, not `rest`: naming a parameter `rest` shadows the list primitive of
; that name, so the recursive step called a STRING.  ("object: no such method
; names".)
(def %sh-first-op
  (fn (self tail names)
    (if (null? names)
      ()
      (if (%sh-str-starts? tail (first names))
        (first names)
        (self tail (rest names))))))

; The leading parameter NAME: a run of name characters, a run of digits -- in
; braces a positional parameter's number may be more than one, `${10:-x}` --
; or a single special ($?, $#...), or empty when the braces open with an
; operator.
(def %sh-param-name
  (fn (_ inner)
    (let ((n (string-length inner)))
      (if (= n 0)
        ""
        (let ((c (string-ref inner 0)))
          (if (%sh-name-start? c)
            (substring inner 0 (%sh-name-end inner 0 n))
            (if (null? (%sh-table-get (substring inner 0 1) %sh-special-vars))
              (if (sh-digit? c) (substring inner 0 (%sh-ar-digits-end inner 0 n)) "")
              (substring inner 0 1))))))))

; Is the parameter unset?  `$!` is until a list has run in the background; any
; other special is always set; a positional is set when it is within range;
; anything else asks the variables.
(def %sh-param-unset?
  (fn (_ name)
    (match
      ((string=? name "!") (null? %sh-bg-pid))
      ((not (null? (%sh-table-get name %sh-special-vars))) ())
      ((%all-digits? name) (> (%sh-digits-int name) (length %sh-args)))
      (#t (null? (sh-var-get name))))))

(def %sh-param-apply
  (fn (_ name op word)
    (let ((val (%sh-var-value name))
          (trim (%sh-table-get op %sh-param-trim-ops)))
      (if (not (null? trim))
        ; A trim takes the word as a PATTERN, so it is expanded but not
        ; measured against set-ness.
        (trim val (%sh-expand-word word))
        ; A leading `:` makes null count as unset.  Tested once, here.
        (let ((colon? (%sh-str-starts? op ":")))
          (let ((base (if colon? (substring op 1 (string-length op)) op))
                (absent? (or (%sh-param-unset? name)
                             (and colon? (= (string-length val) 0)))))
            (let ((run (%sh-table-get base %sh-param-value-ops)))
              (if (null? run)
                val
                ; `+` fires on the opposite condition to the other three: it
                ; wants the word when the parameter is PRESENT.
                (run name val
                  (if (string=? base "+") (not absent?) absent?)
                  word)))))))))

; What `${...}` holds is a parameter, and then an operator or nothing at all.
; Anything else is no expansion: `${1a}`, `${a b}`, `${:-x}` and `${}` are
; refused rather than read as a name the shell has never been given.
(def %sh-bad-substitution
  (fn (_ inner)
    (%sh-expansion-error (string-append "${" inner "}: bad substitution"))))

; ${...} in full.  Answers the expanded text.
(def %sh-brace-expand
  (fn (_ inner)
    (let ((n (string-length inner)))
      (cond
        ((= n 0) (%sh-bad-substitution inner))
        ; ${#X} is a length when X is one parameter and nothing more.  ${#}
        ; alone is the parameter COUNT, which %sh-var-value already knows as
        ; the special "#" -- and so is the `#` an operator follows, in
        ; `${#:-x}` and `${##pat}`, which the arm below reads.
        ((and (> n 1) (= (string-ref inner 0) #\#)
              (= (string-length (%sh-param-name (substring inner 1 n))) (- n 1)))
          (ash-number->str
            (string-length (%sh-var-value-checked (substring inner 1 n)))))
        (else
          (let ((name (%sh-param-name inner)))
            (let ((tail (substring inner (string-length name) n)))
              (cond
                ((= (string-length name) 0) (%sh-bad-substitution inner))
                ((= (string-length tail) 0) (%sh-var-value-checked name))
                (else
                  (let ((op (%sh-first-op tail %sh-param-op-names)))
                    (if (null? op)
                      (%sh-bad-substitution inner)
                      (%sh-param-apply name op
                        (substring tail (string-length op)
                          (string-length tail))))))))))))))

; A plain run, and whether it holds a metacharacter, in one pass. Finding where
; the run ends looks at every character; the only other question about a run is
; whether it contains `*`, `?`, `[` or `\`, so asking here costs one test per
; character and saves two whole-field scans.  The flag rides in through the
; recursion, and once it is set the question is not asked again.
(def %sh-run (fn (_ end meta?) (pair end meta?)))
(def %sh-run-end (fn (_ r) (first r)))
(def %sh-run-meta? (fn (_ r) (rest r)))

; A run stops at a character the walk has an arm for.  In single quotes only
; the closing quote is special, so a `'...'` region is one run; inside double
; quotes a quote mark is ordinary text, and the walk has no arm for it there --
; a run that stopped at one would hand the walk a character it reads as
; neither, and the field would stand still.  A `~` ends a run only where one
; could expand, which is what TILDE? says; anywhere else it is ordinary text.
;
; Every character of every word comes through here, so the loop calls nothing
; but itself: the stop test and the metacharacter test are written out as
; matches rather than asked of helpers, which cost a call each per character.
; The four metacharacters are %sh-glob-meta's.
(def %sh-plain-run
  (fn (self s i n label meta? tilde?)
    (match
      ((fx<? i n)
        (match
          ((match
             ((= (string-ref s i) #\')
               (match ((= label %sh-label-dq) ()) ((= label %sh-label-heredoc) ()) (#t #t)))
             ((= (string-ref s i) #\~) tilde?)
             ((= label %sh-label-sq) ())
             ((= (string-ref s i) #\") (not (= label %sh-label-heredoc)))
             ((= (string-ref s i) #\\) #t)
             ((= (string-ref s i) #\`) #t)
             ((= (string-ref s i) #\$) #t)
             (#t ()))
            (%sh-run i meta?))
          (meta? (self s (fx+ i 1) n label #t tilde?))
          ((= (string-ref s i) #\*) (self s (fx+ i 1) n label #t tilde?))
          ((= (string-ref s i) #\?) (self s (fx+ i 1) n label #t tilde?))
          ((= (string-ref s i) #\[) (self s (fx+ i 1) n label #t tilde?))
          ((= (string-ref s i) #\\) (self s (fx+ i 1) n label #t tilde?))
          (#t (self s (fx+ i 1) n label () tilde?))))
      (#t (%sh-run i meta?)))))

; --- Tilde expansion --------------------------------------------------------
;
; `~` stands for HOME, but only where a shell says it does: at the start of a
; word, and -- in an assignment word only -- straight after the `=` and after
; any `:` beyond it, which makes `PATH=~/bin:~/lib` work. Everywhere else it is
; ordinary:
;
;   echo a~b        not at the start
;   echo x~         not at the start
;   echo a=~/x      an argument that looks like an assignment is not one
;
; Assignment position is a fact of the command, not something the word itself carries, so it is
; passed in from %collect-cmd-tokens. Quoting suppresses tilde for free -- the
; walk only stands on a bare `~`, so `"~"`, `'~'` and `\~` never reach here.
;
; Only a bare `~` expands: the next character must be `/`, `:` or the end of
; the word. `~user` wants the password database, absent here, so it is left as
; written -- what a shell gives for a user that does not exist. `~+` and `~-`
; are not implemented.
(def %sh-first-eq
  (fn (self s i n)
    (match
      ((not (fx<? i n)) -1)
      ((= (string-ref s i) #\=) i)
      (#t (self s (fx+ i 1) n)))))

(def %sh-tilde-pos?
  (fn (_ s i assign? eq)
    (if (= i 0)
      #t
      (and assign?
           (let ((p (string-ref s (- i 1))))
             (or (and (= p #\=) (= (- i 1) eq))
                 (and (= p #\:) (> (- i 1) eq))))))))

(def %sh-tilde-bare?
  (fn (_ s i n)
    (or (= (+ i 1) n)
        (let ((d (string-ref s (+ i 1))))
          (or (= d #\/) (= d #\:))))))

; The home directory this `~` stands for, or () if it stands for nothing.
(def %sh-tilde-home
  (fn (_ s i n assign? eq)
    (if (and (%sh-tilde-pos? s i assign? eq) (%sh-tilde-bare? s i n))
      (let ((home (sh-var-get "HOME")))
        (if (or (null? home) (= (string-length home) 0)) () home))
      ())))

(%sh-collect)
; --- Arithmetic expansion: $(( ... )) ---------------------------------------
;
; The tokenizer already hands this over whole -- %sh-cs-end counts parens, so
; `$((1+2))` is one word -- and `$(` and `$((` are told apart by their CONTENT:
; an inner text that opens with `(` and closes with `)` is arithmetic.  That is
; also how POSIX disambiguates, and why `$( (cmd) )` needs its space: with one,
; the inner text starts with a space and is a command substitution.
;
; Integers only, which is what POSIX requires; a name evaluates to its value
; and anything unset or non-numeric is 0.

; An operand read is its value and the index after it, (VALUE . INDEX).  These
; name the pair's parts and are the pair operations themselves, since the
; reader builds and takes one apart at every operand.
(def %sh-ar pair)
(def %sh-ar-val first)
(def %sh-ar-pos rest)

; An expression's tree runs each time the expansion does, and one with
; something to expand is read each time as well, so both are written in the
; forms that cost least: `match`, which allocates nothing, rather than `if`,
; `not`, `and` or `or`, which allocate each time they run; and a function's
; `def`s in its own body rather than inside a `do`, which rebuilds its body
; every time it runs.  A `match` clause holds one form, so a clause that needs
; a binding calls a function that makes it.
(def %sh-bool-int (fn (_ p) (match (p 1) (#t 0))))
(def %sh-truthy? (fn (_ n) (match ((= n 0) ()) (#t #t))))

; The operators, by precedence: each level binds tighter than the one before.
; Adding one is adding it to a level and to the table -- the parser below reads
; both and knows nothing else about them.
; Loosest binding first.  POSIX orders the bitwise operators between `&&` and
; the equality tests, and the shifts between the comparisons and `+`.
(def %sh-ar-levels
  (list (list "||")
        (list "&&")
        (list "|")
        (list "^")
        (list "&")
        (list "==" "!=")
        (list "<=" ">=" "<" ">")
        (list "<<" ">>")
        (list "+" "-")
        (list "*" "/" "%")))

(def %sh-ar-ops
  (list (pair "||" (fn (_ a b)
                     (match ((%sh-truthy? a) 1) ((%sh-truthy? b) 1) (#t 0))))
        (pair "&&" (fn (_ a b)
                     (match
                       ((%sh-truthy? a) (%sh-bool-int (%sh-truthy? b)))
                       (#t 0))))
        (pair "==" (fn (_ a b) (%sh-bool-int (= a b))))
        (pair "!=" (fn (_ a b) (match ((= a b) 0) (#t 1))))
        ; The comparisons are the integer door's, which orders a bignum
        ; operand correctly and costs nothing next to the tower's.
        (pair "<=" (fn (_ a b) (match ((fx<? b a) 0) (#t 1))))
        (pair ">=" (fn (_ a b) (match ((fx<? a b) 0) (#t 1))))
        (pair "<"  (fn (_ a b) (match ((fx<? a b) 1) (#t 0))))
        (pair ">"  (fn (_ a b) (match ((fx<? b a) 1) (#t 0))))
        (pair "+"  (fn (_ a b) (+ a b)))
        (pair "-"  (fn (_ a b) (- a b)))
        (pair "*"  (fn (_ a b) (* a b)))
        ; INTEGER division, truncating toward zero.  Bare `/` answers a
        ; RATIONAL here -- x has a numeric tower, so `$((10/3))` came out as
        ; the two characters `10/3` -- and POSIX arithmetic is integer-only.
        ; convert-to-int truncates the right way at both signs (10/3 -> 3,
        ; -10/3 -> -3).
        (pair "/"  (fn (_ a b)
                     (if (= b 0)
                       (error "arithmetic: division by 0")
                       (convert (/ a b) ash-int-type))))
        (pair "%"  (fn (_ a b)
                     (if (= b 0) (error "arithmetic: division by 0") (% a b))))
        ; Int-only operators, which is all POSIX arithmetic has: the tower's
        ; wider numbers never reach here because every operand is an integer.
        (pair "&"  (fn (_ a b) (& a b)))
        (pair "|"  (fn (_ a b) (| a b)))
        (pair "^"  (fn (_ a b) (^ a b)))
        (pair "<<" (fn (_ a b) (<< a b)))
        (pair ">>" (fn (_ a b) (>> a b)))))

; What `&&` and `||` answer from the left alone, or () when the right side is
; still needed.  C settles this and POSIX defers to C: the side not taken is
; not evaluated, which is what lets `$((n && total/n))` guard its own
; division.
(def %sh-ar-shorts
  (list (pair "&&" (fn (_ a) (match ((%sh-truthy? a) ()) (#t 0))))
        (pair "||" (fn (_ a) (match ((%sh-truthy? a) 1) (#t ()))))))

(def %sh-ar-rank-names
  (fn (self names rank out)
    (if (null? names)
      out
      (self (rest names) rank
            (pair (pair (first names)
                        (pair rank
                              (pair (%sh-table-get (first names) %sh-ar-ops)
                                    (%sh-table-get (first names) %sh-ar-shorts))))
                  out)))))

(def %sh-ar-rank-levels
  (fn (self levels rank out)
    (if (null? levels)
      out
      (self (rest levels) (+ rank 1)
            (%sh-ar-rank-names (first levels) rank out)))))

; Every binary operator as (NAME RANK OP . SHORT).  RANK is its level's place
; in %sh-ar-levels counted from 1 at the loosest, OP its function in
; %sh-ar-ops, and SHORT its function in %sh-ar-shorts or ().  All three come
; from those tables, which stay the one place an operator is written, and ride
; in the entry so an operator is applied without its name being looked up
; again.  Below the walks that build it because this is a value read as the
; file loads, not a body resolved when it is called.
(def %sh-ar-ranks (%sh-ar-rank-levels %sh-ar-levels 1 ()))

; An operator table's entries grouped by the character their names start with,
; as (CHAR ENTRY ...), each group longest name first.  The character at a
; position then rules out every other group before a spelling is compared, and
; the first entry of its group spelled there is the longest one.
(def %sh-ar-group-add
  (fn (self entry group)
    (match
      ((null? group) (list entry))
      ((fx<? (string-length (first (first group))) (string-length (first entry)))
        (pair entry group))
      (#t (pair (first group) (self entry (rest group)))))))

(def %sh-ar-groups-add
  (fn (self entry groups)
    (match
      ((null? groups) (list (list (string-ref (first entry) 0) entry)))
      ((= (first (first groups)) (string-ref (first entry) 0))
        (pair (pair (first (first groups))
                    (%sh-ar-group-add entry (rest (first groups))))
              (rest groups)))
      (#t (pair (first groups) (self entry (rest groups)))))))

(def %sh-ar-groups
  (fn (self entries groups)
    (match
      ((null? entries) groups)
      (#t (self (rest entries) (%sh-ar-groups-add (first entries) groups))))))

(def %sh-ar-rank-groups (%sh-ar-groups %sh-ar-ranks ()))

(def %sh-ar-skip-ws
  (fn (self s i n)
    (match
      ((fx<? i n)
        (match ((%sh-ws-char? (string-ref s i)) (self s (fx+ i 1) n)) (#t i)))
      (#t i))))

; Does the text from K spell NAME from J?  It is asked of every operator name
; wherever an operator could stand and nearly always answers no, so it builds
; nothing and tests only with `=`: the ordering comparisons go through the
; numeric tower and cost hundreds of heap objects each.  J counts up to LEN
; and K up to N exactly, which is what lets equality stand in for them.
(def %sh-ar-spells?
  (fn (self s k n name j len)
    (match
      ((= j len) #t)
      ((= k n) ())
      ((= (string-ref s k) (string-ref name j))
        (self s (fx+ k 1) n name (fx+ j 1) len))
      (#t ()))))

(def %sh-ar-op-here?
  (fn (_ s i n name)
    (%sh-ar-spells? s i n name 0 (string-length name))))

; The entry of the operator written at I in a table GROUPS grouped as above, or
; nil: the longest spelling there, whatever its rank.  Asking one level at a
; time would read `a||b` as a bitwise or, because `|` binds tighter and would
; be found first.
(def %sh-ar-op-at
  (fn (self s i n groups)
    (match
      ((null? groups) ())
      ((= (string-ref s i) (first (first groups)))
        (%sh-ar-spelled s i n (rest (first groups))))
      (#t (self s i n (rest groups))))))

; The first of ENTRIES whose name is spelled at I, or nil.
(def %sh-ar-spelled
  (fn (self s i n entries)
    (match
      ((null? entries) ())
      ((%sh-ar-op-here? s i n (first (first entries))) (first entries))
      (#t (self s i n (rest entries))))))

(def %sh-ar-digits-end
  (fn (self s i n)
    (match
      ((fx<? i n)
        (match ((sh-digit? (string-ref s i)) (self s (fx+ i 1) n)) (#t i)))
      (#t i))))

(def %sh-hex-digit?
  (fn (_ c)
    (match
      ((sh-digit? c) #t)
      ((fx<? c #\A) ())
      ((not (fx<? #\F c)) #t)
      ((fx<? c #\a) ())
      (#t (not (fx<? #\f c))))))

; A digit's value, C being one of 0-9, a-f or A-F, as every caller has already
; seen to: 48 is the code of #\0, and a..f and A..F read as 10..15.
(def %sh-digit-value
  (fn (_ c)
    (match
      ((sh-digit? c) (fx+ c -48))
      ((fx<? c #\a) (fx+ c -55))
      (#t (fx+ c -87)))))

(def %sh-ar-hex-end
  (fn (self s i n)
    (match
      ((fx<? i n)
        (match ((%sh-hex-digit? (string-ref s i)) (self s (fx+ i 1) n)) (#t i)))
      (#t i))))

; A leading `0x` is hexadecimal; everything else is digits, and whether those
; read as octal or decimal is settled by the leading zero when the text is
; converted.
(def %sh-ar-hex-prefix?
  (fn (_ s i n)
    (match
      ((not (fx<? (fx+ i 1) n)) ())
      ((not (= (string-ref s i) #\0)) ())
      ((= (string-ref s (fx+ i 1)) #\x) #t)
      (#t (= (string-ref s (fx+ i 1)) #\X)))))

(def %sh-ar-number-end
  (fn (_ s i n)
    (match
      ((%sh-ar-hex-prefix? s i n) (%sh-ar-hex-end s (fx+ i 2) n))
      (#t (%sh-ar-digits-end s i n)))))

; The digits from I to N, read in BASE, or nil for a digit the base does not
; have.  That is an error rather than a silent misreading: `08` is a typo for
; either 8 or 010, and answering one of them would be a guess.
;
; Fifteen digits or fewer stay inside a machine word in any base up to 16 --
; 16^15 is 2^60 -- so they are read on the integer doors, whose sums wrap past
; one; a longer run is read with the tower, which carries it into a bignum when
; it has to.
(def %sh-ar-digits-value
  (fn (_ text i n base)
    (match
      ((fx<? n (fx+ i 16)) (%sh-ar-digits-short text i n base 0))
      (#t (%sh-ar-digits-long text i n base 0)))))

; A digit's value is asked twice rather than bound: a binding inside the clause
; would need a `do`, which costs more than the second call.
(def %sh-ar-digits-short
  (fn (self text i n base acc)
    (match
      ((fx<? i n)
        (match
          ((fx<? (%sh-digit-value (string-ref text i)) base)
            (self text (fx+ i 1) n base
                  (fx+ (fx* acc base) (%sh-digit-value (string-ref text i)))))
          (#t ())))
      (#t acc))))

(def %sh-ar-digits-long
  (fn (self text i n base acc)
    (match
      ((fx<? i n)
        (match
          ((fx<? (%sh-digit-value (string-ref text i)) base)
            (self text (fx+ i 1) n base
                  (+ (* acc base) (%sh-digit-value (string-ref text i)))))
          (#t ())))
      (#t acc))))

(def %sh-ar-invalid-message
  (fn (_ text) (string-append "arithmetic: invalid number " text)))

(def %sh-ar-invalid-number
  (fn (_ text) (%sh-expansion-error (%sh-ar-invalid-message text))))

(def %sh-ar-hex?
  (fn (_ text n) (match ((fx<? 2 n) (%sh-ar-hex-prefix? text 0 n)) (#t ()))))

(def %sh-ar-octal?
  (fn (_ text n)
    (match
      ((fx<? 1 n)
        (match
          ((= (string-ref text 0) #\0) (sh-digit? (string-ref text 1)))
          (#t ())))
      (#t ()))))

; TEXT's value as a number; an invalid number raises.
(def %sh-ar-num
  (fn (_ text) (%sh-ar-num-valid text (%sh-ar-num-read text))))

(def %sh-ar-num-valid
  (fn (_ text v) (match ((null? v) (%sh-ar-invalid-number text)) (#t v))))

; TEXT's value as a number, or nil when a digit is one its base does not have.
; An unset or non-numeric name is 0, which is POSIX.  `convert` answers nil
; for both rather than raising, so a guard alone does not catch it -- that nil
; reached `+` as an operand and the whole expansion died.
(def %sh-ar-num-read
  (fn (_ text)
    (def n (string-length text))
    (match
      ((%sh-ar-hex? text n) (%sh-ar-digits-value text 2 n 16))
      ((%sh-ar-octal? text n) (%sh-ar-digits-value text 1 n 8))
      ; Decimal digits by the same loop: `convert` costs several times as
      ; much, and is left for text that is not digits alone.
      ((%all-digits? text) (%sh-ar-digits-value text 0 n 10))
      (#t (%sh-ar-converted text)))))

(def %sh-ar-converted
  (fn (_ text)
    (def v (guard (_ ()) (convert text ash-int-type)))
    (match ((null? v) 0) (#t v))))

; A variable's value is read as an integer constant with blanks around it and a
; sign in front allowed, since $((n)) answers what $(($n)) does: `n=$(wc -l <
; f)` holds "       3" where wc pads its count.  A bare decimal constant, the
; usual value, is read as it stands.
(def %sh-ar-value-num
  (fn (_ text)
    (def len (string-length text))
    (match
      ((= len 0) 0)
      ((fx<? 15 len) (%sh-ar-value-other text))
      ((= (string-ref text 0) #\0) (%sh-ar-value-other text))
      (#t (%sh-decimal-plain text 0 len 0 %sh-ar-value-other)))))

; A value that is not one to fifteen decimal digits opening with no 0.
(def %sh-ar-value-other
  (fn (_ text)
    (def len (string-length text))
    (match
      ((%sh-ar-decimal? text len) (%sh-ar-digits-value text 0 len 10))
      ((sh-digit? (string-ref text 0))
        (match
          ((%sh-ws-char? (string-ref text (fx+ len -1)))
            (%sh-ar-padded-num text len))
          (#t (%sh-ar-num text))))
      (#t (%sh-ar-padded-num text len)))))

; Is TEXT, LEN long and not empty, decimal digits that do not open with 0?
(def %sh-ar-decimal?
  (fn (_ text len)
    (match
      ((= (string-ref text 0) #\0) ())
      (#t (= (%sh-ar-digits-end text 0 len) len)))))

; NAME's value as a number, 0 when it is unset.  A name is never a special
; parameter's, so the variables are asked directly.
(def %sh-ar-var-num
  (fn (_ name)
    (def v (sh-var-get name))
    (match ((null? v) 0) (#t (%sh-ar-value-num v)))))

; The index just past the last character of S before N that is not a blank.
(def %sh-ar-ws-before
  (fn (self s n)
    (match
      ((fx<? 0 n)
        (match
          ((%sh-ws-char? (string-ref s (fx+ n -1))) (self s (fx+ n -1)))
          (#t n)))
      (#t n))))

(def %sh-ar-padded-num
  (fn (_ text len)
    (def n (%sh-ar-ws-before text len))
    (def i (%sh-ar-skip-ws text 0 n))
    (match
      ((fx<? i n)
        (match
          ((= (string-ref text i) #\-)
            (- 0 (%sh-ar-num (substring text (fx+ i 1) n))))
          ((= (string-ref text i) #\+)
            (%sh-ar-num (substring text (fx+ i 1) n)))
          (#t (%sh-ar-num (substring text i n)))))
      (#t 0))))

; An expression is read once into a tree (%sh-ar-read), and the tree is run
; each time the expansion is (%sh-ar-run).  A read of an operand or an
; expression is (NODE . INDEX), INDEX the index past its text.  A node is a
; list headed by what it is:
;
;   (num VALUE)                  a literal
;   (name NAME)                  a variable, whose value is asked when it runs
;   (neg X) (not X) (compl X)
;   (bin OP LEFT RIGHT)          OP a binary operator's function
;   (short SHORT OP LEFT RIGHT)  `&&` or `||`: SHORT answers from LEFT alone
;   (cond TEST YES NO)
;   (assign NAME OP RIGHT)       OP applied to NAME's value first, or ()
;   (then X Y)                   X, and then Y
;   (fail MESSAGE)               text that is no arithmetic
;   (stop MESSAGE X)             X, which the read stopped inside
;
; The read goes no further than text that is no arithmetic -- an operand
; missing, a `(` with no `)`, a digit its base does not have, text after the
; expression -- and the error is a node where the read found it.  A read that
; stops answers -1 for its INDEX, and each node it was inside is a stop, which
; carries the error's MESSAGE: a part that is not run can tell whether it holds
; the error without being walked.
(def %sh-ar-read-binary ())
(def %sh-ar-read-climb ())
(def %sh-ar-read-primary ())

(def %sh-ar-fail (fn (_ message) (%sh-ar (list (lit fail) message) -1)))

; The fail of the expression S, which is no arithmetic: an operand is missing --
; the text ends, or the character there starts none -- or a `(` has no `)`.
; dash and bash both refuse such an expression, the empty one included in dash.
(def %sh-ar-syntax-error
  (fn (_ s) (%sh-ar-fail (string-append "arithmetic: syntax error in " s))))

; NODE, read to where LAST, the read of its last part, ends: a stop when LAST
; stopped.  A fail and a stop both carry their MESSAGE second.
(def %sh-ar-read-node
  (fn (_ node last)
    (match
      ((fx<? (%sh-ar-pos last) 0)
        (%sh-ar (list (lit stop) (first (rest (%sh-ar-val last))) node) -1))
      (#t (%sh-ar node (%sh-ar-pos last))))))

(set! %sh-ar-read-primary
  (fn (_ s i0 n)
    (def i (%sh-ar-skip-ws s i0 n))
    (match
      ((fx<? i n) (%sh-ar-operand s i n (string-ref s i)))
      (#t (%sh-ar-syntax-error s)))))

; The operand starting at I, whose first character is C.  A name, the usual
; operand, is asked first; no character starts two operand alternatives.
(def %sh-ar-operand
  (fn (_ s i n c)
    (match
      ((%sh-name-start? c) (%sh-ar-name s i (%sh-name-end s (fx+ i 1) n)))
      ((sh-digit? c) (%sh-ar-literal s i (%sh-ar-number-end s i n)))
      ((= c #\() (%sh-ar-closed s (%sh-ar-read-assignment s (fx+ i 1) n) n))
      ((= c #\-) (%sh-ar-unary (lit neg) (%sh-ar-read-primary s (fx+ i 1) n)))
      ((= c #\+) (%sh-ar-read-primary s (fx+ i 1) n))
      ((= c #\!) (%sh-ar-unary (lit not) (%sh-ar-read-primary s (fx+ i 1) n)))
      ((= c #\~) (%sh-ar-unary (lit compl) (%sh-ar-read-primary s (fx+ i 1) n)))
      (#t (%sh-ar-syntax-error s)))))

; The name from I to E, whose value the tree asks for each time it runs.
(def %sh-ar-name
  (fn (_ s i e) (%sh-ar (list (lit name) (substring s i e)) e)))

; The literal from I to E, read to its value.  One that does not open with 0 is
; decimal digits, read where it stands.  A digit its base does not have is an
; error wherever the literal is, a branch that is not taken included: what such
; a branch skips is arithmetic, not spelling.
(def %sh-ar-literal
  (fn (_ s i e)
    (def v (match
             ((= (string-ref s i) #\0) (%sh-ar-num-read (substring s i e)))
             (#t (%sh-ar-digits-value s i e 10))))
    (match
      ((null? v) (%sh-ar-fail (%sh-ar-invalid-message (substring s i e))))
      (#t (%sh-ar (list (lit num) v) e)))))

; A parenthesised expression, INNER, and the `)` that must follow it.
(def %sh-ar-closed
  (fn (_ s inner n)
    (match
      ((fx<? (%sh-ar-pos inner) 0) inner)
      (#t (%sh-ar-close s inner n (%sh-ar-skip-ws s (%sh-ar-pos inner) n))))))

(def %sh-ar-close
  (fn (_ s inner n e)
    (match
      ((fx<? e n)
        (match
          ((= (string-ref s e) #\)) (%sh-ar (%sh-ar-val inner) (fx+ e 1)))
          (#t (%sh-ar-then (%sh-ar-val inner) (%sh-ar-syntax-error s)))))
      (#t (%sh-ar-then (%sh-ar-val inner) (%sh-ar-syntax-error s))))))

; NODE, read whole, and then the error FAILED.
(def %sh-ar-then
  (fn (_ node failed)
    (%sh-ar-read-node (list (lit then) node (%sh-ar-val failed)) failed)))

(def %sh-ar-unary
  (fn (_ what r) (%sh-ar-read-node (list what (%sh-ar-val r)) r)))

; Operands joined by binary operators, read by rank.  An operator ranked below
; LOWEST belongs to an enclosing call and ends this one.  The right operand of
; a rank-R operator is read with LOWEST at R+1, which takes tighter operators
; into it and leaves equal ones to this loop, so every level is
; left-associative.  The operator after an operand is read once for each call
; still open there, not once for every level.
(set! %sh-ar-read-binary
  (fn (_ s i n lowest)
    (%sh-ar-read-climb s (%sh-ar-read-primary s i n) n lowest)))

; Does this operator entry carry on an expression whose operators rank LOWEST
; or above?
(def %sh-ar-binds?
  (fn (_ entry lowest)
    (match
      ((null? entry) ())
      ((fx<? (first (rest entry)) lowest) ())
      (#t #t))))

; Fold each further operator onto what is already read.  A LEFT the read
; stopped in is where the read ends, so it is looked past as though at the end.
(set! %sh-ar-read-climb
  (fn (self s left n lowest)
    (def i (match
             ((fx<? (%sh-ar-pos left) 0) n)
             (#t (%sh-ar-skip-ws s (%sh-ar-pos left) n))))
    (def entry (match ((fx<? i n) (%sh-ar-op-at s i n %sh-ar-rank-groups)) (#t ())))
    (match
      ((fx<? (%sh-ar-pos left) 0) left)
      ((%sh-ar-binds? entry lowest) (%sh-ar-fold self s left n lowest i entry))
      (#t (%sh-ar (%sh-ar-val left) i)))))

; LEFT and the right operand of ENTRY's operator at I, one node that CLIMB
; carries on from.
(def %sh-ar-fold
  (fn (_ climb s left n lowest i entry)
    (def right (%sh-ar-read-binary s (fx+ i (string-length (first entry))) n
                 (fx+ (first (rest entry)) 1)))
    (climb s (%sh-ar-read-node (%sh-ar-op-node entry left right) right) n lowest)))

; The node of ENTRY's operator on the reads LEFT and RIGHT.  Its SHORT, the
; answer from the left side alone, is only `&&`'s and `||`'s.
(def %sh-ar-op-node
  (fn (_ entry left right)
    (match
      ((null? (rest (rest (rest entry))))
        (list (lit bin) (first (rest (rest entry)))
              (%sh-ar-val left) (%sh-ar-val right)))
      (#t (list (lit short) (rest (rest (rest entry))) (first (rest (rest entry)))
                (%sh-ar-val left) (%sh-ar-val right))))))

; `c ? a : b`, looser than every binary operator and grouping to the right.
(def %sh-ar-read-conditional ())

(set! %sh-ar-read-conditional
  (fn (_ s i n)
    (def test (%sh-ar-read-binary s i n 1))
    (match
      ((fx<? (%sh-ar-pos test) 0) test)
      (#t (%sh-ar-query s n test (%sh-ar-skip-ws s (%sh-ar-pos test) n))))))

(def %sh-ar-query
  (fn (_ s n test q)
    (match
      ((fx<? q n)
        (match
          ((= (string-ref s q) #\?) (%sh-ar-branches s q n test))
          (#t test)))
      (#t test))))

; The two branches after TEST and the `?` at Q.  The first branch is a whole
; expression, assignment included, as in C; the second is only a conditional.
(def %sh-ar-branches
  (fn (_ s q n test)
    (def yes (%sh-ar-read-assignment s (fx+ q 1) n))
    (match
      ((fx<? (%sh-ar-pos yes) 0)
        (%sh-ar-read-node (list (lit cond) (%sh-ar-val test) (%sh-ar-val yes) ())
                          yes))
      (#t (%sh-ar-branch-no test yes
            (%sh-ar-read-conditional s
              (%sh-ar-past-colon s (%sh-ar-skip-ws s (%sh-ar-pos yes) n) n) n))))))

(def %sh-ar-branch-no
  (fn (_ test yes no)
    (%sh-ar-read-node
      (list (lit cond) (%sh-ar-val test) (%sh-ar-val yes) (%sh-ar-val no)) no)))

(def %sh-ar-past-colon
  (fn (_ s c n)
    (match
      ((fx<? c n) (match ((= (string-ref s c) #\:) (fx+ c 1)) (#t c)))
      (#t c))))

; The assignment operators, each with the binary operator it applies to the
; variable's value first -- () for plain `=`.
(def %sh-ar-assign-ops
  (list (pair "=" ()) (pair "+=" "+") (pair "-=" "-") (pair "*=" "*")
        (pair "/=" "/") (pair "%=" "%") (pair "<<=" "<<") (pair ">>=" ">>")
        (pair "&=" "&") (pair "^=" "^") (pair "|=" "|")))

(def %sh-ar-assign-groups (%sh-ar-groups %sh-ar-assign-ops ()))

; Does a binary operator longer than LEN start at K?  Then what looked like an
; assignment operator is only the front of it: `==` against `=`.
(def %sh-ar-longer-binary?
  (fn (_ s k n len)
    (def binary (%sh-ar-op-at s k n %sh-ar-rank-groups))
    (match
      ((null? binary) ())
      (#t (fx<? len (string-length (first binary)))))))

; Is there an `=` from K up to STOP, and before N?  Every assignment operator is
; one to three characters ending in `=`, so an operator at K with none in its
; first three characters is not one, and the table need not be asked.
(def %sh-ar-eq-near?
  (fn (self s k n stop)
    (match
      ((fx<? k n)
        (match
          ((fx<? k stop)
            (match ((= (string-ref s k) #\=) #t) (#t (self s (fx+ k 1) n stop))))
          (#t ())))
      (#t ()))))

; When the text at I is an assignment, its NAME, its operator entry and where
; its right side starts; () when it is not one.
(def %sh-ar-assign-target
  (fn (_ s i n)
    (match
      ((fx<? i n)
        (match
          ((%sh-name-start? (string-ref s i))
            (%sh-ar-assign-after s i (%sh-name-end s (fx+ i 1) n) n))
          (#t ())))
      (#t ()))))

; The target when the name from I to E has an assignment operator after it.
(def %sh-ar-assign-after
  (fn (_ s i e n)
    (def k (%sh-ar-skip-ws s e n))
    (def op (match
              ((%sh-ar-eq-near? s k n (fx+ k 3))
                (%sh-ar-op-at s k n %sh-ar-assign-groups))
              (#t ())))
    (match
      ((null? op) ())
      ((%sh-ar-longer-binary? s k n (string-length (first op))) ())
      (#t (list (substring s i e) op (fx+ k (string-length (first op))))))))

; An assignment: the loosest expression, grouping to the right, so `x = y = 3`
; sets both.
(def %sh-ar-read-assignment ())

(set! %sh-ar-read-assignment
  (fn (_ s i0 n)
    (def i (%sh-ar-skip-ws s i0 n))
    (def target (%sh-ar-assign-target s i n))
    (match
      ((null? target) (%sh-ar-read-conditional s i n))
      (#t (%sh-ar-assign s n target)))))

(def %sh-ar-assign
  (fn (_ s n target)
    (def right (%sh-ar-read-assignment s (first (rest (rest target))) n))
    (%sh-ar-read-node
      (list (lit assign) (first target) (%sh-ar-assign-op (first (rest target)))
            (%sh-ar-val right))
      right)))

; The function the assignment operator entry OP applies to the variable's value
; and the right side, or () for plain `=`.
(def %sh-ar-assign-op
  (fn (_ op)
    (match ((null? (rest op)) ()) (#t (%sh-table-get (rest op) %sh-ar-ops)))))

; The tree of the expression TEXT.  The whole text is one expression: anything
; left after it is an error rather than text to skip, so `$((1 2))` and
; `$((1=2))` are refused.
(def %sh-ar-read
  (fn (_ text)
    (def n (string-length text))
    (def r (%sh-ar-read-assignment text 0 n))
    (match
      ((fx<? (%sh-ar-pos r) 0) (%sh-ar-val r))
      ((fx<? (%sh-ar-skip-ws text (%sh-ar-pos r) n) n)
        (%sh-ar-val (%sh-ar-then (%sh-ar-val r) (%sh-ar-syntax-error text))))
      (#t (%sh-ar-val r)))))

; A tree runs its parts in the order its text has them, so a variable is set,
; and an error raised, where a walk of the text would set or raise it.  A part
; whose value is not wanted -- the right side of an `&&` or `||` its left side
; settles, the branch of a `?:` not taken -- is not run; one the read stopped
; in raises its error instead, where the walk would have found it.  The nodes
; a loop runs most -- a name, a literal, an operator -- are asked first.
(def %sh-ar-run
  (fn (self node)
    (match
      ((eq? (first node) (lit name)) (%sh-ar-var-num (first (rest node))))
      ((eq? (first node) (lit num)) (first (rest node)))
      ((eq? (first node) (lit bin))
        (%sh-ar-run-bin (first (rest node)) (first (rest (rest (rest node))))
                        (self (first (rest (rest node))))))
      ((eq? (first node) (lit short))
        (%sh-ar-run-short (rest node) (self (first (rest (rest (rest node)))))))
      ((eq? (first node) (lit assign))
        (%sh-ar-store (first (rest node)) (first (rest (rest node)))
                      (self (first (rest (rest (rest node)))))))
      ((eq? (first node) (lit neg)) (- 0 (self (first (rest node)))))
      ((eq? (first node) (lit not)) (%sh-ar-not (self (first (rest node)))))
      ; Two's complement, written as arithmetic so it needs no word width: ~x
      ; is -(x + 1) for every integer.
      ((eq? (first node) (lit compl)) (- 0 (+ (self (first (rest node))) 1)))
      ((eq? (first node) (lit cond))
        (%sh-ar-run-cond (rest (rest node)) (self (first (rest node)))))
      ((eq? (first node) (lit then))
        (%sh-ar-run-after (first (rest (rest node))) (self (first (rest node)))))
      ((eq? (first node) (lit stop)) (self (first (rest (rest node)))))
      (#t (%sh-expansion-error (first (rest node)))))))

(def %sh-ar-not (fn (_ v) (match ((%sh-truthy? v) 0) (#t 1))))

; NODE's value.  BEFORE, what runs ahead of it, is an argument, so it is asked
; first.
(def %sh-ar-run-after (fn (_ node before) (%sh-ar-run node)))

; The operator OP on LEFT, run already, and the part RIGHT.
(def %sh-ar-run-bin (fn (_ op right left) (op left (%sh-ar-run right))))

; The parts PARTS, (SHORT OP LEFT RIGHT), of an `&&` or `||` whose left side
; answered LEFT.  RIGHT runs only when SHORT answers nothing from LEFT alone.
(def %sh-ar-run-short
  (fn (_ parts left) (%sh-ar-run-known parts left ((first parts) left))))

(def %sh-ar-run-known
  (fn (_ parts left known)
    (match
      ((null? known)
        ((first (rest parts)) left (%sh-ar-run (first (rest (rest (rest parts)))))))
      (#t (%sh-ar-passed (first (rest (rest (rest parts)))) known)))))

; VALUE, the answer where NODE is not run; a NODE the read stopped in raises its
; error instead.
(def %sh-ar-passed
  (fn (_ node value)
    (match
      ((null? node) value)
      ((eq? (first node) (lit stop)) (%sh-expansion-error (first (rest node))))
      ((eq? (first node) (lit fail)) (%sh-expansion-error (first (rest node))))
      (#t value))))

; The branches BRANCHES, (YES NO), of a `?:` whose test answered TEST.
(def %sh-ar-run-cond
  (fn (_ branches test)
    (match
      ((%sh-truthy? test)
        (%sh-ar-passed (first (rest branches)) (%sh-ar-run (first branches))))
      (#t (%sh-ar-run-after (first (rest branches))
            (%sh-ar-passed (first branches) ()))))))

; Give NAME what OP makes of its value and RIGHT -- RIGHT itself when OP is nil,
; for plain `=` -- and answer it.
(def %sh-ar-store
  (fn (_ name op right)
    (def value (match ((null? op) right) (#t (op (%sh-ar-var-num name) right))))
    (%sh-var-set! name (ash-number->str value))
    value))

; The value of the expression TEXT, as the text of a number.
(def %sh-arith-eval
  (fn (_ text) (ash-number->str (%sh-ar-run (%sh-ar-read text)))))

(def %sh-arith-run
  (fn (_ tree) (ash-number->str (%sh-ar-run tree))))

; Is the `$(` text from I to E an arithmetic expansion rather than a command
; one: two characters or more, the first `(` and the last `)`?
(def %sh-arith-at?
  (fn (_ s i e)
    (match
      ((fx<? (fx+ i 1) e)
        (match
          ((= (string-ref s i) #\() (= (string-ref s (fx+ e -1)) #\)))
          (#t ())))
      (#t ()))))

; The expression from I to E of S, inside an arithmetic expansion's `(( ))`,
; with its parameters, command substitutions and nested arithmetic expanded as
; in double quotes before it is evaluated (POSIX 2.6.4): `$((i+$j))`,
; `$(( $(wc -l <f) + 1 ))`.  Most expressions are names, numbers and operators,
; and a plain run that reaches E says there is nothing to expand without
; building anything.
;
; A word's plan reads the expression once (%sh-arith-read): its text, and its
; tree when there is nothing to expand, so each run of the plan runs the tree.
; An expression with something to expand is expanded and read each time it
; runs (%sh-arith-value).
(def %sh-arith-read
  (fn (_ s i e)
    (%sh-arith-read-plain (substring s i e)
      (= (%sh-run-end (%sh-plain-run s i e %sh-label-heredoc #t ())) e))))

(def %sh-arith-read-plain
  (fn (_ text plain?) (list text (match (plain? (%sh-ar-read text)) (#t ())))))

(def %sh-arith-value
  (fn (_ read)
    (match
      ((null? (first (rest read))) (%sh-arith-eval (%sh-expand-str-dq (first read))))
      (#t (%sh-arith-run (first (rest read)))))))

(%sh-collect)
; --- The walk ---------------------------------------------------------------
;
; LABEL says which region the scan is in.  A word is not uniformly
; quoted: `X="a b"` and `pre'lit'$X` are each several regions in one word, and
; the label is which one the scan is inside right now.
(def %sh-label-bare 0)          ; outside quotes
(def %sh-label-sq 1)            ; inside '...'
(def %sh-label-dq 2)            ; inside "..."
; As inside "...", but `"` is ordinary text and no backslash escapes it: a
; here-document's body, an arithmetic expression and a prompt read so (POSIX
; 2.7.4, 2.6.4).  `$@` and `$*` are both the parameters joined as `$*` joins
; them, as dash writes them there.
(def %sh-label-heredoc 4)

; A word is read once into a PLAN: the steps its expansion takes, each with the
; label it was read in -- a run of plain text, a quote that opens a field, an
; escape, a parameter, a substitution, an arithmetic expression, a `${...}`, a
; tilde.  The plan is run each time the word is expanded (%sh-plan-run), and
; asks then for everything that can change between runs: a value, a
; substitution's output, HOME.  A word's token keeps its plan (%sh-tok-plan),
; so the body of a loop or a function is read once however often it runs.
;
; ASSIGN? is read into the plan: in an assignment a `~` may follow an `=` or a
; `:`, so a plain run stops at each `~` there.
(def %sh-word-plan
  (fn (_ s n label0 assign?)
    (%sh-plan-from s n assign? 0 label0
      (match ((= label0 %sh-label-bare) ()) (#t (list %sh-step-open))))))

; The steps a plan is made of.  A step is a list headed by what it does.
(def %sh-step-open (list (lit open)))
(def %sh-step-lit (fn (_ text meta?) (list (lit lit) text meta?)))
(def %sh-step-add (fn (_ text meta?) (list (lit add) text meta?)))

; The read from I in LABEL, STEPS the plan so far, latest first.  Every character
; of every word is read here once, so the read steps on the integer doors and
; asks with `match`, reading the character in each clause rather than binding
; it; a clause that needs a binding calls a function that makes it.
(def %sh-plan-from
  (fn (self s n assign? i label steps)
    (match
      ((fx<? i n)
        (match
          ; Inside single quotes: literal until the closing quote.
          ((= label %sh-label-sq)
            (match
              ((= (string-ref s i) #\') (self s n assign? (fx+ i 1) %sh-label-bare steps))
              (#t (%sh-plan-quoted s n assign? i label steps
                    (%sh-plain-run s i n label () ())))))
          ; A quote mark switches region and starts a field.
          ((= (string-ref s i) #\')
            (match
              ((= label %sh-label-bare)
                (self s n assign? (fx+ i 1) %sh-label-sq (pair %sh-step-open steps)))
              (#t (%sh-plan-text s n assign? i label steps))))
          ((= (string-ref s i) #\")
            (match
              ((= label %sh-label-bare)
                (self s n assign? (fx+ i 1) %sh-label-dq (pair %sh-step-open steps)))
              ((= label %sh-label-dq)
                (self s n assign? (fx+ i 1) %sh-label-bare (pair %sh-step-open steps)))
              (#t (%sh-plan-text s n assign? i label steps))))
          ; A backslash takes what it protects and the read resumes past it, so
          ; a `$` it protected stays a `$`.  A trailing backslash protects
          ; nothing and stands for itself; it is claimed here, because the
          ; plain-run scanner cannot consume a backslash and the escape needs a
          ; character to protect.
          ((= (string-ref s i) #\\)
            (match
              ((fx<? (fx+ i 1) n) (%sh-plan-escape s n assign? i label steps))
              (#t (self s n assign? (fx+ i 1) label
                    (pair (%sh-step-lit (substring s i (fx+ i 1)) #t) steps)))))
          ; The older backtick substitution.
          ((= (string-ref s i) #\`)
            (%sh-plan-backtick s n assign? i label steps (%sh-bt-end s (fx+ i 1) n)))
          ((= (string-ref s i) #\$) (%sh-plan-dollar s n assign? i label steps))
          ; A tilde where one may expand; an ordinary character where not.  It
          ; is asked here rather than scanned for beforehand because this is
          ; the only place that knows the `~` is bare.
          ((= (string-ref s i) #\~)
            (match
              ((= label %sh-label-bare)
                (self s n assign? (fx+ i 1) label (pair (list (lit tilde) i) steps)))
              (#t (%sh-plan-text s n assign? i label steps))))
          (#t (%sh-plan-text s n assign? i label steps))))
      (#t (reverse steps)))))

; Single-quoted text from I to where the run R ends, at its closing quote.
(def %sh-plan-quoted
  (fn (_ s n assign? i label steps r)
    (%sh-plan-from s n assign? (%sh-run-end r) label
      (pair (%sh-step-lit (substring s i (%sh-run-end r)) (%sh-run-meta? r)) steps))))

; The backslash at I and the character it protects.
(def %sh-plan-escape
  (fn (_ s n assign? i label steps)
    (%sh-plan-escaped s n assign? i label steps
      (match
        ((%sh-escapable-in? label (string-ref s (fx+ i 1)))
          (substring s (fx+ i 1) (fx+ i 2)))
        (#t (substring s i (fx+ i 2)))))))

(def %sh-plan-escaped
  (fn (_ s n assign? i label steps text)
    (%sh-plan-from s n assign? (fx+ i 2) label
      (pair (%sh-step-lit text (%sh-has-glob-meta? text)) steps))))

; The backtick at I, whose closing one is at E, or a literal one when E is -1.
(def %sh-plan-backtick
  (fn (_ s n assign? i label steps e)
    (match
      ((fx<? e 0)
        (%sh-plan-from s n assign? (fx+ i 1) label
          (pair (%sh-step-add (substring s i (fx+ i 1)) ()) steps)))
      (#t (%sh-plan-from s n assign? (fx+ e 1) label
            (pair (list (lit subst) label (%sh-bt-unescape (substring s (fx+ i 1) e)))
                  steps))))))

; Ordinary text goes in a run at a time: a plain word is one substring rather
; than one per character.  A bare `*` is the glob; the same character inside
; quotes is not, so the run is escaped or not by the label it was read in.
(def %sh-plan-text
  (fn (_ s n assign? i label steps)
    (%sh-plan-text-to s n assign? i label steps
      (%sh-plain-run s i n label () (match (assign? (= label %sh-label-bare)) (#t ()))))))

; A run of nothing would not advance, which would hang rather than answer.
; Every non-plain character is claimed by an earlier clause, so this is
; unreachable and says so if it ever is.
(def %sh-plan-text-to
  (fn (_ s n assign? i label steps r)
    (match
      ((= (%sh-run-end r) i) (error "internal: expansion made no progress"))
      (#t (%sh-plan-from s n assign? (%sh-run-end r) label
            (pair (list (lit run) label (substring s i (%sh-run-end r)) (%sh-run-meta? r))
                  steps))))))

; The word of `${x:-word}` in place is split where it is not quoted, its
; literal text as well as its expansions (see %sh-add-word).
(def %sh-walk-run-add
  (fn (_ a label run meta? split?)
    (match
      ((= label %sh-label-bare)
        (match
          ((eq? split? (lit fields)) (%sh-add-split a run))
          (#t (%sh-acc-add a run meta?))))
      (#t (%sh-acc-add-literal a run meta?)))))

; SPLIT? is off for the two places POSIX does not split: a `case` subject, and
; a redirection target (where more than one field is an ambiguous redirect).
;
; A tok-word starts bare.  A tok-dq starts in label 2 -- its outer quotes were
; already stripped by the reader, so there is no opening quote left to switch
; on, and the field must start open or `cmd ""` passes no argument at all.
;
; A bare word that is one plain run -- `true`, `-lt`, `*.c` -- is its own
; single field, with no accumulator to build and join.  An empty word runs its
; plan too, because an empty bare word is no field at all and an empty quoted
; one is one empty field, which the plan tells apart.  SPLIT? may also be
; `fields`, for the word of `${x:-word}` standing in place: then its unquoted
; literal text is split as an expansion's would be, so even a word that is one
; run runs its plan.  And it may be `pattern`, for a word that is a pattern --
; a `case` pattern, the operand of `${x#pat}`: nothing is split, and a
; backslash an expansion's value holds escapes the character after it (see
; %sh-add-expansion).
(def %sh-expand-str
  (fn (_ s label0 split? assign?)
    (%sh-expand-plan (%sh-word-plan s (string-length s) label0 assign?) s split?
                     assign?)))

; The fields S expands to, by the plan PLAN its text reads to.
(def %sh-expand-plan
  (fn (_ plan s split? assign?)
    (match
      ; An empty bare word is no field at all.
      ((null? plan) ())
      ((eq? (first (first plan)) (lit param))
        (%sh-expand-lone plan s split? assign? plan (null? (rest plan))))
      ((same? (first plan) %sh-step-open)
        (%sh-expand-lone plan s split? assign? (rest plan)
          (%sh-plan-quoted-param? (rest plan))))
      ((%sh-plan-one-run? plan split?)
        (list (sh-field s (first (rest (rest (rest (first plan))))) ())))
      (#t (%sh-plan-run plan s (string-length s) split? assign? %sh-acc-empty)))))

; A word that is one parameter, bare or in double quotes -- `$x` or `"$x"`, the
; commonest words after plain ones -- has its fields made from the value alone
; (%sh-param-fields).  PLAN opens with a parameter or a quote; LONE? says it is
; one parameter, the first of STEPS.  A pattern goes the long way.  The two
; openings are asked first in %sh-expand-plan, with no call, so a word that
; opens with plain text pays two tests for them.
(def %sh-expand-lone
  (fn (_ plan s split? assign? steps lone?)
    (match
      ((eq? split? (lit pattern))
        (%sh-plan-run plan s (string-length s) split? assign? %sh-acc-empty))
      (lone? (%sh-param-fields (first steps) split?))
      (#t (%sh-plan-run plan s (string-length s) split? assign? %sh-acc-empty)))))

; Is STEPS, what follows a word's opening quote, one parameter in double quotes?
(def %sh-plan-quoted-param?
  (fn (_ steps)
    (match
      ((null? steps) ())
      ((not (null? (rest steps))) ())
      ((eq? (first (first steps)) (lit param))
        (= (first (rest (first steps))) %sh-label-dq))
      (#t ()))))

; The fields of the parameter step STEP, its value asked once.  A value holding
; nothing that splitting or pathname expansion acts on is its field as it
; stands; any other goes in as every expansion does (%sh-add-expansion), onto
; the word its step would have found: empty, or opened by the quote.
(def %sh-param-fields
  (fn (_ step split?)
    (%sh-param-value-fields (first (rest step))
      (%sh-var-value-checked (first (rest (rest step)))) split?)))

(def %sh-param-value-fields
  (fn (_ label v split?)
    (match
      ((%sh-has-glob-meta? v) (%sh-param-built label v split?))
      ((= label %sh-label-dq) (list (sh-field v () ())))
      ((%sh-splitting? split?) (%sh-param-split label v split?))
      (#t (list (sh-field v () ()))))))

; An unquoted value to split: none when empty, and the long way when it holds a
; character of IFS.
(def %sh-param-split
  (fn (_ label v split?)
    (match
      ((= (string-length v) 0) ())
      ((%sh-has-ifs-from? v (%sh-ifs) 0 (string-length v))
        (%sh-param-built label v split?))
      (#t (list (sh-field v () ()))))))

(def %sh-param-built
  (fn (_ label v split?)
    (%sh-acc-finish
      (%sh-add-expansion
        (match
          ((= label %sh-label-bare) %sh-acc-empty)
          (#t (%sh-acc-open %sh-acc-empty)))
        label v split?))))

(def %sh-plan-one-run?
  (fn (_ plan split?)
    (match
      ((null? plan) ())
      ((not (null? (rest plan))) ())
      ((eq? split? (lit fields)) ())
      ((eq? (first (first plan)) (lit run)) (= (first (rest (first plan))) %sh-label-bare))
      (#t ()))))

; A plan run against the variables of the moment: each step adds to the word
; being built A, in order, as the read that made it would have.
(def %sh-plan-run
  (fn (self steps s n split? assign? a)
    (match
      ((null? steps) (%sh-acc-finish a))
      (#t (self (rest steps) s n split? assign?
                (%sh-plan-step (first steps) s n split? assign? a))))))

; What the steps a word is most often made of -- a run, a parameter -- come
; first.  A step in a label is (WHAT LABEL ...); the others are (WHAT ...).
(def %sh-plan-step
  (fn (_ step s n split? assign? a)
    (match
      ((eq? (first step) (lit run))
        (%sh-walk-run-add a (first (rest step)) (first (rest (rest step)))
                          (first (rest (rest (rest step)))) split?))
      ((eq? (first step) (lit param))
        (%sh-add-expansion a (first (rest step))
          (%sh-var-value-checked (first (rest (rest step)))) split?))
      ((eq? (first step) (lit lit))
        (%sh-acc-add-literal a (first (rest step)) (first (rest (rest step)))))
      ((eq? (first step) (lit open)) (%sh-acc-open a))
      ((eq? (first step) (lit add))
        (%sh-acc-add a (first (rest step)) (first (rest (rest step)))))
      ((eq? (first step) (lit arith))
        (%sh-add-expansion a (first (rest step))
          (%sh-arith-value (rest (rest step))) split?))
      ((eq? (first step) (lit subst))
        (%sh-add-expansion a (first (rest step))
          (%sh-cmd-subst (first (rest (rest step)))) split?))
      ((eq? (first step) (lit braced))
        (%sh-plan-operated a (first (rest step)) split?
          (%sh-brace-expand (first (rest (rest step))))))
      ((eq? (first step) (lit params))
        (%sh-add-all-params a (first (rest (rest step))) (first (rest step)) split?))
      (#t (%sh-plan-tilde a (%sh-tilde-home s (first (rest step)) n assign?
                              (match (assign? (%sh-first-eq s 0 n)) (#t -1))))))))

; A value operator that fired answers its word to stand here, rather than
; text (see %sh-param-default).
(def %sh-plan-operated
  (fn (_ a label split? r)
    (match
      ((pair? r) (%sh-add-word a label (rest r) split?))
      (#t (%sh-add-expansion a label r split?)))))

; The bare `~`, which HOME, when there is one, stands for.  The result is
; LITERAL: a home directory with a space in it is one field, and one with a `*`
; is not a pattern.
(def %sh-plan-tilde
  (fn (_ a home)
    (match
      ((null? home) (%sh-acc-add a "~" ()))
      (#t (%sh-acc-add-literal a home (%sh-has-glob-meta? home))))))

; A word's token keeps the plan its text reads to, made the first time the
; word is expanded, in a fourth element after its mark -- nil when it has
; none.  ASSIGN? reads into a plan, so it is kept with it, and a token
; expanded the other way is read again for that.
(def %sh-tok-plan
  (fn (_ tok assign?)
    (%sh-tok-kept-plan tok (match (assign? #t) (#t ())) (%sh-tok-kept tok))))

(def %sh-tok-kept
  (fn (_ tok)
    (match
      ((null? (rest (rest tok))) ())
      ((null? (rest (rest (rest tok)))) ())
      (#t (first (rest (rest (rest tok))))))))

(def %sh-tok-kept-plan
  (fn (_ tok flag kept)
    (match
      ((null? kept) (%sh-tok-keep tok flag))
      ((eq? (first kept) flag) (rest kept))
      (#t (%sh-tok-keep tok flag)))))

(def %sh-tok-keep
  (fn (_ tok flag)
    (def plan (%sh-word-plan (%tok-word-val tok) (string-length (%tok-word-val tok))
                             (%sh-tok-label tok) flag))
    (%sh-tok-put tok (pair flag plan))
    plan))

(def %sh-tok-put
  (fn (_ tok kept)
    (match
      ((null? (rest (rest tok))) (set-rest! (rest tok) (list () kept)))
      ((null? (rest (rest (rest tok)))) (set-rest! (rest (rest tok)) (list kept)))
      (#t (set-first! (rest (rest (rest tok))) kept)))))

; Whether C names a one-character parameter: $? $$ $! $- $# $@ $* and $1..$9.
; A single digit only, per POSIX: `$10` is `$1` followed by a literal 0, and
; `${10}` is how the tenth is spelled.
(def %sh-special-param?
  (fn (_ c)
    (match
      ((= c #\?) #t)
      ((= c #\$) #t)
      ((= c #\!) #t)
      ((= c #\-) #t)
      ((= c #\#) #t)
      ((= c #\@) #t)
      ((= c #\*) #t)
      (#t (sh-digit? c)))))

; The `$` at I.  A `$` at the very end is a literal `$`.
(def %sh-plan-dollar
  (fn (_ s n assign? i label steps)
    (match
      ((fx<? (fx+ i 1) n)
        (%sh-plan-dollar-at s n assign? i (fx+ i 1) label steps (string-ref s (fx+ i 1))))
      (#t (%sh-plan-dollar-literal s n assign? i label steps)))))

; The `$` at I, J the index after it and D the character there.
(def %sh-plan-dollar-at
  (fn (_ s n assign? i j label steps d)
    (match
      ; $NAME, the most common, so asked first.
      ((%sh-name-start? d)
        (%sh-plan-param s n assign? j (%sh-name-end s (fx+ j 1) n) label steps))
      ; $( ... ) -- a command substitution, or an arithmetic expansion.
      ((= d #\()
        (%sh-plan-paren s n assign? i j label steps (%sh-cs-end s (fx+ j 1) n 0)))
      ; ${NAME}
      ((= d #\{)
        (%sh-plan-brace s n assign? i j label steps (%sh-brace-end s (fx+ j 1) n 0)))
      ; `$@` and `$*` are the specials that are not one string -- see
      ; %sh-add-all-params.
      ((= d #\@) (%sh-plan-params s n assign? (fx+ j 1) label steps "@"))
      ((= d #\*) (%sh-plan-params s n assign? (fx+ j 1) label steps "*"))
      ((%sh-special-param? d) (%sh-plan-param s n assign? j (fx+ j 1) label steps))
      ; $ followed by anything else is a literal $.
      (#t (%sh-plan-dollar-literal s n assign? i label steps)))))

(def %sh-plan-dollar-literal
  (fn (_ s n assign? i label steps)
    (%sh-plan-from s n assign? (fx+ i 1) label (pair (%sh-step-add "$" ()) steps))))

; The parameter named from J to E.
(def %sh-plan-param
  (fn (_ s n assign? j e label steps)
    (%sh-plan-from s n assign? e label
      (pair (list (lit param) label (substring s j e)) steps))))

(def %sh-plan-params
  (fn (_ s n assign? next label steps which)
    (%sh-plan-from s n assign? next label (pair (list (lit params) label which) steps))))

; The substitution whose `(` is at J and whose `)` is at E, or -1.
(def %sh-plan-paren
  (fn (_ s n assign? i j label steps e)
    (match
      ((fx<? e 0) (%sh-plan-dollar-literal s n assign? i label steps))
      ((%sh-arith-at? s (fx+ j 1) e)
        (%sh-plan-from s n assign? (fx+ e 1) label
          (pair (pair (lit arith) (pair label (%sh-arith-read s (fx+ j 2) (fx+ e -1))))
                steps)))
      (#t (%sh-plan-from s n assign? (fx+ e 1) label
            (pair (list (lit subst) label (substring s (fx+ j 1) e)) steps))))))

; The `${` at J whose `}` is at E, or -1.  `${@}` and `${*}` ask exactly what
; `$@` and `$*` ask, so they are answered in the same place.
(def %sh-plan-brace
  (fn (_ s n assign? i j label steps e)
    (match
      ((fx<? e 0) (%sh-plan-dollar-literal s n assign? i label steps))
      (#t (%sh-plan-braced s n assign? (fx+ e 1) label steps (substring s (fx+ j 1) e))))))

(def %sh-plan-braced
  (fn (_ s n assign? next label steps inner)
    (match
      ((string=? inner "@") (%sh-plan-params s n assign? next label steps inner))
      ((string=? inner "*") (%sh-plan-params s n assign? next label steps inner))
      (#t (%sh-plan-from s n assign? next label
            (pair (list (lit braced) label inner) steps))))))

; --- Pathname expansion -----------------------------------------------------
;
; A field holding an UNESCAPED glob character is matched against the
; filesystem, and becomes the sorted list of what it matched.  A field that
; matches nothing stays as it is -- POSIX's default, and the reason
; `echo *.nosuch` prints the pattern rather than nothing.
;
; The escapes %sh-acc-add-literal put in are what distinguishes `echo *` from
; `echo "*"`; they come off here, whether or not the field globbed.

; Same short-circuit: a field with no backslash is already its own unescaping.
(def %sh-has-backslash?
  (fn (_ text) (%sh-has-char-from? text #\\ 0 (string-length text))))

(def %sh-glob-unescape
  (fn (_ text)
    (match
      ((%sh-has-backslash? text)
        (%sh-unescape-from text 0 0 (string-length text) ()))
      (#t text))))

; TEXT from I with each backslash that has a character after it taken off: the
; text from START up to each one is cut out once, and the character it
; protected starts the next piece.
(def %sh-unescape-from
  (fn (self text i start n pieces)
    (match
      ((fx<? i n)
        (match
          ((= (string-ref text i) #\\)
            (match
              ((fx<? (fx+ i 1) n)
                (self text (fx+ i 2) (fx+ i 1) n
                      (pair (substring text start i) pieces)))
              (#t (self text (fx+ i 1) start n pieces))))
          (#t (self text (fx+ i 1) start n pieces))))
      (#t (ash-join "" (reverse (pair (substring text start n) pieces)))))))

; Does this text hold a glob character the user meant AS one?  Escaped ones do
; not count, which is the whole point of the escaping, and neither does a `[`
; that no `]` closes: POSIX makes that an ordinary character, and %sh-glob-at
; matches it as one.  Both ask %sh-glob-class-end where a bracket expression
; ends, so they cannot disagree about it.
(def %sh-glob-pattern?
  (fn (_ text) (%sh-glob-pattern-from? text 0 (string-length text))))

; Every word that holds a `[` -- the `[` of every test among them -- is asked
; this, so the scan steps on the integer doors.
(def %sh-glob-pattern-from?
  (fn (self text i n)
    (match
      ((fx<? i n)
        (match
          ((= (string-ref text i) #\\) (self text (fx+ i 2) n))
          ((= (string-ref text i) #\*) #t)
          ((= (string-ref text i) #\?) #t)
          ((= (string-ref text i) #\[)
            (match
              ((fx<? (%sh-glob-class-end text (fx+ i 1) n) 0)
                (self text (fx+ i 1) n))
              (#t #t)))
          (#t (self text (fx+ i 1) n))))
      (#t ()))))

; Split on UNESCAPED `/`, each segment cut out of TEXT once with its escapes
; kept.
(def %sh-glob-split
  (fn (_ text) (%sh-glob-split-from text 0 0 (string-length text) ())))

(def %sh-glob-split-from
  (fn (self text i start n acc)
    (match
      ((fx<? i n)
        (match
          ((= (string-ref text i) #\\) (self text (fx+ i 2) start n acc))
          ((= (string-ref text i) #\/)
            (self text (fx+ i 1) (fx+ i 1) n (pair (substring text start i) acc)))
          (#t (self text (fx+ i 1) start n acc))))
      (#t (reverse (pair (substring text start n) acc))))))

; "" means the current directory, and stays invisible in what is built: a
; relative glob answers `bin/sh`, not `./bin/sh`.
(def %sh-path-join
  (fn (_ base name)
    (match
      ((= (string-length base) 0) name)
      ((string=? base "/") (str-append-2 "/" name))
      (#t (str-append-2 base (str-append-2 "/" name))))))

(def %sh-dir-of (fn (_ base) (match ((= (string-length base) 0) ".") (#t base))))

; A leading `.` is matched only by a pattern that starts with one -- the rule
; that keeps `*` from answering dotfiles.
(def %sh-glob-visible?
  (fn (_ pattern name)
    (match
      ((= (string-ref name 0) #\.)
        (match
          ((= (string-length pattern) 0) ())
          (#t (= (string-ref pattern 0) #\.))))
      (#t #t))))

; The names in BASE's directory that SEGMENT matches, sorted.  Only what
; matches is sorted.
(def %sh-glob-entries
  (fn (_ base segment)
    (sh-sort-strings (%sh-glob-keep segment (sh-list-dir (%sh-dir-of base)) ()))))

; A directory can hold tens of thousands of entries, so the walks over them are
; loops onto an accumulator, not a call per entry nested in the last one's
; `pair`, which runs out of C stack.  The names kept come out reversed, for
; the sort to put in order.
(def %sh-glob-keep
  (fn (self segment names acc)
    (match
      ((null? names) acc)
      ((%sh-glob-hit? segment (first names))
        (self segment (rest names) (pair (first names) acc)))
      (#t (self segment (rest names) acc)))))

(def %sh-glob-hit?
  (fn (_ segment name)
    (match
      ((%sh-glob-visible? segment name) (%sh-pattern-match? segment name))
      (#t ()))))

(def %sh-glob-read-each
  (fn (self segment bases acc)
    (match
      ((null? bases) (reverse acc))
      (#t (self segment (rest bases)
                (%sh-map-join-onto (first bases)
                                   (%sh-glob-entries (first bases) segment) acc))))))

(def %sh-glob-join-each
  (fn (self name bases acc)
    (match
      ((null? bases) (reverse acc))
      (#t (self name (rest bases) (pair (%sh-path-join (first bases) name) acc))))))

(def %sh-glob-there-each
  (fn (self name bases acc)
    (match
      ((null? bases) (reverse acc))
      (#t (self name (rest bases)
                (%sh-glob-if-there (%sh-path-join (first bases) name) acc))))))

(def %sh-glob-if-there
  (fn (_ path acc) (match ((null? (sh-path-file-type path)) acc) (#t (pair path acc)))))

(def %sh-map-join-onto
  (fn (self base names acc)
    (match
      ((null? names) acc)
      (#t (self base (rest names) (pair (%sh-path-join base (first names)) acc))))))

(def %sh-prepend-rev
  (fn (self xs acc)
    (if (null? xs) acc (self (rest xs) (pair (first xs) acc)))))

; Each segment against every base reached so far, AHEAD counting the patterns
; among the segments left.  A pattern reads each base's directory.  A literal
; segment with a pattern after it is joined on without being looked for:
; reading the directory it leads to finds out whether it is there, as ash's
; expmeta does.  A literal segment with none after it is kept only if it is
; really there.
(def %sh-glob-walk
  (fn (self segments bases ahead)
    (match
      ((null? segments) bases)
      ((null? bases) bases)
      ; An empty segment is a `//` or a trailing `/`: it moves nothing on.
      ((= (string-length (first segments)) 0) (self (rest segments) bases ahead))
      ((%sh-glob-pattern? (first segments))
        (self (rest segments) (%sh-glob-read-each (first segments) bases ())
              (fx+ ahead -1)))
      ((fx<? 0 ahead)
        (self (rest segments)
              (%sh-glob-join-each (%sh-glob-unescape (first segments)) bases ())
              ahead))
      (#t (self (rest segments)
                (%sh-glob-there-each (%sh-glob-unescape (first segments)) bases ())
                ahead)))))

(def %sh-glob-patterns
  (fn (self segments n)
    (match
      ((null? segments) n)
      ((%sh-glob-pattern? (first segments)) (self (rest segments) (fx+ n 1)))
      (#t (self (rest segments) n)))))

; A TRAILING `/` MEANS DIRECTORIES ONLY, and keeps the slash -- `echo */`
; answers `sub/`, not every entry.  The split leaves an empty last segment for
; it, which the walk skips as it does any empty one; the restriction is applied
; here, where the whole match is in hand.
(def %sh-dirs-only
  (fn (_ hits) (reverse (%sh-dirs-onto hits ()))))

(def %sh-dirs-onto
  (fn (self hits acc)
    (match
      ((null? hits) acc)
      ((eq? (sh-path-file-type (first hits)) (lit dir))
        (self (rest hits) (pair (string-append (first hits) "/") acc)))
      (#t (self (rest hits) acc)))))

(def %sh-trailing-slash?
  (fn (_ segments)
    (match
      ((null? segments) ())
      (#t (= (string-length (last segments)) 0)))))

; The field knows whether it holds a live metacharacter and whether it carries
; escapes, which settles most words with no scan.  A word that does hold one
; is scanned once more before the directory is read, because the walk saw a
; `[` before it could know whether a `]` closes it -- the `]` can arrive in a
; later piece -- and a word that is not a pattern must not reach the directory.
; `set -f` turns pathname expansion off, so every field stands as written --
; its escapes removed, the way a field that is no pattern stands.
(def %sh-glob-field
  (fn (_ f)
    (match
      (%sh-opt-noglob (list (%sh-field-plain f)))
      ((%sh-field-glob? f)
        (match
          ((%sh-glob-pattern? (%sh-field-text f)) (sh-glob-matches f))
          (#t (list (%sh-field-plain f)))))
      (#t (list (%sh-field-plain f))))))

; The names the pattern F matches, or F itself when it matches none.
(def sh-glob-matches
  (fn (_ f)
    (def segments (%sh-glob-split (%sh-field-text f)))
    (def hits
      (match
        ((= (string-ref (%sh-field-text f) 0) #\/)
          (%sh-glob-walk (rest segments) (list "/")
                         (%sh-glob-patterns (rest segments) 0)))
        (#t (%sh-glob-walk segments (list "") (%sh-glob-patterns segments 0)))))
    (def final
      (match ((%sh-trailing-slash? segments) (%sh-dirs-only hits)) (#t hits)))
    ; No match: the pattern stands, with its escapes removed.
    (match ((null? final) (list (%sh-field-plain f))) (#t final))))

; GLOB TEXT THAT DID NOT COME THROUGH THE WALK -- a bare string, held by a
; caller with no field around it.  The two flags have to be derived by
; scanning here, which is precisely the work the walk exists to have done
; already; anything on the expansion path passes a field instead.
(def %sh-glob-text
  (fn (_ text)
    (%sh-glob-field
      (sh-field text (%sh-glob-pattern? text) (%sh-has-backslash? text)))))

; One field is the common case, and its expansion is the answer, with nothing
; to append it to.  More are gathered in a loop onto an accumulator reversed
; once at the end: `$(cat file)` gives a field per word of the file, and a
; call per field nested in the last one's `append` runs out of C stack.
(def %sh-glob-fields
  (fn (_ fields)
    (match
      ((null? fields) ())
      ((null? (rest fields)) (%sh-glob-field (first fields)))
      (#t (reverse (%sh-glob-fields-onto fields ()))))))

(def %sh-glob-fields-onto
  (fn (self fields acc)
    (if (null? fields)
      acc
      (self (rest fields) (%sh-prepend-rev (%sh-glob-field (first fields)) acc)))))

(%sh-collect)
; --- What the callers see ----------------------------------------------------
;
; A tok-sq is one field, always: single quotes suppress everything, splitting
; included, and `''` is an empty argument rather than none.
(def %sh-tok-label
  (fn (_ tok)
    (match ((eq? (first tok) (lit tok-dq)) %sh-label-dq) (#t %sh-label-bare))))

; ASSIGN? says this word is an assignment: a leading NAME=... of the command,
; or an argument to a utility whose arguments are assignments. Two POSIX rules
; turn on it.
;
; Its value is not split and not globbed: `v=$(echo a b)` is one field and
; `g=$(echo "*")` is a star, per "the word shall be expanded ... without field
; splitting or pathname expansion".
;
; Its tilde expands after the `=` (and after any `:` beyond it), which is
; %sh-tilde-pos?.
(def %sh-expand-tok
  (fn (_ tok assign?)
    (match
      ; A word the marking walk found to expand to itself is its own field.
      ((eq? (first tok) (lit tok-lit)) (list (%tok-word-val tok)))
      ; Single quotes suppress everything, globbing included.
      ((eq? (first tok) (lit tok-sq)) (list (%tok-word-val tok)))
      ; Unsplit, so there is one field or none; the escapes still come off,
      ; because nothing here is a pattern.
      (assign?
        (list (%sh-first-plain
                (%sh-expand-plan (%sh-tok-plan tok assign?) (%tok-word-val tok) #f
                                 assign?))))
      (#t (%sh-glob-fields
            (%sh-expand-plan (%sh-tok-plan tok ()) (%tok-word-val tok) #t ()))))))

; The unsplit reading, for a `case` subject and a redirection target.
(def %sh-expand-tok-1
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-lit)) (%tok-word-val tok))
      ((eq? (first tok) (lit tok-sq)) (%tok-word-val tok))
      (#t (%sh-first-plain
            (%sh-expand-plan (%sh-tok-plan tok ()) (%tok-word-val tok) () ()))))))

; The first of the fields FS, or "" when there are none.  Not globbed, but the
; escapes still come off -- a redirection target and a case subject are
; literal strings.
(def %sh-first-plain
  (fn (_ fs) (match ((null? fs) "") (#t (%sh-field-plain (first fs))))))

; A case pattern is expanded like any word -- a parameter, a substitution,
; arithmetic -- but it is a PATTERN afterwards, so the escapes stay on: what
; quoting made literal must stay literal to the matcher, and `case x in "*")`
; is a star to look for rather than a star to match anything with.  Neither
; split nor globbed, being one pattern rather than a list of filenames.
(def %sh-expand-pattern
  (fn (_ tok)
    (match
      ; No glob character and no backslash: its text is the pattern as it is.
      ((eq? (first tok) (lit tok-lit)) (%tok-word-val tok))
      ((eq? (first tok) (lit tok-sq)) (sh-glob-escape-all (%tok-word-val tok)))
      (#t (%sh-first-text
            (%sh-expand-plan (%sh-tok-plan tok ()) (%tok-word-val tok) (lit pattern)
                             ()))))))

(def %sh-first-text
  (fn (_ fs) (match ((null? fs) "") (#t (%sh-field-text (first fs))))))

; Still string-in, string-out, for the sites that hold a value rather than a
; token.  Unsplit by construction.
(def %sh-expand-word
  (fn (_ word)
    (if (not (string? word))
      word
      (do
        (def fs (%sh-expand-str word %sh-label-bare (lit pattern) ()))
        ; The escapes stay on: this feeds pattern operands (`${x#pat}`), which
        ; read them. %sh-field-plain is for the sites that want literal text.
        (if (null? fs) "" (%sh-field-text (first fs)))))))

; --- Redirection ---

; The redirection operator TOK is, or nil.  It is asked of the operator that
; ends each simple command, which is seldom one: every redirection operator
; starts with `<` or `>`, so any other is told by its first character before
; the operators are looked through.
(def %redir-op?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-op)) (%sh-redirect-op (first (rest tok))))
      (#t ()))))

(def %sh-redirect-op
  (fn (_ op)
    (match
      ((= (string-ref op 0) #\>) (%sh-redirect-listed op))
      ((= (string-ref op 0) #\<) (%sh-redirect-listed op))
      (#t ()))))

(def %sh-redirect-listed
  (fn (_ op) (match ((%sh-word-in? op %sh-redirect-ops) op) (#t ()))))

(def %all-digits-from?
  (fn (self s i len)
    (match
      ((= i len) #t)
      ((sh-digit? (string-ref s i)) (self s (fx+ i 1) len))
      (#t ()))))

(def %all-digits?
  (fn (_ s)
    (if (= (string-length s) 0) () (%all-digits-from? s 0 (string-length s)))))

; WORD's value when it is one to fifteen decimal digits and nothing else,
; read in one walk on the integer doors from I with ACC so far; any other
; word, the empty one included, is what OTHER answers for it.
(def %sh-decimal-plain
  (fn (self word i n acc other)
    (match
      ((= i n) (match ((= n 0) (other word)) (#t acc)))
      ((sh-digit? (string-ref word i))
        (self word (fx+ i 1) n (fx+ (fx* acc 10) (fx+ (string-ref word i) -48)) other))
      (#t (other word)))))

; The integer WORD spells as `convert` reads it, nil for a word that spells
; none: one to fifteen decimal digits, the usual word, are read in one walk,
; at a tenth of the conversion's cost or less, and any other word converted.
(def %sh-word-int
  (fn (_ word)
    (match
      ((fx<? 15 (string-length word)) (%sh-word-int-converted word))
      (#t (%sh-decimal-plain word 0 (string-length word) 0 %sh-word-int-converted)))))

(def %sh-word-int-converted (fn (_ word) (convert word ash-int-type)))

; The number S spells, S being digits only -- a descriptor, a here-document's
; index -- read by the arithmetic reader's digit loop rather than `convert`,
; which costs several times as much.  Nil when S is not all digits.
(def %sh-digits-int
  (fn (_ s)
    (if (%all-digits? s) (%sh-ar-digits-value s 0 (string-length s) 10) ())))

; Which descriptor an operator redirects when the script names none.
(def %sh-input-ops (list "<" "<>" "<&" "<<" "<<-"))

(def %default-fd
  (fn (_ op) (match ((%sh-word-in? op %sh-input-ops) 0) (#t 1))))

; --- The redirection record -------------------------------------------------
;
; (sh-redir OP FD TARGET), and its three fields were read back as
; (first (rest (rest redir))) at each of three sites.  Named, so the layout
; lives in one place and a reader does not have to count `rest`s.
;
; FD is an int: %default-fd's, or the digits the script wrote against the
; operator (`2> log`), read once where the redirection is collected.
(def %sh-redir (fn (_ op fd target) (list (lit sh-redir) op fd target)))

; The target of a redirection whose OPERATOR HAS JUST BEEN CONSUMED.  Both
; places that read redirections come through here -- after a simple command's
; words, and after a compound -- so "redirect without target" and the
; unsplit reading of the target are each stated once.
;
; NOT SPLIT.  `> $f` with two fields in $f is an ambiguous redirect in POSIX,
; not two files; taking the unsplit reading keeps the common case right and
; the pathological one harmless.
(def %sh-read-redir-target
  (fn (_ cur rop fd)
    (def redir (%sh-redir-at (first cur) rop fd))
    (%cursor-advance! cur)
    redir))

; The same read from the tokens TS, the target first, for the walk over a
; simple command's tokens, which moves no cursor.
(def %sh-redir-at
  (fn (_ ts rop fd)
    (match
      ((null? ts) (error "parse error: redirect without target"))
      (#t (%sh-redir rop fd (%sh-expand-tok-1 (first ts)))))))

; The redirection whose descriptor number is the tok-io IO, the cursor past it.
; The operator is the next token: the tokenizer ends such a run of digits only
; where one starts.
(def %sh-io-redir
  (fn (_ cur io)
    (let ((rop (if (%cursor-empty? cur) () (%redir-op? (%cursor-peek cur)))))
      (if (null? rop)
        (error "parse error: redirect without operator")
        (do
          (%cursor-advance! cur)
          (%sh-read-redir-target cur rop (%sh-digits-int (%tok-word-val io))))))))
(def %sh-redir-op     (fn (_ r) (first (rest r))))
(def %sh-redir-target (fn (_ r) (first (rest (rest (rest r))))))
(def %sh-redir-fd     (fn (_ r) (first (rest (rest r)))))

; A here-document's body reaches the command down a pipe.
;
; The writer is a forked child, not this process: writing the body here and
; reading it back would deadlock on any body larger than the pipe buffer, since
; nothing is draining the other end yet. The child writes and exits; the parent
; keeps the read end. It is not waited for -- waiting would deadlock from the
; other side -- so the writer is reaped when the shell exits.
(def %sh-setup-heredoc
  (fn (_ index fd)
    (let ((h (%sh-heredoc-at (%sh-digits-int index))))
      (if (null? h)
        ()
        (let ((text (if (%sh-heredoc-expand? h)
                      ; An unquoted delimiter expands the body the way a
                      ; double-quoted string is expanded, `"` aside.
                      (%sh-expand-str-dq (%sh-heredoc-text h))
                      (%sh-heredoc-text h))))
          (let ((p (%sh-pipe-create)))
            (let ((r (first p)) (w (rest p)))
              (let ((pid (sh-fork)))
                (if (= pid 0)
                  (do
                    (sh-close r)
                    (sh-fd-write w text)
                    (sh-close w)
                    (sh-exit 0))
                  (do
                    (sh-close w)
                    (%sh-move-fd r fd)))))))))))

(def %sh-heredoc-at
  (fn (self n)
    (def pick
      (fn (self i hs)
        (if (null? hs) () (if (= i n) (first hs) (self (+ i 1) (rest hs))))))
    (pick 0 %sh-heredocs)))

; The body of an unquoted here-document expands like a double-quoted string --
; parameters and substitutions, but no field splitting and no globbing -- with
; `"` read as ordinary text (%sh-label-heredoc).  An arithmetic expression and a
; prompt expand the same way.
(def %sh-expand-str-dq
  (fn (_ text)
    (do
      (def fs (%sh-expand-str text %sh-label-heredoc () ()))
      (if (null? fs) "" (%sh-field-plain (first fs))))))

; A redirection that cannot be made is reported here, and answers nil.  What
; that does to the command is the caller's to say: a command's own redirection
; only keeps the command from running, while a special builtin's ends the shell.
(def %sh-redir-failed
  (fn (_ verb target)
    (do (%stderr "ash: cannot " verb " " target "\n") ())))

; FROM onto TO, and FROM closed: the descriptor moves.  An open or a pipe
; answers the lowest descriptor free, so FROM can already be TO -- `exec 3<f`
; with 3 free opens f as 3 -- and closing it then would close the file.
(def %sh-move-fd
  (fn (_ from to)
    (match ((= from to) ()) (#t (%sh-fd-onto from to)))))

; FROM duplicated onto TO, and closed.
(def %sh-fd-onto
  (fn (_ from to)
    (sh-dup2 from to)
    (sh-close from)))

; The opened descriptor onto FD, or nil when the file could not be opened: the
; open answers -1 rather than raising.
(def %sh-redir-onto
  (fn (_ fh fd verb target)
    (match
      ((fx<? fh 0) (%sh-redir-failed verb target))
      (#t (%sh-moved-onto fh fd)))))

(def %sh-moved-onto
  (fn (_ fh fd)
    (%sh-move-fd fh fd)
    #t))

; `>&2` and `<&0` name a descriptor the shell already has; `>&-` and `<&-`
; close FD instead, and closing one that is not open is no failure, as in
; both reference shells.  A word that is neither a number nor `-`, and a
; number nothing is open on, are both refusals.
(def %sh-redir-dup
  (fn (_ target fd)
    (match
      ((string=? target "-") (%sh-closed fd))
      (#t (%sh-dup-onto (%sh-digits-int target) fd target)))))

(def %sh-closed
  (fn (_ fd)
    (sh-close fd)
    #t))

(def %sh-dup-onto
  (fn (_ from fd target)
    (match
      ((null? from) (%sh-redir-failed "duplicate" target))
      ((fx<? (sh-dup2 from fd) 0) (%sh-redir-failed "duplicate" target))
      (#t #t))))

; Answers whether the redirection was made.  The target was expanded at
; collection, with its quoting in hand.
(def %sh-setup-redir
  (fn (_ redir)
    (%sh-setup-redir-op (%sh-redir-op redir) (%sh-redir-fd redir)
                        (%sh-redir-target redir))))

; The operators by how often a script writes them.
(def %sh-setup-redir-op
  (fn (_ op fd target)
    (match
      ((string=? op ">")
        (%sh-redir-onto (%sh-open-output target) fd "create" target))
      ((string=? op ">>")
        (%sh-redir-onto (sh-open-append target) fd "create" target))
      ((string=? op "<")
        (%sh-redir-onto (sh-open-read target) fd "open" target))
      ((string=? op ">&") (%sh-redir-dup target fd))
      ((string=? op "<&") (%sh-redir-dup target fd))
      ((string=? op "<<") (%sh-heredoc-made target fd))
      ((string=? op "<<-") (%sh-heredoc-made target fd))
      ((string=? op ">|")
        (%sh-redir-onto (sh-open-write target) fd "create" target))
      ((string=? op "<>")
        (%sh-redir-onto (sh-open-rdwr target) fd "open" target))
      (#t #t))))

(def %sh-heredoc-made
  (fn (_ target fd)
    (%sh-setup-heredoc target fd)
    #t))

; `>`'s file.  Under `set -C` a regular file already there is refused, as dash
; and bash refuse it, while a file that is not there is created only if it is
; still not there when opened, and anything else -- /dev/null, a terminal -- is
; written to as it is.  `>|` opens as `>` does without the option.
(def %sh-open-output
  (fn (_ path)
    (match
      ((null? %sh-opt-noclobber) (sh-open-write path))
      ((null? (sh-path-file-type path)) (sh-open-new path))
      ((eq? (sh-path-file-type path) (lit file)) (- 0 1))
      (#t (sh-open-existing path)))))

; All of them, in order, and nil as soon as one could not be made.
(def %sh-setup-redirs
  (fn (self redirs)
    (match
      ((null? redirs) #t)
      ((%sh-setup-redir (first redirs)) (self (rest redirs)))
      (#t ()))))

; The status a command answers when its redirection could not be made.  dash
; says 2 here and bash 1; POSIX leaves it to the shell.
(def %sh-redir-status 2)

; A command whose redirection could not be made does not run.  For a SPECIAL
; builtin that ends a shell that is not interactive (POSIX 2.8.1), which the
; raise does: the prompt reports nothing more and reads on, a script ends.
(def %sh-redir-refused
  (fn (_ name)
    (if (%sh-special-builtin? name)
      (error (lit %sh-reported))
      %sh-redir-status)))

; A builtin's redirections are applied and then undone. A builtin runs in the
; shell itself, so `echo x > out.txt` must not leave the shell writing to
; out.txt afterwards -- unlike an external, whose redirections are set up in
; the child after the fork. A function call's and a compound's are undone the
; same way, and so is the stdin a pipeline moves: save the descriptor,
; redirect, run, restore.
;
; These nest -- `log() { echo "$*" >&2; }; main >out 2>&1` applies echo's >&2
; while main's are in force -- so each descriptor a redirection changes is
; parked on a descriptor of its own, taken in turn from %sh-fd-park-base up
; and handed back as the redirection is undone, innermost first.  The base
; clears the descriptors a script plausibly names itself, and x.sh's fd 3.  A
; descriptor that was not open is parked as nil, and closed again after.
(def %sh-fd-park-base 30)
(def %sh-fd-park-next %sh-fd-park-base)

; Park each of FDS.  Answers ((fd . parked) ...) latest first, the order they
; are put back in, so an fd named twice gets its first value back last.
(def %sh-park-fds
  (fn (self fds parked)
    (match
      ((null? fds) parked)
      (#t (self (rest fds) (pair (%sh-park-fd (first fds)) parked))))))

; FD parked on the next slot, as (FD . SLOT), or (FD) when FD was not open.
(def %sh-park-fd
  (fn (_ fd)
    (def slot %sh-fd-park-next)
    (set! %sh-fd-park-next (fx+ slot 1))
    (pair fd (match ((fx<? (sh-dup2 fd slot) 0) ()) (#t slot)))))

; Put back what %sh-park-fds or %sh-save-fds parked.
(def %sh-restore-fds
  (fn (self parked)
    (match
      ((null? parked) ())
      (#t (%sh-unpark-then self parked)))))

(def %sh-unpark-then
  (fn (_ restore parked)
    (%sh-unpark (first (first parked)) (rest (first parked)))
    (restore (rest parked))))

(def %sh-unpark
  (fn (_ fd slot)
    (match
      ((null? slot) (sh-close fd))
      (#t (%sh-fd-onto slot fd)))
    (set! %sh-fd-park-next (fx+ %sh-fd-park-next -1))))

(def %sh-redir-fds
  (fn (self redirs)
    (match
      ((null? redirs) ())
      (#t (pair (%sh-redir-fd (first redirs)) (self (rest redirs)))))))

; What REDIRS change, parked.
(def %sh-save-fds
  (fn (_ redirs) (%sh-park-fds (%sh-redir-fds redirs) ())))
; --- Built-in commands ---

; `echo` writes its operands with a space between each and a newline after, and
; reads a backslash in them as XSI has it: \a \b \f \n \r \t \v and \\ are
; those characters, \0 with up to three octal digits after it is the byte they
; make, and \c ends the output where it stands, newline and all.  Any other
; backslash is itself.  A first operand of -n leaves the newline off.  dash and
; bash read the escapes so.  Where the two part -- -n, which bash as sh
; prints; \NNN without its 0; \xHH -- ash reads -n as dash does, and the other
; two as the backslash and text POSIX leaves them.  A NUL byte cannot be held
; in a string here, so \0 making 0 writes nothing (see %sh-byte-string).
(def %sh-echo
  (fn (_ wds)
    (do
      (def suppress (if (null? wds) () (string=? (first wds) "-n")))
      (def r (%sh-echo-words (if suppress (rest wds) wds) () #t))
      (display (ash-join "" (reverse (rest r))))
      (if (if suppress #t (first r)) () (newline))
      0)))

; The operands WS with their escapes read, pushed onto OUT with a space before
; each but the first: answers (STOPPED? . OUT), STOPPED? when a \c ended them.
(def %sh-echo-words
  (fn (self ws out first?)
    (match
      ((null? ws) (pair () out))
      (#t
        (do
          (def r (%sh-echo-escapes (first ws) 0 (string-length (first ws))
                   (if first? out (pair " " out))))
          (if (first r) r (self (rest ws) (rest r) ())))))))

; One operand from I, its escapes read, pushed onto OUT: answers
; (STOPPED? . OUT) as %sh-echo-words does.
(def %sh-echo-escapes
  (fn (self s i n out)
    (match
      ((not (fx<? i n)) (pair () out))
      ((not (= (string-ref s i) #\\))
        (do
          (def j (%sh-backslash-from s i n))
          (self s j n (pair (substring s i j) out))))
      ; A backslash at the end escapes nothing, and is itself.
      ((not (fx<? (fx+ i 1) n)) (pair () (pair "\\" out)))
      ((= (string-ref s (fx+ i 1)) #\c) (pair #t out))
      ((= (string-ref s (fx+ i 1)) #\0)
        (do
          (def e (%sh-octal-end s (fx+ i 2) n (fx+ i 5)))
          (def v (%sh-ar-digits-value s (fx+ i 2) e 8))
          (self s e n (pair (%sh-byte-string (if (fx<? v 256) v (fx+ v -256))) out))))
      (#t
        (do
          (def code (%sh-echo-escape-code (string-ref s (fx+ i 1))))
          (self s (fx+ i 2) n
            (pair (if (null? code) (substring s i (fx+ i 2)) (%sh-byte-string code))
                  out)))))))

; The code a letter after a backslash names, or nil for one that names none.
(def %sh-echo-escape-code
  (fn (_ c)
    (match
      ((= c #\a) 7)
      ((= c #\b) 8)
      ((= c #\f) 12)
      ((= c #\n) 10)
      ((= c #\r) 13)
      ((= c #\t) 9)
      ((= c #\v) 11)
      ((= c #\\) 92)
      (#t ()))))

; The index of the next backslash at or after I, or N.
(def %sh-backslash-from
  (fn (self s i n)
    (match
      ((not (fx<? i n)) n)
      ((= (string-ref s i) #\\) i)
      (#t (self s (fx+ i 1) n)))))

; The end of the run of octal digits from I, stopping by N and by LIMIT.
(def %sh-octal-end
  (fn (self s i n limit)
    (match
      ((not (fx<? i n)) i)
      ((not (fx<? i limit)) i)
      ((fx<? (string-ref s i) #\0) i)
      ((fx<? (string-ref s i) #\8) (self s (fx+ i 1) n limit))
      (#t i))))

; A string of the one byte V, as a byte rather than a character: \0377 is the
; byte 255, where a character 255 would be written as two.  A string ends at
; a NUL byte here, so the byte 0 is the empty string, and echo writes nothing
; for it.
(def %sh-byte-string
  (fn (_ v) (bytes->str (list v))))

; `printf FORMAT [ARGUMENT...]`, as busybox ash has it (coreutils/printf.c,
; libbb/process_escape_sequence.c).  FORMAT is read once, into pieces, and
; gone over until the arguments run out; a pass that takes none is the last.
;
;   %d %i         a signed number      %s   a string
;   %u %o %x %X   an unsigned number   %c   an argument's first byte
;   %b            a string with its backslash escapes read
;   %%            a percent sign
;
; The flags are - + space # and 0; a width and a precision are digits or *,
; which takes the next argument; the size letters l L h z are passed over.  A
; number is decimal, 0 and octal digits, 0x and hex digits, or a quote and a
; character, whose byte it is.  One that is none of these is reported, printed
; as 0, and makes the status 1.  A missing argument is the empty string, and
; an empty number 0, as POSIX has it and dash and bash do; busybox reports it.
;
; A format with a floating-point conversion -- %f %e %E %g %G -- is handed
; whole to the printf on PATH.
;
; A piece is text, or `nul` for the byte 0, which no string here can hold;
; `stop` where a \c ends the output; (bad . TEXT) where TEXT opens with no
; conversion; or (dir FLAGS WIDTH PRECISION CONVERSION), a width or precision
; being a number, nil when not given, or `star`.
(def %sh-printf
  (fn (_ wds)
    (def ops (%sh-printf-operands wds))
    (match
      ((null? ops) (do (%stderr "ash: usage: printf FORMAT [ARGUMENT...]\n") 2))
      (#t (%sh-printf-format (first ops) (rest ops) wds)))))

(def %sh-printf-operands
  (fn (_ wds)
    (match
      ((null? wds) ())
      ((string=? (first wds) "--") (rest wds))
      (#t wds))))

(def %sh-printf-format
  (fn (_ format args wds)
    (def pieces (%sh-printf-pieces format 0 (string-length format) ()))
    (match
      ((%sh-printf-float? pieces) (%sh-run-external "printf" wds ()))
      (#t (%sh-printf-pass pieces pieces args args () 0)))))

(def %sh-printf-float?
  (fn (self pieces)
    (match
      ((null? pieces) ())
      ((not (pair? (first pieces))) (self (rest pieces)))
      ((eq? (first (first pieces)) (lit bad)) ())
      ((sh-str-has-char? "feEgG" (nth 4 (first pieces))) #t)
      (#t (self (rest pieces))))))

; --- printf: the format's pieces

(def %sh-printf-pieces
  (fn (self s i n out)
    (match
      ((not (fx<? i n)) (reverse out))
      ((= (string-ref s i) #\%)
        (do
          (def d (%sh-printf-percent s (fx+ i 1) n))
          (self s (rest d) n (pair (first d) out))))
      ((= (string-ref s i) #\\)
        (match
          ((%sh-printf-stop? s i n) (reverse (pair (lit stop) out)))
          (#t
            (do
              (def e (%sh-printf-escape s (fx+ i 1) n))
              (self s (rest e) n (pair (first e) out))))))
      (#t
        (do
          (def j (%sh-printf-plain-end s i n))
          (self s j n (pair (substring s i j) out)))))))

(def %sh-printf-plain-end
  (fn (self s i n)
    (match
      ((not (fx<? i n)) n)
      ((= (string-ref s i) #\%) i)
      ((= (string-ref s i) #\\) i)
      (#t (self s (fx+ i 1) n)))))

; Whether the backslash at I is that of a \c.
(def %sh-printf-stop?
  (fn (_ s i n)
    (match
      ((fx<? (fx+ i 1) n) (= (string-ref s (fx+ i 1)) #\c))
      (#t ()))))

; The directive whose % stands before I: answers (PIECE . NEXT), NEXT the index
; after it.  A bad one takes the rest of the format, since the output ends there.
(def %sh-printf-percent
  (fn (_ s i n)
    (def f (%sh-printf-run-end "-+ #0" s i n))
    (def w (%sh-printf-count s f n ()))
    (def p (match
             ((%sh-printf-at? s (rest w) n #\.)
               (%sh-printf-count s (fx+ (rest w) 1) n 0))
             (#t (pair () (rest w)))))
    (def c (%sh-printf-run-end "lLhz" s (rest p) n))
    (match
      ((%sh-printf-at? s i n #\%) (pair "%" (fx+ i 1)))
      ((not (fx<? c n)) (%sh-printf-bad s i n))
      ((not (sh-str-has-char? "diouxXfeEgGcsb" (string-ref s c)))
        (%sh-printf-bad s i n))
      (#t (pair (list (lit dir) (substring s i f) (first w) (first p)
                      (string-ref s c))
                (fx+ c 1))))))

(def %sh-printf-bad
  (fn (_ s i n) (pair (pair (lit bad) (substring s (fx+ i -1) n)) n)))

(def %sh-printf-at?
  (fn (_ s i n c) (match ((fx<? i n) (= (string-ref s i) c)) (#t ()))))

; The end of the run from I of characters that CHARS holds.
(def %sh-printf-run-end
  (fn (self chars s i n)
    (match
      ((not (fx<? i n)) n)
      ((sh-str-has-char? chars (string-ref s i)) (self chars s (fx+ i 1) n))
      (#t i))))

; A width or precision at I: (COUNT . NEXT), COUNT being NONE without one.
(def %sh-printf-count
  (fn (_ s i n none)
    (def e (%sh-ar-digits-end s i n))
    (match
      ((%sh-printf-at? s i n #\*) (pair (lit star) (fx+ i 1)))
      ((= e i) (pair none i))
      (#t (pair (%sh-ar-digits-value s i e 10) e)))))

; The escape whose backslash stands before I: (PIECE . NEXT).  The letters are
; echo's and \e; a number is one to three octal digits, or x and one or two hex
; digits.  A backslash before anything else is itself, and what follows it is
; read on.
(def %sh-printf-escape
  (fn (_ s i n)
    (def o (%sh-octal-end s i n (fx+ i 3)))
    (def h (match
             ((%sh-printf-at? s i n #\x) (%sh-hex-end s (fx+ i 1) n (fx+ i 3)))
             (#t i)))
    (def code
      (match
        ((not (fx<? i n)) ())
        ((= (string-ref s i) #\e) 27)
        (#t (%sh-echo-escape-code (string-ref s i)))))
    (match
      ((fx<? i o) (%sh-printf-octal s i o))
      ((fx<? (fx+ i 1) h)
        (pair (%sh-printf-byte (%sh-ar-digits-value s (fx+ i 1) h 16)) h))
      ((null? code) (pair "\\" i))
      (#t (pair (%sh-printf-byte code) (fx+ i 1))))))

; The octal digits from I to E as a byte: a third digit that would take it past
; 255 is not one of the escape's.
(def %sh-printf-octal
  (fn (self s i e)
    (def v (%sh-ar-digits-value s i e 8))
    (match
      ((fx<? v 256) (pair (%sh-printf-byte v) e))
      (#t (self s i (fx+ e -1))))))

(def %sh-printf-byte
  (fn (_ v) (match ((= v 0) (lit nul)) (#t (%sh-byte-string v)))))

; --- printf: the output

; PIECES, what is left of ALL this time round, with ARGS left of the START it
; began with.  OUT is the text so far, latest first.  Answers the status.
(def %sh-printf-pass
  (fn (self all pieces start args out status)
    (match
      ((null? pieces)
        (match
          ((null? args) (%sh-printf-write out status))
          ((same? args start) (%sh-printf-write out status))
          (#t (self all all args args out status))))
      ((eq? (first pieces) (lit stop)) (%sh-printf-write out status))
      ((not (pair? (first pieces)))
        (self all (rest pieces) start args (pair (first pieces) out) status))
      ((eq? (first (first pieces)) (lit bad))
        (do
          (%sh-printf-write out status)
          (%stderr "ash: printf: " (rest (first pieces)) ": invalid format\n")
          1))
      (#t
        (do
          (def d (rest (first pieces)))
          (def w (%sh-printf-given (nth 1 d) args))
          (def p (%sh-printf-given (nth 2 d) (nth 1 w)))
          (def left (nth 1 p))
          (def r (%sh-printf-convert (first d) (first w) (first p) (nth 3 d)
                   (if (null? left) "" (first left)) out))
          (def worst (%sh-printf-worse status (nth 2 w) (nth 2 p) (nth 1 r)))
          (match
            ((nth 2 r) (%sh-printf-write (first r) worst))
            (#t (self all (rest pieces) start (if (null? left) () (rest left))
                      (first r) worst))))))))

(def %sh-printf-worse
  (fn (_ a b c d)
    (match ((= 0 (fx+ (fx+ a b) (fx+ c d))) 0) (#t 1))))

; A width or precision, and the arguments after it: (COUNT ARGS STATUS).
(def %sh-printf-given
  (fn (_ count args)
    (match
      ((not (eq? count (lit star))) (list count args 0))
      ((null? args) (list 0 () 0))
      (#t
        (do
          (def v (%sh-printf-star (first args)))
          (match
            ((null? v)
              (do (%sh-printf-invalid (first args)) (list 0 (rest args) 1)))
            (#t (list v (rest args) 0))))))))

; A * argument's value: a decimal number an int holds, or nil.
(def %sh-printf-star
  (fn (_ text)
    (def v (%sh-test-int text))
    (match
      ((null? v) ())
      ((< 2147483647 v) ())
      ((< v -2147483647) ())
      (#t v))))

(def %sh-printf-invalid
  (fn (_ text) (%stderr "ash: printf: invalid number '" text "'\n")))

; ARG written onto OUT as the directive has it: (OUT STATUS STOPPED?).  A
; negative width is the flag - and its size; a negative precision is none.
(def %sh-printf-convert
  (fn (_ flags width prec c arg out)
    (def wide (if (null? width) 0 width))
    (def left? (if (fx<? wide 0) #t (sh-str-has-char? flags #\-)))
    (def size (if (fx<? wide 0) (- 0 wide) wide))
    (def most (match ((null? prec) ()) ((fx<? prec 0) ()) (#t prec)))
    (match
      ((= c #\s)
        (list (%sh-printf-pad (list (%sh-printf-clip arg most)) size left? out) 0 ()))
      ((= c #\c)
        (list (%sh-printf-pad
                (list (if (= 0 (string-length arg)) (lit nul) (substring arg 0 1)))
                size left? out)
              0 ()))
      ((= c #\b) (%sh-printf-b arg most size left? out))
      (#t (%sh-printf-integer flags size most left? c arg out)))))

(def %sh-printf-clip
  (fn (_ text most)
    (match
      ((null? most) text)
      ((fx<? most (string-length text)) (substring text 0 most))
      (#t text))))

; PIECES onto OUT, with spaces up to SIZE bytes after them or before.
(def %sh-printf-pad
  (fn (_ pieces size left? out)
    (def gap (%sh-printf-fill #\space (fx+ size (- 0 (%sh-printf-bytes pieces 0)))))
    (match
      (left? (pair gap (%sh-printf-onto pieces out)))
      (#t (%sh-printf-onto pieces (pair gap out))))))

(def %sh-printf-onto
  (fn (self pieces out)
    (match ((null? pieces) out) (#t (self (rest pieces) (pair (first pieces) out))))))

(def %sh-printf-bytes
  (fn (self pieces sum)
    (match
      ((null? pieces) sum)
      ((string? (first pieces))
        (self (rest pieces) (fx+ sum (string-length (first pieces)))))
      (#t (self (rest pieces) (fx+ sum 1))))))

; N of the character C, and none when N is not positive.
(def %sh-printf-fill
  (fn (_ c n) (match ((fx<? 0 n) (make-string n c)) (#t ""))))

; --- printf: %b

(def %sh-printf-b
  (fn (_ arg most size left? out)
    (def r (%sh-printf-b-pieces arg 0 (string-length arg) ()))
    (list (%sh-printf-pad (%sh-printf-first (first r) most) size left? out)
          0 (rest r))))

; The pieces ARG stands for and whether a \c ended them: (PIECES . STOPPED?).
; An octal escape here may have a 0 before its three digits.
(def %sh-printf-b-pieces
  (fn (self s i n out)
    (match
      ((not (fx<? i n)) (pair (reverse out) ()))
      ((not (= (string-ref s i) #\\))
        (do
          (def j (%sh-backslash-from s i n))
          (self s j n (pair (substring s i j) out))))
      ((%sh-printf-stop? s i n) (pair (reverse out) #t))
      (#t
        (do
          (def zero? (if (%sh-printf-at? s (fx+ i 1) n #\0)
                       (fx<? (fx+ i 2) (%sh-octal-end s (fx+ i 2) n (fx+ i 3)))
                       ()))
          (def e (%sh-printf-escape s (fx+ i (if zero? 2 1)) n))
          (self s (rest e) n (pair (first e) out)))))))

; The first MOST bytes of PIECES, or all of them when MOST is nil.
(def %sh-printf-first
  (fn (self pieces most)
    (match
      ((null? most) pieces)
      ((null? pieces) ())
      ((not (fx<? 0 most)) ())
      ((string? (first pieces))
        (pair (%sh-printf-clip (first pieces) most)
              (self (rest pieces)
                    (fx+ most (- 0 (string-length (first pieces)))))))
      (#t (pair (first pieces) (self (rest pieces) (fx+ most -1)))))))

; --- printf: the integers
;
; A number here is (NEGATIVE? . DIGITS), DIGITS being its size in hex, least
; digit first and none for 0.  It may take 64 bits, which the shell's own
; integers wrap past or may be too narrow for, so each step is on one digit.

(def %sh-printf-integer
  (fn (_ flags size most left? c arg out)
    (def signed? (sh-str-has-char? "di" c))
    (def read (%sh-printf-ranged (%sh-printf-number arg) signed?))
    (def v (if (null? read) (pair () ()) read))
    (def digits (%sh-printf-digits (rest v) c most))
    (def sign
      (match
        ((first v) "-")
        ((not signed?) "")
        ((sh-str-has-char? flags #\+) "+")
        ((sh-str-has-char? flags #\space) " ")
        (#t "")))
    (def alt
      (if (sh-str-has-char? flags #\#)
        (%sh-printf-alternate c (null? (rest v)) digits)
        ""))
    (def lead (string-append sign alt))
    ; The flag 0 fills between the sign and the digits, and gives way to the
    ; flag - and to a precision.
    (def zeros
      (match
        (left? "")
        ((not (null? most)) "")
        ((sh-str-has-char? flags #\0)
          (%sh-printf-fill #\0
            (fx+ size (- 0 (fx+ (string-length lead) (string-length digits))))))
        (#t "")))
    (if (null? read) (%sh-printf-invalid arg))
    (list (%sh-printf-pad (list lead zeros digits) size left? out)
          (if (null? read) 1 0) ())))

; What the flag # puts before DIGITS: 0x for hex but for 0, and for octal the
; 0 they do not open with.
(def %sh-printf-alternate
  (fn (_ c zero? digits)
    (match
      ((= c #\o)
        (match
          ((= 0 (string-length digits)) "0")
          ((= (string-ref digits 0) #\0) "")
          (#t "0")))
      (zero? "")
      ((= c #\x) "0x")
      ((= c #\X) "0X")
      (#t ""))))

; HEX as the text conversion C has it, of at least MOST digits.  A precision
; of 0 writes 0 as no digits at all.
(def %sh-printf-digits
  (fn (_ hex c most)
    (def text
      (match
        ((null? hex) (if (if (null? most) () (= most 0)) "" "0"))
        ((= c #\x) (%sh-printf-text hex 87 ()))
        ((= c #\X) (%sh-printf-text hex 55 ()))
        (#t (%sh-printf-text
              (%sh-printf-based (reverse hex) 16 (if (= c #\o) 8 10) ()) 87 ()))))
    (if (null? most) text
      (string-append
        (%sh-printf-fill #\0 (fx+ most (- 0 (string-length text)))) text))))

; DIGITS, least first, as text, LETTER being ten less than the code of the
; digit for ten.
(def %sh-printf-text
  (fn (self digits letter out)
    (match
      ((null? digits) (bytes->str out))
      (#t (self (rest digits) letter
                (pair (fx+ (first digits) (if (fx<? (first digits) 10) 48 letter))
                      out))))))

; The digits MOST-FIRST of the base FROM as digits of the base TO, least first,
; onto the number OUT already holds.
(def %sh-printf-based
  (fn (self most-first from to out)
    (match
      ((null? most-first) out)
      (#t (self (rest most-first) from to
                (%sh-printf-times out from to (first most-first)))))))

; DIGITS of the base TO, times N and with CARRY added.
(def %sh-printf-times
  (fn (self digits n to carry)
    (def sum
      (if (null? digits) carry (fx+ (fx* (first digits) n) carry)))
    (def d (% sum to))
    (match
      ((if (null? digits) (= sum 0) ()) ())
      (#t (pair d (self (if (null? digits) () (rest digits)) n to
                        (/ (- sum d) to)))))))

; V as the conversion holds it, in 64 bits, or nil when it does not fit.  An
; unsigned conversion writes a negative number as its two's complement.
(def %sh-printf-ranged
  (fn (_ v signed?)
    (match
      ((null? v) ())
      ((null? (rest v)) (pair () ()))
      ((if (first v) #t signed?)
        (match
          ((not (%sh-printf-signed-fits? (first v) (rest v))) ())
          (signed? v)
          (#t (pair () (%sh-printf-complement (rest v) 16 1)))))
      ((fx<? 16 (length (rest v))) ())
      (#t v))))

; Whether a number of the size HEX is one from -2^63 to 2^63 - 1.
(def %sh-printf-signed-fits?
  (fn (_ negative? hex)
    (def n (length hex))
    (match
      ((fx<? n 16) #t)
      ((fx<? 16 n) ())
      ((fx<? (last hex) 8) #t)
      ((not negative?) ())
      (#t (%sh-printf-2^63? hex)))))

(def %sh-printf-2^63?
  (fn (self hex)
    (match
      ((null? (rest hex)) (= (first hex) 8))
      ((= (first hex) 0) (self (rest hex)))
      (#t ()))))

; The N hex digits of what HEX takes from 2 to the 4N, CARRY starting as 1.
(def %sh-printf-complement
  (fn (self hex n carry)
    (match
      ((= n 0) ())
      (#t
        (do
          (def d (fx+ (- 15 (if (null? hex) 0 (first hex))) carry))
          (pair (if (= d 16) 0 d)
                (self (if (null? hex) () (rest hex)) (fx+ n -1)
                      (if (= d 16) 1 0))))))))

; The number TEXT writes, or nil when it writes none.
(def %sh-printf-number
  (fn (_ text)
    (def n (string-length text))
    (def i (%sh-ar-skip-ws text 0 n))
    (match
      ((= n 0) (pair () ()))
      ((sh-str-has-char? "'\"" (string-ref text 0))
        (pair ()
          (if (= n 1) ()
            (%sh-printf-times () 1 16 (%sh-printf-code (string-ref text 1))))))
      ((not (fx<? i n)) ())
      ((= (string-ref text i) #\-) (%sh-printf-constant text (fx+ i 1) n #t))
      ((= (string-ref text i) #\+) (%sh-printf-constant text (fx+ i 1) n ()))
      (#t (%sh-printf-constant text i n ())))))

; A byte's value, which a string may hand over with either sign.
(def %sh-printf-code (fn (_ c) (if (fx<? c 0) (fx+ c 256) (fx+ c 0))))

; The constant from I to N: hex digits after 0x, octal ones after 0, or decimal
; ones.
(def %sh-printf-constant
  (fn (_ text i n negative?)
    (match
      ((not (fx<? i n)) ())
      ((%sh-ar-hex-prefix? text i n)
        (%sh-printf-read text (fx+ i 2) n 16 negative?))
      ((= (string-ref text i) #\0) (%sh-printf-read text i n 8 negative?))
      (#t (%sh-printf-read text i n 10 negative?)))))

(def %sh-printf-read
  (fn (_ text i n base negative?)
    (match
      ((not (fx<? i n)) ())
      ((fx<? (%sh-printf-base-end text i n base) n) ())
      (#t (pair negative?
            (%sh-printf-based (%sh-printf-values text i n) base 16 ()))))))

; The end of the run from I of digits that BASE has.
(def %sh-printf-base-end
  (fn (self text i n base)
    (match
      ((not (fx<? i n)) n)
      ((not (%sh-hex-digit? (string-ref text i))) i)
      ((fx<? (%sh-digit-value (string-ref text i)) base)
        (self text (fx+ i 1) n base))
      (#t i))))

(def %sh-printf-values
  (fn (self text i n)
    (match
      ((not (fx<? i n)) ())
      (#t (pair (%sh-digit-value (string-ref text i)) (self text (fx+ i 1) n))))))

; --- printf: the write

; OUT, latest first, to standard output; answers STATUS, or 1 when it could
; not be written.
(def %sh-printf-write
  (fn (_ out status) (%sh-printf-write-runs (reverse out) () status)))

; Each NUL goes out as the one that ends the text before it in memory, so the
; text RUN holds, latest first, is written up to it or up to the end.
(def %sh-printf-write-runs
  (fn (self pieces run status)
    (match
      ((null? pieces) (%sh-printf-write-run run 0 status))
      ((string? (first pieces)) (self (rest pieces) (pair (first pieces) run) status))
      (#t (self (rest pieces) () (%sh-printf-write-run run 1 status))))))

(def %sh-printf-write-run
  (fn (_ run nuls status)
    (def text (ash-join "" (reverse run)))
    (def size (fx+ (string-length text) nuls))
    (match
      ((= size 0) status)
      ((fx<? (sh-fd-write-bytes 1 text size) 0) 1)
      (#t status))))

; The working directory as a path rather than as an inode: the route the
; shell took to it, with any symlink on that route left as it was written.
; POSIX folds `.` and `..` in a cd operand by text instead of by following the
; link, so `cd /tmp` then `cd ..` arrives at `/` even where /tmp is a symlink
; to /private/tmp.  getcwd can only answer the resolved path, so the shell
; keeps its own and seeds it from getcwd once.
(def %sh-pwd-logical ())

(def %sh-cwd-logical
  (fn (_)
    (if (null? %sh-pwd-logical)
      (do
        (set! %sh-pwd-logical (let ((d (sh-getcwd))) (if (null? d) "/" d)))
        %sh-pwd-logical)
      %sh-pwd-logical)))

; One component against the components kept so far, which are held reversed.
; A `..` at the root stays at the root.
(def %sh-path-step
  (fn (_ kept part)
    (match
      ((= (string-length part) 0) kept)
      ((string=? part ".") kept)
      ((string=? part "..") (if (null? kept) kept (rest kept)))
      (#t (pair part kept)))))

; Fold `.` and `..` out of an absolute path by text.
(def %sh-path-fold
  (fn (_ path)
    (let ((n (string-length path)))
      (def walk
        (fn (self i start kept)
          (if (> i n)
            kept
            (if (or (= i n) (= (string-ref path i) #\/))
              (self (+ i 1) (+ i 1)
                (%sh-path-step kept (substring path start i)))
              (self (+ i 1) start kept)))))
      (let ((parts (reverse (walk 0 0 ()))))
        (if (null? parts) "/" (string-append "/" (ash-join "/" parts)))))))

; Where an operand points, read against the logical directory rather than the
; resolved one.
(def %sh-cd-target
  (fn (_ dir base)
    (%sh-path-fold
      (if (%sh-str-starts? dir "/")
        dir
        (string-append base (string-append "/" dir))))))

; No operand means HOME.  `-` means OLDPWD, and answers () when there is none
; to return to.
(def %sh-cd-destination
  (fn (_ wds)
    (if (null? wds)
      (let ((home (sh-var-get "HOME"))) (if (null? home) "/" home))
      (let ((operand (first wds)))
        (if (not (string=? operand "-"))
          operand
          (let ((old (sh-var-get "OLDPWD")))
            (if (or (null? old) (= (string-length old) 0)) () old)))))))

; `-L` and `-P`, for cd and pwd, and letters of them run together: whether the
; directory is read physically, the last letter deciding.  `--` ends them, and
; `-` alone is cd's operand for OLDPWD.  Answers (physical? . words left).
(def %sh-lp-options
  (fn (self wds physical?)
    (match
      ((null? wds) (pair physical? wds))
      ((string=? (first wds) "--") (pair physical? (rest wds)))
      ((%sh-lp-word? (first wds))
        (self (rest wds)
              (= (string-ref (first wds) (- (string-length (first wds)) 1)) #\P)))
      (#t (pair physical? wds)))))

(def %sh-lp-word?
  (fn (_ w)
    (let ((n (string-length w)))
      (match
        ((fx<? n 2) ())
        ((= (string-ref w 0) #\-) (%sh-lp-letters? w 1 n))
        (#t ())))))

(def %sh-lp-letters?
  (fn (self w i n)
    (match
      ((not (fx<? i n)) #t)
      ((= (string-ref w i) #\L) (self w (fx+ i 1) n))
      ((= (string-ref w i) #\P) (self w (fx+ i 1) n))
      (#t ()))))

; The directory as getcwd resolves it, every symlink followed.
(def %sh-cwd-physical
  (fn (_) (let ((d (sh-getcwd))) (if (null? d) (%sh-cwd-logical) d))))

; CDPATH, POSIX's step for a cd operand whose first component is not `/`, `.`
; or `..`: each directory CDPATH names is asked in turn whether it holds DIR,
; an empty entry standing for the working directory.  Answers (PATH . NAMED?)
; for the first that does, NAMED? when that entry was not empty, and nil when
; CDPATH is unset or empty, is not asked, or holds no such directory -- the
; operand then stands as written.
(def %sh-cdpath
  (fn (_ dir)
    (let ((cdpath (sh-var-get "CDPATH")))
      (match
        ((null? cdpath) ())
        ((= (string-length cdpath) 0) ())
        ((%sh-str-starts? dir "/") ())
        ((%sh-leading-dot? dir) ())
        (#t (%sh-cdpath-find dir (%sh-split-char cdpath #\:)))))))

; Whether a path's first component is `.` or `..`.
(def %sh-leading-dot?
  (fn (_ dir)
    (match
      ((string=? dir ".") #t)
      ((string=? dir "..") #t)
      ((%sh-str-starts? dir "./") #t)
      (#t (%sh-str-starts? dir "../")))))

(def %sh-cdpath-find
  (fn (self dir entries)
    (if (null? entries)
      ()
      (do
        (def cand (string-append (%sh-dir-of (first entries)) "/" dir))
        (if (eq? (sh-path-file-type cand) (lit dir))
          (pair cand (fx<? 0 (string-length (first entries))))
          (self dir (rest entries)))))))

; `cd -P` goes where the kernel takes the operand, `..` after a symlink
; included, and PWD becomes the resolved path; `cd -L`, the default, folds the
; operand against the logical directory by text.
(def %sh-cd
  (fn (_ args)
    (let ((opts (%sh-lp-options args ())))
      (let ((physical? (first opts)) (wds (rest opts)))
        (let ((dest (%sh-cd-destination wds)))
          (if (null? dest)
            (do (%stderr "ash: cd: OLDPWD not set\n") 1)
            (let ((base (%sh-cwd-logical)) (found (%sh-cdpath dest)))
              (let ((path (if (null? found) dest (first found))))
                (let ((target (if physical? path (%sh-cd-target path base))))
                  (if (= (sh-chdir target) -1)
                    (do
                      (%stderr "ash: cd: " dest ": No such file or directory\n")
                      1)
                    (let ((now (if physical? (%sh-cwd-physical) target)))
                      (%sh-var-set! "OLDPWD" base)
                      (%sh-var-set! "PWD" now)
                      (set! %sh-pwd-logical now)
                      ; `cd -` reports where it arrived, which is how a script
                      ; can use it without keeping its own copy of OLDPWD, and
                      ; so does a cd a named CDPATH entry sent somewhere.
                      (when (if (null? found) (%sh-cd-dash? wds) (rest found))
                        (display now)
                        (newline))
                      0)))))))))))

(def %sh-cd-dash?
  (fn (_ wds) (if (null? wds) () (string=? (first wds) "-"))))

; `export NAME[=VALUE]...`, every operand.  A value is assigned before the name
; is exported, so `export x=1` and `x=1; export x` leave the same variable, and
; a bare NAME with no value yet is marked for the value it gets later.
(def %sh-export
  (fn (self wds)
    (if (null? wds)
      0
      (let ((word (first wds)))
        (let ((eq (%sh-first-eq word 0 (string-length word))))
          (%sh-name-or-refuse! "export"
            (if (fx<? eq 0) word (substring word 0 eq)))
          (if (fx<? eq 0)
            (%sh-var-export! word)
            (do
              (%sh-var-set! (substring word 0 eq)
                            (substring word (fx+ eq 1) (string-length word)))
              (%sh-var-export! (substring word 0 eq))))
          (self (rest wds)))))))

; `export -p`, and `export` with no operand, write every exported name as the
; command that would export it again, sorted by name as dash and bash write
; them: a name the environment holds with its value in single quotes, and a
; name marked for export with no value yet on its own.  An environment entry
; whose name is no shell name is left out, being nothing `export` could take
; back in.
(def %sh-env-names
  (fn (self entries names)
    (if (null? entries)
      names
      (do
        (def entry (first entries))
        (def eq (%sh-first-eq entry 0 (string-length entry)))
        (def name (if (fx<? eq 0) entry (substring entry 0 eq)))
        (self (rest entries) (if (%sh-name? name) (pair name names) names))))))

(def %sh-export-lines
  (fn (self names)
    (unless (null? names)
      (do
        (def v (sh-getenv (first names)))
        (display "export ")
        (display (first names))
        (unless (null? v)
          (display "=")
          (display (%sh-single-quote v)))
        (newline)
        (self (rest names))))))

(def %sh-export-builtin
  (fn (_ wds)
    (if (if (null? wds) #t (string=? (first wds) "-p"))
      (do
        (%sh-export-lines
          (sh-sort-strings
            (append (%sh-env-names (sh-environ) ()) %sh-export-marks)))
        0)
      (%sh-export wds))))

; `local NAME[=VALUE]...` -- handled the way `export` is, saving each name into the
; call's frame before it assigns.  A name given no value starts UNSET, which
; is bash and ksh; dash leaves the outer value showing through it, and that is
; the one thing the two disagree about.
;
; Outside a function there is no frame to record in, and nothing would ever
; put the value back, so it is refused.
; `local` is not a special builtin, so a word that is not a name is reported
; and answered with 1, and the words after it are still taken.
(def %sh-local-names
  (fn (self wds)
    (if (null? wds)
      0
      (let ((word (first wds)))
        (let ((eq (%sh-first-eq word 0 (string-length word))))
          (let ((name (if (fx<? eq 0) word (substring word 0 eq))))
            (if (%sh-name? name)
              (do
                (%sh-local-save! name)
                (if (fx<? eq 0)
                  (%sh-var-unset! name)
                  (%sh-var-set! name
                                (substring word (fx+ eq 1) (string-length word))))
                (self (rest wds)))
              (do
                (%sh-bad-name "local" name)
                (self (rest wds))
                1))))))))

(def %sh-local
  (fn (_ wds)
    (if (= %sh-fn-depth 0)
      (do (%stderr "ash: local: not in a function\n") 1)
      (%sh-local-names wds))))

; `readonly NAME[=VALUE]...` marks names that may not be assigned or unset
; again, assigning first where a value is given -- the same way `export` does.
; `readonly` and `readonly -p` write the marked names instead, each as the
; command that would mark it again.
(def %sh-readonly-mark!
  (fn (_ name)
    (unless (%sh-readonly? name)
      (set! %sh-readonly-names (pair name %sh-readonly-names)))))

(def %sh-readonly-names-each
  (fn (self wds)
    (if (null? wds)
      0
      (let ((word (first wds)))
        (let ((eq (%sh-first-eq word 0 (string-length word))))
          (%sh-name-or-refuse! "readonly"
            (if (fx<? eq 0) word (substring word 0 eq)))
          (if (fx<? eq 0)
            (%sh-readonly-mark! word)
            (do
              (%sh-var-set! (substring word 0 eq)
                            (substring word (fx+ eq 1) (string-length word)))
              (%sh-readonly-mark! (substring word 0 eq))))
          (self (rest wds)))))))

(def %sh-readonly-list
  (fn (self names)
    (unless (null? names)
      (let ((v (sh-var-get (first names))))
        (display "readonly ")
        (display (first names))
        (unless (null? v)
          (display "=")
          (display (%sh-single-quote v)))
        (newline))
      (self (rest names)))))

(def %sh-readonly-builtin
  (fn (_ wds)
    (if (or (null? wds) (string=? (first wds) "-p"))
      (do (%sh-readonly-list (reverse %sh-readonly-names)) 0)
      (%sh-readonly-names-each wds))))

; A shell's truth is INVERTED: 0 is true.  %sh-bool turns a predicate's answer
; into that, once, instead of every arm spelling `(if p 0 1)`.
(def %sh-bool (fn (_ p) (match (p 0) (#t 1))))

(%sh-collect)
; --- test / [ -------------------------------------------------------------
;
; test knows -n, -z, =, != (string), the file predicates, and the numeric
; comparisons, joined by `!`, `-a`, `-o` and parentheses; an unknown operator
; is a usage error, not a silent false.

; Flat, via match: a nested if-ladder here once came out a closing paren short,
; which binds the defs that follow inside this function rather than at the top
; level and fails only later at the first command. A flat match cannot do that.
; The operator tables. A test operator is a name and a predicate; the shell's
; inverted truth (0 is true) is applied once, by the caller.
; One of the three bits above the permissions: setuid 0o4000, setgid 0o2000,
; sticky 0o1000.  A path that is not there has none, its mode reading 0.
(def %sh-mode-bit?
  (fn (_ path bit) (not (= 0 (& (sh-path-mode path) bit)))))

; `-L` and `-h` ask about the path itself, so they look without following a
; link; every other test follows it, as `-e` on a dangling link answers false.
; `-r`, `-w` and `-x` ask about the process as well as the file: the mode
; read against our own ids, as busybox's test does (sh-path-permits?).
(def %sh-file-ops
  (list (pair "-e" (fn (_ file-type path) (not (null? file-type))))
        (pair "-f" (fn (_ file-type path) (eq? file-type (lit file))))
        (pair "-d" (fn (_ file-type path) (eq? file-type (lit dir))))
        (pair "-s" (fn (_ file-type path)
                     (and (not (null? file-type)) (> (sh-path-size path) 0))))
        (pair "-L" (fn (_ file-type path) (eq? (sh-lpath-file-type path) (lit link))))
        (pair "-h" (fn (_ file-type path) (eq? (sh-lpath-file-type path) (lit link))))
        (pair "-p" (fn (_ file-type path) (eq? file-type (lit fifo))))
        (pair "-S" (fn (_ file-type path) (eq? file-type (lit socket))))
        (pair "-b" (fn (_ file-type path) (eq? file-type (lit block))))
        (pair "-c" (fn (_ file-type path) (eq? file-type (lit char))))
        (pair "-u" (fn (_ kind path) (%sh-mode-bit? path 2048)))
        (pair "-g" (fn (_ kind path) (%sh-mode-bit? path 1024)))
        (pair "-k" (fn (_ kind path) (%sh-mode-bit? path 512)))
        (pair "-r" (fn (_ kind path) (sh-path-permits? path 4)))
        (pair "-w" (fn (_ kind path) (sh-path-permits? path 2)))
        (pair "-x" (fn (_ kind path) (sh-path-permits? path 1)))))

; `-t FD`: whether the descriptor is a terminal.  A word that is not a number
; names no descriptor, and is none.
(def %sh-tty?
  (fn (_ word)
    (let ((fd (%sh-word-int word)))
      (if (null? fd) () (Sys isatty fd)))))

; Whether A was modified after B.  A path that is not there is older than any
; that is, so `new -nt missing` is true: POSIX's reading, and bash's, where
; dash answers false when either is missing.
(def %sh-newer?
  (fn (_ a b)
    (let ((ta (sh-path-mtime a)) (tb (sh-path-mtime b)))
      (match
        ((null? ta) ())
        ((null? tb) #t)
        (#t (fx<? tb ta))))))

; Answers nil -- NOT 1 -- when the operator is not a file test, so the caller
; can tell "not a file operator" from "the test was false".
(def %sh-test-file
  (fn (_ op path)
    (def p (%sh-table-get op %sh-file-ops))
    (match
      ((null? p) ())
      (#t (%sh-bool (p (sh-path-file-type path) path))))))

; The operands are what %sh-test-int read, integers and never nil, since
; %sh-test-num refuses a nil first -- a bignum among them, which the integer
; door hands to its own comparison -- so they compare on the door.
(def %sh-num-ops
  (list (pair "-eq" (fn (_ a b) (= a b)))
        (pair "-ne" (fn (_ a b) (match ((= a b) ()) (#t #t))))
        (pair "-lt" (fn (_ a b) (fx<? a b)))
        (pair "-le" (fn (_ a b) (match ((fx<? b a) ()) (#t #t))))
        (pair "-gt" (fn (_ a b) (fx<? b a)))
        (pair "-ge" (fn (_ a b) (match ((fx<? a b) ()) (#t #t))))))

; A numeric operator's answer, nil when OP is not one, or 2 when an operand
; is no integer.
(def %sh-test-num
  (fn (_ l op r)
    (def p (%sh-table-get op %sh-num-ops))
    (match
      ((null? p) ())
      (#t (%sh-test-num-with p l r)))))

(def %sh-test-num-with
  (fn (_ p l r)
    (def a (%sh-test-int l))
    (def b (%sh-test-int r))
    (match
      ((null? a) (%sh-test-usage l "integer expression expected"))
      ((null? b) (%sh-test-usage r "integer expression expected"))
      (#t (%sh-bool (p a b))))))

; An integer operand: decimal digits with a sign in front and blanks around
; them allowed, so `010` is ten and `0x10` is no integer.  Answers the value,
; or nil for anything else.
(def %sh-test-int
  (fn (_ word)
    (match
      ((fx<? 15 (string-length word)) (%sh-test-int-padded word))
      (#t (%sh-decimal-plain word 0 (string-length word) 0 %sh-test-int-padded)))))

(def %sh-test-int-padded
  (fn (_ word)
    (def n (%sh-ar-ws-before word (string-length word)))
    (def i (%sh-ar-skip-ws word 0 n))
    (match
      ((fx<? i n) (%sh-test-signed word i n))
      (#t ()))))

(def %sh-test-signed
  (fn (_ word i n)
    (match
      ((= (string-ref word i) #\-) (%sh-test-digits word (fx+ i 1) n #t))
      ((= (string-ref word i) #\+) (%sh-test-digits word (fx+ i 1) n ()))
      (#t (%sh-test-digits word i n ())))))

(def %sh-test-digits
  (fn (_ word i n negative?)
    (match
      ((fx<? i n)
        (match
          ((%all-digits-from? word i n)
            (%sh-test-sign (%sh-ar-digits-value word i n 10) negative?))
          (#t ())))
      (#t ()))))

(def %sh-test-sign
  (fn (_ v negative?) (match (negative? (- 0 v)) (#t v))))

(def %sh-test-1
  (fn (_ word) (%sh-bool (fx<? 0 (string-length word)))))

(def %sh-test-2
  (fn (_ op val)
    (match
      ((string=? op "-n") (%sh-bool (fx<? 0 (string-length val))))
      ((string=? op "-z") (%sh-bool (= (string-length val) 0)))
      ((string=? op "-t") (%sh-bool (%sh-tty? val)))
      ((string=? op "!")  (%sh-test-not (%sh-test-1 val)))
      (#t (%sh-test-unary-file op val)))))

; An unknown unary operator is a usage error (2), not a false -- `test -q x`
; should complain, not quietly fail.
(def %sh-test-unary-file
  (fn (_ op val)
    (def r (%sh-test-file op val))
    (match
      ((null? r) (%sh-test-unary-expected op))
      (#t r))))

(def %sh-test-unary-expected
  (fn (_ op)
    (%stderr "ash: test: " op ": unary operator expected\n")
    2))

; A binary primary's answer, or nil when OP is not one.  The numeric
; operators, the ones scripts write most, and the file dates all start with
; `-`, so that character sends OP to them before any string is compared.
(def %sh-test-binary
  (fn (_ left op right)
    (match
      ((= (string-length op) 0) ())
      ((= (string-ref op 0) #\-) (%sh-test-dash-binary left op right))
      ((string=? op "=")  (%sh-bool (string=? left right)))
      ((string=? op "!=") (%sh-bool (match ((string=? left right) ()) (#t #t))))
      ; By byte, the C locale's collation.
      ((string=? op "<")  (%sh-bool (Str8 <? left right)))
      ((string=? op ">")  (%sh-bool (Str8 <? right left)))
      (#t ()))))

(def %sh-test-dash-binary
  (fn (_ left op right)
    (match
      ((string=? op "-nt") (%sh-bool (%sh-newer? left right)))
      ((string=? op "-ot") (%sh-bool (%sh-newer? right left)))
      (#t (%sh-test-num left op right)))))

(def %sh-test-unary?
  (fn (_ word)
    (match
      ((string=? word "-n") #t)
      ((string=? word "-z") #t)
      ((string=? word "-t") #t)
      (#t (not (null? (%sh-table-get word %sh-file-ops)))))))

; Statuses combine as the truths they stand for, and a usage error, 2, stands.
(def %sh-test-not
  (fn (_ s) (match ((= s 0) 1) ((= s 1) 0) (#t s))))

(def %sh-test-both
  (fn (_ a b) (match ((= a 2) a) ((= b 2) b) ((= a 0) b) (#t 1))))

(def %sh-test-either
  (fn (_ a b) (match ((= a 2) a) ((= b 2) b) ((= a 0) 0) (#t b))))

; A usage error is reported where it is found, and answers 2.
(def %sh-test-usage
  (fn (_ word what) (do (%stderr "ash: test: " word ": " what "\n") 2)))

; POSIX reads up to four words by how many there are.  Three: a binary primary
; in the middle first, `-a` and `-o` among them, so `! = x` compares two
; strings; then `!` before two words; then one word in parentheses.
(def %sh-test-three
  (fn (_ a b c)
    (def r (%sh-test-binary a b c))
    (match
      ((null? r) (%sh-test-three-else a b c))
      (#t r))))

(def %sh-test-three-else
  (fn (_ a b c)
    (match
      ((string=? b "-a") (%sh-test-both (%sh-test-1 a) (%sh-test-1 c)))
      ((string=? b "-o") (%sh-test-either (%sh-test-1 a) (%sh-test-1 c)))
      ((string=? a "!") (%sh-test-not (%sh-test-2 b c)))
      ((%sh-test-parens? a c) (%sh-test-1 b))
      (#t (%sh-test-expr (list a b c))))))

; Whether A and C are a group's `(` and `)`.
(def %sh-test-parens?
  (fn (_ a c) (match ((string=? a "(") (string=? c ")")) (#t ()))))

; Four: `!` before three words, then two words in parentheses.
(def %sh-test-four
  (fn (_ wds)
    (def more (rest wds))
    (match
      ((string=? (first wds) "!")
        (%sh-test-not
          (%sh-test-three (first more) (first (rest more))
                          (first (rest (rest more))))))
      ((%sh-test-parens? (first wds) (last wds))
        (%sh-test-2 (first more) (first (rest more))))
      (#t (%sh-test-expr wds)))))

; Past what the count settles, the words are an expression, read by recursive
; descent as dash and bash read it: `!` binds tighter than `-a`, and `-a` than
; `-o`, and parentheses group.  Each step answers (status . words left), a
; status of 2 being a usage error already reported.
(def %sh-test-expr
  (fn (_ wds)
    (let ((r (%sh-test-or wds)))
      (match
        ((= (first r) 2) 2)
        ((null? (rest r)) (first r))
        (#t (%sh-test-usage (first (rest r)) "unexpected operator"))))))

; Whether the words left after the step that answered R begin with WORD.
(def %sh-test-next?
  (fn (_ r word)
    (match
      ((= (first r) 2) ())
      ((null? (rest r)) ())
      (#t (string=? (first (rest r)) word)))))

(def %sh-test-or
  (fn (self wds)
    (let ((l (%sh-test-and wds)))
      (if (%sh-test-next? l "-o")
        (let ((r (self (rest (rest l)))))
          (pair (%sh-test-either (first l) (first r)) (rest r)))
        l))))

(def %sh-test-and
  (fn (self wds)
    (let ((l (%sh-test-negation wds)))
      (if (%sh-test-next? l "-a")
        (let ((r (self (rest (rest l)))))
          (pair (%sh-test-both (first l) (first r)) (rest r)))
        l))))

; `!` with more after it negates what follows; alone, it is a word.
(def %sh-test-negation
  (fn (self wds)
    (match
      ((null? wds) (%sh-test-primary wds))
      ((null? (rest wds)) (%sh-test-primary wds))
      ((string=? (first wds) "!")
        (let ((r (self (rest wds))))
          (pair (%sh-test-not (first r)) (rest r))))
      (#t (%sh-test-primary wds)))))

(def %sh-test-primary
  (fn (_ wds)
    (match
      ((null? wds) (pair (%sh-test-usage "test" "argument expected") ()))
      ((string=? (first wds) "(") (%sh-test-group (rest wds)))
      (#t (%sh-test-operand wds)))))

(def %sh-test-group
  (fn (_ wds)
    (let ((r (%sh-test-or wds)))
      (match
        ((= (first r) 2) r)
        ((%sh-test-next? r ")") (pair (first r) (rest (rest r))))
        (#t (pair (%sh-test-usage "(" "closing paren expected") ()))))))

; A binary primary, a unary one, or a word, which is true when it is not
; empty.  An operator second decides before one first, as with three words.
(def %sh-test-operand
  (fn (_ wds)
    (let ((b (%sh-test-binary-of wds)))
      (match
        ((not (null? b)) (pair b (rest (rest (rest wds)))))
        ((null? (rest wds)) (pair (%sh-test-1 (first wds)) ()))
        ((%sh-test-unary? (first wds))
          (pair (%sh-test-2 (first wds) (first (rest wds))) (rest (rest wds))))
        (#t (pair (%sh-test-1 (first wds)) (rest wds)))))))

; The binary primary the first three words make, or nil.
(def %sh-test-binary-of
  (fn (_ wds)
    (match
      ((null? (rest wds)) ())
      ((null? (rest (rest wds))) ())
      (#t (%sh-test-binary (first wds) (first (rest wds))
                           (first (rest (rest wds))))))))

; By how many words there are, told from the list's structure rather than counted.
(def %sh-test
  (fn (_ wds)
    (match
      ((null? wds) 1)
      ((null? (rest wds)) (%sh-test-1 (first wds)))
      ((null? (rest (rest wds))) (%sh-test-2 (first wds) (first (rest wds))))
      ((null? (rest (rest (rest wds))))
        (%sh-test-three (first wds) (first (rest wds))
                        (first (rest (rest wds)))))
      ((null? (rest (rest (rest (rest wds))))) (%sh-test-four wds))
      (#t (%sh-test-expr wds)))))

; --- pwd / unset / read / . -----------------------------------------------

; The logical directory, not getcwd's resolved one, and not $PWD either: a
; plain assignment to PWD leaves the shell's own idea of where it is alone.
; `pwd -P` answers getcwd's.
(def %sh-pwd
  (fn (_ wds)
    (display (if (first (%sh-lp-options wds ()))
               (%sh-cwd-physical)
               (%sh-cwd-logical)))
    (newline)
    0))

; `unset [-v] NAME...` unsets variables, and `unset -f NAME...` functions --
; every definition of one, since a redefinition shadows rather than replaces.
; A special builtin, so a word that is not a name ends a script, and so does
; an option it does not know, being no name either.
(def %sh-unset-each
  (fn (self wds fn?)
    (if (null? wds)
      0
      (do
        (%sh-name-or-refuse! "unset" (first wds))
        (if fn?
          (set! %sh-functions (%sh-table-without-all (first wds) %sh-functions))
          (%sh-var-unset! (first wds)))
        (self (rest wds) fn?)))))

(def %sh-unset
  (fn (_ wds)
    (match
      ((null? wds) 0)
      ((string=? (first wds) "-f") (%sh-unset-each (rest wds) #t))
      ((string=? (first wds) "-v") (%sh-unset-each (rest wds) ()))
      (#t (%sh-unset-each wds ())))))

; `read [-r] [-d DELIM] VAR...` -- one line from stdin, split on IFS across the
; names, with the LAST name taking everything that is left, separators and
; all.  A bare `read` with no names still consumes the line.  -d ends the line
; at DELIM's first byte rather than at a newline, and `-d ''` at a NUL byte
; (POSIX 2024), so a newline is data, as BusyBox ash reads -d.
;
; Without -r a backslash quotes the character after it: the backslash goes
; away, the character keeps no special meaning, and a backslash at the end of
; a line joins the next one.  With -d a backslash before the delimiter keeps
; the delimiter as data, and one before a newline still joins the lines --
; POSIX leaves open which of the two is the continuation, and this is
; BusyBox's.
; With -r a backslash is an ordinary character, which is what reading
; arbitrary data needs.
;
; The status is non-zero at end of input, including when a final line arrives
; without a terminator -- the line is still assigned, but `while read line`
; stops rather than seeing it twice.
; The options and then the names: (RAW? DELIM . NAMES), DELIM a byte.  Or what
; was wrong: (bad . LETTER) for a letter read does not take, and (missing . d)
; for a -d with nothing after it.  The letters cluster as a utility's do, so
; `-rd :` is `-r -d :`, and -d takes the rest of its word when there is some,
; `-d:`; `--` ends them.
(def %sh-read-options
  (fn (self wds raw? delim)
    (if (null? wds)
      (pair raw? (pair delim ()))
      (let ((w (first wds)))
        (match
          ((string=? w "--") (pair raw? (pair delim (rest wds))))
          ((and (%sh-str-starts? w "-") (> (string-length w) 1))
            (%sh-read-letters self w 1 (rest wds) raw? delim))
          (#t (pair raw? (pair delim wds))))))))

(def %sh-read-letters
  (fn (self options w i wds raw? delim)
    (match
      ((not (fx<? i (string-length w))) (options wds raw? delim))
      ((= (string-ref w i) #\r) (self options w (fx+ i 1) wds #t delim))
      ((not (= (string-ref w i) #\d)) (pair (lit bad) (substring w i (fx+ i 1))))
      ((fx<? (fx+ i 1) (string-length w))
        (options wds raw?
                 (%sh-read-delim (substring w (fx+ i 1) (string-length w)))))
      ((null? wds) (pair (lit missing) "d"))
      (#t (options (rest wds) raw? (%sh-read-delim (first wds)))))))

; The byte a line ends at for `-d S`: S's first, or NUL for the empty string.
; POSIX asks for one byte and leaves a longer S open; BusyBox takes the first.
(def %sh-read-delim
  (fn (_ s) (if (= (string-length s) 0) 0 (char->integer (string-ref s 0)))))

; A line, to DELIM, joined with the ones after it while it ends in a quoting
; backslash.  At a newline the backslash and the newline both go; at any other
; delimiter the backslash goes and the delimiter stays in the line as data, and
; a backslash-newline pair inside the line goes as a continuation.
(def %sh-read-logical-line
  (fn (self raw? delim)
    (let ((line (sh-read-line-fd 0 delim)))
      (match
        ((null? line) line)
        (raw? line)
        ((not (%sh-read-continues? line)) (if (= delim 10) line (%sh-read-unfold line)))
        (#t
          (do
            (def head (substring line 0 (- (string-length line) 1)))
            (def kept
              (if (= delim 10)
                head
                (string-append (%sh-read-unfold head) (%sh-byte-string delim))))
            (def tail (self raw? delim))
            (if (null? tail) kept (string-append kept tail))))))))

; LINE without each backslash-newline pair whose backslash is not itself
; quoted.
(def %sh-read-unfold
  (fn (_ line)
    (if (%sh-has-pair? line 0 (string-length line) #\\ #\newline)
      (%sh-read-unfold-from line 0 (string-length line) 0 ())
      line)))

(def %sh-read-unfold-from
  (fn (self line i n from out)
    (match
      ((not (fx<? i n)) (ash-join "" (reverse (pair (substring line from n) out))))
      ((not (= (string-ref line i) #\\)) (self line (fx+ i 1) n from out))
      ((not (fx<? (fx+ i 1) n)) (self line n n from out))
      ((= (string-ref line (fx+ i 1)) #\newline)
        (self line (fx+ i 2) n (fx+ i 2) (pair (substring line from i) out)))
      (#t (self line (fx+ i 2) n from out)))))

; A trailing backslash continues the line only when it is not itself quoted,
; so an even number of them at the end is data.
(def %sh-read-continues?
  (fn (_ line)
    (let ((n (string-length line)))
      (def count
        (fn (self i run)
          (if (or (< i 0) (not (= (string-ref line i) #\\)))
            run
            (self (- i 1) (+ run 1)))))
      (and (> n 0) (not (= 0 (% (count (- n 1) 0) 2)))))))

; One field from I, stopping at the first delimiter that a backslash has not
; quoted.  Answers (pair field next-index).
(def %sh-read-field
  (fn (_ line i n ifs raw?)
    (def walk
      (fn (self j pieces)
        (if (>= j n)
          (pair (ash-join "" (reverse pieces)) j)
          (let ((c (string-ref line j)))
            (match
              ((and (not raw?) (= c #\\) (< (+ j 1) n))
                (self (+ j 2) (pair (substring line (+ j 1) (+ j 2)) pieces)))
              ((%sh-in-ifs? c ifs) (pair (ash-join "" (reverse pieces)) j))
              (#t (self (+ j 1) (pair (substring line j (+ j 1)) pieces))))))))
    (walk i ())))

; The rest of the line, backslashes resolved.  Trailing IFS whitespace the
; line ended with is dropped; whitespace a backslash quoted is kept, so each
; piece carries whether it was quoted.
(def %sh-read-rest
  (fn (_ line i n ifs raw?)
    (def walk
      (fn (self j kept)
        (if (>= j n)
          kept
          (let ((c (string-ref line j)))
            (if (and (not raw?) (= c #\\) (< (+ j 1) n))
              (self (+ j 2)
                (pair (pair (substring line (+ j 1) (+ j 2)) #t) kept))
              (self (+ j 1) (pair (pair (substring line j (+ j 1)) ()) kept)))))))
    (%sh-read-text (%sh-read-trim (walk i ()) ifs))))

; KEPT is reversed, so what the line ended with is at its head.
(def %sh-read-trim
  (fn (self kept ifs)
    (if (null? kept)
      kept
      (let ((head (first kept)))
        (let ((c (string-ref (first head) 0)))
          (if (and (null? (rest head)) (%sh-in-ifs? c ifs) (%sh-ws-char? c))
            (self (rest kept) ifs)
            kept))))))

(def %sh-read-text
  (fn (self kept)
    (def texts
      (fn (self rows out)
        (if (null? rows) out (self (rest rows) (pair (first (first rows)) out)))))
    (ash-join "" (texts kept ()))))

(def %sh-read-assign
  (fn (self names line i n ifs raw?)
    (%sh-name-or-refuse! "read" (first names))
    (let ((start (%sh-ifs-ws-end line i n ifs)))
      (if (null? (rest names))
        (do (%sh-var-set! (first names) (%sh-read-rest line start n ifs raw?)) 0)
        (let ((got (%sh-read-field line start n ifs raw?)))
          (%sh-var-set! (first names) (first got))
          (self (rest names) line (%sh-read-past line (rest got) n ifs) n
                ifs raw?))))))

; Step over the delimiter between two fields: any IFS whitespace, and at most
; one delimiter that is not whitespace.
(def %sh-read-past
  (fn (_ line i n ifs)
    (let ((after (%sh-ifs-ws-end line i n ifs)))
      (if (and (< after n) (%sh-in-ifs? (string-ref line after) ifs))
        (%sh-ifs-ws-end line (+ after 1) n ifs)
        after))))

; Reads fd 0 DIRECTLY, not the engine's reader -- see sh-read-line-fd in
; ash/prims.x for why the two are not interchangeable.
(def %sh-read
  (fn (_ wds)
    (let ((opts (%sh-read-options wds () 10)))
      (match
        ((eq? (first opts) (lit bad))
          (do (%stderr "ash: read: -" (rest opts) ": invalid option\n") 2))
        ((eq? (first opts) (lit missing))
          (do (%stderr "ash: read: -d: option requires an argument\n") 2))
        (#t (%sh-read-into (rest (rest opts)) (first opts) (first (rest opts))))))))

; Read one line to DELIM and assign it across NAMES.
(def %sh-read-into
  (fn (_ names raw? delim)
    (let ((line (%sh-read-logical-line raw? delim)))
      ; At the end of the input with nothing read, the names are still
      ; assigned, all empty, and the status is 1: that is what leaves
      ; `line` empty after `while read line; do ...; done`.
      (let ((text (if (null? line) "" line)))
        ; `read` is not a special builtin, so a name that may not be
        ; assigned is this command's failure and not the shell's end:
        ; the refusal has been written, and the status is 1.
        (guard (e 1)
          (unless (null? names)
            (%sh-read-assign names text 0 (string-length text)
                             (%sh-ifs) raw?))
          (if (and (not (null? line)) (null? (sh-read-hit-eof?))) 0 1))))))

(def %sh-return
  (fn (_ wds)
    (let ((n (if (null? wds) %sh-status (%sh-word-int (first wds)))))
      (if (and (= %sh-fn-depth 0) (= %sh-dot-depth 0))
        ; Outside a function or a dot script POSIX leaves this unspecified;
        ; report and carry on rather than unwinding to somewhere there is no
        ; frame for.
        (do
          (%stderr "ash: return: can only `return' from a function"
                   " or a dot script\n")
          1)
        (do (set! %sh-return-status n) (error (lit %sh-return)))))))

; --- Loop control -----------------------------------------------------------
;
; `break [n]` and `continue [n]` unwind to the n-th enclosing loop the way
; `return` unwinds to the call site: a sentinel symbol raised here and caught
; by the loop that owns the iteration (%sh-run-loop-body).  The count rides in
; %sh-loop-level, and every loop the signal passes through takes one off it.
;
; Measured against /bin/sh: outside any loop both are a silent no-op with
; status 0; a count deeper than the nesting leaves every loop there is; a
; count below one is "loop count out of range" and leaves the innermost loop
; with status 1 -- the one case where the signal carries a status.
(def %sh-loop-depth 0)
(def %sh-loop-level 0)
(def %sh-loop-status 0)

(def %sh-loop-count
  (fn (_ wds who)
    (if (null? wds)
      1
      (let ((n (%sh-word-int (first wds))))
        (if (< n 1)
          (do
            (%stderr (ash-join "" (list "ash: " who ": " (first wds)
                                         ": loop count out of range\n")))
            ())
          n)))))

(def %sh-loop-signal
  (fn (_ wds who signal)
    (if (= %sh-loop-depth 0)
      0
      (let ((n (%sh-loop-count wds who)))
        (set! %sh-loop-level (if (null? n) 1 n))
        (set! %sh-loop-status (if (null? n) 1 0))
        (error (if (null? n) (lit %sh-break) signal))))))

(def %sh-break    (fn (_ wds) (%sh-loop-signal wds "break"    (lit %sh-break))))
(def %sh-continue (fn (_ wds) (%sh-loop-signal wds "continue" (lit %sh-continue))))

; `shift [n]` drops the first n positional parameters (default 1).  Shifting
; more than there are is an error and leaves them alone, which is what
; `while shift; do` relies on to terminate.
(def %sh-shift
  (fn (_ wds)
    (let ((n (if (null? wds) 1 (%sh-word-int (first wds)))))
      (if (< n 0)
        1
        (if (> n (length %sh-args))
          1
          (do (set! %sh-args (drop n %sh-args)) 0))))))

(%sh-collect)
; --- set --------------------------------------------------------------------
;
;   set -- a b c     replace the positional parameters
;   set -e -u -x     turn options on;  set +e  turns one off
;   set              answers 0 (POSIX prints the variables; nothing here reads
;                    that, and inventing a format would be inventing a
;                    contract)
;
; `--` ends the options even when no parameters follow, which is how a script
; clears them: `set --`.
; Each option's letter, what turns it, and what reads it.  `$-` asks the
; readers, `set` the setters, and an option is one row rather than a row here
; and an arm somewhere else.
(def %sh-set-opts
  (list (pair "e" (pair (fn (_ on?) (set! %sh-opt-errexit on?))
                        (fn (_) %sh-opt-errexit)))
        (pair "u" (pair (fn (_ on?) (set! %sh-opt-nounset on?))
                        (fn (_) %sh-opt-nounset)))
        (pair "x" (pair (fn (_ on?) (set! %sh-opt-xtrace on?))
                        (fn (_) %sh-opt-xtrace)))
        (pair "f" (pair (fn (_ on?) (set! %sh-opt-noglob on?))
                        (fn (_) %sh-opt-noglob)))
        (pair "a" (pair (fn (_ on?) (set! %sh-opt-allexport on?))
                        (fn (_) %sh-opt-allexport)))
        (pair "C" (pair (fn (_ on?) (set! %sh-opt-noclobber on?))
                        (fn (_) %sh-opt-noclobber)))))

(def %sh-set-opt-on! (fn (_ row on?) ((first row) on?)))
(def %sh-set-opt-on? (fn (_ row) ((rest row))))

; The letters of the options now set, which is what `$-` answers.  A shell
; that is not interactive and has none set answers the empty string.
(def %sh-flag-letters
  (fn (self rows out)
    (if (null? rows)
      (ash-join "" (reverse out))
      (self (rest rows)
            (if (%sh-set-opt-on? (rest (first rows)))
              (pair (first (first rows)) out)
              out)))))

(def %sh-flags (fn (_) (%sh-flag-letters %sh-set-opts ())))

; `set -o noglob` names the same option `set -f` does.  The letters are what
; the table above is keyed by, so this says only which name belongs to which
; letter.
(def %sh-set-opt-names
  (list (pair "errexit" "e") (pair "nounset" "u")
        (pair "xtrace" "x") (pair "noglob" "f") (pair "allexport" "a")
        (pair "noclobber" "C")))

; The options that have a name and no letter.  `$-` is letters only, so these
; are not in it.
(def %sh-set-long-opts
  (list (pair "pipefail" (pair (fn (_ on?) (set! %sh-opt-pipefail on?))
                               (fn (_) %sh-opt-pipefail)))))

; The row that turns the option NAME on and off, or () for a name not known.
(def %sh-set-named-row
  (fn (_ name)
    (let ((letter (%sh-table-get name %sh-set-opt-names)))
      (if (null? letter)
        (%sh-table-get name %sh-set-long-opts)
        (%sh-table-get letter %sh-set-opts)))))

; `-o NAME` and `+o NAME` turn the same option the letter does.  An `o` with no
; name after it would write the options; nothing here reads that, and the
; format would be a contract invented rather than kept, so it answers 0.
(def %sh-set-named
  (fn (_ wds on?)
    (if (null? wds)
      0
      (let ((row (%sh-set-named-row (first wds))))
        (if (null? row)
          (do (%stderr "ash: set: " (first wds) ": unknown option\n") 2)
          (do (%sh-set-opt-on! row on?) 0))))))

; One `-abc` or `+abc` cluster, with WDS the words after it.  An `o` among the
; letters takes its option's name from those words, in turn -- so
; `set -euo pipefail` and `set -oe pipefail` both read as bash reads them, and
; `-o` alone is the one-letter cluster.  Answers (status . the words left).
(def %sh-set-flags
  (fn (self word on? i wds)
    (match
      ((fx<? i (string-length word))
        (match
          ((= (string-ref word i) #\o)
            (let ((r (%sh-set-named wds on?)))
              (match
                ((not (= r 0)) (pair r wds))
                ((null? wds) (pair 0 wds))
                (#t (self word on? (+ i 1) (rest wds))))))
          (#t
            (let ((f (%sh-table-get (substring word i (+ i 1)) %sh-set-opts)))
              (if (null? f)
                (do (%stderr "ash: set: " (substring word i (+ i 1))
                             ": unknown option\n")
                    (pair 2 wds))
                (do (%sh-set-opt-on! f on?) (self word on? (+ i 1) wds)))))))
      (#t (pair 0 wds)))))

(def sh-set
  (fn (self wds)
    (if (null? wds)
      0
      (let ((w (first wds)))
        (cond
          ((string=? w "--") (do (set! %sh-args (rest wds)) 0))
          ((%sh-str-starts? w "-")
            (let ((r (%sh-set-flags w #t 1 (rest wds))))
              (if (= (first r) 0) (self (rest r)) (first r))))
          ((%sh-str-starts? w "+")
            (let ((r (%sh-set-flags w () 1 (rest wds))))
              (if (= (first r) 0) (self (rest r)) (first r))))
          ; A bare operand: POSIX treats `set a b` as setting the parameters.
          (else (do (set! %sh-args wds) 0)))))))

; `.` / `source` FILE -- read the file and run it in THIS shell, so its
; assignments and cd survive.  The status is the last command's, or the one a
; `return` in the file gives.  A file that cannot be read is an error of the
; `.` itself, raised as any other error is, so a script ends there and the
; prompt reports it and goes on.  What goes wrong while the file runs stays
; that error, and `break` and `continue` reach the loop the `.` runs in.
(def %sh-source
  (fn (_ wds)
    (if (null? wds)
      (do (%stderr "ash: .: filename argument required\n") 2)
      (let ((path (first wds)))
        (let ((text (%sh-dot-text path)))
          (if (null? text)
            (error (string-append ".: " path ": cannot read"))
            (%sh-run-dot text)))))))

; The text of the file a `.` names, or nil when there is none to read.  A name
; holding a `/` is that path.  Any other is looked for in the directories of
; PATH, as POSIX has it: not in the working directory unless PATH names it,
; where bash looks last and dash does not.  The first regular file there that
; reads is the one -- dash stops at an unreadable one, bash passes it by, and
; POSIX asks for a readable file.
(def %sh-dot-text
  (fn (_ name)
    (if (sh-str-has-char? name #\/)
      (guard (e ()) (sh-read-file name))
      (%sh-dot-search name (%sh-split-char (%sh-var-value "PATH") #\:)))))

(def %sh-dot-search
  (fn (self name dirs)
    (if (null? dirs)
      ()
      (do
        (def cand (string-append (%sh-dir-of (first dirs)) "/" name))
        (def text (if (eq? (sh-path-file-type cand) (lit file))
                    (guard (e ()) (sh-read-file cand))
                    ()))
        (if (null? text) (self name (rest dirs)) text)))))

; A dot script is a place `return` may end, the way a function call is: the
; innermost of the two catches it.
(def %sh-run-dot
  (fn (_ text)
    (do
      (set! %sh-dot-depth (+ %sh-dot-depth 1))
      (guard (e
          (do
            (set! %sh-dot-depth (- %sh-dot-depth 1))
            (if (%sh-return? e) %sh-return-status (error e))))
        (sh-eval text)
        (set! %sh-dot-depth (- %sh-dot-depth 1))
        %sh-status))))

; Flat, via match, rather than a deep nested-if dispatch that is easy to
; miscount a paren in. One match arm per builtin.
; The three builtins written inline in the dispatch. A table holds functions,
; so they have to be functions -- `:` and `true` differ only in name, clearer
; as two bindings to one function than two arms of a case.
(def %sh-true  (fn (_ wds) 0))
(def %sh-false (fn (_ wds) 1))

; `wait` with no pid waits for every asynchronous list not yet waited for and
; answers 0.  With pids it waits for each and answers the last one's status,
; which is 127 for a pid that is not one of this shell's asynchronous lists.
(def %sh-wait-all
  (fn (self pids)
    (unless (null? pids)
      (do (sh-wait (first pids)) (self (rest pids))))))

(def %sh-pids-without
  (fn (self pid pids)
    (match
      ((null? pids) ())
      ((= pid (first pids)) (self pid (rest pids)))
      (#t (pair (first pids) (self pid (rest pids)))))))

(def %sh-wait-pids
  (fn (self wds status)
    (if (null? wds)
      status
      (let ((pid (%sh-word-int (first wds))))
        (if (and (not (null? pid)) (%sh-char-in? pid %sh-bg-pids))
          (do
            (set! %sh-bg-pids (%sh-pids-without pid %sh-bg-pids))
            (self (rest wds) (sh-wait pid)))
          (self (rest wds) 127))))))

(def %sh-wait-builtin
  (fn (_ wds)
    (if (null? wds)
      (do (%sh-wait-all %sh-bg-pids) (set! %sh-bg-pids ()) 0)
      (%sh-wait-pids wds 0))))

(def %sh-exit
  (fn (_ wds)
    (sh-exit-shell
      (if (null? wds) %sh-status (%sh-word-int (first wds))))))

; `[ ... ]` is `test` with the closing bracket dropped.  Without one it is a
; usage error, 2, as it is in dash and bash: `[ a = a` does not answer true.
;
; Three words and then the `]`, and two, are what scripts write most, and are
; read where they stand, as %sh-test reads three words and two; any other
; count is taken without its `]` first.
(def %sh-bracket
  (fn (_ wds)
    (match
      ((%sh-closed-after? wds 3)
        (%sh-test-three (first wds) (first (rest wds)) (first (rest (rest wds)))))
      ((%sh-closed-after? wds 2) (%sh-test-2 (first wds) (first (rest wds))))
      (#t (%sh-bracket-taken (%sh-bracket-words wds ()))))))

(def %sh-bracket-taken
  (fn (_ inner)
    (match
      ((eq? inner (lit open)) (%sh-bracket-open))
      (#t (%sh-test inner)))))

; Whether WDS are K words and then a closing `]`, and nothing after it.
(def %sh-closed-after?
  (fn (self wds k)
    (match
      ((null? wds) ())
      ((= k 0) (match ((null? (rest wds)) (string=? (first wds) "]")) (#t ())))
      (#t (self (rest wds) (fx+ k -1))))))

; The words WDS hold before their closing `]`, in order, taken in one walk, or
; `open` when the last word is no `]`.
(def %sh-bracket-words
  (fn (self wds out)
    (match
      ((null? wds) (lit open))
      ((null? (rest wds))
        (match ((string=? (first wds) "]") (reverse out)) (#t (lit open))))
      (#t (self (rest wds) (pair (first wds) out))))))

(def %sh-bracket-open
  (fn (_)
    (%stderr "ash: [: missing ]\n")
    2))

; `eval` -- the arguments, joined by a space, read back as shell input.
;
; The join is why `eval echo a b` and `eval "echo a b"` are the same command:
; eval takes words, already expanded once by the time they arrive, and the
; second pass is the point --
;
;   a=b; b=c; eval "echo \$$a"
;
; expands to `echo $b` and then evaluates that.
;
; In this shell, never a subshell: `eval "v=1"` sets v for the caller and
; `eval "exit 3"` exits. The text is read as a script of its own, so a closing
; word in it closes nothing outside it: `if true; then eval fi; fi` is refused.
(def %sh-eval-builtin
  (fn (_ wds)
    (let ((src (%sh-join-args wds)))
      (if (= (string-length src) 0)
        ; `eval` with nothing to read is a command that did nothing and
        ; succeeded -- POSIX, and what `eval $unset_var` relies on.
        0
        (do (sh-eval src) %sh-status)))))

; --- exec -------------------------------------------------------------------
;
; Two commands wearing one name, told apart by whether a command follows:
;
;   exec CMD [args]   replace this shell with CMD; nothing after it runs
;   exec [redirs]     apply the redirections to this shell and carry on
;
; The second is why exec does not save and restore: `exec > log` sends the rest
; of the script to log, and `exec 3<file` leaves fd 3 open for later commands.
; With a command, the same non-restoring setup is what the replacement image
; inherits.
;
; A failed exec ends a non-interactive shell (POSIX): `sh -c "exec nosuchcmd;
; echo after"` prints nothing and exits 127. At a prompt the status is reported
; and the shell stays, rather than closing the session over a typo.
(def %sh-exec-builtin
  (fn (_ wds)
    (if (null? wds)
      ; Redirections only.  They are already applied, and not putting them
      ; back is the point.
      0
      (do
        (sh-exec (first wds) (rest wds))
        ; Only reached when the exec FAILED -- on success there is no return.
        (%stderr "ash: exec: " (first wds) ": not found\n")
        (if %batch? (sh-exit 127) 127)))))

; --- trap --------------------------------------------------------------------
;
; `trap ACTION CONDITION...` says what to do when a condition arrives; trap's
; two condition variants are not equally answerable here here.
;
;   EXIT (or 0)  when the shell exits. Implemented, and what scripts reach for
;                trap to do: clean up however the script ends.
;
;   a signal     an action cannot be run: the platform's (Sys signal) takes
;                only sig-ign or sig-dfl -- an x-lang closure cannot be a C
;                signal handler. So `trap "" INT` (ignore) and `trap - INT`
;                (default) are real; an action on a signal is refused with a
;                diagnostic rather than accepted and never run.
;
; A subshell does not inherit traps (POSIX): every fork clears the table in the
; child.
(def %sh-traps ())
(def %sh-exit-trap-ran ())

; The signals this shell will name. These numbers are the ones POSIX fixes on
; every system; USR1 and USR2 are absent because they differ between Linux and
; the BSDs and nothing here can ask which one it is on.
(def %sh-signal-numbers
  (list (pair "HUP" 1) (pair "INT" 2) (pair "QUIT" 3) (pair "PIPE" 13)
        (pair "ALRM" 14) (pair "TERM" 15)))

; `INT`, `SIGINT` and `2` all name the same condition; `EXIT` and `0` name the
; other one.  Answers the canonical name, or () for something unrecognised.
(def %sh-trap-cond
  (fn (_ name)
    (let ((bare (if (%sh-str-starts? name "SIG") (substring name 3 (string-length name)) name)))
      (if (or (string=? bare "EXIT") (string=? bare "0"))
        "EXIT"
        (if (not (null? (%sh-table-get bare %sh-signal-numbers)))
          bare
          (%sh-signal-named-by-number bare))))))

(def %sh-signal-named-by-number
  (fn (self text) (%sh-signal-scan text %sh-signal-numbers)))

(def %sh-signal-scan
  (fn (self text rows)
    (if (null? rows)
      ()
      (if (string=? text (ash-number->str (rest (first rows))))
        (first (first rows))
        (self text (rest rows))))))

; `trap` with nothing to say prints what is set, in the form that would set it
; again -- which is what makes `trap` useful inside a script that means to
; restore what it found.
(def %sh-trap-list
  (fn (self rows)
    (unless (null? rows)
      (display "trap -- ")
      (display (%sh-single-quote (rest (first rows))))
      (display " ")
      (display (first (first rows)))
      (newline)
      (self (rest rows)))))

; The action as the shell would have to be given it back: inside single
; quotes, with any single quote in it spliced out and back in the only way
; single quotes allow -- `'\''`.
(def %sh-single-quote
  (fn (_ text)
    (string-append "'"
      (string-append (%sh-escape-quotes text 0 (string-length text) ()) "'"))))

(def %sh-escape-quotes
  (fn (self text i n out)
    (if (>= i n)
      (ash-join "" (reverse out))
      (self text (+ i 1) n
        (pair (if (= (string-ref text i) #\')
                "'\\''"
                (substring text i (+ i 1)))
              out)))))

(def %sh-trap-remove
  (fn (self cond rows)
    (if (null? rows)
      ()
      (if (string=? (first (first rows)) cond)
        (self cond (rest rows))
        (pair (first rows) (self cond (rest rows)))))))

(def %sh-trap-put
  (fn (_ cond action)
    (set! %sh-traps (pair (pair cond action) (%sh-trap-remove cond %sh-traps)))))

(def %sh-trap-one
  (fn (_ action cond-name)
    (let ((cond (%sh-trap-cond cond-name)))
      (if (null? cond)
        (do (%stderr "ash: trap: " cond-name ": bad condition\n") 1)
        (if (string=? cond "EXIT")
          (do
            (if (string=? action "-")
              (set! %sh-traps (%sh-trap-remove cond %sh-traps))
              (%sh-trap-put cond action))
            0)
          ; A signal.  Only the two dispositions the platform can install.
          (let ((n (%sh-table-get cond %sh-signal-numbers)))
            (if (string=? action "-")
              (do (Sys signal n (Sys sig-dfl))
                  (set! %sh-traps (%sh-trap-remove cond %sh-traps))
                  0)
              (if (= (string-length action) 0)
                (do (Sys signal n (Sys sig-ign)) (%sh-trap-put cond action) 0)
                (do
                  (%stderr "ash: trap: " cond
                           ": an action on a signal is not supported;"
                           " only the empty action (ignore) and - (default)\n")
                  1)))))))))

(def %sh-trap-set
  (fn (self action conds worst)
    (if (null? conds)
      worst
      (let ((st (%sh-trap-one action (first conds))))
        (self action (rest conds) (if (> st worst) st worst))))))

(def %sh-trap-builtin
  (fn (_ wds)
    (if (null? wds)
      (do (%sh-trap-list %sh-traps) 0)
      (let ((action (first wds))
            (conds (rest wds)))
        (if (null? conds)
          (do (%stderr "ash: trap: usage: trap [action] condition ...\n") 2)
          (%sh-trap-set action conds 0))))))

; The exit trap, run once. An action that itself exits must not re-enter this:
; `trap "echo n; exit 9" EXIT; exit 1` prints n once and leaves with 9, the
; status the action chose.
(def %sh-run-exit-trap
  (fn (_)
    (unless %sh-exit-trap-ran
      (set! %sh-exit-trap-ran #t)
      (let ((action (%sh-table-get "EXIT" %sh-traps)))
        (unless (or (null? action) (= (string-length action) 0))
          (guard (e ()) (sh-eval action)))))))

; Every way the shell or a subshell finishes comes through here.  The forks
; that exist to become another program or to move bytes do not: they clear the
; table instead, so a trap set by the script cannot fire in them.
;
; The exit trap sees the status the shell is leaving with as `$?`, and the
; shell still leaves with that status, whatever the trap's commands answer,
; unless the trap calls `exit` itself.
(def sh-exit-shell
  (fn (_ status)
    (set! %sh-status status)
    (%sh-run-exit-trap)
    (sh-exit status)))

; Report an error the way the shell does: on stderr, after `ash: `.  A
; structured error is rendered by the platform writer, since its memory read as
; a symbol name would print garbage bytes.
(def sh-report
  (fn (_ err)
    ; A raise carrying this sentinel was reported where it happened, and is
    ; raised to end the shell rather than to say anything more.
    (unless (%sh-signal? err "%sh-reported")
      (%stderr "ash: " (if (str? err) err (io-write-to-str err)) "\n"))))

; The status an error ends a shell with: a forked child, a script run with -f,
; and a shell reading commands with no terminal.  dash says 2 for every error,
; bash 2 for a syntax error and 1 for the others.
(def sh-error-status 2)

; What a forked child runs: THUNK answers the status the child exits with.  A
; raise ends the child here, since left to unwind it would carry on through the
; code of the shell that forked it, as a second copy of that shell.  A `return`
; or loop signal that nothing in the child caught ends it with the status the
; signal carries; any other error is reported, and ends it with
; sh-error-status.
(def %sh-in-child
  (fn (_ thunk)
    (sh-exit-shell
      (guard (e (match
                  ((%sh-return? e) %sh-return-status)
                  ((not (null? (%sh-loop-signal-label e))) %sh-status)
                  (#t (do (sh-report e) sh-error-status))))
        (thunk)))))

; --- getopts ------------------------------------------------------------------
;
; `getopts OPTSTRING NAME [ARG...]` reads one option per call, driven by a loop:
;
;   while getopts "ab:c" opt; do
;     case $opt in a) ...;; b) use "$OPTARG";; esac
;   done
;   shift $((OPTIND - 1))
;
; Two things carry between calls. OPTIND is the index of the next argument and
; is a shell variable, so a script may reset it to 1 and parse again. The other
; is an offset inside the current argument, because `-abc` is three options in
; one word; it is private and is reset whenever OPTIND is not the value this
; builtin last wrote.
;
; Errors are reported two ways, chosen by a leading `:` in the optstring:
;
;                 unknown option          option missing its argument
;   normal        NAME=?, diagnostic      NAME=?, diagnostic
;   silent  `:`   NAME=? OPTARG=letter    NAME=: OPTARG=letter
;
; The silent form lets a script report in its own words.
(def %sh-optchar 1)
(def %sh-optind-seen 0)

(def %sh-str-index
  (fn (self text c i)
    (if (>= i (string-length text))
      (- 0 1)
      (if (= (string-ref text i) c) i (self text c (+ i 1))))))

(def %sh-optstring-silent?
  (fn (_ optstring)
    (and (> (string-length optstring) 0)
         (= (string-ref optstring 0) #\:))))

; () when the letter is not in the optstring; 1 when it takes an argument and
; 0 when it does not.  A `:` is never a letter -- leading it is the silent
; flag, and after a letter it is that letter's "takes an argument" mark.
(def %sh-optstring-label
  (fn (_ optstring c)
    (if (= c #\:)
      ()
      (let ((i (%sh-str-index optstring c 0)))
        (if (< i 0)
          ()
          (if (and (< (+ i 1) (string-length optstring))
                   (= (string-ref optstring (+ i 1)) #\:))
            1
            0))))))

; OPTIND as an integer, defaulting to 1 -- and the private offset reset when
; the script has moved OPTIND itself.
(def %sh-getopts-optind
  (fn (_)
    (let ((v (sh-var-get "OPTIND")))
      (let ((n (if (null? v) 1 (%sh-word-int v))))
        (unless (= n %sh-optind-seen) (set! %sh-optchar 1))
        n))))

(def %sh-getopts-save
  (fn (_ optind)
    (set! %sh-optind-seen optind)
    (%sh-var-set! "OPTIND" (ash-number->str optind))))

; Finish one call: park OPTIND, set NAME and OPTARG, answer the status.
(def %sh-getopts-yield
  (fn (_ name value optarg optind status)
    (%sh-getopts-save optind)
    (%sh-var-set! "OPTARG" optarg)
    (%sh-var-set! name value)
    status))

(def %sh-getopts-done
  (fn (_ optind)
    (%sh-getopts-save optind)
    (set! %sh-optchar 1)
    1))

; The letter needs an argument.  It is the rest of THIS word when there is
; one -- `-bval` -- and otherwise the next word entirely.
(def %sh-getopts-argument
  (fn (_ optstring name args c word optind silent?)
    (let ((n (string-length word)))
      (if (<= %sh-optchar n)
        (let ((rest-of-word (substring word (- %sh-optchar 1) n)))
          (set! %sh-optchar 1)
          (%sh-getopts-yield name (%sh-char-str c) rest-of-word (+ optind 1) 0))
        (do
          (set! %sh-optchar 1)
          (if (> (+ optind 1) (length args))
            ; Nothing left to take.
            (if silent?
              (%sh-getopts-yield name ":" (%sh-char-str c) (+ optind 1) 0)
              (do
                (%stderr "ash: getopts: option requires an argument -- "
                         (%sh-char-str c) "\n")
                (%sh-getopts-yield name "?" "" (+ optind 1) 0)))
            (%sh-getopts-yield name (%sh-char-str c)
              (nth optind args) (+ optind 2) 0)))))))

(def %sh-char-str (fn (_ c) (bytes->str (list c))))

; One option, from the word at OPTIND and the offset within it.
(def %sh-getopts-letter
  (fn (_ optstring name args word optind silent?)
    (let ((c (string-ref word (- %sh-optchar 1))))
      (set! %sh-optchar (+ %sh-optchar 1))
      (let ((label (%sh-optstring-label optstring c)))
        (if (null? label)
          ; Not an option this caller knows.
          (let ((consumed (if (> %sh-optchar (string-length word))
                            (do (set! %sh-optchar 1) (+ optind 1))
                            optind)))
            (if silent?
              (%sh-getopts-yield name "?" (%sh-char-str c) consumed 0)
              (do
                (%stderr "ash: getopts: illegal option -- "
                         (%sh-char-str c) "\n")
                (%sh-getopts-yield name "?" "" consumed 0))))
          (if (= label 1)
            (%sh-getopts-argument optstring name args c word optind silent?)
            (let ((consumed (if (> %sh-optchar (string-length word))
                              (do (set! %sh-optchar 1) (+ optind 1))
                              optind)))
              (%sh-getopts-yield name (%sh-char-str c) "" consumed 0))))))))

(def %sh-getopts-run
  (fn (_ optstring name args optind silent?)
    (if (> optind (length args))
      (%sh-getopts-done optind)
      (let ((word (nth (- optind 1) args)))
        (if (> %sh-optchar 1)
          ; Mid-cluster: keep reading letters out of this same word.
          (%sh-getopts-letter optstring name args word optind silent?)
          ; At a fresh word: it is an option only if it looks like one.  A
          ; lone `-` is an argument by convention, and `--` ends the options
          ; and is stepped over.
          (if (or (not (%sh-str-starts? word "-"))
                  (string=? word "-"))
            (%sh-getopts-done optind)
            (if (string=? word "--")
              (%sh-getopts-done (+ optind 1))
              (do
                (set! %sh-optchar 2)
                (%sh-getopts-letter optstring name args word optind
                                    silent?)))))))))

(def %sh-getopts-builtin
  (fn (_ wds)
    (if (or (null? wds) (null? (rest wds)))
      (do (%stderr "ash: getopts: usage: getopts optstring name [arg ...]\n") 2)
      (let ((optstring (first wds))
            (name (first (rest wds)))
            (given (rest (rest wds))))
        (%sh-getopts-run optstring name
          (if (null? given) %sh-args given)
          (%sh-getopts-optind)
          (%sh-optstring-silent? optstring))))))

; --- Where a name would be found --------------------------------------------
;
; `command -v` and `command -V` answer what the shell would run, so they ask
; in the order the dispatch runs: a builtin, then a function, then the first
; file on PATH that could be executed.  A reserved word is asked about first,
; because it is not a command name at all, and an alias next, because its
; value is read in the name's place before anything is run -- the order dash
; asks in, where bash puts the alias ahead of the reserved word.  A name with a
; `/` in it is already a path and stands for itself.
;
; Answers (label . text), or () for a name that would find nothing.  An alias's
; text is its value.

; 0o111 -- owner, group and other.  Which of them applies is the kernel's
; question at exec time; a file with none of them is not a program.
(def %sh-exec-bits 73)

(def %sh-executable?
  (fn (_ path)
    (and (eq? (sh-path-file-type path) (lit file))
         (not (= 0 (& (sh-path-mode path) %sh-exec-bits))))))

; An empty PATH entry names the current directory, which %sh-dir-of answers.
(def %sh-path-of
  (fn (self name dirs)
    (if (null? dirs)
      ()
      (let ((cand (string-append (%sh-dir-of (first dirs)) "/" name)))
        (if (%sh-executable? cand) cand (self name (rest dirs)))))))

(def %sh-where
  (fn (_ name)
    (match
      ((sh-str-has-char? name #\/)
        (if (%sh-executable? name) (pair (lit file) name) ()))
      ((%reserved-word? name) (pair (lit keyword) name))
      ((not (null? (%sh-table-get name %sh-aliases)))
        (pair (lit alias) (%sh-table-get name %sh-aliases)))
      (#t (%sh-command-where name)))))

; Where a command NAME would be found once it is a command's name: a function,
; a builtin, or the first file on PATH that could be executed.  `hash` asks
; this, as a command is looked up after reserved words and aliases are read.
(def %sh-command-where
  (fn (_ name)
    (match
      ((%sh-fn-wins? name (%sh-fn-lookup name %sh-functions))
        (pair (lit function) name))
      ((%sh-builtin? name) (pair (lit builtin) name))
      (#t
        (let ((p (%sh-path-of name (%sh-split-char (%sh-var-value "PATH") #\:))))
          (if (null? p) () (pair (lit file) p)))))))

(def %sh-where-words
  (list (pair (lit keyword) "a shell keyword")
        (pair (lit builtin) "a shell builtin")
        (pair (lit function) "a shell function")))

; -V says what the name is; -v says what would run, which for anything but a
; file on PATH or an alias is the name as written.  An alias is said as dash
; says it, "an alias for" its value, and written by -v as the command that
; would define it (POSIX), as `alias` writes it.
(def %sh-where-said
  (fn (_ w)
    (if (eq? (first w) (lit alias))
      (string-append "an alias for " (rest w))
      (let ((said (%sh-table-get (first w) %sh-where-words)))
        (if (null? said) (rest w) said)))))

(def %sh-command-v
  (fn (_ name)
    (let ((w (%sh-where name)))
      (match
        ((null? w) 1)
        ((eq? (first w) (lit alias)) (do (display "alias ") (%sh-alias-write name) 0))
        (#t (do (display (rest w)) (newline) 0))))))

; What NAME is, for `command -V` and for `type`.  WHO is the utility a name
; found nowhere is reported in the name of.
(def %sh-describe
  (fn (_ who name)
    (let ((w (%sh-where name)))
      (if (null? w)
        (do (%stderr "ash: " who ": " name ": not found\n") 1)
        (do (display name " is " (%sh-where-said w)) (newline) 0)))))

; `command [-v|-V] name [arg...]` -- run NAME as though no function had that
; name, or say where it would be found.  The last of -v and -V is the one that
; answers, as in both reference shells.  POSIX's -p, which would run the name
; under a PATH of the implementation's choosing, is not implemented: it is
; refused rather than ignored, since a script that asks for a trusted PATH
; must not be given the untrusted one instead.
(def %sh-command-option?
  (fn (_ w) (and (fx<? 1 (string-length w)) (= (string-ref w 0) #\-))))

(def %sh-command-letter
  (fn (_ c)
    (match ((= c #\v) (lit v)) ((= c #\V) (lit verbose)) (#t ()))))

; The letters of one option word, left to right, so `-vV` is `-v -V`.  Answers
; (ok . label) or (bad . letter).
(def %sh-command-letters
  (fn (self w i n label)
    (if (>= i n)
      (pair (lit ok) label)
      (let ((m (%sh-command-letter (string-ref w i))))
        (if (null? m)
          (pair (lit bad) (substring w i (+ i 1)))
          (self w (+ i 1) n m))))))

(def %sh-command-run
  (fn (_ wds label)
    (if (null? wds)
      0
      (match
        ((eq? label (lit v)) (%sh-command-v (first wds)))
        ((eq? label (lit verbose)) (%sh-describe "command" (first wds)))
        ; The redirections are already in force around this builtin, so the
        ; command inherits them rather than being given them again.
        (#t (%sh-dispatch wds () ()))))))

(def %sh-command-opts
  (fn (self wds label)
    (if (null? wds)
      0
      (let ((w (first wds)))
        (match
          ((string=? w "--") (%sh-command-run (rest wds) label))
          ((%sh-command-option? w)
            (let ((m (%sh-command-letters w 1 (string-length w) label)))
              (if (eq? (first m) (lit bad))
                (do (%stderr "ash: command: -" (rest m) ": invalid option\n") 2)
                (self (rest wds) (rest m)))))
          (#t (%sh-command-run wds label)))))))

(def %sh-command (fn (_ wds) (%sh-command-opts wds ())))

; `type NAME...` -- what each name is, as `command -V` says it, and 1 when any
; of them is found nowhere.  POSIX gives it no options, so a word that starts
; with `-` is a name like any other, which is how dash reads it.
(def %sh-type
  (fn (self wds)
    (if (null? wds)
      0
      (let ((s (%sh-describe "type" (first wds))))
        (let ((r (self (rest wds))))
          (if (= s 0) r 1))))))

; `alias NAME=VALUE...` defines each NAME (see %sh-mark-walk for where one is
; substituted), `alias NAME...` writes each definition, and `alias` alone
; writes all of them, sorted by name: each as the command that would make it
; again, the value in single quotes.  A NAME with no definition is reported
; and answers 1, and the words after it are still taken.  A word whose `=`
; comes first, `=x`, is a name to write, as dash and bash read it.  POSIX gives
; `alias` no options, but writes an alias named `-0` as `alias -- -0='-0 '`,
; so a leading `--` is passed over.
(def %sh-alias-builtin
  (fn (_ wds)
    (do
      (def ws (if (if (null? wds) () (string=? (first wds) "--")) (rest wds) wds))
      (if (null? ws)
        (%sh-alias-each (sh-sort-strings (%sh-alias-names %sh-aliases ())) 0)
        (%sh-alias-each ws 0)))))

(def %sh-alias-names
  (fn (self table names)
    (if (null? table)
      names
      (self (rest table) (pair (first (first table)) names)))))

(def %sh-alias-each
  (fn (self ws status)
    (if (null? ws)
      status
      (do
        (def w (first ws))
        (def eq (%sh-first-eq w 0 (string-length w)))
        (self (rest ws)
          (match
            ((fx<? 0 eq)
              (do
                (set! %sh-aliases
                  (pair (pair (substring w 0 eq)
                              (substring w (fx+ eq 1) (string-length w)))
                        (%sh-table-without (substring w 0 eq) %sh-aliases)))
                status))
            ((%sh-alias-write w) status)
            (#t 1)))))))

; NAME's definition written, answering #t, or reported missing, answering nil.
(def %sh-alias-write
  (fn (_ name)
    (do
      (def value (%sh-table-get name %sh-aliases))
      (if (null? value)
        (do (%stderr "ash: alias: " name ": not found\n") ())
        (do
          (display name)
          (display "=")
          (display (%sh-single-quote value))
          (newline)
          #t)))))

; `unalias NAME...` removes each definition, and `unalias -a` every one.  A NAME
; with no definition is reported and answers 1, and the names after it are
; still taken.  With no operand at all it is a usage error answering 2, as in
; bash: POSIX asks for a name or -a.  dash answers 0.
(def %sh-unalias
  (fn (_ wds)
    (match
      ((null? wds)
        (do (%stderr "ash: unalias: usage: unalias [-a] name [name ...]\n") 2))
      ((string=? (first wds) "-a") (do (set! %sh-aliases ()) 0))
      ((string=? (first wds) "--") (%sh-unalias-each (rest wds) 0))
      (#t (%sh-unalias-each wds 0)))))

(def %sh-unalias-each
  (fn (self ws status)
    (match
      ((null? ws) status)
      ((null? (%sh-table-get (first ws) %sh-aliases))
        (do
          (%stderr "ash: unalias: " (first ws) ": not found\n")
          (self (rest ws) 1)))
      (#t
        (do
          (set! %sh-aliases (%sh-table-without (first ws) %sh-aliases))
          (self (rest ws) status))))))

; `hash NAME...` looks each NAME up as a command (%sh-command-where) and
; remembers the file it is on PATH; a function or a builtin is found and not
; remembered, and a reserved word or an alias is not a command, so it is not
; found.  A NAME found nowhere is reported and answers 1, and the names after
; it are still taken.  A NAME holding a `/` answers 0, as it does in dash and
; bash; POSIX leaves it open.  `hash -r` forgets them all, as assigning or
; unsetting PATH does, and `hash` alone writes each remembered path on a line
; of its own, in the order they were remembered, as dash writes them.
;
; This shell looks along PATH for every command it runs, so what is
; remembered changes no lookup: the table is what `hash` was asked to keep.
(def %sh-hash
  (fn (_ wds)
    (match
      ((null? wds) (do (%sh-hash-write (reverse %sh-hashed)) 0))
      ((string=? (first wds) "-r")
        (do (set! %sh-hashed ()) (%sh-hash-each (rest wds) 0)))
      ((string=? (first wds) "--") (%sh-hash-each (rest wds) 0))
      ((%sh-command-option? (first wds))
        (do (%stderr "ash: hash: " (first wds) ": invalid option\n") 2))
      (#t (%sh-hash-each wds 0)))))

(def %sh-hash-each
  (fn (self ws status)
    (if (null? ws)
      status
      (do
        (def name (first ws))
        (def w (if (sh-str-has-char? name #\/) (lit path) (%sh-command-where name)))
        (match
          ((null? w)
            (do (%stderr "ash: hash: " name ": not found\n") (self (rest ws) 1)))
          ((if (pair? w) (eq? (first w) (lit file)) ())
            (do
              (set! %sh-hashed
                (pair (pair name (rest w)) (%sh-table-without name %sh-hashed)))
              (self (rest ws) status)))
          (#t (self (rest ws) status)))))))

(def %sh-hash-write
  (fn (self rows)
    (unless (null? rows)
      (display (rest (first rows)))
      (newline)
      (self (rest rows)))))

(%sh-collect)
; --- The builtin table ------------------------------------------------------
;
; One table, so "is this a builtin" and "what runs it" cannot diverge: the
; names are the table's keys rather than a separate list a dispatch repeats.
; `.` and `source` are the same handler under two names.  A name is found by
; walking the table, so the builtins a loop runs most come first.
(def sh-builtin-table
  (list (pair "["      %sh-bracket)
        (pair "test"   %sh-test)
        (pair "echo"   %sh-echo)
        (pair "printf" %sh-printf)
        (pair ":"      %sh-true)
        (pair "true"   %sh-true)
        (pair "false"  %sh-false)
        (pair "read"   %sh-read)
        (pair "shift"  %sh-shift)
        (pair "set"    sh-set)
        (pair "local"  %sh-local)
        (pair "return" %sh-return)
        (pair "break"  %sh-break)
        (pair "continue" %sh-continue)
        (pair "cd"     %sh-cd)
        (pair "export" %sh-export-builtin)
        (pair "unset"  %sh-unset)
        (pair "exit"   %sh-exit)
        (pair "eval"   %sh-eval-builtin)
        (pair "."      %sh-source)
        (pair "command" %sh-command)
        (pair "getopts" %sh-getopts-builtin)
        (pair "pwd"    %sh-pwd)
        (pair "readonly" %sh-readonly-builtin)
        (pair "exec"   %sh-exec-builtin)
        (pair "trap"   %sh-trap-builtin)
        (pair "wait"   %sh-wait-builtin)
        (pair "type"   %sh-type)
        (pair "source" %sh-source)
        (pair "alias"  %sh-alias-builtin)
        (pair "unalias" %sh-unalias)
        (pair "hash"   %sh-hash)))

(def %sh-builtin?
  (fn (_ name) (not (null? (%sh-table-get name sh-builtin-table)))))

; A builtin under redirection: park the descriptors, run, put them back. The
; guard restores and re-raises, so a builtin that raises with fd 1 still on a
; file does not leave the shell writing there -- the way lib/x/sys/stream.x
; does it.
; The builtins whose redirections outlive them, named here rather than tested
; for inline, so a second one is a list entry rather than another branch.
(def %sh-keeps-redirs (list "exec"))

; RUN is the builtin's handler, which the dispatch has already found.
(def %sh-run-builtin-redir
  (fn (_ name run wds redirs)
    (match
      ((null? redirs) (run wds))
      ; Set up and never put back: that is the whole of what `exec > log`
      ; means.  See %sh-exec-builtin.
      ((%sh-word-in? name %sh-keeps-redirs) (%sh-run-redirected name run wds redirs))
      (#t (%sh-run-parked name run wds redirs (%sh-save-fds redirs))))))

(def %sh-run-redirected
  (fn (_ name run wds redirs)
    (match
      ((%sh-setup-redirs redirs) (run wds))
      (#t (%sh-redir-refused name)))))

; The builtin run with REDIRS made, and what they changed, PARKED, put back
; afterwards, on the way out of a raise too.
(def %sh-run-parked
  (fn (_ name run wds redirs parked)
    (guard (e (%sh-restored-raise parked e))
      (%sh-restored parked (%sh-run-redirected name run wds redirs)))))

(def %sh-restored
  (fn (_ parked status)
    (%sh-restore-fds parked)
    status))

(def %sh-restored-raise
  (fn (_ parked e)
    (%sh-restore-fds parked)
    (error e)))


; --- External command execution ---

; Whether NAME finds something that exists, when an exec of it has come back:
; the path itself, for a name holding a `/`, or else a file in a directory of
; PATH.  Something there that could not run -- no execute bit, a directory --
; is status 126, and nothing there 127, as POSIX has it and dash and bash
; answer.
(def %sh-command-exists?
  (fn (_ name)
    (if (sh-str-has-char? name #\/)
      (not (null? (sh-path-file-type name)))
      (%sh-path-has-file? name (%sh-split-char (%sh-var-value "PATH") #\:)))))

(def %sh-path-has-file?
  (fn (self name dirs)
    (match
      ((null? dirs) ())
      ((eq? (sh-path-file-type (string-append (%sh-dir-of (first dirs)) "/" name))
            (lit file))
        #t)
      (#t (self name (rest dirs))))))

(def %sh-run-external
  (fn (_ name wds redirs)
    (let ((pid (sh-fork)))
      (if (= pid 0)
        (do
          ; A fork that exists to BECOME another program: no trap of the
          ; script's can belong to it, and its 127 is not the shell exiting.
          (set! %sh-traps ())
          (%sh-in-child
            (fn (_)
              (if (not (%sh-setup-redirs redirs))
                ; Reported by the redirection itself; the program is not run.
                %sh-redir-status
                (do
                  (sh-exec name wds)
                  ; A diagnostic goes to stderr: on stdout it would be captured
                  ; by `x=$(nosuchcmd)` as the command's output and
                  ; `2>/dev/null` could not silence it. The redirections are
                  ; applied above, so a script that asked for 2>/dev/null gets
                  ; it.
                  (if (%sh-command-exists? name)
                    (do (%stderr "ash: " name ": Permission denied\n") 126)
                    (do (%stderr "ash: " name ": command not found\n") 127)))))))
        (sh-wait pid)))))
; --- Assignment handling ---

; The utilities whose arguments are assignments, so `export V=$(cmd)` reads the
; way `V=$(cmd)` does -- unsplit and unglobbed, whatever the value holds.
(def %sh-declaration-utilities (list "export" "readonly" "local"))

(def %sh-declaration?
  (fn (_ word) (%sh-word-in? word %sh-declaration-utilities)))

; --- A command name's facts --------------------------------------------------
;
; What a literal command name is -- the builtin it runs, and whether it is a
; declaration utility -- depends on its text alone, and the text of a tok-lit
; is the one string it expands to every time its command runs.  So its facts
; are asked the first time the token names a command, and kept after its text:
; (tok-lit TEXT (RUN . DECLARATION?)).
;
; The collect notes the token that names the command it is collecting
; (%sh-name-tok), and dispatch takes the builtin from its facts when the name
; it is handed is that token's own text, the same string.  Any
; other name is looked up: one an expansion made, or one whose note a command
; run while the words were expanded wrote over.
(def %sh-name-tok ())

(def %sh-lit-facts
  (fn (_ tok)
    (match
      ((null? (rest (rest tok))) (%sh-lit-keep-facts tok (first (rest tok))))
      (#t (first (rest (rest tok)))))))

(def %sh-lit-keep-facts
  (fn (_ tok text)
    (def facts (pair (%sh-table-get text sh-builtin-table) (%sh-declaration? text)))
    (set-rest! (rest tok) (list facts))
    facts))


; Where the word after this one stands.  `#t` is the leading run, where a word
; is an assignment while every word before it was one: `a=1 b=2 cmd x=3`
; assigns the first two and passes the third.  A declaration utility's name
; turns that into `decl`, which sticks: every argument of one is an assignment
; word however many plain names come first, so `export x y=$v` assigns y
; unsplit the way `y=$v` would.
(def %sh-next-assign?
  (fn (_ assign? tok val)
    (match
      (assign? (%sh-next-assign-from assign? tok val))
      ; A word past the leading run and no declaration's: the common case.
      (#t ()))))

(def %sh-next-assign-from
  (fn (_ assign? tok val)
    (match
      ((eq? assign? (lit decl)) (lit decl))
      ; A tok-lit holds no `=`, so it is no assignment.
      ((eq? (first tok) (lit tok-lit))
        (match ((rest (%sh-lit-facts tok)) (lit decl)) (#t ())))
      ((%tok-is-bare? tok)
        (match
          ((%is-assignment? val) #t)
          ((%sh-declaration? val) (lit decl))
          (#t ())))
      (#t ()))))

; A word that is a NAME and then `=`: a letter or underscore, then letters,
; digits and underscores.  Anything else ahead of the `=` makes the word a
; command -- `a-b=1` and `1x=5` run, and are not found -- as POSIX's grammar
; has it.
;
; One scan that stops at the first character a name cannot hold, and nothing
; built: every word in assignment position is asked, the first word of every
; command among them.  The character classes are written out, not asked of
; %sh-name-start? and %sh-name-char?, which would be a call per character.
(def %sh-assign-scan
  (fn (self word i n)
    (match
      ((fx<? i n)
        (match
          ; Below `A`: the `=` that ends the name, or a digit, which a name
          ; may hold but not begin with.
          ((fx<? (string-ref word i) #\A)
            (match
              ((= (string-ref word i) #\=) (fx<? 0 i))
              ((fx<? (string-ref word i) #\0) ())
              ((fx<? #\9 (string-ref word i)) ())
              ((fx<? 0 i) (self word (fx+ i 1) n))
              (#t ())))
          ; Above `Z`: an underscore, or a lower-case letter.
          ((fx<? #\Z (string-ref word i))
            (match
              ((= (string-ref word i) #\_) (self word (fx+ i 1) n))
              ((fx<? (string-ref word i) #\a) ())
              ((fx<? #\z (string-ref word i)) ())
              (#t (self word (fx+ i 1) n))))
          (#t (self word (fx+ i 1) n))))
      (#t ()))))

(def %is-assignment?
  (fn (_ word) (%sh-assign-scan word 0 (string-length word))))

; The leading assignment words, still tokens -- %sh-collect-words leaves them
; unexpanded -- and the command's expanded words after them.  Answers
; (pair assignments remaining).  A word that only expands to NAME=value is no
; assignment: `x='a=1'; $x` runs a command named a=1.
(def %sh-split-assignments
  (fn (self wds assigns)
    (if (if (null? wds) () (pair? (first wds)))
      (self (rest wds) (pair (first wds) assigns))
      (pair (reverse assigns) wds))))

; An assignment token, expanded now: after the command's other words, and after
; every assignment before it has been made (POSIX 2.9.1, steps 2 and 4), so
; `v=1 w=$v` sees v and `a=1 echo $a` does not.  Its value is not split or
; globbed, and a tilde after its `=` expands.
(def %sh-assignment-word
  (fn (_ tok) (first (%sh-expand-tok tok #t))))

; NAME=VALUE words as ordinary assignments: what a command with no command name
; does, and what a special builtin's prefix does.
(def %sh-apply-assignments
  (fn (self assigns)
    (unless (null? assigns)
      (do
        (def word (%sh-assignment-word (first assigns)))
        (%sh-var-set! (%sh-assignment-name word) (%sh-assignment-value word))
        (self (rest assigns))))))

; A prefix assignment on any other command is exported to it: the variable is
; in the environment for as long as the command runs, and %sh-restore-values
; puts it back where it was.
(def %sh-apply-exported
  (fn (self assigns)
    (unless (null? assigns)
      (do
        (def word (%sh-assignment-word (first assigns)))
        (def name (%sh-assignment-name word))
        (%sh-var-unset! name)
        (sh-setenv name (%sh-assignment-value word))
        (self (rest assigns))))))

(def %sh-assignment-value
  (fn (_ word)
    (do
      (def n (string-length word))
      (substring word (fx+ (%sh-first-eq word 0 n) 1) n))))

; The name before the first `=`, found by the same scan as the value after it.
(def %sh-assignment-name
  (fn (_ word)
    (do
      (def n (string-length word))
      (def e (%sh-first-eq word 0 n))
      (substring word 0 (if (fx<? e 0) n e)))))

; Where each named variable stands now, so that what a prefix assignment
; covered can be put back exactly: (NAME WHERE VALUE), WHERE being env, shell,
; or marked for a name exported with no value, and () for an unset name.
(def %sh-save-values
  (fn (self assigns saved)
    (if (null? assigns)
      saved
      (self (rest assigns)
            (pair (%sh-var-where
                    (%sh-assignment-name (%tok-word-val (first assigns))))
                  saved)))))

(def %sh-var-where
  (fn (_ name)
    (let ((shell (%sh-table-get name %sh-vars)))
      (match
        ((not (null? shell)) (list name (lit shell) shell))
        ((not (null? (sh-getenv name))) (list name (lit env) (sh-getenv name)))
        ((%sh-word-in? name %sh-export-marks) (list name (lit marked) ()))
        (#t (list name () ()))))))

(def %sh-restore-values
  (fn (self saved)
    (unless (null? saved)
      (%sh-var-put-back (first saved))
      (self (rest saved)))))

(def %sh-var-put-back
  (fn (_ row)
    (let ((name (first row))
          (where (first (rest row)))
          (value (first (rest (rest row)))))
      (%sh-var-unset! name)
      (match
        ((eq? where (lit shell)) (%sh-var-set! name value))
        ((eq? where (lit env)) (sh-setenv name value))
        ((eq? where (lit marked)) (%sh-var-export! name))
        (#t ())))))

; The builtins POSIX calls special.  A prefix assignment on one of them
; outlives the command; on anything else it covers that command only.
(def %sh-special-builtins
  (list ":" "." "break" "continue" "eval" "exec" "exit" "export"
        "readonly" "return" "set" "shift" "times" "trap" "unset"))

(def %sh-special-builtin?
  (fn (_ name) (%sh-word-in? name %sh-special-builtins)))
; --- Execute collected command ---

; Every arm of the dispatch below ended `(set! %sh-status status) status`, so
; that is one function and the dispatch is one `cond`.
(def %sh-set-status
  (fn (_ status) (set! %sh-status status) status))

; REDIRS made and then put back, answering whether all of them were made: what
; a command with no command name does with its redirections.  `> f` creates or
; empties f, and nothing it opens stays open.
(def %sh-redirs-made?
  (fn (_ redirs)
    (match
      ((null? redirs) #t)
      (#t (%sh-redirs-tried redirs (%sh-save-fds redirs))))))

(def %sh-redirs-tried
  (fn (_ redirs parked)
    (def made (%sh-setup-redirs redirs))
    (%sh-restore-fds parked)
    made))

; --- Sweeps ---
;
; x collects only when asked.  The prompt asks before each line (ash/repl.x),
; but a script run with -f is one evaluation, and so is a loop typed on one
; line, so the evaluator asks as well: once every %sh-sweep-every simple
; commands, while %sh-sweeps? is on.  ash/run's main turns it on for a session and a
; script; the suite leaves it off, so a case that counts objects counts what
; was allocated.
;
; A collect while a list of about 35,000 elements is alive dies in the engine,
; which marks a list one element deeper per C frame.  So the evaluation of a
; long script holds sweeps off until it ends (%sh-sweeps-held); a `for`
; list or parameters past that length are not held.
(def %sh-sweeps? ())
(def sh-sweeps! (fn (_ v) (set! %sh-sweeps? v)))
(def %sh-sweep-every 64)
(def %sh-sweep-left 64)
(def %sh-sweep-holds 0)
(def %sh-sweep-long 25000)

(def %sh-sweep-tick!
  (fn (_)
    (match
      ((fx<? 1 %sh-sweep-left) (set! %sh-sweep-left (fx+ %sh-sweep-left -1)))
      (#t
        (do
          (set! %sh-sweep-left %sh-sweep-every)
          (when (= %sh-sweep-holds 0) (%sh-collect)))))))

; THUNK's answer, with sweeps held off while it runs; a raise through it gives
; the hold back on its way out.
(def %sh-sweeps-held
  (fn (_ thunk)
    (do
      (set! %sh-sweep-holds (fx+ %sh-sweep-holds 1))
      (guard (e (do (set! %sh-sweep-holds (fx+ %sh-sweep-holds -1)) (error e)))
        (do
          (def r (thunk))
          (set! %sh-sweep-holds (fx+ %sh-sweep-holds -1))
          r)))))

; Whether L has more than N elements, walking no further than that.
(def %sh-list-longer?
  (fn (self l n)
    (match
      ((null? l) ())
      ((fx<? n 1) #t)
      (#t (self (rest l) (fx+ n -1))))))

(def %sh-run-cmd
  (fn (_ wds redirs)
    ; Already expanded, at extraction (%collect-cmd-tokens). Re-expanding here
    ; would expand a variable's value -- `X='$Y'; echo $X` would print $Y's
    ; contents rather than the two characters it holds.
    (match ((null? %sh-sweeps?) ()) (#t (%sh-sweep-tick!)))
    (def split (%sh-split-assignments wds ()))
    (match
      ((null? (rest split)) (%sh-run-nameless (first split) redirs))
      (#t (%sh-run-named (first split) (rest split) redirs)))))

; A command with no command name: bare assignments, redirections, or words
; that expanded to nothing.  Its redirections come first, and one that cannot
; be made fails the command before any assignment is made, the order POSIX
; gives and dash keeps.  The values it set are the shell's from here on, and
; its status is its last command substitution's, or 0 when it performed none.
(def %sh-run-nameless
  (fn (_ assigns redirs)
    (match
      ((%sh-redirs-made? redirs) (%sh-assign-all assigns))
      (#t (%sh-set-status %sh-redir-status)))))

(def %sh-assign-all
  (fn (_ assigns)
    (%sh-apply-assignments assigns)
    (%sh-set-status (match ((null? %sh-subst-status) 0) (#t %sh-subst-status)))))

(def %sh-run-named
  (fn (_ assigns remaining redirs)
    (match
      ((null? %sh-opt-xtrace) ())
      (#t (%stderr (sh-prompt "PS4") (%sh-join-args remaining) "\n")))
    (%sh-exit-on-error
     (%sh-set-status (%sh-run-scoped assigns remaining redirs)))))

; A prefix assignment covers one command: it is in the environment the command
; runs in, and the shell's own value comes back afterwards, whether the
; command returned or raised.  A special builtin keeps it instead, which is
; what POSIX asks and what makes `X=1 export Y=2` leave X set.
(def %sh-run-scoped
  (fn (_ assigns remaining redirs)
    (match
      ((null? assigns) (%sh-dispatch remaining redirs %sh-functions))
      (#t (%sh-run-assigned assigns remaining redirs)))))

(def %sh-run-assigned
  (fn (_ assigns remaining redirs)
    (if (%sh-special-builtin? (first remaining))
      (do
        (%sh-apply-assignments assigns)
        (%sh-dispatch remaining redirs %sh-functions))
      (do
        (def saved (%sh-save-values assigns ()))
        (%sh-apply-exported assigns)
        (guard (e (do (%sh-restore-values saved) (error e)))
          (do
            (def status (%sh-dispatch remaining redirs %sh-functions))
            (%sh-restore-values saved)
            status))))))

(def %sh-dispatch
  (fn (_ remaining redirs fns)
    (def name (first remaining))
    (def f (%sh-fn-lookup name fns))
    ; A function wins over a regular builtin and an external, and loses to a
    ; special builtin, the POSIX order.  FNS is which functions are in reach:
    ; `command` passes none, which is the whole of what it does differently.
    ; Redirections on a function call apply for the whole body, and the
    ; shell's own descriptors must survive it -- the same save/apply/restore a
    ; builtin gets.  A builtin is looked up once, and its handler handed on.
    (match
      ((%sh-fn-wins? name f) (%sh-run-fn-redir f (rest remaining) redirs))
      (#t (%sh-dispatch-builtin name (rest remaining) redirs)))))

(def %sh-dispatch-builtin
  (fn (_ name args redirs)
    (def run
      (match
        ((null? %sh-name-tok) (%sh-table-get name sh-builtin-table))
        ((same? name (first (rest %sh-name-tok)))
          (first (%sh-lit-facts %sh-name-tok)))
        (#t (%sh-table-get name sh-builtin-table))))
    (match
      ((null? run) (%sh-run-external name args redirs))
      (#t (%sh-run-builtin-redir name run args redirs)))))

; Whether a function found as F runs for NAME: it does unless NAME is a
; special builtin.  Only a name some function has is asked about the specials,
; and a name its token's facts say no builtin has is none of them (see
; %sh-dispatch-builtin for when the facts are NAME's).
(def %sh-fn-wins?
  (fn (_ name f)
    (match
      ((null? f) ())
      ((%sh-no-builtin? name) #t)
      ((%sh-special-builtin? name) ())
      (#t #t))))

(def %sh-no-builtin?
  (fn (_ name)
    (match
      ((null? %sh-name-tok) ())
      ((same? name (first (rest %sh-name-tok))) (null? (first (%sh-lit-facts %sh-name-tok))))
      (#t ()))))

; `set -e`: a failed command ends the shell, unless a condition is open.
(def %sh-exit-on-error
  (fn (_ status)
    (match ((%sh-should-exit? status) (sh-exit-shell status)) (#t status))))

; A function under redirection, on the %sh-run-builtin-redir pattern.  Same
; guard, same reason: a body that raises with fd 1 pointing at a file would
; leave the SHELL writing there.
(def %sh-run-fn-redir
  (fn (_ f wds redirs)
    (match
      ((null? redirs) (%sh-call-fn f wds))
      (#t (%sh-call-fn-redirected f wds redirs)))))

(def %sh-call-fn-redirected
  (fn (_ f wds redirs)
    (let ((parked (%sh-save-fds redirs)))
      (guard (e (do (%sh-restore-fds parked) (error e)))
        (let ((status (if (%sh-setup-redirs redirs)
                        (%sh-call-fn f wds)
                        %sh-redir-status)))
          (%sh-restore-fds parked)
          status)))))
; Save C pipe primitive before we shadow it

(def %sh-pipe-create sh-pipe)
; --- Forward declarations ---

(def %eval-list ())

(def %eval-command ())

(def %sh-pipe-chain ())

(def %skip-to-fi ())

(def %skip-to-done ())

(def %eval-while-body ())

(def %eval-until-body ())

(def %eval-for-body ())
; --- Compound command detection ---

(def %sh-compound-at?
  (fn (_ ts) (match ((null? ts) ()) (#t (%sh-compound-tok? (first ts))))))

; Whether TOK opens a compound command: a reserved word that is a key of
; %sh-compound-table, so the two cannot disagree, or a `(`, which opens a
; subshell and is punctuation rather than a word.
(def %sh-compound-tok?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-op)) (string=? (first (rest tok)) "("))
      ((null? (%tok-role tok)) ())
      ((null? (%sh-table-get (first (rest tok)) %sh-compound-table)) ())
      (#t #t))))

(def %collect-cmd-tokens ())

; Assignment position is the collector's to know -- a fact of where the word
; sits, not how it is spelt, decided on the raw token, before expansion, and
; never for a quoted one.  %sh-next-assign? carries it from word to word: the
; leading run of a command, and every argument of a declaration utility.
(set! %collect-cmd-tokens
  (fn (_ cur wds redirs assign?)
    (%sh-collect-words cur (first cur) wds redirs assign?)))

; The walk over the token list TS.  A word -- the common token -- is expanded
; and taken without a step of the cursor, which is set once, where the command
; ends (see %sh-collect-stop).
(def %sh-collect-words
  (fn (self cur ts wds redirs assign?)
    (match
      ((null? ts) (%sh-collect-stop cur ts wds redirs assign?))
      ; Every word after the first is an argument, reserved or not: a command
      ; already begun is not a place a reserved word is recognized (see
      ; %sh-mark-keywords).
      ((%tok-is-word? (first ts))
        (self cur (rest ts) (%sh-collect-word (first ts) wds assign?) redirs
          (%sh-next-assign? assign? (first ts) (%tok-word-val (first ts)))))
      (#t (%sh-collect-stop cur ts wds redirs assign?)))))

; WDS with the word TOK on it.  EXPANDED HERE, not in %sh-run-cmd, because this
; is the last place the token's QUOTING is still known.  The raw text stays
; raw: POSIX recognises reserved words before expansion, so a variable holding
; "then" must not become one.  The command's own leading assignments are the
; exception: they go on as tokens, quoting and all, and %sh-run-cmd expands
; each once the words after it are expanded and the assignments before it
; made.  A declaration utility's assignment is an argument, expanded here,
; unsplit.
(def %sh-collect-word
  (fn (_ tok wds assign?)
    (match
      (assign? (%sh-collect-assign-place tok wds assign?))
      (#t (%sh-push-fields (%sh-expand-tok tok ()) wds)))))

(def %sh-collect-assign-place
  (fn (_ tok wds assign?)
    (match
      ((%sh-assignment-tok? tok)
        (match
          ((eq? assign? #t) (pair tok wds))
          (#t (%sh-push-fields (%sh-expand-tok tok #t) wds))))
      ; The word that names the command: a literal one is noted for dispatch
      ; (see %sh-name-tok).
      ((eq? assign? #t)
        (match
          ((eq? (first tok) (lit tok-lit)) (%sh-collect-name tok wds))
          (#t (%sh-push-fields (%sh-expand-tok tok ()) wds))))
      (#t (%sh-push-fields (%sh-expand-tok tok ()) wds)))))

(def %sh-collect-name
  (fn (_ tok wds)
    (set! %sh-name-tok tok)
    (%sh-push-fields (list (first (rest tok))) wds)))

(def %sh-assignment-tok?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-word)) (%is-assignment? (first (rest tok))))
      (#t ()))))

; Where the words stop: a redirection is read from the token list, and the walk
; goes on after it; anything else ends the command, which runs with the cursor
; set on the token that ended it.  The cursor is written that once: a write
; through the platform's pair setter costs more than reading a redirection.
(def %sh-collect-stop
  (fn (_ cur ts wds redirs assign?)
    (match
      ((null? ts) (%sh-collect-end cur ts wds redirs))
      ((%tok-is-io? (first ts)) (%sh-collect-io cur ts wds redirs assign?))
      (#t (%sh-collect-op cur ts wds redirs assign? (%redir-op? (first ts)))))))

; At an operator: a redirection's is read, target and all, and the walk goes
; on after it; any other ends the command.
(def %sh-collect-op
  (fn (_ cur ts wds redirs assign? rop)
    (match
      ((null? rop) (%sh-collect-end cur ts wds redirs))
      (#t (%sh-collect-redir cur (rest ts) wds redirs assign? rop
            (%default-fd rop))))))

; `2>err`: the descriptor number the tokenizer found against the operator,
; which comes next.
(def %sh-collect-io
  (fn (_ cur ts wds redirs assign?)
    (%sh-collect-io-op cur ts wds redirs assign?
      (match ((null? (rest ts)) ()) (#t (%redir-op? (first (rest ts))))))))

(def %sh-collect-io-op
  (fn (_ cur ts wds redirs assign? rop)
    (match
      ((null? rop) (error "parse error: redirect without operator"))
      (#t (%sh-collect-redir cur (rest (rest ts)) wds redirs assign? rop
            (%sh-digits-int (%tok-word-val (first ts))))))))

; The redirection ROP onto FD whose target starts TS, and the walk on after it.
; NOT SPLIT.  `> $f` with two fields in $f is an ambiguous redirect in POSIX,
; not two files; taking the unsplit reading keeps the common case right and
; the pathological one harmless.
(def %sh-collect-redir
  (fn (_ cur ts wds redirs assign? rop fd)
    (%sh-collect-past cur ts wds (pair (%sh-redir-at ts rop fd) redirs) assign?)))

; The walk on past the target at the head of TS, which %sh-redir-at has read.
(def %sh-collect-past
  (fn (_ cur ts wds redirs assign?)
    (%sh-collect-words cur (rest ts) wds redirs assign?)))

; The command's end: the cursor set, once, on TS, the token that ended it.
(def %sh-collect-end
  (fn (_ cur ts wds redirs)
    (set-first! cur ts)
    (%sh-run-cmd (reverse wds) (reverse redirs))))

; A command's words are expanded as they are collected, so this is where the
; command's substitutions start to count.
(def %eval-simple-cmd
  (fn (_ cur)
    (set! %sh-subst-status ())
    (%collect-cmd-tokens cur () () #t)))
; --- Compound commands: parse structure, evaluate directly ---
;
; A construct's own words -- `then`, `do`, `in`, `done` -- are read from the
; token list, and the cursor is written once for each, past the newlines
; around it: a cursor step is a write through the platform's pair setter,
; which costs more than the rest of a word's turn.

; TS past the newlines at its head.
(def %sh-past-newlines
  (fn (self ts)
    (match
      ((null? ts) ts)
      ((eq? (first (first ts)) (lit tok-newline)) (self (rest ts)))
      (#t ts))))

; Past the newlines at the cursor and the word WORD there, which is a parse
; error when it is not.  An opener -- `then`, `do`, `in`, a list after it --
; is taken with the newlines after it as well.
(def %sh-take-word!
  (fn (_ cur word) (%sh-take-at cur (%sh-past-newlines (first cur)) word ())))

(def %sh-take-opener!
  (fn (_ cur word) (%sh-take-at cur (%sh-past-newlines (first cur)) word #t)))

(def %sh-take-at
  (fn (_ cur ts word opener?)
    (match
      ((null? ts) (%sh-expected word))
      ((%tok-spells? (first ts) word)
        (set-first! cur
          (match (opener? (%sh-past-newlines (rest ts))) (#t (rest ts)))))
      (#t (%sh-expected word)))))

; The word WORD past the newlines at the cursor, asked about and left there.
(def %sh-check-word
  (fn (_ cur word) (%sh-check-word-at (%sh-past-newlines (first cur)) word)))

(def %sh-check-word-at
  (fn (_ ts word)
    (match
      ((null? ts) (%sh-expected word))
      ((%tok-spells? (first ts) word) #t)
      (#t (%sh-expected word)))))

; if cond; then body [elif cond; then body]... [else body] fi
;
; A CONDITION, so `set -e` must not fire on it -- `if false; then` and
; `while test ...` run commands whose failure is the point.
(def %eval-if
  (fn (_ cur)
    (set-first! cur (%sh-past-newlines (rest (first cur))))
    (%sh-if-then cur (%sh-in-condition (fn (_) (%eval-list cur))))))

; After a condition that answered STATUS: its `then`, and the branch STATUS
; picks.  A false one's body is skipped to the elif, else or fi after it.
(def %sh-if-then
  (fn (_ cur status)
    (%sh-take-opener! cur "then")
    (match
      ((= status 0) (%sh-if-ran cur (%eval-list cur)))
      (#t (%sh-elif-at cur (%sh-skip-block-walk (first cur) 0 %sh-elif-else-fi?))))))

(def %sh-if-ran
  (fn (_ cur result)
    (%skip-to-fi cur 0)
    (set! %sh-status result)
    result))

; At TS, the elif, else or fi a false branch was skipped to, or the end of the
; input.
(def %sh-elif-at
  (fn (_ cur ts)
    (match
      ((null? ts) (%sh-eof-in cur ts "if"))
      ((%tok-spells? (first ts) "elif") (%sh-elif cur (rest ts)))
      ((%tok-spells? (first ts) "else") (%sh-else cur (rest ts)))
      (#t (%sh-if-none-ran cur (rest ts))))))

(def %sh-elif
  (fn (_ cur ts)
    (set-first! cur (%sh-past-newlines ts))
    (%sh-if-then cur (%sh-in-condition (fn (_) (%eval-list cur))))))

(def %sh-else
  (fn (_ cur ts)
    (set-first! cur (%sh-past-newlines ts))
    (%sh-else-ran cur (%eval-list cur))))

(def %sh-else-ran
  (fn (_ cur result)
    (%sh-take-word! cur "fi")
    (set! %sh-status result)
    result))

(def %sh-if-none-ran
  (fn (_ cur ts)
    (set-first! cur ts)
    (set! %sh-status 0)
    0))

; Out of input inside WHAT: a parse error, with the cursor at the end.
(def %sh-eof-in
  (fn (_ cur ts what)
    (set-first! cur ts)
    (error (string-append "parse error: unexpected EOF in " what))))

(%sh-collect)
; --- Skipping a balanced token run -------------------------------------------
;
; One walk serves every skipper: through the tokens keeping a nesting count,
; to the first DEPTH-0 token the caller's STOP? takes.  What the skippers
; differ in is which token stops them, whether they take it, and whether
; running out of input is an error.
;
; %sh-skip-block leaves the cursor ON the stopping token and answers it, or
; nil if the input ran out.  A false branch of an `if` is walked without the
; cursor: %sh-elif-at looks at the word it stopped at and writes the cursor
; once, past it.
(def %sh-word-is?
  (fn (_ tok w)
    (match
      ((null? (%tok-role tok)) ())
      (#t (string=? (first (rest tok)) w)))))

(def %sh-word-among?
  (fn (_ tok words)
    (match
      ((null? (%tok-role tok)) ())
      (#t (%sh-word-in? (first (rest tok)) words)))))

; The nesting a token contributes.  Floored by the caller, so a stray closer in
; malformed input cannot drive the count negative and swallow the rest.
(def %sh-nest-delta
  (fn (_ tok) (%sh-role-delta (%tok-role tok))))

; The walk goes over the token list and sets the cursor once, where it stops,
; and not at all when it stops where it started, as it does on the `fi` after
; a branch that ran: a cursor step is a write through the platform's pair
; setter, and costs more than the rest of a token's turn.  The depth is a count
; the walk keeps, never nil, so it steps on the integer doors.
(def %sh-skip-block
  (fn (_ cur depth stop?)
    (def ts (%sh-skip-block-walk (first cur) depth stop?))
    (match ((same? ts (first cur)) ()) (#t (set-first! cur ts)))
    (match ((null? ts) ()) (#t (first ts)))))

(def %sh-skip-block-walk
  (fn (self ts depth stop?)
    (match
      ((null? ts) ts)
      ((if (= depth 0) (stop? (first ts)) ()) ts)
      (#t (self (rest ts)
                (%sh-floored (fx+ depth (%sh-nest-delta (first ts)))) stop?)))))

; A depth that malformed input cannot drive below zero.
(def %sh-floored
  (fn (_ d) (match ((fx<? d 0) 0) (#t d))))

; Skip to a depth-0 stop token and TAKE it, the cursor written once, past it.
; WHAT names the construct for the error when the input runs out first.
(def %sh-skip-past
  (fn (_ cur stop? what) (%sh-skip-past-from cur (first cur) stop? what)))

(def %sh-skip-past-from
  (fn (_ cur ts stop? what)
    (%sh-past-stop cur (%sh-skip-block-walk ts 0 stop?) what)))

(def %sh-past-stop
  (fn (_ cur ts what)
    (match
      ((null? ts) (%sh-eof-in cur ts what))
      (#t (set-first! cur (rest ts))))))

; The same, but running out of input is simply the end -- what the case
; skippers have always done.
(def %sh-skip-past-or-end
  (fn (_ cur stop?)
    (set-first! cur (%sh-past-or-end (%sh-skip-block-walk (first cur) 0 stop?)))))

(def %sh-past-or-end
  (fn (_ ts) (match ((null? ts) ts) (#t (rest ts)))))

; A false branch's body ends at the elif, else or fi after it.  Taking the
; `fi` with the body would make `if false; then echo yes; fi` a parse error.
(def %sh-elif-else-fi (list "elif" "else" "fi"))

(def %sh-elif-else-fi?
  (fn (_ tok) (%sh-word-among? tok %sh-elif-else-fi)))

(def %sh-fi? (fn (_ tok) (%sh-word-is? tok "fi")))

; Skip to matching fi (after we evaluated the true branch)
(set! %skip-to-fi
  (fn (_ cur depth) (%sh-skip-past cur %sh-fi? "if")))
; --- One iteration, under the loop-control guard ----------------------------
;
; Answers (pair HOW status): HOW is `ran` when the body reached its `done`,
; `break` or `continue` when a signal aimed at THIS loop cut it short.  A
; signal aimed further out -- `break 2` from an inner loop -- passes through
; with one taken off its count, and only while there is an outer loop to take
; it: a count deeper than the nesting stops at the outermost, which is
; /bin/sh's answer too.  Anything that is not a loop signal is re-raised
; untouched, `return` included.
(def %sh-loop-signals
  (list (pair "%sh-break" (lit break)) (pair "%sh-continue" (lit continue))))

(def %sh-loop-signal-label
  (fn (_ e)
    (if (atom? e) (%sh-table-get (symbol->str e) %sh-loop-signals) ())))

(def %sh-loop-catch
  (fn (_ e)
    (let ((label (%sh-loop-signal-label e)))
      (if (null? label)
        (error e)
        (if (and (> %sh-loop-level 1) (> %sh-loop-depth 0))
          (do (set! %sh-loop-level (- %sh-loop-level 1)) (error e))
          (pair label %sh-loop-status))))))

(def %sh-run-loop-body
  (fn (_ cur) (%sh-loop-body-run (fn (_) (%eval-list cur)))))

; One time round a body, RUN, under the loop-control guard.
(def %sh-loop-body-run
  (fn (_ run)
    (set! %sh-loop-depth (fx+ %sh-loop-depth 1))
    (guard (e (%sh-loop-raised e))
      (%sh-loop-ran (run)))))

(def %sh-loop-ran
  (fn (_ result)
    (set! %sh-loop-depth (fx+ %sh-loop-depth -1))
    (pair (lit ran) result)))

(def %sh-loop-raised
  (fn (_ e)
    (set! %sh-loop-depth (fx+ %sh-loop-depth -1))
    (%sh-loop-catch e)))

; while cond; do body; done
; until cond; do body; done, which goes round while its condition fails
;
; SAVED is the loop past its opening word, where each time round starts, and
; LAST the status of the body that ran last.  A loop answers LAST, or 0 when
; its body never ran: the status of the last command it ran of its own, not
; of the condition that ended it (POSIX, and ash's evalloop).
(def %eval-while
  (fn (_ cur) (%sh-eval-loop cur (%sh-read-loop (first cur)) %eval-while-body)))

(set! %eval-while-body
  (fn (_ cur saved last)
    (set-first! cur saved)
    (%sh-loop-test cur saved last %eval-while-body
      (= (%sh-in-condition (fn (_) (%eval-list cur))) 0))))

(def %eval-until
  (fn (_ cur) (%sh-eval-loop cur (%sh-read-loop (first cur)) %eval-until-body)))

; The loop at the cursor, R its read (see %sh-read-loop): its node runs, and
; the cursor is left past its `done`.  A loop that reads otherwise is walked
; over its tokens by WALK, from its start.
(def %sh-eval-loop
  (fn (_ cur r walk)
    (match
      ((null? r) (walk cur (rest (first cur)) 0))
      (#t (%sh-loop-ended cur (rest r) (%sh-run-loop (first r)))))))

(def %sh-loop-ended
  (fn (_ cur end status)
    (%sh-cursor-to! cur end)
    status))

(set! %eval-until-body
  (fn (_ cur saved last)
    (set-first! cur saved)
    (%sh-loop-test cur saved last %eval-until-body
      (not (= (%sh-in-condition (fn (_) (%eval-list cur))) 0)))))

; After the condition: its `do`, then the body when RUN? says so and AGAIN,
; the loop's own step, after it; else past the loop's `done`.
(def %sh-loop-test
  (fn (_ cur saved last again run?)
    (%sh-take-opener! cur "do")
    (match
      (run? (%sh-loop-went cur saved again (%sh-run-loop-body cur)))
      (#t (%sh-loop-over cur last)))))

; R is how the body ended, and its status.  One that ran stopped at its
; `done`, which is checked and left, as the loop goes round from its start.
; One cut short by `continue` or `break` is somewhere inside, so the loop is
; walked from its start past its `done`, the same balanced skip a false
; condition's body takes; `break` ends the loop there.
(def %sh-loop-went
  (fn (_ cur saved again r)
    (match
      ((eq? (first r) (lit ran)) (%sh-loop-again cur saved again (rest r)))
      ((eq? (first r) (lit break)) (%sh-loop-broke cur saved r))
      (#t (%sh-loop-continued cur saved again (rest r))))))

(def %sh-loop-again
  (fn (_ cur saved again last)
    (%sh-check-word cur "done")
    (again cur saved last)))

(def %sh-loop-continued
  (fn (_ cur saved again last)
    (%sh-skip-past-from cur saved %sh-done? "while")
    (again cur saved last)))

(def %sh-loop-broke
  (fn (_ cur start r)
    (%sh-skip-past-from cur start %sh-done? "while")
    (set! %sh-status (rest r))
    (rest r)))

(def %sh-loop-over
  (fn (_ cur last)
    (%skip-to-done cur 0)
    (set! %sh-status last)
    last))

(def %sh-done? (fn (_ tok) (%sh-word-is? tok "done")))

; Skip to matching done
(set! %skip-to-done
  (fn (_ cur depth) (%sh-skip-past cur %sh-done? "while")))

; for var [in words...]; do body; done
;
; The words are read from the token list, and the cursor is first written
; where the body starts.
(def %eval-for
  (fn (_ cur) (%sh-eval-for cur (%sh-read-for (first cur)))))

; The loop at the cursor, R its read (see %sh-read-for), as %sh-eval-loop.
(def %sh-eval-for
  (fn (_ cur r)
    (match
      ((null? r) (%sh-for-at cur (%sh-past-newlines (rest (first cur)))))
      (#t (%sh-loop-ended cur (rest r) (%sh-run-for (first r)))))))

; TS stands on the loop's variable.
(def %sh-for-at
  (fn (_ cur ts)
    (match
      ((null? ts) (%sh-for-refused cur ts "parse error: for without variable"))
      ((%sh-name? (%tok-word-val (first ts)))
        (%sh-for-list cur (%tok-word-val (first ts)) (%sh-past-newlines (rest ts))))
      (#t (%sh-for-refused cur ts
            (string-append "parse error: bad for loop variable "
                           (%tok-word-val (first ts))))))))

(def %sh-for-refused
  (fn (_ cur ts message)
    (set-first! cur ts)
    (error message)))

; No `in` means the positional parameters as they stand when the loop starts:
; `for i; do` is `for i in "$@"; do`.  A `set --` in the body rebinds %sh-args
; and leaves this list alone.
(def %sh-for-list
  (fn (_ cur var ts)
    (match
      ((null? ts) (%sh-for-do cur var %sh-args ts))
      ((%tok-spells? (first ts) "in") (%sh-for-words cur var (rest ts) ()))
      (#t (%sh-for-do cur var %sh-args ts)))))

; The words of the list, to the newline or `;` that ends it, each expanded as
; it is reached and SPLICED, which is what makes `for f in $(cat list)` go
; round once a line rather than once over the whole file.
(def %sh-for-words
  (fn (self cur var ts ws)
    (match
      ((%sh-for-list-end? ts) (%sh-for-do cur var (reverse ws) ts))
      (#t (self cur var (rest ts)
                (%sh-push-fields (%sh-expand-tok (first ts) ()) ws))))))

(def %sh-for-list-end?
  (fn (_ ts)
    (match
      ((null? ts) #t)
      ((%tok-is-newline? (first ts)) #t)
      (#t (%tok-is-op? (first ts) ";")))))

; Past the newlines and the `;` that end the list, and the `do`, to the body.
(def %sh-for-do
  (fn (_ cur var words ts)
    (%sh-for-do-at cur var words (%sh-past-semicolon (%sh-past-newlines ts)))))

(def %sh-past-semicolon
  (fn (_ ts)
    (match
      ((null? ts) ts)
      ((%tok-is-op? (first ts) ";") (%sh-past-newlines (rest ts)))
      (#t ts))))

(def %sh-for-do-at
  (fn (_ cur var words ts)
    (%sh-check-word-at ts "do")
    (%eval-for-body cur var words (%sh-past-newlines (rest ts)))))

; Once round for each of WORDS.  No words is no iterations, and the body is
; still to be stepped over, from BODY-START, where it starts.
(set! %eval-for-body
  (fn (_ cur var words body-start)
    (match
      ((null? words) (%sh-for-none cur body-start))
      (#t (%sh-for-each cur var words body-start)))))

(def %sh-for-none
  (fn (_ cur body-start)
    (%sh-skip-past-from cur body-start %sh-done? "while")
    (set! %sh-status 0)
    0))

(def %sh-for-each
  (fn (_ cur var words body-start)
    (%sh-var-set! var (first words))
    (set-first! cur body-start)
    (%sh-for-went cur var (rest words) body-start (%sh-run-loop-body cur))))

; R is how the body ended, as in %sh-loop-went, and MORE the words left.  The
; `done` a body that ran stopped at is taken after the last word, and only
; checked before the others, as the next time round starts at BODY-START.  The
; loop answers the status of its last time round (POSIX, and ash's evalfor).
(def %sh-for-went
  (fn (_ cur var more body-start r)
    (match
      ((eq? (first r) (lit break)) (%sh-loop-broke cur body-start r))
      ((eq? (first r) (lit ran)) (%sh-for-ran cur var more body-start (rest r)))
      (#t (%sh-for-continued cur var more body-start (rest r))))))

(def %sh-for-ran
  (fn (_ cur var more body-start last)
    (match
      ((null? more) (%sh-for-last cur last))
      (#t (%sh-for-next cur var more body-start)))))

(def %sh-for-next
  (fn (_ cur var more body-start)
    (%sh-check-word cur "done")
    (%eval-for-body cur var more body-start)))

(def %sh-for-last
  (fn (_ cur last)
    (%sh-take-word! cur "done")
    (set! %sh-status last)
    last))

(def %sh-for-continued
  (fn (_ cur var more body-start last)
    (%sh-skip-past-from cur body-start %sh-done? "while")
    (match
      ((null? more) (%sh-for-over last))
      (#t (%eval-for-body cur var more body-start)))))

(def %sh-for-over
  (fn (_ last)
    (set! %sh-status last)
    last))
; case WORD in PATTERN[|PATTERN]...) BODY;; ... esac

; case patterns are globs, matched with %sh-glob-match -- `a*)`, `*.txt)`,
; `[abc])`. This is pattern matching, not pathname expansion: it answers "does
; this word look like that", which is what `case` needs; filename globbing is a
; separate feature. Supported: `*` (any run, including empty), `?` (one
; character), `[abc]`, `[a-z]`, `[!abc]` / `[^abc]` negation, and `\` escaping
; any of them. An unterminated `[` is a literal `[`.

; POSIX's named classes, `[:alpha:]` and the rest, inside a bracket
; expression: `[[:digit:]]` is one digit, `[[:alpha:]_]` a letter or an
; underscore.  The locale is C's, so the classes are ASCII's.  A name that is
; not one of the twelve matches nothing.
(def %sh-char-class?
  (fn (_ name c)
    (match
      ((string=? name "alpha") (%sh-name-start-letter? c))
      ((string=? name "digit") (sh-digit? c))
      ((string=? name "alnum") (match ((sh-digit? c) #t) (#t (%sh-name-start-letter? c))))
      ((string=? name "upper") (match ((fx<? c #\A) ()) (#t (not (fx<? #\Z c)))))
      ((string=? name "lower") (match ((fx<? c #\a) ()) (#t (not (fx<? #\z c)))))
      ((string=? name "space")
        (match ((= c #\space) #t) ((fx<? c 9) ()) (#t (not (fx<? 13 c)))))
      ((string=? name "blank") (match ((= c #\space) #t) (#t (= c 9))))
      ((string=? name "print") (match ((fx<? c 32) ()) (#t (fx<? c 127))))
      ((string=? name "graph") (match ((fx<? c 33) ()) (#t (fx<? c 127))))
      ((string=? name "cntrl") (match ((fx<? c 32) #t) (#t (= c 127))))
      ((string=? name "punct")
        (match
          ((fx<? c 33) ())
          ((fx<? 126 c) ())
          ((sh-digit? c) ())
          (#t (not (%sh-name-start-letter? c)))))
      ((string=? name "xdigit")
        (match
          ((sh-digit? c) #t)
          ((fx<? c #\A) ())
          ((fx<? c #\G) #t)
          ((fx<? c #\a) ())
          (#t (fx<? c #\g))))
      (#t ()))))

; A letter, and only a letter: %sh-name-start? takes the underscore as well.
(def %sh-name-start-letter?
  (fn (_ c) (match ((= c #\_) ()) (#t (%sh-name-start? c)))))

; Where the `[:name:]` opened at I ends: the index just past its `:]`, or -1
; when there is none, which leaves the `[` an ordinary character.
(def %sh-glob-named-end
  (fn (self pat j hi)
    (match
      ((fx<? hi (fx+ j 2)) -1)
      ((match ((= (string-ref pat j) #\:) (= (string-ref pat (fx+ j 1)) #\])) (#t ()))
        (fx+ j 2))
      (#t (self pat (fx+ j 1) hi)))))

; A member of a class at I, and the index just past it.  A backslash makes the
; character after it the member, itself and nothing else: `[a\]]` holds `]`,
; and `[a\-z]` a literal `-` rather than the range `a` to `z`.
(def %sh-glob-escaped-at?
  (fn (_ pat i hi)
    (match ((= (string-ref pat i) #\\) (fx<? (fx+ i 1) hi)) (#t ()))))

(def %sh-glob-member-at
  (fn (_ pat i hi)
    (match
      ((%sh-glob-escaped-at? pat i hi) (string-ref pat (fx+ i 1)))
      (#t (string-ref pat i)))))

(def %sh-glob-member-end
  (fn (_ pat i hi)
    (match ((%sh-glob-escaped-at? pat i hi) (fx+ i 2)) (#t (fx+ i 1)))))

; The character-class helpers, taking the class body as the half-open range
; [lo, hi) -- lo just after the `[`, hi at the `]`.  Each member is tested as
; the scan reaches it, on the integer doors.
(def %sh-glob-class-scan
  (fn (self pat i hi c)
    (match
      ((fx<? i hi) (%sh-glob-class-at pat i hi c (%sh-glob-named-at pat i hi)))
      (#t ()))))

; Where a named class `[:name:]` opening at I ends, or -1 when none opens there.
(def %sh-glob-named-at
  (fn (_ pat i hi)
    (match
      ((fx<? (fx+ i 1) hi)
        (match
          ((= (string-ref pat i) #\[)
            (match
              ((= (string-ref pat (fx+ i 1)) #\:)
                (%sh-glob-named-end pat (fx+ i 2) hi))
              (#t -1)))
          (#t -1)))
      (#t -1))))

; The member at I, or the named class there ending at E: the name sits
; between the colons.
(def %sh-glob-class-at
  (fn (_ pat i hi c e)
    (match
      ((fx<? 0 e)
        (match
          ((%sh-char-class? (substring pat (fx+ i 2) (fx+ e -2)) c) #t)
          (#t (%sh-glob-class-scan pat e hi c))))
      (#t (%sh-glob-member-test pat hi c (%sh-glob-member-at pat i hi)
                                (%sh-glob-member-end pat i hi))))))

; The member LO, which ends at AFTER.  A range `a-b` needs its closing member
; inside the class.
(def %sh-glob-member-test
  (fn (_ pat hi c lo after)
    (match
      ((%sh-glob-range-at? pat after hi)
        (%sh-glob-range-test pat hi c lo (fx+ after 1)))
      ((= c lo) #t)
      (#t (%sh-glob-class-scan pat after hi c)))))

(def %sh-glob-range-at?
  (fn (_ pat after hi)
    (match ((fx<? (fx+ after 1) hi) (= (string-ref pat after) #\-)) (#t ()))))

; The range from LO to the member at J.
(def %sh-glob-range-test
  (fn (_ pat hi c lo j)
    (match
      ((fx<? c lo) (%sh-glob-class-scan pat (%sh-glob-member-end pat j hi) hi c))
      ((fx<? (%sh-glob-member-at pat j hi) c)
        (%sh-glob-class-scan pat (%sh-glob-member-end pat j hi) hi c))
      (#t #t))))

(def %sh-glob-class-match?
  (fn (_ pat lo hi s si)
    (match
      ((%sh-glob-negated? pat lo hi)
        (match
          ((%sh-glob-class-scan pat (fx+ lo 1) hi (string-ref s si)) ())
          (#t #t)))
      ((%sh-glob-class-scan pat lo hi (string-ref s si)) #t)
      (#t ()))))

(def %sh-glob-negated?
  (fn (_ pat lo hi)
    (match
      ((fx<? lo hi)
        (match
          ((= (string-ref pat lo) #\!) #t)
          ((= (string-ref pat lo) #\^) #t)
          (#t ())))
      (#t ()))))

; The index of the `]` closing a class opened at I, or -1.  A `!`/`^` and then
; a `]` immediately after the opening bracket are both literal, and a named
; class inside is stepped over whole, its own `]` being no end of this one.
(def %sh-glob-class-end
  (fn (_ pat i pn)
    (def start (%sh-glob-class-start pat (%sh-glob-past-negation pat i pn) pn))
    (%sh-glob-class-scan-end pat start pn)))

(def %sh-glob-past-negation
  (fn (_ pat i pn)
    (match
      ((fx<? i pn)
        (match
          ((= (string-ref pat i) #\!) (fx+ i 1))
          ((= (string-ref pat i) #\^) (fx+ i 1))
          (#t i)))
      (#t i))))

(def %sh-glob-class-start
  (fn (_ pat a pn)
    (match
      ((fx<? a pn) (match ((= (string-ref pat a) #\]) (fx+ a 1)) (#t a)))
      (#t a))))

(def %sh-glob-class-scan-end
  (fn (self pat j pn)
    (match
      ((fx<? j pn)
        (match
          ; An escaped character is a member, a `]` included, so it closes
          ; nothing.
          ((%sh-glob-escaped-at? pat j pn) (self pat (fx+ j 2) pn))
          ((= (string-ref pat j) #\]) j)
          ((= (string-ref pat j) #\[) (self pat (%sh-glob-past-named pat j pn) pn))
          (#t (self pat (fx+ j 1) pn))))
      (#t -1))))

; Past the `[` at J: past the whole of a named class that opens there, whose
; own `]` ends nothing, or else past the `[` alone.
(def %sh-glob-past-named
  (fn (_ pat j pn)
    (match
      ((fx<? (fx+ j 1) pn)
        (match
          ((= (string-ref pat (fx+ j 1)) #\:)
            (%sh-glob-named-or-next (%sh-glob-named-end pat (fx+ j 2) pn) j))
          (#t (fx+ j 1))))
      (#t (fx+ j 1)))))

(def %sh-glob-named-or-next
  (fn (_ e j) (match ((fx<? 0 e) e) (#t (fx+ j 1)))))

(def %sh-glob-at ())
(def %sh-glob-star ())

; `*` -- try the rest of the pattern at every position from here to the end.
(set! %sh-glob-star
  (fn (self pat pi pn s si sn)
    (match
      ((%sh-glob-at pat pi pn s si sn) #t)
      ((fx<? si sn) (self pat pi pn s (fx+ si 1) sn))
      (#t ()))))

; Every character of every comparison comes through here -- a case pattern, a
; `${x#pat}`, a directory entry being globbed -- so the path an ordinary
; character takes is matches and the integer doors, nothing else: no `let`,
; no `and`, no `<` or `+`, each of which costs objects on every step.  The
; indices are integers throughout, which is what the doors need.
(set! %sh-glob-at
  (fn (self pat pi pn s si sn)
    (match
      ((fx<? pi pn)
        (match
          ((= (string-ref pat pi) #\*)
            (%sh-glob-star pat (fx+ pi 1) pn s si sn))
          ((= (string-ref pat pi) #\?)
            (match ((fx<? si sn) (self pat (fx+ pi 1) pn s (fx+ si 1) sn))
                   (#t ())))
          ((= (string-ref pat pi) #\[)
            (%sh-glob-bracket pat pi pn s si sn
                              (%sh-glob-class-end pat (fx+ pi 1) pn)))
          ; A backslash makes the next character itself.  A trailing one --
          ; which only an expansion's value can leave in a pattern -- escapes
          ; nothing, and the pattern matches nothing, as in dash and bash.
          ((= (string-ref pat pi) #\\)
            (match
              ((fx<? (fx+ pi 1) pn)
                (match
                  ((fx<? si sn)
                    (match
                      ((= (string-ref pat (fx+ pi 1)) (string-ref s si))
                        (self pat (fx+ pi 2) pn s (fx+ si 1) sn))
                      (#t ())))
                  (#t ())))
              (#t ())))
          ((fx<? si sn)
            (match
              ((= (string-ref pat pi) (string-ref s si))
                (self pat (fx+ pi 1) pn s (fx+ si 1) sn))
              (#t ())))
          (#t ())))
      ; Pattern exhausted: a match only if the word is exhausted too.
      ((fx<? si sn) ())
      (#t #t))))

; The `[` at PI, whose class closes at E -- or, when E is -1, a `[` nothing
; closes, which is an ordinary character.
(def %sh-glob-bracket
  (fn (_ pat pi pn s si sn e)
    (match
      ((fx<? si sn)
        (match
          ((fx<? e 0)
            (match
              ((= (string-ref s si) #\[)
                (%sh-glob-at pat (fx+ pi 1) pn s (fx+ si 1) sn))
              (#t ())))
          ((%sh-glob-class-match? pat (fx+ pi 1) e s si)
            (%sh-glob-at pat (fx+ e 1) pn s (fx+ si 1) sn))
          (#t ())))
      (#t ()))))

(def %sh-pattern-match?
  (fn (_ pat word)
    (%sh-glob-at pat 0 (string-length pat) word 0 (string-length word))))

; Each pattern is expanded when its turn comes, and the first that matches
; ends it: in `a|$(cmd))` the substitution runs only when `a` did not match.
(def %case-match?
  (fn (self pats word)
    (match
      ((null? pats) ())
      ((%sh-pattern-match? (%sh-expand-pattern (first pats)) word) #t)
      (#t (self (rest pats) word)))))

; The clauses are read from the token list, and the cursor is written where a
; matching clause's body starts and where the case ends.
(def %eval-case
  (fn (_ cur) (%sh-case-subject cur (rest (first cur)))))

; TS stands on the SUBJECT, which is expanded without field splitting (POSIX).
(def %sh-case-subject
  (fn (_ cur ts)
    (match
      ((null? ts) (%sh-case-refused cur ts "parse error: case without a word"))
      (#t (%sh-case-in cur (%sh-expand-tok-1 (first ts))
                       (%sh-past-newlines (rest ts)))))))

(def %sh-case-in
  (fn (_ cur word ts)
    (%sh-check-word-at ts "in")
    (%sh-case-clauses cur word (rest ts))))

; The clause at TS, past the newlines before it, or the case's end.
(def %sh-case-clauses
  (fn (_ cur word ts) (%sh-case-clause-at cur word (%sh-past-newlines ts))))

(def %sh-case-clause-at
  (fn (_ cur word ts)
    (match
      ((null? ts) (%sh-case-over cur ts))
      ((%sh-word-is? (first ts) "esac") (%sh-case-over cur (rest ts)))
      (#t (%sh-case-patterns cur word ts ())))))

(def %sh-case-over
  (fn (_ cur ts)
    (set-first! cur ts)
    (set! %sh-status 0)
    0))

(def %sh-case-refused
  (fn (_ cur ts message)
    (set-first! cur ts)
    (error message)))

; The patterns of the clause at TS, to the `)` that ends them.  The `(` a
; clause may open with is punctuation, not a pattern: `case "(" in (x)`
; matches the `x` clause for a subject that is a parenthesis, and nothing else.
(def %sh-case-patterns
  (fn (self cur word ts pats)
    (match
      ((null? ts) (%sh-case-refused cur ts "parse error: expected ) in case"))
      ((%tok-is-op? (first ts) ")")
        (%sh-case-clause cur word (reverse pats) (rest ts)))
      ((%tok-is-op? (first ts) "|") (self cur word (rest ts) pats))
      ((%tok-pattern-paren? (first ts)) (self cur word (rest ts) pats))
      (#t (self cur word (rest ts) (pair (first ts) pats))))))

; A clause whose patterns are PATS and whose body starts at TS: run when one of
; them matches WORD, else skipped (%sh-case-skipped).
(def %sh-case-clause
  (fn (_ cur word pats ts)
    (match
      ((%case-match? pats word) (%sh-case-run cur (%sh-past-newlines ts)))
      (#t (%sh-case-skipped cur word (%sh-skip-block-walk ts 0 %sh-case-body-end?))))))

; A body skipped to TS: to its `;;`, with the next clause after it, or to the
; `esac` that ends the case when the last clause omits its `;;` -- past which
; the case is over, whatever follows: `case x in a) :; esac >f` has a
; redirection there, not a clause.
(def %sh-case-skipped
  (fn (_ cur word ts)
    (match
      ((null? ts) (%sh-case-over cur ts))
      ((%tok-is-op? (first ts) ";;") (%sh-case-clauses cur word (rest ts)))
      (#t (%sh-case-over cur (rest ts))))))

(def %sh-case-body-end?
  (fn (_ tok) (match ((%sh-word-is? tok "esac") #t) (#t (%tok-is-op? tok ";;")))))

(def %sh-esac? (fn (_ tok) (%sh-word-is? tok "esac")))

(def %sh-case-run
  (fn (_ cur ts)
    (set-first! cur ts)
    (%sh-case-ran cur (%eval-list cur))))

; After the body that ran: past its `;;`, if it has one, and past the `esac`.
(def %sh-case-ran
  (fn (_ cur result)
    (set-first! cur
      (%sh-past-or-end
        (%sh-skip-block-walk (%sh-past-dsemi (first cur)) 0 %sh-esac?)))
    (set! %sh-status result)
    result))

(def %sh-past-dsemi
  (fn (_ ts)
    (match
      ((null? ts) ts)
      ((%tok-is-op? (first ts) ";;") (rest ts))
      (#t ts))))
; ( list ) — subshell

; The subshell body is collected first, in the one process, and the child
; evaluates a cursor over just those tokens. %eval-list does not stop at `)`,
; so a child forked onto the shared cursor would run every command after the
; subshell as well; collecting first bounds it, and the parent is left
; positioned past the closing paren.
(def %collect-subshell-tokens
  (fn (self cur depth toks)
    (if (%cursor-empty? cur)
      (error "parse error: expected )")
      (let ((tok (%cursor-peek cur)))
        (%cursor-advance! cur)
        (if (and (eq? (first tok) (lit tok-op)) (not (%tok-pattern-paren? tok)))
          (let ((op (first (rest tok))))
            (if (string=? op "(")
              (self cur (+ depth 1) (pair tok toks))
              (if (string=? op ")")
                (if (= depth 0)
                  (reverse toks)
                  (self cur (- depth 1) (pair tok toks)))
                (self cur depth (pair tok toks)))))
          (self cur depth (pair tok toks)))))))

(def %eval-subshell
  (fn (_ cur)
    (%cursor-advance! cur)
    ; consume '('

    (%skip-newlines cur)
    (def body (%collect-subshell-tokens cur 0 ()))
    (%sh-subshell (fn (_) (%sh-eval-body body) %sh-status))))

; A child forked to run THUNK, which answers its status: the child's traps are
; its own, and the shell waits for it and takes its status.
(def %sh-subshell
  (fn (_ thunk)
    (def pid (sh-fork))
    (match
      ((= pid 0) (%sh-subshell-child thunk))
      (#t (%sh-set-status (sh-wait pid))))))

(def %sh-subshell-child
  (fn (_ thunk)
    (set! %sh-traps ())
    (%sh-in-child thunk)))

(def %skip-to-close-paren
  (fn (_ cur depth)
    (if (%cursor-empty? cur)
      (error "parse error: expected )")
      (let ((tok (%cursor-peek cur)))
        (%cursor-advance! cur)
        (if (and (eq? (first tok) (lit tok-op)) (not (%tok-pattern-paren? tok)))
          (let ((op (first (rest tok))))
            (if (string=? op "(")
              (%skip-to-close-paren cur (+ depth 1))
              (if (string=? op ")")
                (if (= depth 0) () (%skip-to-close-paren cur (- depth 1)))
                (%skip-to-close-paren cur depth))))
          (%skip-to-close-paren cur depth))))))

(%sh-collect)
; --- Compound command dispatch ---

; The depth is bumped here, around the whole compound, rather than in each of
; the five parsers -- they have many return points apiece, and a counter
; decremented on all of them would drift. One place, with the guard, then
; re-raise, idiom used for the descriptor saves.
; --- { ...; } -- the group that does NOT fork -------------------------------
;
; `{ ...; }` and `( ... )` group commands for the same reasons, and differ in
; one way: the braces run in this shell.
;
;   v=1; { v=2; }; echo $v      prints 2
;   v=1; ( v=2 );  echo $v      prints 1
;
; So `cmd | { read x; ...; }` is the idiom that needs them: a `read` in a
; subshell sets a variable nobody will see again. `{` and `}` are reserved
; words, which is why the `;` before `}` is required and why `echo {` prints a
; brace -- a reserved word is only reserved where a command could start.
(def %eval-brace-group
  (fn (_ cur)
    (set-first! cur (%sh-past-newlines (rest (first cur))))
    (def result (%eval-list cur))
    (%sh-take-word! cur "}")
    result))

; Which word opens which construct.  %sh-compound-at? asks whether a word
; is a key of this table; %eval-compound-body asks what it maps to.  They were
; two lists of the same five words, one written as a predicate and one as a
; dispatch -- the same duplication the builtin table removed.
(def %sh-compound-table
  (list (pair "{"     %eval-brace-group)
        (pair "if"    %eval-if)
        (pair "while" %eval-while)
        (pair "until" %eval-until)
        (pair "for"   %eval-for)
        (pair "case"  %eval-case)))

(def %eval-compound-body
  (fn (_ cur)
    (match
      ((eq? (first (first (first cur))) (lit tok-op)) (%eval-subshell cur))
      (#t (%sh-compound-by-word cur (first (rest (first (first cur)))))))))

(def %sh-compound-by-word
  (fn (_ cur word)
    (def parse (%sh-table-get word %sh-compound-table))
    (match
      ((null? parse) (error (string-append "parse error: unexpected " word)))
      (#t (parse cur)))))
; --- Pipeline execution ---

(set! %sh-pipe-chain
  (fn (_ cmds)
    (if (null? (rest cmds))
      ; Last command: evaluate directly

      (let ((cur (%mk-cursor (first cmds)))) (%eval-command cur))
      ; Pipe: fork left, chain right

      (let ((p (%sh-pipe-create))
             (left-tokens (first cmds))
             (rest-cmds (rest cmds)))
        (let ((read-fd (first p)) (write-fd (rest p)) (pid (sh-fork)))
          (if (= pid 0)
            ; Child: stdout → pipe, eval left

            (do
              (sh-close read-fd)
              (%sh-move-fd write-fd 1)
              (set! %sh-traps ())
              (%sh-in-child
                (fn (_)
                  (do
                    (%eval-command (%mk-cursor left-tokens))
                    %sh-status))))
            ; Parent: stdin ← pipe, continue chain

            (do
              (sh-close write-fd)
              (%sh-move-fd read-fd 0)
              (let ((result (%sh-pipe-chain rest-cmds)))
                (%sh-pipe-status result (sh-wait pid))))))))))

; A pipeline's status is its last stage's.  Under pipefail it is the last
; stage's that failed: RIGHT is the answer for the stages after this one, and
; OWN this stage's, so a failure to the right stands and a clean right gives
; way to this stage.  `$?` is what it answers.
(def %sh-pipe-status
  (fn (_ right own)
    (match
      ((null? %sh-opt-pipefail) right)
      ((= right 0) (%sh-set-status own))
      (#t right))))
; The parent's stdin is the shell's stdin, and %sh-pipe-chain moves it. The
; chain runs its last stage in the shell process, so the parent dup2s each
; pipe's read end onto fd 0. Left there it ends a session: after
; `echo hello | grep h` at the prompt, stdin is an exhausted pipe and the next
; read is EOF. So stdin is parked first, as a redirection parks what it
; changes, and put back after, on the error path too, via the guard, then
; re-raise, idiom lib/x/sys/stream.x uses.  A pipeline in a pipeline's last stage parks
; its own.
(def %sh-run-pipeline
  (fn (_ stages)
    (let ((parked (%sh-park-fds (list 0) ())))
      (guard (e (do (%sh-restore-fds parked) (error e)))
        (let ((result (%sh-pipe-chain stages)))
          (%sh-restore-fds parked)
          result)))))

; --- Recursive descent evaluator ---
; command: compound or simple

; --- Function definitions ----------------------------------------------------
;
;   name() compound-command [redirection...]
;
; A definition is the one command whose structure cannot be recognised from
; its FIRST token: `name` is an ordinary word, and only the `()` after it says what
; this is.  So %eval-command looks three tokens ahead, before the
; compound-vs-simple split -- a reserved word is excluded, because `if()` is
; not a function definition, it is a syntax error somewhere else.
;
; The body is any compound command, not only a brace group: `f() ( ... )` runs
; in a subshell, `f() case x in ... esac` is a case.  What follows the `()` is
; the rest of this command, which is one pipeline stage -- %collect-stage
; counts both word nesting and paren nesting, so the `;` inside the body belongs to the body
; and the one after it ends the definition.
;
; The body is stored as TOKENS, not text.  They have already been through the
; tokenizer once and re-tokenizing on every call would be both slower and a
; second chance to disagree with the first parse.  Unparsed, too: a
; redirection written after the body is expanded when the function runs, not
; when it is defined.
;
; Every pipeline is asked, and nearly every one answers at its second token, so
; the `(` is asked first and the reserved words last.
(def %sh-fn-def-toks?
  (fn (_ toks)
    (match
      ((null? toks) ())
      ((null? (rest toks)) ())
      ((null? (rest (rest toks))) ())
      ((%tok-is-op? (first (rest toks)) "(") (%sh-fn-def-at? toks))
      (#t ()))))

; TOKS, whose second token is `(`: a definition when the third is `)` and the
; first a name, an unquoted word that is not reserved.
(def %sh-fn-def-at?
  (fn (_ toks)
    (match
      ((%tok-is-op? (first (rest (rest toks))) ")")
        (match
          ((%tok-is-bare? (first toks))
            (match ((%reserved-word? (%tok-word-val (first toks))) ()) (#t #t)))
          (#t ())))
      (#t ()))))

(def %eval-fn-def
  (fn (_ cur)
    (let ((name (%tok-word-val (%cursor-peek cur))))
      (unless (%sh-name? name)
        (error (string-append "parse error: bad function name " name)))
      (%cursor-advance! cur)
      ; consume name

      (%cursor-advance! cur)
      ; consume (

      (%cursor-advance! cur)
      ; consume )

      (%skip-newlines cur)
      (if (not (%sh-compound-at? (first cur)))
        (error (string-append "parse error: no compound command after "
                              name "()"))
        (%sh-define-fn name (%collect-stage cur () 0 0))))))

; A redefinition SHADOWS rather than replaces -- the lookup walks from the
; front, so the newest wins and the list stays append-free.
;
; A function is (BODY . NODE): BODY the tokens of its compound command, and
; NODE the list they read into (%sh-run-fn-body), %sh-fn-unread until the
; first call reads them, nil when the read leaves them to be walked.
(def %sh-fn-unread (list (lit unread)))

(def %sh-define-fn
  (fn (_ name body)
    (set! %sh-functions (pair (pair name (pair body %sh-fn-unread)) %sh-functions))
    (set! %sh-status 0)
    0))

(def %sh-fn-lookup
  (fn (self name fns)
    (match
      ((null? fns) ())
      ((string=? (first (first fns)) name) (rest (first fns)))
      (#t (self name (rest fns))))))

; `return` unwinds to the call site with a non-local exit: it raises a sentinel
; symbol and %sh-call-fn catches exactly that one, re-raising anything else
; (lib/x/type/err.x). atom? guards the symbol->str, since a structured Err read
; as a symbol name would print garbage bytes.
(def %sh-signal?
  (fn (_ e name) (if (atom? e) (str=? (symbol->str e) name) ())))

(def %sh-return? (fn (_ e) (%sh-signal? e "%sh-return")))

; Everything a call is given back on the way out, however it leaves: its
; locals and its parameters.
(def %sh-leave-fn!
  (fn (_ saved)
    (%sh-pop-locals!)
    (set! %sh-args saved)
    (set! %sh-fn-depth (fx+ %sh-fn-depth -1))))

(def %sh-call-fn
  (fn (_ f args)
    (def saved %sh-args)
    (set! %sh-args args)
    (set! %sh-fn-depth (fx+ %sh-fn-depth 1))
    (%sh-push-locals!)
    (guard (e (%sh-fn-left saved e))
      (%sh-run-fn-body f)
      (%sh-leave-fn! saved)
      %sh-status)))

; A call left by a raise E: `return` is its status, and anything else goes on
; up once the call is given back what it saved.
(def %sh-fn-left
  (fn (_ saved e)
    (%sh-leave-fn! saved)
    (match ((%sh-return? e) %sh-return-status) (#t (error e)))))

; --- A compound command's own redirections ----------------------------------
;
; `for i in ...; do ...; done > log` redirects the whole loop, and the
; redirection is written after the construct it applies to. A parser that
; evaluates as it reads would meet it too late, so the construct is skipped
; first -- read past without evaluating -- to see what follows; any
; redirections there are collected, the cursor wound back, and the construct
; evaluated with its descriptors in place. Winding a cursor back is what the
; loop bodies already do.
;
; The skip counts what the construct is made of, by the same split
; %eval-compound-body makes: a subshell counts parens, every other compound
; counts its own keywords.
(def %sh-compound-delta
  (fn (_ tok paren?)
    (match
      (paren? (%sh-paren-delta tok))
      (#t (%sh-nest-delta tok)))))

; Read past one whole compound, leaving the cursor on whatever follows it.
; Entered ON the opening token with depth 0, so the opener takes the depth to
; 1 and the matching closer brings it back to 0 and stops.  Walked over the
; token list, with the cursor set once at the end, as %sh-skip-block is.
(def %sh-skip-compound
  (fn (_ cur depth paren?)
    (set-first! cur (%sh-skip-compound-walk (first cur) depth paren?))))

(def %sh-skip-compound-walk
  (fn (self ts depth paren?)
    (match
      ((null? ts) ts)
      (#t (%sh-skip-compound-at self ts
            (fx+ depth (%sh-compound-delta (first ts) paren?)) paren?)))))

(def %sh-skip-compound-at
  (fn (_ walk ts d paren?)
    (match ((fx<? 0 d) (walk (rest ts) d paren?)) (#t (rest ts)))))

; The redirections written after a construct: `done > log`, and `done 2> log`,
; whose descriptor number the tokenizer hands over as a tok-io.
(def %sh-collect-trailing-redirs
  (fn (self cur redirs)
    (if (%cursor-empty? cur)
      (reverse redirs)
      (let ((tok (%cursor-peek cur)))
        (let ((rop (%redir-op? tok)))
          (if rop
            (do
              (%cursor-advance! cur)
              (self cur
                (pair (%sh-read-redir-target cur rop (%default-fd rop)) redirs)))
            (if (%tok-is-io? tok)
              (do
                (%cursor-advance! cur)
                (self cur (pair (%sh-io-redir cur tok) redirs)))
              (reverse redirs))))))))

; A construct is read past first to see whether redirections follow it.  A
; stage that ends with the construct's own closing word has none, and runs
; with no look ahead: nothing a redirection names is marked, and a closing word
; after the construct would have ended the stage in front of it.  A subshell's
; `)` ends no stage, so a subshell is always read past.
(def %eval-compound-redir
  (fn (_ cur)
    (match
      ((eq? (%tok-role (%sh-last-tok (first cur))) (lit closes))
        (%eval-compound-body cur))
      (#t (%sh-eval-compound-redirected cur)))))

; The last of the tokens TS, which are not none.
(def %sh-last-tok
  (fn (self ts)
    (match ((null? (rest ts)) (first ts)) (#t (self (rest ts))))))

(def %sh-eval-compound-redirected
  (fn (_ cur)
    (let ((start (first cur))
          (paren? (eq? (first (%cursor-peek cur)) (lit tok-op))))
      (%sh-skip-compound cur 0 paren?)
      (let ((redirs (%sh-collect-trailing-redirs cur ())))
        (let ((after (first cur)))
          (set-first! cur start)
          (if (null? redirs)
            (%eval-compound-body cur)
            (let ((parked (%sh-save-fds redirs)))
              (guard (e (do (%sh-restore-fds parked) (error e)))
                (let ((status (if (%sh-setup-redirs redirs)
                                  (%eval-compound-body cur)
                                  ; The construct is what sets the status when
                                  ; it runs, so a construct that does not run
                                  ; sets it here.
                                  (%sh-set-status %sh-redir-status))))
                  ; The construct stopped at its own end, or never ran; either
                  ; way, step over it and the redirections read before it.
                  (set-first! cur after)
                  (%sh-restore-fds parked)
                  status)))))))))

(set! %eval-command
  (fn (_ cur)
    (def status (match
                  ((%sh-compound-at? (first cur)) (%eval-compound-redir cur))
                  (#t (%eval-simple-cmd cur))))
    (%sh-refuse-leftover cur)
    status))
; --- Pipeline stage collection ---
; Collect tokens for one stage (until | or end of command)

(def %collect-stage ())

; What ends a stage -- AT DEPTH ZERO.  The same tokens inside a construct
; belong to the construct: `for i in 1; do echo x; done | wc` has two `;` and
; a stop word in its first stage, and none of them end it.
; `;;` ends a command and is a distinct token from `;`, so it is listed apart:
; a case stage must not swallow the clause terminator and the clauses after it.
(def %sh-stage-end-ops (list "|" ";" ";;" "&" "&&" "||"))

(def %sh-stage-end?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-newline)) #t)
      ((eq? (first tok) (lit tok-op))
        (%sh-word-in? (first (rest tok)) %sh-stage-end-ops))
      ((eq? (first tok) (lit tok-word)) (%sh-role-ends? (%tok-role tok)))
      (#t ()))))

; A case pattern's parens are marked and counted by nothing (see
; %tok-pattern-paren?).  The floor stays under the count: malformed input can
; still hold a `)` that opens nothing, and a negative depth would cut the stage.
(def %sh-paren-depth
  (fn (_ d tok) (%sh-floored (fx+ d (%sh-paren-delta tok)))))

; Word nesting, floored: a stray `fi` in malformed input must not drive the
; count below zero and swallow the rest of the line.
(def %sh-stage-wdepth
  (fn (_ d tok) (%sh-floored (fx+ d (%sh-nest-delta tok)))))

; A token that ends no stage and nests nothing: a word no mark made a
; keyword, a quoted word, a descriptor's number.  Most of a command's tokens
; are these, so they are asked about first, and step past the questions a
; keyword or an operator has to answer.
(def %sh-plain-tok?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-lit)) #t)
      ((eq? (first tok) (lit tok-word))
        (match ((null? (rest (rest tok))) #t) (#t (null? (first (rest (rest tok)))))))
      ((eq? (first tok) (lit tok-sq)) #t)
      ((eq? (first tok) (lit tok-dq)) #t)
      ((eq? (first tok) (lit tok-io)) #t)
      (#t ()))))

(set! %collect-stage
  (fn (_ cur toks wdepth pdepth)
    (%sh-collect-stage-from cur (first cur) toks wdepth pdepth)))

; The walk itself, over the token list TS rather than a step of the cursor per
; token: the cursor is set once, where the stage ends, standing on the token
; that ends it.
(def %sh-collect-stage-from
  (fn (self cur ts toks wdepth pdepth)
    (match
      ((null? ts) (%sh-stage-cut cur ts toks))
      ((%sh-plain-tok? (first ts))
        (self cur (rest ts) (pair (first ts) toks) wdepth pdepth))
      ((%sh-stage-ends-at? (first ts) wdepth pdepth) (%sh-stage-cut cur ts toks))
      (#t
        (self cur (rest ts) (pair (first ts) toks)
          (%sh-stage-wdepth wdepth (first ts))
          (%sh-paren-depth pdepth (first ts)))))))

(def %sh-stage-ends-at?
  (fn (_ tok wdepth pdepth)
    (match
      ((= wdepth 0) (match ((= pdepth 0) (%sh-stage-end? tok)) (#t ())))
      (#t ()))))

; The stage collected, TOKS in order, with the cursor left on TS.
(def %sh-stage-cut
  (fn (_ cur ts toks)
    (set-first! cur ts)
    (reverse toks)))

; Where the stage at TS ends, by the same walk, collecting nothing: a
; pipeline that is one simple command runs where it stands.
(def %sh-stage-end
  (fn (self ts wdepth pdepth)
    (match
      ((null? ts) ts)
      ((%sh-plain-tok? (first ts)) (self (rest ts) wdepth pdepth))
      ((%sh-stage-ends-at? (first ts) wdepth pdepth) ts)
      (#t (self (rest ts) (%sh-stage-wdepth wdepth (first ts))
                (%sh-paren-depth pdepth (first ts)))))))
; Collect all pipeline stages

(def %collect-stages ())

(set! %collect-stages
  (fn (self cur stages)
    (def all (pair (%collect-stage cur () 0 0) stages))
    (match
      ((%match-op cur "|") (do (%skip-newlines cur) (self cur all)))
      (#t (reverse all)))))
; pipeline: ['!'] command ('|' command)*

(def %eval-pipeline
  (fn (_ cur)
    (%skip-newlines cur)
    ; Check for ! negation
    (def negate (%sh-take-bang cur))
    ; POSIX exempts two variants of pipeline from -e: one that starts with `!`,
    ; whose failure is what it is for, and one that is an operand of && or ||
    ; other than the last.  Once the stages are collected the cursor stands
    ; after the pipeline, so the token there says which label this is before
    ; anything runs -- and an exempt pipeline runs as a condition, which is
    ; what a subshell or a stage forked inside it inherits.
    ;
    ; A definition is recognised here, beside the compounds: %collect-stages
    ; cuts the token run at the first `;` or newline, so a cursor through it
    ; never sees a function body.  Hooked into %eval-command instead,
    ; `f() { echo hi; }` would reach %collect-fn-body with only `f ( ) {` in
    ; hand.
    ;
    ; A compound is a stage like any other, now that %collect-stage counts
    ; nesting: `( echo p ) | tr p P` and `for i in 1 2; do echo $i; done | wc
    ; -l` cut at the `|`, not at the `;` or `done` inside them.  A single stage
    ; reaches %eval-command, whose compound branch applies the construct's
    ; redirections.  A simple command's stage is walked to its end first, and
    ; the command runs where it stands when no `|` is there (%sh-pipeline-at).
    (match
      ((%sh-fn-def-toks? (first cur))
        (%sh-pipeline-done cur negate (%eval-fn-def cur)))
      ((%sh-compound-at? (first cur))
        (%sh-compound-pipeline cur negate (%collect-stages cur ())))
      (#t (%sh-pipeline-done cur negate
            (%sh-pipeline-at cur negate (%sh-stage-end (first cur) 0 0)))))))

; After a pipeline that answered RESULT: a `!` turns it over, an operand of
; && or || stands, and anything else is under `set -e`.
(def %sh-pipeline-done
  (fn (_ cur negate result)
    (match
      (negate (%sh-negated result))
      ((%sh-and-or-next? cur) result)
      (#t (%sh-exit-on-error result)))))

; The same, ANDOR? saying whether a connective follows.
(def %sh-pipeline-status
  (fn (_ negate andor? result)
    (match
      (negate (%sh-negated result))
      (andor? result)
      (#t (%sh-exit-on-error result)))))

; A compound command alone in its pipeline answers what its body answered, and
; `set -e` has judged the commands in its body already: its own status ends
; nothing, as in ash's evaltree, which checks a simple command, a pipeline, a
; subshell and an asynchronous list, and no if, case, loop or group.  A
; subshell's status is checked, and so is a pipeline's with a compound in it.
(def %sh-compound-pipeline
  (fn (_ cur negate stages)
    (match
      ((%sh-compound-alone? stages)
        (%sh-compound-done negate (%sh-run-pipeline-stages cur stages negate)))
      (#t (%sh-pipeline-done cur negate
            (%sh-run-pipeline-stages cur stages negate))))))

(def %sh-compound-alone?
  (fn (_ stages)
    (match
      ((null? (rest stages)) (not (%tok-is-op? (first (first stages)) "(")))
      (#t ()))))

(def %sh-compound-done
  (fn (_ negate result)
    (match (negate (%sh-negated result)) (#t result))))

; Take a `!` at the cursor, and the newlines after it, answering whether there
; was one.
(def %sh-take-bang
  (fn (_ cur)
    (match
      ((null? (first cur)) ())
      ((%sh-bang-tok? (first (first cur))) (%sh-take-bang-at cur))
      (#t ()))))

(def %sh-bang-tok?
  (fn (_ tok)
    (match
      ((%tok-is-word? tok) (string=? (%tok-word-val tok) "!"))
      (#t ()))))

(def %sh-take-bang-at
  (fn (_ cur)
    (set-first! cur (%sh-past-newlines (rest (first cur))))
    #t))

(def %sh-run-pipeline-stages
  (fn (_ cur stages negate)
    (match
      (negate (%sh-in-condition (fn (_) (%sh-run-stages stages))))
      ((%sh-and-or-next? cur) (%sh-in-condition (fn (_) (%sh-run-stages stages))))
      (#t (%sh-run-stages stages)))))

; A simple command whose stage, ending at END, is the whole pipeline: it runs
; on the list's own cursor, which its words are collected from and step past
; once, with no stage collected and no cursor of its own.  It has to end where
; its stage does, and what is left before END is refused, as %eval-command
; refuses what is left of a stage.  A `|` at END makes a pipeline, whose
; stages are collected and run through pipes.
(def %sh-pipeline-at
  (fn (_ cur negate end)
    (match
      ((%sh-pipe-at? end)
        (%sh-run-pipeline-stages cur (%collect-stages cur ()) negate))
      (negate (%sh-in-condition (fn (_) (%sh-simple-to cur end))))
      ((%sh-and-or-at? end) (%sh-in-condition (fn (_) (%sh-simple-to cur end))))
      (#t (%sh-simple-to cur end)))))

(def %sh-pipe-at?
  (fn (_ ts) (match ((null? ts) ()) (#t (%tok-is-op? (first ts) "|")))))

(def %sh-simple-to
  (fn (_ cur end)
    (def status (%eval-simple-cmd cur))
    (match ((same? (first cur) end) ()) (#t (%sh-refuse-leftover cur)))
    status))

(def %sh-negated
  (fn (_ result)
    (def neg-result (match ((= result 0) 1) (#t 0)))
    (set! %sh-status neg-result)
    neg-result))

(def %sh-run-stages
  (fn (_ stages)
    (match
      ((null? (rest stages)) (%eval-command (%mk-cursor (first stages))))
      (#t (%sh-run-pipeline stages)))))

; Is the token at the cursor the && or || that makes what came before it an
; operand?  It is asked after every pipeline, so it is told by the operator's
; two characters: no other operator is `&` or `|` twice.
(def %sh-and-or-next?
  (fn (_ cur) (%sh-and-or-at? (first cur))))

(def %sh-and-or-at?
  (fn (_ ts) (match ((null? ts) ()) (#t (%sh-and-or-tok? (first ts))))))

(def %sh-and-or-tok?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-op)) (%sh-and-or-op? (first (rest tok))))
      (#t ()))))

(def %sh-and-or-op?
  (fn (_ op)
    (match
      ((= (string-length op) 2)
        (match
          ((= (string-ref op 0) #\&) (= (string-ref op 1) #\&))
          ((= (string-ref op 0) #\|) (= (string-ref op 1) #\|))
          (#t ())))
      (#t ()))))
; and_or: pipeline (('&&'|'||') pipeline)*

; Skip an operand without running it -- what a short-circuit does with the side
; it does not take. Recursive descent skips the evaluation, not the cursor, so
; the cursor is set past the operand explicitly, where a walk over the token
; list finds its end; leaving it on the operand would make %eval-list find a
; command where it expects a separator.
; An operand ends at a list separator or the next connective, and the skip
; crosses pipes, because the operand of `&&` is a pipeline: stopping at a `|`
; would leave `grep a` behind in `false && echo a | grep a`.
(def %sh-operand-end-ops (list ";" "&" "&&" "||"))

(def %sh-operand-end?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-op))
        (%sh-word-in? (first (rest tok)) %sh-operand-end-ops))
      (#t ()))))

; An operator is told by its first character, as %sh-async-end tells it: `(`
; and `)` are the only operators that start with either.  The marking walk
; asks this of every operator.
(def %sh-paren-delta
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-op))
        (match
          ((%tok-pattern-paren? tok) 0)
          ((= (string-ref (first (rest tok)) 0) #\() 1)
          ((= (string-ref (first (rest tok)) 0) #\)) -1)
          (#t 0)))
      (#t 0))))

(def %sh-skip-operand
  (fn (_ cur depth) (%sh-cursor-to! cur (%sh-operand-end (first cur) depth))))

; Parens count too, and only here: %sh-nest-delta is the keyword nesting the
; skippers share, and a subshell's `(` is punctuation, not a keyword. Without
; it the skip stopped on the `)` of `false && (echo a)` and abandoned the list.
(def %sh-operand-end
  (fn (self ts depth)
    (match
      ((null? ts) ts)
      ((%sh-operand-stops? (first ts) depth) ts)
      (#t (self (rest ts)
                (%sh-floored
                  (fx+ depth (fx+ (%sh-nest-delta (first ts))
                                  (%sh-paren-delta (first ts))))))))))

(def %sh-operand-stops?
  (fn (_ tok depth)
    (match
      ((= depth 0)
        (match
          ((%tok-is-newline? tok) #t)
          ((%sh-operand-end? tok) #t)
          (#t (%sh-stop-tok? tok))))
      (#t ()))))

; A command in an AND-OR list is exempt from `set -e` unless it is the LAST
; COMMAND RUN -- `false || echo` must not exit, `false && cmd` must not (the
; failure was not the last thing run), and a bare `false` must.  So the check
; is applied only where the loop ends having just EVALUATED an operand, never
; where it ends having skipped one.
(def %eval-and-or-loop ())

; Each pipeline applies -e itself, knowing from the token after it whether it
; is an operand; the loop only chooses which operands run.
(def %eval-and-or
  (fn (_ cur)
    (%eval-and-or-loop cur (%eval-pipeline cur))))

(set! %eval-and-or-loop
  (fn (_ cur result)
    (match
      ((%sh-and-or-next? cur)
        (%sh-and-or-step cur result
          (= (string-ref (first (rest (first (first cur)))) 0) #\&)))
      (#t result))))

; Past the && or || at the cursor and the newlines after it, in one step.  The
; operand runs after && when RESULT is 0, after || when it is not, and is
; skipped otherwise.
(def %sh-and-or-step
  (fn (_ cur result and?)
    (set-first! cur (%sh-past-newlines (rest (first cur))))
    (match
      ((%sh-operand-runs? and? result)
        (%eval-and-or-loop cur (%eval-pipeline cur)))
      (#t (%sh-and-or-skipped cur result)))))

(def %sh-operand-runs?
  (fn (_ and? result)
    (match (and? (= result 0)) (#t (not (= result 0))))))

(def %sh-and-or-skipped
  (fn (_ cur result)
    (%sh-skip-operand cur 0)
    (%eval-and-or-loop cur result)))

; --- Asynchronous lists ------------------------------------------------------
;
; An and-or list that ends with `&` runs in a child the shell does not wait
; for.  The child's standard input is /dev/null before its own redirections,
; since this shell has no job control; the shell carries on at once with status
; 0, and `$!` is the child's pid until the next one.  `wait` collects them.
;
; Whether a list ends with `&` has to be known before any of it runs, so the
; tokens are scanned ahead to where the list ends.

; The asynchronous lists started and not yet waited for, and the latest one.
(def %sh-bg-pids ())
(def %sh-bg-pid ())

; From a `case`, the tokens after the `esac` that closes it, or nil.  Its
; patterns' `)` are not closing parentheses, so a scan passes over it whole.
(def %sh-past-esac
  (fn (self toks depth)
    (match
      ((null? toks) ())
      ((%sh-word-is? (first toks) "case") (self (rest toks) (fx+ depth 1)))
      ((%sh-word-is? (first toks) "esac")
        (if (= depth 1) (rest toks) (self (rest toks) (- depth 1))))
      (#t (self (rest toks) depth)))))

; Where the and-or list at TOKS ends, when it ends with `&`: the tokens from
; that `&` on.  Nil when it ends any other way -- at `;`, `;;`, a newline or
; the end of the input, or at a `)` or a reserved word that belongs to a
; command around it.  DEPTH counts the compound commands and subshells inside
; the list, whose own lists do not end it.
;
; Every list is scanned before it runs, so an ordinary word costs one test of
; its label and one of its reserved-word mark, and an operator is told by its first
; character; only a reserved word is looked up in the sets.
(def %sh-async-end
  (fn (self toks depth)
    (match
      ((null? toks) ())
      ((eq? (first (first toks)) (lit tok-newline))
        (if (= depth 0) () (self (rest toks) depth)))
      ((eq? (first (first toks)) (lit tok-op))
        (match
          ((= (string-ref (first (rest (first toks))) 0) #\()
            (self (rest toks) (fx+ depth 1)))
          ((= (string-ref (first (rest (first toks))) 0) #\))
            (if (= depth 0) () (self (rest toks) (- depth 1))))
          ((fx<? 0 depth) (self (rest toks) depth))
          ((= (string-ref (first (rest (first toks))) 0) #\;) ())
          ((string=? (first (rest (first toks))) "&") toks)
          (#t (self (rest toks) depth))))
      ((null? (rest (rest (first toks)))) (self (rest toks) depth))
      ((null? (first (rest (rest (first toks))))) (self (rest toks) depth))
      (#t (%sh-async-past-word self toks depth (%tok-role (first toks)))))))

; The scan past the marked word at the head of TOKS, whose role is ROLE.
(def %sh-async-past-word
  (fn (_ scan toks depth role)
    (match
      ((eq? role (lit opens))
        (match
          ((string=? (first (rest (first toks))) "case")
            (scan (%sh-past-esac toks 0) depth))
          (#t (scan (rest toks) (fx+ depth 1)))))
      ((eq? role (lit closes))
        (match ((= depth 0) ()) (#t (scan (rest toks) (fx+ depth -1)))))
      ((fx<? 0 depth) (scan (rest toks) depth))
      ((eq? role (lit ends)) ())
      (#t (scan (rest toks) depth)))))

; Run the list at the cursor in a child and leave the cursor on its `&`.
(def %sh-run-async
  (fn (_ cur amp)
    (def status (%sh-async (fn (_) (%eval-and-or cur))))
    (set-first! cur amp)
    status))

; RUN in a child the shell does not wait for; the shell answers 0 at once.
(def %sh-async
  (fn (_ run)
    (let ((pid (sh-fork)))
      (if (= pid 0)
        (do
          (set! %sh-traps ())
          (%sh-in-child
            (fn (_)
              (do
                (%sh-setup-redir (%sh-redir "<" 0 "/dev/null"))
                (run)))))
        (do
          (set! %sh-bg-pid pid)
          (set! %sh-bg-pids (pair pid %sh-bg-pids))
          (set! %sh-status 0)
          0)))))

; list: and_or ((';'|'&'|newline) and_or)*
;
; The list is read from the token list: past the separator and the newlines
; before an and-or list, a stop word or the end of the input ends the list,
; and the cursor is written once, where the next and-or list starts.  An empty
; list's status is 0; one that ends after a separator keeps the status of
; what ran before it, RESULT.
(set! %eval-list
  (fn (_ cur) (%sh-list-at cur (%sh-past-newlines (first cur)) ())))

(def %sh-list-at
  (fn (_ cur ts result)
    (match
      ((null? ts) (%sh-list-ended cur ts result))
      ((%sh-stop-tok? (first ts)) (%sh-list-ended cur ts result))
      (#t (%sh-list-run cur ts)))))

(def %sh-list-ended
  (fn (_ cur ts result)
    (%sh-cursor-to! cur ts)
    (match ((null? result) (%sh-set-status 0)) (#t result))))

(def %sh-list-run
  (fn (_ cur ts)
    (%sh-cursor-to! cur ts)
    (%sh-list-on cur (%sh-list-first cur (%sh-async-end ts 0)))))

; The and-or list at the cursor, in a child when AMP, where %sh-async-end found
; it ends with `&`, is not nil.
(def %sh-list-first
  (fn (_ cur amp)
    (match
      ((null? amp) (%eval-and-or cur))
      (#t (%sh-run-async cur amp)))))

; After an and-or list that answered RESULT: a newline, `;` or `&` goes on to
; the next command, past any blank lines, unless a closing word ends the list
; there.
(def %sh-list-on
  (fn (_ cur result)
    (match
      ((null? (first cur)) result)
      ((%sh-separator? (first (first cur)))
        (%sh-list-at cur (%sh-past-newlines (rest (first cur))) result))
      (#t result))))

; A newline, or a `;` or `&` alone: `;;`, `&&` and `&>` are other operators.
(def %sh-separator?
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-newline)) #t)
      ((eq? (first tok) (lit tok-op)) (%sh-separator-op? (first (rest tok))))
      (#t ()))))

(def %sh-separator-op?
  (fn (_ op)
    (match
      ((= (string-length op) 1)
        (match ((= (string-ref op 0) #\;) #t) (#t (= (string-ref op 0) #\&))))
      (#t ()))))

(%sh-collect)
; --- Here-documents ---------------------------------------------------------
;
;     cat <<EOF          the body is the LINES THAT FOLLOW, to a line that is
;     one                exactly the delimiter
;     two
;     EOF
;
; The body lives on lines the tokenizer has not reached, unlike anything
; else in this reader: every other construct is decided by the characters in front of it: every other construct is decided by the
; characters in front of it.  So here-documents are lifted out BEFORE
; tokenizing, in one pass over the raw text:
;
;   - each `<<DELIM` (or `<<-DELIM`) becomes `<<N`, where N indexes a body
;   - the body lines are removed from the text entirely
;
; after which the tokenizer and the parser see an ordinary redirection whose
; target happens to be a number, and %sh-setup-redir looks the body up.  That
; keeps the whole feature out of the reader, which cannot look ahead a line.
;
; `<<-` strips leading TABS from the body and from the terminator, which is
; what lets a here-document indent with the block it sits in.
; A QUOTED delimiter (`<<'EOF'`) means the body is literal; unquoted means it
; is expanded, exactly as a double-quoted string would be.

(def %sh-heredocs ())

(def %sh-heredoc (fn (_ text expand?) (pair text expand?)))
(def %sh-heredoc-text (fn (_ h) (first h)))
(def %sh-heredoc-expand? (fn (_ h) (rest h)))

; Cut TEXT at each CH, keeping the empty pieces: the directories of PATH and of
; CDPATH.  The walk is a nested match on the integer doors, the cheap spelling
; of a loop per character.
(def %sh-split-char
  (fn (_ text ch) (%sh-split-from text ch 0 0 (string-length text) ())))

(def %sh-split-from
  (fn (self text ch i start n acc)
    (match
      ((fx<? i n)
        (if (= (string-ref text i) ch)
          (self text ch (fx+ i 1) (fx+ i 1) n (pair (substring text start i) acc))
          (self text ch (fx+ i 1) start n acc)))
      (#t (reverse (pair (substring text start n) acc))))))

(def %sh-strip-tabs
  (fn (_ line)
    (let ((n (string-length line)))
      (def go
        (fn (self i)
          (if (and (< i n) (= (string-ref line i) #\tab)) (self (+ i 1)) i)))
      (substring line (go 0) n))))

; The delimiter word that follows `<<`, and where it ends: (word end expand?).
; The body ends at the word with its quoting removed, and quoting anywhere in
; it -- `'EOF'`, `"EOF"`, `\EOF`, `E"O"F` -- keeps the body from expanding.
(def %sh-hd-delim
  (fn (_ line i n)
    (let ((j (%sh-ar-skip-ws line i n)))
      (%sh-hd-delim-from line j n j () ()))))

(def %sh-quote-scan
  (fn (self line i n q)
    (match
      ((fx<? i n) (if (= (string-ref line i) q) i (self line (fx+ i 1) n q)))
      (#t i))))

; A delimiter word ends at the end of the line, a blank or an operator.
(def %sh-hd-delim-end?
  (fn (_ line i n)
    (match
      ((not (fx<? i n)) #t)
      ((%sh-ws-char? (string-ref line i)) #t)
      (#t (sh-op-start? (string-ref line i))))))

; The word from I.  PIECES holds its text so far with the quoting removed,
; latest first, and START is where the run not yet in PIECES began.
(def %sh-hd-delim-from
  (fn (self line i n start pieces quoted?)
    (if (%sh-hd-delim-end? line i n)
      (list (ash-join "" (reverse (pair (substring line start i) pieces)))
            i
            (not quoted?))
      (let ((c (string-ref line i)))
        (match
          ; `\c` is c.
          ((= c #\\)
            (let ((e (if (fx<? (fx+ i 1) n) (fx+ i 2) n)))
              (%sh-hd-delim-piece line n start i (fx+ i 1) e e pieces)))
          ((= c #\') (%sh-hd-delim-quote line n start i c pieces))
          ((= c #\") (%sh-hd-delim-quote line n start i c pieces))
          (#t (self line (fx+ i 1) n start pieces quoted?)))))))

; A quoted run from I, which holds the quote Q, to the one that closes it.
(def %sh-hd-delim-quote
  (fn (_ line n start i q pieces)
    (let ((e (%sh-quote-scan line (fx+ i 1) n q)))
      (%sh-hd-delim-piece line n start i (fx+ i 1) e
        (if (fx<? e n) (fx+ e 1) e) pieces))))

; The word goes on at NEXT after the quoted text from FROM to TO, which follows
; the run from START to I.
(def %sh-hd-delim-piece
  (fn (_ line n start i from to next pieces)
    (%sh-hd-delim-from line next n next
      (pair (substring line from to) (pair (substring line start i) pieces))
      #t)))

; For a `$` at I that opens `$((`, the index of the `)` closing the arithmetic
; expansion on this line, or -1.
(def %sh-hd-arith-end
  (fn (_ line i n)
    (if (and (< (+ i 2) n)
             (= (string-ref line (+ i 1)) #\()
             (= (string-ref line (+ i 2)) #\())
      (%sh-cs-end line (+ i 2) n 0)
      (- 0 1))))

; The scan for here-document operators keeps its frames on a list, innermost
; first: a quote character for a quoted region, and these for a `$(`, for a
; parenthesis inside one, and for a dollar-single-quote.  An empty list is the
; top level.
(def %sh-hd-subst 1)
(def %sh-hd-paren 2)
(def %sh-hd-dsq 3)

; Rewrite one line, collecting the here-documents it opens.  STACK is the scan
; state the line starts in, carried over from the line before: a quoted string
; and a `$(` can both run past the end of a line, and `<<` is text inside a
; quoted string but an operator inside a `$(` inside one.  Answers (rewritten
; pending stack), where pending is a list of (delim strip? expand?) in the
; order the bodies must follow.
(def %sh-hd-scan-line
  (fn (_ line index stack)
    (%sh-hd-scan line 0 (string-length line) stack #t 0 () () index)))

; The scan from I.  START? is whether a `#` there would open a comment, FROM
; where the text not yet copied into OUT begins, and IDX the next body's
; number.  Every line of a script holding a here-document passes through
; here, so at the top level a run of characters that change nothing is passed
; over in one walk, and a single-quoted region in one scan for its quote; the
; `#` rule after a run is the last character's, as it would have been.
(def %sh-hd-scan
  (fn (self line i n stack start? from out pending idx)
    (match
      ((fx<? i n)
        (match
          ((null? stack)
            (do
              (def j (%sh-hd-plain-to line i n))
              (if (fx<? i j)
                (self line j n stack
                      (%sh-comment-may-follow? (string-ref line (fx+ j -1)))
                      from out pending idx)
                (%sh-hd-scan-bare line i n stack start? from out pending idx
                                  (string-ref line i)))))
          ((= (first stack) #\')
            (do
              (def j (%sh-quote-scan line i n #\'))
              (if (fx<? j n)
                (self line (fx+ j 1) n (rest stack) () from out pending idx)
                (self line n n stack () from out pending idx))))
          ((= (first stack) %sh-hd-dsq)
            (do
              (def j (%sh-dsq-end line i n))
              (if (fx<? j n)
                (self line (fx+ j 1) n (rest stack) () from out pending idx)
                (self line n n stack () from out pending idx))))
          ((= (first stack) #\")
            (%sh-hd-scan-dq line i n stack from out pending idx (string-ref line i)))
          (#t (%sh-hd-scan-bare line i n stack start? from out pending idx
                                (string-ref line i)))))
      (#t
        (list (ash-join "" (reverse (pair (substring line from n) out)))
              (reverse pending)
              stack)))))

; The first index from I holding a character the scan must look at -- a
; quote, a backslash, `#`, `$`, a parenthesis or `<` -- or N.
(def %sh-hd-plain-to
  (fn (self line i n)
    (match
      ((fx<? i n) (if (%sh-hd-stop? (string-ref line i)) i (self line (fx+ i 1) n)))
      (#t n))))

(def %sh-hd-stop?
  (fn (_ c)
    (match
      ((= c #\') #t)
      ((= c #\") #t)
      ((= c #\\) #t)
      ((= c #\#) #t)
      ((= c #\$) #t)
      ((= c #\() #t)
      ((= c #\)) #t)
      ((= c #\<) #t)
      (#t ()))))

; Unquoted: a quote opens a frame, a backslash takes the next character with
; it, a `#` where a word could start is a comment to the end of the line, and
; a `(` inside a `$(` opens a frame that `)` closes, as `)` closes the `$(`.
(def %sh-hd-scan-bare
  (fn (_ line i n stack start? from out pending idx c)
    (match
      ((= c #\')
        (%sh-hd-scan line (fx+ i 1) n (pair c stack) () from out pending idx))
      ((= c #\")
        (%sh-hd-scan line (fx+ i 1) n (pair c stack) () from out pending idx))
      ((= c #\\) (%sh-hd-scan line (fx+ i 2) n stack () from out pending idx))
      ((= c #\#)
        (%sh-hd-scan line (if start? n (fx+ i 1)) n stack () from out pending idx))
      ((= c #\$) (%sh-hd-scan-dollar line i n stack from out pending idx))
      ((= c #\()
        (%sh-hd-scan line (fx+ i 1) n
          (if (null? stack) stack (pair %sh-hd-paren stack)) #t
          from out pending idx))
      ((= c #\))
        (%sh-hd-scan line (fx+ i 1) n (if (null? stack) stack (rest stack)) #t
          from out pending idx))
      ((%sh-hd-op-at? line i n) (%sh-hd-scan-op line i n stack from out pending idx))
      (#t (%sh-hd-scan line (fx+ i 1) n stack (%sh-comment-may-follow? c)
            from out pending idx)))))

; Inside double quotes only the closing quote, a backslash and `$` count.
(def %sh-hd-scan-dq
  (fn (_ line i n stack from out pending idx c)
    (match
      ((= c #\") (%sh-hd-scan line (fx+ i 1) n (rest stack) () from out pending idx))
      ((= c #\\) (%sh-hd-scan line (fx+ i 2) n stack () from out pending idx))
      ((= c #\$) (%sh-hd-scan-dollar line i n stack from out pending idx))
      (#t (%sh-hd-scan line (fx+ i 1) n stack () from out pending idx)))))

; An arithmetic expansion is passed over whole, so the `<<` in `$((a<<2))`
; stays a shift; a `$(` opens a frame.  Outside double quotes a `$'` opens a
; dollar-single-quote, which `\'` does not close: it is passed over to its
; closing quote, or opens a frame when that is on a later line.  `$$` is passed
; over whole, so the `'` after it opens a single quote.
(def %sh-hd-scan-dollar
  (fn (_ line i n stack from out pending idx)
    (let ((e (%sh-hd-arith-end line i n)))
      (match
        ((fx<? i e) (%sh-hd-scan line (fx+ e 1) n stack () from out pending idx))
        ((%sh-hd-char-at? line (fx+ i 1) n #\()
          (%sh-hd-scan line (fx+ i 2) n (pair %sh-hd-subst stack) #t
            from out pending idx))
        ((%sh-hd-char-at? line (fx+ i 1) n #\$)
          (%sh-hd-scan line (fx+ i 2) n stack () from out pending idx))
        ((if (%sh-hd-char-at? line (fx+ i 1) n #\')
           (if (null? stack) #t (not (= (first stack) #\")))
           ())
          (%sh-hd-scan line (fx+ i 2) n (pair %sh-hd-dsq stack) () from out pending idx))
        (#t (%sh-hd-scan line (fx+ i 1) n stack () from out pending idx))))))

(def %sh-hd-char-at?
  (fn (_ line i n ch)
    (if (fx<? i n) (= (string-ref line i) ch) ())))

(def %sh-hd-op-at?
  (fn (_ line i n)
    (if (= (string-ref line i) #\<) (%sh-hd-char-at? line (fx+ i 1) n #\<) ())))

; `<<DELIM` or `<<-DELIM` at I is rewritten `<<N`, and the delimiter joins
; PENDING.
(def %sh-hd-scan-op
  (fn (_ line i n stack from out pending idx)
    (let ((strip? (%sh-hd-char-at? line (fx+ i 2) n #\-)))
      (let ((d (%sh-hd-delim line (if strip? (fx+ i 3) (fx+ i 2)) n)))
        (let ((e (first (rest d))))
          (%sh-hd-scan line e n stack () e
            (pair (string-append "<<" (ash-number->str idx))
                  (pair (substring line from i) out))
            (pair (list (first d) strip? (first (rest (rest d)))) pending)
            (fx+ idx 1)))))))

; Whether S, up to I, ends in a backslash that escapes the newline after it: an
; odd run of them, since each pair is one escaped backslash.
(def %sh-line-continues?
  (fn (self s i odd?)
    (if (and (fx<? 0 i) (= (string-ref s (- i 1)) #\\))
      (self s (- i 1) (not odd?))
      odd?)))

; An unquoted body is read as double-quoted text is, so a line that ends in a
; backslash joins the next one before it is compared with the delimiter: `x\`
; over `EOF` is the body line `xEOF`.  A quoted body keeps its backslashes.
(def %sh-hd-joins?
  (fn (_ line more expand?)
    (if expand?
      (if (null? more)
        ()
        (%sh-line-continues? line (fx+ (string-length line) -1) ()))
      ())))

; A line as the line base reads it: its text, or its text in a list when the
; scan must see it (%sh-hd-lines).
(def %sh-hd-line-text (fn (_ t) (if (pair? t) (first t) t)))

; Take a body off the front of LINES, to the terminator.  The lines keep their
; newlines, so the terminator is the delimiter and a newline, and the body is
; its lines joined once at the end.  The pieces are all strings, so the join
; is the platform's own concatenation, %str-concat, with no separator to
; interleave and no piece to check.
(def %sh-hd-take
  (fn (_ lines delim strip? expand?)
    (%sh-hd-take-from lines (string-append delim "\n") strip? expand? ())))

; `remaining`, not `rest`: a parameter of that name shadows the list primitive,
; so the recursive step called a LIST.  Second time in this bundle -- see
; %sh-first-op.  A line ending in a backslash loses the backslash and its
; newline to the line after it.
(def %sh-hd-take-from
  (fn (self remaining terminator strip? expand? acc)
    (match
      ; Unterminated: what is left is the body, which is what a shell does at
      ; end of input.
      ((null? remaining) (list (%str-concat (reverse acc)) ()))
      (#t
        (do
          (def text (%sh-hd-line-text (first remaining)))
          (def line (if strip? (%sh-strip-tabs text) text))
          (match
            ((%sh-hd-joins? line (rest remaining) expand?)
              (self (pair (string-append
                            (substring line 0 (- (string-length line) 2))
                            (%sh-hd-line-text (first (rest remaining))))
                          (rest (rest remaining)))
                    terminator strip? expand? acc))
            ((str=? line terminator)
              (list (%str-concat (reverse acc)) (rest remaining)))
            (#t
              (self (rest remaining) terminator strip? expand? (pair line acc)))))))))

(def %sh-hd-collect
  (fn (self lines pending bodies)
    (if (null? pending)
      (list lines bodies)
      (let ((p (first pending)))
        (let ((taken (%sh-hd-take lines (first p) (first (rest p))
                                  (first (rest (rest p))))))
          (self (first (rest taken)) (rest pending)
            (pair (%sh-heredoc (first taken) (first (rest (rest p))))
                  bodies)))))))

(def %sh-hd-walk
  (fn (self lines marked? out bodies stack)
    (match
      ((null? lines) (list (%sh-hd-text (reverse out)) (reverse bodies)))
      ((%sh-hd-passes? (first lines) marked?)
        (self (rest lines) marked? (pair (first lines) out) bodies stack))
      (#t
        (do
          (def scanned (%sh-hd-scan-line (%sh-hd-line-text (first lines))
                                         (length bodies) stack))
          (def collected (%sh-hd-collect (rest lines) (first (rest scanned)) bodies))
          (self (first collected)
                marked?
                (pair (first scanned) out)
                (first (rest collected))
                (first (rest (rest scanned)))))))))

; The lines of TEXT, each with its newline: (MARKED? . LINES).  One newline is
; added first, so the last line is read however TEXT ends, and the lines are
; the pieces TEXT cuts into at its newlines, the empty one after a final
; newline included.  The compiled line base reads them once it is active
; (ash/tokens.x), and MARKS them: a line the scan must see comes back in a
; list.  Until then, and wherever it cannot be, %sh-hd-cut reads them unmarked
; -- a body is never scanned, so its lines are never asked -- and the walk asks
; a line itself (%sh-hd-passes?).
(def %sh-hd-lines
  (fn (_ text)
    (do
      (sh-hd-jit-tick! (string-length text))
      (def s (string-append text "\n"))
      (if (eq? (sh-hd-jit) (lit active))
        (pair #t (token-read-str (sh-hd-raw) s))
        (pair () (%sh-hd-cut s 0 0 (string-length s) ()))))))

; S, which ends in a newline, cut after each newline from I.
(def %sh-hd-cut
  (fn (self s i start n acc)
    (match
      ((fx<? i n)
        (if (= (string-ref s i) 10)
          (self s (fx+ i 1) (fx+ i 1) n (pair (substring s start (fx+ i 1)) acc))
          (self s (fx+ i 1) start n acc)))
      (#t (reverse acc)))))

; Whether a line passes the walk whole: a plain line opens no here-document and
; changes no state, whatever state it is read in.  A marked line is plain when
; it is a string; an unmarked one is plain when its newline comes before any
; character the scan looks at.
(def %sh-hd-passes?
  (fn (_ t marked?)
    (match
      ((pair? t) ())
      (marked? #t)
      (#t
        (do
          (def n (string-length t))
          (= (%sh-hd-plain-to-nl t 0 n) (fx+ n -1)))))))

; The first index from I holding a newline or a character the scan looks at.
(def %sh-hd-plain-to-nl
  (fn (self s i n)
    (match
      ((fx<? i n)
        (if (= (string-ref s i) 10)
          i
          (if (%sh-hd-stop? (string-ref s i)) i (self s (fx+ i 1) n))))
      (#t n))))

; The text LINES make, less the one newline %sh-hd-lines added.
(def %sh-hd-text
  (fn (_ lines)
    (do
      (def s (%str-concat lines))
      (substring s 0 (- (string-length s) 1)))))

; Lift every here-document out of INPUT, leaving `<<N` behind.  Answers the
; rewritten text; the bodies land in %sh-heredocs.  The lines come from the
; line base (ash/tokens.x).
(def %sh-heredoc-extract
  (fn (_ input)
    ; Nothing to do for the overwhelming majority of input, so the cheap
    ; question is asked first.
    (if (not (%sh-str-has-heredoc-op? input))
      input
      (do
        (def ls (%sh-hd-lines input))
        (def r (%sh-hd-walk (rest ls) (first ls) () () ()))
        (set! %sh-heredocs (first (rest r)))
        (first r)))))

; Whether S holds the character A followed by B anywhere from I on.  Every text
; the shell evaluates is asked this before a pass only some text needs, so it
; builds nothing: a nested match with no `not`, which costs objects of its own.
(def %sh-has-pair?
  (fn (self s i n a b)
    (match
      ((fx<? (fx+ i 1) n)
        (match
          ((= (string-ref s i) a)
            (if (= (string-ref s (fx+ i 1)) b) #t (self s (fx+ i 1) n a b)))
          (#t (self s (fx+ i 1) n a b))))
      (#t ()))))

; `<<`, not `<`.  A single `<` is far too common to gate on -- `$((3<5))` has
; one, and every arithmetic comparison was paying for the whole line-splitting
; pass because of it.
(def %sh-str-has-heredoc-op?
  (fn (_ text) (%sh-has-pair? text 0 (string-length text) #\< #\<)))

; --- Line continuation and dollar-single-quotes --------------------------------
;
; Two things are done to the text between lifting out its here-documents and
; tokenizing it, each wherever it is unquoted: POSIX 2.2.1 and 2.2.4.
;
;   - A backslash before a newline joins the two lines: the pair is removed,
;     wherever a backslash is an escape -- outside quotes and inside double
;     quotes, but not inside single quotes or a comment.
;   - A dollar-single-quote, `$'a\tb'`, is spelled out as the single-quoted
;     text it stands for, its backslash-escapes replaced by what they yield.
;     It is one only outside quotes: inside double quotes `$'` is two
;     characters.  So the tokenizer and the expansions read ordinary single
;     quotes, as they read an ordinary redirection for a here-document.
;
; Here-documents are lifted out first, so a quoted body keeps its backslashes,
; an unquoted one has joined its lines already (%sh-hd-take), and `$'` in a
; body is text.

; A `#` opens a comment where a token could start: at the start of the text,
; or after a blank, a newline or an operator character.
(def %sh-comment-may-follow?
  (fn (_ c)
    (match
      ((sh-ws? c) #t)
      ((= c #\newline) #t)
      (#t (sh-op-start? c)))))

; For a `$` at I, the index of the `)` closing the `$(` it opens, or -1.
(def %sh-subst-close
  (fn (_ s i n)
    (if (and (fx<? (fx+ i 1) n) (= (string-ref s (fx+ i 1)) #\())
      (%sh-cs-end s (fx+ i 2) n 0)
      (- 0 1))))

(def %sh-label-comment 3)

; The edits S needs, latest first: the index of each backslash that joins its
; line to the next, and (START . END) for each dollar-single-quote, from its `$`
; to its closing quote.  LABEL is bare, single-quoted, double-quoted or a
; comment, and START? is whether a `#` here would open a comment.  A command
; substitution is walked as text of its own, up to the parenthesis that closes
; it, so its quotes do not count against the ones around it.  `$$` is passed
; over whole, so the `'` after it opens a single quote.  A dollar-single-quote
; with no closing quote is left as it is written, for the tokenizer to refuse.
(def %sh-text-edits
  (fn (self s i n label start? edits)
    (if (not (fx<? i n))
      edits
      (let ((c (string-ref s i)))
        (match
          ((= label %sh-label-sq)
            (self s (fx+ i 1) n (if (= c #\') %sh-label-bare label) () edits))
          ((= label %sh-label-comment)
            (if (= c #\newline)
              (self s (fx+ i 1) n %sh-label-bare #t edits)
              (self s (fx+ i 1) n label () edits)))
          ((= c #\\)
            (match
              ((not (fx<? (fx+ i 1) n)) edits)
              ((= (string-ref s (fx+ i 1)) #\newline)
                (self s (fx+ i 2) n label start? (pair i edits)))
              (#t (self s (fx+ i 2) n label () edits))))
          ((= c #\$)
            (match
              ((if (= label %sh-label-bare) (%sh-hd-char-at? s (fx+ i 1) n #\') ())
                (do
                  (def e (%sh-dsq-end s (fx+ i 2) n))
                  (if (fx<? e n)
                    (self s (fx+ e 1) n label () (pair (pair i e) edits))
                    edits)))
              ((%sh-hd-char-at? s (fx+ i 1) n #\$) (self s (fx+ i 2) n label () edits))
              (#t
                (do
                  (def e (%sh-subst-close s i n))
                  (if (fx<? i e)
                    ; Past the `)`, still inside the word the substitution is in.
                    (self s (fx+ e 1) n label ()
                      (self s (fx+ i 2) e %sh-label-bare #t edits))
                    (self s (fx+ i 1) n label () edits))))))
          ((= label %sh-label-dq)
            (self s (fx+ i 1) n (if (= c #\") %sh-label-bare label) () edits))
          ((= c #\') (self s (fx+ i 1) n %sh-label-sq () edits))
          ((= c #\") (self s (fx+ i 1) n %sh-label-dq () edits))
          ((and (= c #\#) start?) (self s (fx+ i 1) n %sh-label-comment () edits))
          (#t (self s (fx+ i 1) n label (%sh-comment-may-follow? c) edits)))))))

; The closing quote of a dollar-single-quote whose text starts at I, or N: a
; backslash takes the character after it, so `\'` does not close it.
(def %sh-dsq-end
  (fn (self s i n)
    (match
      ((not (fx<? i n)) n)
      ((= (string-ref s i) #\') i)
      ((= (string-ref s i) #\\) (self s (fx+ i 2) n))
      (#t (self s (fx+ i 1) n)))))

; S with EDITS made, latest first: a backslash-newline pair gone, and a
; dollar-single-quote replaced by its text in single quotes.
(def %sh-apply-edits
  (fn (self s edits end acc)
    (match
      ((null? edits) (ash-join "" (pair (substring s 0 end) acc)))
      ((pair? (first edits))
        (do
          (def from (first (first edits)))
          (def to (rest (first edits)))
          (self s (rest edits) from
                (pair (%sh-single-quote (%sh-dsq-text s (fx+ from 2) to ()))
                      (pair (substring s (fx+ to 1) end) acc)))))
      (#t (self s (rest edits) (first edits)
                (pair (substring s (fx+ (first edits) 2) end) acc))))))

; Most text holds neither a backslash before a newline nor `$'`, quoted or not,
; so that is asked before the walk.
(def %sh-edit-text
  (fn (_ text)
    (let ((n (string-length text)))
      (if (if (%sh-has-pair? text 0 n #\\ #\newline) #t (%sh-has-pair? text 0 n #\$ #\'))
        (%sh-apply-edits text (%sh-text-edits text 0 n %sh-label-bare #t ()) n ())
        text))))

; What S from I to E stands for inside a dollar-single-quote, each
; backslash-escape replaced by what it yields, as BusyBox ash has them
; (shell/ash.c decode_dollar_squote, libbb/process_escape_sequence.c):
;
;   \" \' \\          the character
;   \a \b \f \n \r \t \v   alert, backspace, form feed, newline, carriage
;                     return, tab, vertical tab
;   \xHH              the byte of one or two hex digits
;   \ddd              the byte of one to three octal digits; a digit that
;                     would take the byte past 255 is read and adds nothing
;
; Any other escape is kept as written, backslash and all -- `\e` and `\cX`
; too, which POSIX 2024 also names and BusyBox does not.  A NUL byte is
; dropped and the text after it kept.
(def %sh-dsq-text
  (fn (self s i e out)
    (match
      ((not (fx<? i e)) (ash-join "" (reverse out)))
      ((not (= (string-ref s i) #\\))
        (do
          (def j (%sh-backslash-from s i e))
          (self s j e (pair (substring s i j) out))))
      ((not (fx<? (fx+ i 1) e)) (self s e e (pair "\\" out)))
      (#t
        (do
          (def c (string-ref s (fx+ i 1)))
          (def end (%sh-dsq-escape-end s (fx+ i 1) e c))
          (def v (%sh-dsq-escape-value s (fx+ i 1) end c))
          (match
            ((null? v) (self s end e (pair (substring s i end) out)))
            ((= v 0) (self s end e out))
            (#t (self s end e (pair (%sh-byte-string v) out)))))))))

; Where the escape whose letter C is at I ends.
(def %sh-dsq-escape-end
  (fn (_ s i e c)
    (match
      ((= c #\x) (%sh-hex-end s (fx+ i 1) e (fx+ i 3)))
      ((if (fx<? c #\0) () (fx<? c #\8)) (%sh-octal-end s i e (fx+ i 3)))
      (#t (fx+ i 1)))))

; The byte the escape at I to END yields, or nil for one that yields none:
; `\x` with no digit, or a letter that names nothing.
(def %sh-dsq-escape-value
  (fn (_ s i end c)
    (match
      ((= c #\x) (if (fx<? (fx+ i 1) end) (%sh-ar-digits-value s (fx+ i 1) end 16) ()))
      ((if (fx<? c #\0) () (fx<? c #\8)) (%sh-dsq-octal s i end 0))
      ((= c #\') 39)
      ((= c #\") 34)
      (#t (%sh-echo-escape-code c)))))

; The byte the octal digits from I to END make, as BusyBox reads them: a digit
; that would take it past 255 stops it there.
(def %sh-dsq-octal
  (fn (self s i end v)
    (match
      ((not (fx<? i end)) v)
      ((fx<? 255 (fx+ (fx* v 8) (fx+ (string-ref s i) -48))) v)
      (#t (self s (fx+ i 1) end (fx+ (fx* v 8) (fx+ (string-ref s i) -48)))))))

; The end of the run of hex digits from I, stopping by N and by LIMIT.
(def %sh-hex-end
  (fn (self s i n limit)
    (match
      ((not (fx<? i n)) i)
      ((not (fx<? i limit)) i)
      ((%sh-hex-digit? (string-ref s i)) (self s (fx+ i 1) n limit))
      (#t i))))

(%sh-collect)
; --- Loops and functions read into nodes -----------------------------------
;
; A while, until or for loop is read once, where the evaluator meets it, and a
; function's body at the function's first call, into nodes that run as their
; tokens would: a loop's condition or words and its body, the lists, and-or
; lists and pipelines in them, and the compound commands among those -- ifs,
; cases, groups and loops.  So where each command ends, whether `&&`, `||` or
; `&` follows it, and where each construct's words stand are found once
; however often the loop goes round or the function is called.  A simple
; command's node holds where its words start and where its stage ends, and its
; words and redirections are collected when it runs, as they always are; so
; are the redirections after a compound command.  An if, case, group or
; subshell outside a loop or function is walked over its tokens: it runs once
; where it is, and a read would cost it more than the walk.
;
; The read makes once the walks the evaluator makes each time round: where a
; stage ends (%sh-stage-end), whether a list ends with `&` (%sh-async-end),
; where a skipped operand ends (%sh-operand-end), where the loop's `do` and
; `done` are.  It reads only what those walks agree on -- a skipped operand
; ending where its read ends, a loop's `done` where its body ends and where
; the balanced walks find it, a subshell's `)` where the parens are counted to,
; a construct with redirections after it ending where the skip over it ends --
; and answers nil for anything else, which is then walked over its tokens as
; before.  Malformed input is such a thing, so its errors are raised when and
; where they always were.
;
; A read is (NODE . END), END the tokens after it, where the evaluator would
; leave its cursor.  The nodes:
;
;   (list ITEMS)                      ITEMS each (sync ANDOR) or (async ANDOR)
;   (andor PIPELINE OPS)              OPS each (AND? . PIPELINE)
;   (simple NEGATE TS END ANDOR? STEPS) the command at TS, its stage ending at
;                                     END, STEPS its words read (%sh-simple-steps)
;   (piped NEGATE STAGES ANDOR?)      stages joined by `|`, each its tokens
;   (compound NEGATE STAGES ALONE? ANDOR? NODE)
;   (fn-def NEGATE NAME BODY ANDOR?)  a definition, BODY its tokens
;   (loop KIND COND BODY)             KIND while or until; COND and BODY lists
;   (for VAR IN? WORDS BODY)          WORDS tokens, or the parameters unless IN?
;   (if CLAUSES ELSE)                 CLAUSES each (COND BODY); ELSE a list or nil
;   (case SUBJECT CLAUSES)            CLAUSES each (PATTERNS BODY)
;   (group BODY)
;   (subshell BODY)                   BODY a list, run in a child
;   (redirected NODE REDIRS)          REDIRS the tokens after NODE's construct
;
; ANDOR? says whether an `&&` or `||` follows the pipeline, ALONE? whether a
; compound is its pipeline's one stage, and NODE is the node of a compound
; command that is, or nil.
(def %sh-read-list
  (fn (_ ts) (%sh-read-items (%sh-past-newlines ts) ())))

; The and-or lists from TS, ITEMS those read before it, latest first.
(def %sh-read-items
  (fn (self ts items)
    (match
      ((null? ts) (%sh-read-list-end items ts))
      ((%sh-stop-tok? (first ts)) (%sh-read-list-end items ts))
      (#t (%sh-read-item self ts items (%sh-async-end ts 0))))))

(def %sh-read-list-end
  (fn (_ items ts)
    (pair (%sh-list-node (reverse items)) ts)))

; A list read, with the form it runs as: (list ITEMS FORM).
(def %sh-list-node
  (fn (_ items) (list (lit list) items (%sh-list-form items))))

; ITEMS as a form the evaluator runs, as %sh-run-items runs them: in turn, the
; list's status the last one's, and 0 when there are none.  A form's heads
; are the functions themselves, so it names nothing: the engine's `do` for
; the sequence, and a closure for each item, which runs the item's node.
(def %sh-list-form
  (fn (_ items)
    (match
      ((null? items) (list %sh-set-status 0))
      ((null? (rest items)) (list %sh-list-status (%sh-item-form (first items))))
      (#t (list %sh-list-status (pair do (map %sh-item-form items)))))))

(def %sh-list-status
  (fn (_ r) (match ((null? r) (%sh-set-status 0)) (#t r))))

(def %sh-item-form
  (fn (_ item)
    (match
      ((eq? (first item) (lit sync)) (%sh-andor-form (first (rest item))))
      (#t (list %sh-async (%sh-andor-thunk (first (rest item))))))))

(def %sh-andor-thunk
  (fn (_ node) (fn (_) (%sh-run-andor node))))

(def %sh-andor-form
  (fn (_ node)
    (match
      ((null? (first (rest (rest node)))) (%sh-pipe-form (first (rest node))))
      (#t (list (%sh-andor-thunk node))))))

(def %sh-pipe-form
  (fn (_ node)
    (match
      ((eq? (first node) (lit simple)) (list (%sh-simple-thunk (rest node))))
      (#t (list (%sh-pipe-thunk node))))))

(def %sh-simple-thunk
  (fn (_ parts) (fn (_) (%sh-run-simple parts))))

(def %sh-pipe-thunk
  (fn (_ node) (fn (_) (%sh-run-pipe node))))

; The and-or list at TS, which runs in a child when AMP, where it ends with
; `&`, is not nil.
(def %sh-read-item
  (fn (_ walk ts items amp) (%sh-read-item-at walk items amp (%sh-read-andor ts))))

(def %sh-read-item-at
  (fn (_ walk items amp r)
    (match
      ((null? r) ())
      ((null? amp)
        (%sh-read-item-on walk (pair (list (lit sync) (first r)) items) (rest r)))
      ((same? (rest r) amp)
        (walk (%sh-past-newlines (rest amp))
              (pair (list (lit async) (first r)) items)))
      (#t ()))))

; After an and-or list that ends at E: a separator goes on to the next.
(def %sh-read-item-on
  (fn (_ walk items e)
    (match
      ((null? e) (%sh-read-list-end items e))
      ((%sh-separator? (first e)) (walk (%sh-past-newlines (rest e)) items))
      (#t (%sh-read-list-end items e)))))

(def %sh-read-andor
  (fn (_ ts) (%sh-read-andor-first (%sh-read-pipeline ts))))

(def %sh-read-andor-first
  (fn (_ r)
    (match ((null? r) ()) (#t (%sh-read-andor-ops (first r) (rest r) ())))))

; FIRST, the and-or list's first pipeline, which ends at E, and OPS the
; operands read after it, latest first.
(def %sh-read-andor-ops
  (fn (self first-pipe e ops)
    (match
      ((%sh-and-or-at? e)
        (%sh-read-operand self first-pipe ops
          (= (string-ref (first (rest (first e))) 0) #\&)
          (%sh-past-newlines (rest e))))
      (#t (pair (list (lit andor) first-pipe (reverse ops)) e)))))

; The operand at NEXT, after an `&&` when AND?, an `||` when not.  Skipped, it
; ends where %sh-operand-end says, which must be where its read ends.
(def %sh-read-operand
  (fn (_ walk first-pipe ops and? next)
    (%sh-read-operand-at walk first-pipe ops and? next (%sh-read-pipeline next))))

(def %sh-read-operand-at
  (fn (_ walk first-pipe ops and? next r)
    (match
      ((null? r) ())
      ((same? (%sh-operand-end next 0) (rest r))
        (walk first-pipe (rest r) (pair (pair and? (first r)) ops)))
      (#t ()))))

; The pipeline at TS, past the newlines and any `!` in front of it.
(def %sh-read-pipeline
  (fn (_ ts) (%sh-read-pipeline-at (%sh-past-newlines ts))))

(def %sh-read-pipeline-at
  (fn (_ ts)
    (match
      ((null? ts) (%sh-read-negated () ts))
      ((%sh-bang-tok? (first ts))
        (%sh-read-negated #t (%sh-past-newlines (rest ts))))
      (#t (%sh-read-negated () ts)))))

(def %sh-read-negated
  (fn (_ negate ts)
    (match
      ((%sh-fn-def-toks? ts) (%sh-read-fn-def negate ts))
      ((%sh-compound-at? ts) (%sh-read-compound negate ts))
      (#t (%sh-read-simple negate ts (%sh-stage-end ts 0 0))))))

; A simple command, whose stage ends at END; a `|` there makes a pipeline.
(def %sh-read-simple
  (fn (_ negate ts end)
    (match
      ((%sh-pipe-at? end) (%sh-read-piped negate ts))
      (#t (pair (list (lit simple) negate ts end (%sh-and-or-at? end)
                      (%sh-simple-steps ts end))
                end)))))

; A simple command's tokens read once into STEPS: the tokens from TS to END in
; order, each as %sh-collect-words takes it when the command runs.  A step is
;
;   (0 TEXT)          a field known when it is read: a word that is its own text
;   (1 TEXT TOK)      the command's name, a tok-lit: %sh-name-tok is set to TOK
;   (2 TOK)           an assignment of the leading run, made by %sh-run-cmd
;   (3 TOK ASSIGN?)   a word expanded when it runs, as %sh-expand-tok takes it
;   (4 ROP FD TS)     a redirection onto FD, its target at the head of TS
;   (5 NAME)          a word that is `"$NAME"`: the variable's value, one field
;   (6 NAME TOK)      a word that is `$NAME`: the value split and globbed, TOK
;                     expanded when it would split or glob
;   (7 TREE)          a word that is `"$((EXPR))"`: the number, one field
;   (8 TREE)          a word that is `$((EXPR))`: the number, split
;
; So a command that runs often walks no tokens and asks no token what it is.
; A token the walk stops at before END, and a redirection with no operator or
; no target, is left to the walk: nil, and the walk raises what it raises.
(def %sh-simple-steps
  (fn (_ ts end) (%sh-steps-or-assigns (%sh-steps-from ts end () #t))))

; A command that is assignments and nothing else is read further, into
; (assigns (NAME HOW WHAT) ...): each assignment's name, and its value as
; %sh-apply-assignments would make it --
;
;   (NAME 0 TEXT)   TEXT, a value that is its own text
;   (NAME 1 PARAM)  the value of the variable PARAM, the value being `$PARAM`
;                   or `${PARAM}`
;   (NAME 2 TOK)    the value word TOK expanded, unsplit
;   (NAME 3 TOK)    the assignment word TOK expanded, unsplit, and cut at its
;                   first `=`
;   (NAME 4 TREE)   the number TREE runs to, the value being `$((EXPR))`
;
; The name is plain text that no expansion changes, so a value is expanded
; alone where the whole word was expanded and cut at its `=` -- unless it
; holds an `=` of its own.  A tilde is expanded after an assignment's first
; `=` and not after a later one, and in the value alone the first `=` is
; the value's: `V=a=~/x` assigns a=~/x.
(def %sh-steps-or-assigns
  (fn (_ steps)
    (match
      ((null? steps) steps)
      ((%sh-all-assigns? steps) (pair (lit assigns) (map %sh-assign-spec steps)))
      (#t steps))))

(def %sh-all-assigns?
  (fn (self steps)
    (match
      ((null? steps) #t)
      ((= (first (first steps)) 2) (self (rest steps)))
      (#t ()))))

; The assignment step (2 TOK).
(def %sh-assign-spec
  (fn (_ step)
    (%sh-assign-spec-of (first (rest step)) (%tok-word-val (first (rest step))))))

(def %sh-assign-spec-of
  (fn (_ tok word)
    (%sh-assign-spec-at tok (%sh-assignment-name word) (%sh-assignment-value word))))

(def %sh-assign-spec-at
  (fn (_ tok name value)
    (match
      ((%sh-plain-value? value 0 (string-length value)) (list name 0 value))
      ((%sh-lone-param value) (list name 1 (%sh-lone-param value)))
      (#t (%sh-assign-spec-word tok name value (%sh-lone-arith value %sh-label-bare))))))

; The spec of a value that is one arithmetic expansion, TREE its expression's
; tree, or of a value word.
(def %sh-assign-spec-word
  (fn (_ tok name value tree)
    (match
      ((not (null? tree)) (list name 4 tree))
      ((fx<? -1 (%sh-first-eq value 0 (string-length value))) (list name 3 tok))
      (#t (list name 2 (mk-tok-word value))))))

; Whether VALUE from I to N holds nothing an assignment expands or removes: no
; `$`, backquote, backslash, quote or tilde.  An assignment neither splits nor
; globs.
(def %sh-plain-value?
  (fn (self s i n)
    (match
      ((not (fx<? i n)) #t)
      ((= (string-ref s i) #\$) ())
      ((= (string-ref s i) #\`) ())
      ((= (string-ref s i) #\\) ())
      ((= (string-ref s i) #\') ())
      ((= (string-ref s i) #\") ())
      ((= (string-ref s i) #\~) ())
      (#t (self s (fx+ i 1) n)))))

; The NAME of a VALUE that is `$NAME` or `${NAME}`, or nil.
(def %sh-lone-param
  (fn (_ value)
    (match
      ((fx<? (string-length value) 2) ())
      ((not (= (string-ref value 0) #\$)) ())
      ((= (string-ref value 1) #\{) (%sh-lone-braced value (string-length value)))
      ((%sh-name? (substring value 1 (string-length value)))
        (substring value 1 (string-length value)))
      (#t ()))))

(def %sh-lone-braced
  (fn (_ value n)
    (match
      ((fx<? n 4) ())
      ((not (= (string-ref value (fx+ n -1)) #\})) ())
      ((%sh-name? (substring value 2 (fx+ n -1))) (substring value 2 (fx+ n -1)))
      (#t ()))))

(def %sh-steps-from
  (fn (self ts end steps assign?)
    (match
      ((same? ts end) (reverse steps))
      ((null? ts) ())
      ((%tok-is-word? (first ts))
        (self (rest ts) end (pair (%sh-word-step (first ts) assign?) steps)
          (%sh-next-assign? assign? (first ts) (%tok-word-val (first ts)))))
      ((%tok-is-io? (first ts))
        (%sh-steps-io self (rest ts) end steps assign?
          (%sh-digits-int (%tok-word-val (first ts)))))
      (#t (%sh-steps-redir self ts end steps assign? (%redir-op? (first ts))
            (%default-fd-or (%redir-op? (first ts))))))))

; After the digits of `2>err`: the operator must follow them.
(def %sh-steps-io
  (fn (_ walk ts end steps assign? fd)
    (match
      ((same? ts end) ())
      ((null? ts) ())
      (#t (%sh-steps-redir walk ts end steps assign? (%redir-op? (first ts)) fd)))))

; At the operator ROP, which is nil when the token is none: its target must
; follow it, before END.
(def %sh-steps-redir
  (fn (_ walk ts end steps assign? rop fd)
    (match
      ((null? rop) ())
      ((same? (rest ts) end) ())
      ((null? (rest ts)) ())
      (#t (walk (rest (rest ts)) end (pair (list 4 rop fd (rest ts)) steps)
                assign?)))))

(def %default-fd-or
  (fn (_ rop) (match ((null? rop) ()) (#t (%default-fd rop)))))

; The step for the word TOK where ASSIGN? says what a word there may be: as
; %sh-collect-word and %sh-collect-assign-place take it.
(def %sh-word-step
  (fn (_ tok assign?)
    (match
      ((null? assign?) (%sh-field-step tok))
      ((%sh-assignment-tok? tok)
        (match ((eq? assign? #t) (list 2 tok)) (#t (list 3 tok #t))))
      ((eq? assign? #t)
        (match
          ((eq? (first tok) (lit tok-lit)) (list 1 (%tok-word-val tok) tok))
          (#t (%sh-field-step tok))))
      (#t (%sh-field-step tok)))))

; A word expanded unsplit: a tok-lit and a single-quoted word are their text.
(def %sh-field-step
  (fn (_ tok)
    (match
      ((eq? (first tok) (lit tok-lit)) (list 0 (%tok-word-val tok)))
      ((eq? (first tok) (lit tok-sq)) (list 0 (%tok-word-val tok)))
      (#t (%sh-param-step tok (%sh-lone-param (%tok-word-val tok)))))))

; A word that is one parameter by name, `$NAME` or `${NAME}`, NAME being
; %sh-lone-param's: (5 NAME) in double quotes, (6 NAME TOK) bare.  Any other
; word, NAME nil, is (3 TOK ()).
(def %sh-param-step
  (fn (_ tok name)
    (match
      ((null? name)
        (%sh-arith-step tok (%sh-lone-arith (%tok-word-val tok) (%sh-tok-label tok))))
      ((eq? (first tok) (lit tok-dq)) (list 5 name))
      ((eq? (first tok) (lit tok-word)) (list 6 name tok))
      (#t (list 3 tok ())))))

; A word that is one arithmetic expansion whose expression reads once into
; TREE: (7 TREE) in double quotes, (8 TREE) bare.  Any other word, TREE nil,
; is (3 TOK ()).
(def %sh-arith-step
  (fn (_ tok tree)
    (match
      ((null? tree) (list 3 tok ()))
      ((eq? (first tok) (lit tok-dq)) (list 7 tree))
      ((eq? (first tok) (lit tok-word)) (list 8 tree))
      (#t (list 3 tok ())))))

; The tree of TEXT, read in LABEL, when the text is one arithmetic expansion
; and nothing else and its expression has nothing to expand -- the plan is
; that one arith step, holding its tree (%sh-arith-read) -- or nil.  Only text
; that opens with `$((` is read into a plan to see.
(def %sh-lone-arith
  (fn (_ text label)
    (match
      ((fx<? (string-length text) 6) ())
      ((not (= (string-ref text 0) #\$)) ())
      ((not (= (string-ref text 1) #\()) ())
      ((not (= (string-ref text 2) #\()) ())
      (#t (%sh-plan-arith-tree
            (%sh-word-plan text (string-length text) label ()))))))

(def %sh-plan-arith-tree
  (fn (_ plan)
    (match
      ((null? plan) ())
      ((not (null? (rest plan))) ())
      ((eq? (first (first plan)) (lit arith)) (first (rest (rest (rest (first plan))))))
      (#t ()))))

(def %sh-read-piped
  (fn (_ negate ts)
    (def cur (%mk-cursor ts))
    (def stages (%collect-stages cur ()))
    (pair (list (lit piped) negate stages (%sh-and-or-at? (first cur)))
          (first cur))))

(def %sh-read-compound
  (fn (_ negate ts)
    (def cur (%mk-cursor ts))
    (def stages (%collect-stages cur ()))
    (pair (list (lit compound) negate stages (%sh-compound-alone? stages)
                (%sh-and-or-at? (first cur)) (%sh-read-stage-compound stages))
          (first cur))))

; A definition, as %eval-fn-def reads one: the name, and past the `()` and the
; newlines, the compound command's stage, its body.  A bad name, or no
; compound command, is left to the tokens.
(def %sh-read-fn-def
  (fn (_ negate ts)
    (match
      ((%sh-name? (%tok-word-val (first ts)))
        (%sh-read-fn-body negate (%tok-word-val (first ts))
          (%sh-past-newlines (rest (rest (rest ts))))))
      (#t ()))))

(def %sh-read-fn-body
  (fn (_ negate name ts)
    (match
      ((%sh-compound-at? ts) (%sh-read-fn-end negate name (%mk-cursor ts)))
      (#t ()))))

(def %sh-read-fn-end
  (fn (_ negate name cur)
    (def body (%collect-stage cur () 0 0))
    (pair (list (lit fn-def) negate name body (%sh-and-or-at? (first cur)))
          (first cur))))

; The compound command that is a pipeline's one stage, read, or nil: one that
; ends its stage, or one with only redirections after it.
(def %sh-read-stage-compound
  (fn (_ stages)
    (match
      ((null? (rest stages))
        (%sh-stage-compound-node (first stages) (%sh-read-compound-at (first stages))))
      (#t ()))))

; R, the read of the compound command at the start of the stage TS.  The
; redirections after one are read as %sh-eval-compound-redirected reads them:
; from where the skip over the construct ends, which must be where its read
; ends, and to the end of the stage.
(def %sh-stage-compound-node
  (fn (_ ts r)
    (match
      ((null? r) ())
      ((null? (rest r)) (first r))
      ((not (same? (%sh-skip-compound-walk ts 0 (eq? (first (first ts)) (lit tok-op)))
                   (rest r)))
        ())
      ((%sh-redirs-only? (rest r)) (list (lit redirected) (first r) (rest r)))
      (#t ()))))

; Whether the tokens TS are redirections alone, each with its target, as
; %sh-collect-trailing-redirs reads them to their end.
(def %sh-redirs-only?
  (fn (self ts)
    (match
      ((null? ts) #t)
      ((%redir-op? (first ts)) (%sh-redir-then self (rest ts)))
      ((%tok-is-io? (first ts)) (%sh-io-then self (rest ts)))
      (#t ()))))

(def %sh-redir-then
  (fn (_ walk ts) (match ((null? ts) ()) (#t (walk (rest ts))))))

(def %sh-io-then
  (fn (_ walk ts)
    (match
      ((null? ts) ())
      ((%redir-op? (first ts)) (%sh-redir-then walk (rest ts)))
      (#t ()))))

(def %sh-stage-node
  (fn (_ r) (match ((null? r) ()) ((null? (rest r)) (first r)) (#t ()))))

; The compound command at TS, read, by the word that opens it.
(def %sh-read-compound-at
  (fn (_ ts)
    (match
      ((%tok-is-op? (first ts) "(") (%sh-read-subshell ts))
      ((%sh-word-is? (first ts) "for") (%sh-read-for ts))
      ((%sh-word-is? (first ts) "if") (%sh-read-if ts))
      ((%sh-word-is? (first ts) "case") (%sh-read-case ts))
      ((%sh-word-is? (first ts) "{") (%sh-read-group ts))
      (#t (%sh-read-loop ts)))))

; The while or until loop at TS, read, its END past its `done`; or nil.
(def %sh-read-loop
  (fn (_ ts)
    (match
      ((%sh-word-is? (first ts) "while") (%sh-read-loop-cond (lit while) ts))
      ((%sh-word-is? (first ts) "until") (%sh-read-loop-cond (lit until) ts))
      (#t ()))))

(def %sh-read-loop-cond
  (fn (_ label ts) (%sh-read-loop-do label ts (%sh-read-list (rest ts)))))

; COND, the condition's read: its `do` must follow it.
(def %sh-read-loop-do
  (fn (_ label ts cond)
    (match
      ((null? cond) ())
      ((%sh-spells-at? (%sh-past-newlines (rest cond)) "do")
        (%sh-read-loop-body label ts (first cond)
          (%sh-past-newlines (rest (%sh-past-newlines (rest cond))))))
      (#t ()))))

(def %sh-read-loop-body
  (fn (_ label ts cond start)
    (%sh-read-loop-done label ts cond start (%sh-read-list start))))

(def %sh-read-loop-done
  (fn (_ label ts cond start body)
    (match
      ((null? body) ())
      ((%sh-loop-done? ts start (%sh-past-newlines (rest body)))
        (pair (list (lit loop) label cond (first body))
              (rest (%sh-past-newlines (rest body)))))
      (#t ()))))

; Whether D, past the newlines where the body's read ends, is the loop's
; `done`: spelt so, and where the balanced walks the loop takes out of itself
; find it, from its start at TS and from its body's START.
(def %sh-loop-done?
  (fn (_ ts start d)
    (match
      ((null? d) ())
      ((not (%tok-spells? (first d) "done")) ())
      ((not (same? d (%sh-skip-block-walk (rest ts) 0 %sh-done?))) ())
      (#t (same? d (%sh-skip-block-walk start 0 %sh-done?))))))

(def %sh-spells-at?
  (fn (_ ts word) (match ((null? ts) ()) (#t (%tok-spells? (first ts) word)))))

; The for loop at TS, as %eval-for reads one: its variable, the words after
; `in` or none, and its body, whose `done` must be where the balanced walk
; from the body's start finds it (%sh-skip-past-from); or nil.  The words are
; tokens, expanded each time the loop runs.
(def %sh-read-for
  (fn (_ ts) (%sh-read-for-var (%sh-past-newlines (rest ts)))))

(def %sh-read-for-var
  (fn (_ v)
    (match
      ((null? v) ())
      ((%sh-name? (%tok-word-val (first v)))
        (%sh-read-for-in (%tok-word-val (first v)) (%sh-past-newlines (rest v))))
      (#t ()))))

(def %sh-read-for-in
  (fn (_ var ts)
    (match
      ((%sh-spells-at? ts "in") (%sh-read-for-words var (rest ts) ()))
      (#t (%sh-read-for-do var () () ts)))))

(def %sh-read-for-words
  (fn (self var ts words)
    (match
      ((%sh-for-list-end? ts) (%sh-read-for-do var #t (reverse words) ts))
      (#t (self var (rest ts) (pair (first ts) words))))))

(def %sh-read-for-do
  (fn (_ var in? words ts)
    (%sh-read-for-body var in? words (%sh-past-semicolon (%sh-past-newlines ts)))))

(def %sh-read-for-body
  (fn (_ var in? words d)
    (match
      ((%sh-spells-at? d "do")
        (%sh-read-for-done var in? words (%sh-past-newlines (rest d))
          (%sh-read-list (%sh-past-newlines (rest d)))))
      (#t ()))))

(def %sh-read-for-done
  (fn (_ var in? words start body)
    (match
      ((null? body) ())
      ((%sh-body-done? start (%sh-past-newlines (rest body)))
        (pair (list (lit for) var in? words (first body))
              (rest (%sh-past-newlines (rest body)))))
      (#t ()))))

; Whether D is a `done` the balanced walk from START finds.
(def %sh-body-done?
  (fn (_ start d)
    (match
      ((null? d) ())
      ((not (%tok-spells? (first d) "done")) ())
      (#t (same? d (%sh-skip-block-walk start 0 %sh-done?))))))

; The if at TS, as %eval-if reads one: each condition and its `then` body, to
; the elif, else or fi the balanced walk from the body finds, and an else
; body, to its fi.  Each body that runs is walked from its end to the fi
; (%skip-to-fi), which must find the fi the clauses end at; or nil.
(def %sh-read-if
  (fn (_ ts) (%sh-read-if-clause (%sh-past-newlines (rest ts)) ())))

; The clause whose condition starts at TS, CLAUSES those read before it,
; latest first, each (COND BODY END), END where its body's read ends.
(def %sh-read-if-clause
  (fn (_ ts clauses) (%sh-read-if-then clauses (%sh-read-list ts))))

(def %sh-read-if-then
  (fn (_ clauses cond)
    (match
      ((null? cond) ())
      ((%sh-spells-at? (%sh-past-newlines (rest cond)) "then")
        (%sh-read-if-body clauses (first cond)
          (%sh-past-newlines (rest (%sh-past-newlines (rest cond))))))
      (#t ()))))

(def %sh-read-if-body
  (fn (_ clauses cond start)
    (%sh-read-if-next clauses cond (%sh-read-list start)
      (%sh-skip-block-walk start 0 %sh-elif-else-fi?))))

(def %sh-read-if-next
  (fn (_ clauses cond body x)
    (match
      ((null? body) ())
      ((null? x) ())
      (#t (%sh-read-if-at (pair (list cond (first body) (rest body)) clauses) x)))))

; At X, the elif, else or fi after a clause.
(def %sh-read-if-at
  (fn (_ clauses x)
    (match
      ((%tok-spells? (first x) "elif")
        (%sh-read-if-clause (%sh-past-newlines (rest x)) clauses))
      ((%tok-spells? (first x) "else")
        (%sh-read-if-else clauses (%sh-read-list (%sh-past-newlines (rest x)))))
      (#t (%sh-read-if-end clauses () x)))))

(def %sh-read-if-else
  (fn (_ clauses body)
    (match
      ((null? body) ())
      ((%sh-spells-at? (%sh-past-newlines (rest body)) "fi")
        (%sh-read-if-end clauses (first body) (%sh-past-newlines (rest body))))
      (#t ()))))

; F, the fi, and ELSE the else body or nil.
(def %sh-read-if-end
  (fn (_ clauses else f)
    (match
      ((%sh-if-ends-at? clauses f)
        (pair (list (lit if) (%sh-if-clauses (reverse clauses)) else) (rest f)))
      (#t ()))))

(def %sh-if-ends-at?
  (fn (self clauses f)
    (match
      ((null? clauses) #t)
      ((same? f
         (%sh-skip-block-walk (first (rest (rest (first clauses)))) 0 %sh-fi?))
        (self (rest clauses) f))
      (#t ()))))

; Each (COND BODY END) of CLAUSES as (COND BODY).
(def %sh-if-clauses
  (fn (self clauses)
    (match
      ((null? clauses) ())
      (#t (pair (list (first (first clauses)) (first (rest (first clauses))))
                (self (rest clauses)))))))

; The case at TS, as %eval-case reads one: its subject, its `in`, and each
; clause's patterns and body.  A clause that does not match is walked from its
; `)` to its `;;` or the esac, where the next clause or the case's end is; one
; that runs is walked from its body's end past the esac.  Every way out must
; leave the case at the same place; or nil.
(def %sh-read-case
  (fn (_ ts)
    (match
      ((null? (rest ts)) ())
      ((%sh-spells-at? (%sh-past-newlines (rest (rest ts))) "in")
        (%sh-read-case-clauses (first (rest ts))
          (rest (%sh-past-newlines (rest (rest ts)))) () ()))
      (#t ()))))

; The clause at TS, CLAUSES those read before it, latest first, and ENDS where
; each one that runs leaves the case.
(def %sh-read-case-clauses
  (fn (_ subject ts clauses ends)
    (%sh-read-case-clause subject (%sh-past-newlines ts) clauses ends)))

(def %sh-read-case-clause
  (fn (_ subject ts clauses ends)
    (match
      ((null? ts) (%sh-read-case-end subject clauses ends ts))
      ((%sh-word-is? (first ts) "esac")
        (%sh-read-case-end subject clauses ends (rest ts)))
      (#t (%sh-read-case-pats subject ts clauses ends ())))))

(def %sh-read-case-pats
  (fn (self subject ts clauses ends pats)
    (match
      ((null? ts) ())
      ((%tok-is-op? (first ts) ")")
        (%sh-read-case-body subject (reverse pats) (rest ts) clauses ends))
      ((%tok-is-op? (first ts) "|") (self subject (rest ts) clauses ends pats))
      ((%tok-pattern-paren? (first ts)) (self subject (rest ts) clauses ends pats))
      (#t (self subject (rest ts) clauses ends (pair (first ts) pats))))))

; The body after the `)` at A: read from past the newlines, and walked from A
; to X, its `;;` or the esac.
(def %sh-read-case-body
  (fn (_ subject pats a clauses ends)
    (%sh-read-case-next subject pats (%sh-read-list (%sh-past-newlines a))
      (%sh-skip-block-walk a 0 %sh-case-body-end?) clauses ends)))

(def %sh-read-case-next
  (fn (_ subject pats body x clauses ends)
    (match
      ((null? body) ())
      (#t (%sh-read-case-after subject x (pair (list pats (first body)) clauses)
            (pair (%sh-case-ran-end (rest body)) ends))))))

; Where a body that ends at END leaves the case (%sh-case-ran).
(def %sh-case-ran-end
  (fn (_ end)
    (%sh-past-or-end (%sh-skip-block-walk (%sh-past-dsemi end) 0 %sh-esac?))))

(def %sh-read-case-after
  (fn (_ subject x clauses ends)
    (match
      ((null? x) (%sh-read-case-end subject clauses ends x))
      ((%tok-is-op? (first x) ";;")
        (%sh-read-case-clauses subject (rest x) clauses ends))
      (#t (%sh-read-case-end subject clauses ends (rest x))))))

(def %sh-read-case-end
  (fn (_ subject clauses ends end)
    (match
      ((%sh-all-same? ends end)
        (pair (list (lit case) subject (reverse clauses)) end))
      (#t ()))))

(def %sh-all-same?
  (fn (self l x)
    (match
      ((null? l) #t)
      ((same? (first l) x) (self (rest l) x))
      (#t ()))))

; The group at TS, as %eval-brace-group reads one: its body, to its `}`.
(def %sh-read-group
  (fn (_ ts) (%sh-read-group-end (%sh-read-list (%sh-past-newlines (rest ts))))))

(def %sh-read-group-end
  (fn (_ body)
    (match
      ((null? body) ())
      ((%sh-spells-at? (%sh-past-newlines (rest body)) "}")
        (pair (list (lit group) (first body))
              (rest (%sh-past-newlines (rest body)))))
      (#t ()))))

; The subshell at TS, as %eval-subshell reads one: past the `(` and the
; newlines, its body to the `)` %collect-subshell-tokens stops at, read as the
; child's %sh-eval-body reads the tokens collected, to their end.  An empty
; body leaves the child's status as it was, and is left to its tokens.
(def %sh-read-subshell
  (fn (_ ts)
    (%sh-read-subshell-at (%sh-past-newlines (rest ts))
      (%sh-subshell-close (%sh-past-newlines (rest ts)) 0))))

(def %sh-read-subshell-at
  (fn (_ ts close)
    (match
      ((null? close) ())
      ((same? ts close) ())
      (#t (%sh-read-subshell-end close
            (%sh-stage-node (%sh-read-list (%sh-tokens-before ts close ()))))))))

(def %sh-read-subshell-end
  (fn (_ close body)
    (match
      ((null? body) ())
      (#t (pair (list (lit subshell) body) (rest close))))))

; The tokens of TS in front of the cell END, a list of their own.
(def %sh-tokens-before
  (fn (self ts end toks)
    (match
      ((same? ts end) (reverse toks))
      (#t (self (rest ts) end (pair (first ts) toks))))))

; The `)` in TS that closes a subshell, as %collect-subshell-tokens counts
; parens, or nil when there is none.
(def %sh-subshell-close
  (fn (self ts depth)
    (match
      ((null? ts) ())
      ((%tok-pattern-paren? (first ts)) (self (rest ts) depth))
      ((%tok-is-op? (first ts) "(") (self (rest ts) (fx+ depth 1)))
      ((%tok-is-op? (first ts) ")") (%sh-subshell-close-at self ts depth))
      (#t (self (rest ts) depth)))))

(def %sh-subshell-close-at
  (fn (_ walk ts depth)
    (match ((= depth 0) ts) (#t (walk (rest ts) (fx+ depth -1))))))

(%sh-collect)
; --- Running the nodes ---
;
; Each runs as the evaluator's walk over its tokens runs, and answers what it
; answers: the functions named beside each do the same over a cursor.

; %sh-list-at: an empty list sets the status 0.
(def %sh-run-list
  (fn (_ node) (eval (first (rest (rest node))))))

(def %sh-run-items
  (fn (self items result)
    (match
      ((null? items) (match ((null? result) (%sh-set-status 0)) (#t result)))
      (#t (self (rest items) (%sh-run-item (first items)))))))

(def %sh-run-item
  (fn (_ item)
    (match
      ((eq? (first item) (lit sync)) (%sh-run-andor (first (rest item))))
      (#t (%sh-async (fn (_) (%sh-run-andor (first (rest item)))))))))

; %eval-and-or: an operand runs after `&&` when the status is 0, after `||`
; when it is not, and is passed over otherwise.
(def %sh-run-andor
  (fn (_ node)
    (%sh-run-ops (first (rest (rest node))) (%sh-run-pipe (first (rest node))))))

(def %sh-run-ops
  (fn (self ops result)
    (match
      ((null? ops) result)
      ((%sh-operand-runs? (first (first ops)) result)
        (self (rest ops) (%sh-run-pipe (rest (first ops)))))
      (#t (self (rest ops) result)))))

; %eval-pipeline.
(def %sh-run-pipe
  (fn (_ node)
    (match
      ((eq? (first node) (lit simple)) (%sh-run-simple (rest node)))
      ((eq? (first node) (lit compound)) (%sh-run-compound (rest node)))
      ((eq? (first node) (lit piped)) (%sh-run-piped (rest node)))
      (#t (%sh-run-fn-def (rest node))))))

; PARTS (NEGATE TS END ANDOR?): %sh-pipeline-at and %sh-simple-to.
(def %sh-run-simple
  (fn (_ parts)
    (%sh-pipeline-status (first parts) (first (rest (rest (rest parts))))
      (match
        ((first parts) (%sh-in-condition (fn (_) (%sh-run-simple-at parts))))
        ((first (rest (rest (rest parts))))
          (%sh-in-condition (fn (_) (%sh-run-simple-at parts))))
        (#t (%sh-run-simple-at parts))))))

(def %sh-run-simple-at
  (fn (_ parts)
    (%sh-run-simple-with parts (first (rest (rest (rest (rest parts))))))))

(def %sh-run-simple-with
  (fn (_ parts steps)
    (match
      ((null? steps)
        (%sh-simple-to (%mk-cursor (first (rest parts))) (first (rest (rest parts)))))
      ((eq? (first steps) (lit assigns)) (%sh-run-assigns (rest steps)))
      (#t (%sh-run-steps steps)))))

; A command of assignments alone, SPECS each (NAME HOW WHAT)
; (%sh-steps-or-assigns), run as %eval-simple-cmd and %sh-run-cmd run one
; with no name and no redirection: each value made after the assignments
; before it, and the status the last command substitution's, or 0.
(def %sh-run-assigns
  (fn (_ specs)
    (set! %sh-subst-status ())
    (match ((null? %sh-sweeps?) ()) (#t (%sh-sweep-tick!)))
    (%sh-assigns-go specs)
    (%sh-set-status (match ((null? %sh-subst-status) 0) (#t %sh-subst-status)))))

(def %sh-assigns-go
  (fn (self specs)
    (match
      ((null? specs) ())
      (#t (self (%sh-assign-now specs))))))

; The first of SPECS made: answers the rest.
(def %sh-assign-now
  (fn (_ specs)
    (%sh-var-set! (first (first specs)) (%sh-assign-value (rest (first specs))))
    (rest specs)))

; (HOW WHAT): the value.
(def %sh-assign-value
  (fn (_ v)
    (match
      ((= (first v) 0) (first (rest v)))
      ((= (first v) 1) (%sh-var-value-checked (first (rest v))))
      ((= (first v) 4) (%sh-arith-run (first (rest v))))
      ((= (first v) 2) (%sh-assignment-word (first (rest v))))
      (#t (%sh-assignment-value (%sh-assignment-word (first (rest v))))))))

; %eval-simple-cmd over STEPS (%sh-simple-steps): the words and redirections
; taken in order, each expanded as it is taken, then %sh-run-cmd.
(def %sh-run-steps
  (fn (_ steps)
    (set! %sh-subst-status ())
    (%sh-steps-go steps () ())))

(def %sh-steps-go
  (fn (self steps wds redirs)
    (match
      ((null? steps) (%sh-run-cmd (reverse wds) (reverse redirs)))
      ((= (first (first steps)) 0)
        (self (rest steps) (pair (first (rest (first steps))) wds) redirs))
      ((= (first (first steps)) 3)
        (self (rest steps)
          (%sh-push-fields
            (%sh-expand-tok (first (rest (first steps)))
                            (first (rest (rest (first steps)))))
            wds)
          redirs))
      ((= (first (first steps)) 1)
        (self (rest steps) (%sh-name-step (first steps) wds) redirs))
      ((= (first (first steps)) 2)
        (self (rest steps) (pair (first (rest (first steps))) wds) redirs))
      ((= (first (first steps)) 5)
        (self (rest steps)
          (pair (%sh-var-value-checked (first (rest (first steps)))) wds) redirs))
      ((= (first (first steps)) 6)
        (self (rest steps) (%sh-bare-param (first steps) wds) redirs))
      ((= (first (first steps)) 7)
        (self (rest steps) (pair (%sh-arith-run (first (rest (first steps)))) wds)
          redirs))
      ((= (first (first steps)) 8)
        (self (rest steps) (%sh-bare-arith (first (rest (first steps))) wds) redirs))
      (#t
        (self (rest steps) wds (pair (%sh-redir-step (rest (first steps))) redirs))))))

(def %sh-name-step
  (fn (_ step wds)
    (set! %sh-name-tok (first (rest (rest step))))
    (pair (first (rest step)) wds)))

; (6 NAME TOK): NAME's value split and globbed onto WDS.  An empty value is no
; field, and a value with no IFS character and no glob character in it is the
; one field it would split and glob to.  Any other is TOK expanded.
(def %sh-bare-param
  (fn (_ step wds)
    (def v (%sh-var-value-checked (first (rest step))))
    (match
      ((= (string-length v) 0) wds)
      ((%sh-plain-field? v 0 (string-length v) (%sh-ifs)) (pair v wds))
      (#t (%sh-push-fields (%sh-expand-tok (first (rest (rest step))) ()) wds)))))

; (8 TREE): the number TREE runs to, split onto WDS.  A number holds no glob
; character, and no IFS character unless IFS holds a digit or `-`; the tree
; is run once either way, so an assignment in it is made once.
(def %sh-bare-arith
  (fn (_ tree wds)
    (def v (%sh-arith-run tree))
    (match
      ((%sh-plain-field? v 0 (string-length v) (%sh-ifs)) (pair v wds))
      (#t (%sh-push-fields (%sh-ifs-split v (string-length v) (%sh-ifs)) wds)))))

(def %sh-plain-field?
  (fn (_ v i n ifs)
    (match
      ((eq? ifs %sh-ifs-default) (%sh-plain-default? v i n))
      (#t (%sh-plain-field-ifs? v i n ifs)))))

; Under the default IFS, whose characters are blanks, a character above the
; space that is no glob character is plain: one test a character, where the
; walk below asks the glob set and IFS for each.  A control character is
; left to that walk.
(def %sh-plain-default?
  (fn (self v i n)
    (match
      ((not (fx<? i n)) #t)
      ((not (fx<? #\space (string-ref v i))) (%sh-plain-field-ifs? v i n %sh-ifs-default))
      ((= (string-ref v i) #\*) ())
      ((= (string-ref v i) #\?) ())
      ((= (string-ref v i) #\[) ())
      ((= (string-ref v i) #\\) ())
      (#t (self v (fx+ i 1) n)))))

(def %sh-plain-field-ifs?
  (fn (self v i n ifs)
    (match
      ((not (fx<? i n)) #t)
      ((%sh-char-in? (string-ref v i) %sh-glob-meta) ())
      ((%sh-in-ifs? (string-ref v i) ifs) ())
      (#t (self v (fx+ i 1) n ifs)))))

; (ROP FD TS): the redirection, its target expanded now.
(def %sh-redir-step
  (fn (_ r) (%sh-redir-at (first (rest (rest r))) (first r) (first (rest r)))))

; PARTS (NEGATE STAGES ANDOR?): %sh-run-pipeline-stages.
(def %sh-run-piped
  (fn (_ parts)
    (%sh-pipeline-status (first parts) (first (rest (rest parts)))
      (%sh-run-stages-node (first parts) (first (rest parts))
        (first (rest (rest parts))) ()))))

; PARTS (NEGATE STAGES ALONE? ANDOR? NODE): %sh-compound-pipeline.
(def %sh-run-compound
  (fn (_ parts)
    (%sh-compound-status parts
      (%sh-run-stages-node (first parts) (first (rest parts))
        (first (rest (rest (rest parts))))
        (first (rest (rest (rest (rest parts)))))))))

(def %sh-compound-status
  (fn (_ parts result)
    (match
      ((first (rest (rest parts))) (%sh-compound-done (first parts) result))
      (#t (%sh-pipeline-status (first parts) (first (rest (rest (rest parts))))
            result)))))

; STAGES, or NODE in their place when it is not nil, as a condition when
; NEGATE or ANDOR?.
(def %sh-run-stages-node
  (fn (_ negate stages andor? node)
    (match
      (negate (%sh-in-condition (fn (_) (%sh-run-stages-or stages node))))
      (andor? (%sh-in-condition (fn (_) (%sh-run-stages-or stages node))))
      (#t (%sh-run-stages-or stages node)))))

(def %sh-run-stages-or
  (fn (_ stages node)
    (match
      ((null? node) (%sh-run-stages stages))
      (#t (%sh-run-compound-node node)))))

; PARTS (NEGATE NAME BODY ANDOR?).
(def %sh-run-fn-def
  (fn (_ parts)
    (%sh-pipeline-status (first parts) (first (rest (rest (rest parts))))
      (%sh-define-fn (first (rest parts)) (first (rest (rest parts)))))))

; A function F's body, as %sh-eval-body runs its tokens: the list they read
; into at its first call.  A read that answers nil, or leaves tokens after
; the list, leaves the body to be walked at this call and every later one.
(def %sh-run-fn-body
  (fn (self f)
    (match
      ((same? (rest f) %sh-fn-unread) (self (%sh-read-fn! f)))
      ((null? (rest f)) (%sh-eval-body (first f)))
      (#t (%sh-run-list (rest f))))))

(def %sh-read-fn!
  (fn (_ f)
    (set-rest! f (%sh-stage-node (%sh-read-list (first f))))
    f))

; A compound command's node, by its label.
(def %sh-run-compound-node
  (fn (_ node)
    (match
      ((eq? (first node) (lit loop)) (%sh-run-loop node))
      ((eq? (first node) (lit for)) (%sh-run-for node))
      ((eq? (first node) (lit if)) (%sh-run-if node))
      ((eq? (first node) (lit case)) (%sh-run-case node))
      ((eq? (first node) (lit subshell)) (%sh-run-subshell (first (rest node))))
      ((eq? (first node) (lit redirected)) (%sh-run-compound-redirected node))
      (#t (%sh-run-list (first (rest node)))))))

; %eval-subshell: BODY, a list, run in a child.
(def %sh-run-subshell
  (fn (_ body) (%sh-subshell (fn (_) (%sh-run-list body) %sh-status))))

; %sh-eval-compound-redirected: the redirections collected from their tokens,
; made, the construct run, and the descriptors put back however it ends.  A
; construct whose redirections are not made does not run, and the status is
; set in its place.  NODE is (redirected NODE REDIRS).
(def %sh-run-compound-redirected
  (fn (_ node)
    (%sh-run-compound-with (first (rest node))
      (%sh-collect-trailing-redirs (%mk-cursor (first (rest (rest node)))) ()))))

(def %sh-run-compound-with
  (fn (_ node redirs)
    (def parked (%sh-save-fds redirs))
    (guard (e (%sh-restored-raise parked e))
      (%sh-restored parked
        (match
          ((%sh-setup-redirs redirs) (%sh-run-compound-node node))
          (#t (%sh-set-status %sh-redir-status)))))))

; %eval-for-body: once round for each word, the variable set to it; the loop
; answers the status of its last time round, or 0 with no words, and `break`
; ends it with the status it was given.  NODE is (for VAR IN? WORDS BODY).
(def %sh-run-for
  (fn (_ node)
    (%sh-run-for-words node
      (match
        ((first (rest (rest node)))
          (%sh-expand-words (first (rest (rest (rest node)))) ()))
        (#t %sh-args)))))

; The words of TOKS, each expanded and spliced (%sh-for-words).
(def %sh-expand-words
  (fn (self toks ws)
    (match
      ((null? toks) (reverse ws))
      (#t (self (rest toks)
                (%sh-push-fields (%sh-expand-tok (first toks) ()) ws))))))

(def %sh-run-for-words
  (fn (_ node words)
    (match ((null? words) (%sh-set-status 0)) (#t (%sh-run-for-each node words)))))

(def %sh-run-for-each
  (fn (self node words)
    (%sh-var-set! (first (rest node)) (first words))
    (%sh-run-for-went self node (rest words)
      (%sh-loop-body-run
        (fn (_) (%sh-run-list (first (rest (rest (rest (rest node)))))))))))

(def %sh-run-for-went
  (fn (_ each node more r)
    (match
      ((eq? (first r) (lit break)) (%sh-set-status (rest r)))
      ((null? more) (%sh-set-status (rest r)))
      (#t (each node more)))))

; %eval-if: the first condition that answers 0 runs its body, else the else
; body; the if answers what ran, or 0 when nothing did.  NODE is
; (if CLAUSES ELSE), each clause (COND BODY).
(def %sh-run-if
  (fn (_ node) (%sh-run-if-clauses (first (rest node)) (first (rest (rest node))))))

(def %sh-run-if-clauses
  (fn (self clauses else)
    (match
      ((null? clauses)
        (match
          ((null? else) (%sh-set-status 0))
          (#t (%sh-set-status (%sh-run-list else)))))
      ((= (%sh-in-condition (fn (_) (%sh-run-list (first (first clauses))))) 0)
        (%sh-set-status (%sh-run-list (first (rest (first clauses))))))
      (#t (self (rest clauses) else)))))

; %eval-case: the subject expanded without splitting, and the first clause
; with a pattern that matches runs; the case answers what ran, or 0.  NODE is
; (case SUBJECT CLAUSES), each clause (PATTERNS BODY).
(def %sh-run-case
  (fn (_ node)
    (%sh-run-case-clauses (first (rest (rest node)))
      (%sh-expand-tok-1 (first (rest node))))))

(def %sh-run-case-clauses
  (fn (self clauses word)
    (match
      ((null? clauses) (%sh-set-status 0))
      ((%case-match? (first (first clauses)) word)
        (%sh-set-status (%sh-run-list (first (rest (first clauses))))))
      (#t (self (rest clauses) word)))))

; %eval-while-body and %eval-until-body: the loop answers the status of the
; body that ran last, or 0; `break` ends it with the status it was given.
(def %sh-run-loop
  (fn (_ node) (%sh-run-loop-round node 0)))

(def %sh-run-loop-round
  (fn (self node last)
    (match
      ((%sh-loop-goes? (first (rest node))
         (%sh-in-condition (fn (_) (%sh-run-list (first (rest (rest node)))))))
        (%sh-run-loop-went self node
          (%sh-loop-body-run
            (fn (_) (%sh-run-list (first (rest (rest (rest node)))))))))
      (#t (%sh-set-status last)))))

(def %sh-loop-goes?
  (fn (_ label status)
    (match ((eq? label (lit while)) (= status 0)) (#t (not (= status 0))))))

(def %sh-run-loop-went
  (fn (_ round node r)
    (match
      ((eq? (first r) (lit break)) (%sh-set-status (rest r)))
      (#t (round node (rest r))))))

; --- Public API ---

; Extraction happens once, at the top. A command substitution evaluates a
; fragment whose here-documents the outer pass already lifted; the fragment
; still carries the `<<N` markers, and running the pass again would find `N`,
; consume no body, and overwrite %sh-heredocs. So the substitution path
; evaluates already-extracted text; reading a file (`.` / source) is fresh and
; goes through the full entry.  The text is edited there as well, after the
; extraction (%sh-edit-text), so a fragment's continuations and
; dollar-single-quotes went with the text around it.
(def sh-eval-extracted
  (fn (_ input)
    (let ((tokens (sh-tokenize input)))
      (match
        ((null? tokens) 0)
        ((null? %sh-sweeps?) (%sh-eval-tokens tokens))
        ((%sh-list-longer? tokens %sh-sweep-long)
          (%sh-sweeps-held (fn (_) (%sh-eval-tokens tokens))))
        (#t (%sh-eval-tokens tokens))))))

; One complete command at a time, each marked just before it runs (see
; %sh-mark-walk).  The status is the last command's; text with no command in
; it answers 0.
(def %sh-eval-tokens
  (fn (_ tokens)
    (do
      (def ts (%sh-drop-newlines tokens))
      (if (null? ts)
        (do (set! %sh-status 0) 0)
        (%sh-eval-commands ts)))))

(def %sh-eval-commands
  (fn (self ts)
    (do
      (def marked (%sh-mark-command ts))
      (def cur (%mk-cursor (first marked)))
      (def status (%eval-list cur))
      (%sh-refuse-leftover cur)
      (def more (%sh-drop-newlines (rest marked)))
      (if (null? more) status (self more)))))

(def %sh-drop-newlines
  (fn (self ts)
    (if (if (null? ts) () (eq? (first (first ts)) (lit tok-newline)))
      (self (rest ts))
      ts)))

(def sh-eval
  (fn (_ input)
    (sh-eval-extracted (%sh-edit-text (%sh-heredoc-extract input)))))

(provide ash/eval
  sh-eval sh-eval-extracted
  ; what ash/repl, ash/line and ash/run read; the rebound state goes through
  ; sh-status, sh-arg0!, sh-args! and sh-sweeps!
  sh-status sh-arg0! sh-args! sh-sweeps! sh-exit-shell sh-error-status sh-report
  sh-prompt sh-set sh-str-has-char? sh-var-get sh-field sh-builtin-table
  sh-reserved-words sh-glob-escape-all sh-glob-matches)
