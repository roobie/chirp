#!/usr/bin/env chirp
# dev-proc — the CLI half of the dev-proc skill.
# Mode is never stored separately: it is derived from the .work/ tree on disk.
# Front matter is a restricted YAML subset (scalars, [inline], and "- item" lists).
# Text matching is by hand where the Node original used regexes (Janet has none in core), so
# each helper names the regex it stands for. Paths are POSIX; only ASCII counts as whitespace.
(import ./frontmatter :as fm)
(import ./checkout :prefix "")
(import ./complete)
(import ./options)
(import ./prose)
(import ./find)
(import ./directives :as dirs)
(import ./save)
(import spork/sh)
(import tomlin)

(def TYPES ["project" "milestone" "wave" "slice" "task"]) # high → low
(def PHASES ["initialize" "execute" "finalize"])
(def RECORDS
  {"decision" {:dir "decisions" :prefix "D" :durable true}
   "learning" {:dir "learnings" :prefix "L" :durable true}
   "backlog" {:dir "backlog" :prefix "B" :durable false}})
(def RECORD-KINDS ["decision" "learning" "backlog"])
(def HARVEST-KINDS ["decision" "learning" "backlog" "process"])
(def BASE32 "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567") # RFC 4648
(def HOOK-MARKER "# installed by dev-proc")

(def- b32 ~(+ (range "AZ") (range "27")))
(def- kebab ~(* (+ (range "az") (range "09")) (any (+ (range "az") (range "09") "-"))))
(def- name-peg (peg/compile ~(* ,kebab -1)))
(def- record-id-peg (peg/compile ~(* (<- (set "DLB")) "-" (16 ,b32) -1)))
# Unit ids carry no type, so a rescoped unit keeps its id (and its Work: trailer history).
(def- unit-id-peg (peg/compile ~(* "U-" (16 ,b32) -1)))
(def- label-peg (peg/compile ~(* (+ ,;TYPES) "/" ,kebab -1)))
(def- unit-dir-peg (peg/compile ~(* (<- (* "U-" (16 ,b32))) "-" (<- ,kebab) -1)))
(def- file-id-peg (peg/compile ~(* (<- (* (set "DLB") "-" (16 ,b32))) (+ "-" (* ".md" -1)))))
# record headings read "# D-… Title"
(def- record-title-peg (peg/compile ~(* (set "DLB") "-" (16 ,b32) (some (set " \t\n\r\v\f")) (<- (any 1)))))

# Path of the running script; templates sit next to the scripts directory.
(def- script-path (do (var p (dyn :current-file))
                      (if (string/has-prefix? "/" p) p (string (os/cwd) "/" p))))

# ---------- errors and output

# Exit codes; a program running dev-proc over many directories tells these apart without reading stderr.
(def EXIT-FAILURE 1)
(def EXIT-USAGE 2)
(def EXIT-NO-WORK-DIR 3)
(def EXIT-NOT-FOUND 4)

(defn- die [msg] (error @{:usage msg}))
(defn- strict? [] (= "1" (os/getenv "DEV_PROC_STRICT")))

# JS-style string conversion of a front matter value.
(defn- jstr [v]
  (cond
    (nil? v) "undefined"
    (= v :null) "null"
    (string? v) v
    (indexed? v) (string/join (map jstr v) ",")
    (string v)))

(defn- today []
  (def d (os/date nil true)) # the local calendar day: work done after local midnight belongs to the new day
  (string/format "%04d-%02d-%02d" (d :year) (+ 1 (d :month)) (+ 1 (d :month-day))))

(def- iso-date-peg (peg/compile ~(* (<- (4 :d)) "-" (<- (2 :d)) "-" (<- (2 :d)) -1)))

(defn- leap-year? [y]
  (or (and (= (% y 4) 0) (not= (% y 100) 0)) (= (% y 400) 0)))

(defn- days-in-month [y m]
  (case m
    2 (if (leap-year? y) 29 28)
    4 30 6 30 9 30 11 30
    31))

(defn- valid-iso-date? [s]
  (when (string? s)
    (when-let [[ys ms ds] (peg/match iso-date-peg s)]
      (def y (scan-number ys))
      (def m (scan-number ms))
      (def d (scan-number ds))
      (and (>= y 1) (<= 1 m 12) (<= 1 d (days-in-month y m))))))

(defn- rank [type] (or (index-of type TYPES) -1))

# The placeholders the commands write where the author is to fill in a value. They are matched whole
# (see placeholder?), so a real value that only starts with the word TODO is kept.
(def- READ-IF-TEMPLATE "TODO: when should a future reader load this?")
(def- OWNER-TEMPLATE "TODO: person and/or agent")
(def- CRITERION-TEMPLATE "TODO: observable outcome that proves this unit is done")

(defn- placeholder? [s]
  (def t (fm/jtrim s))
  (or (= t READ-IF-TEMPLATE) (= t OWNER-TEMPLATE) (= t CRITERION-TEMPLATE)))

# A flag's value as a list: absent is empty, a lone string is one item, a repeated flag is its array.
(defn- as-list [v]
  (cond (nil? v) [] (string? v) [v] v))

(defn- list-of [v]
  (def items (as-list v))
  (filter |(and (not (empty? $)) (not (placeholder? $))) items))

# The pieces of a flag that takes a list and may also repeat: each value split on commas, each item
# kept once, as naming one twice is never meant to act twice.
(defn- comma-items [v]
  (distinct (seq [value :in (as-list v) piece :in (string/split "," value)
                  :let [item (fm/jtrim piece)] :when (not (empty? item))]
              item)))

# ---------- paths

(defn- resolve [cwd & segs]
  (var acc cwd)
  (each s segs
    (cond (string/has-prefix? "/" s) (set acc s)
          (not= s "") (set acc (string acc "/" s))))
  (normalize acc))

(defn- basename [p] (last (string/split "/" p)))

# A path as the person reads it: relative to the repo when inside it, absolute when not.
(defn- shown [top p]
  (if (and top (inside? top p)) (let [r (rel top p)] (if (empty? r) "." r)) p))

(defn- exists? [p] (not (nil? (os/stat p))))
# Like exists?, but a dangling symlink is there too: it is something the checkout put in the way.
(defn- present? [p] (not (nil? (os/lstat p))))

(defn- mkdirp [p]
  (var acc "")
  (each seg (string/split "/" p)
    (set acc (string acc seg "/"))
    (unless (or (= seg "") (exists? acc)) (os/mkdir acc))))

(defn- read-file [p] (string (slurp p)))

(def- MAX-RUN-ENTRIES 50000) # all the directory entries one command lists, sized so that their memory stays modest
# A collection scans everything live, and the default interval runs one every 4 MiB allocated, so the
# time to load a big work dir grew with the square of its size.
(def- GC-INTERVAL (* 64 MIB))

# The sorted names in a directory, or nil when it cannot be listed.
(defn- listing [d]
  (let [[ok names] (protect (os/dir d))] (when ok (sort names))))

# Why a directory whose `n` entries do not fit is not read. It names the run's use so far, because the
# folder dropped is the one that came after the budget ran out, not the one that used it.
(defn- over-entries [n budget]
  (def used (- MAX-RUN-ENTRIES (budget :entries)))
  (string "not read: its " n " entries do not fit, as this command already listed " used " of its "
          MAX-RUN-ENTRIES (when-let [[what size] (budget :largest)] (string " (largest: " what " " size ")"))))

# `listing` of the directory `d`, called `what` in a problem line, that the command is to read:
# [names why over?]. The names count against the command's entries `budget` (@{:entries n}); a
# directory past what is left is not listed at all, never cut short (`over?`).
(defn- budgeted-listing [d what budget]
  (def names (listing d))
  (cond
    (nil? names) [nil "cannot be read" false]
    (> (length names) (budget :entries)) [nil (over-entries (length names) budget) true]
    (do (-= (budget :entries) (length names))
        (when (> (length names) (get-in budget [:largest 1] 0)) (put budget :largest [what (length names)]))
        [names nil false])))

# Rewrites an existing document of a work dir via a same-directory temp file and rename, so a crash
# mid-write never leaves a truncated document, preserves the document's permissions, and refuses to
# replace symlinks, special files or unwritable files.
(defn- write-doc [p text]
  (def dir (dirname p))
  (when-let [why (refusal dir :directory)] (error (string "not written: " why)))
  (when-let [why (refusal p :file)] (error (string "not written: " why)))
  # Verify OS write permission before creating a temp file (rename would otherwise replace a
  # read-only file inside a writable directory). O_RDWR without O_TRUNC checks without modifying p.
  (let [[ok probe] (protect (os/open p :rw))]
    (unless ok (error (string "not written: " probe)))
    (:close probe))
  (def existing-mode (band (or (os/lstat p :int-permissions) 8r600) 8r777))
  (def target-mode
    (if-let [mask (dyn :dev-proc/mask)]
      (band existing-mode (bnot mask))
      existing-mode))
  (def tmp (pjoin dir (string ".dev-proc-tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 6))))))
  (def f (os/open tmp :wec 8r600))
  (var renamed false)
  (defer (unless renamed (protect (os/rm tmp)))
    (defer (:close f)
      (:write f text))
    (os/chmod tmp target-mode)
    (os/rename tmp p)
    (set renamed true)))

# Creates the directories `segs` below `base`, or enters those that exist, and returns the path.
# A component that is a link is never written through: it would put files where a checkout says.
(defn- ensure-dir [top base & segs]
  (var dir base)
  (each seg segs
    (set dir (pjoin dir seg))
    (def why (refusal dir :directory))
    (cond
      (nil? why) nil
      (= why NO-FILE) (save/writing |(os/mkdir dir))
      (die (string (shown top dir) ": " why ", so nothing is written there"))))
  dir)

# ---------- git

# git output that counts against a command's `budget` (@{:left bytes}, shared with its documents):
# [code text over?], where a read past `cap` (default the budget) comes back empty and over.
(defn- run-git-budgeted [args dir budget &opt cap clean]
  (def [code out over err] (run-git args dir (min (or cap math/inf) (budget :left)) clean))
  (-= (budget :left) (length out))
  [code out over err])

# One committed document, `git show <spec>`: [text nil], or [nil why] when it is over a document's
# size or what the command may still read, as a work-dir document would be. A missing one is [nil nil].
(defn- git-doc [spec dir budget &opt clean]
  (def left (budget :left))
  (def [code out over] (run-git-budgeted ["show" spec] dir budget MAX-DOC-BYTES clean))
  (cond over [nil (if (< left MAX-DOC-BYTES) OVER-BUDGET TOO-LARGE)]
        (= code 0) [out nil]
        [nil nil]))

# A listing of history (`log`): its text, or a failure naming `what` when it cannot be had whole,
# because a truncated one would be read as if it were complete.
(defn- git-listing [args dir budget what &opt clean]
  (def [code out over] (run-git-budgeted args dir budget nil clean))
  (when over (error (string what " is " OVER-BUDGET)))
  [code out])

(defn- try-listing [args dir budget what &opt clean]
  (def [code out] (git-listing args dir budget what clean))
  (if (= code 0) out ""))

# ---------- front matter

# Sets `k` in place, or adds it after the field `after` when given and present, else at the end.
(defn- fm-set [front k v &opt after]
  (def out (array/slice (or front @[])))
  (if-let [i (find-index |(= ($ 0) k) out)]
    (put out i @[k v])
    (if-let [j (when after (find-index |(= ($ 0) after) out))]
      (array/insert out (+ j 1) @[k v])
      (array/push out @[k v])))
  out)

(defn- dump-doc [front body]
  (def out @[])
  (each p front
    (def [k v] p)
    (cond
      (nil? v) nil
      (indexed? v) (do (array/push out (string k ":"))
                       (each i v (array/push out (string "  - " (fm/yaml-scalar i true)))))
      (array/push out (string k ": " (fm/yaml-scalar v)))))
  (string "---\n" (string/join out "\n") "\n---\n" body))

(defn- template [name vars]
  (def text (read-file (pjoin (dirname script-path) ".." "templates" name)))
  (def n (length text))
  (def out @"")
  (var i 0)
  (while (< i n)
    (var j (+ i 2))
    (if (fm/at? text i "{{")
      (do
        (while (and (< j n) (fm/word? (text j))) (++ j))
        (if (and (> j (+ i 2)) (fm/at? text j "}}"))
          (do (buffer/push out (get vars (string/slice text (+ i 2) j) "")) (set i (+ j 2)))
          (do (buffer/push-byte out (text i)) (++ i))))
      (do (buffer/push-byte out (text i)) (++ i))))
  (string out))

# String.prototype.replace(string, string): `$$ $& $\` $'` are substitution patterns.
(defn- replace-first [text pat repl]
  (def idx (string/find pat text))
  (if (nil? idx)
    text
    (let [before (string/slice text 0 idx)
          after (string/slice text (+ idx (length pat)))
          out @""
          n (length repl)]
      (var k 0)
      (while (< k n)
        (def c (repl k))
        (def d (when (< (+ k 1) n) (repl (+ k 1))))
        (cond
          (and (= c 36) (= d 36)) (do (buffer/push out "$") (+= k 2))
          (and (= c 36) (= d 38)) (do (buffer/push out pat) (+= k 2))
          (and (= c 36) (= d 96)) (do (buffer/push out before) (+= k 2))
          (and (= c 36) (= d 39)) (do (buffer/push out after) (+= k 2))
          (do (buffer/push-byte out c) (++ k))))
      (string before out after))))

# ---------- multiline-regex stand-ins

# /^#\s+(.*)$/m : [start end title] of the first match
(defn- heading-match [body]
  (def n (length body))
  (var res nil)
  (var i 0)
  (while (and (not res) (< i n))
    (when (and (fm/line-start? body i) (= (body i) 35))
      (def j (fm/skip-ws body (+ i 1)))
      (when (> j (+ i 1))
        (def e (fm/eol body j))
        (set res [i e (fm/jtrim (string/slice body j e))])))
    (++ i))
  res)

(defn- title-of [body] (if-let [m (heading-match body)] (m 2) ""))

# Every unfenced "## <heading>" section in `body` as [[p q hend] …]: `hend` is the byte end of the
# heading line (before \r/\n), `p` starts the section text (same offset as `hend`), and `q` is the
# start of the next unfenced "## " heading or EOF.
(defn- section-ranges [body heading]
  (def n (length body))
  (def out @[])
  (var fence nil)
  (var open nil)
  (var pos 0)
  (while (< pos n)
    (def nl (or (string/find "\n" body pos) n))
    (def cr (and (> nl pos) (= (body (- nl 1)) 13)))
    (def lend (if cr (- nl 1) nl))
    (def line (string/slice body pos lend))
    (def next-fence (dirs/fence-step fence line))
    (when (and (nil? fence) (nil? next-fence) (string/has-prefix? "## " line))
      (when open
        (array/push out [(open 0) pos (open 1)])
        (set open nil))
      (when (= heading (string/trimr (string/slice line 3) " \t"))
        (set open [lend lend])))
    (set fence next-fence)
    (set pos (if (< nl n) (+ nl 1) n)))
  (when open (array/push out [(open 0) n (open 1)]))
  out)

(defn- section-range [body heading] (first (section-ranges body heading)))

# the first matching unfenced section's text after the heading line
(defn- section [body heading]
  (if-let [[p q] (section-range body heading)] (string/slice body p q) ""))

# the text of every unfenced section with `heading`, in document order
(defn- all-sections [body heading]
  (map (fn [[p q]] (string/slice body p q)) (section-ranges body heading)))

(defn- need-section [body heading]
  (or (section-range body heading) (die (string "no \"## " heading "\" section"))))

# [text before the first "## " heading, [[heading text] …]]; "## " lines inside code fences are content.
(defn- split-sections [text]
  (def pre @"")
  (def out @[])
  (var fence nil)
  (each raw (string/split "\n" text)
    (def line (if (string/has-suffix? "\r" raw) (string/slice raw 0 -2) raw)) # CRLF files read like LF ones
    (def next-fence (dirs/fence-step fence line))
    (def heading? (and (nil? fence) (nil? next-fence) (string/has-prefix? "## " line)))
    (set fence next-fence)
    (cond
      heading? (array/push out @[(fm/jtrim (string/slice line 3)) @[]])
      (empty? out) (buffer/push pre line "\n")
      (array/push ((last out) 1) line)))
  [(string pre) (map (fn [[h ls]] [h (string/join ls "\n")]) out)])

# The section's body becomes `text`; the heading line and every other section stay as they are.
(defn- replace-section [body heading text]
  (def [_ q hend] (need-section body heading))
  (def t (fm/jtrim text))
  (string (string/slice body 0 hend) "\n" (if (empty? t) "" (string t "\n"))
          (if (< q (length body)) (string "\n" (string/slice body q)) "")))

# `line` joins the section's end, in front of the blank line that separates it from the next one.
(defn- append-to-section [body heading line]
  (def [_ q hend] (need-section body heading))
  (var e q)
  (while (and (> e hend) (fm/ws? (body (- e 1)))) (-- e))
  (string (string/slice body 0 e) "\n" line "\n" (if (< q (length body)) (string "\n" (string/slice body q)) "")))

# /<!--[\s\S]*?-->/ removed, as HTML reads comments: they do not nest, and an unclosed one stays.
(defn- strip-html-comments [text]
  (def clean @"")
  (var i 0)
  (while (< i (length text))
    (def open (string/find "<!--" text i))
    (def close (when open (string/find "-->" text (+ open 4))))
    (if close
      (do (buffer/push clean (string/slice text i open)) (set i (+ close 3)))
      (do (buffer/push clean (string/slice text i)) (set i (length text)))))
  (string clean))

# [[heading text] …] in document order; the template's guidance comments are not content.
(defn- sections-of [body]
  (map (fn [[h t]] [h (fm/jtrim (strip-html-comments t))]) ((split-sections body) 1)))

(def- harvest-item-peg (peg/compile ~(* "- [" (<- (set " xX")) "]" (? " ") (<- (any 1)))))

# Harvest "- [ ] kind: text" lines as {:kind :text :done}; a kind outside decision, learning, backlog and
# process is "other". An indented line right after an item continues it. This is the one reading of
# the section: the finalize gate counts its open items and the JSON lists them.
(defn- harvest-items [text]
  (def items @[])
  (var open nil) # the item an indented line would continue
  (each line (string/split "\n" (strip-html-comments text))
    (if-let [[mark raw] (peg/match harvest-item-peg (fm/jtrim line))]
      (do
        (def rest (fm/jtrim raw))
        (def kind (or (find |(string/has-prefix? (string $ ": ") rest) HARVEST-KINDS) "other"))
        (set open @{:kind kind :done (not= mark " ")
                    :text (if (= kind "other") rest (fm/jtrim (string/slice rest (+ 2 (length kind)))))})
        (array/push items open))
      (if (and open (not (empty? (fm/jtrim line))) (fm/ws? (get line 0)))
        (put open :text (string (open :text) "\n" (fm/jtrim line)))
        (set open nil))))
  items)

(defn- count-open-items [text]
  (length (filter |(not ($ :done)) (harvest-items text))))

# The TODO lines a record kind's template writes, as the author is to replace each with text.
(defn- template-todo-lines [kind]
  (filter |(string/has-prefix? "TODO" $)
          (map fm/jtrim (string/split "\n" (read-file (pjoin (dirname script-path) ".." "templates" (string kind ".md")))))))

# The headings of the sections of `body` that still hold one of the template's TODO lines whole,
# whatever indentation or line ending the author's editor gave it.
(defn- unfilled-sections [body kind]
  (def todo (template-todo-lines kind))
  (map |($ 0)
       (filter (fn [[_ text]] (some |(index-of (fm/jtrim $) todo) (string/split "\n" text)))
               (sections-of body))))

# Removes HTML comments (`<!-- ... -->`) outside fenced code blocks, leaving unclosed comments
# intact as `strip-html-comments` does. Preserves line boundaries so `## ` headings inside a
# comment cannot split or spoof a section.
(defn- strip-unfenced-html-comments [body]
  (def out @"")
  (var pending nil)
  (var fence nil)
  (def lines (string/split "\n" body))
  (for idx 0 (length lines)
    (def raw (lines idx))
    (def nl (if (< (+ idx 1) (length lines)) "\n" ""))
    (def line (if (string/has-suffix? "\r" raw) (string/slice raw 0 -2) raw))
    (if (not (nil? fence))
      (do
        (buffer/push out raw nl)
        (set fence (dirs/fence-step fence line)))
      (if pending
        (if-let [c (string/find "-->" raw)]
          (do
            (set pending nil)
            (var i (+ c 3))
            (var rest-done false)
            (while (and (not rest-done) (< i (length raw)))
              (if-let [o (string/find "<!--" raw i)]
                (do
                  (buffer/push out (string/slice raw i o))
                  (if-let [c2 (string/find "-->" raw (+ o 4))]
                    (set i (+ c2 3))
                    (do
                      (set pending (buffer (string/slice raw o) nl))
                      (set rest-done true))))
                (do
                  (buffer/push out (string/slice raw i) nl)
                  (set rest-done true))))
            (when (and (not rest-done) (nil? pending))
              (buffer/push out nl)))
          (buffer/push pending raw nl))
        (let [next-fence (dirs/fence-step nil line)]
          (if next-fence
            (do
              (set fence next-fence)
              (buffer/push out raw nl))
            (do
              (var i 0)
              (var done false)
              (while (and (not done) (< i (length raw)))
                (if-let [o (string/find "<!--" raw i)]
                  (do
                    (buffer/push out (string/slice raw i o))
                    (if-let [c (string/find "-->" raw (+ o 4))]
                      (set i (+ c 3))
                      (do
                        (set pending (buffer (string/slice raw o) nl))
                        (set done true))))
                  (do
                    (buffer/push out (string/slice raw i) nl)
                    (set done true))))
              (when (and (not done) (nil? pending))
                (buffer/push out nl))))))))
  (when pending (buffer/push out pending))
  (string out))

# Whether one line of `## Evidence` (after stripping HTML comments) is blank or placeholder text.
(defn- evidence-placeholder-line? [line]
  (def t (fm/jtrim line))
  (def item (cond
              (string/has-prefix? "- " t) (fm/jtrim (string/slice t 2))
              (string/has-prefix? "* " t) (fm/jtrim (string/slice t 2))
              t))
  (or (empty? item)
      (= item "-")
      (= item "*")
      (= item "TODO")
      (= item "TODO:")
      (string/has-prefix? "TODO: " item)))

# Whether `## Evidence` is absent, empty, HTML-comment-only, or placeholder lines only.
(defn- empty-evidence? [body]
  (all evidence-placeholder-line?
       (string/split "\n" (section (strip-unfenced-html-comments body) "Evidence"))))

# What git writes into a commit message file for the editor, which tells hooks (they are not told)
# which comment prefix this commit uses: core.commentChar may be `auto`, and then git picks one.
(def- TEMPLATE-LINE " Please enter the commit message")
(def- SCISSORS-TAIL " ------------------------ >8 ------------------------")

(defn- prefix-before [line tail]
  (when-let [i (string/find tail line)]
    (def prefix (string/slice line 0 i))
    (when (peg/match ~(* (some (if-not (+ :w :s) 1)) -1) prefix) prefix)))

# The comment prefix of an edited message file, read off git's template or cut line, or nil.
(defn- template-prefix [lines]
  (some |(or (prefix-before $ TEMPLATE-LINE)
             (when (string/has-suffix? SCISSORS-TAIL $) (prefix-before $ SCISSORS-TAIL)))
        lines))

# The comment prefix for a message file: the template's, else what core.commentString or
# core.commentChar says, else "#". nil when it is `auto` and no template shows the choice.
(defn- comment-prefix [lines top]
  (or (template-prefix lines)
      (let [string-key (fm/jtrim (try-git ["config" "--get" "core.commentString"] top))
            char-key (fm/jtrim (try-git ["config" "--get" "core.commentChar"] top))
            v (if (empty? string-key) char-key string-key)]
        (cond (empty? v) "#" (not= v "auto") v))))

# The message as git stores it: cut at the scissors line, comment lines dropped.
(defn- message-text [lines prefix]
  (def scissors (string prefix SCISSORS-TAIL))
  (def kept @[])
  (each l lines
    (when (= l scissors) (break))
    (unless (string/has-prefix? prefix l) (array/push kept l)))
  (string/join kept "\n"))

# /^<key>\s*(\S+)\s*$/gm : the captured values, e.g. for key "Work:"
(defn- trailer-values [s key]
  (def n (length s))
  (def out @[])
  (var i 0)
  (while (< i n)
    (var next (+ i 1))
    (when (and (fm/line-start? s i) (fm/at? s i key))
      (def w1 (fm/skip-ws s (+ i (length key))))
      (when (< w1 n)
        (var e1 w1)
        (while (and (< e1 n) (not (fm/ws? (s e1)))) (++ e1))
        (def w2 (fm/skip-ws s e1))
        (var p w2)
        (while (and (>= p e1) (not (or (= p n) (= (s p) 10) (= (s p) 13)))) (-- p))
        (when (>= p e1)
          (array/push out (string/slice s w1 e1))
          (set next (max p (+ i 1))))))
    (set i next))
  out)

(defn- work-trailers [s] (trailer-values s "Work:"))

# The Work: values of `msg` (the text of the message file at `path`, comments prefixed by `prefix`)
# that git's own trailer parser does not return, so `interpret-trailers --parse` and %(trailers)
# cannot see them; or nil when git could not be asked. git is asked rather than guessed at: it
# knows what makes a paragraph a trailer block. Only this check asks it; history is still read by
# its bodies. Keys are matched by their `Work:` spelling, so a custom trailer.separators is not handled.
(defn- unparsed-work-trailers [top path prefix msg]
  (def [code out] (run-git ["-c" (string (if (= 1 (length prefix)) "core.commentChar=" "core.commentString=") prefix)
                            "interpret-trailers" "--parse" "--no-divider" path] top))
  (when (= code 0)
    (let [seen (work-trailers out)]
      (distinct (filter |(not (index-of $ seen)) (work-trailers msg))))))

# /^(#{2,}) /gm → '#$1 '
(defn- demote-headings [s]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (when (and (fm/line-start? s i) (= (s i) 35))
      (var k i)
      (while (and (< k (length s)) (= (s k) 35)) (++ k))
      (when (and (>= (- k i) 2) (< k (length s)) (= (s k) 32))
        (buffer/push out "#")))
    (buffer/push-byte out (s i))
    (++ i))
  (string out))

# ---------- document edits
# Each edit is a pure function from a document's text to its new text, so a command and the one that
# applies it later make the same change; the command finds the document, transforms and writes it.

# `f` takes a document's front matter and body and returns [front body].
(defn- edit-doc [text f]
  (def d (fm/parse-doc text))
  (dump-doc ;(f (d :fm) (d :body))))

(def- NOTES "Notes")

# `line` joins the section's end, which an item written before the template had one gets at the end
# of its body; the template's lone TODO is a placeholder the first line replaces.
(defn- append-to-notes [body line]
  (cond
    (not (section-range body NOTES))
    (do
      (var e (length body))
      (while (and (> e 0) (fm/ws? (body (- e 1)))) (-- e))
      (string (string/slice body 0 e) "\n\n## " NOTES "\n" line "\n"))
    (= "TODO" (fm/jtrim (section body NOTES))) (replace-section body NOTES line)
    (append-to-section body NOTES line)))

(defn- noted [text note] (edit-doc text (fn [front body] [front (append-to-notes body (string "- " note))])))

(defn- phased [text to] (edit-doc text (fn [front body] [(fm-set front "phase" to) body])))

# `priority` is a string, or nil to clear it.
(defn- prioritised [text priority] (edit-doc text (fn [front body] [(fm-set front "priority" priority) body])))

# A scalar front matter field as JSON: always a string, a list joined by ", "; nil (left out) when unset.
(defn- fm-string [front k]
  (def v (fm/fm-get front k))
  (fm/some-str (if (string? v) v (string/join (or v []) ", "))))

# A strictly scalar front matter field as JSON: a non-empty string only; lists and empty values are left out.
(defn- fm-scalar [front k]
  (def v (fm/fm-get front k))
  (when (string? v) (fm/some-str v)))

# Legacy template text in ## Next before comments replaced it.
(def- NEXT-TEMPLATE "- TODO")

# Prefix used by `hold` on line 1 of ## Next. Prevents a hold reason from becoming a Markdown
# heading (`## `), opening a code fence (``` / ~~~), or colliding with legacy `- TODO`, and lets
# `release` cleanly remove only the managed hold line while keeping any cursor text below it.
(def- HOLD-PREFIX "Hold: ")

(defn- hold-line-of [reason] (string HOLD-PREFIX reason))

# Splits a unit's ## Next body (with HTML comments removed) into [first-line rest], where
# `first-line` is the first non-blank line (nil if empty or legacy "- TODO") and `rest` is the
# remaining trimmed text after that line (nil if none).
(defn- next-parts [body]
  (def clean (fm/jtrim (strip-html-comments (section body "Next"))))
  (if (or (empty? clean) (= clean NEXT-TEMPLATE))
    [nil nil]
    (let [lines (string/split "\n" clean)
          idx (find-index |(not (empty? (fm/jtrim $))) lines)]
      (if (nil? idx)
        [nil nil]
        [(fm/jtrim (lines idx))
         (fm/some-str (fm/jtrim (string/join (slice lines (+ idx 1)) "\n")))]))))

# Lifts the hold in `field` (and clears `awaiting_since` with `awaiting`). A unit left with open
# children keeps no Next (its present is theirs), so `clear-next?` empties it in the same write.
# On a leaf unit whose Next begins with a managed `Hold: …` line, release removes that line while
# preserving any cursor text below it (hand-written Next lines without `Hold: ` stay untouched).
(defn- released [text field clear-next?]
  (edit-doc text (fn [front body]
                   [(let [f (fm-set front field nil)]
                      (if (= field "awaiting") (fm-set f "awaiting_since" nil) f))
                    (cond
                      (and clear-next? (section-range body "Next"))
                      (replace-section body "Next" "")
                      (and (= field "awaiting") (section-range body "Next"))
                      (let [[first-line rest-text] (next-parts body)]
                        (if (and first-line (string/has-prefix? HOLD-PREFIX first-line))
                          (replace-section body "Next" (or rest-text ""))
                          body))
                      body)])))

# Holds a unit (`awaiting: owner` + `awaiting_since` + leading `Hold: <reason>` line in `## Next`)
# or a backlog item (`needs: owner`, never `awaiting_since`, optionally noting the reason in
# `## Notes`). Holding an already-held unit updates the reason line while keeping its existing
# valid `awaiting_since` and any cursor text below the reason line.
(defn- held [text backlog? reason note-backlog?]
  (edit-doc text
            (fn [front body]
              (if backlog?
                [(fm-set front "needs" "owner")
                 (if note-backlog? (append-to-notes body (string "- held: " reason)) body)]
                (do
                  (need-section body "Next")
                  (def already-held? (not (nil? (fm-string front "awaiting"))))
                  (def existing-since (fm-scalar front "awaiting_since"))
                  (def f1 (fm-set front "awaiting" "owner"))
                  (def f2 (if (and already-held? existing-since (valid-iso-date? existing-since))
                            f1
                            (fm-set f1 "awaiting_since" (today) "awaiting")))
                  (def line (hold-line-of reason))
                  (def [first-line rest-text] (next-parts body))
                  (def kept-cursor
                    (if already-held?
                      rest-text
                      (let [existing (fm/some-str (fm/jtrim (strip-html-comments (section body "Next"))))]
                        (when (and existing (not= existing NEXT-TEMPLATE) (not= existing line))
                          existing))))
                  (def new-next (if kept-cursor (string line "\n\n" kept-cursor) line))
                  [f2 (replace-section body "Next" new-next)])))))

# ---------- model

# One unit, read from its folder `entry` under `dir`/`type`. What is wrong with it is in its :problems.
(defn- load-unit [dir type entry budget]
  (def udir (pjoin dir type entry))
  (def state-path (pjoin udir "STATE.md"))
  (def m (peg/match unit-dir-peg entry))
  (def name (if m (m 1) entry))
  (def unit-problems @[])
  (def u @{:id (if m (m 0) entry) :valid-dir (truthy? m) :label (string type "/" name) :type type :name name
           :dir udir :state-path state-path :body "" :problems unit-problems})
  (unless m (array/push unit-problems (string "directory \"" entry "\" must be U-<16 base32 chars>-<kebab-name>")))
  (if (= (refusal state-path :file) NO-FILE)
    (array/push unit-problems "missing STATE.md")
    (let [[rok raw] (protect (read-doc state-path budget))]
      (if (not rok)
        (do (put u :unread true)
            (array/push unit-problems (string raw)))
        (let [[pok d] (protect (fm/parse-doc raw))]
          (if pok
            (do (put u :fm (d :fm)) (put u :body (d :body))
                (unless (d :fm) (array/push unit-problems "STATE.md has no front matter")))
            (array/push unit-problems (string d)))))))
  u)

# Whether the root's documents are in the repo's history: an out-of-band root has none, so a directive
# there leaves only its in-document mark.
(defn- has-history? [root] (not (root :oob)))

# A root is described by {:dir :base :oob}. :base is the project dir its refs resolve against and
# whose files it owns in commits. An out-of-band (:oob) root is one person's own: it sits outside the
# repo or is git-ignored, and the commit hooks and trailers never ask for it or name it.
# What the root itself has wrong (a link or an unreadable folder where a directory belongs, a work dir
# that is refused) is in its :problems, for check and status to report: it belongs to no unit or record.
# A refused root (:refused) is not read at all. `budget` is shared by all the roots a command loads.
(defn- load-root [desc budget]
  (def dir (desc :dir))
  (def units @[])
  (def records @[])
  (def problems (if (desc :refused) @[(desc :refused)] @[]))
  (var incomplete (truthy? (desc :refused)))
  (def root @{:dir dir :base (desc :base) :oob (desc :oob) :named (desc :named) :scope (desc :scope)
              :refused (desc :refused) :units units :records records :problems problems})
  # The names in a directory to descend into, or nil; a link is reported and left alone.
  (defn enter [path what &opt units?]
    (def why (refusal path :directory))
    (cond
      (nil? why) (let [[names why] (budgeted-listing path what budget)]
                   (when why
                     (array/push problems (string what ": " why))
                     (when units? (set incomplete true)))
                   names)
      (= why LINK) (do (array/push problems (string what ": " LINK ", not followed"))
                       (when units? (set incomplete true))
                       nil)
      (not= why NO-FILE) (do (when units? (set incomplete true)) nil)))
  (unless (desc :refused)
    (each type TYPES
      (when-let [entries (enter (pjoin dir type) type true)]
        (each entry entries
          (def udir (pjoin dir type entry))
          (when-let [_ (enter udir (string type "/" entry) true)]
            (def u (load-unit dir type entry budget))
            (when (u :unread) (set incomplete true))
            (array/push units u)))))
    (each kind RECORD-KINDS
      (def spec (RECORDS kind))
      (when-let [names (enter (pjoin dir (spec :dir)) (spec :dir))]
        (each f names
          (when (string/has-suffix? ".md" f)
            (def file (pjoin dir (spec :dir) f))
            (def m (peg/match file-id-peg f))
            (def id (when m (m 0)))
            (def rec-problems @[])
            (def r @{:kind kind :spec spec :file file :id id :body "" :problems rec-problems})
            (when (or (not id) (not= (string/slice id 0 1) (spec :prefix)))
              (array/push rec-problems (string "filename must start with " (spec :prefix) "-<16 base32 chars>-")))
            (let [[ok d] (protect (fm/parse-doc (read-doc file budget)))]
              (if ok
                (do (put r :fm (d :fm)) (put r :body (d :body))
                    (unless (d :fm) (array/push rec-problems "no front matter")))
                (array/push rec-problems (string d))))
            (array/push records r))))))
  (put root :incomplete incomplete)
  root)

# Whether a loaded unit entry is a genuinely active, valid unit (properly named directory matching
# unit-dir-peg, valid U-… id, and parsed STATE.md front matter).
(defn- active-unit? [u]
  (and (u :valid-dir) (string? (u :id)) (truthy? (peg/match unit-id-peg (u :id))) (truthy? (u :fm))))

(defn- parent-of [u]
  (def p (fm/fm-get (u :fm) "parent"))
  (when (string? p) p))

(defn- children-of [root id] (filter |(= (parent-of $) id) (root :units)))

# A well-formed reference that names nothing active exits EXIT-NOT-FOUND, so a viewer can tell a unit
# closed meanwhile from a failure. A malformed or ambiguous one is a usage error.
(defn- die-not-found [msg] (error @{:not-found msg}))

# Accepts a unit id (U-…) or, as a convenience, its type/name label.
(defn- find-unit [root ref]
  (def by-label (filter |(= ($ :label) ref) (root :units)))
  (def missing (string "no active unit \"" (jstr ref) "\" in " (root :dir)))
  (cond
    (find |(= ($ :id) ref) (root :units)) (find |(= ($ :id) ref) (root :units))
    (> (length by-label) 1) (die (string "\"" (jstr ref) "\" names " (length by-label) " units in " (root :dir) "; use an id"))
    (first by-label) (first by-label)
    (and (string? ref) (or (peg/match unit-id-peg ref) (peg/match label-peg ref))) (die-not-found missing)
    (die missing)))

(defn- show [u] (string (u :id) " " (u :label)))

# The unit a command is going to change. One whose STATE.md could not be read cannot be rewritten, and
# finding that out half-way would leave the work half done.
(defn- find-unit-to-change [root ref]
  (def u (find-unit root ref))
  (unless (u :fm)
    (die (string (show u) " cannot be changed: " (string/join (u :problems) "; "))))
  u)

(defn- find-record [root id]
  (def hit (when id (find |(= ($ :id) id) (root :records))))
  (def missing (string "no record \"" (jstr id) "\" in " (root :dir)))
  (cond
    hit hit
    (and (string? id) (peg/match record-id-peg id)) (die-not-found missing)
    (die missing)))

(defn- backlog-ref? [ref] (and (string? ref) (string/has-prefix? "B-" ref)))

# The backlog item a command names: an id only, as the verbs for backlog items take no label.
(defn- find-backlog [root ref]
  (unless (backlog-ref? ref) (die "a backlog item is named by its id (B-…)"))
  (find-record root ref))

# As find-unit-to-change: an item whose document could not be read cannot be rewritten.
(defn- find-backlog-to-change [root ref]
  (def r (find-backlog root ref))
  (unless (r :fm)
    (die (string (r :id) " cannot be changed: " (string/join (r :problems) "; "))))
  r)

# What a unit or a backlog item is kept in, and how it is held for the owner: `awaiting` holds a
# unit and `needs` a backlog item.
(defn- document-of [target] (or (target :state-path) (target :file)))

(defn- hold-field [target] (if (target :kind) "needs" "awaiting"))

# What a save of `target` (a unit or a record) commits: a unit's whole folder, so that hand edits in it
# go along, or the record's file. A record belongs to no unit, so only a unit names a Work: trailer.
(defn- saved-path [target] (or (target :dir) (target :file)))

(defn- unit-work [target] (when (target :dir) [(target :id)]))

# A unit left with open children keeps no Next (its present is theirs), so lifting its hold empties it.
(defn- release-clears-next? [root target]
  (and (not (target :kind)) (not (empty? (children-of root (target :id))))))

# The person's own root, from `git config dev-proc.root`: clone-local (or global) git config, so it
# never lands in the repo. A relative path is taken from the repo top; git expands a leading ~.
# Outside a git repo there is none: a global setting is meant for the person's repos, and a second
# way to set it would be a second thing to keep in step.
(defn- configured-root [ctx]
  (when (ctx :git)
    (def v (fm/jtrim (try-git ["config" "--type=path" "--get" "dev-proc.root"] (ctx :top))))
    (when (fm/some-str v) (resolve (ctx :top) v))))

(defn- sh-quote [s]
  (if (peg/match ~(* (some (+ (range "az" "AZ" "09") (set "_@%+=:,./-"))) -1) s)
    s
    (string "'" (string/replace-all "'" "'\\''" s) "'")))

# The nearest directory up from `dir` holding a git repo's marker, or nil. A .git directory that
# cannot be entered counts: git fails on it, and that is no absent repo. Git's own words for a
# refusal are localised, so they are never matched.
(defn- marked-repo-top [dir]
  (def git-path (pjoin dir ".git"))
  (def mode (os/stat git-path :mode))
  (cond
    (or (= :file mode)
        (and (= :directory mode) (or (os/stat (pjoin git-path "HEAD")) (nil? (os/lstat (string git-path "/."))))))
    dir
    (not= dir "/") (marked-repo-top (dirname dir))))

# Who keeps the history of the root at `dir`, as {:state …}:
#   :none     in no repo, or git-ignored in the one it sits in
#   :refused  a repo marker is there and git fails on it: :top, :reason (git's first line) and, when
#             only ownership stands in the way, :fix (the command that trusts the repo)
#   :top      a repo keeps it
# A refused repo must not read as none, or one root's archive splits by which user closed the unit.
# A marker git can use from its own top but that discovery does not reach (a ceiling, a filesystem
# boundary, a bare repo) is no refusal either.
(defn- history-of [dir]
  (def real (or (real-path dir) dir))
  (def [code out _ err] (run-git-clean ["rev-parse" "--show-toplevel"] real))
  (if (= code 0)
    (let [top (fm/jtrim out)]
      (if (= 0 (first (run-git-clean ["-c" "core.fsmonitor=false" "check-ignore" "-q" real] top))) {:state :none} {:state :top :top top}))
    (if-let [top (marked-repo-top real)]
      (if (= 0 (first (run-git-clean ["rev-parse" "--git-dir"] top)))
        {:state :none}
        {:state :refused :top top
         :reason (or (find fm/some-str (string/split "\n" (fm/jtrim err))) "git failed on it")
         # A name with control characters cannot be given as a command to paste.
         :fix (when (and (not (peg/find '(+ (range "\x01\x1f") "\x7f") top))
                         (= 0 (first (run-git-clean ["-c" (string "safe.directory=" top) "rev-parse" "--show-toplevel"] real))))
                (string "git config --global --add safe.directory " (sh-quote top)))})
      {:state :none})))

# Names come from the checkout, so they are escaped before they reach a terminal.
(defn- refusal-text [history]
  (string "git refuses the repo at " (dirs/escape (history :top)) ": " (dirs/escape (history :reason))
          (if (history :fix) (string "\n  to trust it, run: " (history :fix)) "")))

# The top of the repo that keeps the history of `dir`'s root, or nil when it has none. A refused repo
# ends the command: nothing may act on it as if it had no history.
(defn- history-top [dir]
  (def history (history-of dir))
  (when (= (history :state) :refused)
    (die (string "cannot tell what keeps the history of " (dirs/escape dir) ":\n  " (refusal-text history))))
  (history :top))

# A refused root is a problem of the root, which status and check list; they work without history.
(defn- note-history-problem [root]
  (def history (history-of (root :dir)))
  (when (= (history :state) :refused)
    (array/push (root :problems) (string "history unavailable: " (string/replace-all "\n  " "; " (refusal-text history))))))

# The removal guard compares the disk with HEAD itself, not through `git status`: status trusts the
# index and its stat cache (assume-unchanged, skip-worktree, a coarse stat check, fsmonitor) and
# does not look inside nested repos, so it can call a changed file clean.

# One run of the clean git for the guard, bounded by the command's budget; a failure ends the removal
# with git's reason.
(defn- guard-git [ctx top what args]
  (def [code out over err] (run-git-budgeted args top (ctx :budget) nil true))
  (when over (die (string "cannot check " what " against HEAD: git output is " OVER-BUDGET)))
  (unless (= code 0)
    (die (string "cannot check " what " against HEAD: " (dirs/escape (fm/jtrim err)))))
  out)

# What is on disk under `shown`/`real` (the same place, as the person and as git's top see it) into
# `found`: :files [shown real mode] for plain files and links, :odd [shown real why] for what no commit
# could hold. A .git inside is a nested repo, whose history goes with the folder. A top path that is
# gone loses nothing; an entry below it that cannot be read is not gone, only hidden.
(defn- walk-disk [ctx shown-path real found what &opt below]
  (def st (os/lstat real))
  (cond
    (nil? st) (when below (array/push (found :odd) [shown-path real "cannot be read"]))
    (= (basename real) ".git") (array/push (found :odd) [shown-path real "a nested repo"])
    (= (st :mode) :directory)
    (let [[names why] (budgeted-listing real (dirs/escape shown-path) (ctx :budget))]
      (when why (die (string "cannot check " what " before removing it: " why)))
      (each n names (walk-disk ctx (pjoin shown-path n) (pjoin real n) found what true)))
    (index-of (st :mode) [:file :link]) (array/push (found :files) [shown-path real (st :mode)])
    (array/push (found :odd) [shown-path real (string "a " (st :mode) ", which no commit holds")])))

(def- HASH-BATCH 100)

# The regular files and links of `found` that HEAD does not hold as they are, as [shown real why].
# "Holds as it is" means what a commit of the file would store, so the hash goes through the file's
# filters (autocrlf, eol, clean) as `git add` would.
(defn- differing [ctx top what found rels]
  (def blobs @{}) # path from top -> [mode oid]
  # A repo with no commit yet holds nothing, so everything under the paths is unsaved.
  (def born (= 0 (first (run-git-clean ["rev-parse" "--verify" "--quiet" "HEAD"] top))))
  (each entry (string/split "\0" (if born (guard-git ctx top what ["--literal-pathspecs" "ls-tree" "-r" "-z" "HEAD" "--" ;rels]) ""))
    (when-let [tab (string/find "\t" entry)]
      (def [mode kind oid] (string/split " " (string/slice entry 0 tab)))
      (when (= kind "blob") (put blobs (string/slice entry (+ tab 1)) [mode oid]))))
  (def lost @[])
  (def plain @[]) # [shown real oid] to hash
  (each [shown-path real mode] (found :files)
    (def held (blobs (rel top real)))
    (cond
      (nil? held) (array/push lost [shown-path real "not in HEAD"])
      (not= (= mode :link) (= (held 0) "120000")) (array/push lost [shown-path real "changed since HEAD"])
      (= mode :link)
      (unless (= (os/readlink real) (guard-git ctx top what ["cat-file" "blob" (held 1)]))
        (array/push lost [shown-path real "changed since HEAD"]))
      (array/push plain [shown-path real (held 1)])))
  (each batch (partition HASH-BATCH plain)
    (def hashes (string/split "\n" (fm/jtrim (guard-git ctx top what ["hash-object" "--" ;(map |($ 1) batch)]))))
    (unless (= (length hashes) (length batch)) (die (string "cannot check " what " against HEAD: git hashed " (length hashes) " of " (length batch) " files")))
    (eachp [i [shown-path real oid]] batch
      (unless (= oid (hashes i)) (array/push lost [shown-path real "changed since HEAD"]))))
  lost)

(def- UNSAVED-SHOWN 10)

# `top`'s ignore rules say which of `files` git would not add: git add -f is then the remedy.
(defn- ignored-among [top files]
  (tabseq [f :in files
           :when (= 0 (first (run-git-clean ["check-ignore" "-q" "--no-index" "--" f] top)))]
    f true))

# A path as git's top sees it: its folder resolved, the path itself not, since a link there is what
# a removal takes out.
(defn- real-of [p] (pjoin (or (real-path (dirname p)) (dirname p)) (basename p)))

# Dies, naming what, when removing `paths` would delete a file that `top`'s history does not hold as
# it is on disk. `top` is nil where there is no history: nothing is deleted there. Where `saved` (the
# root is one dev-proc saves) the remedy for files that can be committed is `dev-proc save`.
(defn- guard-removal [ctx top what paths &opt saved]
  (when top
    (def found @{:files @[] :odd @[]})
    (def reals (map real-of paths))
    (each [p real] (map tuple paths reals) (walk-disk ctx p real found what))
    (def lost @[;(found :odd)])
    (unless (empty? (found :files))
      (array/concat lost (differing ctx top what found (map |(rel top $) reals))))
    (unless (empty? lost)
      (def listed (slice lost 0 (min UNSAVED-SHOWN (length lost))))
      (def ignored (ignored-among top (map |($ 1) listed)))
      (die (string "cannot remove " (dirs/escape what) ": its history does not hold these as they are on disk:\n  "
                   (string/join (map (fn [[p real why]] (string (dirs/escape (shown (ctx :top) p)) " (" why (if (ignored real) ", ignored" "") ")")) listed) "\n  ")
                   (if (> (length lost) UNSAVED-SHOWN) (string "\n  … and " (- (length lost) UNSAVED-SHOWN) " more") "")
                   (if (all |(some (fn [o] (= o $)) (found :odd)) listed)
                     "\nthese cannot be committed as they are: move or remove them, then try again"
                     (if saved "\nsave them first with `dev-proc save`, then try again" "\ncommit them first, then try again"))
                   (if (some |(ignored ($ 1)) listed) "\nignored files need git add -f, or stop ignoring the work dir" ""))))))

# ---------- saving

# A directory may name its own work dir: work_dir in <dir>/.dev-proc.toml, a file the team commits.
# Without the file the name is .work. The setting covers that directory only, not those below it.
# save = true offers that work dir to dev-proc's saves when a person outside the repo names it
# (opt-in-refusal).
(def CONFIG ".dev-proc.toml")
(def DEFAULT-WORK ".work")

# The settings in `text`, which `where` names in a failure: {:work <work dir name> :save <boolean>}.
(defn- parse-config [where text]
  (def [ok cfg] (protect (tomlin/toml->janet text)))
  (unless ok (die (string where ": " cfg)))
  (each k (keys cfg)
    (unless (index-of (string k) ["work_dir" "save"])
      (die (string where ": unknown key \"" k "\"; the keys are work_dir and save"))))
  (def w (get cfg :work_dir))
  (def save (get cfg :save false))
  (when (= w ".git") (die (string where ": work_dir cannot be .git, the repo's own directory")))
  (unless (boolean? save) (die (string where ": save must be true or false")))
  {:save save
   :work (cond
           (nil? w) DEFAULT-WORK
           (and (string? w) (not (empty? w)) (not (index-of w ["." ".."]))
                (not (string/find "/" w)) (not (string/find "\\" w))) w
           (die (string where ": work_dir must be one directory name, such as \".work\"")))})

(defn- read-config [top file]
  (def where (shown top file))
  (def [ok text] (protect (read-doc file)))
  (unless ok (die (string where ": " text)))
  (parse-config where text))

# The settings `file` has in HEAD of the repo at `top`, or nil when HEAD does not hold it as a regular
# file within a document's size. A checkout's own working copy is no offer: it is what a person may
# have edited since.
(defn- committed-config [top file]
  (def literal {"GIT_LITERAL_PATHSPECS" "1"})
  (def [code listed] (run-git-clean ["ls-tree" "HEAD" "--" (rel top file)] top nil literal))
  (when-let [[oid] (and (= code 0) (peg/match ~(* (+ "100644" "100755") " blob " (<- (some :w)) "\t") listed))]
    (def [blob-code text] (run-git-clean ["cat-file" "blob" oid] top MAX-DOC-BYTES))
    (when (= blob-code 0) (parse-config (string (rel top file) " in HEAD") text))))

# The path of the git dir that every checkout and linked worktree of the repo at `dir` shares: what a
# repo is, whereas its tops are only where it is checked out. Submodules have their own.
(defn- repo-identity [dir]
  (def [code out] (run-git-clean ["rev-parse" "--path-format=absolute" "--git-common-dir"] dir))
  (when (= code 0) (real-path (fm/jtrim out))))

# Whether the repo that holds the symlink `link` keeps it, in HEAD or in the index. A link that no
# repo tracks, or that one ignores, is the person's own; a tracked one came with a checkout, which
# can point it anywhere.
(defn- tracked-link? [link]
  (def dir (dirname link))
  (def literal {"GIT_LITERAL_PATHSPECS" "1"})
  (defn lists? [args] (let [[code out] (run-git-clean args dir nil literal)] (and (= code 0) (not (empty? out)))))
  (and (= 0 (first (run-git-clean ["rev-parse" "--show-toplevel"] dir)))
       (or (lists? ["ls-files" "--" (basename link)])
           (lists? ["ls-tree" "HEAD" "--" (basename link)]))))

# The first symlink in the path `dir`, as written, that the repo holding it tracks, or nil.
(defn- first-tracked-link [dir]
  (var p "/")
  (var found nil)
  (each seg (filter fm/some-str (string/split "/" dir))
    (set p (pjoin p seg))
    (when (and (not found) (= :link (os/lstat p :mode)) (tracked-link? p)) (set found p)))
  found)

# Why `root`, which sits inside the larger repo `history`, is not one dev-proc saves, or nil when that
# repo offers it: its holding directory's .dev-proc.toml, as HEAD holds it (a regular file; the working
# copy is not read), sets save = true for this very work dir. A repo's commits belong to whoever reads
# that repo, so only the repo itself may offer a work dir of its own, and never the repo the command
# runs in (any checkout or linked worktree of it), whose commits carry code and docs together.
(defn- opt-in-refusal [root history real]
  (def top (history :top))
  (def run-repo (when (root :run-top) (repo-identity (root :run-top))))
  (def marker (pjoin (dirname real) CONFIG))
  (def larger (string "it is inside the larger repo at " (dirs/escape top)))
  (def offer (string "; the repo may offer its own work dir with a committed " CONFIG " beside it that sets save = true"))
  (def config (committed-config top marker))
  (cond
    (and run-repo (= run-repo (repo-identity top)))
    (string larger ", the one you run in, whose commits carry code and docs together; only another repo can offer its work dir for saves")
    config
    (cond
      (not (config :save)) (string larger ", whose commits are the team's; its committed " CONFIG " does not set save = true")
      (not= (basename real) (config :work))
      (string larger ", whose commits are the team's; its committed " CONFIG " names " (config :work) " as the work dir, not " (basename real)))
    (present? marker) (string larger ", whose commits are the team's; its " CONFIG " beside the root is not committed there as a regular file" offer)
    (string larger ", whose commits are the team's" offer)))

# Whether dev-proc commits for `root` (a table with :dir, :named and :run-top, the top of the repo the
# command runs in): {:top <real path of the repo>}, or {:why <the reason it does not>}. A commit runs the
# repo's hooks and config, which a checkout must not choose, so only a root the person named is saved.
# The repo must be the root's own, or offer the root (opt-in-refusal).
(defn- save-scope [root]
  (def real (or (real-path (root :dir)) (root :dir)))
  (if (not (root :named))
    {:why "it was found by searching, not named with --root, DEV_PROC_ROOT or dev-proc.root, and committing runs the repo's hooks and config, which only the person may choose"}
    (let [history (history-of (root :dir))
          link (first-tracked-link (root :dir))]
      (cond
        link {:link link :why (string "its path passes through the symlink " (dirs/escape link) ", which a repo tracks and so can point anywhere; "
                           "name the real path " (dirs/escape real) " instead")}
        (= (history :state) :refused) {:why (refusal-text history)}
        (= (history :state) :none) {:why "it is in no git repo, or is git-ignored in the one it sits in"}
        (not= (history :top) real)
        (if-let [why (opt-in-refusal root history real)] {:why why} {:top (history :top)})
        {:top real}))))

(defn- scope-of [root]
  (unless (root :scope) (put root :scope (save-scope root)))
  (root :scope))

(defn- saves? [root] (nil? ((scope-of root) :why)))

# Whether a person commits the root's files by hand, as the team does: it has history, and dev-proc
# does not save it.
(defn- committed-by-hand? [root] (and (not (root :oob)) (not (saves? root))))

# What a command changed, for one commit: its subject, the paths it touched, and the trailers that
# make dig find it again. `body` is a person's own words, which stay out of the trailer block.
# `saved-note`, when set, is printed only once the save commit actually succeeds.
(defn- change-of [subject paths &named work supersedes decision body saved-note]
  {:subject subject :paths paths :body body :saved-note saved-note
   :trailers [;(map |["Work" $] (or work []))
              ;(map |["Supersedes" $] (or supersedes []))
              ;(if decision [["Decision" decision]] [])]})

# `paths` of the root as the repo's top names them. The top is a real path and the root may be a
# link, and a path that is already gone has no real path of its own to ask for.
(defn- rels-of [root top paths]
  (def real-root (or (real-path (root :dir)) (root :dir)))
  (distinct (map (fn [p] (let [r (rel top (pjoin real-root (rel (root :dir) p)))] (if (empty? r) "." r))) paths)))

# Commits `change` where dev-proc saves the root: [:saved n], [:clean hidden] or [:failed why] (see
# save/commit); nil where it does not.
(defn- save-run [root change]
  (def scope (scope-of root))
  (unless (scope :why)
    (save/commit (scope :top) (rels-of root (scope :top) (change :paths))
                 {:subject (change :subject) :body (change :body) :trailers (change :trailers)})))

# After a change: the change is made, so a failed save only warns. A nonzero exit would make an agent
# repeat what is already done. A command that wrote and finds nothing to commit has been hidden from
# git, which is said as well.
(defn- save-after [root change]
  (def [state info] (or (save-run root change) []))
  (case state
    :saved (when-let [note (change :saved-note)] (print note))
    :failed (let [msg (when-let [b (change :body)]
                        (string " --message " (sh-quote (save/single-line (string (change :subject) " — " b)))))]
              (eprint "dev-proc: warn  the change is made but not saved: " (dirs/escape info)
                      "\n  save it with `dev-proc save --root " (dirs/escape (sh-quote (root :dir))) (or msg "") "`"))
    :clean (when info
             (eprint "dev-proc: warn  the change is made but git sees nothing to save, as it hides "
                     (dirs/escape (string/join (slice info 0 (min 3 (length info))) ", "))
                     " (assume-unchanged, skip-worktree or git-ignored)"))))

# Before a deletion in a root dev-proc saves: the last version of `paths` goes into history first. A
# failure ends the command with nothing changed, so a file is not lost with its history unwritten; the
# removal guard behind this is then not the only thing between a file and its loss. `name` is what
# the commit calls them, and `work` the units it names.
(defn- save-last-version [root name paths &named work]
  (def change (change-of (string name ": last version") paths :work work))
  (def [state why] (or (save-run root change) []))
  (when (= state :failed)
    (error (string "cannot save " (dirs/escape (change :subject)) " before removing it: " (dirs/escape why)
                   "\n  nothing was changed; fix that, then try again"))))

# What may be done with the documents `paths` (named `what`) the root is about to lose: {:kept true}
# to archive them in closed/, or {:kept false} to delete them, history holding them. It is the only
# way to a plan, and retire takes only a plan, so no removal skips the history lookup and the guard,
# nor the save of what is deleted. `archive?` plans an archive without asking history: a drop applied
# in an out-of-band root.
(defn- plan-removal [ctx root what paths &named name work archive?]
  (if archive?
    {:kept true}
    (do
      (save-last-version root (or name what) paths :work work)
      (let [top (history-top (root :dir))]
        (guard-removal ctx top what paths (saves? root))
        {:kept (nil? top)}))))

# Where a root without history keeps what close and record --supersedes remove. load-root reads only
# the type and record dirs, so nothing in here is seen by status, find or check.
(def CLOSED "closed")

(defn- archive [ctx root path & sub]
  (def dest (pjoin (ensure-dir (ctx :top) (root :dir) CLOSED ;sub) (basename path)))
  (when (exists? dest) (die (string dest " already exists")))
  (os/rename path dest)
  dest)

# A git-ignored file is skipped, as `git ls-files` (all-roots) would skip it: the setting is shared,
# and honouring it in one command but not another would split the commands' view of the repo.
(defn- work-name [top d]
  (def file (pjoin d CONFIG))
  (cond
    (not (present? file)) DEFAULT-WORK
    (and top (inside? top file) (ignored? top file))
    (do (eprint "dev-proc: warn  " (shown top file) " is git-ignored, so it is skipped; commit it to rename the work dir")
        DEFAULT-WORK)
    ((read-config top file) :work)))

# Why a work dir that the repo names, as opposed to one the operator chose, may not be used, or nil.
# A checkout could make it a link to anything: a person's own git-ignored root, the git dir, a place
# outside the repo. Whatever it showed would be what the checkout chose.
(defn- work-dir-refusal [top dir]
  (def real (real-path dir))
  (def real-top (real-path top))
  (def pick "; name the one you mean with --root, DEV_PROC_ROOT or dev-proc.root")
  (cond
    (= :link (os/lstat dir :mode)) (string "work dir is a symlink, so the checkout would pick what it shows" pick)
    (not (and real real-top (inside? real-top real)))
    (string "work dir leads outside the repo (to " (or real "nowhere") "), so it is not read" pick)))

# Whether two paths name the same directory, either lexically or after resolving symlinks.
(defn- same-path? [a b]
  (and a b
       (or (= a b)
           (let [ra (real-path a) rb (real-path b)]
             (and ra rb (= ra rb))))))

# Where a root came from: :named is the operator's own choice (--root, DEV_PROC_ROOT, dev-proc.root),
# :found was found by searching the repo, and :loose is a root found outside a git repo, with no repo
# top to keep it inside. A root given with --root outside a repo is :named.
(defn- root-desc [dir top configured origin run-top]
  # :named, which only the person's own choice sets, is what lets dev-proc commit the root (save-scope);
  # :run-top, the top of the repo the command runs in (nil outside one), is what keeps that repo from
  # offering its own. Canonical aliases of `configured` and symlinks leaving `top` stay out-of-band.
  (def real-top (or (real-path top) top))
  (def real-dir (real-path dir))
  # :found symlinks must reach work-dir-refusal below (so they are refused, not silently :oob).
  (def outside? (or (not (inside? top dir))
                    (and (not= origin :found) real-dir (not (inside? real-top real-dir)))))
  (merge
    (cond
      (or (same-path? dir configured) outside?) {:dir dir :base top :oob true}
      {:dir dir :base (dirname dir) :oob (ignored? top dir)
       :refused (when (= origin :found) (work-dir-refusal top dir))})
    {:named (= origin :named) :run-top run-top}))

(defn- error-text [e] (if (and (table? e) (e :usage)) (e :usage) (string e)))

# `searched` says where the work dir was looked for.
(defn- die-no-work-dir [searched]
  (error @{:no-work-dir (string "no work dir (.work/, or the work_dir of a " CONFIG ") found " searched
                                " — run `dev-proc init`")}))

(defn- die-missing-root [name dir]
  (die (string name " is " dir ", which does not exist — run `dev-proc init`")))

# Every .work/ root in the repo, honouring .gitignore; includes untracked ones, then the
# configured root, if any. Outside a git repo, only the root the command runs against: finding the
# rest would mean walking the tree with git's ignore rules rebuilt by hand.
(defn- all-roots [ctx]
  (unless (ctx :git) (break @[((ctx :root-desc))]))
  (def top (ctx :top))
  (def configured (configured-root ctx))
  (def work-dirs @{}) # dir -> (protect (work-name …)), read once; a bad .dev-proc.toml is a failure
  (defn work-of [d] (unless (work-dirs d) (put work-dirs d (protect (work-name top d)))) (work-dirs d))
  (def roots @{})
  (each f (string/split "\0" (git ["ls-files" "-z" "--cached" "--others" "--exclude-standard"] top))
    (def segs (string/split "/" f))
    (when (= (last segs) CONFIG)
      (def d (pjoin top ;(slice segs 0 -2)))
      (def [ok w] (work-of d))
      (when ok (put roots (pjoin d w) true)))
    (when-let [i (index-of DEFAULT-WORK segs)]
      (def d (pjoin top ;(slice segs 0 i)))
      (def [ok w] (work-of d))
      (when (and ok (= DEFAULT-WORK w)) (put roots (pjoin d DEFAULT-WORK) true))))
  (def out (map |(root-desc $ top configured :found top)
                (sort (filter |(and (present? $) (not (same-path? $ configured))) (keys roots)))))
  # A directory whose .dev-proc.toml cannot be used has no work dir to read; that is its problem to
  # report, not one to stop the others for.
  (each d (sort (keys work-dirs))
    (def [ok e] (work-dirs d))
    (unless ok
      (def fallback (pjoin d DEFAULT-WORK))
      (array/push out {:dir fallback :base d :oob (same-path? fallback configured) :refused (error-text e)})))
  (when (and configured (exists? configured))
    (array/push out (root-desc configured top configured :named top)))
  out)

# The roots a command that needs a work dir reads; a repo with none is "no work dir", unless the
# dev-proc.root it names is missing, which is a failure as it is for every command. The commit hooks
# pass optional: a repo that does not use dev-proc must never have a commit blocked or made noisy.
(defn- required-roots [ctx &opt optional]
  (def roots (all-roots ctx))
  (when (and (empty? roots) (not optional))
    (when-let [configured (configured-root ctx)]
      (die-missing-root "dev-proc.root" configured))
    (die-no-work-dir "in this repo"))
  roots)

# Team work dirs only, filtered before loading so hooks, trailers and bindings never read private
# out-of-band documents or spend the command's budget on them.
(defn- team-roots [ctx]
  (map |(load-root $ (ctx :budget)) (filter |(not ($ :oob)) (all-roots ctx))))

# ---------- worktree binding

# Per-worktree binding file inside this worktree's own git dir (never shared across worktrees and
# never modifies repo-wide git config). Nil outside a git repo.
(defn- bind-file [ctx]
  (when (ctx :git)
    (pjoin (fm/jtrim (git ["rev-parse" "--path-format=absolute" "--git-dir"] (ctx :top))) "dev-proc-bind")))

# Reads the current worktree's binding file: nil when unbound, {:id "U-…"}, or {:problem "…"}.
(defn- read-binding [ctx]
  (when-let [p (bind-file ctx)]
    (def why (refusal p :file))
    (cond
      (= why NO-FILE) nil
      why {:problem (string "worktree binding not read: " why)}
      (let [[ok text] (protect (read-doc p))]
        (if (not ok)
          {:problem (string "worktree binding not read: " text)}
          (let [id (fm/jtrim text)]
            (if (peg/match unit-id-peg id)
              {:id id}
              {:problem (string "worktree binding is malformed: " (dirs/escape id))})))))))

# Writes `id` to this worktree's binding file atomically via a temp file in the worktree's git dir.
(defn- write-binding [ctx id]
  (def p (bind-file ctx))
  (def dir (dirname p))
  (when-let [why (refusal dir :directory)] (error (string "cannot write worktree binding: " why)))
  (def why (refusal p :file))
  (unless (or (nil? why) (= why NO-FILE))
    (error (string "cannot write worktree binding: " why)))
  (def tmp (pjoin dir (string ".dev-proc-bind-tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 6))))))
  (def f (os/open tmp :wec 8r600))
  (var renamed false)
  (defer (unless renamed (protect (os/rm tmp)))
    (defer (:close f)
      (:write f (string id "\n")))
    (os/rename tmp p)
    (set renamed true)))

# Removes this worktree's binding file; returns true if one was removed, false if already unbound.
(defn- clear-binding [ctx]
  (def p (bind-file ctx))
  (def st (os/lstat p))
  (cond
    (nil? st) false
    (= (st :mode) :directory) (error "cannot clear worktree binding: dev-proc-bind is a directory")
    (do (os/rm p) true)))

# Resolves the worktree's binding against active, valid units of team roots only (never out-of-band
# roots). Returns nil when unbound, {:state :problem :problem …}, {:state :active :id :unit :root},
# {:state :unknown :id :why} when a team root could not be fully scanned (refused, unreadable, or
# past the read budget), or {:state :missing :id}. When `hint-root` is given, it is checked first
# and never reloaded during fallback so the shared read/entry budget is not spent twice on it.
(defn- resolve-binding [ctx &opt roots hint-root]
  (when-let [raw (read-binding ctx)]
    (if (raw :problem)
      {:state :problem :problem (raw :problem)}
      (let [id (raw :id)
            hint-team? (and hint-root (not (hint-root :oob)))]
        (or (when (and hint-team? (not (hint-root :refused)))
              (when-let [u (find |(and (= ($ :id) id) (active-unit? $)) (hint-root :units))]
                {:state :active :id id :unit u :root hint-root}))
            (do
              (var incomplete (truthy? (and hint-team? (hint-root :incomplete))))
              (var hit nil)
              (def others
                (if roots
                  (filter |(not (and hint-team? (same-path? ($ :dir) (hint-root :dir)))) roots)
                  (map |(load-root $ (ctx :budget))
                       (filter |(and (not ($ :oob))
                                     (not (and hint-team? (same-path? ($ :dir) (hint-root :dir)))))
                               (all-roots ctx)))))
              (each r others
                (unless (or hit (r :oob))
                  (when (r :incomplete) (set incomplete true))
                  (unless (r :refused)
                    (when-let [u (find |(and (= ($ :id) id) (active-unit? $)) (r :units))]
                      (set hit {:state :active :id id :unit u :root r})))))
              (cond
                hit hit
                incomplete {:state :unknown :id id
                            :why "could not scan all team work dirs (refused, unreadable, or past the read budget)"}
                {:state :missing :id id})))))))

# Populates `parents` (unit-id -> parent-id) from active usable units in `root`.
(defn- add-live-parents [parents root]
  (each u (root :units)
    (when (active-unit? u)
      (when-let [p (parent-of u)]
        (when (peg/match unit-id-peg p) (put parents (u :id) p)))))
  parents)

# Whether `id` equals `bound-id` or walks via `parents` (id -> parent-id) up to `bound-id` (cycle-safe).
(defn- ancestor-matches? [parents bound-id id]
  (var cur id)
  (def seen @{})
  (var matched false)
  (while (and cur (not matched) (not (seen cur)))
    (if (= cur bound-id)
      (set matched true)
      (do (put seen cur true) (set cur (parents cur)))))
  matched)

(defn- nearest-root [cwd top]
  (var d cwd)
  (var res nil)
  (while true
    (def w (pjoin d (work-name top d)))
    (when (present? w) (set res w) (break))
    (when (or (= d top) (= d (dirname d))) (break))
    (set d (dirname d)))
  res)

# 80 random bits, base32 (16 chars, no padding): unique across branches without coordination.
# Used for both units (U-) and records (D-, L-, B-).
(defn- new-ident [prefix]
  (def bytes (os/cryptorand 10))
  (var bits 0)
  (var acc 0)
  (def out @"")
  (each b bytes
    (set acc (bor (blshift acc 8) b))
    (+= bits 8)
    (while (>= bits 5)
      (buffer/push-byte out (BASE32 (band (brshift acc (- bits 5)) 31)))
      (-= bits 5))
    (set acc (band acc 255))) # only the low `bits` (< 5) bits are still needed
  (string prefix "-" out))

(defn- slugify [s]
  (def out @"")
  (var dash false)
  (each c (string/ascii-lower s)
    (if (or (<= 97 c 122) (<= 48 c 57))
      (do (buffer/push-byte out c) (set dash false))
      (unless dash (buffer/push-byte out 45) (set dash true))))
  (var t (string out))
  (while (string/has-prefix? "-" t) (set t (string/slice t 1)))
  (while (string/has-suffix? "-" t) (set t (string/slice t 0 -2)))
  (set t (if (> (length t) 50) (string/slice t 0 50) t))
  (while (string/has-suffix? "-" t) (set t (string/slice t 0 -2)))
  t)

# ---------- JSON, in the exact shape of JSON.stringify(x, null, 2)

(defn- jobj [& kvs] {:obj (partition 2 kvs)})

(defn- jesc [s]
  (def b @"\"")
  (each c s
    (cond
      (= c 34) (buffer/push b "\\\"")
      (= c 92) (buffer/push b "\\\\")
      (= c 8) (buffer/push b "\\b")
      (= c 12) (buffer/push b "\\f")
      (= c 10) (buffer/push b "\\n")
      (= c 13) (buffer/push b "\\r")
      (= c 9) (buffer/push b "\\t")
      (< c 32) (buffer/push b (string/format "\\u%04x" c))
      (buffer/push-byte b c)))
  (buffer/push b "\"")
  (string b))

(defn- jenc [v ind]
  (def inner (string ind "  "))
  (cond
    (or (nil? v) (= v :null)) "null"
    (boolean? v) (string v)
    (number? v) (string v)
    (string? v) (jesc v)
    (and (struct? v) (v :obj))
    (let [pairs (filter |(not (nil? ($ 1))) (v :obj))]
      (if (empty? pairs)
        "{}"
        (string "{\n" (string/join (map (fn [[k x]] (string inner (jesc k) ": " (jenc x inner))) pairs) ",\n") "\n" ind "}")))
    (indexed? v)
    (if (empty? v)
      "[]"
      (string "[\n" (string/join (map |(string inner (jenc $ inner)) v) ",\n") "\n" ind "]"))
    (error "jenc: unsupported value")))

(defn- print-json [v] (print (jenc v "")))

# What a creating command prints: only the id (--id), one JSON object (--json), or the human lines.
(defn- report [args id obj & lines]
  (cond
    (args "id") (print id)
    (args "json") (print-json obj)
    (each l lines (print l))))

# ---------- gates

(defn- gate-problems [root u to]
  (def front (u :fm))
  (def p @[])
  (when (or (= to "execute") (= to "finalize"))
    (when (empty? (list-of (fm/fm-get front "success_criteria"))) (array/push p "success_criteria is empty"))
    (when (empty? (list-of (fm/fm-get front "owner"))) (array/push p "owner is empty")))
  (when (= to "closed")
    (def phase (fm/fm-get front "phase"))
    (unless (= phase "finalize")
      (array/push p (string "phase is \"" (jstr phase) "\", must be \"finalize\"")))
    (def kids (children-of root (u :id)))
    (unless (empty? kids)
      (array/push p (string "open children: " (string/join (map show kids) ", "))))
    (def open (count-open-items (section (u :body) "Harvest")))
    (when (> open 0)
      (array/push p (string open " unchecked item(s) in ## Harvest — promote or drop them first"))))
  p)

# ---------- commands

# A saved root is the top of its own repo, which exists, so init has nothing there to create or save.
(defn- cmd-init [ctx args]
  (def dir (if-let [d (first (args :pos))]
             (let [p (resolve (ctx :cwd) d)] (pjoin p (work-name (ctx :top) p)))
             (or (when (fm/some-str (args "root")) (resolve (ctx :cwd) (args "root")))
                 (configured-root ctx)
                 (pjoin (ctx :cwd) (work-name (ctx :top) (ctx :cwd))))))
  (if (exists? dir)
    (print "exists: " dir)
    (do
      (mkdirp dir)
      (spit (pjoin dir ".gitkeep") "")
      (print "created " (shown (ctx :top) dir) "/")))
  :unchanged)

(defn- unit-line [u]
  (def front (u :fm))
  (def owner (let [o (string/join (list-of (fm/fm-get front "owner")) ", ")] (if (empty? o) "—" o)))
  (def warn (if (empty? (u :problems)) "" (string "  ⚠ " (string/join (u :problems) "; "))))
  (string (show u) "  [" (jstr (or (fm/fm-get front "phase") "?")) "]  owner: " owner warn))

# A unit with open children that is not held has no cursor of its own: its present is its children.
# A held unit keeps one, as the reason for the hold lasts exactly as long as the hold.
(defn- cursorless? [root u]
  (and (not (empty? (children-of root (u :id)))) (nil? (fm-string (u :fm) "awaiting"))))

# A list field as JSON: always an array, a single string being a list of one; nil (left out) when empty.
(defn- fm-list [front k]
  (def items (list-of (fm/fm-get front k)))
  (unless (empty? items) (array ;items)))

# Section text as an array of {heading, text} in document order: JSON objects decode unordered, and a
# heading may repeat.
(defn- sections-json [body]
  (map (fn [[h t]] (jobj "heading" h "text" t)) (sections-of body)))

# A record's title without the id the template puts before it.
(defn- record-title [r]
  (def t (title-of (r :body)))
  (if-let [m (peg/match record-title-peg t)] (m 0) t))

(defn- harvest-json [body]
  (map |(jobj "kind" ($ :kind) "text" ($ :text) "done" ($ :done)) (harvest-items (section body "Harvest"))))

(def- NEXT-PHASE {"initialize" "execute" "execute" "finalize" "finalize" "closed"})

# The problems keeping a unit from its next phase; none once it is closed.
(defn- unit-gate [root u]
  (if-let [next-phase (NEXT-PHASE (fm/fm-get (u :fm) "phase"))]
    (gate-problems root u next-phase)
    @[]))

(defn- unit-criteria [u] (list-of (fm/fm-get (u :fm) "success_criteria")))

# What a viewer needs of a unit beyond its place in the tree.
(defn- unit-detail [root u]
  ["success_criteria" (unit-criteria u) "gate" (unit-gate root u)
   "sections" (sections-json (u :body)) "harvest" (harvest-json (u :body))])

# The front matter fields a record may carry, by how they read; one its kind lacks is left out.
# Other fields are not passed on.
(def- RECORD-SCALARS ["created" "date" "status" "importance" "priority" "needs"])
(def- RECORD-LISTS ["refs" "supersedes"])

(defn- record-fields [r]
  [;(mapcat |[$ (fm-string (r :fm) $)] RECORD-SCALARS)
   ;(mapcat |[$ (fm-list (r :fm) $)] RECORD-LISTS)])

# `extra` is more key/value pairs, flat, for the end of the object.
(defn- record-json [r detail? &opt extra]
  (jobj "id" (or (r :id) :null) "kind" (r :kind) "title" (title-of (r :body))
        "read_if" (list-of (fm/fm-get (r :fm) "read_if"))
        ;(record-fields r)
        "problems" (r :problems)
        ;(if detail? ["sections" (sections-json (r :body))] [])
        ;(or extra [])))

# ---------- decisions

(def- DECISION-STATUSES ["accepted" "proposed"])

# How much rests on a decision. Local, the reason for one mechanism or value, is the field left out,
# so it has no spelling of its own and writing it is refused.
(def- IMPORTANCE-LEVELS ["cornerstone" "structural"])

(defn- importance-of [r] (when (r :fm) (fm/fm-get (r :fm) "importance")))

(defn- cornerstone? [r] (and (= (r :kind) "decision") (= "cornerstone" (importance-of r))))

# A decision's importance as written, or nil when it is local; other kinds have none, so a stray
# field on one (which check reports) is never shown as if it counted.
(defn- decision-importance [r]
  (when (= (r :kind) "decision") (fm-string (r :fm) "importance")))

# What check holds a record's importance and a decision's status to, as problem lines.
(defn- decision-field-problems [r]
  (def importance (importance-of r))
  (def status (fm/fm-get (r :fm) "status"))
  (def decision? (= (r :kind) "decision"))
  (def problems @[])
  (cond
    (nil? importance) nil
    (not decision?) (array/push problems (string "importance is for decisions only, not a " (r :kind)))
    (not (and (string? importance) (index-of importance IMPORTANCE-LEVELS)))
    (array/push problems (string "importance \"" (jstr importance) "\" is not one of "
                                 (string/join IMPORTANCE-LEVELS ", ") " (a local decision leaves the field out)")))
  (when (and decision? (not (and (string? status) (index-of status DECISION-STATUSES))))
    (array/push problems (if (nil? status)
                           "status is missing (accepted or proposed)"
                           (string "status \"" (jstr status) "\" is not one of " (string/join DECISION-STATUSES ", ")))))
  problems)

# A cornerstone is lowered, removed or superseded only on the owner's word. --force is a speed bump
# that makes the agent stop and ask, not proof that the owner agreed, so the refusal says so.
(defn- guard-cornerstone [r force what]
  (when (and (cornerstone? r) (not force))
    (die (string (r :id) " \"" (record-title r) "\" is a cornerstone: " what " is the owner's call."
                 " Ask the owner, then repeat with --force (a speed bump, not proof of their consent)"))))

# ---------- directives
# The owner's directives are one file that dert appends to and dev-proc only reads (directives.janet
# has the file's rules). What this section adds is where the file is, which checkout we are, and the
# facts about the target and git that each directive's state depends on.

(def- SETTING-LINE (string "git config --global " dirs/SETTING " <the channel file>"))

# Where the channel file is and who said so, or nil when nothing names one. Only the person's own
# global git config counts, never the clone's, so that a checkout cannot choose the channel. The flag
# and DEV_PROC_DIRECTIVES are for tests, as --root and DEV_PROC_ROOT are for work dirs.
(defn- channel-setting [ctx args]
  (if-let [flag (args "directives")]
    {:file (resolve (ctx :cwd) flag) :source (if ((args :from) "directives") "env" "flag")}
    (when-let [v (fm/some-str (fm/jtrim (try-git ["config" "--global" "--type=path" "--get" dirs/SETTING] (ctx :cwd))))]
      {:file v :source "git-config"})))

# The realpath of this repo's main work tree, or nil for a bare repo, which has none.
(defn- main-work-tree [top]
  (def [code out] (run-git ["worktree" "list" "--porcelain"] top))
  (when (= code 0)
    (def lines (string/split "\n" (first (string/split "\n\n" out))))
    (unless (index-of "bare" lines)
      (when-let [l (find |(string/has-prefix? "worktree " $) lines)]
        (real-path (string/slice l 9))))))

# The main work tree of the repo the command runs in, asked of git once.
(defn- checkout-of [ctx]
  (unless (ctx :checkout-read)
    (put ctx :checkout-read true)
    (put ctx :checkout (when (ctx :git) (main-work-tree (ctx :top)))))
  (ctx :checkout))

# The channel as {:file :source :directives :skipped :owner}, or those two with a :problem when it
# cannot be trusted, or nil when no setting names one (and always outside a git repo, which has no
# checkout to apply anything in). Read once per command.
(defn- channel [ctx args]
  (unless (ctx :channel-read)
    (put ctx :channel-read true)
    (when-let [s (and (ctx :git) (channel-setting ctx args))]
      (put ctx :channel
           (merge s (cond
                      (not (string/has-prefix? "/" (s :file))) {:problem (string (s :file) " is not an absolute path")}
                      (nil? (checkout-of ctx)) {:problem "this repo has no main work tree (it is bare), and only a main work tree applies a directive"}
                      (dirs/load-channel (s :file)))))))
  (ctx :channel))

# What is wrong with the channel, as lines: it is never read as "no directives" when it is broken.
(defn- channel-problems [ch]
  (cond
    (nil? ch) @[]
    (ch :problem) @[(string "directives: " (ch :problem))]
    (if-let [s (dirs/skipped-summary (ch :skipped))] @[(string "directives: " s)] @[])))

# id → the commit (reachable from HEAD) that carries `Directive: id`, from one pass over the log,
# which a command makes once however many work dirs it looks at.
(defn- directive-commits [ctx]
  (unless (ctx :directive-commits)
    (def found @{})
    (def log (try-listing ["log" "-z" "-E" "--grep=^Directive: O-" "--format=%h%n%B"] (ctx :top) (ctx :budget)
                          "the log of Directive: trailers"))
    (each block (string/split "\0" log)
      (def [short body] (string/split "\n" block 0 2))
      (each id (trailer-values (or body "") "Directive:")
        (when (and (peg/match dirs/id-peg id) (not (found id))) (put found id short))))
    (put ctx :directive-commits found))
  (ctx :directive-commits))

(defn- directive-target
  "The active unit or backlog item a directive acts on in `root`, or nil."
  [root on]
  (if (string/has-prefix? "U-" on)
    (find |(= ($ :id) on) (root :units))
    (find |(and (= ($ :id) on) (= ($ :kind) "backlog")) (root :records))))

# Sections where a document may hold applied directive marks: Notes on backlog items and units, plus
# legacy Log on units (existing active and archived units may carry marks written before Log was retired).
(defn- mark-headings [name]
  (cond
    (string/has-prefix? "B-" name) [NOTES]
    (or (string/has-prefix? "U-" name) (= name "STATE.md")) [NOTES "Log"]
    []))

# The non-empty mark sections of `body` for `name` (an id or filename), across every matching
# unfenced section in document order.
(defn- mark-texts [body name]
  (seq [h :in (mark-headings name)
        s :in (all-sections body h)
        :when (not (empty? s))]
    s))

# Whether `body` of `name` holds the whole-line mark of directive `id` in Notes (or legacy Log).
(defn- body-marked? [body name id]
  (truthy? (some |(dirs/marked? $ id) (mark-texts body name))))

# The unit or backlog id that an archived file `p` directly under `closed` represents, or nil for
# anything else (decisions, learnings, DESIGN.md, or stray paths under closed/).
(defn- closed-target [closed p]
  (def r (rel closed p))
  (when (and (not (empty? r)) (not (string/has-prefix? ".." r)))
    (def segs (string/split "/" r))
    (cond
      (and (= (length segs) 3) (index-of (segs 0) TYPES) (= (segs 2) "STATE.md"))
      (when-let [m (peg/match unit-dir-peg (segs 1))] (m 0))
      (and (= (length segs) 2) (= (segs 0) "backlog") (string/has-suffix? ".md" (segs 1)))
      (when-let [m (peg/match file-id-peg (segs 1))]
        (when (string/has-prefix? "B-" (m 0)) (m 0))))))

# What a root without history archived in closed/: {:found [[path target-id [mark-section …]] …]
# :skipped [path] :unlisted bool :problems [line]}. Links and unreadable folders are not entered,
# since closed/ is a checkout's to fill too. The folder counts against the command's budgets, so it
# is read once however many directives ask. What is not read is a problem on the root, applied to
# each root table that asks, and its documents are unknown, so they hold no mark: a root's problem
# hides nothing else.
(defn- closed-documents [ctx root]
  (unless (ctx :closed-reads) (put ctx :closed-reads @{}))
  (def reads (ctx :closed-reads))
  (unless (reads (root :dir))
    (def closed (pjoin (root :dir) CLOSED))
    (def found @[])
    (def skipped @[])
    (def problems @[])
    (var unlisted false)
    (defn problem [p why] (array/push problems (string (rel (root :dir) p) ": " why)))
    (defn walk [d]
      (def [names why] (budgeted-listing d (shown (ctx :top) d) (ctx :budget)))
      (when why (set unlisted true) (problem d why))
      (each e (or names [])
        (def p (pjoin d e))
        (cond
          (nil? (refusal p :directory)) (walk p)
          (string/has-suffix? ".md" e)
          (if-let [why (refusal p :file (get-in ctx [:budget :left]))]
            (unless (= why LINK) (array/push skipped p) (problem p (string "not read: " why)))
            (when-let [target-id (closed-target closed p)]
              (let [[ok text] (protect (read-doc p (ctx :budget)))]
                (if ok
                  # Isolate the body without decoding YAML so malformed metadata cannot act as body.
                  (let [{:raw raw :body body} (fm/split-doc text)]
                    (when raw
                      (array/push found [p target-id (mark-texts body target-id)])))
                  (do (array/push skipped p) (problem p text)))))))))
    (when (nil? (refusal closed :directory)) (walk closed))
    (put reads (root :dir) {:found found :skipped skipped :unlisted unlisted :problems problems}))
  (def read (reads (root :dir)))
  (each line (read :problems)
    (unless (index-of line (root :problems)) (array/push (root :problems) line)))
  read)

# The documents archived in closed/ that hold the mark of the directive `id` (scoped to target `on`
# when given, so a copied mark in another archived target never marks a different target).
(defn- closed-marks [ctx root id &opt on]
  (seq [[p target-id texts] :in ((closed-documents ctx root) :found)
        :when (and (or (nil? on) (= target-id on))
                   (some |(dirs/marked? $ id) texts))]
    p))

# Why the archive may hold the mark of the directive `id` unseen, or nil: a folder that was not
# listed could hold any target, a document that was not read only its own.
(defn- closed-unread [ctx root on]
  (def closed (pjoin (root :dir) CLOSED))
  (def read (closed-documents ctx root))
  (cond
    (read :unlisted) "closed/ not fully read: a folder of it was not listed"
    (when-let [p (find |(= (closed-target closed $) on) (read :skipped))]
      (string "closed/ not fully read: " (rel (root :dir) p) " was not read"))))

# Why the target of `d` is no longer what the owner saw when issuing it, or nil.
(defn- stale-reason [root d]
  (def t (directive-target root (d :on)))
  (def p (d :payload))
  (cond
    (nil? t) (string (d :on) " is not active here")
    (and (= (d :verb) "phase") (not= (fm/fm-get (t :fm) "phase") (p "from")))
    (string (d :on) " is in " (jstr (fm/fm-get (t :fm) "phase")) ", not " (p "from"))
    (and (= (d :verb) "priority") (not= (fm-string (t :fm) "priority") (p "from")))
    (string (d :on) " has priority " (or (fm-string (t :fm) "priority") "none") ", not " (or (p "from") "none"))
    (and (= (d :verb) "release") (not= "owner" (fm-string (t :fm) (hold-field t))))
    (string (d :on) " no longer waits on the owner")))

(defn- blocked-reason [root d]
  (when (= (d :verb) "phase")
    (def u (directive-target root (d :on)))
    (def to ((d :payload) "to"))
    (def from (fm/fm-get (u :fm) "phase"))
    (when (> (index-of to PHASES) (or (and (string? from) (index-of from PHASES)) -1))
      (def problems (gate-problems root u to))
      (unless (empty? problems) (string/join problems "; ")))))

# [directive state why commit] for each directive of the channel that is about this work dir: it names
# this checkout, or its target is active here (a checkout whose work dir does not hold the target does
# not list it). Nil when there is no usable channel.
(defn- directive-view [ctx args root]
  (def ch (channel ctx args))
  (when (and ch (not (ch :problem)))
    (def top (ctx :top))
    (def main (checkout-of ctx))
    (def history (has-history? root))
    (def mine (filter |(or (= ($ :checkout) main) (directive-target root ($ :on))) (ch :directives)))
    (when (empty? mine) (break @[]))
    (def commits (if history (directive-commits ctx) @{}))
    (def world
      {:history history
       :commit |(commits $)
       :mark (fn [d]
               (def t (directive-target root (d :on)))
               (cond
                 (and t (t :fm) (body-marked? (t :body) (t :id) (d :id))) :active
                 (and (not history) (not (empty? (closed-marks ctx root (d :id) (d :on))))) :closed
                 (and (not history) (not t) (closed-unread ctx root (d :on))) :unknown))
       :why-unknown |(closed-unread ctx root ($ :on))
       :gone (fn [on]
               (and (not (directive-target root on))
                    (not (empty? (fm/jtrim (try-git ["diff" "HEAD" "--no-renames" "--name-only" "--diff-filter=D" "--"
                                                      (string ":(glob)**/" on "-*.md")] top))))))
       :checkout main
       :linked (not= main (real-path top))
       :orphaned dirs/orphaned?
       :why-stale |(stale-reason root $)
       :why-blocked |(blocked-reason root $)})
    (dirs/states mine world)))

(defn- view-json [[d state why commit]]
  (def p (d :payload))
  (jobj "id" (d :id) "time" (d :time) "verb" (d :verb) "on" (d :on) "checkout" (d :checkout)
        "from_user" (d :by)
        "payload" (jobj ;(mapcat |[$ (p $)] (sort (keys p))))
        "state" (string state) "why" why "commit" commit))

# What the channel and the checkout's documents say (the reason, the writer) is escaped here, so a
# value in either cannot fake the rest of the line; summary escapes the note and reason it quotes.
(defn- view-line [[d state why commit]]
  (string (d :id) "  " (dirs/summary d) "  [" (dirs/STATES state) (if why (string ": " (dirs/escape why)) "")
          (if commit (string " in " commit) "") "]  by " (dirs/escape (d :by)) " (claimed)"))

(defn- unresolved-views [views] (filter |(dirs/unresolved? ($ 1)) (or views [])))

# What a repo path is to dev-proc, wherever its work dir sits or was: a unit's file
# ({:unit :type :name :file}, from <type>/U-…-<name>/<file>), a record ({:record :kind}, from
# <kind dir>/X-….md), or nil. dig and report recognise history through this alone.
(defn- work-path [f]
  (def segs (string/split "/" f))
  (var res nil)
  (for i 0 (- (length segs) 2)
    (unless res
      (when-let [_ (index-of (segs i) TYPES) m (peg/match unit-dir-peg (segs (+ i 1)))]
        (set res {:unit (m 0) :type (segs i) :name (m 1) :file (string/join (slice segs (+ i 2)) "/")}))))
  (or res
      (when (>= (length segs) 2)
        (def m (peg/match file-id-peg (last segs)))
        (def kind (find |(= ((RECORDS $) :dir) (segs (- (length segs) 2))) RECORD-KINDS))
        (when (and m kind (string/has-suffix? ".md" (last segs))
                   (= (string/slice (m 0) 0 1) ((RECORDS kind) :prefix)))
          {:record (m 0) :kind kind}))))

# The line under the status tree: how many directives wait, by state.
(defn- directives-summary [views]
  (def waiting (unresolved-views views))
  (unless (empty? waiting)
    (string "directives: "
            (string/join (seq [state :in dirs/UNRESOLVED
                               :let [n (length (filter |(= ($ 1) state) waiting))] :when (> n 0)]
                           (string n " " state))
                         ", ")
            " (dev-proc directives)")))

(defn- channel-json [ch]
  (when ch
    (jobj "file" (ch :file) "owner" (or (ch :owner) :null) "source" (ch :source))))

# The directives about one target, with the JSON field they travel in.
(defn- target-views [ctx args root id]
  (filter |(= (($ 0) :on) id) (or (directive-view ctx args root) [])))

(defn- print-views [views]
  (def waiting (unresolved-views views))
  (unless (empty? waiting)
    (print "directives:\n" (string/join (map |(string "  - " (view-line $)) waiting) "\n"))))

(defn- status-record [ctx root r args]
  (def views (target-views ctx args root (r :id)))
  (if (args "json")
    (print-json (record-json r true ["directive_list" (map view-json views)]))
    (do
      (print (title-of (r :body)) "  [" (r :kind) "]")
      (print "file: " (shown (ctx :top) (r :file)))
      (each [k v] (partition 2 (record-fields r))
        (when v (print k ": " (if (string? v) v (string/join v ", ")))))
      (print-views views)
      (unless (empty? (r :problems))
        (print "problems:\n  ⚠ " (string/join (r :problems) "\n  ⚠ "))))))

(defn- status-one [ctx root u args]
  (def views (target-views ctx args root (u :id)))
  (def front (u :fm))
  (def phase (fm/fm-get front "phase"))
  (def next-phase (NEXT-PHASE phase))
  (def parent (parent-of u))
  (def owner (list-of (fm/fm-get front "owner")))
  (def criteria (unit-criteria u))
  (def files (filter |(not (refusal (pjoin (u :dir) $) :file)) ["DESIGN.md" "PLAN.md" "STATE.md"]))
  (def children (map |(string (show $) " [" (jstr (or (fm/fm-get ($ :fm) "phase") "?")) "]")
                     (children-of root (u :id))))
  (def gate (unit-gate root u))
  (if (args "json")
    (print-json (jobj "id" (u :id) "label" (u :label) "mode" (or phase :null) "parent" (or parent :null)
                      "owner" owner "files" files "children" children
                      "next" next-phase "problems" (u :problems)
                      "created" (fm-string front "created") "awaiting" (fm-string front "awaiting")
                      "awaiting_since" (fm-scalar front "awaiting_since")
                      "directive_list" (map view-json views)
                      ;(unit-detail root u)))
    (do
      (print (show u) "\nmode: " (jstr (or phase :null)))
      (when parent
        (print "parent: " (or (get (find |(= ($ :id) parent) (root :units)) :label) "?") " " parent))
      (print "owner: " (let [o (string/join owner ", ")] (if (empty? o) "—" o)))
      (print "files: " (string/join files ", "))
      (print "success criteria:")
      (each c criteria (print "  - " c))
      (unless (empty? children)
        (print "children:\n" (string/join (map |(string "  - " $) children) "\n")))
      (print-views views)
      (when next-phase
        (print "gate → " next-phase ": "
               (if (empty? gate) "open" (string "\n  ✗ " (string/join gate "\n  ✗ ")))))
      (unless (empty? (u :problems))
        (print "problems:\n  ⚠ " (string/join (u :problems) "\n  ⚠ "))))))

# Where dev-proc saves the root, how many files under it are not in a commit yet; a count that cannot be
# had is a problem of the root, not a failure of status.
(defn- note-unsaved [root]
  (when (saves? root)
    (def top ((scope-of root) :top))
    (def [found why] (save/changes top (rels-of root top [(root :dir)])))
    (if found
      (put root :unsaved (length found))
      (array/push (root :problems) (string "unsaved count unavailable: " (dirs/escape why))))))

(defn- cmd-status [ctx args]
  (def root ((ctx :root)))
  (note-history-problem root)
  (when-let [id (first (args :pos))]
    (if (peg/match record-id-peg id)
      (status-record ctx root (find-record root id) args)
      (status-one ctx root (find-unit root id) args))
    (break))
  (note-unsaved root)
  (def binding (resolve-binding ctx nil root))
  (when (and binding (= (binding :state) :problem))
    (array/push (root :problems) (binding :problem)))
  (def units (root :units))
  (def ch (channel ctx args))
  (def views (directive-view ctx args root))
  (if (args "json")
    (print-json
      (jobj "root" (shown (ctx :top) (root :dir))
            "bound" (when binding
                      (case (binding :state)
                        :active (jobj "id" (binding :id)
                                      "label" (get-in binding [:unit :label])
                                      "root" (shown (ctx :top) (get-in binding [:root :dir]))
                                      "active" true)
                        :missing (jobj "id" (binding :id)
                                       "active" false
                                       "status" "closed or gone")
                        :unknown (jobj "id" (binding :id)
                                       "active" :null
                                       "status" "unknown"
                                       "why" (binding :why))
                        nil))
            "units" (map (fn [u]
                           (def front (u :fm))
                           (jobj "id" (u :id) "label" (u :label) "phase" (or (fm/fm-get front "phase") :null)
                                 "parent" (or (parent-of u) :null) "owner" (list-of (fm/fm-get front "owner"))
                                 "problems" (u :problems) "created" (fm-string front "created")
                                 "awaiting" (fm-string front "awaiting")
                                 "awaiting_since" (fm-scalar front "awaiting_since")
                                 ;(if (args "detail") (unit-detail root u) [])))
                         units)
            "records" (map |(record-json $ (args "detail")) (root :records))
            "problems" (root :problems)
            ;(if (root :unsaved) ["unsaved" (root :unsaved)] [])
            "checkout" (or (checkout-of ctx) :null)
            "directives" (or (channel-json ch) :null)
            "directive_list" (map view-json (or views []))
            "directive_problems" (channel-problems ch)))
    (do
      (print "root: " (shown (ctx :top) (root :dir)) (if (root :oob) "  (out-of-band)" ""))
      (when binding
        (case (binding :state)
          :active (print "bound: " (show (binding :unit))
                         (if (not (same-path? (get-in binding [:root :dir]) (root :dir)))
                           (string " (in " (shown (ctx :top) (get-in binding [:root :dir])) ")")
                           ""))
          :missing (print "bound: " (binding :id) " (closed or gone — run `dev-proc bind --clear` or bind an active unit)")
          :unknown (print "bound: " (binding :id) " (status unknown: " (binding :why) ")")
          nil))
      (each p (root :problems) (print "  ⚠ " p))
      (when (root :unsaved)
        (print (root :unsaved) " unsaved" (if (> (root :unsaved) 0) " (`dev-proc save` commits them)" "")))
      (when (empty? units) (print "mode: idle — no active units (curate the backlog, or `new`)"))
      (def ids (tabseq [u :in units] (u :id) true))
      (defn walk [u depth]
        (print (string/repeat "  " depth) (unit-line u))
        (each c (children-of root (u :id)) (walk c (+ depth 1))))
      (each u (filter |(let [p (parent-of $)] (or (not p) (not (ids p)))) units) (walk u 0))
      # A channel that the setting does not name (the flag, the environment) is never silent.
      (when (and ch (not= (ch :source) "git-config"))
        (print "directives channel: " (dirs/escape (ch :file)) " (from " (if (= (ch :source) "env") "DEV_PROC_DIRECTIVES" "--directives") ")"))
      (when-let [line (directives-summary views)] (print line))
      (each p (channel-problems ch) (print "  ⚠ " p))
      (defn n-of [k] (length (filter |(= ($ :kind) k) (root :records))))
      (print "backlog: " (n-of "backlog") "  decisions: " (n-of "decision") "  learnings: " (n-of "learning")
             " (find \"<topic>\" lists the ones to read)")
      # What the whole project rests on stays in view of every session that starts from status.
      (def cornerstones (filter cornerstone? (root :records)))
      (unless (empty? cornerstones)
        (print "cornerstones (the owner's to change):")
        (each r cornerstones (print "  " (r :id) "  " (record-title r)))))))

# The channel a command needs; dies naming the setting when none is set, and when it cannot be trusted.
(defn- required-channel [ctx args]
  (def ch (channel ctx args))
  (unless ch
    (die (string "no directives channel is set; set it with `" SETTING-LINE "` (--directives and DEV_PROC_DIRECTIVES override it)")))
  (when (ch :problem) (error (string "directives: " (ch :problem))))
  ch)

(defn- cmd-directives [ctx args]
  (def ch (required-channel ctx args))
  (def views (directive-view ctx args ((ctx :root))))
  (def listed (if (args "all") views (unresolved-views views)))
  (if (args "json")
    (print-json (jobj "directives" (map view-json listed) "problems" (channel-problems ch)))
    (do
      (if (empty? listed)
        (print (if (args "all") "no directives about this work dir" "no unresolved directives"))
        (each v listed (print (view-line v))))
      (each p (channel-problems ch) (eprint "dev-proc: warn  " p)))))

# Resolves a parent reference to its id, checking it sits at a higher level.
(defn- check-parent [root type parent]
  (when (fm/some-str parent)
    (def p (find-unit root parent))
    (when (>= (rank (p :type)) (rank type))
      (die (string "parent " (p :label) " must be a higher level than " type)))
    (p :id)))

# The body given with --body - (stdin) or --body-file: each "## Heading" block replaces the section of
# that name in the template `text`. `taken` names sections another flag has already filled.
(defn- apply-body [ctx args text taken]
  (when (and (args "body") (args "body-file")) (die "give --body or --body-file, not both"))
  (def src
    (cond
      (args "body-file") (read-file (resolve (ctx :cwd) (args "body-file")))
      (args "body") (if (= (args "body") "-")
                      (string (or (file/read stdin :all) ""))
                      (die "--body takes - (read stdin); use --body-file for a file"))))
  (if (nil? src)
    text
    (do
      (def [pre blocks] (split-sections src))
      (unless (empty? (fm/jtrim pre)) (die "the body must start with a \"## Heading\" line"))
      (def valid (map |($ 0) ((split-sections text) 1)))
      (def seen @{})
      (var out text)
      (each [h b] blocks
        (unless (index-of h valid)
          (die (string "no section \"" h "\" in the template; valid: " (string/join valid ", "))))
        (when (or (seen h) (index-of h taken)) (die (string "section \"" h "\" is given twice")))
        (put seen h true)
        (set out (replace-section out h b)))
      out)))

# Dies when `u` may not move to `to` through the gate (a forward move is gated, a backward one is
# not), ending the refusal with `hint`; returns whether `force` took it past a closed one.
(defn- pass-gate [root u to force hint]
  (unless (index-of to PHASES)
    (die (string "phase must be one of: " (string/join PHASES ", ") " (use `close` to end a unit)")))
  (def from (fm/fm-get (u :fm) "phase"))
  (def forward (> (index-of to PHASES) (or (and (string? from) (index-of from PHASES)) -1)))
  (def problems (if forward (gate-problems root u to) @[]))
  (when (and (not (empty? problems)) (not force))
    (die (string "gate → " to " closed:\n  ✗ " (string/join problems "\n  ✗ ")
                 "\n" hint)))
  (not (empty? problems)))

# What `f` (repo-relative) is directly inside `root`'s work dir, or nil when `f` lies outside it or
# does not match a unit or record path at the work dir's top level (so lookalike code paths or
# closed/ copies never match).
(defn- root-work-path [top root f]
  (def root-rel (rel top (root :dir)))
  (def prefix (if (empty? root-rel) "" (string root-rel "/")))
  (when (string/has-prefix? prefix f)
    (def segs (string/split "/" (string/slice f (length prefix))))
    (cond
      (and (>= (length segs) 3) (index-of (segs 0) TYPES))
      (when-let [m (peg/match unit-dir-peg (segs 1))]
        {:unit (m 0) :type (segs 0) :name (m 1) :file (string/join (slice segs 2) "/")})
      (= (length segs) 2)
      (let [m (peg/match file-id-peg (segs 1))
            kind (find |(= ((RECORDS $) :dir) (segs 0)) RECORD-KINDS)]
        (when (and m kind (string/has-suffix? ".md" (segs 1))
                   (= (string/slice (m 0) 0 1) ((RECORDS kind) :prefix)))
          {:record (m 0) :kind kind})))))

# A note's or reason's text on one line: collapses control characters and whitespace so it neither
# ends a line early nor opens a heading, and breaks HTML comment openers so Markdown stays intact.
(def- blank-run (peg/compile ~(some (+ (range "\x00\x20") "\x7f"))))

(defn- one-line [text]
  (string/replace-all "<!--" "<! --" (string/trim (peg/replace-all blank-run " " text))))

# Moves the unit through the gate and returns [line forced?]; dies when the gate is closed.
# Routine transitions leave no log line (git history records them). A forced override requires a
# reason, which goes into the save commit (saved root), ## Notes (no-history root), or stdout for
# the commit message (team / manually committed root).
(defn- move-phase [root u to force &opt reason]
  (def from (fm/fm-get (u :fm) "phase"))
  (if (and (= from to) (index-of to PHASES))
    [(string (show u) " already in " to) false]
    (do
      (def forced (pass-gate root u to force "(--force --reason \"…\" to override)"))
      (def updated (phased (read-doc (u :state-path)) to))
      (def no-history? (and forced (= :none ((history-of (root :dir)) :state))))
      (def saved? (and forced (saves? root)))
      (write-doc (u :state-path)
                 (if no-history?
                   (noted updated (string (today) " phase " (jstr from) " → " to " (forced): " reason))
                   updated))
      [(string (show u) ": " (jstr from) " → " to
               (cond
                 (not forced) ""
                 no-history? " (forced — noted in Notes)"
                 saved? " (forced)"
                 (string " (forced — include in the commit message:)\n  Force reason: " reason)))
       forced])))

# The documents `new --with` adds beside STATE.md, by the word that asks for each.
(def- WITH-DOCS {"design" "DESIGN.md" "plan" "PLAN.md"})

# Criteria travel in document order. Older items without this optional section contribute none.
(defn- backlog-criteria [body]
  (def items @[])
  (each [heading text] (sections-of body)
    (when (= heading "Done-when")
      (each line (string/split "\n" text)
        (def t (fm/jtrim line))
        (def item (if (string/has-prefix? "- " t) (fm/jtrim (string/slice t 2)) t))
        (unless (or (empty? item) (= item "-") (= item "TODO"))
          (array/push items item)))))
  (list-of items))

(defn- cmd-new [ctx args]
  (def [type name] (args :pos))
  (unless (index-of type TYPES) (die (string "type must be one of: " (string/join TYPES ", "))))
  (unless (peg/match name-peg (or name "")) (die "name must be kebab-case: [a-z0-9-]"))
  (def root ((ctx :root)))
  (def lbl (string type "/" name))
  (when (find |(= ($ :label) lbl) (root :units)) (die (string lbl " already exists")))
  (def parent (check-parent root type (args "parent")))
  (def id (new-ident "U"))

  (var origin "")
  (def backlog
    (when (fm/some-str (args "from"))
      (def b (find-record root (args "from")))
      (unless (= (b :kind) "backlog") (die (string (args "from") " is not a backlog item")))
      # Demote the item's headings so they nest under Origin instead of becoming STATE sections.
      (def body (b :body))
      (def detail (demote-headings
                    (fm/jtrim (if-let [m (heading-match body)]
                                (string (string/slice body 0 (m 0)) (string/slice body (m 1)))
                                body))))
      (set origin (string "\n### Origin\nPromoted from backlog: " (title-of body) "\n\n" detail "\n"))
      b))

  (def owner (let [given (comma-items (args "owner"))]
               (if (empty? given) @[OWNER-TEMPLATE] given)))
  (def criteria (if backlog (backlog-criteria (backlog :body)) @[]))
  (array/concat criteria (list-of (args "criterion")))
  (def front @[@["phase" "initialize"] @["parent" parent] @["owner" owner] @["created" (today)]
               @["success_criteria" (if (empty? criteria)
                                      @[CRITERION-TEMPLATE]
                                      criteria)]])
  (def vars {"id" id "label" lbl "date" (today)})
  # Everything that can fail is built before the first file is touched.
  (var state (template "STATE.md" vars))
  (def purpose (fm/some-str (args "purpose")))
  (when purpose (set state (replace-section state "Purpose" purpose)))
  (set state (apply-body ctx args state (if purpose ["Purpose"] [])))
  # The marker sits in Context & constraints, which a body may have replaced.
  (unless (empty? (fm/jtrim origin))
    (set state (if (string/find "<!-- origin -->" state)
                 (replace-first state "<!-- origin -->" origin)
                 (append-to-section state "Context & constraints" (string "\n" (fm/jtrim origin))))))
  (set state (replace-first state "<!-- origin -->" ""))
  (def designs (seq [f :in (comma-items (args "with"))]
                 (or (WITH-DOCS f) (die (string "--with takes " (string/join (sort (keys WITH-DOCS)) ","))))))

  # Consuming the item deletes its file, so its last version is saved first.
  (when backlog (save-last-version root (backlog :id) [(backlog :file)]))
  # The folder is made first: it can fail, and the backlog item must outlive that.
  (def dir (ensure-dir (ctx :top) (root :dir) type (string id "-" name)))
  (when backlog (sh/rm (backlog :file)))
  (save/writing |(spit (pjoin dir "STATE.md") (dump-doc front state)))
  (def created @["STATE.md"])
  (each file designs
    (save/writing |(spit (pjoin dir file) (template file vars)))
    (array/push created file))

  # --execute runs the gate of `phase <unit> execute`; the unit exists either way. That gate looks at the
  # unit alone, so only its STATE.md is read back, not the whole root a second time.
  (def gate
    (when (args "execute")
      (protect (move-phase root (load-unit (root :dir) type (string id "-" name) (ctx :budget)) "execute" false))))
  (report args id
          (jobj "id" id "label" lbl "type" type "name" name "path" (shown (ctx :top) dir)
                "phase" (if (and gate (gate 0)) "execute" "initialize")
                "files" created "consumed" (fm/some-str (args "from")))
          (string "created " id " " lbl ": " (shown (ctx :top) dir) "/ {" (string/join created ", ") "}  mode: initialize")
          ;(if backlog [(string "consumed backlog " (args "from"))] [])
          ;(if (and gate (gate 0)) [(first (gate 1))] []))
  # The unit exists, and the change below is saved: the failure is the command's alone, not a reason to
  # skip the save by raising it.
  (when (and gate (not (gate 0)))
    (eprint "dev-proc: " (error-text (gate 1)))
    (put ctx :exit (if (and (table? (gate 1)) ((gate 1) :usage)) EXIT-USAGE EXIT-FAILURE)))
  (change-of (string lbl ": new") [dir ;(if backlog [(backlog :file)] [])] :work [id]))

(defn- cmd-phase [ctx args]
  (def [id to] (args :pos))
  (def force (args "force"))
  (def scrap (args "scrap"))
  (def raw-reason (args "reason"))
  (def reason (when raw-reason (fm/some-str (one-line raw-reason))))
  (when (and force (nil? reason))
    (die "--force requires --reason \"…\" explaining why the gate is bypassed"))
  (when (and (not force) (not (nil? raw-reason)))
    (die "--reason is only for --force"))
  (when (and scrap (not= to "finalize"))
    (die "--scrap is only for phase finalize"))
  (def root ((ctx :root)))
  (def u (find-unit-to-change root id))
  (def from (fm/fm-get (u :fm) "phase"))
  (def [line forced] (move-phase root u to force reason))
  (print line)
  (when (and (= to "finalize") (not= from "finalize") (not scrap) (empty-evidence? (u :body)))
    (eprint "dev-proc: warn  " (show u) ": ## Evidence is empty or still template text — add proof before closing (pass --scrap if scrapping)"))
  (change-of (string (u :label) ": phase " to (if forced " (forced)" "")) [(u :dir)]
             :work [(u :id)]
             :body (when forced (string "Force reason: " reason))
             :saved-note (when forced (string "  Force reason recorded in save commit: " reason))))

(def NOTE-SECTIONS {"next" "Next" "evidence" "Evidence" "harvest" "Harvest"})

(defn- cmd-note-backlog [ctx ref words]
  (def text (fm/jtrim (string/join words " ")))
  (when (empty? text) (die "a note needs text"))
  (def root ((ctx :root)))
  (def r (find-backlog-to-change root ref))
  (write-doc (r :file) (noted (read-doc (r :file)) text))
  (print ref ": note added")
  (change-of (string ref ": note") [(r :file)]))

(defn- cmd-note [ctx args]
  (def [ref & rest] (args :pos))
  (when (backlog-ref? ref) (break (cmd-note-backlog ctx ref rest)))
  (def [sec & words] rest)
  (def heading (get NOTE-SECTIONS sec))
  (when (= sec "now") (die "there is no Now section: it was folded into Next (what is about to happen); git history is the log"))
  (when (= sec "log") (die "there is no Log section: git history is the log (tag commits with Work: U-…; view with `dev-proc log <unit>`)"))
  (unless (and ref heading) (die (string "usage: note <unit> <" (string/join (sort (keys NOTE-SECTIONS)) "|") "> \"text\"  |  note <B-…> \"text\"")))
  (def text (fm/jtrim (string/join (or words []) " ")))
  (when (empty? text) (die "a note needs text"))
  (def root ((ctx :root)))
  (def u (find-unit-to-change root ref))
  (need-section (u :body) heading)
  (when (and (= sec "next") (cursorless? root u))
    (error (string (show u) " has open children, so its present is theirs and its plan belongs in Scope or PLAN.md, not in Next (unless it is held: awaiting)")))
  (def held? (and (= sec "next") (not (nil? (fm-string (u :fm) "awaiting")))))
  (def [hold-line _] (if held? (next-parts (u :body)) [nil nil]))
  (def next-kept? (and hold-line (not= (fm/jtrim (first (string/split "\n" text))) hold-line)))
  (def next-text (if next-kept? (string hold-line "\n\n" text) text))
  (write-doc (u :state-path)
        (dump-doc (u :fm)
                  (case sec
                    "evidence" (append-to-section (u :body) heading (string "- " text))
                    "harvest" (append-to-section (u :body) heading (string "- [ ] " text))
                    (replace-section (u :body) heading next-text))))
  (print (show u) ": " sec " updated" (if next-kept? " (hold reason kept)" ""))
  (change-of (string (u :label) ": " sec) [(u :dir)] :work [(u :id)]))

(defn- cmd-rescope [ctx args]
  (def root ((ctx :root)))
  (def u (find-unit-to-change root (first (args :pos))))
  (def type (or (args "type") (u :type)))
  (def name (or (args "name") (u :name)))
  (unless (index-of type TYPES) (die (string "type must be one of: " (string/join TYPES ", "))))
  (unless (peg/match name-peg name) (die "name must be kebab-case"))
  # A parent read from the unit's own STATE.md is not one the user named, so its absence is no "not found".
  (def recorded (parent-of u))
  (when (and (nil? (args "parent")) recorded (not (find |(= ($ :id) recorded) (root :units))))
    (die (string "recorded parent " recorded " is no longer active; pass --parent <ref> or --parent none")))
  (def parent (if (= (args "parent") "none")
                nil
                (check-parent root type (if (nil? (args "parent")) recorded (args "parent")))))
  (each k (children-of root (u :id))
    (when (<= (rank (k :type)) (rank type))
      (die (string "child " (k :label) " would no longer be below a " type "; rescope it first"))))
  (def lbl (string type "/" name))
  (when (and (not= lbl (u :label)) (find |(= ($ :label) lbl) (root :units)))
    (die (string lbl " already exists")))

  # The id stays put, so children's parent refs and past Work: trailers remain valid.
  (def new-dir (pjoin (root :dir) type (string (u :id) "-" name)))
  (unless (= new-dir (u :dir))
    (ensure-dir (ctx :top) (root :dir) type)
    (os/rename (u :dir) new-dir))
  (def state-path (pjoin new-dir "STATE.md"))
  (def body (u :body))
  (def new-body
    (let [i (find |(and (fm/line-start? body $) (fm/at? body $ "# ")) (range (length body)))]
      (if i
        (string (string/slice body 0 i) "# " lbl (string/slice body (fm/eol body i)))
        body)))
  (write-doc state-path (dump-doc (fm-set (u :fm) "parent" parent) new-body))
  (print (u :id) ": " (u :label) " → " lbl)
  # Both sides, so that the move is one commit with the old place gone.
  (change-of (string lbl ": rescope from " (u :label)) [(u :dir) new-dir] :work [(u :id)]))

# Takes a document (a unit's folder or a record's file) out of the work dir as `plan` says: moved to
# closed/<sub>, else deleted. Returns where it went, nil when deleted.
(defn- retire [ctx root plan path sub]
  (if (plan :kept)
    (archive ctx root path ;sub)
    (do (sh/rm path) nil)))

# Takes a document (a unit's folder or a record's file) out of the work dir and says so. Nothing
# would keep a deleted copy where there is no history, so it moves to closed/<sub> there. Returns
# {:by-hand true} when a team commit has to carry the deletion (the caller then prints what that commit
# says); out-of-band work stays out of the team's commits, trailers included. {:change …} is the
# deletion, for the one save that follows every command; `name` and `verb` give its subject, and the
# last version was saved before it by plan-removal.
(defn- remove-doc [ctx root path what sub commit-tail &named name verb work decision]
  (def slash (if (= :directory (os/stat path :mode)) "/" ""))
  (def plan (plan-removal ctx root what [path] :name name :work work))
  (def dest (retire ctx root plan path sub))
  (def change (change-of (string name ": " verb) [path] :work work :decision decision))
  (cond
    (plan :kept)
    (print "moved " what " to " (shown (ctx :top) dest) slash " — the work dir has no git history to keep it")
    (not (committed-by-hand? root))
    (print "deleted " (shown (ctx :top) path) slash)
    (print "deleted " (rel (ctx :top) path) slash " — stage it in " commit-tail))
  {:change change
   :by-hand (and (not (plan :kept)) (committed-by-hand? root))})

(defn- cmd-close [ctx args]
  (def root ((ctx :root)))
  (def u (find-unit root (first (args :pos))))
  (def decision (when (and (args "scrap") (fm/some-str (args "decision"))) (find-record root (args "decision"))))
  (def problems (gate-problems root u "closed"))
  (when (args "scrap")
    (cond
      (not decision) (array/push problems "scrapping needs --decision D-… recording why")
      (not= (decision :kind) "decision") (array/push problems (string (args "decision") " is not a decision"))))
  (unless (empty? problems)
    (die (string "cannot close " (show u) ":\n  ✗ " (string/join problems "\n  ✗ "))))
  (def removal (remove-doc ctx root (u :dir) (show u) [(u :type)] "the closing commit, e.g.:\n"
                           :name (u :label) :verb (if (args "scrap") "scrap" "close") :work [(u :id)]
                           :decision (when (args "scrap") (args "decision"))))
  (when (removal :by-hand)
    (print "  " (u :type) " " (u :name) ": " (if (args "scrap") "scrap" "finalize") "\n")
    (print "  Work: " (u :id))
    (when (args "scrap") (print "  Decision: " (args "decision"))))
  (removal :change))

(defn- cmd-drop [ctx args]
  (def root ((ctx :root)))
  (def r (find-backlog root (first (args :pos))))
  # A backlog item belongs to no unit, so the commit names the one the curation is done under.
  ((remove-doc ctx root (r :file) (r :id) ["backlog"]
               (string "a commit with a Work: trailer for the unit the curation is done under; dig " (r :id) " shows it again")
               :name (r :id) :verb "drop")
   :change))

(defn- cmd-priority [ctx args]
  (def [ref value] (args :pos))
  (def priority
    (cond
      (= value "none") nil
      (and value (fm/valid-priority? value)) value
      (die "usage: priority <B-…> <whole number|none>")))
  (def root ((ctx :root)))
  (def r (find-backlog-to-change root ref))
  (write-doc (r :file) (prioritised (read-doc (r :file)) priority))
  (print (r :id) ": " (if priority (string "priority " priority) "priority cleared"))
  (change-of (string (r :id) ": priority") [(r :file)]))

# The decision a command names: an id only, as priority names a backlog item. One whose document could
# not be read cannot be rewritten.
(defn- find-decision-to-change [root ref]
  (unless (and (string? ref) (string/has-prefix? "D-" ref)) (die "a decision is named by its id (D-…)"))
  (def r (find-record root ref))
  (unless (r :fm)
    (die (string (r :id) " cannot be changed: " (string/join (r :problems) "; "))))
  r)

(defn- cmd-importance [ctx args]
  (def [ref value] (args :pos))
  (def importance
    (cond
      (= value "none") nil
      (index-of value IMPORTANCE-LEVELS) value
      (die (string "usage: importance <D-…> <" (string/join IMPORTANCE-LEVELS "|") "|none>"
                   " (none makes it local: the field left out)"))))
  (def root ((ctx :root)))
  (def r (find-decision-to-change root ref))
  (unless (= importance "cornerstone")
    (guard-cornerstone r (args "force") (if importance (string "lowering it to " importance) "removing its importance")))
  # After status, where record writes it, so the field's place does not depend on which command wrote it.
  (write-doc (r :file) (edit-doc (read-doc (r :file)) (fn [front body] [(fm-set front "importance" importance "status") body])))
  (print (r :id) ": " (if importance (string "importance " importance) "importance cleared (local)"))
  (change-of (string (r :id) ": importance") [(r :file)]))

# `awaiting` holds a unit and `needs` a backlog item for the owner; either is set here.
(defn- cmd-hold [ctx args]
  (def [ref & words] (args :pos))
  (unless ref (die "usage: hold <unit|B-…> \"reason\""))
  (def reason (fm/some-str (one-line (string/join (or words []) " "))))
  (unless reason (die "a hold needs a reason"))
  (def root ((ctx :root)))
  (def backlog? (backlog-ref? ref))
  (def target (if backlog? (find-backlog-to-change root ref) (find-unit-to-change root ref)))
  (def field (hold-field target))
  (def what (if backlog? ref (show target)))
  (def file (document-of target))
  (unless backlog? (need-section (target :body) "Next"))
  (write-doc file (held (read-doc file) backlog? reason true))
  (print what ": held (" field ": owner)")
  (change-of (string what ": hold") [(saved-path target)] :work (unit-work target)))

# `awaiting` holds a unit and `needs` a backlog item for the owner; either is lifted here.
(defn- cmd-release [ctx args]
  (def ref (or (first (args :pos)) (die "usage: release <unit|B-…>")))
  (def root ((ctx :root)))
  (def backlog? (backlog-ref? ref))
  (def target (if backlog? (find-backlog-to-change root ref) (find-unit-to-change root ref)))
  (def field (hold-field target))
  (def what (if backlog? ref (show target)))
  (def file (document-of target))
  (unless (fm-string (target :fm) field)
    (print what " has no " field "; nothing to release")
    (break :unchanged))
  (write-doc file (released (read-doc file) field (release-clears-next? root target)))
  (print what ": " field " released")
  (change-of (string what ": release") [(saved-path target)] :work (unit-work target)))

# ---------- apply

(defn- mark-line [d words] (string "owner (" (d :id) "): " words))

# The target's document text with the mark of `d` appended to its Notes (created on demand).
(defn- marked [target text line]
  (noted text line))

(defn- marked-in? [target text id]
  (body-marked? ((fm/parse-doc text) :body) (target :id) id))

(def- APPLY-GATE-HINT "(the directive now reads blocked; it is the owner's to withdraw or issue again)")

# What applying `d` changes in its target, as [transform words]: `transform` takes the document's text
# and returns it with the change (the mark is added after), `words` say what changed. Dies when the
# change cannot be made now, before anything is written.
(defn- directive-change [root d target]
  (def p (d :payload))
  (case (d :verb)
    "phase" (let [to (p "to")]
              (unless (= to (fm/fm-get (target :fm) "phase")) (pass-gate root target to false APPLY-GATE-HINT))
              [|(phased $ to) (string "phase " (jstr (p "from")) " → " to)])
    "priority" (let [to (p "to")]
                 (when (and to (not (fm/valid-priority? to)))
                   (die (string "priority " to " is not a whole number up to six digits without a leading zero")))
                 [|(prioritised $ to) (string "priority " (or (p "from") "none") " → " (or to "none"))])
    "hold" (let [reason (fm/some-str (one-line (p "reason")))
                 backlog? (truthy? (target :kind))]
             (unless reason (die "a hold directive needs a reason"))
             (unless backlog? (need-section (target :body) "Next"))
             [|(held $ backlog? reason false) (string "held: " reason)])
    "release" (let [field (hold-field target)]
                [|(released $ field (release-clears-next? root target)) (string field " released")])
    "note" [|$ (one-line (p "text"))]
    "drop" [|$ (string "dropped" (if (p "why") (string ": " (one-line (p "why"))) ""))]))

# The unit a backlog item's commit is made under, as drive's own backlog edits are: the highest unit
# without an active parent, the first by label among equals (which the caller is told about).
(defn- curation-units [root]
  (def ids (tabseq [u :in (root :units)] (u :id) true))
  (def tops (sorted-by |[(rank ($ :type)) ($ :label)] (filter |(not (ids (parent-of $))) (root :units))))
  (if (empty? tops) tops (filter |(= (rank ($ :type)) (rank ((first tops) :type))) tops)))

(defn- print-trailers [root d]
  (def curation (curation-units root))
  (def unit (if (string/has-prefix? "U-" (d :on)) (d :on) (get (first curation) :id)))
  (cond
    (nil? unit) (eprint "warn  no active unit: check-msg asks for no Work: line here")
    (and (not (string/has-prefix? "U-" (d :on))) (> (length curation) 1))
    (eprint "warn  " (length curation) " units are equally high (" (string/join (map |($ :label) curation) ", ")
            "); Work: names " ((first curation) :label) ", name another if the curation is done under it"))
  (when unit (print "Work: " unit))
  (print "Directive: " (d :id)))

# Refuses what is not for this checkout to apply now, with the state and why.
(defn- refuse-directive [ctx root d state why]
  (def reason (or why (when (= state :pending-main)
                        (string "apply it in the main work tree, " (d :checkout)))))
  (when (and (= state :applied-uncommitted) (has-history? root))
    (print-trailers root d))
  (die (string (d :id) " is " (dirs/STATES state) (if reason (string ": " reason) ""))))

# Where the root has history, a drop deletes the item and its trailer is the mark; where it has none
# the item carries the mark and is moved to closed/, so `kept`. It archives on has-history? instead
# of asking what keeps the root's directory: a drop is told per root, and deleting in an out-of-band
# root would leave no mark of the drop anywhere.
(defn- apply-drop [ctx root d target state kept]
  (def file (target :file))
  (def [_ words] (directive-change root d target))
  (def plan (plan-removal ctx root (d :on) [file] :archive? kept))
  (when (and kept (= state :pending))
    (def text (read-doc file))
    (when (marked-in? target text (d :id)) (die (string (d :id) " is already marked in " (shown (ctx :top) file))))
    (def updated (marked target text (mark-line d words)))
    (unless (marked-in? target updated (d :id))
      (die (string "cannot apply " (d :id) " to " (shown (ctx :top) file)
                   ": mark would not be readable (check for an unclosed code fence)")))
    (write-doc file updated))
  (retire ctx root plan file ["backlog"])
  words)

(defn- apply-edit [ctx root d target]
  (def file (document-of target))
  (def [transform words] (directive-change root d target))
  # The document is read again just before its one write: a mark that appeared meanwhile ends this.
  (def text (read-doc file))
  (when (marked-in? target text (d :id)) (die (string (d :id) " is already marked in " (shown (ctx :top) file))))
  (def updated (marked target (transform text) (mark-line d words)))
  (unless (marked-in? target updated (d :id))
    (die (string "cannot apply " (d :id) " to " (shown (ctx :top) file)
                 ": mark would not be readable (check for an unclosed code fence)")))
  (write-doc file updated)
  words)

(defn- cmd-apply [ctx args]
  (def id (first (args :pos)))
  (unless (and id (peg/match dirs/id-peg id)) (die "usage: apply <O-…>"))
  (required-channel ctx args)
  (def root ((ctx :root)))
  (def view (or (find |(= (($ 0) :id) id) (or (directive-view ctx args root) []))
                (die-not-found (string "no directive " id " about this work dir"))))
  (def [d state why] view)
  (unless (index-of state [:pending :applied-unfinished]) (refuse-directive ctx root d state why))
  # An applied-unfinished change is finished in the main work tree the directive names only, as is a
  # pending one; the states do not say so for the first.
  (unless (= (d :checkout) (real-path (ctx :top))) (refuse-directive ctx root d state (string "finish it in the main work tree, " (d :checkout))))
  (def target (directive-target root (d :on)))
  (unless (target :fm) (die (string (d :on) " cannot be changed: " (string/join (target :problems) "; "))))
  # An archive kept for a refused repo would be split from the one its other users keep.
  (history-top (root :dir))
  # Where dev-proc saves the root, it is saved like an out-of-band one: the mark stays in the document.
  (def history (and (has-history? root) (not (saves? root))))
  (def words
    (if (= (d :verb) "drop")
      (apply-drop ctx root d target state (not history))
      (apply-edit ctx root d target)))
  (when history (git ["add" "-A" "--" (document-of target)] (ctx :top)))
  (print "applied " id " to " (d :on) ": " words (if history "; staged, commit it with:" ""))
  (when history (print-trailers root d))
  (change-of (string (d :on) ": apply " id)
             [(saved-path target) ;(if (= (d :verb) "drop") [(pjoin (root :dir) CLOSED "backlog")] [])]
             :work (unit-work target)))

(defn- cmd-record [ctx args]
  (def pos (args :pos))
  (def kind (first pos))
  (def spec (or (RECORDS kind) (die (string "kind must be one of: " (string/join RECORD-KINDS ", ")))))
  (when (> (length pos) 2)
    (die (string "record takes <kind> <title>, got " (length pos)
                 " positional arguments (quote multi-word titles, and pass a body with --body - or --body-file <path>)")))
  (def title (let [t (fm/jtrim (or (get pos 1) ""))] (if (empty? t) (die "a title is required") t)))
  (def importance (args "importance"))
  (when importance
    (unless (= kind "decision") (die (string "--importance is for decisions only, not a " kind)))
    (unless (index-of importance IMPORTANCE-LEVELS)
      (die (string "--importance takes " (string/join IMPORTANCE-LEVELS " or ")
                   "; a local decision leaves it off"))))
  (def refs (or (args "ref") @[]))
  (when (and (not (empty? refs)) (= kind "backlog"))
    (die "--ref is for decisions and learnings only, not a backlog item"))
  (when (and (not (empty? (or (args "read-if") []))) (= kind "backlog"))
    (die "--read-if is for decisions and learnings only, not a backlog item"))
  (when (and (not (empty? (or (args "supersedes") []))) (not= kind "decision"))
    (die (string "--supersedes is for decisions only, not a " kind)))
  (def root ((ctx :root)))
  (def id (new-ident (spec :prefix)))
  (def file (pjoin (root :dir) (spec :dir) (string id "-" (slugify title) ".md")))
  (def read-if (if (not (empty? (or (args "read-if") []))) (args "read-if") @[READ-IF-TEMPLATE]))
  (def supersedes (comma-items (args "supersedes")))
  (def old (map (fn [s]
                  (def r (find-record root s))
                  (unless (= (r :kind) kind) (die (string s " is not a " kind)))
                  r)
                supersedes))
  # --force only lets a supersede past a cornerstone; anywhere else it would pass for consent to nothing.
  (when (and (args "force") (empty? old)) (die "--force is for --supersedes of a cornerstone, and there is no --supersedes"))
  (each r old (guard-cornerstone r (args "force") "superseding it"))
  (def front
    (case kind
      "decision" @[@["status" "accepted"] @["importance" importance] @["date" (today)] @["read_if" read-if] @["refs" refs]
                   @["supersedes" (unless (empty? supersedes) supersedes)]]
      "learning" @[@["date" (today)] @["read_if" read-if] @["refs" refs]]
      "backlog" @[@["created" (today)]]))
  (def text (apply-body ctx args (template (string kind ".md") {"id" id "title" title "date" (today)}) []))
  # Before the new record is written: a refusal leaves nothing behind.
  (def plan (unless (empty? old) (plan-removal ctx root (string/join (map |($ :id) old) ", ") (map |($ :file) old))))
  (def kept (and plan (plan :kept)))
  # Both folders are made before anything is written: either can fail.
  (ensure-dir (ctx :top) (root :dir) (spec :dir))
  (when kept (ensure-dir (ctx :top) (root :dir) CLOSED (spec :dir)))
  (save/writing |(spit file (dump-doc front text)))
  (each r old (retire ctx root plan (r :file) [(spec :dir)]))
  (def ids (string/join (map |($ :id) old) ", "))
  (def change (change-of (string id ": record") [file ;(map |($ :file) old)] :supersedes (map |($ :id) old)))
  (report args id
          (jobj "id" id "kind" kind "path" (shown (ctx :top) file)
                "superseded" (unless (empty? old) (map |($ :id) old)))
          (string "created " (shown (ctx :top) file))
          ;(cond
             (empty? old) []
             kept [(string "moved " ids " to " (shown (ctx :top) (pjoin (root :dir) CLOSED (spec :dir)))
                           "/ — the work dir has no git history to keep it")]
             # Out-of-band ids stay out of the team's commits.
             (not (committed-by-hand? root)) [(string "deleted " ids)]
             [(string "deleted " ids " — add to the commit message:")
              ;(map |(string "  Supersedes: " ($ :id)) old)]))
  change)

# Commits what was edited by hand: the units and records named, or with none everything under the root,
# closed/ included. A person asked for it, so a failure is one, and so is a root that is not saved.
(def- TRAILER-KEYS ["work:" "supersedes:" "decision:" "directive:"])

# A line that git or dev-proc would read as a trailer, or as the end of the message: the person's words
# must not become what dig and the hooks go by.
(defn- trailer-like? [line]
  (def l (string/ascii-lower line))
  (or (string/has-prefix? "---" l) (some |(string/has-prefix? $ l) TRAILER-KEYS)))

(defn- cmd-save [ctx args]
  (when (and (args "message") (nil? (fm/some-str (fm/jtrim (args "message"))))) (die "--message needs text"))
  (when-let [line (find trailer-like? (string/split "\n" (or (args "message") "")))]
    (die (string "--message has a line that reads as a trailer or a separator: " (dirs/escape line)
                 "\n  dev-proc writes the trailers itself; put the words another way")))
  (def root ((ctx :root)))
  (def scope (scope-of root))
  (when (scope :why)
    (error (string "cannot save " (dirs/escape (shown (ctx :top) (root :dir))) ": " (scope :why))))
  (def targets (map |(if (peg/match record-id-peg $) (find-record root $) (find-unit root $)) (args :pos)))
  (def rels (rels-of root (scope :top) (if (empty? targets) [(root :dir)] (map saved-path targets))))
  (def [found why] (save/changes (scope :top) rels))
  (unless found (error (string "cannot save: " (dirs/escape why))))
  (def work (distinct (seq [[_ _ path] :in found :let [w (work-path path)] :when (and w (w :unit))] (w :unit))))
  # A person's words are the message's body and its first line the subject; the trailers come last.
  (def [subject body]
    (if-let [text (fm/some-str (fm/jtrim (or (args "message") "")))]
      (let [lines (string/split "\n" text)] [(first lines) (string/join (slice lines 1) "\n")])
      [(string "save" (if (empty? targets) "" (string " " (string/join (map |(or ($ :label) ($ :id)) targets) ", ")))) nil]))
  (def [state info] (save/commit (scope :top) rels {:subject subject :body body :trailers (map |["Work" $] work)}))
  (case state
    :clean (do (print "nothing to save")
             (when info
               (eprint "dev-proc: warn  git hides " (dirs/escape (string/join (slice info 0 (min 3 (length info))) ", "))
                       " (assume-unchanged, skip-worktree or git-ignored), so a change there is not seen")))
    :saved (print "saved " info " file(s) in " (dirs/escape (shown (ctx :top) (scope :top))))
    (error (string "cannot save: " (dirs/escape info))))
  # It did its own commit, which a command's change would only repeat.
  :unchanged)

(defn- staged-files [top]
  (filter |(not= $ "") (string/split "\0" (try-git ["diff" "--cached" "--no-renames" "--name-only" "-z"] top))))

(defn- staged-deleted-files [top]
  (filter |(not= $ "") (string/split "\0" (try-git ["diff" "--cached" "--no-renames" "--name-only" "--diff-filter=D" "-z"] top))))

# Each staged file belongs to the deepest usable team .work root whose project dir contains it.
# Out-of-band roots and refused (unparseable .dev-proc.toml) roots never own staged files.
(defn- owning-root [roots top file]
  (var best nil)
  (each r (filter |(and (not ($ :oob)) (not ($ :refused))) roots)
    (def base-rel (rel top (r :base)))
    (when (and (or (= base-rel "") (string/has-prefix? (string base-rel "/") file))
               (or (nil? best) (> (length (r :base)) (length (best :base)))))
      (set best r)))
  best)

# Roots that hold a staged file, in staged order.
(defn- touched-roots [roots top staged]
  (def out @[])
  (each f staged
    (when-let [r (owning-root roots top f)]
      (unless (find |(= $ r) out) (array/push out r))))
  out)

(defn- cmd-check [ctx args]
  # The hooks guard what is committed, so they skip out-of-band roots before loading them.
  (def configured (configured-root ctx))
  (def descs (filter |(not (and (args "hook") ($ :oob))) (required-roots ctx (args "hook"))))
  (def roots (map |(load-root $ (ctx :budget)) descs))
  (def errors @[])
  (def warns @[])
  (each root roots
    (note-history-problem root)
    (def where (shown (ctx :top) (root :dir)))
    # A .work left beside a renamed work dir is no longer read, so whatever is in it is lost from view.
    (unless (same-path? (root :dir) configured)
      (def old (pjoin (dirname (root :dir)) DEFAULT-WORK))
      (when (and (not= old (root :dir)) (exists? old))
        (array/push warns (string (shown (ctx :top) old) ": not read, since " CONFIG " names "
                                  (basename (root :dir)) " as the work dir; move what it holds and remove it"))))
    (when (and (root :oob) (inside? (ctx :top) (root :dir)) (not (ignored? (ctx :top) (root :dir))))
      (array/push warns (string where ": out-of-band root is inside the repo but not git-ignored, so its files"
                                " would be committed; add it to .git/info/exclude")))
    (each p (root :problems) (array/push errors (string where ": " p)))
    (each u (root :units)
      (def at (string where "/" (u :label) " " (u :id)))
      (each p (u :problems) (array/push errors (string at ": " p)))
      (when (u :fm)
        (def sections (sections-of (u :body)))
        (when (find |(= ($ 0) "Now") sections)
          (array/push warns (string at ": has a \"## Now\" section — fold it into Next; only the unit being worked keeps a cursor, and that is Next")))
        (when (and (cursorless? root u)
                   (find |(and (= ($ 0) "Next") (not (empty? ($ 1)))) sections))
          (array/push warns (string at ": has open children and is not held, but has a non-empty \"## Next\" — a parent's present is its children; keep its plan in Scope or PLAN.md")))
        (def phase (fm/fm-get (u :fm) "phase"))
        (unless (and (string? phase) (index-of phase PHASES))
          (array/push errors (string at ": phase \"" (jstr phase) "\" invalid")))
        (def parent (parent-of u))
        (def p (when parent (find |(= ($ :id) parent) (root :units))))
        (cond
          (and parent (not p)) (array/push errors (string at ": parent " parent " does not exist"))
          (and p (>= (rank (p :type)) (rank (u :type))))
          (array/push errors (string at ": parent " (p :label) " is not a higher level")))
        (def awaiting-since (fm/fm-get (u :fm) "awaiting_since"))
        (when (not (nil? awaiting-since))
          (unless (and (string? awaiting-since) (valid-iso-date? awaiting-since))
            (array/push errors (string at ": awaiting_since \"" (dirs/escape (jstr awaiting-since)) "\" must be a valid YYYY-MM-DD date")))
          (when (nil? (fm-string (u :fm) "awaiting"))
            (array/push warns (string at ": awaiting_since is set, but awaiting is not"))))
        (unless (= phase "initialize")
          (when (empty? (list-of (fm/fm-get (u :fm) "success_criteria")))
            (array/push errors (string at ": success_criteria empty past initialize")))
          (when (empty? (list-of (fm/fm-get (u :fm) "owner")))
            (array/push errors (string at ": owner empty past initialize"))))))
    (def seen @{})
    (each r (root :records)
      (def at (shown (ctx :top) (r :file)))
      (each p (r :problems) (array/push errors (string at ": " p)))
      (when (r :id)
        (when (seen (r :id))
          (array/push errors (string at ": duplicate id " (r :id) " (also " (seen (r :id)) ")")))
        (put seen (r :id) at))
      (when (empty? (title-of (r :body))) (array/push warns (string at ": no \"# title\" heading")))
      (when (r :fm)
        (each p (decision-field-problems r) (array/push errors (string at ": " p))))
      (when (and ((r :spec) :durable) (r :fm))
        # The unwritten placeholder is one defect, reported once: its own error, not also "empty".
        (def read-if (as-list (fm/fm-get (r :fm) "read_if")))
        (cond
          (find |(= (fm/jtrim $) READ-IF-TEMPLATE) read-if)
          (array/push errors (string at ": read_if still holds the template placeholder — write when a reader should load this"))
          (empty? (list-of read-if))
          (array/push errors (string at ": read_if is empty")))
        (each ref (list-of (fm/fm-get (r :fm) "refs"))
          (when-let [bad (prose/ref-problem (ctx :refs) (root :base) ref)]
            (array/push errors (string at ": " bad))))
        # Durable docs hold only why + cues; what/how lives in code and drifts if copied here.
        (when (prose/code-block? (r :body))
          (array/push warns (string at ": code block in a durable doc — point at code via refs instead")))
        (when (prose/steps? (r :body))
          (array/push warns (string at ": step-by-step list in a durable doc — that is \"how\", which belongs in code")))
        # Durable records live forever and are read by people who never saw the draft, so template text
        # left in them is an error. Units and backlog items are edited as the work goes on and are
        # deleted at finalize, so they are not checked for it. refs needs no check: the template
        # writes none, and a pasted placeholder there is an unresolved ref.
        (def unfilled (unfilled-sections (r :body) (r :kind)))
        (unless (empty? unfilled)
          (array/push errors (string at ": unfilled template text in "
                                     (string/join (map |(string "## " $) unfilled) ", ")
                                     " — write these sections"))))))

  # The channel is the owner's, not a root's, and a commit must never be blocked over it.
  (unless (args "hook")
    (when-let [ch (channel ctx args)]
      (each p (channel-problems ch) (array/push (if (ch :problem) errors warns) p))))

  (each w warns (print "warn  " w))
  (each e errors (print "error " e))
  (when (and (empty? errors) (empty? warns) (not (and (args "hook") (empty? roots))))
    (print "ok (" (length roots) " root" (if (= (length roots) 1) "" "s") ")"))
  (when (and (not (empty? errors)) (or (not (args "hook")) (strict?))) (put ctx :exit EXIT-FAILURE)))

(def FIND-HELP
  `usage: find <words…> [--backlog] [--json]

Lists the decisions and learnings (every .work/ root in the repo) whose read_if cues or title
match the words, best first, each decision with its importance ([cornerstone], [structural] or
[local]). --backlog also searches backlog items. --json is for agents; it carries importance
only where a decision sets it.`)

(defn- cmd-find [ctx args]
  (def query (fm/jtrim (string/join (args :pos) " ")))
  (when (empty? query) (die FIND-HELP))
  (def kinds @{"decision" true "learning" true})
  (when (args "backlog") (put kinds "backlog" true))
  (def roots (map |(load-root $ (ctx :budget)) (required-roots ctx)))
  # A root that could not be read hides its records, so say so rather than answer as if it had none.
  (each root roots
    (each p (root :problems) (eprint "dev-proc: " (shown (ctx :top) (root :dir)) ": " p)))
  (def records
    (seq [root :in roots
          r :in (root :records)
          :when (and (kinds (r :kind)) (r :id) (r :fm))]
      {:id (r :id) :kind (r :kind) :root (shown (ctx :top) (root :dir))
       :title (record-title r)
       :read-if (list-of (fm/fm-get (r :fm) "read_if"))
       :importance (decision-importance r)}))
  (def hits (find/find-records records query))
  (cond
    (args "json")
    (print-json (map |(jobj "id" ($ :id) "kind" ($ :kind) "root" ($ :root) "title" ($ :title)
                            "importance" ($ :importance)
                            "readIf" ($ :read-if) "cues" ($ :cues) "matched" ($ :matched) "score" ($ :score))
                     hits))
    (empty? hits) (print "no decisions or learnings match \"" query "\"")
    (each h hits
      # A decision without the field is local; other kinds have no importance to show.
      (print (h :id) "  " (if (= (h :kind) "decision") (string "[" (or (h :importance) "local") "] ") "") (h :title))
      (each cue (h :cues) (print "    read if: " cue)))))

(def- TRAILER-BLOCK-ADVICE
  "keep the Work: lines in the message's last paragraph, which must hold only trailers, with Co-Authored-By directly below and no blank line between")

# Augments `parents` (unit-id -> parent-id) from staged deleted STATE.md files in `root` as held in
# HEAD, so closing commits of a bound unit's descendants (including multi-level closes) resolve cleanly.
(defn- add-deleted-parents [parents top root budget]
  (each f (staged-deleted-files top)
    (when-let [w (root-work-path top root f)]
      (when (and (w :unit) (= (w :file) "STATE.md") (not (parents (w :unit))))
        (let [[text] (git-doc (string "HEAD:" f) top budget)]
          (when text
            (let [[ok d] (protect (fm/parse-doc text))]
              (when (and ok (d :fm))
                (let [p (fm/fm-get (d :fm) "parent")]
                  (when (and (string? p) (peg/match unit-id-peg p))
                    (put parents (w :unit) p))))))))))
  parents)

(defn- cmd-bind [ctx args]
  (def pos (args :pos))
  (when (args "clear")
    (unless (empty? pos) (die "--clear takes no unit argument"))
    (if (clear-binding ctx)
      (print "worktree binding cleared")
      (print "no unit bound to this worktree"))
    (break))
  (when (> (length pos) 1) (die "usage: bind <unit> | bind --clear"))
  (when (empty? pos)
    (def binding (resolve-binding ctx))
    (cond
      (nil? binding) (print "no unit bound to this worktree")
      (= (binding :state) :problem) (error (binding :problem))
      (= (binding :state) :unknown) (print "bound: " (binding :id) " (status unknown: " (binding :why) ")")
      (= (binding :state) :missing)
      (print "bound: " (binding :id) " (closed or gone — run `dev-proc bind --clear` or bind an active unit)")
      (print "bound: " (show (binding :unit))))
    (break))
  (def ref (first pos))
  (def desc ((ctx :root-desc)))
  (when (desc :oob)
    (die (string "cannot bind a unit from an out-of-band root (" (shown (ctx :top) (desc :dir))
                 "): worktree bindings are for team roots only, so private ids never reach a commit trailer")))
  (def real-dir (real-path (desc :dir)))
  (def team-match (and real-dir
                       (find |(and (not ($ :oob)) (not ($ :refused)) (same-path? ($ :dir) (desc :dir)))
                             (all-roots ctx))))
  (unless team-match
    (die (string "cannot bind from " (shown (ctx :top) (desc :dir))
                 ": not a team work dir of this repo (worktree bindings accept active units of a team root only)")))
  (def root ((ctx :root)))
  (def u (find-unit-to-change root ref))
  (unless (active-unit? u)
    (die (string (show u) " cannot be bound: " (string/join (u :problems) "; "))))
  (def prev (let [b (read-binding ctx)] (when (and b (b :id) (not= (b :id) (u :id))) (b :id))))
  (write-binding ctx (u :id))
  (print "bound worktree to " (show u) (if prev (string " (replaced " prev ")") "")))

(defn- cmd-check-msg [ctx args]
  (def file (or (first (args :pos)) (die "usage: check-msg <commit-msg-file>")))
  (def path (resolve (ctx :cwd) file))
  (def lines (string/split "\n" (read-file path)))
  (def prefix (comment-prefix lines (ctx :top)))
  (def msg (message-text lines (or prefix "#")))
  (def roots (team-roots ctx))
  (def active (some |(not (empty? ($ :units))) (touched-roots roots (ctx :top) (staged-files (ctx :top)))))
  (def trailers (work-trailers msg))
  (def binding (resolve-binding ctx roots))
  (def out @[])
  (cond
    (and binding (= (binding :state) :active))
    (let [bu (binding :unit)
          br (binding :root)
          parents (add-live-parents @{} br)
          matched (and (not (empty? trailers))
                       (or (some |(ancestor-matches? parents (bu :id) $) trailers)
                           (do (add-deleted-parents parents (ctx :top) br (ctx :budget))
                               (some |(ancestor-matches? parents (bu :id) $) trailers))))]
      (unless matched
        (array/push out (string "no \"Work:\" trailer names bound unit " (show bu) " or a descendant of it"))))
    (and active (empty? trailers))
    (array/push out "no \"Work: U-…\" trailer, but staged changes fall under active units"))
  (when (and binding (= (binding :state) :missing) (not (index-of (binding :id) trailers)))
    (print "warn  worktree is bound to " (binding :id) ", which is closed or gone — run `dev-proc bind --clear` or bind an active unit"))
  (when (and binding (= (binding :state) :unknown) (not (index-of (binding :id) trailers)))
    (print "warn  worktree is bound to " (binding :id) ", but " (binding :why)))
  (when (and binding (= (binding :state) :problem))
    (print "warn  " (binding :problem)))
  (each t trailers
    (unless (peg/match unit-id-peg t)
      (array/push out (string "trailer \"Work: " t "\" is not a unit id (U-<16 base32 chars>)"))))
  (each t (trailer-values msg "Directive:")
    (unless (peg/match dirs/id-peg t)
      (array/push out (string "trailer \"Directive: " t "\" is not a directive id (O-<16 base32 chars>)"))))
  (when prefix
    (if-let [hidden (unparsed-work-trailers (ctx :top) path prefix msg)]
      (each t hidden
        (array/push out (string "trailer \"Work: " t "\" is not read by git's trailer parser; " TRAILER-BLOCK-ADVICE)))
      (print "warn  could not ask git which Work: trailers its trailer parser reads")))
  (each o out (print (if (strict?) "error" "warn ") " " o))
  (when (and (not (empty? out)) (strict?)) (put ctx :exit EXIT-FAILURE)))

# Whether the staged document `text` (from the git index) carries both `d`'s whole-line mark and
# the structured frontmatter change its verb requires. Malformed or absent frontmatter never counts.
(defn- staged-change-matches? [d text]
  (def {:raw raw :body body} (fm/split-doc text))
  (when (and raw (body-marked? body (d :on) (d :id)))
    (def [ok pdoc] (protect (fm/parse-doc text)))
    (when ok
      (def fm (pdoc :fm))
      (def p (d :payload))
      (case (d :verb)
        "note" true
        "phase" (= (fm/fm-get fm "phase") (p "to"))
        "priority" (= (fm-string fm "priority") (p "to"))
        "hold" (if (string/has-prefix? "U-" (d :on))
                 (let [since (fm-scalar fm "awaiting_since")
                       [first-line _] (next-parts body)]
                   (and (= "owner" (fm-string fm "awaiting"))
                        (string? since) (valid-iso-date? since)
                        (= first-line (hold-line-of (one-line (p "reason"))))))
                 (= "owner" (fm-string fm "needs")))
        "release" (if (string/has-prefix? "U-" (d :on))
                    (and (nil? (fm/fm-get fm "awaiting")) (nil? (fm/fm-get fm "awaiting_since")))
                    (not= "owner" (fm-string fm "needs")))
        false))))

# The ids of the directives whose applied change is actually staged in the git index, independent of
# the working tree: for a drop, the backlog item is staged as deleted (--no-renames) in its root;
# for any other verb, the staged blob carries both the owner mark and the verb's structured change.
(defn- staged-directives [ctx args roots staged]
  (def ch (channel ctx args))
  (when (or (nil? ch) (ch :problem)) (break @[]))
  (def valid-roots (filter |(and (not ($ :oob)) (not ($ :refused))) roots))
  (when (empty? valid-roots) (break @[]))
  (def top (ctx :top))
  (def main (checkout-of ctx))
  (def commits (directive-commits ctx))
  (def deleted (staged-deleted-files top))
  (def blobs @{})
  (defn staged-text [f]
    (unless (has-key? blobs f)
      (def [text] (git-doc (string ":" f) top (ctx :budget)))
      (put blobs f text))
    (blobs f))
  (def staged-by-root @{})
  (each f staged
    (when-let [r (owning-root valid-roots top f)
               w (root-work-path top r f)]
      (def target (cond
                    (and (w :unit) (= (w :file) "STATE.md")) (w :unit)
                    (and (w :record) (= (w :kind) "backlog")) (w :record)))
      (when target
        (unless (staged-by-root r) (put staged-by-root r @{}))
        (unless ((staged-by-root r) target) (put (staged-by-root r) target @[]))
        (array/push ((staged-by-root r) target) f))))
  (def deleted-by-root @{})
  (each f deleted
    (when-let [r (owning-root valid-roots top f)
               w (root-work-path top r f)]
      (when (and (w :record) (= (w :kind) "backlog"))
        (unless (deleted-by-root r) (put deleted-by-root r @{}))
        (put (deleted-by-root r) (w :record) true))))
  (def indexed-backlog @{})
  (defn backlog-in-index? [root id]
    (unless (has-key? indexed-backlog root)
      (def bdir (pjoin (rel top (root :dir)) "backlog"))
      (def live @{})
      (each f (filter |(not= $ "") (string/split "\0" (git ["--literal-pathspecs" "ls-files" "-z" "--" bdir] top)))
        (when-let [w (root-work-path top root f)]
          (when (and (w :record) (= (w :kind) "backlog"))
            (put live (w :record) true))))
      (put indexed-backlog root live))
    (truthy? (get-in indexed-backlog [root id])))
  (def out @[])
  (each root valid-roots
    (def drops-claimed @{})
    (each d (ch :directives)
      (unless (commits (d :id))
        (if (= (d :verb) "drop")
          (when (and (= (d :checkout) main)
                     (not (d :withdrawn))
                     (not (drops-claimed (d :on)))
                     (get-in deleted-by-root [root (d :on)])
                     (not (backlog-in-index? root (d :on))))
            (put drops-claimed (d :on) true)
            (array/push out (d :id)))
          (when-let [files (get-in staged-by-root [root (d :on)])]
            (when (some |(when-let [text (staged-text $)] (staged-change-matches? d text)) files)
              (array/push out (d :id))))))))
  (distinct out))

(defn- cmd-trailers [ctx args]
  (def top (ctx :top))
  (def roots (team-roots ctx))
  (def staged (staged-files top))
  # A unit is named by any staged file directly under its root's work dir, so a unit deleted by
  # `close` counts too, while lookalike code paths outside the work dir never match.
  (def found @[])
  (each f staged
    (when-let [r (owning-root roots top f)
               w (root-work-path top r f)
               id (w :unit)
               rk (index-of (w :type) TYPES)]
      (unless (find |(= ($ 0) id) found) (array/push found [id rk (length found)]))))
  # Most specific staged unit first, ties in staged order.
  (def ordered (map |($ 0) (sorted found (fn [a b] (or (> (a 1) (b 1)) (and (= (a 1) (b 1)) (< (a 2) (b 2))))))))
  (def binding (resolve-binding ctx roots))
  (def emitted (array ;ordered))
  (when binding
    (case (binding :state)
      :active (unless (index-of (binding :id) emitted) (array/push emitted (binding :id)))
      :missing (unless (index-of (binding :id) emitted)
                 (eprint "warn  worktree is bound to " (binding :id) ", which is closed or gone — run `dev-proc bind --clear` or bind an active unit"))
      :unknown (unless (index-of (binding :id) emitted)
                 (eprint "warn  worktree is bound to " (binding :id) ", but " (binding :why)))
      :problem (eprint "warn  " (binding :problem))))
  (each id emitted (print "Work: " id))
  (each id (staged-directives ctx args roots staged) (print "Directive: " id))
  (unless (empty? emitted) (eprint "note  " TRAILER-BLOCK-ADVICE))
  (when (and (empty? emitted) (some |(not (empty? ($ :units))) (touched-roots roots top staged)))
    (eprint "note  staged changes fall under active units, but no unit file is staged — pass --trailer \"Work: U-…\" for the unit this commit advances")))

# The files in the root's closed/ that are the unit or record `id`. A root with history may hold some
# too: what it kept before it had history stays there.
(defn- closed-copies [ctx root id]
  (def closed (pjoin (root :dir) CLOSED))
  (def hits @[])
  # Links and unreadable folders are not entered: closed/ is a checkout's to fill too.
  (defn walk [d]
    (def [names why over] (budgeted-listing d (shown (ctx :top) d) (ctx :budget)))
    (when over (die (string (shown (ctx :top) d) " is " why)))
    (each e (or names [])
      (def p (pjoin d e))
      (def why (refusal p :directory))
      (cond
        (nil? why) (walk p)
        (= why LINK) nil
        (let [w (work-path (rel closed p))] (= id (or (get w :unit) (get w :record)))) (array/push hits p))))
  (walk closed)
  hits)

(defn- print-closed-copies [ctx root hits intro]
  (print intro (shown (ctx :top) (pjoin (root :dir) CLOSED)) "/:\n")
  (each f hits
    (print "===== " (shown (ctx :top) f))
    # As a document of git history is shown: one over its limit is named, not a failure of dig.
    (def [ok text] (protect (read-doc f (ctx :budget))))
    (print (if ok text (string "(not shown: " (string/replace "not read: " "" text) ")")))))

(defn- dig-closed [ctx root id]
  (def hits (closed-copies ctx root id))
  (when (empty? hits)
    (die (string "no closed copy of " id " in " (shown (ctx :top) (pjoin (root :dir) CLOSED)) "; the work dir has no git history")))
  (print-closed-copies ctx root hits "closed; the work dir has no git history, so the last version is kept in "))

# The documents of `root` that hold the mark of the directive `id`: active ones, and those a root
# without history archived in closed/.
(defn- mark-documents [ctx root id]
  [;(seq [t :in [;(root :units) ;(root :records)]
          :when (and (t :fm) (body-marked? (t :body) (t :id) id))]
      (or (t :state-path) (t :file)))
   ;(closed-marks ctx root id)])

# A directive leaves no document of its own: the commits whose trailer names it, and the documents
# holding its mark, are where it can be found.
(defn- dig-directive [ctx id]
  (def top (ctx :top))
  (def trail (fm/jtrim (try-listing ["log" "--all" "--date=short" "--format=%h %ad %s" "-E"
                                     (string "--grep=^Directive: " id "$")]
                                    top (ctx :budget) "the log of commits naming this directive")))
  (def marks (mapcat |(mark-documents ctx (load-root $ (ctx :budget)) id) (all-roots ctx)))
  (when (and (empty? trail) (empty? marks)) (die (string "no commit or document names " id " in " top)))
  (unless (empty? trail)
    (print "commits with a trailer for " id ":\n" (string/join (map |(string "  " $) (string/split "\n" trail)) "\n")))
  (unless (empty? marks)
    (print "documents holding its mark:\n" (string/join (map |(string "  " (shown top $)) marks) "\n"))))

(def LOG-HELP
  `usage: log <unit> [--since <date> | --since-state] [--limit <n>] [--json]

Commits advancing a single unit (direct commits only, reachable from HEAD), newest first.
<unit> is an active unit's label or id (U-…), or a closed unit's id (U-…). Finds commits carrying
a Work: <id> trailer and commits touching the unit's folder (across rescopes and merged branches;
merge commits count on the path pass when a unit file differs from every parent under git's
combined diff, such as conflict resolutions or two-sided same-file merges, while one-sided merges
do not), deduplicated by commit sha before applying --limit. --since takes what git log --since takes.

With --since-state (advisory audit, cannot be combined with --since), reports only commits
carrying a Work: <id> trailer since the unit's STATE.md last changed, with their dates. Reports
no-history and incomplete-history (shallow/grafted history or read budget exceeded) as outcomes
of their own and exits 0.`)

(def- positive-int-peg (peg/compile ~(* (range "19") (any :d) -1)))
(def- oid-peg (peg/compile ~(* (+ (64 (+ (range "09") (range "af")))
                                  (40 (+ (range "09") (range "af")))) -1)))

# Parses --limit: nil when omitted, a positive integer when valid, else dies (usage error).
(defn- parse-limit [v]
  (when (not (nil? v))
    (def n (when (and (string? v) (peg/match positive-int-peg v)) (scan-number v)))
    (unless (and (number? n) (>= n 1) (= n (math/floor n)) (<= n 1000000000))
      (die "--limit must be a positive integer"))
    n))

# Resolves `ref` to a unit id for `log`: active unit by id or label, or closed unit by strict U-… id.
(defn- resolve-log-unit [root ref]
  (def by-label (filter |(= ($ :label) ref) (root :units)))
  (cond
    (find |(= ($ :id) ref) (root :units)) ref
    (> (length by-label) 1) (die (string "\"" (jstr ref) "\" names " (length by-label) " units in " (root :dir) "; use an id"))
    (first by-label) ((first by-label) :id)
    (and (string? ref) (peg/match unit-id-peg ref)) ref
    (and (string? ref) (peg/match label-peg ref))
    (die (string "no active unit \"" (jstr ref) "\" in " (root :dir) "; use a unit id (U-…) for closed units"))
    (die (string "log takes an active unit label or unit id (U-…); got \"" (jstr ref) "\""))))

# Whether repo-relative path `f` is a live STATE.md for unit `id` (across rescopes, excluding closed/).
(defn- state-md-for? [f id]
  (def segs (string/split "/" f))
  (var hit false)
  (for i 0 (- (length segs) 2)
    (when (and (not hit)
               (not (and (> i 0) (= (segs (- i 1)) CLOSED)))
               (index-of (segs i) TYPES))
      (when-let [m (peg/match unit-dir-peg (segs (+ i 1)))]
        (when (and (= (m 0) id)
                   (= (- (length segs) (+ i 2)) 1)
                   (= (segs (+ i 2)) "STATE.md"))
          (set hit true)))))
  hit)

(defn- commit-json [c]
  (jobj "sha" (c :sha) "short" (c :short) "date" (c :date) "subject" (c :subject)))

(defn- sort-commits! [commits]
  (sort commits
        (fn [a b]
          (cond
            (not= (a :ct) (b :ct)) (> (a :ct) (b :ct))
            (not= (a :at) (b :at)) (> (a :at) (b :at))
            (< (a :sha) (b :sha))))))

# Reads a git boundary file (`shallow` or `info/grafts`) under `budget`.
# Returns [:missing nil], [:incomplete reason], or [:ok @{oid true …}].
(defn- parse-oid-file [path budget what grafts?]
  (def why (refusal path :file (budget :left)))
  (cond
    (= why NO-FILE) [:missing nil]
    why [:incomplete (string what " could not be read: " why)]
    (let [[ok text] (protect (read-doc path budget))]
      (if (not ok)
        [:incomplete (string what " could not be read: " text)]
        (do
          (def oids @{})
          (var bad nil)
          (each raw (string/split "\n" text)
            (unless bad
              (def line (fm/jtrim raw))
              (unless (or (empty? line) (and grafts? (string/has-prefix? "#" line)))
                (def toks (if grafts?
                            (filter |(not (empty? $)) (string/split " " (string/replace-all "\t" " " line)))
                            [line]))
                (if (and (not (empty? toks)) (all |(peg/match oid-peg $) toks))
                  (put oids (first toks) true)
                  (set bad (string what " is malformed"))))))
          (if bad [:incomplete bad] [:ok oids]))))))

# Git pathspecs for a unit's live STATE.md across all unit types (survives rescopes).
(defn- state-pathspecs [id]
  (map |(string ":(glob)**/" $ "/" id "-*/STATE.md") TYPES))

# Inspects shallow and info/grafts metadata of `top` under `budget`. Validates boundary files
# before asking git to interpret them so malformed/unreadable shallow metadata yields an advisory
# incomplete-history outcome rather than a hard git failure.
# Returns {:incomplete reason-or-nil :shallow? bool :shallow set :grafts set}.
(defn- history-boundaries [top budget clean]
  # Locate the shallow file without asking git to parse it; GIT_SHALLOW_FILE overrides .git/shallow
  # when clean is false (when clean is true, GIT_SHALLOW_FILE is stripped by clean-env).
  (def env-shallow (when (not clean) (fm/some-str (os/getenv "GIT_SHALLOW_FILE"))))
  (def shallow-path
    (if env-shallow
      (resolve top (fm/jtrim env-shallow))
      (let [[sp-c sp-o sp-over]
            (run-git-budgeted ["rev-parse" "--path-format=absolute" "--git-path" "shallow"] top budget nil clean)]
        (when sp-over (break {:incomplete "history read budget exceeded"}))
        (unless (= sp-c 0) (break {:incomplete "shallow repository: could not locate shallow boundary"}))
        (fm/jtrim sp-o))))
  (var shallow @{})
  (var shallow? false)
  (let [[st val] (parse-oid-file shallow-path budget "shallow repository: shallow boundary" false)]
    (cond
      (= st :incomplete) (break {:incomplete val})
      (= st :ok) (do (set shallow val) (set shallow? (not (empty? val))))))
  # Locate and validate info/grafts (git rev-parse --git-path info/grafts honors GIT_GRAFT_FILE).
  (def [gp-c gp-o gp-over] (run-git-budgeted ["rev-parse" "--path-format=absolute" "--git-path" "info/grafts"] top budget nil clean))
  (when gp-over (break {:incomplete "history read budget exceeded"}))
  (var grafts @{})
  (when (= gp-c 0)
    (def [st val] (parse-oid-file (fm/jtrim gp-o) budget "grafted history: info/grafts" true))
    (cond
      (= st :incomplete) (break {:incomplete val})
      (= st :ok) (set grafts val)))
  # Belt-and-suspenders check via git itself (catches shallow metadata from alternates/config).
  (def [sh-c sh-o sh-over sh-err] (run-git-budgeted ["rev-parse" "--is-shallow-repository"] top budget nil clean))
  (when sh-over (break {:incomplete "history read budget exceeded"}))
  (when (not= sh-c 0)
    (break {:incomplete (string "shallow repository: "
                                (dirs/escape (or (fm/some-str (fm/jtrim sh-err)) "shallow metadata could not be read")))}))
  (when (= (fm/jtrim sh-o) "true")
    (when (empty? shallow) (break {:incomplete "shallow repository: shallow boundary is missing or empty"}))
    (set shallow? true))
  {:incomplete nil :shallow? shallow? :shallow shallow :grafts grafts})

# Scans commits touching `id`'s live STATE.md. With `full-history?` false, git's default TREESAME
# simplification drops discarded merge sides (such as `-s ours`) while following surviving state
# edits; with `full-history?` true, finds closed-on-branch deletions when HEAD has no STATE.md.
# Returns [by-sha shas over?].
(defn- scan-state-log [top budget clean id full-history?]
  (def argv ["--no-literal-pathspecs" "log" "--no-show-signature"
             ;(if full-history? ["--full-history"] [])
             "--diff-merges=combined" "--no-renames" "-z" "--date=short" "--name-only"
             "--format=format:/%H%x00%h%x00%ad%x00%ct%x00%at%x00%s%x00%P%x00"
             "HEAD" "--" ;(state-pathspecs id)])
  (def [code out over] (run-git-budgeted argv top budget nil clean))
  (when over (break [nil nil true]))
  (unless (= code 0) (die (string "git log failed for " id)))
  (def state-by-sha @{})
  (def state-shas @[])
  (when (not (empty? out))
    (def parts (string/split "\0" out))
    (var j 0)
    (while (< j (length parts))
      (if (= (parts j) "")
        (++ j)
        (do
          (def rsha (parts j))
          (unless (and (string/has-prefix? "/" rsha)
                       (peg/match oid-peg (string/slice rsha 1))
                       (<= (+ j 7) (length parts)))
            (error (string "unexpected git log output while reading STATE.md history for " id)))
          (def [_ short date ct at subject parents] (slice parts j (+ j 7)))
          (def sha (string/slice rsha 1))
          (def merge? (truthy? (string/find " " parents)))
          (+= j 7)
          (var hit false)
          (var first-file true)
          (while (and (< j (length parts)) (not (string/has-prefix? "/" (parts j))))
            (def raw (parts j))
            (unless (= raw "")
              (def f (if (and first-file (not merge?) (string/has-prefix? "\n" raw))
                       (string/slice raw 1)
                       raw))
              (when (state-md-for? f id) (set hit true))
              (set first-file false))
            (++ j))
          (when (and hit (nil? (state-by-sha sha)))
            (put state-by-sha sha @{:sha sha :short short :date date
                                    :ct (or (scan-number ct) 0) :at (or (scan-number at) 0)
                                    :subject subject})
            (array/push state-shas sha))))))
  [state-by-sha state-shas false])

# Whether commit `sha` has any live STATE.md for `id` in its tree. Returns [present? over?].
(defn- state-present-at? [top budget clean id sha]
  (def [ec eo eover] (run-git-budgeted ["hash-object" "-t" "tree" "--stdin"] top budget nil clean))
  (when eover (break [false true]))
  (unless (= ec 0) (die (string "git hash-object failed for " id)))
  (def empty-tree (fm/jtrim eo))
  (def [code out over]
    (run-git-budgeted ["--no-literal-pathspecs" "diff-tree" "-r" "--no-renames" "-z" "--name-only"
                       empty-tree sha "--" ;(state-pathspecs id)]
                      top budget nil clean))
  (when over (break [false true]))
  (unless (= code 0) (die (string "git diff-tree failed for " id)))
  (def present (truthy? (some |(and (not= $ "") (state-md-for? $ id)) (string/split "\0" out))))
  [present false])

# Reduces `shas` to its maximal (mutually independent) commits via `git merge-base --independent`,
# folding in chunks so argv never approaches OS ARG_MAX. Returns [frontier over? err-msg].
(defn- independent-commits [shas top budget clean]
  (when (<= (length shas) 1) (break [shas false nil]))
  (var acc @[])
  (var i 0)
  (var failed nil)
  (var over false)
  (while (and (< i (length shas)) (not failed) (not over))
    (def take (min (- 64 (length acc)) (- (length shas) i)))
    (def step (if (> take 0) take 1))
    (def batch [;acc ;(slice shas i (+ i step))])
    (+= i step)
    (def [code out o err] (run-git-budgeted ["merge-base" "--independent" ;batch] top budget nil clean))
    (cond
      o (set over true)
      (not= code 0) (set failed (string "git merge-base --independent failed"
                                        (if (fm/some-str (fm/jtrim err)) (string ": " (dirs/escape (fm/jtrim err))) "")))
      (do
        (set acc @[])
        (each line (string/split "\n" (fm/jtrim out))
          (when (not (empty? line))
            (unless (peg/match oid-peg line)
              (set failed "unexpected commit oid from git merge-base --independent"))
            (array/push acc line))))))
  (cond
    over [nil true nil]
    failed [nil false failed]
    [acc false nil]))

(defn- emit-since-state [json? id status reason state-commits commits total]
  (if json?
    (print-json (jobj "unit" id
                      "status" status
                      "reason" (or reason :null)
                      "state_commit" (if (empty? state-commits) :null (commit-json (first state-commits)))
                      "state_commits" (map commit-json state-commits)
                      "total" total
                      "commits" (map commit-json commits)))
    (case status
      "no-history"
      (print "no history for " id ": " reason)
      "incomplete-history"
      (print "incomplete history for " id ": " reason)
      "ok"
      (let [where (string/join (map |(string ($ :short) " (" ($ :date) ")") state-commits) ", ")]
        (if (= total 0)
          (print "no Work: commits for " id " since STATE.md last changed in " where)
          (do
            (def shown-note (if (< (length commits) total) (string " (showing " (length commits) ")") ""))
            (print total " Work: commit(s) for " id " since STATE.md last changed in " where shown-note ":")
            (each c commits
              (print "  " (c :short) "  " (c :date) "  " (dirs/escape (c :subject))))))))))

(defn- cmd-log-since-state [ctx id limit json? top clean]
  (def budget (ctx :budget))
  (def bounds (history-boundaries top budget clean))
  (when (bounds :incomplete)
    (emit-since-state json? id "incomplete-history" (bounds :incomplete) [] [] 0)
    (break))
  (def shallow? (bounds :shallow?))
  (def shallow (bounds :shallow))
  (def grafts (bounds :grafts))

  # Narrow boundary metadata to what actually reaches HEAD so unrelated shallow refs or grafts on
  # other branches do not make complete HEAD history appear incomplete. When >64 grafts exist,
  # conservatively report incomplete-history rather than spawning unbounded ancestry checks.
  (var head-shallow? false)
  (when shallow?
    (def [rc ro rover] (run-git-budgeted ["rev-list" "--max-parents=0" "HEAD"] top budget nil clean))
    (when rover
      (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
      (break))
    (unless (= rc 0) (die (string "git rev-list failed for " id)))
    (set head-shallow? (truthy? (some |(shallow $) (filter |(not (empty? $)) (string/split "\n" (fm/jtrim ro)))))))

  (def live-grafts @{})
  (when (not (empty? grafts))
    (when (> (length grafts) 64)
      (emit-since-state json? id "incomplete-history"
                        "grafted history: more than 64 entries in info/grafts (conservative limit)" [] [] 0)
      (break))
    (var budget-hit false)
    (eachk g grafts
      (unless budget-hit
        (def [mc _ mover] (run-git-budgeted ["merge-base" "--is-ancestor" g "HEAD"] top budget nil clean))
        (cond
          mover (set budget-hit true)
          (= mc 0) (put live-grafts g true))))
    (when budget-hit
      (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
      (break)))

  (def constrained? (or head-shallow? (not (empty? live-grafts))))

  # Pass 1: find surviving STATE.md changes reachable from HEAD using git's TREESAME simplification
  # (so branch STATE.md edits discarded by `-s ours` or conflict resolutions do not reset lag).
  (var [state-by-sha state-shas over1] (scan-state-log top budget clean id false))
  (when over1
    (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
    (break))

  # If default simplification found none, STATE.md is absent at HEAD: check --full-history for a
  # unit created and closed on a merged side branch, keeping only frontier commits that match HEAD
  # (STATE.md absent, i.e. an actual close rather than a creation discarded by `-s ours`).
  (var frontier nil)
  (when (empty? state-shas)
    (def [full-by-sha full-shas over-full] (scan-state-log top budget clean id true))
    (when over-full
      (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
      (break))
    (unless (empty? full-shas)
      (def [cand f-over f-err] (independent-commits full-shas top budget clean))
      (when f-over
        (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
        (break))
      (when f-err (die f-err))
      (when (and constrained? (some |(or (shallow $) (live-grafts $)) cand))
        (emit-since-state json? id "incomplete-history"
                          "last STATE.md commit lies on a shallow or grafted boundary" [] [] 0)
        (break))
      (def surviving @[])
      (var ls-over false)
      (each sha cand
        (unless ls-over
          (def [present? o] (state-present-at? top budget clean id sha))
          (if o
            (set ls-over true)
            (unless present? (array/push surviving sha)))))
      (when ls-over
        (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
        (break))
      (unless (empty? surviving)
        (set state-by-sha full-by-sha)
        (set state-shas surviving)
        (set frontier surviving))))

  # No surviving STATE.md commit reachable from HEAD: incomplete-history if HEAD is shallow/grafted,
  # else no-history (STATE.md was never committed in HEAD's surviving lineage).
  (when (empty? state-shas)
    (cond
      head-shallow?
      (emit-since-state json? id "incomplete-history"
                        "shallow repository: STATE.md history may lie beyond the shallow boundary" [] [] 0)
      (not (empty? live-grafts))
      (emit-since-state json? id "incomplete-history"
                        "grafted history: STATE.md history may be affected by info/grafts" [] [] 0)
      (emit-since-state json? id "no-history"
                        "STATE.md has not been committed in history reachable from HEAD" [] [] 0))
    (break))

  # Compute maximal STATE.md frontier so ancestors of newer STATE.md commits are excluded.
  (unless frontier
    (def [fr f-over f-err] (independent-commits state-shas top budget clean))
    (when f-over
      (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
      (break))
    (when f-err (die f-err))
    (set frontier fr))

  # In a shallow or grafted repo affecting HEAD, verify the frontier itself is not on a boundary
  # and every commit in HEAD --not <frontier> lies strictly above the frontier with no boundary.
  (when constrained?
    (when (some |(or (shallow $) (live-grafts $)) frontier)
      (emit-since-state json? id "incomplete-history"
                        "last STATE.md commit lies on a shallow or grafted boundary" [] [] 0)
      (break))
    (def [mc mo mover] (run-git-budgeted ["rev-list" "--max-parents=0" "HEAD" "--not" ;frontier "--"] top budget nil clean))
    (when mover
      (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
      (break))
    (unless (= mc 0) (die (string "git rev-list failed for " id)))
    (when (not (empty? (fm/jtrim mo)))
      (emit-since-state json? id "incomplete-history"
                        "history since STATE.md reaches a shallow or root boundary" [] [] 0)
      (break))
    (def [bc bo bover] (run-git-budgeted ["rev-list" "--boundary" "HEAD" "--not" ;frontier "--"] top budget nil clean))
    (when bover
      (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
      (break))
    (unless (= bc 0) (die (string "git rev-list failed for " id)))
    (def fset @{})
    (each s frontier (put fset s true))
    (var bad-reason nil)
    (each raw (string/split "\n" (fm/jtrim bo))
      (unless (or bad-reason (empty? raw))
        (if (string/has-prefix? "-" raw)
          (unless (fset (string/slice raw 1))
            (set bad-reason "history since STATE.md branches below the last STATE.md commit in a shallow or grafted repository"))
          (when (or (shallow raw) (live-grafts raw))
            (set bad-reason "history since STATE.md includes a shallow or grafted boundary commit")))))
    (when bad-reason
      (emit-since-state json? id "incomplete-history" bad-reason [] [] 0)
      (break)))

  (def state-commits (map |(state-by-sha $) frontier))
  (sort-commits! state-commits)

  # Pass 2: Work: <id> commits strictly after the STATE.md frontier (HEAD --not <frontier>).
  (def [c2 out2 over2]
    (run-git-budgeted ["log" "--no-show-signature" "--no-patch" "-z" "--date=short" "-F" (string "--grep=" id)
                       "--format=tformat:%H%x00%h%x00%ad%x00%ct%x00%at%x00%s%x00%B"
                       "HEAD" "--not" ;frontier "--"]
                      top budget nil clean))
  (when over2
    (emit-since-state json? id "incomplete-history" "history read budget exceeded" [] [] 0)
    (break))
  (unless (= c2 0) (die (string "git log failed for " id)))
  (def by-sha @{})
  (when (not (empty? out2))
    (def parts2 (string/split "\0" out2))
    (unless (and (= 1 (% (length parts2) 7)) (= "" (last parts2)))
      (error (string "unexpected git log output while reading commits naming " id)))
    (var i 0)
    (while (<= (+ i 7) (length parts2))
      (def [sha short date ct at subject body] (slice parts2 i (+ i 7)))
      (+= i 7)
      (unless (peg/match oid-peg sha)
        (error (string "unexpected commit oid in git log output for " id)))
      (when (and (index-of id (work-trailers body)) (nil? (by-sha sha)))
        (put by-sha sha @{:sha sha :short short :date date
                          :ct (or (scan-number ct) 0) :at (or (scan-number at) 0)
                          :subject subject}))))
  (def commits (values by-sha))
  (sort-commits! commits)
  (def total (length commits))
  (def shown-commits (if (and limit (> total limit)) (slice commits 0 limit) commits))
  (emit-since-state json? id "ok" nil state-commits shown-commits total))

(defn- cmd-log [ctx args]
  (when (or (empty? (args :pos)) (> (length (args :pos)) 1))
    (die "usage: log <unit> [--since <date> | --since-state] [--limit <n>] [--json]"))
  (def ref (first (args :pos)))
  (def limit (parse-limit (args "limit")))
  (def since-state (args "since-state"))
  (when (and since-state (not (nil? (args "since"))))
    (die "--since and --since-state cannot be used together"))
  (def since
    (when (not (nil? (args "since")))
      (or (fm/some-str (fm/jtrim (args "since")))
          (die "--since needs a date or time expression"))))
  (def root ((ctx :root)))
  (def id (resolve-log-unit root ref))
  (def htop (history-top (root :dir)))
  (unless htop
    (if since-state
      (emit-since-state (args "json") id "no-history" "work dir has no git history" [] [] 0)
      (if (args "json")
        (print-json @[])
        (print "no git history for " id " (work dir has no git history)")))
    (break))
  # Always query the root's actual history repo (including nested repos under the current checkout);
  # strip GIT_DIR/etc. whenever it differs from the invocation repo so hook env cannot hijack it.
  (def same-repo (and (ctx :git) (= (real-path htop) (real-path (ctx :top)))))
  (def top (if same-repo (ctx :top) htop))
  (def clean (not same-repo))
  (def budget (ctx :budget))
  # Unborn HEAD (freshly initialised repo with no commits yet) is empty history, not a failure.
  (def [born-code _ born-over born-err]
    (run-git-budgeted ["rev-parse" "--verify" "--quiet" "HEAD"] top budget nil clean))
  (when born-over
    (if since-state
      (emit-since-state (args "json") id "incomplete-history" "history read budget exceeded" [] [] 0)
      (error (string "checking HEAD is " OVER-BUDGET)))
    (break))
  (when (not= born-code 0)
    (def [sym-code _ sym-over]
      (run-git-budgeted ["symbolic-ref" "--quiet" "HEAD"] top budget nil clean))
    (when sym-over
      (if since-state
        (emit-since-state (args "json") id "incomplete-history" "history read budget exceeded" [] [] 0)
        (error (string "checking HEAD is " OVER-BUDGET)))
      (break))
    (if (= sym-code 0)
      (do
        (if since-state
          (emit-since-state (args "json") id "no-history" "repository has no commits yet" [] [] 0)
          (if (args "json")
            (print-json @[])
            (print "no commits for " id (if since (string " since " (dirs/escape since)) ""))))
        (break))
      (die (string "cannot read HEAD in " (dirs/escape top)
                   (if (fm/some-str (fm/jtrim born-err)) (string ": " (dirs/escape (fm/jtrim born-err))) "")))))

  (when since-state
    (break (cmd-log-since-state ctx id limit (args "json") top clean)))

  (def since-args (if since [(string "--since=" since)] []))
  (def by-sha @{})
  (defn record-commit [sha short date ct at subject reason]
    (if-let [entry (by-sha sha)]
      (unless (index-of reason (entry :matched)) (array/push (entry :matched) reason))
      (put by-sha sha @{:sha sha :short short :date date
                        :ct (or (scan-number ct) 0) :at (or (scan-number at) 0)
                        :subject subject :matched @[reason]})))

  # Pass 1: commits reachable from HEAD carrying an exact `Work: <id>` trailer.
  # -F --grep=<id> narrows git to messages mentioning the 80-bit id; work-trailers verifies the trailer.
  (def [c1 out1]
    (git-listing ["log" "--no-show-signature" "--no-patch" "-z" "--date=short" "-F" (string "--grep=" id)
                  "--format=tformat:%H%x00%h%x00%ad%x00%ct%x00%at%x00%s%x00%B"
                  ;since-args "HEAD" "--"]
                 top budget "the log of commits naming this unit" clean))
  (unless (= c1 0) (die (string "git log failed for " id)))
  (when (not (empty? out1))
    (def parts1 (string/split "\0" out1))
    (unless (and (= 1 (% (length parts1) 7)) (= "" (last parts1)))
      (error (string "unexpected git log output while reading commits naming " id)))
    (var i 0)
    (while (<= (+ i 7) (length parts1))
      (def [sha short date ct at subject body] (slice parts1 i (+ i 7)))
      (+= i 7)
      (unless (peg/match oid-peg sha)
        (error (string "unexpected commit oid in git log output for " id)))
      (when (index-of id (work-trailers body))
        (record-commit sha short date ct at subject "trailer"))))

  # Pass 2: commits reachable from HEAD touching the unit's folder (--full-history keeps units
  # created and closed on a merged branch; --diff-merges=combined surfaces merges whose resulting
  # unit file differs from every parent — conflict resolutions, evil merges, and two-sided same-file
  # merges — while leaving one-sided clean merges empty; work-path filters out lookalike paths).
  # Each commit header starts with "/<oid>" (a repo-relative git path can never start with "/"), so
  # normal diffs (leading "\n" before first path) and combined merge diffs (leading "\0") frame cleanly.
  (def [c2 out2]
    (git-listing ["--no-literal-pathspecs" "log" "--no-show-signature" "--full-history" "--diff-merges=combined" "--no-renames"
                  "-z" "--date=short" "--name-only"
                  "--format=format:/%H%x00%h%x00%ad%x00%ct%x00%at%x00%s%x00%P%x00"
                  ;since-args "HEAD" "--" (string ":(glob)**/" id "-*/**")]
                 top budget "the log of commits touching this unit" clean))
  (unless (= c2 0) (die (string "git log failed for " id)))
  (when (not (empty? out2))
    (def parts2 (string/split "\0" out2))
    (var j 0)
    (while (< j (length parts2))
      (if (= (parts2 j) "")
        (++ j)
        (do
          (def rsha (parts2 j))
          (unless (and (string/has-prefix? "/" rsha)
                       (peg/match oid-peg (string/slice rsha 1))
                       (<= (+ j 7) (length parts2)))
            (error (string "unexpected git log output while reading commits touching " id)))
          (def [_ short date ct at subject parents] (slice parts2 j (+ j 7)))
          (def sha (string/slice rsha 1))
          (def merge? (truthy? (string/find " " parents)))
          (+= j 7)
          (var hit false)
          (var first-file true)
          (while (and (< j (length parts2)) (not (string/has-prefix? "/" (parts2 j))))
            (def raw (parts2 j))
            (unless (= raw "")
              (def f (if (and first-file (not merge?) (string/has-prefix? "\n" raw))
                       (string/slice raw 1)
                       raw))
              (when (= id (get (work-path f) :unit)) (set hit true))
              (set first-file false))
            (++ j))
          (when hit
            (record-commit sha short date ct at subject "path"))))))

  (def commits (values by-sha))
  (sort commits
        (fn [a b]
          (cond
            (not= (a :ct) (b :ct)) (> (a :ct) (b :ct))
            (not= (a :at) (b :at)) (> (a :at) (b :at))
            (< (a :sha) (b :sha)))))
  (def shown-commits (if (and limit (> (length commits) limit)) (slice commits 0 limit) commits))
  (if (args "json")
    (print-json (map |(jobj "sha" ($ :sha) "short" ($ :short) "date" ($ :date)
                            "subject" ($ :subject) "matched" ($ :matched))
                     shown-commits))
    (if (empty? shown-commits)
      (print "no commits for " id (if since (string " since " (dirs/escape since)) ""))
      (each c shown-commits
        (print (c :short) "  " (c :date) "  " (dirs/escape (c :subject)))))))

(defn- cmd-dig [ctx args]
  (def id (or (first (args :pos)) (die "usage: dig <U-… | D-… | L-… | B-… | O-…>")))
  (when (peg/match dirs/id-peg id)
    (history-top (ctx :cwd)) # a refused repo reads as no commits at all
    (break (dig-directive ctx id)))
  (def root ((ctx :root)))
  # An out-of-band root has no history in this repo; when it sits in a repo of its own, dig there.
  # A root with no history at all kept what it closed in closed/.
  (def htop (history-top (root :dir)))
  (unless htop (break (dig-closed ctx root id)))
  (def own-repo (not (committed-by-hand? root)))
  (def top (if own-repo htop (ctx :top)))
  # Another repo than the one the command runs in: a surrounding hook's GIT_DIR must not pick it.
  (def clean own-repo)
  # Ids are unique, so the whole repo is searched: a work dir renamed or moved since keeps its history.
  (def rec (peg/match record-id-peg id))
  (var pathspec nil)
  (var matches nil)
  (if rec
    (do
      (set pathspec [(string ":(glob)**/" id "-*.md") (string ":(glob)**/" id ".md")])
      (set matches (fn [f] (= id (get (work-path f) :record)))))
    (do
      (unless (peg/match unit-id-peg id) (die "dig takes an id (U-…, D-…, L-…, B-…); names are reused, ids are not"))
      (set pathspec [(string ":(glob)**/" id "-*/**")])
      # Any type dir: the unit may have been rescoped between commits.
      (set matches (fn [f] (= id (get (work-path f) :unit))))))

  (def closed (closed-copies ctx root id))
  (defn print-kept-closed []
    (unless (empty? closed)
      (print)
      (print-closed-copies ctx root closed "closed; kept in ")))

  (def budget (ctx :budget))
  (def trail (fm/jtrim (try-listing ["log" "--all" "--date=short" "--format=%h %ad %s" "-E"
                                     (string "--grep=^(Work|Supersedes|Decision): " id "$")]
                                    top budget "the log of commits naming this id" clean)))
  (unless (empty? trail)
    (print "commits with a trailer for " id ":\n"
           (string/join (map |(string "  " $) (string/split "\n" trail)) "\n") "\n"))

  (def log (try-listing ["log" "--all" "--no-renames" "--diff-filter=D" "--format=@@%H %h %ad" "--date=short"
                         "--name-only" "--" ;pathspec]
                        top budget "the log of this id's deletions" clean))
  (def deletions
    (filter |(not (empty? ($ :files)))
            (seq [block :in (string/split "@@" log) :unless (empty? block)]
              (def [head & files] (string/split "\n" (fm/jtrim block)))
              (def [full short date] (string/split " " head))
              {:full full :short short :date date :files (filter |(and (not= $ "") (matches $)) files)})))
  (when (empty? deletions)
    (when (and (empty? trail) (empty? closed)) (die (string "no history found for " id " in " top)))
    (print-kept-closed)
    (break))
  (def [last-d & older] deletions)
  (print "deleted in " (last-d :short) " (" (last-d :date) "); last version from " (last-d :short) "^:\n")
  (each f (last-d :files)
    (print "===== " f)
    (def [text why] (git-doc (string (last-d :full) "^:" f) top budget clean))
    (print (if why (string "(not shown: " why ")") text)))
  (unless (empty? older)
    (print "earlier deletions: " (string/join (map |(string ($ :short) " (" ($ :date) ")") older) ", ")))
  (print-kept-closed))

(defn- cmd-hooks [ctx args]
  (unless (= (first (args :pos)) "install") (die "usage: hooks install"))
  (def top (ctx :top))
  (def hooks-dir (resolve top (fm/jtrim (git ["rev-parse" "--git-path" "hooks"] top))))
  (def script-rel (rel top script-path))
  (def script (if (string/has-prefix? ".." script-rel)
                (jesc script-path)
                (string "\"$(git rev-parse --show-toplevel)/" script-rel "\"")))
  (def guard "command -v chirp >/dev/null 2>&1 || { echo \"dev-proc: chirp not found, skipping checks\" >&2; exit 0; }")
  (def hooks [["pre-commit" (string "exec chirp " script " check --staged --hook")]
              ["commit-msg" (string "exec chirp " script " check-msg \"$1\"")]])
  (mkdirp hooks-dir)
  (def umask (let [m (os/umask 0)] (os/umask m) m))
  (each [name cmd] hooks
    (def file (pjoin hooks-dir name))
    (def existed (exists? file))
    (if (and existed (not (string/find HOOK-MARKER (read-file file))))
      (print "skip  " name ": a foreign hook exists; add this line to it yourself:\n      " (string/slice cmd 5))
      (do
        (spit file (string "#!/bin/sh\n" HOOK-MARKER "\n" guard "\n" cmd "\n"))
        (unless existed (os/chmod file (band 8r755 (bnot umask))))
        (print "wrote " (let [r (rel top file)] (if (empty? r) file r))))))
  (print "hooks warn by default; set DEV_PROC_STRICT=1 to make them block"))

(def REPORT-HELP
  `usage: report [<range>] [--since <date>] [--json]

What dev-proc work a stretch of git history holds: the units delivered, scrapped or still open, with
the commits each carries a Work: trailer on, and the records added and removed. <range> is a git range
(a..b), or a revision meaning <rev>..HEAD; with neither <range> nor --since it is <last tag>..HEAD, or
all of HEAD's history when there is no tag. --since takes what git log --since takes. Read from git
alone, so uncommitted work is left out (status shows it).`)

# A unit as of revision `tip`: its type, name and parent, from the last version of its STATE.md.
(defn- unit-at [top tip id budget]
  (def log (fm/jtrim (try-git ["log" "-1" "--no-renames" "--format=%h" "--name-status" tip "--"
                               (string ":(glob)**/" id "-*/STATE.md")] top)))
  (def lines (string/split "\n" log))
  # A rescope deletes the old path and adds the new one in one commit; the new one is the unit.
  (def changes (filter |(string/find "\t" $) lines))
  (def change (or (find |(not (string/has-prefix? "D" $)) changes) (first changes)))
  (when change
    (def [st f] (string/split "\t" change))
    (def w (work-path f))
    (def rev (if (= st "D") (string (lines 0) "^") (lines 0)))
    # A STATE.md that is not read names no parent; `problem` says why, as a work-dir one would be.
    (def [text why] (git-doc (string rev ":" f) top budget))
    (def [ok d] (protect (fm/parse-doc (or text ""))))
    (def p (when ok (fm/fm-get (d :fm) "parent")))
    {:type (w :type) :name (w :name) :label (string (w :type) "/" (w :name)) :parent (when (string? p) p) :problem why}))

(defn- cmd-report [ctx args]
  (def top (ctx :top))
  (def arg (fm/some-str (first (args :pos))))
  (def since (fm/some-str (args "since")))
  (def range (cond arg (if (string/find ".." arg) arg (string arg "..HEAD"))
                   since "HEAD"
                   (if-let [t (fm/some-str (fm/jtrim (try-git ["describe" "--tags" "--abbrev=0"] top)))]
                     (string t "..HEAD")
                     "HEAD")))
  (def tip (let [i (string/find ".." range)] (if i (let [t (string/slice range (+ i 2))] (if (empty? t) "HEAD" t)) range)))
  (def [code out] (git-listing ["log" "--reverse" "--no-renames" "--date=short" "--name-status"
                                "--format=%x1e%h%x1f%ad%x1f%B%x1f" ;(if since [(string "--since=" since)] []) range "--"]
                               top (ctx :budget) "the log of this range"))
  (unless (= code 0) (die (string "git log " range " failed; is it a range or revision of this repo?")))

  (def units @{})
  (def order @[])
  (defn unit [id] (unless (units id) (array/push order id) (put units id @{:id id :commits 0})) (units id))
  (def recs (tabseq [k :in RECORD-KINDS] k @{:added 0 :removed 0}))
  (def dates @[])
  (each block (string/split "\x1e" out)
    (unless (empty? (fm/jtrim block))
      (def [_ date msg files] (string/split "\x1f" block))
      (array/push dates date)
      (each t (work-trailers msg) (when (peg/match unit-id-peg t) (update (unit t) :commits inc)))
      # A unit's STATE.md added starts it and deleted closes it; both in one commit is a rescope.
      (def adds @{})
      (def dels @{})
      (each line (string/split "\n" (or files ""))
        (def [st f] (string/split "\t" line))
        (when-let [_ f w (work-path f)]
          (cond
            (and (w :unit) (= (w :file) "STATE.md"))
            (case st "A" (put adds (w :unit) true) "D" (put dels (w :unit) true))
            (w :record)
            (case st "A" (update-in recs [(w :kind) :added] inc) "D" (update-in recs [(w :kind) :removed] inc)))))
      (def scrap (not (empty? (trailer-values msg "Decision:"))))
      (eachk id adds (unless (dels id) (put (unit id) :started true)))
      (eachk id dels (unless (adds id) (put (unit id) :outcome (if scrap "scrapped" "delivered"))))))

  (def info @{})
  (defn info-of [id] (unless (info id) (put info id (or (unit-at top tip id (ctx :budget)) {}))) (info id))
  (def rows (seq [id :in order :let [u (units id) i (info-of id)]]
              @{:id id :label (i :label) :type (i :type) :name (i :name)
                :outcome (or (u :outcome) "open") :started (truthy? (u :started)) :commits (u :commits)
                :parent (i :parent) :parent-label (when (i :parent) ((info-of (i :parent)) :label))
                :problem (i :problem)}))
  (def from (first dates))
  (def to (last dates))
  (if (args "json")
    (print-json
      (jobj "range" range "since" (or since :null) "commits" (length dates) "from" (or from :null) "to" (or to :null)
            "units" (map |(jobj "id" ($ :id) "label" (or ($ :label) :null) "outcome" ($ :outcome) "started" ($ :started)
                                "commits" ($ :commits) "parent" (or ($ :parent) :null) "parentLabel" (or ($ :parent-label) :null)
                                "problem" (or ($ :problem) :null))
                         rows)
            "records" (jobj ;(mapcat |[$ (jobj "added" (get-in recs [$ :added]) "removed" (get-in recs [$ :removed]))]
                                     RECORD-KINDS))))
    (do
      (print range (if since (string " since " since) "") ": " (length dates) " commit" (if (= 1 (length dates)) "" "s")
             (cond (nil? from) "" (= from to) (string ", " from) (string ", " from " – " to)))
      (each outcome ["delivered" "scrapped" "open"]
        (def these (filter |(= ($ :outcome) outcome) rows))
        (unless (empty? these)
          (print outcome)
          (each r these
            (print "  " (r :id) " " (or (r :label) "(no STATE.md in history)") "  " (r :commits) " commit" (if (= 1 (r :commits)) "" "s")
                   (if (and (= outcome "open") (r :started)) "  new" "")
                   (cond (r :parent-label) (string "  in " (r :parent-label))
                         (r :problem) (string "  parent unknown: " (r :problem))
                         "")))))
      (when (empty? rows) (print "no units"))
      (print "records  "
             (string/join (map (fn [k] (def c (recs k))
                                 (string ((RECORDS k) :dir) " +" (c :added) (if (> (c :removed) 0) (string " −" (c :removed)) "")))
                               RECORD-KINDS)
                          "  ")))))

(def HELP
  (string "dev-proc — units (" (string/join TYPES " > ") ") moving " (string/join PHASES " → ") "\n\n"
    `  init [dir]                               create <dir>'s work dir (cwd if no dir), or with no dir the
                                           --root (or DEV_PROC_ROOT) dir, else the dev-proc.root dir, if set
  <unit> is a unit id (U-…) or, for active units, its <type>/<name> label

  status [<unit>|<record>] [--json] [--detail]
                                           tree of units, or one unit's mode + gate, or one record. --json
                                           gives a unit or record its sections and a unit its harvest
                                           items; with --json, --detail gives every unit and record in the
                                           tree the same, and every unit its success_criteria and gate.
                                           The tree ends with the cornerstone decisions, by id and title
  directives [--all] [--json]              the owner's directives that wait on someone (pending, applied but not
                                           committed, stale, blocked, orphaned, elsewhere), or with --all every
                                           one about this work dir; status counts them too. Needs the setting below
  apply <O-…>                              make a pending directive's change in the main work tree, and write
                                           its mark, a line "owner (O-…): …" in the target's Notes (creating
                                           Notes on demand), in one temp-file replacement. With history it
                                           stages the change and prints the Work: and Directive: lines to
                                           commit with; it never commits. Legacy Log marks stay recognised. A
                                           directive that is not pending is refused with its state and why;
                                           a drop without history that was marked but not archived is finished
  find <words…> [--backlog] [--json]       decisions and learnings whose read_if or title match what you are about to do,
                                           best first, each decision with its importance
  new <type> <name> [--parent <unit>] [--owner a,b]… [--from B-…] [--with design,plan]…
      [--criterion "…"]… [--purpose "…"] [--execute] [--id|--json] [body]
                                           --criterion adds to success_criteria after any Done-when lines from --from.
                                           --purpose fills the Purpose section.
                                           --execute then passes the gate of "phase <unit> execute" (the unit is
                                           kept and the exit is nonzero when owner or criteria are missing);
                                           --id prints only the id, --json one object
  phase <unit> <phase> [--force --reason "…"] [--scrap]
                                           move a unit (forward moves are gated; --force requires --reason,
                                           recorded in the save commit, ## Notes without history, or printed
                                           for the commit message; moving into finalize warns on stderr when
                                           ## Evidence is empty or template text unless --scrap is passed)
  note <unit> <next|evidence|harvest> "text"
                                           next replaces that section (a unit with open children has none);
                                           evidence and harvest append one line (harvest "backlog: …" becomes
                                           "- [ ] backlog: …"). Unit history lives in git commits (Work: U-…)
  note <B-…> "text"                        append a line to a backlog item's Notes
  priority <B-…> <n|none>                  set a backlog item's priority (a whole number), or clear it
  importance <D-…> <cornerstone|structural|none> [--force]
                                           set a decision's importance, or clear it (none: local). Lowering
                                           or clearing a cornerstone needs --force, which is a speed bump:
                                           a cornerstone is the owner's call
  drop <B-…>                               delete a backlog item as close deletes a unit (moved to closed/
                                           where the work dir has no git history)
  hold <unit|B-…> "reason"                 park a unit (awaiting: owner, awaiting_since, reason first in Next)
                                           or a backlog item (needs: owner, reason noted); re-holding keeps
                                           the unit's awaiting_since
  release <unit|B-…>                       lift a unit's awaiting (and awaiting_since) or a backlog item's needs
  rescope <unit> [--type t] [--name n] [--parent <unit>|none]
  close <unit> [--scrap --decision D-…]   delete a finalized unit's docs; a work dir with no git history
                                           (in no repo, or git-ignored) moves them to its closed/ instead,
                                           as record --supersedes does with the old decision, and dig reads
                                           them from there. Where there is history, close, drop and
                                           record --supersedes refuse files HEAD does not hold as they are
                                           on disk (commit first), and fail when git refuses the repo
  record <decision|learning|backlog> <title> [--read-if "…"]… [--ref [repo:]path#symbol]… [--supersedes D-…[,D-…]]…
      [--importance cornerstone|structural] [--force] [--id|--json] [body]
                                           takes exactly <kind> and a single <title> (pass body text via
                                           --body - or --body-file); --read-if and --ref are for decisions
                                           and learnings only; --importance and --supersedes are for decisions
                                           only (without --importance, a decision is local); superseding a
                                           cornerstone needs --force, as importance does, and --force without
                                           --supersedes is refused. The replacement does not inherit the rank:
                                           it is local unless --importance says
  [body] = --body-file <path> | --body -   (stdin). Markdown of "## Heading" blocks; each replaces the
           template section of that name, an unknown heading is an error naming the valid ones.
  save [<unit|record>…] [--message "…"]    commit hand edits in a root dev-proc saves (below): the units and
                                           records named, or with none everything under the root, closed/
                                           included. "nothing to save" exits 0; a root it does not save, or
                                           a git failure, exits nonzero with the reason. --message is the
                                           commit's message; the Work: trailers follow it in their own block.
                                           A line of it that reads as Work:, Supersedes:, Decision:,
                                           Directive: or --- is a usage error
  check [--staged]                         lint every .work/ root in the repo
  bind [<unit> | --clear]                  bind this worktree only to an active team unit (stored in this
                                           worktree's git dir, never repo-wide git config), show the current
                                           binding with no argument, or remove it with --clear. Refuses
                                           out-of-band roots and closed units
  check-msg <file>                         lint a commit message's Work: trailer (including against the
                                           worktree's bound unit or its descendants), and warn when
                                           git's trailer parser (interpret-trailers) does not return it
  trailers                                 print Work: lines for the units whose files are staged (most
                                           specific first), plus this worktree's active bound unit if
                                           different or if no unit files are staged, and Directive: lines for
                                           applied directives whose marked change is staged
  log <unit> [--since <date> | --since-state] [--limit <n>] [--json]
                                           commits advancing a unit (Work: trailer or unit folder) reachable from
                                           HEAD, newest first; accepts active labels/ids or closed U-… ids.
                                           --since-state is an advisory audit of Work: commits since STATE.md
                                           last changed (reports no-history and incomplete-history outcomes)
  dig <U-…|D-…|L-…|B-…|O-…>                show deleted docs from git history and closed/; for a directive, the commits
                                           with its Directive: trailer and the documents holding its mark
  report [<range>] [--since <date>] [--json]
                                           units delivered, scrapped and open, and records added, over a git
                                           range (default: last tag..HEAD)
  hooks install                            pre-commit + commit-msg hooks (DEV_PROC_STRICT=1 blocks)

  exit codes     0 ok; 3 no work dir found (nothing on stdout, so status --json prints nothing; in a
                 repo with none, check and find exit 3 too, while the commit hooks, check --staged
                 --hook and check-msg, still exit 0); 4 a unit or record you named (by id or label,
                 as an argument, --parent, --from or --supersedes) is not active: a viewer can tell a
                 unit closed meanwhile from a failure; 1 or 2 any other failure, a malformed id or an
                 ambiguous label included. A root you named that does not exist (--root,
                 DEV_PROC_ROOT, dev-proc.root) is a failure, 2: you asked for it, so it is not
                 "no work here"

  --root <dir>   use this .work/ instead of dev-proc.root or the nearest one above cwd
  DEV_PROC_ROOT=<abs dir>   the default for --root, so a directory can pin its work dir (e.g. an
                 .envrc with export DEV_PROC_ROOT=$PWD/.mine); it works in and out of a git repo, and
                 --root on the command line wins. Each option that holds for every command takes its
                 default from a DEV_PROC_<NAME> variable like this

  outside a git repo   the nearest work dir up to /, or --root, is the only root and its parent stands
                 in for the repo top; dev-proc.root is not read, and trailers, check-msg, check --staged,
                 hooks and report refuse

  git config dev-proc.root <path>   your own out-of-band work dir, any name and place (relative to the
                 repo top, absolute, or ~/…); it is used before the nearest .work/, find and check cover it
                 too, and the commit hooks and trailers never ask for it. Keep it outside the repo or ignored
                 (.git/info/exclude); check warns otherwise

  saved roots    a root you named (--root, DEV_PROC_ROOT, dev-proc.root) that is the top of a git repo of
                 its own, or the work dir of a directory in another repo whose committed .dev-proc.toml
                 sets save = true, is committed by dev-proc itself: every command that changes it commits
                 exactly the files it touched (Work:, Supersedes: and Decision: trailers), and close,
                 drop, new --from and record --supersedes commit the last version before they delete.
                 Others' staged and
                 edited files stay as they were; nothing is pushed, no hook is skipped. A save that fails
                 after a change only warns on stderr (the exit code and --id/--json output are the
                 change's); retry with save. A root found by searching, or inside a larger repo that has
                 not offered it, is never committed by dev-proc, and the repo you run in never offers
                 one (its commits carry code and docs together; this holds for its linked worktrees
                 too); one named through a symlink that a repo tracks is refused by every command
                 that changes it, before anything is written (name the real path instead).
                 Commands that change a saved root take one lock per repo (dev-proc.lock in its git dir),
                 so they wait for each other; a signal releases it, and the lock of a dead process is
                 taken over, one whose holder cannot be asked about (another host or pid namespace, or a
                 /proc that hides other users) only after an hour. A dev-proc started by a hook of that
                 repo, while its parent holds the lock, fails at once. Inside a hook a save takes its
                 identity from git config, not from GIT_AUTHOR_*/GIT_COMMITTER_*. Nothing is saved on a detached
                 HEAD or during a rebase or bisect (a deletion is refused there), and a repo inside a unit
                 is refused by name. Without setsid on the PATH, git cannot be cut off from the terminal,
                 so a signing or credential prompt can reach it.
                 status shows "N unsaved" for a saved root, and --json "unsaved"

  git config --global dev-proc.directives <file>   the owner's directives channel, one file that dert appends to
                 and dev-proc only reads; there is no default, so unset means no channel (status says
                 nothing, directives exits nonzero). Only your global config counts, never a clone's;
                 --directives <file> and DEV_PROC_DIRECTIVES override it. A file whose path is not
                 the owner's alone, or whose owner, group or mode is wrong, is a problem line, never "none".
                 Directive: O-… trailers are accepted by check-msg and passed on by trailers

  git config --global dev-proc-repo.<repo>.path <checkout>   where a ref <repo>:<path>[#symbol] resolves
                 (absolute or ~/…, a checkout's top); a ref naming the repo the command runs in resolves
                 in the current checkout. A ref without <repo>: resolves against the repo the command runs in

  <dir>/.dev-proc.toml   optional and committed: work_dir = ".name" makes <dir>'s work dir .name instead
                 of .work, for every clone; it covers <dir> only, not the directories below it. work_dir is
                 one directory name. save = true (default false) lets a person who names <dir>'s work dir
                 from another repo have dev-proc save it; it counts as HEAD of <dir>'s repo holds the file,
                 and never for the repo you run in
  --             end of options: later arguments are text even if they start with --
                 (note <unit> evidence -- "--force was needed")`))

# Each command: the function that runs it, the flags it accepts besides COMMON-FLAGS and ENV-OPTIONS
# (any other flag is a usage error), and optionally the :help text --help prints in place of HELP.
# A command that changes the work dir is :mutates. It runs under the lock of the repo that saves the
# root, and returns what it changed (change-of), which `run` then saves, or :unchanged: a command
# cannot change files and leave the save to its own memory.
#
# For completion, every command also has a :summary (the one line that describes it beside its name)
# and :args, the kind of each positional in order (see FLAGS for kinds); :variadic repeats the last.
# :flag-kinds gives a flag another kind in this command than in FLAGS.
# A position that takes free text (a title, a note) has no kind and ends the list.
(def COMMANDS
  {"init" {:run cmd-init :flags [] :mutates true :args [:path]
           :summary "create a work dir"}
   "status" {:run cmd-status :flags ["json" "detail"] :args [:unit-or-record]
             :summary "the tree of active units, or one unit's mode and gate, or one record"}
   "directives" {:run cmd-directives :flags ["all" "json"] :args []
                 :summary "the owner's directives that wait on someone"}
   "apply" {:run cmd-apply :flags [] :mutates true :args [:directive]
            :summary "make a pending directive's change"}
   "find" {:run cmd-find :flags ["backlog" "json"] :help FIND-HELP :args []
           :summary "decisions and learnings to read before the work"}
   "new" {:run cmd-new :flags ["parent" "owner" "from" "with" "criterion" "purpose" "execute" "id" "json" "body" "body-file"]
          :mutates true :args [TYPES]
          :summary "create a unit"}
   "phase" {:run cmd-phase :flags ["force" "reason" "scrap"] :mutates true :args [:unit PHASES]
            :summary "move a unit to another phase"}
   "rescope" {:run cmd-rescope :flags ["type" "name" "parent"] :mutates true :args [:unit]
              :flag-kinds {"parent" :unit-or-none}
              :summary "change a unit's type, name or parent"}
   "close" {:run cmd-close :flags ["scrap" "decision"] :mutates true :args [:unit]
            :summary "delete a finalized unit's documents"}
   "record" {:run cmd-record :flags ["read-if" "ref" "supersedes" "importance" "force" "id" "json" "body" "body-file"]
             :mutates true :args [RECORD-KINDS]
             :summary "write a decision, learning or backlog item"}
   "save" {:run cmd-save :flags ["message"] :mutates true :args [:unit-or-record] :variadic true
           :summary "commit hand edits in a root dev-proc saves"}
   "check" {:run cmd-check :flags ["staged" "hook"] :args []
            :summary "lint every work dir in the repo"}
   "bind" {:run cmd-bind :flags ["clear"] :args [:unit]
           :summary "bind this worktree to an active team unit (or --clear)"}
   "check-msg" {:run cmd-check-msg :flags [] :args [:path]
                :summary "lint a commit message's trailers"}
   "trailers" {:run cmd-trailers :flags [] :args []
               :summary "print the trailers for what is staged"}
   "note" {:run cmd-note :flags [] :mutates true :args [:unit-or-backlog :note-section]
           :summary "write to a unit's section, or a backlog item's notes"}
   "priority" {:run cmd-priority :flags [] :mutates true :args [:backlog ["none"]]
               :summary "set or clear a backlog item's priority"}
   "importance" {:run cmd-importance :flags ["force"] :mutates true :args [:decision [;IMPORTANCE-LEVELS "none"]]
                 :summary "set or clear a decision's importance"}
   "drop" {:run cmd-drop :flags [] :mutates true :args [:backlog]
           :summary "delete a backlog item"}
   "hold" {:run cmd-hold :flags [] :mutates true :args [:unit-or-backlog]
           :summary "park a unit or backlog item for the owner"}
   "release" {:run cmd-release :flags [] :mutates true :args [:unit-or-backlog]
              :summary "lift a unit's awaiting or a backlog item's needs"}
   "log" {:run cmd-log :flags ["since" "since-state" "limit" "json"] :help LOG-HELP :args [:unit]
          :summary "commits advancing a unit, from git history"}
   "dig" {:run cmd-dig :flags [] :args [:any-id]
          :summary "show the history of a deleted document"}
   "hooks" {:run cmd-hooks :flags [] :args [["install"]]
            :summary "install the commit hooks"}
   "report" {:run cmd-report :flags ["since" "json"] :help REPORT-HELP :args []
             :summary "units delivered, scrapped and open over a git range"}})
(def- BOOLEAN {:arity :boolean})
# Every flag: what it takes, and of what kind its value is. :arity is nothing (:boolean), one value
# (:value; giving it twice is a usage error, as silently keeping one would drop the other), or a list
# (:repeatable; each use adds to it). :kind is for completion: an array of the values it takes, a
# keyword naming where they come from (see ID-KINDS and complete-values), or left out for free text.
(def FLAGS
  {"id" BOOLEAN "execute" BOOLEAN "json" BOOLEAN "scrap" BOOLEAN "staged" BOOLEAN "hook" BOOLEAN
   "force" BOOLEAN "help" BOOLEAN "backlog" BOOLEAN "detail" BOOLEAN "all" BOOLEAN "clear" BOOLEAN
   "since-state" BOOLEAN
   "read-if" {:arity :repeatable}
   "criterion" {:arity :repeatable}
   "owner" {:arity :repeatable}
   "ref" {:arity :repeatable :kind :path}
   "with" {:arity :repeatable :kind (sort (keys WITH-DOCS))}
   "supersedes" {:arity :repeatable :kind :decision}
   "root" {:arity :value :kind :path}
   "directives" {:arity :value :kind :path}
   "body-file" {:arity :value :kind :path}
   "parent" {:arity :value :kind :unit}
   "from" {:arity :value :kind :backlog}
   "decision" {:arity :value :kind :decision}
   "type" {:arity :value :kind TYPES}
   "importance" {:arity :value :kind IMPORTANCE-LEVELS}
   "body" {:arity :value :kind ["-"]}
   "purpose" {:arity :value}
   "name" {:arity :value}
   "since" {:arity :value}
   "limit" {:arity :value}
   "message" {:arity :value}
   "reason" {:arity :value}})

# The flags every command accepts.
(def COMMON-FLAGS ["help"])

# The options that hold for every command, and the environment variable that gives each its default,
# so a directory can pin them (with direnv, say) in or out of a git repo. The command line wins. A
# :path value must be absolute: a relative one would mean something else in each subdirectory.
(def ENV-OPTIONS {"root" {:env "DEV_PROC_ROOT" :path true}
                  "directives" {:env "DEV_PROC_DIRECTIVES" :path true}})

# The names of the flags a command takes: its own, those of every command, and the environment's.
(defn- accepted-flags [command] [;(command :flags) ;COMMON-FLAGS ;(sort (keys ENV-OPTIONS))])

# Positional arguments live under :pos; flags under their string name. A bare
# -- ends the flags, so later arguments are positional even if they start with --.
# A flag the command does not accept is a usage error naming the ones it does.
(defn- parse-args [cmd command argv]
  (def accepted (accepted-flags command))
  (def read (options/read-words FLAGS accepted argv))
  (when-let [[problem key] (first (read :problems))]
    (die (case problem
           :unknown (string "unknown flag --" key " for " cmd "; it takes "
                            (string/join (map |(string "--" $) accepted) ", "))
           :twice (string "--" key " given twice; it takes one value"))))
  (when (read :pending) (die (string "--" (read :pending) " needs a value")))
  (put (read :flags) :pos (read :pos)))

# Fills args from ENV-OPTIONS where the command line left an option out; records under :from which
# variable set it, for error messages.
(defn- env-defaults [args]
  (put args :from @{})
  (eachp [opt {:env name :path path}] ENV-OPTIONS
    (def v (fm/some-str (os/getenv name)))
    (when (and v (nil? (args opt)))
      (when (and path (not (string/has-prefix? "/" v)))
        (die (string name " is " v ", which is not an absolute path")))
      (put args opt v)
      (put (args :from) opt name)))
  args)

# The commands that read or write commits, the index or hooks.
(def NEEDS-GIT {"trailers" true "check-msg" true "hooks" true "report" true "directives" true "apply" true "bind" true})

# Where dev-proc saves the root this command works on, or nil: {:top …} as save-scope gives it. A root
# reached through a symlink that a repo tracks is not worked on at all: what is written through it
# lands wherever the checkout pointed it, and nothing may be written there before the person names
# the real path.
(defn- saving-scope [ctx]
  (def [ok desc] (protect ((ctx :root-desc))))
  (when ok
    (def scope (scope-of desc))
    (when (scope :link) (die (string (dirs/escape (shown (ctx :top) (desc :dir))) ": " (scope :why))))
    (unless (scope :why) scope)))

# Runs a command that changes the work dir. Where the root is saved it runs under the repo's lock, so
# that no other dev-proc reads its half-written files or moves the branch under it, and its change is
# saved before the lock is let go.
(defn- run-mutating [ctx command args]
  (when (and (ctx :refused)
             (or (not (fm/some-str (args "root")))
                 (and (= (command :run) cmd-init) (first (args :pos)))))
    (die (string (refusal-text (ctx :refused))
                 "\n  cannot read dev-proc.root here. Name the work dir with --root or DEV_PROC_ROOT (omit init’s directory argument).")))
  (def scope (saving-scope ctx))
  (defn run-and-save []
    (def change ((command :run) ctx args))
    (cond
      (= change :unchanged) nil
      (and (dictionary? change) (change :subject)) (when scope (save-after ((ctx :root-desc)) change))
      (error "internal error: a command that changes files must return its change or :unchanged")))
  (if scope
    (do
      # Files made here get the group access a shared repo asks for, so another user can save them.
      (save/use-mask (save/shared-umask (scope :top)))
      (save/with-lock (scope :top) run-and-save))
    (run-and-save)))

# Where a command runs and the work dir it loads, for `args` (the options it was given, the
# environment's defaults filled in). The work dir is looked for only when asked: ((ctx :root)).
(defn- context [args]
  (def cwd (os/cwd))
  (def git-top (repo-top cwd))
  # A refused checkout still bounds discovery, but cannot supply dev-proc.root.
  (def refused (unless git-top
                 (def history (history-of cwd))
                 (when (= :refused (history :state)) history)))
  (def bound (when refused (refused :top)))
  # Outside a git repo the work dir is the nearest one up to the filesystem root, or --root, and its
  # parent stands in for the repo top: refs resolve against it and paths are shown from it.
  (def loose (unless git-top
               (if (fm/some-str (args "root")) (resolve cwd (args "root")) (nearest-root cwd bound))))
  (def top (or git-top bound (if loose (dirname loose) cwd)))
  (def ctx @{:cwd cwd :top top :refused refused :git (not (nil? git-top)) :exit 0 :budget @{:left MAX-RUN-BYTES :entries MAX-RUN-ENTRIES}
             :refs (prose/ref-env top (not (nil? git-top)))})
  # Worked out once: `run` asks for it before the command does, to know whether it must lock.
  (var known-desc nil)
  (defn work-out-desc []
    (def configured (configured-root ctx))
    (def dir (cond (not git-top) loose
                   (fm/some-str (args "root")) (resolve cwd (args "root"))
                   configured configured
                   (nearest-root cwd top)))
    # Outside a repo, a root given by --root (or DEV_PROC_ROOT) is as much the person's choice.
    (def origin (cond (and (not git-top) (fm/some-str (args "root"))) :named
                      (and (not git-top) (not bound)) :loose
                      (or (fm/some-str (args "root")) (and configured (same-path? dir configured))) :named
                      :found))
    # A found work dir that is a dangling link is refused below, not taken for an absent one.
    (when (or (not dir) (not ((if (= origin :found) present? exists?) dir)))
      (cond
        (fm/some-str (args "root")) (die-missing-root (or ((args :from) "root") "--root") dir)
        (and configured (same-path? dir configured)) (die-missing-root "dev-proc.root" dir)
        (die-no-work-dir (if (or git-top bound) "from here up to the repo root" "from here up to /"))))
    (def desc (root-desc dir top configured origin git-top))
    # A work dir the checkout points elsewhere is a failure of this root, not an absent one.
    (when (desc :refused) (die (string (shown top dir) ": " (desc :refused))))
    desc)
  (put ctx :root-desc (fn [] (or known-desc (set known-desc (work-out-desc)))))
  (put ctx :root (fn [] (load-root ((ctx :root-desc)) (ctx :budget))))
  ctx)

(defn- run [argv]
  (def cmd (first argv))
  (when (or (nil? cmd) (= cmd "") (= cmd "help") (= cmd "--help") (= cmd "-h"))
    (print HELP)
    (break 0))
  (def command (or (COMMANDS cmd) (die (string "unknown command \"" cmd "\"\n\n" HELP))))
  (def args (env-defaults (parse-args cmd command (slice argv 1))))
  # -h counts only alone, where it cannot be text meant for the command.
  (when (or (args "help") (deep= (slice argv 1) ["-h"]))
    (print (or (command :help) HELP))
    (break 0))
  (def ctx (context args))
  (when (and (not (ctx :git)) (or (NEEDS-GIT cmd) (and (= cmd "check") (or (args "staged") (args "hook")))))
    (history-top (ctx :cwd)) # a repo git refuses is no absent one
    (die (string (if (= cmd "check") "check --staged" cmd) " needs a git repository, and " (ctx :cwd) " is not in one")))
  (if (command :mutates)
    (run-mutating ctx command args)
    ((command :run) ctx args))
  (ctx :exit))

# ---------- completion

# What each id-valued kind of COMMANDS and FLAGS lists, in the order of its sources. A source is a
# record kind, :unit-label, :unit-id, :directive or :none (the word that clears a parent).
(def ID-KINDS
  {:unit [:unit-label :unit-id]
   :unit-or-none [:unit-label :unit-id :none]
   :backlog ["backlog"]
   :decision ["decision"]
   :record ["backlog" "decision" "learning"]
   :unit-or-backlog [:unit-label :unit-id "backlog"]
   :unit-or-record [:unit-label :unit-id "backlog" "decision" "learning"]
   :directive [:directive]
   :any-id [:unit-id "decision" "learning" "backlog" :directive]})

# The prefix an id source's ids start with.
(defn- id-prefix [source]
  (case source
    :unit-id "U-"
    :directive "O-"
    (string ((RECORDS source) :prefix) "-")))

# The directives a person can still apply: asked of the channel's file and the work dir alone, as the
# states that need the history (a commit carrying the trailer, a worktree) are `apply`'s to refuse.
(defn- unapplied-directives [ctx args root]
  (when (ctx :git)
    (when-let [setting (channel-setting ctx args)
               ch (dirs/load-channel (setting :file))
               ds (ch :directives)]
      (seq [d :in ds
            :let [target (directive-target root (d :on))]
            :when (and target (target :fm) (not (d :withdrawn)) (not (body-marked? (target :body) (target :id) (d :id))))]
        [(d :id) (dirs/summary d)]))))

(defn- id-candidates [ctx args root source]
  (case source
    :unit-label (seq [u :in (root :units)] [(u :label) (or (fm-string (u :fm) "phase") "")])
    :unit-id (seq [u :in (root :units)] [(u :id) (u :label)])
    :directive (unapplied-directives ctx args root)
    :none [["none" ""]]
    (seq [r :in (root :records) :when (and (= (r :kind) source) (r :id))] [(r :id) (record-title r)])))

# The candidates of a kind that COMMANDS or FLAGS leaves to the work dir. `typed` is what the line
# says so far; the work dir is the one --root and --directives, or their environment, name.
(defn- complete-values [kind typed]
  (def given |((typed :flags) $))
  (case kind
    :path :files
    :note-section (if (backlog-ref? (first (typed :pos)))
                    @[]
                    (map |[$ ""] (sort (keys NOTE-SECTIONS))))
    (do
      (def args (env-defaults @{:pos @[] "root" (given "root") "directives" (given "directives")}))
      (def ctx (context args))
      (def root ((ctx :root)))
      (def sources (ID-KINDS kind))
      # Where a unit may be named by its label, ids are listed only once a prefix asks for them.
      (def labelled? (index-of :unit-label sources))
      (defn asked? [source]
        (def word (typed :word))
        (and (not (empty? word))
             (or (string/has-prefix? (id-prefix source) word) (string/has-prefix? word (id-prefix source)))))
      (defn listed? [source] (or (not labelled?) (index-of source [:unit-label :none]) (asked? source)))
      (mapcat |(id-candidates ctx args root $) (filter listed? sources)))))

(def COMPLETION {:commands COMMANDS :flags FLAGS :accepted accepted-flags :values complete-values})

# `--complete <words…>`: prints a candidate per line as value, a tab and its description. Exit
# EXIT-FILES asks the shell to complete a path. Whatever goes wrong prints nothing and exits 0, since
# a person typing is never shown an error. It writes nothing and takes no lock; it reads the work dir,
# the channel file and git's config, and may read git otherwise, but only read-only.
(def EXIT-FILES 10)
(defn- complete-line [words]
  (def [ok found] (protect (complete/complete COMPLETION words)))
  (cond
    (not ok) 0
    (= found :files) EXIT-FILES
    (do
      (each [value description] found
        (print value "\t" (string/replace-all "\n" " " (string/replace-all "\t" " " description))))
      0)))

(defn main [_ & argv]
  (gcsetinterval GC-INTERVAL)
  (def code
    (if (= (first argv) "--complete")
      (complete-line (slice argv 1))
      (try (run argv)
        ([e]
          (cond
            (and (table? e) (e :usage)) (do (eprint "dev-proc: " (e :usage)) EXIT-USAGE)
            (and (table? e) (e :no-work-dir)) (do (eprint "dev-proc: " (e :no-work-dir)) EXIT-NO-WORK-DIR)
            (and (table? e) (e :not-found)) (do (eprint "dev-proc: " (e :not-found)) EXIT-NOT-FOUND)
            (do (eprint "dev-proc: " (string e)) EXIT-FAILURE))))))
  (file/flush stdout)
  (unless (= code 0) (os/exit code)))
